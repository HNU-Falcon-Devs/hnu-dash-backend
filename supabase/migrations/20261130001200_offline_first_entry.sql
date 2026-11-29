-- DASH-ENTRY-B-IMPLEMENT-001: additive, disabled-by-default operational entry.
-- No change to the B2 invoker guard, legacy policies/grants or evidence RPCs.
create table offline_b1_private.entry_enabled_organizations (
  organization_id uuid primary key references public.organizations(id) on delete restrict,
  enabled_at timestamptz not null default clock_timestamp() check (isfinite(enabled_at))
);
create table offline_b1_private.event_creation_receipts (
  event_id uuid primary key references public.events(id) on delete restrict,
  creator_id uuid not null references auth.users(id) on delete restrict,
  organization_id uuid not null references public.organizations(id) on delete restrict,
  request_id uuid not null,
  original_payload jsonb not null check (jsonb_typeof(original_payload)='object'),
  created_at timestamptz not null check (isfinite(created_at)),
  unique (creator_id,request_id)
);
alter table offline_b1_private.entry_enabled_organizations enable row level security;
alter table offline_b1_private.event_creation_receipts enable row level security;
revoke all on offline_b1_private.entry_enabled_organizations,
  offline_b1_private.event_creation_receipts from public,anon,authenticated,service_role;
create trigger entry_creation_receipt_immutable before update or delete
on offline_b1_private.event_creation_receipts
for each row execute function public.prevent_offline_evidence_mutation();

-- Existing live manager locks, plus an explicit organization existence/active
-- check (the existing Admin path need not have an active membership).
create function offline_b1_private.entry_manager_org(p_org uuid,p_write boolean)
returns boolean language plpgsql set search_path='' as $$
declare active_org boolean;
begin
  if p_org is null then raise exception 'Organization identifier required' using errcode='22023'; end if;
  if not public.lock_event_finalization_manager(p_org) then
    raise exception 'Entry not permitted' using errcode='42501';
  end if;
  select o.active into active_org from public.organizations o where o.id=p_org for share;
  if not found then raise exception 'Entry not permitted' using errcode='42501'; end if;
  if p_write and not active_org then raise exception 'Organization is inactive' using errcode='55000'; end if;
  return active_org;
end;
$$;

create function offline_b1_private.entry_manager_event(p_event uuid,p_write boolean)
returns public.events language plpgsql set search_path='' as $$
declare ev public.events%rowtype;
begin
  if p_event is null then raise exception 'Event identifier required' using errcode='22023'; end if;
  if p_write then
    select e.* into ev from public.events e
      where e.id=p_event and e.policy_version=2 and public.can_manage_org(e.organization_id)
        and exists (select 1 from offline_b1_private.event_creation_receipts r where r.event_id=e.id)
      for update of e;
  else
    select e.* into ev from public.events e
      where e.id=p_event and e.policy_version=2 and public.can_manage_org(e.organization_id)
        and exists (select 1 from offline_b1_private.event_creation_receipts r where r.event_id=e.id)
      for share of e;
  end if;
  if not found then raise exception 'Entry not permitted' using errcode='42501'; end if;
  perform offline_b1_private.entry_manager_org(ev.organization_id,p_write);
  return ev;
end;
$$;

create function offline_b1_private.entry_require_editable(ev public.events)
returns void language plpgsql set search_path='' as $$
begin
  if ev.state<>'DRAFT' or ev.roster_frozen_at is not null then
    raise exception 'Entry requires an unfrozen DRAFT' using errcode='55000';
  end if;
end;
$$;

create function offline_b1_private.entry_validate_event(p_title text,p_start timestamptz,
  p_end timestamptz,p_years smallint[])
returns smallint[] language plpgsql set search_path='' as $$
declare normalized smallint[];
begin
  if p_title is null or length(btrim(p_title)) not between 2 and 160
    or p_start is null or p_end is null or not isfinite(p_start) or not isfinite(p_end)
    or p_start>=p_end or p_years is null or coalesce(array_ndims(p_years),0)<>1
    or cardinality(p_years) not between 1 and 6 then
    raise exception 'Invalid event configuration' using errcode='22023';
  end if;
  if exists (select 1 from unnest(p_years) y where y is null or y not between 1 and 6) then
    raise exception 'Invalid target year levels' using errcode='22023';
  end if;
  select array_agg(distinct y order by y) into normalized from unnest(p_years) y;
  if cardinality(normalized)<>cardinality(p_years) then
    raise exception 'Duplicate target year levels' using errcode='22023';
  end if;
  return normalized;
end;
$$;

create function offline_b1_private.entry_checkpoints_valid(ev public.events)
returns boolean language sql stable set search_path='' as $$
  select exists (select 1 from public.event_checkpoints c where c.event_id=ev.id)
    and not exists (select 1 from public.event_checkpoints c where c.event_id=ev.id
      and (not isfinite(c.opens_at) or not isfinite(c.closes_at)
        or c.opens_at>=c.closes_at or c.opens_at<ev.starts_at or c.closes_at>ev.ends_at
        or c.sort_order<0 or c.direction not in ('IN','OUT')));
$$;

create function offline_b1_private.entry_setup_ready(ev public.events)
returns boolean language sql stable set search_path='' as $$
  select isfinite(ev.starts_at) and isfinite(ev.ends_at) and ev.starts_at<ev.ends_at
    and ev.roster_frozen_at is not null and isfinite(ev.roster_frozen_at)
    and exists (select 1 from public.event_roster r where r.event_id=ev.id)
    and offline_b1_private.entry_checkpoints_valid(ev);
$$;

create function offline_b1_private.entry_assignment_counts(ev public.events)
returns table(active_assignment_count bigint,prepared_assignment_count bigint)
language sql stable set search_path='' as $$
  select count(*),count(p.id)
  from public.event_staff a
  join public.organizations o on o.id=ev.organization_id and o.active
  join public.organization_memberships m on m.organization_id=o.id and m.user_id=a.staff_user_id
    and m.active and m.role='staff'
  join auth.users u on u.id=a.staff_user_id and u.email_confirmed_at is not null
    and lower(coalesce(u.email,'')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'
  left join offline_b1_private.preparations p on p.assignment_id=a.id
  where a.event_id=ev.id and a.revoked_at is null;
$$;

create function offline_b1_private.entry_event_item(ev public.events)
returns jsonb language sql stable set search_path='' set timezone='UTC' as $$
  select jsonb_build_object('event_id',ev.id,'organization_id',ev.organization_id,
    'policy_version',2,'title',ev.title,'starts_at',ev.starts_at,'ends_at',ev.ends_at,
    'target_year_levels',ev.target_year_levels,'state',ev.state,'roster_frozen_at',ev.roster_frozen_at,
    'opened_at',ev.opened_at,'closed_at',ev.closed_at,'sync_deadline',ev.sync_deadline);
$$;

create function offline_b1_private.entry_staff_item(ev public.events,a public.event_staff)
returns jsonb language sql stable set search_path='' set timezone='UTC' as $$
  select jsonb_build_object('event_id',ev.id,'organization_id',ev.organization_id,
    'assignment_id',a.id,'staff_user_id',a.staff_user_id,'title',ev.title,
    'starts_at',ev.starts_at,'ends_at',ev.ends_at,'state',ev.state,
    'roster_frozen_at',ev.roster_frozen_at,'opened_at',ev.opened_at,
    'preparation_exists',p.prepared,
    'can_prepare',ev.state in ('DRAFT','OPEN') and offline_b1_private.entry_setup_ready(ev)
      and isfinite(a.assigned_at) and a.assigned_at<=statement_timestamp()
      and ev.roster_frozen_at<=statement_timestamp() and not p.prepared)
  from (select exists(select 1 from offline_b1_private.preparations x
    where x.assignment_id=a.id) as prepared) p;
$$;

-- The original request is keyed per actor, not by mutable event contents.
-- Serialize even an absent receipt; hash collisions only serialize unrelated
-- requests, the unique constraint is the durable authority.
create function public.create_event_v2(p_organization_id uuid,p_request_id uuid,p_title text,
  p_starts_at timestamptz,p_ends_at timestamptz,p_target_year_levels smallint[])
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare actor uuid:=auth.uid(); years smallint[]; payload jsonb;
  receipt offline_b1_private.event_creation_receipts%rowtype;
  ev public.events%rowtype; replay boolean:=false;
begin
  if p_organization_id is null or p_request_id is null then
    raise exception 'Organization and request identifiers required' using errcode='22023';
  end if;
  if not public.hnu_verified_user() then raise exception 'Entry not permitted' using errcode='42501'; end if;
  years:=offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,p_target_year_levels);
  payload:=jsonb_build_object('title',btrim(p_title),'starts_at',p_starts_at,'ends_at',p_ends_at,
    'target_year_levels',years);
  perform pg_advisory_xact_lock(hashtextextended(actor::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.event_creation_receipts r
    where r.creator_id=actor and r.request_id=p_request_id;
  if found then
    -- Authorize the original organization, not a caller-supplied foreign ID.
    perform offline_b1_private.entry_manager_org(receipt.organization_id,false);
    if receipt.organization_id is distinct from p_organization_id
      or receipt.original_payload is distinct from payload then
      raise exception 'Creation request identifier conflicts' using errcode='23505';
    end if;
    replay:=true;
  else
    perform offline_b1_private.entry_manager_org(p_organization_id,true);
    perform 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id for share;
    if not found then raise exception 'Entry creation not permitted' using errcode='42501'; end if;
    insert into public.events(organization_id,created_by,title,starts_at,ends_at,target_year_levels,
      policy_version,state,created_at)
    values(p_organization_id,actor,btrim(p_title),p_starts_at,p_ends_at,years,2,'DRAFT',clock_timestamp())
    returning * into ev;
    insert into offline_b1_private.event_creation_receipts
      (event_id,creator_id,organization_id,request_id,original_payload,created_at)
    values(ev.id,actor,p_organization_id,p_request_id,payload,ev.created_at)
    returning * into receipt;
  end if;
  return jsonb_build_object('policy_version',2,'event_id',receipt.event_id,
    'organization_id',receipt.organization_id,'request_id',receipt.request_id,
    'created_by',receipt.creator_id,'created_at',receipt.created_at,'state','DRAFT','replayed',replay);
end;
$$;

create function public.list_managed_events_v2(p_organization_id uuid,p_limit integer default 100,
  p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare active_org boolean; answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  active_org:=offline_b1_private.entry_manager_org(p_organization_id,false);
  with scoped as (
    select e as ev,e.starts_at,e.id from public.events e join offline_b1_private.event_creation_receipts r on r.event_id=e.id
    where e.organization_id=p_organization_id and e.policy_version=2
  ), page as (
    select s.* from scoped s order by s.starts_at desc,s.id limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'organization_id',p_organization_id,
    'creation_enabled',active_org and exists(select 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id),
    'items',(select coalesce(jsonb_agg(offline_b1_private.entry_event_item(p.ev)
      order by p.starts_at desc,p.id),'[]'::jsonb) from page p),
    'total',(select count(*) from scoped)) into answer;
  return answer;
end;
$$;

create function public.get_managed_event_v2(p_event_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; active_org boolean; head_role boolean; admin_role boolean;
  editable boolean; counts record;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  select o.active into active_org from public.organizations o where o.id=ev.organization_id;
  admin_role:=public.is_platform_admin();
  select exists(select 1 from public.organization_memberships m where m.organization_id=ev.organization_id
    and m.user_id=auth.uid() and m.role='leader' and m.active and active_org) into head_role;
  editable:=active_org and ev.state='DRAFT' and ev.roster_frozen_at is null;
  select * into counts from offline_b1_private.entry_assignment_counts(ev);
  return offline_b1_private.entry_event_item(ev)||jsonb_build_object(
    'actor_id',auth.uid(),'role',case when head_role and admin_role then 'head_admin'
      when admin_role then 'admin' else 'head' end,
    'checkpoints',(select coalesce(jsonb_agg(jsonb_build_object('checkpoint_id',c.id,
      'label',c.label,'direction',c.direction,'sort_order',c.sort_order,
      'opens_at',c.opens_at,'closes_at',c.closes_at) order by c.sort_order,c.id),'[]'::jsonb)
      from public.event_checkpoints c where c.event_id=ev.id),
    'roster_count',case when ev.roster_frozen_at is null then null
      else (select count(*) from public.event_roster r where r.event_id=ev.id) end,
    'active_assignment_count',counts.active_assignment_count,
    'prepared_assignment_count',counts.prepared_assignment_count,
    'capabilities',jsonb_build_object('can_edit',editable,'can_freeze',editable,
      'can_assign',active_org and ev.state in ('DRAFT','OPEN'),
      'can_open',active_org and ev.state='DRAFT' and ev.opened_at is null
        and offline_b1_private.entry_setup_ready(ev)));
end;
$$;

create function public.get_event_roster_v2(p_event_id uuid,p_limit integer default 100,
  p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  if ev.roster_frozen_at is null then raise exception 'Roster is not frozen' using errcode='55000'; end if;
  with page as (
    select r.student_id,r.student_name,r.program_code,r.year_level,r.frozen_at
    from public.event_roster r where r.event_id=ev.id
    order by r.student_id collate "C" limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'event_id',ev.id,
    'total',(select count(*) from public.event_roster r where r.event_id=ev.id),
    'items',(select coalesce(jsonb_agg(to_jsonb(p) order by p.student_id collate "C"),'[]'::jsonb)
      from page p)) into answer;
  return answer;
end;
$$;

create function public.update_draft_event_v2(p_event_id uuid,p_title text,p_starts_at timestamptz,
  p_ends_at timestamptz,p_target_year_levels smallint[])
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; years smallint[];
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.entry_require_editable(ev);
  years:=offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,p_target_year_levels);
  if exists(select 1 from public.event_checkpoints c where c.event_id=ev.id
    and (c.opens_at<p_starts_at or c.closes_at>p_ends_at)) then
    raise exception 'Event schedule would exclude an existing checkpoint' using errcode='22023';
  end if;
  update public.events set title=btrim(p_title),starts_at=p_starts_at,ends_at=p_ends_at,
    target_year_levels=years where id=ev.id;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'state','DRAFT');
end;
$$;

create function public.save_event_checkpoint_v2(p_event_id uuid,p_checkpoint_id uuid,p_mode text,
  p_label text,p_direction text,p_opens_at timestamptz,p_closes_at timestamptz,p_sort_order integer)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; c public.event_checkpoints%rowtype;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.entry_require_editable(ev);
  if p_checkpoint_id is null or p_mode is null or p_mode not in ('create','update')
    or p_label is null or length(btrim(p_label)) not between 2 and 80
    or p_direction is null or p_direction not in ('IN','OUT')
    or p_opens_at is null or p_closes_at is null or not isfinite(p_opens_at) or not isfinite(p_closes_at)
    or p_opens_at>=p_closes_at or p_opens_at<ev.starts_at or p_closes_at>ev.ends_at
    or p_sort_order is null or p_sort_order<0 then
    raise exception 'Invalid checkpoint configuration' using errcode='22023';
  end if;
  if p_mode='create' then
    insert into public.event_checkpoints(id,event_id,label,direction,opens_at,closes_at,sort_order)
      values(p_checkpoint_id,ev.id,btrim(p_label),p_direction,p_opens_at,p_closes_at,p_sort_order)
      returning * into c;
  else
    update public.event_checkpoints x set label=btrim(p_label),direction=p_direction,
      opens_at=p_opens_at,closes_at=p_closes_at,sort_order=p_sort_order
      where x.id=p_checkpoint_id and x.event_id=ev.id returning * into c;
    if not found then raise exception 'Checkpoint not permitted' using errcode='42501'; end if;
  end if;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'checkpoint_id',c.id,
    'label',c.label,'direction',c.direction,'opens_at',c.opens_at,'closes_at',c.closes_at,'sort_order',c.sort_order);
end;
$$;

create function public.delete_event_checkpoint_v2(p_event_id uuid,p_checkpoint_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.entry_require_editable(ev);
  if p_checkpoint_id is null then raise exception 'Checkpoint identifier required' using errcode='22023'; end if;
  delete from public.event_checkpoints c where c.event_id=ev.id and c.id=p_checkpoint_id;
  if not found then raise exception 'Checkpoint not permitted' using errcode='42501'; end if;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'checkpoint_id',p_checkpoint_id,'deleted',true);
end;
$$;

create function public.freeze_event_roster_v2(p_event_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; frozen timestamptz; roster_count bigint;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.entry_require_editable(ev);
  if not offline_b1_private.entry_checkpoints_valid(ev) then
    raise exception 'Cannot freeze without valid checkpoints' using errcode='22023';
  end if;
  frozen:=clock_timestamp();
  insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
    select ev.id,s.student_id,s.full_name,s.program_code,s.year_level,frozen
    from public.students s where s.active and s.program_code='BSIT' and s.year_level=any(ev.target_year_levels);
  get diagnostics roster_count=row_count;
  if roster_count=0 then raise exception 'Cannot freeze an empty eligible roster' using errcode='22023'; end if;
  update public.events set roster_frozen_at=frozen where id=ev.id;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'roster_frozen_at',frozen,'roster_count',roster_count);
end;
$$;

create function public.assign_event_staff_v2(p_event_id uuid,p_staff_user_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; a public.event_staff%rowtype;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  if p_staff_user_id is null then raise exception 'Staff identifier required' using errcode='22023'; end if;
  if ev.state not in ('DRAFT','OPEN') then
    raise exception 'Staff assignment closed for this event state' using errcode='55000';
  end if;
  perform 1 from auth.users u where u.id=p_staff_user_id and u.email_confirmed_at is not null
    and lower(coalesce(u.email,'')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$' for share;
  if not found then raise exception 'Target account is not active verified organization Staff' using errcode='22023'; end if;
  perform 1 from public.organization_memberships m where m.organization_id=ev.organization_id
    and m.user_id=p_staff_user_id and m.role='staff' and m.active for share;
  if not found then raise exception 'Target account is not active verified organization Staff' using errcode='22023'; end if;
  insert into public.event_staff(event_id,staff_user_id,assigned_by)
    values(ev.id,p_staff_user_id,auth.uid()) returning * into a;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'assignment_id',a.id,
    'staff_user_id',a.staff_user_id,'assigned_at',a.assigned_at,'assigned_by',a.assigned_by);
end;
$$;

create function public.open_event_v2(p_event_id uuid,p_acknowledge_no_prepared_staff boolean)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; counts record; opened timestamptz;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  if p_acknowledge_no_prepared_staff is null then raise exception 'Opening acknowledgement required' using errcode='22023'; end if;
  if ev.state<>'DRAFT' or ev.opened_at is not null then
    raise exception 'Only a DRAFT event can be opened' using errcode='55000';
  end if;
  if not offline_b1_private.entry_setup_ready(ev) then
    raise exception 'Event requires a valid frozen nonempty roster and checkpoints' using errcode='22023';
  end if;
  -- The event lock excludes concurrent assignment/preparation/freeze. Existing
  -- revocation takes the assignment row; membership edits take membership rows.
  -- Lock all assignment periods and related current authority rows, not merely
  -- those effective in an earlier snapshot, then count on a fresh snapshot.
  perform a.id from public.event_staff a where a.event_id=ev.id order by a.id for share;
  perform u.id from auth.users u where exists(select 1 from public.event_staff a
    where a.event_id=ev.id and a.staff_user_id=u.id) order by u.id for share;
  perform m.user_id from public.organization_memberships m where m.organization_id=ev.organization_id
    and exists(select 1 from public.event_staff a where a.event_id=ev.id and a.staff_user_id=m.user_id)
    order by m.user_id for share;
  select * into counts from offline_b1_private.entry_assignment_counts(ev);
  if counts.prepared_assignment_count=0 and not p_acknowledge_no_prepared_staff then
    raise exception 'Opening without prepared Staff requires acknowledgement' using errcode='22023';
  end if;
  opened:=clock_timestamp();
  update public.events set state='OPEN',opened_at=opened where id=ev.id;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'event_state','OPEN','opened_at',opened,
    'active_assignment_count',counts.active_assignment_count,'prepared_assignment_count',counts.prepared_assignment_count);
end;
$$;

create function public.list_assigned_events_v2(p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare actor uuid:=auth.uid(); answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  perform 1 from auth.users u where u.id=actor and u.email_confirmed_at is not null
    and lower(coalesce(u.email,'')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$' for share;
  if not found then raise exception 'Entry not permitted' using errcode='42501'; end if;
  -- The page and total use one snapshot of exact effective assignments.
  with scoped as (
    select e as ev,a as assignment,e.starts_at,e.id as event_id
    from public.event_staff a join public.events e on e.id=a.event_id and e.policy_version=2
    join offline_b1_private.event_creation_receipts r on r.event_id=e.id
    join public.organizations o on o.id=e.organization_id and o.active
    join public.organization_memberships m on m.organization_id=o.id and m.user_id=a.staff_user_id
      and m.active and m.role='staff'
    where a.staff_user_id=actor and a.revoked_at is null
  ), page as (
    select * from scoped s order by s.starts_at desc,s.event_id limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'total',(select count(*) from scoped),
    'items',(select coalesce(jsonb_agg(offline_b1_private.entry_staff_item(p.ev,p.assignment)
      order by p.starts_at desc,p.event_id),'[]'::jsonb) from page p)) into answer;
  return answer;
end;
$$;

create function public.get_assigned_event_v2(p_event_id uuid,p_assignment_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; a public.event_staff%rowtype;
begin
  if p_event_id is null or p_assignment_id is null then
    raise exception 'Event and assignment identifiers required' using errcode='22023';
  end if;
  select e.* into ev from public.events e where e.id=p_event_id and e.policy_version=2
    and exists(select 1 from offline_b1_private.event_creation_receipts r where r.event_id=e.id)
    and exists(select 1 from public.event_staff x where x.id=p_assignment_id and x.event_id=e.id
      and x.staff_user_id=auth.uid() and x.revoked_at is null)
    for share of e;
  if not found then raise exception 'Entry not permitted' using errcode='42501'; end if;
  perform public.lock_offline_staff(ev.id,ev.organization_id,p_assignment_id);
  select * into strict a from public.event_staff x where x.id=p_assignment_id;
  return offline_b1_private.entry_staff_item(ev,a)||jsonb_build_object('checkpoints',
    (select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'label',c.label,'direction',c.direction,
      'opens_at',c.opens_at,'closes_at',c.closes_at) order by c.sort_order,c.id),'[]'::jsonb)
      from public.event_checkpoints c where c.event_id=ev.id));
end;
$$;

-- No default role execution, including service_role. Helpers stay private.
revoke all on function offline_b1_private.entry_manager_org(uuid,boolean),
  offline_b1_private.entry_manager_event(uuid,boolean),
  offline_b1_private.entry_require_editable(public.events),
  offline_b1_private.entry_validate_event(text,timestamptz,timestamptz,smallint[]),
  offline_b1_private.entry_checkpoints_valid(public.events),
  offline_b1_private.entry_setup_ready(public.events),
  offline_b1_private.entry_assignment_counts(public.events),
  offline_b1_private.entry_event_item(public.events),
  offline_b1_private.entry_staff_item(public.events,public.event_staff)
from public,anon,authenticated,service_role;

revoke all on function public.list_managed_events_v2(uuid,integer,integer),
  public.get_managed_event_v2(uuid),public.get_event_roster_v2(uuid,integer,integer),
  public.create_event_v2(uuid,uuid,text,timestamptz,timestamptz,smallint[]),
  public.update_draft_event_v2(uuid,text,timestamptz,timestamptz,smallint[]),
  public.save_event_checkpoint_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer),
  public.delete_event_checkpoint_v2(uuid,uuid),public.freeze_event_roster_v2(uuid),
  public.assign_event_staff_v2(uuid,uuid),public.open_event_v2(uuid,boolean),
  public.list_assigned_events_v2(integer,integer),public.get_assigned_event_v2(uuid,uuid)
from public,anon,authenticated,service_role;
grant execute on function public.list_managed_events_v2(uuid,integer,integer),
  public.get_managed_event_v2(uuid),public.get_event_roster_v2(uuid,integer,integer),
  public.create_event_v2(uuid,uuid,text,timestamptz,timestamptz,smallint[]),
  public.update_draft_event_v2(uuid,text,timestamptz,timestamptz,smallint[]),
  public.save_event_checkpoint_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer),
  public.delete_event_checkpoint_v2(uuid,uuid),public.freeze_event_roster_v2(uuid),
  public.assign_event_staff_v2(uuid,uuid),public.open_event_v2(uuid,boolean),
  public.list_assigned_events_v2(integer,integer),public.get_assigned_event_v2(uuid,uuid)
to authenticated;
