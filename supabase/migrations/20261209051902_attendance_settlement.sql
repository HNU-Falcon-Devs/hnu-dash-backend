-- DASH-A4.4: record external full settlements, never process payments.
begin;
create table offline_b1_private.a44_settlement_grants (
  organization_id uuid not null,
  user_id uuid not null,
  revision bigint not null check(revision>0),
  membership_revision bigint not null check(membership_revision>0),
  head_revision bigint not null check(head_revision>0),
  active boolean not null,
  target_student_id text not null references public.students(student_id) on delete restrict,
  actor_id uuid not null references auth.users(id) on delete restrict,
  actor_student_id text not null references public.students(student_id) on delete restrict,
  request_id uuid not null,
  recorded_at timestamptz not null check(isfinite(recorded_at)),
  primary key(organization_id,user_id,revision),
  unique(actor_id,request_id),
  foreign key(organization_id,user_id) references public.organization_memberships(organization_id,user_id) on delete restrict,
  check(actor_id<>user_id and (not active or actor_student_id<>target_student_id))
);
create table offline_b1_private.a44_settlements (
  event_id uuid not null references offline_b1_private.a43_locks(event_id) on delete restrict,
  student_id text not null,
  revision bigint not null check(revision>0),
  action text not null check(action in ('record','reverse')),
  reversed_revision bigint,
  amount_centavos bigint not null check(amount_centavos between 1 and 64000000),
  assessment_revision integer not null check(assessment_revision>=0),
  external_reference text check(external_reference is null or
    (length(btrim(external_reference,E' \t\r\n')) between 1 and 160 and octet_length(external_reference)<=640)),
  reason text,
  organization_id uuid not null references public.organizations(id) on delete restrict,
  season_id uuid not null,
  season_revision bigint not null,
  schedule_revision bigint not null,
  actor_id uuid not null references auth.users(id) on delete restrict,
  actor_student_id text not null references public.students(student_id) on delete restrict,
  authority_token text not null check(authority_token ~ '^(head:[1-9][0-9]*|delegate:[1-9][0-9]*:[1-9][0-9]*)$'),
  request_id uuid not null,
  recorded_at timestamptz not null check(isfinite(recorded_at)),
  primary key(event_id,student_id,revision),
  unique(actor_id,request_id),
  unique(event_id,student_id,reversed_revision),
  foreign key(event_id,student_id) references offline_b1_private.a2_participants(event_id,student_id) on delete restrict,
  foreign key(event_id,student_id,reversed_revision)
    references offline_b1_private.a44_settlements(event_id,student_id,revision) on delete restrict,
  foreign key(season_id,season_revision) references offline_b1_private.a43_seasons(season_id,revision) on delete restrict,
  foreign key(season_id,organization_id,schedule_revision)
    references offline_b1_private.a43_schedules(season_id,organization_id,revision) on delete restrict,
  check(student_id<>actor_student_id),
  check((action='record' and revision%2=1 and reversed_revision is null and reason is null)
    or (action='reverse' and revision%2=0 and reversed_revision is not null
      and reversed_revision=revision-1 and authority_token like 'head:%'
      and external_reference is null and offline_b1_private.a42_reason_ok(reason)))
);
alter table offline_b1_private.a44_settlement_grants enable row level security;
alter table offline_b1_private.a44_settlements enable row level security;
create trigger a44_grants_immutable before update or delete or truncate on offline_b1_private.a44_settlement_grants
  for each statement execute function offline_b1_private.a43_immutable();
create trigger a44_settlements_immutable before update or delete or truncate on offline_b1_private.a44_settlements
  for each statement execute function offline_b1_private.a43_immutable();

-- Also enforce the contiguous chain at the private insert boundary. The
-- RPC already holds the event lock; this guards future private writers.
create function offline_b1_private.a44_chain_guard() returns trigger
language plpgsql set search_path='' as $$
declare ev public.events%rowtype; prior offline_b1_private.a44_settlements%rowtype; assessment jsonb;
begin
  ev:=offline_b1_private.a42_event_lock(new.event_id);
  select * into prior from offline_b1_private.a44_settlements x
    where x.event_id=new.event_id and x.student_id=new.student_id order by x.revision desc limit 1;
  assessment:=offline_b1_private.a42_projection(new.event_id,new.student_id,false)->'effective';
  if new.organization_id<>ev.organization_id or new.revision<>coalesce(prior.revision,0)+1
    or assessment is null or new.assessment_revision is distinct from (assessment->>'revision')::integer
    or (new.action='record' and (prior.action='record' or new.amount_centavos is distinct from
      (assessment->>'assessed_centavos')::bigint))
    or (new.action='reverse' and (prior.action is distinct from 'record'
      or new.reversed_revision is distinct from prior.revision or new.amount_centavos is distinct from prior.amount_centavos)) then
    raise exception 'Invalid settlement history transition' using errcode='55000';
  end if;
  return new;
end;
$$;
create trigger a44_chain_guard before insert on offline_b1_private.a44_settlements
  for each row execute function offline_b1_private.a44_chain_guard();

-- Independent capability. A grant is bound to membership revision AND exact
-- linked identity; relinking a user cannot revive a different student's grant.
create function offline_b1_private.a44_authority(p_org uuid,p_user uuid)
returns text language sql stable set search_path='' as $$
  select case when m.active and m.role='leader' then 'head:'||m.revision::text
    when m.active and m.role='staff' and g.active and g.membership_revision=m.revision
      and g.target_student_id=offline_b1_private.a42_identity(p_user)
      then 'delegate:'||m.revision::text||':'||g.revision::text end
  from public.organizations o
  join public.organization_memberships m on m.organization_id=o.id and m.user_id=p_user
  left join lateral (select x.* from offline_b1_private.a44_settlement_grants x
    where x.organization_id=o.id and x.user_id=p_user order by x.revision desc limit 1) g on true
  where o.id=p_org and o.active and offline_b1_private.a42_identity(p_user) is not null;
$$;
create function offline_b1_private.a44_nonself(p_event uuid,p_student text,p_user uuid)
returns boolean language sql stable set search_path='' as $$
  select coalesce(offline_b1_private.a42_identity(p_user)<>p_student,false)
    and not exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=p_event
      and d.student_id=p_student and d.actor_id=p_user);
$$;
create function offline_b1_private.a44_lock_authority(p_org uuid,p_user uuid)
returns text language plpgsql volatile set search_path='' as $$
declare token text;
begin
  perform 1 from public.organizations o where o.id=p_org and o.active for share;
  if not found then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  perform offline_b1_private.a42_lock_identity(p_user);
  perform 1 from public.organization_memberships m where m.organization_id=p_org and m.user_id=p_user for share;
  token:=offline_b1_private.a44_authority(p_org,p_user);
  if token is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  return token;
end;
$$;
create function public.get_settlement_grant_v1(p_organization_id uuid,p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select jsonb_build_object('organization_id',o.id,'user_id',m.user_id,
    'head_revision',h.revision::text,'membership_revision',m.revision::text,
    'revision',coalesce(g.revision,0)::text,'designated',coalesce(g.active,false),
    'active',coalesce(g.active and g.membership_revision=m.revision and m.active and m.role='staff'
      and g.target_student_id=offline_b1_private.a42_identity(m.user_id),false))
    into result from public.organizations o
    join public.organization_memberships h on h.organization_id=o.id and h.user_id=auth.uid() and h.active and h.role='leader'
    join public.organization_memberships m on m.organization_id=o.id and m.user_id=p_user_id
    left join lateral (select x.* from offline_b1_private.a44_settlement_grants x where x.organization_id=o.id
      and x.user_id=m.user_id order by x.revision desc limit 1) g on true
    where o.id=p_organization_id and o.active and m.user_id<>h.user_id
      and offline_b1_private.a42_identity(h.user_id) is not null;
  if result is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  return result;
end;
$$;
create function public.set_settlement_grant_v1(p_organization_id uuid,p_user_id uuid,p_active boolean,
  p_expected_head_revision bigint,p_expected_membership_revision bigint,p_expected_revision bigint,p_request_id uuid)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); token text; sid text; target_sid text; member_row public.organization_memberships%rowtype;
  prior offline_b1_private.a44_settlement_grants%rowtype; receipt offline_b1_private.a44_settlement_grants%rowtype;
  replay boolean:=false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_request_id is null or p_user_id is null or p_active is null
    or p_expected_head_revision is null or p_expected_head_revision<1
    or p_expected_membership_revision is null or p_expected_membership_revision<1
    or p_expected_revision is null or p_expected_revision<0 then
    raise exception 'Invalid settlement request' using errcode='22023';
  end if;
  if uid=p_user_id or coalesce(offline_b1_private.a44_authority(p_organization_id,uid) like 'head:%',false)=false then
    raise exception 'Settlement unavailable' using errcode='42501';
  end if;
  perform 1 from public.organizations o where o.id=p_organization_id and o.active for update;
  if not found then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  token:=offline_b1_private.a43_lock_scope(p_organization_id,uid,false,true);
  sid:=offline_b1_private.a42_identity(uid);
  if not exists(select 1 from public.organization_memberships m where m.organization_id=p_organization_id
    and m.user_id=p_user_id and (not p_active or (m.active and m.role='staff'))) then
    raise exception 'Settlement unavailable' using errcode='42501';
  end if;
  if p_active then
    if offline_b1_private.a42_identity(p_user_id) is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
    target_sid:=offline_b1_private.a42_lock_identity(p_user_id);
    if target_sid=sid then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  end if;
  select * into member_row from public.organization_memberships m where m.organization_id=p_organization_id
    and m.user_id=p_user_id for share;
  if not found or (p_active and (not member_row.active or member_row.role<>'staff')) then
    raise exception 'Settlement unavailable' using errcode='42501';
  end if;
  if token<>('head:'||p_expected_head_revision::text) or member_row.revision<>p_expected_membership_revision then
    raise exception 'Stale settlement authority' using errcode='55000';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('a44-grant:'||uid::text||':'||p_request_id::text,0));
  select * into prior from offline_b1_private.a44_settlement_grants x where x.organization_id=p_organization_id
    and x.user_id=p_user_id order by x.revision desc limit 1;
  select * into receipt from offline_b1_private.a44_settlement_grants x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.organization_id<>p_organization_id or receipt.user_id<>p_user_id or receipt.active<>p_active
      or receipt.revision<>p_expected_revision+1 or receipt.membership_revision<>p_expected_membership_revision
      or receipt.head_revision<>p_expected_head_revision then raise exception 'Settlement request conflicts' using errcode='23505'; end if;
    if receipt.revision is distinct from prior.revision or receipt.actor_student_id<>sid
      or (p_active and receipt.target_student_id is distinct from target_sid) then
      raise exception 'Stale settlement authority' using errcode='55000';
    end if;
    replay:=true;
  else
    if coalesce(prior.revision,0)<>p_expected_revision then raise exception 'Stale settlement revision' using errcode='55000'; end if;
    if (p_active and coalesce(prior.active and prior.membership_revision=member_row.revision
        and prior.target_student_id=target_sid,false))
      or (not p_active and not coalesce(prior.active,false)) then
      raise exception 'Settlement grant unchanged' using errcode='55000';
    end if;
    if not p_active then target_sid:=prior.target_student_id; end if;
    insert into offline_b1_private.a44_settlement_grants(organization_id,user_id,revision,membership_revision,head_revision,
      active,target_student_id,actor_id,actor_student_id,request_id,recorded_at)
      values(p_organization_id,p_user_id,p_expected_revision+1,member_row.revision,p_expected_head_revision,
        p_active,target_sid,uid,sid,p_request_id,clock_timestamp()) returning * into receipt;
  end if;
  if offline_b1_private.a44_authority(p_organization_id,uid) is distinct from token
    or offline_b1_private.a42_identity(uid) is distinct from sid
    or (p_active and offline_b1_private.a42_identity(p_user_id) is distinct from target_sid) then
    raise exception 'Settlement unavailable' using errcode='42501';
  end if;
  return (to_jsonb(receipt)-'actor_student_id'-'target_student_id')||jsonb_build_object(
    'revision',receipt.revision::text,'membership_revision',receipt.membership_revision::text,
    'head_revision',receipt.head_revision::text,'replayed',replay);
end;
$$;

create function offline_b1_private.a44_receipt(s offline_b1_private.a44_settlements)
returns jsonb language sql stable set search_path='' as $$
  select (to_jsonb(s)-'actor_student_id')||jsonb_build_object('revision',s.revision::text,
    'reversed_revision',s.reversed_revision::text,'season_revision',s.season_revision::text,
    'schedule_revision',s.schedule_revision::text);
$$;
-- A single append operation, explicit record versus reversal payloads.
-- The event row serializes all attendance corrections and receipt transitions.
create function public.write_attendance_settlement_v1(p_event_id uuid,p_student_id text,p_action text,
  p_amount_centavos bigint,p_external_reference text,p_reversed_revision bigint,p_reason text,
  p_expected_assessment_revision integer,p_expected_settlement_revision bigint,p_authority_token text,
  p_season_id uuid,p_expected_season_revision bigint,p_expected_schedule_revision bigint,p_request_id uuid)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); ev public.events%rowtype; token text; sid text;
  season offline_b1_private.a43_seasons%rowtype; schedule offline_b1_private.a43_schedules%rowtype;
  prior offline_b1_private.a44_settlements%rowtype; receipt offline_b1_private.a44_settlements%rowtype;
  assessment jsonb; admitted timestamptz; net_amount bigint; replay boolean:=false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_event_id is null or p_student_id is null or p_student_id !~ '^[A-Za-z0-9-]{1,64}$'
    or p_action is null or p_action not in ('record','reverse')
    or p_expected_assessment_revision is null or p_expected_assessment_revision<0
    or p_expected_settlement_revision is null or p_expected_settlement_revision<0
    or p_authority_token is null or length(p_authority_token)>100
    or p_season_id is null or p_expected_season_revision is null or p_expected_season_revision<1
    or p_expected_schedule_revision is null or p_expected_schedule_revision<1 or p_request_id is null
    or (p_action='record' and (p_amount_centavos is null or p_amount_centavos not between 1 and 64000000
      or p_reversed_revision is not null or p_reason is not null
      or (p_external_reference is not null and (length(btrim(p_external_reference,E' \t\r\n')) not between 1 and 160
        or octet_length(p_external_reference)>640))))
    or (p_action='reverse' and (p_amount_centavos is not null or p_external_reference is not null
      or p_reversed_revision is null or p_reversed_revision<1 or not offline_b1_private.a42_reason_ok(p_reason))) then
    raise exception 'Invalid settlement request' using errcode='22023';
  end if;
  if not exists(select 1 from public.events e join offline_b1_private.a43_locks l on l.event_id=e.id
    join offline_b1_private.a4_original_results x on x.event_id=e.id and x.student_id=p_student_id
    where e.id=p_event_id and e.state='FINALIZED'
      and offline_b1_private.a44_nonself(e.id,p_student_id,uid)
      and offline_b1_private.a44_authority(e.organization_id,uid) is not null
      and (p_action='record' or offline_b1_private.a44_authority(e.organization_id,uid) like 'head:%')) then
    raise exception 'Settlement unavailable' using errcode='42501';
  end if;
  ev:=offline_b1_private.a42_event_lock(p_event_id);
  perform offline_b1_private.a43_season_fence(false);
  token:=offline_b1_private.a44_lock_authority(ev.organization_id,uid);
  sid:=offline_b1_private.a42_identity(uid);
  if not offline_b1_private.a44_nonself(ev.id,p_student_id,uid)
    or not offline_b1_private.a43_locked(ev.id) or (p_action='reverse' and token not like 'head:%') then
    raise exception 'Settlement unavailable' using errcode='42501';
  end if;
  if token<>p_authority_token then raise exception 'Stale settlement authority' using errcode='55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('a44-write:'||uid::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.a44_settlements x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.event_id<>ev.id or receipt.student_id<>p_student_id or receipt.action<>p_action
      or receipt.revision<>p_expected_settlement_revision+1 or receipt.assessment_revision<>p_expected_assessment_revision
      or receipt.season_id<>p_season_id or receipt.season_revision<>p_expected_season_revision
      or receipt.schedule_revision<>p_expected_schedule_revision
      or receipt.reversed_revision is distinct from p_reversed_revision
      or receipt.external_reference is distinct from p_external_reference or receipt.reason is distinct from p_reason
      or (p_action='record' and receipt.amount_centavos<>p_amount_centavos) then
      raise exception 'Settlement request conflicts' using errcode='23505';
    end if;
    if receipt.authority_token<>token or receipt.actor_student_id<>sid then raise exception 'Stale settlement authority' using errcode='55000'; end if;
    replay:=true;
  else
    select * into prior from offline_b1_private.a44_settlements x where x.event_id=ev.id and x.student_id=p_student_id
      order by x.revision desc limit 1;
    if coalesce(prior.revision,0)<>p_expected_settlement_revision then raise exception 'Stale settlement revision' using errcode='55000'; end if;
    assessment:=offline_b1_private.a42_projection(ev.id,p_student_id,false)->'effective';
    if assessment is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
    if (assessment->>'revision')::integer<>p_expected_assessment_revision then raise exception 'Stale assessment revision' using errcode='55000'; end if;
    if p_action='record' then
      if prior.action='record' then raise exception 'Settlement already recorded' using errcode='55000'; end if;
      net_amount:=(assessment->>'assessed_centavos')::bigint;
      if net_amount<=0 or net_amount<>p_amount_centavos then raise exception 'Settlement amount mismatch' using errcode='55000'; end if;
    else
      if prior.action is distinct from 'record' or prior.revision is distinct from p_reversed_revision then
        raise exception 'Settlement reversal unavailable' using errcode='55000';
      end if;
      net_amount:=prior.amount_centavos;
    end if;
    select * into season from offline_b1_private.a43_seasons x order by x.revision desc limit 1;
    select * into schedule from offline_b1_private.a43_schedules x where x.season_id=p_season_id
      and x.organization_id=ev.organization_id order by x.revision desc limit 1;
    if season.season_id is distinct from p_season_id or season.revision is distinct from p_expected_season_revision
      or schedule.revision is distinct from p_expected_schedule_revision then raise exception 'Stale settlement revision' using errcode='55000'; end if;
    admitted:=clock_timestamp();
    if season.closed or admitted<season.starts_at or admitted>=season.ends_at
      or admitted<schedule.starts_at or admitted>=schedule.ends_at then raise exception 'Settlement period unavailable' using errcode='55000'; end if;
    insert into offline_b1_private.a44_settlements(event_id,student_id,revision,action,reversed_revision,
      amount_centavos,assessment_revision,external_reference,reason,organization_id,season_id,season_revision,
      schedule_revision,actor_id,actor_student_id,authority_token,request_id,recorded_at)
      values(ev.id,p_student_id,p_expected_settlement_revision+1,p_action,p_reversed_revision,net_amount,
        p_expected_assessment_revision,p_external_reference,p_reason,ev.organization_id,p_season_id,p_expected_season_revision,
        p_expected_schedule_revision,uid,sid,token,p_request_id,admitted) returning * into receipt;
  end if;
  if offline_b1_private.a44_authority(ev.organization_id,uid) is distinct from token
    or offline_b1_private.a42_identity(uid) is distinct from sid
    or not offline_b1_private.a44_nonself(ev.id,p_student_id,uid) then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  return offline_b1_private.a44_receipt(receipt)||jsonb_build_object('replayed',replay);
end;
$$;

-- Exact participant lookup only, no new browsing or report surface.
-- STABLE statement snapshot: summary, latest receipt and bounded history
-- are coherent within a call; keyset cursor avoids offset drift on append.
create function public.get_attendance_settlement_v1(p_event_id uuid,p_student_id text default null,
  p_limit integer default 50,p_before_revision bigint default null)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare uid uuid:=auth.uid(); sid text; target text; token text; org uuid;
  assessment jsonb; due bigint; recorded bigint; result jsonb;
  latest offline_b1_private.a44_settlements%rowtype;
  season offline_b1_private.a43_seasons%rowtype; schedule offline_b1_private.a43_schedules%rowtype;
  available boolean; instant timestamptz:=statement_timestamp(); page jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_limit is null or p_limit not between 1 and 100 or (p_before_revision is not null and p_before_revision<1)
    or (p_student_id is not null and p_student_id !~ '^[A-Za-z0-9-]{1,64}$') then
    raise exception 'Invalid settlement request' using errcode='22023';
  end if;
  sid:=offline_b1_private.a42_identity(uid);
  target:=coalesce(p_student_id,sid);
  select e.organization_id into org from public.events e join offline_b1_private.a43_locks l on l.event_id=e.id
    join offline_b1_private.a4_original_results x on x.event_id=e.id and x.student_id=target
    where e.id=p_event_id and e.state='FINALIZED';
  if org is null or sid is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  if target<>sid then
    token:=offline_b1_private.a44_authority(org,uid);
    if token is null or not offline_b1_private.a44_nonself(p_event_id,target,uid) then
      raise exception 'Settlement unavailable' using errcode='42501';
    end if;
  end if;
  assessment:=offline_b1_private.a42_projection(p_event_id,target,false)->'effective';
  if assessment is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  due:=(assessment->>'assessed_centavos')::bigint;
  select * into latest from offline_b1_private.a44_settlements x where x.event_id=p_event_id and x.student_id=target
    order by x.revision desc limit 1;
  recorded:=case when latest.action='record' then latest.amount_centavos else 0 end;
  select * into season from offline_b1_private.a43_seasons x order by x.revision desc limit 1;
  select * into schedule from offline_b1_private.a43_schedules x where x.season_id=season.season_id
    and x.organization_id=org order by x.revision desc limit 1;
  available:=coalesce(not season.closed and instant>=season.starts_at and instant<season.ends_at
    and instant>=schedule.starts_at and instant<schedule.ends_at
    and exists(select 1 from public.organizations o where o.id=org and o.active),false);
  select coalesce(jsonb_agg(offline_b1_private.a44_receipt(x) order by x.revision desc),'[]'::jsonb)
    into page from (select y.* from offline_b1_private.a44_settlements y where y.event_id=p_event_id and y.student_id=target
      and (p_before_revision is null or y.revision<p_before_revision) order by y.revision desc limit p_limit) x;
  result:=jsonb_build_object('event_id',p_event_id,'student_id',target,'organization_id',org,
    'assessment_revision',(assessment->>'revision')::integer,'settlement_revision',coalesce(latest.revision,0)::text,
    'assessed_centavos',due,'recorded_centavos',recorded,'outstanding_centavos',greatest(due-recorded,0),
    'excess_centavos',greatest(recorded-due,0),
    'status',case when recorded>due then 'EXCESS_REQUIRES_RECONCILIATION' when recorded>0 and recorded=due then 'PAID'
      when due=0 then 'NO_PAYMENT_REQUIRED' else 'OUTSTANDING' end,
    'active_receipt',case when latest.action='record' then offline_b1_private.a44_receipt(latest) end,
    'authority_token',token,'clearance_active',available,'season_id',season.season_id,
    'season_revision',season.revision::text,'schedule_revision',schedule.revision::text,
    'history',page);
  return result;
end;
$$;

revoke all on offline_b1_private.a44_settlement_grants,offline_b1_private.a44_settlements from public,anon,authenticated,service_role;
revoke all on function offline_b1_private.a44_chain_guard(),offline_b1_private.a44_authority(uuid,uuid),offline_b1_private.a44_nonself(uuid,text,uuid),
  offline_b1_private.a44_lock_authority(uuid,uuid),offline_b1_private.a44_receipt(offline_b1_private.a44_settlements)
  from public,anon,authenticated,service_role;
revoke all on function public.get_settlement_grant_v1(uuid,uuid),
  public.set_settlement_grant_v1(uuid,uuid,boolean,bigint,bigint,bigint,uuid),
  public.write_attendance_settlement_v1(uuid,text,text,bigint,text,bigint,text,integer,bigint,text,uuid,bigint,bigint,uuid),
  public.get_attendance_settlement_v1(uuid,text,integer,bigint) from public,anon,authenticated,service_role;
grant execute on function public.get_settlement_grant_v1(uuid,uuid),
  public.set_settlement_grant_v1(uuid,uuid,boolean,bigint,bigint,bigint,uuid),
  public.write_attendance_settlement_v1(uuid,text,text,bigint,text,bigint,text,integer,bigint,text,uuid,bigint,bigint,uuid),
  public.get_attendance_settlement_v1(uuid,text,integer,bigint) to authenticated;
commit;
