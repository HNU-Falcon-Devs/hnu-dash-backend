-- DASH-A4.1-PUBLICATION-001: synthetic, additive publication of original A2 results.
begin;
create table offline_b1_private.a4_enabled_organizations (
  organization_id uuid primary key references public.organizations(id) on delete restrict
);
create table offline_b1_private.a4_event_config (
  event_id uuid primary key references offline_b1_private.a2_events(event_id) on delete restrict,
  grace_days integer not null default 7 check(grace_days between 7 and 30),
  revision bigint not null default 1 check(revision>0)
);
create table offline_b1_private.a4_publications (
  event_id uuid primary key references offline_b1_private.a4_event_config(event_id) on delete restrict
    references offline_b1_private.finalizations_v2(event_id) on delete restrict,
  published_at timestamptz not null check(isfinite(published_at)),
  grace_days integer not null check(grace_days between 7 and 30),
  dispute_deadline timestamptz not null check(isfinite(dispute_deadline)),
  check(dispute_deadline=published_at+make_interval(hours=>grace_days*24))
);
alter table offline_b1_private.a4_enabled_organizations enable row level security;
alter table offline_b1_private.a4_event_config enable row level security;
alter table offline_b1_private.a4_publications enable row level security;

-- All config writes use the same event lock as A2 setup/freeze/finalization.
create function offline_b1_private.a4_config_guard()
returns trigger language plpgsql set search_path='' as $$
declare ev public.events%rowtype;
begin
  if tg_op='DELETE' then
    raise exception 'Publication enrollment immutable' using errcode='42501';
  end if;
  select * into ev from public.events e where e.id=new.event_id for update;
  if not found then raise exception 'Publication unavailable' using errcode='42501'; end if;
  perform offline_b1_private.entry_require_editable(ev);
  if tg_op='INSERT' then
    if new.grace_days<>7 or new.revision<>1 then
      raise exception 'Invalid initial publication configuration' using errcode='22023';
    end if;
  elsif new.event_id is distinct from old.event_id or new.grace_days=old.grace_days
      or new.revision<>old.revision+1 then
    raise exception 'Invalid publication configuration transition' using errcode='55000';
  end if;
  return new;
end;
$$;
create trigger a4_config_guard before insert or update or delete on offline_b1_private.a4_event_config
  for each row execute function offline_b1_private.a4_config_guard();

create function offline_b1_private.a4_publication_guard()
returns trigger language plpgsql set search_path='' set timezone='UTC' as $$
begin
  if tg_op<>'INSERT' then
    raise exception 'Original publication immutable' using errcode='42501';
  end if;
  if not exists(select 1 from offline_b1_private.a4_event_config g
      join offline_b1_private.finalizations_v2 f on f.event_id=g.event_id
      join public.events e on e.id=g.event_id
      where g.event_id=new.event_id and g.grace_days=new.grace_days
        and e.state='FINALIZED' and e.roster_frozen_at is not null
        and e.finalized_at=f.finalized_at and f.finalized_at=new.published_at) then
    raise exception 'Publication requires original finalization' using errcode='55000';
  end if;
  return new;
end;
$$;
create trigger a4_publication_guard before insert or update or delete on offline_b1_private.a4_publications
  for each row execute function offline_b1_private.a4_publication_guard();

create or replace function public.create_event_obligations_v2(p_organization_id uuid,p_request_id uuid,p_title text,
  p_starts_at timestamptz,p_ends_at timestamptz,p_audience jsonb)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare actor uuid:=auth.uid(); years smallint[]; payload jsonb; audience jsonb;
  receipt offline_b1_private.event_creation_receipts%rowtype;
  ev public.events%rowtype; replay boolean:=false;
begin
  if p_organization_id is null or p_request_id is null then
    raise exception 'Organization and request identifiers required' using errcode='22023';
  end if;
  if not public.hnu_verified_user() then raise exception 'Entry not permitted' using errcode='42501'; end if;
  audience:=offline_b1_private.a2_audience(p_audience);
  perform offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,array[1]::smallint[]);
  payload:=jsonb_build_object('title',btrim(p_title),'starts_at',p_starts_at,'ends_at',p_ends_at,
    'obligation_version',2,'audience',audience);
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
    perform 1 from offline_b1_private.a2_enabled_organizations g where g.organization_id=p_organization_id for share;
    if not found then raise exception 'Obligation creation not permitted' using errcode='42501'; end if;
    years:=offline_b1_private.a2_years(audience,offline_b1_private.a2_population_json(p_organization_id));
    insert into public.events(organization_id,created_by,title,starts_at,ends_at,target_year_levels,
      policy_version,state,created_at)
    values(p_organization_id,actor,btrim(p_title),p_starts_at,p_ends_at,years,2,'DRAFT',clock_timestamp())
    returning * into ev;
    insert into offline_b1_private.event_creation_receipts
      (event_id,creator_id,organization_id,request_id,original_payload,created_at)
    values(ev.id,actor,p_organization_id,p_request_id,payload,ev.created_at)
    returning * into receipt;
    insert into offline_b1_private.a2_events(event_id,audience) values(ev.id,audience);
    -- Gate is sampled only for the first successful creation, not replay.
    perform 1 from offline_b1_private.a4_enabled_organizations g
      where g.organization_id=p_organization_id for share;
    if found then
      insert into offline_b1_private.a4_event_config(event_id) values(ev.id);
    end if;
  end if;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',receipt.event_id,
    'organization_id',receipt.organization_id,'request_id',receipt.request_id,
    'created_by',receipt.creator_id,'created_at',receipt.created_at,'state','DRAFT','replayed',replay);
end;
$$;

create or replace function offline_b1_private.a2_candidate(ev public.events)
returns jsonb language plpgsql stable set search_path='' set timezone='UTC' as $$
declare candidate jsonb;
begin
  with config as materialized (
    select a.audience,offline_b1_private.a2_population_json(ev.organization_id) as population
    from offline_b1_private.a2_events a where a.event_id=ev.id
  ), member_rows as materialized (
    select m.user_id,m.role,m.revision
    from public.organization_memberships m
    where m.organization_id=ev.organization_id and m.active and m.role in ('leader','staff')
    order by m.user_id limit 10001
  ), member_identity as materialized (
    select m.user_id,m.role,m.revision,p.student_id as profile_student_id,
      membership_private.valid_email(u.email) as email,u.email_confirmed_at
    from member_rows m left join auth.users u on u.id=m.user_id
    left join public.profiles p on p.user_id=m.user_id
    where (select count(*) from member_rows)<=10000
  ), auth_counts as materialized (
    -- Count all normalized matches, including unconfirmed accounts, in the
    -- same statement snapshot; no per-officer full Auth table count.
    select e.email,count(*) as n
    from (select distinct i.email from member_identity i where i.email is not null) e
    join auth.users x on membership_private.normalized(x.email)=e.email
    group by e.email
  ), officer_rows as materialized (
    select m.user_id,m.role,m.revision,m.profile_student_id,m.email,s.student_id,
      case when m.email_confirmed_at is null or m.email is null then 'unverified'
        when coalesce(a.n,0)<>1 then 'ambiguous_auth'
        when s.student_id is null then 'no_active_roster_match'
        when m.profile_student_id is distinct from s.student_id then 'unlinked_or_conflicting_profile'
        else 'resolved' end as resolution
    from member_identity m left join auth_counts a on a.email=m.email
    left join public.students s on s.institutional_email=m.email and s.active
  ), candidates as materialized (
    select s.student_id,s.full_name as student_name,s.program_code,s.year_level,
      case when o.user_id is null then 'regular' else 'officer' end as category
    from public.students s cross join config f
    left join officer_rows o on o.student_id=s.student_id and o.resolution='resolved'
    where (select count(*) from member_rows)<=10000 and s.active and not exists(select 1 from officer_rows u where u.resolution<>'resolved' and (u.student_id=s.student_id or u.profile_student_id=s.student_id))
      and f.population @> jsonb_build_array(jsonb_build_object('program_code',s.program_code,'year_level',s.year_level))
      and case when o.user_id is not null then
        f.audience->'officer'->>'mode'='all_eligible'
        or (f.audience->'officer'->>'mode'='selected' and f.audience->'officer'->'pairs' @>
          jsonb_build_array(jsonb_build_object('program_code',s.program_code,'year_level',s.year_level)))
      else f.audience->'regular'->>'mode'='selected' and f.audience->'regular'->'pairs' @>
          jsonb_build_array(jsonb_build_object('program_code',s.program_code,'year_level',s.year_level)) end
    order by s.student_id collate "C" limit 10001
  ), rules as materialized (
    select c.id as checkpoint_id,c.label,c.direction,c.sort_order,c.opens_at,c.closes_at,
      r.regular_required,r.regular_rate_centavos,r.officer_required,r.officer_rate_centavos
    from public.event_checkpoints c left join offline_b1_private.a2_checkpoint_rules r
      on r.event_id=c.event_id and r.checkpoint_id=c.id
    where c.event_id=ev.id order by c.sort_order,c.id limit 65
  )
  select jsonb_build_object('event_id',ev.id,'organization_id',ev.organization_id,'title',ev.title,
    'starts_at',ev.starts_at,'ends_at',ev.ends_at,'audience',f.audience,'population',f.population,
    'active_officer_count',(select count(*) from member_rows),
    'officers',(select coalesce(jsonb_agg(to_jsonb(o) order by o.user_id),'[]'::jsonb) from officer_rows o),
    'participants',(select coalesce(jsonb_agg(to_jsonb(c) order by c.student_id collate "C"),'[]'::jsonb) from candidates c),
    'checkpoints',(select coalesce(jsonb_agg(to_jsonb(c) order by c.sort_order,c.checkpoint_id),'[]'::jsonb) from rules c))
    || coalesce((select jsonb_build_object('publication_grace',jsonb_build_object(
      'days',g.grace_days,'revision',g.revision))
      from offline_b1_private.a4_event_config g where g.event_id=ev.id),'{}'::jsonb)
  into candidate from config f;
  if candidate is null then raise exception 'Obligation contract unavailable' using errcode='42501'; end if;
  perform offline_b1_private.a2_years(candidate->'audience',candidate->'population');
  if (candidate->>'active_officer_count')::bigint>10000 or jsonb_array_length(candidate->'participants')>10000
    or jsonb_array_length(candidate->'checkpoints')>64 then
    raise exception 'Obligation setup exceeds synthetic limits' using errcode='22023';
  end if;
  return candidate;
end;
$$;

create or replace function offline_b1_private.finalize_with_obligations(p_event_id uuid,p_a2 boolean)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; f offline_b1_private.finalizations_v2%rowtype;
  n bigint; w bigint; actual bigint; cp_count integer; replay boolean:=false;
begin
  ev:=offline_b1_private.lock_manager_v2(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,p_a2);
  select * into f from offline_b1_private.finalizations_v2 x where x.event_id=ev.id;
  if found then
    if ev.state<>'FINALIZED' then raise exception 'Incomplete successor finalization' using errcode='55000'; end if;
    replay:=true;
  else
    if ev.state<>'SYNCING' or ev.closed_at is null or ev.roster_frozen_at is null
      or not offline_b1_private.ready_v2(ev.id)
      or not exists(select 1 from offline_b1_private.confirmations_v2 c where c.event_id=ev.id) then
      raise exception 'Successor finalization requires sealed confirmed reconciliation' using errcode='55000';
    end if;
    select count(*) into n from public.event_roster r where r.event_id=ev.id;
    select count(*)::integer into cp_count from public.event_checkpoints c where c.event_id=ev.id;
    select count(*) into w from offline_b1_private.winners_v2 c where c.event_id=ev.id;
    if n=0 or cp_count=0 then raise exception 'Frozen roster and checkpoints required' using errcode='22023'; end if;
    if p_a2 and not offline_b1_private.a2_snapshot_complete(ev.id) then
      raise exception 'Incomplete obligation snapshot' using errcode='55000'; end if;
    insert into offline_b1_private.finalizations_v2 values(ev.id,clock_timestamp(),auth.uid(),w,n) returning * into f;
    insert into public.attendance_scans(scan_id,event_id,checkpoint_id,student_id,submitted_by,received_at,
      outcome,source,successor_capture_id)
      select gen_random_uuid(),win.event_id,win.checkpoint_id,win.student_id,p.staff_user_id,win.received_at,
        'accepted','offline_v2',win.capture_id
      from offline_b1_private.winners_v2 win join offline_b1_private.preparations p on p.id=win.preparation_id
      where win.event_id=ev.id;
    get diagnostics actual=row_count;
    if actual<>w then raise exception 'Winner materialization count mismatch' using errcode='55000'; end if;
    if p_a2 then
      insert into public.attendance_records(event_id,student_id,status,required_checkpoint_count,accepted_checkpoint_count,obligation_version,assessed_centavos)
        select c.event_id,c.student_id,case when c.required_count=0 then 'NOT_REQUIRED'
          when c.accepted_count=c.required_count then 'PRESENT' when c.accepted_count=0 then 'ABSENT' else 'INCOMPLETE' end,
          c.required_count,c.accepted_count,2,c.assessed_centavos
        from offline_b1_private.a2_result_counts c where c.event_id=ev.id;
    else
    insert into public.attendance_records(event_id,student_id,status,required_checkpoint_count,accepted_checkpoint_count)
      select ev.id,r.student_id,case when coalesce(s.n,0)=cp_count then 'PRESENT'
        when coalesce(s.n,0)=0 then 'ABSENT' else 'INCOMPLETE' end,
        cp_count,coalesce(s.n,0)::integer
      from public.event_roster r
      left join (select a.student_id,count(*) n from public.attendance_scans a
        where a.event_id=ev.id and a.source='offline_v2' group by a.student_id) s on s.student_id=r.student_id
      where r.event_id=ev.id;
    end if;
    get diagnostics actual=row_count;
    if actual<>n then raise exception 'Finalized result count mismatch' using errcode='55000'; end if;
    update public.events e set state='FINALIZED',finalized_at=f.finalized_at,finalized_by=f.finalized_by where e.id=ev.id;
    if p_a2 then
      insert into offline_b1_private.a4_publications(event_id,published_at,grace_days,dispute_deadline)
        select ev.id,f.finalized_at,g.grace_days,
          f.finalized_at+make_interval(hours=>g.grace_days*24)
        from offline_b1_private.a4_event_config g where g.event_id=ev.id;
    end if;
  end if;
  return to_jsonb(f)||jsonb_build_object('policy_version',2,'event_state','FINALIZED','replayed',replay);
end;
$$;

-- Separate narrow projection preserves the existing A2 manager response.
create function public.get_event_publication_grace_v1(p_event_id uuid)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; g offline_b1_private.a4_event_config%rowtype;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  select * into g from offline_b1_private.a4_event_config c where c.event_id=ev.id;
  if not found then raise exception 'Publication unavailable' using errcode='42501'; end if;
  return jsonb_build_object('event_id',g.event_id,'grace_days',g.grace_days,'revision',g.revision::text);
end;
$$;
create function public.set_event_publication_grace_v1(p_event_id uuid,p_grace_days integer,p_expected_revision bigint)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; g offline_b1_private.a4_event_config%rowtype;
begin
  if p_grace_days is null or p_grace_days not between 7 and 30
    or p_expected_revision is null or p_expected_revision<1 then
    raise exception 'Invalid publication configuration' using errcode='22023';
  end if;
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  select * into g from offline_b1_private.a4_event_config c where c.event_id=ev.id;
  if not found then raise exception 'Publication unavailable' using errcode='42501'; end if;
  perform offline_b1_private.entry_require_editable(ev);
  if g.grace_days<>p_grace_days then
    if g.revision<>p_expected_revision then
      raise exception 'Stale publication configuration' using errcode='55000';
    end if;
    update offline_b1_private.a4_event_config c set grace_days=p_grace_days,revision=g.revision+1
      where c.event_id=ev.id returning * into g;
  end if;
  return jsonb_build_object('event_id',g.event_id,'grace_days',g.grace_days,'revision',g.revision::text);
end;
$$;

-- STABLE invoker helper, called inside the definer read's statement snapshot.
-- Count all normalized matches, including unconfirmed accounts; no stale profile trust.
create function offline_b1_private.a4_current_student()
returns text language sql stable set search_path='' as $$
  select s.student_id
  from auth.users u
  join public.profiles p on p.user_id=u.id
  join public.students s on s.student_id=p.student_id and s.active
    and s.institutional_email=membership_private.valid_email(u.email)
  where u.id=auth.uid() and u.email_confirmed_at is not null
    and membership_private.valid_email(u.email) is not null
    and (select count(*) from auth.users x
      where membership_private.normalized(x.email)=s.institutional_email)=1;
$$;
-- Private original projection, no raw receipt/identity fields.
create view offline_b1_private.a4_original_results with (security_invoker=true) as
select r.student_id,e.id as event_id,e.title,e.organization_id,o.name as organization_name,
  p.published_at,f.finalized_at,p.dispute_deadline,r.status,a.category,
  r.required_checkpoint_count,r.accepted_checkpoint_count,r.assessed_centavos
from offline_b1_private.a4_publications p
join offline_b1_private.finalizations_v2 f on f.event_id=p.event_id
join public.events e on e.id=p.event_id and e.state='FINALIZED'
join public.organizations o on o.id=e.organization_id
join public.attendance_records r on r.event_id=e.id and r.obligation_version=2
join offline_b1_private.a2_participants a on a.event_id=r.event_id and a.student_id=r.student_id;

create function public.list_my_published_attendance_v1(p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  if current_setting('transaction_isolation')<>'read committed' then
    raise exception 'Unsupported transaction isolation' using errcode='55000';
  end if;
  if p_limit is null or p_limit not between 1 and 100 or p_offset is null or p_offset<0 then
    raise exception 'Invalid publication page' using errcode='22023';
  end if;
  with caller as materialized (select offline_b1_private.a4_current_student() as sid),
  page as materialized (
    select r.* from offline_b1_private.a4_original_results r cross join caller c
      where r.student_id=c.sid order by r.published_at desc,r.event_id desc limit p_limit offset p_offset
  )
  select case when c.sid is null then null else
    (select coalesce(jsonb_agg(to_jsonb(q)-'student_id' order by q.published_at desc,q.event_id desc),'[]'::jsonb)
      from page q) end into result from caller c;
  if result is null then raise exception 'Published attendance unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

create function public.get_my_published_attendance_v1(p_event_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  if current_setting('transaction_isolation')<>'read committed' then
    raise exception 'Unsupported transaction isolation' using errcode='55000';
  end if;
  with caller as materialized (select offline_b1_private.a4_current_student() as sid),
  own as materialized (
    select r.* from offline_b1_private.a4_original_results r cross join caller c
      where r.student_id=c.sid and r.event_id=p_event_id
  ), slots as materialized (
    select c.id as checkpoint_id,c.label as checkpoint_label,c.direction as checkpoint_direction,
      c.sort_order as checkpoint_sort_order,o.required,o.rate_centavos,
      s.scan_id is not null as accepted_evidence,
      case when o.required and s.scan_id is null then o.rate_centavos else 0 end as missed_centavos
    from own r join offline_b1_private.a2_obligations o on o.event_id=r.event_id and o.student_id=r.student_id
    join public.event_checkpoints c on c.event_id=o.event_id and c.id=o.checkpoint_id
    left join public.attendance_scans s on s.event_id=o.event_id and s.student_id=o.student_id
      and s.checkpoint_id=o.checkpoint_id and s.outcome='accepted' and s.source='offline_v2'
    order by c.sort_order,c.id limit 65
  )
  select (to_jsonb(r)-'student_id')||jsonb_build_object('checkpoints',
    (select jsonb_agg(to_jsonb(q) order by q.checkpoint_sort_order,q.checkpoint_id) from slots q))
    into result from own r where (select count(*) from slots) between 1 and 64;
  if result is null then raise exception 'Published attendance unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

revoke all on offline_b1_private.a4_enabled_organizations,offline_b1_private.a4_event_config,
  offline_b1_private.a4_publications,offline_b1_private.a4_original_results
  from public,anon,authenticated,service_role;
revoke all on function offline_b1_private.a4_config_guard(),offline_b1_private.a4_publication_guard(),
  offline_b1_private.a4_current_student() from public,anon,authenticated,service_role;
revoke all on function public.get_event_publication_grace_v1(uuid),
  public.set_event_publication_grace_v1(uuid,integer,bigint),
  public.list_my_published_attendance_v1(integer,integer),
  public.get_my_published_attendance_v1(uuid) from public,anon,authenticated,service_role;
grant execute on function public.get_event_publication_grace_v1(uuid),
  public.set_event_publication_grace_v1(uuid,integer,bigint),
  public.list_my_published_attendance_v1(integer,integer),
  public.get_my_published_attendance_v1(uuid) to authenticated;
commit;
