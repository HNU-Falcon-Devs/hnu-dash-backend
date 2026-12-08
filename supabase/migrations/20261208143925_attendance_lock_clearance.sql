-- DASH-A4.3-LOCK-CLEARANCE-001: independent administrative state and
-- beneficial, append-only clearance. No activation or historical backfill.
begin;

create table offline_b1_private.a43_locks (
  event_id uuid primary key references offline_b1_private.a4_publications(event_id) on delete restrict,
  actor_id uuid not null references auth.users(id) on delete restrict,
  authority_token text not null check(authority_token='admin' or authority_token ~ '^head:[1-9][0-9]*$'),
  request_id uuid not null,
  reason text not null check(offline_b1_private.a42_reason_ok(reason)),
  locked_at timestamptz not null check(isfinite(locked_at)),
  unique(actor_id,request_id)
);
-- One global, append-only revision stream. A new season gets a new UUID;
-- extensions/closure never change that season's identity or start.
create table offline_b1_private.a43_seasons (
  revision bigint primary key check(revision>0),
  season_id uuid not null,
  starts_at timestamptz not null check(isfinite(starts_at)),
  ends_at timestamptz not null check(isfinite(ends_at)),
  action text not null check(action in ('open','extend','close')),
  closed boolean not null check(closed=(action='close')),
  actor_id uuid not null references auth.users(id) on delete restrict,
  request_id uuid not null,
  reason text not null check(offline_b1_private.a42_reason_ok(reason)),
  recorded_at timestamptz not null check(isfinite(recorded_at)),
  check(starts_at<ends_at),
  unique(season_id,revision), unique(actor_id,request_id)
);
create table offline_b1_private.a43_schedules (
  season_id uuid not null,
  organization_id uuid not null references public.organizations(id) on delete restrict,
  revision bigint not null check(revision>0),
  season_revision bigint not null,
  starts_at timestamptz not null check(isfinite(starts_at)),
  ends_at timestamptz not null check(isfinite(ends_at)),
  head_revision bigint not null check(head_revision>0),
  actor_id uuid not null references auth.users(id) on delete restrict,
  request_id uuid not null,
  reason text not null check(offline_b1_private.a42_reason_ok(reason)),
  recorded_at timestamptz not null check(isfinite(recorded_at)),
  check(starts_at<ends_at),
  primary key(season_id,organization_id,revision),
  foreign key(season_id,season_revision) references offline_b1_private.a43_seasons(season_id,revision) on delete restrict,
  unique(actor_id,request_id)
);
create table offline_b1_private.a43_corrections (
  event_id uuid not null references offline_b1_private.a43_locks(event_id) on delete restrict,
  student_id text not null,
  checkpoint_id uuid not null,
  organization_id uuid not null references public.organizations(id) on delete restrict,
  season_id uuid not null,
  season_revision bigint not null,
  schedule_revision bigint not null,
  head_revision bigint not null check(head_revision>0),
  actor_id uuid not null references auth.users(id) on delete restrict,
  reviewer_student_id text not null references public.students(student_id) on delete restrict,
  request_id uuid not null,
  reason text not null check(offline_b1_private.a42_reason_ok(reason)),
  prior_disposition text not null check(prior_disposition='missed'),
  new_disposition text not null check(new_disposition in ('excused','reviewer-credited')),
  rate_centavos integer not null check(rate_centavos between 0 and 1000000),
  before_assessed_centavos bigint not null check(before_assessed_centavos>=0),
  after_assessed_centavos bigint not null check(after_assessed_centavos>=0),
  before_revision integer not null check(before_revision>=0),
  after_revision integer not null,
  corrected_at timestamptz not null check(isfinite(corrected_at)),
  primary key(event_id,student_id,checkpoint_id), unique(actor_id,request_id),
  foreign key(event_id,student_id,checkpoint_id)
    references offline_b1_private.a2_obligations(event_id,student_id,checkpoint_id) on delete restrict,
  foreign key(season_id,season_revision)
    references offline_b1_private.a43_seasons(season_id,revision) on delete restrict,
  foreign key(season_id,organization_id,schedule_revision)
    references offline_b1_private.a43_schedules(season_id,organization_id,revision) on delete restrict,
  check(student_id<>reviewer_student_id),
  check(after_assessed_centavos=before_assessed_centavos-rate_centavos),
  check(after_revision=before_revision+1)
);
alter table offline_b1_private.a43_locks enable row level security;
alter table offline_b1_private.a43_seasons enable row level security;
alter table offline_b1_private.a43_schedules enable row level security;
alter table offline_b1_private.a43_corrections enable row level security;
create function offline_b1_private.a43_immutable() returns trigger
language plpgsql set search_path='' as $$
begin
  raise exception 'Clearance history immutable' using errcode='42501';
end;
$$;
create trigger a43_locks_immutable before update or delete or truncate on offline_b1_private.a43_locks
  for each statement execute function offline_b1_private.a43_immutable();
create trigger a43_seasons_immutable before update or delete or truncate on offline_b1_private.a43_seasons
  for each statement execute function offline_b1_private.a43_immutable();
create trigger a43_schedules_immutable before update or delete or truncate on offline_b1_private.a43_schedules
  for each statement execute function offline_b1_private.a43_immutable();
create trigger a43_corrections_immutable before update or delete or truncate on offline_b1_private.a43_corrections
  for each statement execute function offline_b1_private.a43_immutable();

-- Administrative operations are not individual adjudication. Verify current
-- institutional Auth and existing role; individual corrections additionally
-- require A1a linked identity and self-conflict checks.
create function offline_b1_private.a43_is_admin(p_user uuid)
returns boolean language sql stable set search_path='' as $$
  select offline_b1_private.a42_verified_email(p_user) is not null
    and exists(select 1 from public.platform_admins a where a.user_id=p_user);
$$;
create function offline_b1_private.a43_scope(p_org uuid,p_user uuid,p_allow_admin boolean)
returns text language sql stable set search_path='' as $$
  select case when p_allow_admin and offline_b1_private.a43_is_admin(p_user) then 'admin'
    when m.active and m.role='leader' then 'head:'||m.revision::text end
  from public.organizations o
  left join public.organization_memberships m on m.organization_id=o.id and m.user_id=p_user
  where o.id=p_org and o.active and offline_b1_private.a42_verified_email(p_user) is not null;
$$;
create function offline_b1_private.a43_lock_admin(p_user uuid)
returns void language plpgsql volatile set search_path='' as $$
begin
  perform 1 from auth.users u where u.id=p_user for share;
  perform 1 from public.platform_admins a where a.user_id=p_user for share;
  if not offline_b1_private.a43_is_admin(p_user) then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
end;
$$;
create function offline_b1_private.a43_lock_scope(p_org uuid,p_user uuid,p_allow_admin boolean,p_linked boolean)
returns text language plpgsql volatile set search_path='' as $$
declare token text;
begin
  perform 1 from public.organizations o where o.id=p_org and o.active for share;
  if not found then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  if p_linked then
    perform offline_b1_private.a42_lock_identity(p_user);
  else
    perform 1 from auth.users u where u.id=p_user for share;
  end if;
  token:=offline_b1_private.a43_scope(p_org,p_user,p_allow_admin);
  if token='admin' then
    perform offline_b1_private.a43_lock_admin(p_user);
  else
    perform 1 from public.organization_memberships m where m.organization_id=p_org and m.user_id=p_user for share;
  end if;
  if token is null or offline_b1_private.a43_scope(p_org,p_user,p_allow_admin) is distinct from token then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
  return token;
end;
$$;
-- Stable global fence exists even with zero season rows. Season edits take
-- exclusive; schedule edits and corrections take shared. Organization
-- UPDATE (schedule) conflicts with SHARE (correction). Event lock is first.
create function offline_b1_private.a43_season_fence(p_write boolean)
returns void language plpgsql volatile set search_path='' as $$
begin
  if p_write then
    perform pg_advisory_xact_lock(hashtextextended('dash-a43-season',0));
  else
    perform pg_advisory_xact_lock_shared(hashtextextended('dash-a43-season',0));
  end if;
end;
$$;
create function offline_b1_private.a43_locked(p_event uuid)
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from offline_b1_private.a43_locks x where x.event_id=p_event);
$$;
-- Guard new history, not existing authorized receipt replays. The accepted
-- A4.2 RPCs already lock the event first; reacquire for private insert safety.
create function offline_b1_private.a43_dispute_guard() returns trigger
language plpgsql set search_path='' as $$
declare event_key uuid;
begin
  if tg_table_name='a42_disputes' then
    event_key:=new.event_id;
  else
    select d.event_id into event_key from offline_b1_private.a42_disputes d where d.dispute_id=new.dispute_id;
  end if;
  perform offline_b1_private.a42_event_lock(event_key);
  if offline_b1_private.a43_locked(event_key) then
    raise exception 'Event administratively locked' using errcode='55000';
  end if;
  return new;
end;
$$;
create trigger a43_dispute_lock_guard before insert on offline_b1_private.a42_disputes
  for each row execute function offline_b1_private.a43_dispute_guard();
create trigger a43_decision_lock_guard before insert on offline_b1_private.a42_decisions
  for each row execute function offline_b1_private.a43_dispute_guard();

create function public.lock_event_attendance_v1(p_event_id uuid,p_request_id uuid,p_reason text)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); ev public.events%rowtype; token text;
  receipt offline_b1_private.a43_locks%rowtype; admitted timestamptz; replay boolean:=false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_event_id is null or p_request_id is null or not offline_b1_private.a42_reason_ok(p_reason) then
    raise exception 'Invalid clearance request' using errcode='22023';
  end if;
  if not exists(select 1 from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
    where e.id=p_event_id and e.state='FINALIZED' and offline_b1_private.a43_scope(e.organization_id,uid,true) is not null) then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
  ev:=offline_b1_private.a42_event_lock(p_event_id);
  token:=offline_b1_private.a43_lock_scope(ev.organization_id,uid,true,false);
  perform pg_advisory_xact_lock(hashtextextended('a43-lock:'||uid::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.a43_locks x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.event_id<>ev.id or receipt.reason<>p_reason then
      raise exception 'Clearance request conflicts' using errcode='23505';
    end if;
    if receipt.authority_token<>token then raise exception 'Stale clearance authority' using errcode='55000'; end if;
    replay:=true;
  else
    if offline_b1_private.a43_locked(ev.id) then raise exception 'Event administratively locked' using errcode='55000'; end if;
    admitted:=clock_timestamp();
    if not exists(select 1 from offline_b1_private.a4_publications p where p.event_id=ev.id and p.dispute_deadline<=admitted) then
      raise exception 'Dispute deadline not reached' using errcode='55000';
    end if;
    if exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=ev.id and not exists(
      select 1 from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id)) then
      raise exception 'Unresolved attendance disputes' using errcode='55000';
    end if;
    insert into offline_b1_private.a43_locks(event_id,actor_id,authority_token,request_id,reason,locked_at)
      values(ev.id,uid,token,p_request_id,p_reason,admitted) returning * into receipt;
  end if;
  if offline_b1_private.a43_scope(ev.organization_id,uid,true) is distinct from token then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
  return to_jsonb(receipt)||jsonb_build_object('replayed',replay);
end;
$$;
create function public.get_event_administrative_lock_v1(p_event_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select jsonb_build_object('event_id',e.id,'dispute_deadline',p.dispute_deadline,
    'locked_at',l.locked_at,'status',case when l.event_id is null then 'UNLOCKED' else 'LOCKED' end)
    into result from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
    left join offline_b1_private.a43_locks l on l.event_id=e.id
    where e.id=p_event_id and e.state='FINALIZED' and (
      offline_b1_private.a43_scope(e.organization_id,auth.uid(),true) is not null
      or offline_b1_private.a42_authority(e.organization_id,auth.uid()) is not null
      or exists(select 1 from offline_b1_private.a4_original_results x where x.event_id=e.id
        and x.student_id=offline_b1_private.a42_identity(auth.uid())));
  if result is null then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  return result;
end;
$$;
create function offline_b1_private.a43_season_json(s offline_b1_private.a43_seasons)
returns jsonb language sql stable set search_path='' as $$
  select to_jsonb(s)||jsonb_build_object('revision',s.revision::text);
$$;
create function offline_b1_private.a43_schedule_json(s offline_b1_private.a43_schedules)
returns jsonb language sql stable set search_path='' as $$
  select to_jsonb(s)||jsonb_build_object('revision',s.revision::text,'season_revision',s.season_revision::text,
    'head_revision',s.head_revision::text);
$$;
create function offline_b1_private.a43_correction_json(c offline_b1_private.a43_corrections)
returns jsonb language sql stable set search_path='' as $$
  select (to_jsonb(c)-'reviewer_student_id')||jsonb_build_object('season_revision',c.season_revision::text,
    'schedule_revision',c.schedule_revision::text,'head_revision',c.head_revision::text);
$$;

create function public.get_clearance_season_v1()
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if not offline_b1_private.a43_is_admin(auth.uid()) then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  select offline_b1_private.a43_season_json(s) into result
    from offline_b1_private.a43_seasons s order by s.revision desc limit 1;
  return jsonb_build_object('season',result,'revision',coalesce(result->>'revision','0'));
end;
$$;
create function public.set_clearance_season_v1(p_action text,p_starts_at timestamptz,p_ends_at timestamptz,
  p_expected_revision bigint,p_request_id uuid,p_reason text)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); prior offline_b1_private.a43_seasons%rowtype;
  receipt offline_b1_private.a43_seasons%rowtype; admitted timestamptz; replay boolean:=false;
  season_key uuid; starts timestamptz; ends timestamptz;
begin
  perform offline_b1_private.a42_read_committed();
  if p_action is null or p_action not in ('open','extend','close') or p_expected_revision is null or p_expected_revision<0
    or p_request_id is null or not offline_b1_private.a42_reason_ok(p_reason)
    or (p_action='close' and (p_starts_at is not null or p_ends_at is not null))
    or (p_action<>'close' and (p_starts_at is null or p_ends_at is null or not isfinite(p_starts_at)
      or not isfinite(p_ends_at) or p_starts_at>=p_ends_at)) then
    raise exception 'Invalid clearance request' using errcode='22023';
  end if;
  if not offline_b1_private.a43_is_admin(uid) then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  perform offline_b1_private.a43_season_fence(true);
  perform offline_b1_private.a43_lock_admin(uid);
  select * into prior from offline_b1_private.a43_seasons s order by s.revision desc limit 1;
  select * into receipt from offline_b1_private.a43_seasons s where s.actor_id=uid and s.request_id=p_request_id;
  if found then
    if receipt.action<>p_action or receipt.revision<>p_expected_revision+1 or receipt.reason<>p_reason
      or (p_action<>'close' and (receipt.starts_at<>p_starts_at or receipt.ends_at<>p_ends_at)) then
      raise exception 'Clearance request conflicts' using errcode='23505';
    end if;
    replay:=true;
  else
    if coalesce(prior.revision,0)<>p_expected_revision then raise exception 'Stale clearance revision' using errcode='55000'; end if;
    admitted:=clock_timestamp();
    if p_action='open' then
      if (prior.revision is not null and not prior.closed and admitted<prior.ends_at) or p_ends_at<=admitted then
        raise exception 'Invalid clearance season transition' using errcode='55000';
      end if;
      season_key:=gen_random_uuid(); starts:=p_starts_at; ends:=p_ends_at;
    else
      if prior.revision is null or prior.closed or admitted>=prior.ends_at
        or (p_action='extend' and (p_starts_at<>prior.starts_at or p_ends_at<=prior.ends_at)) then
        raise exception 'Invalid clearance season transition' using errcode='55000';
      end if;
      season_key:=prior.season_id; starts:=prior.starts_at;
      ends:=case when p_action='close' then prior.ends_at else p_ends_at end;
    end if;
    insert into offline_b1_private.a43_seasons(revision,season_id,starts_at,ends_at,action,closed,actor_id,request_id,reason,recorded_at)
      values(p_expected_revision+1,season_key,starts,ends,p_action,p_action='close',uid,p_request_id,p_reason,admitted)
      returning * into receipt;
  end if;
  if not offline_b1_private.a43_is_admin(uid) then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  return offline_b1_private.a43_season_json(receipt)||jsonb_build_object('replayed',replay);
end;
$$;

create function public.get_clearance_schedule_v1(p_organization_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare token text; season offline_b1_private.a43_seasons%rowtype; schedule offline_b1_private.a43_schedules%rowtype;
begin
  perform offline_b1_private.a42_read_committed();
  token:=offline_b1_private.a43_scope(p_organization_id,auth.uid(),false);
  if token is null then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  select * into season from offline_b1_private.a43_seasons s order by s.revision desc limit 1;
  select * into schedule from offline_b1_private.a43_schedules x where x.season_id=season.season_id
    and x.organization_id=p_organization_id order by x.revision desc limit 1;
  return jsonb_build_object('organization_id',p_organization_id,'head_revision',split_part(token,':',2),
    'season',case when season.revision is null then null else offline_b1_private.a43_season_json(season) end,
    'schedule',case when schedule.revision is null then null else offline_b1_private.a43_schedule_json(schedule) end,
    'schedule_revision',coalesce(schedule.revision,0)::text);
end;
$$;
create function public.set_clearance_schedule_v1(p_organization_id uuid,p_season_id uuid,p_starts_at timestamptz,p_ends_at timestamptz,
  p_expected_season_revision bigint,p_expected_schedule_revision bigint,p_expected_head_revision bigint,p_request_id uuid,p_reason text)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); token text; season offline_b1_private.a43_seasons%rowtype;
  prior offline_b1_private.a43_schedules%rowtype; receipt offline_b1_private.a43_schedules%rowtype;
  admitted timestamptz; replay boolean:=false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_season_id is null or p_starts_at is null or p_ends_at is null
    or not isfinite(p_starts_at) or not isfinite(p_ends_at) or p_starts_at>=p_ends_at
    or p_expected_season_revision is null or p_expected_season_revision<1
    or p_expected_schedule_revision is null or p_expected_schedule_revision<0
    or p_expected_head_revision is null or p_expected_head_revision<1 or p_request_id is null
    or not offline_b1_private.a42_reason_ok(p_reason) then
    raise exception 'Invalid clearance request' using errcode='22023';
  end if;
  if offline_b1_private.a43_scope(p_organization_id,uid,false) is null then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  perform offline_b1_private.a43_season_fence(false);
  perform 1 from public.organizations o where o.id=p_organization_id and o.active for update;
  if not found then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  token:=offline_b1_private.a43_lock_scope(p_organization_id,uid,false,false);
  if token<>('head:'||p_expected_head_revision::text) then raise exception 'Stale clearance authority' using errcode='55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('a43-schedule:'||uid::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.a43_schedules x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.organization_id<>p_organization_id or receipt.season_id<>p_season_id
      or receipt.season_revision<>p_expected_season_revision or receipt.revision<>p_expected_schedule_revision+1
      or receipt.head_revision<>p_expected_head_revision or receipt.starts_at<>p_starts_at or receipt.ends_at<>p_ends_at
      or receipt.reason<>p_reason then raise exception 'Clearance request conflicts' using errcode='23505'; end if;
    replay:=true;
  else
    select * into season from offline_b1_private.a43_seasons s order by s.revision desc limit 1;
    select * into prior from offline_b1_private.a43_schedules x where x.season_id=p_season_id
      and x.organization_id=p_organization_id order by x.revision desc limit 1;
    if season.season_id is distinct from p_season_id or season.revision is distinct from p_expected_season_revision
      or coalesce(prior.revision,0)<>p_expected_schedule_revision then
      raise exception 'Stale clearance revision' using errcode='55000';
    end if;
    admitted:=clock_timestamp();
    if season.closed or admitted>=season.ends_at or p_starts_at<season.starts_at or p_ends_at>season.ends_at
      or p_ends_at<=admitted then raise exception 'Clearance period unavailable' using errcode='55000'; end if;
    insert into offline_b1_private.a43_schedules(season_id,organization_id,revision,season_revision,starts_at,ends_at,
      head_revision,actor_id,request_id,reason,recorded_at)
      values(p_season_id,p_organization_id,p_expected_schedule_revision+1,p_expected_season_revision,p_starts_at,p_ends_at,
        p_expected_head_revision,uid,p_request_id,p_reason,admitted) returning * into receipt;
  end if;
  if offline_b1_private.a43_scope(p_organization_id,uid,false) is distinct from token then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
  return offline_b1_private.a43_schedule_json(receipt)||jsonb_build_object('replayed',replay);
end;
$$;

create or replace view offline_b1_private.a42_slots with (security_invoker=true) as
select r.event_id,r.student_id,c.id as checkpoint_id,c.label as checkpoint_label,
  c.direction as checkpoint_direction,c.sort_order as checkpoint_sort_order,o.required,o.rate_centavos,
  s.scan_id is not null as accepted_evidence,
  case when o.required and s.scan_id is null then o.rate_centavos else 0 end as missed_centavos,
  d.dispute_id,coalesce(v.revision,case when d.dispute_id is not null then 1 else 0 end)
    +case when clr.event_id is null then 0 else 1 end as revision,
  case when not o.required then 'optional' when s.scan_id is not null then 'scanned'
    when v.outcome='APPROVED_EXCUSE' then 'excused'
    when v.outcome='APPROVED_ATTENDANCE_CORRECTION' then 'reviewer-credited'
    when clr.event_id is not null then clr.new_disposition else 'missed' end as disposition
from offline_b1_private.a4_original_results r
join offline_b1_private.a2_obligations o on o.event_id=r.event_id and o.student_id=r.student_id
join public.event_checkpoints c on c.event_id=o.event_id and c.id=o.checkpoint_id
left join public.attendance_scans s on s.event_id=o.event_id and s.student_id=o.student_id
  and s.checkpoint_id=o.checkpoint_id and s.outcome='accepted' and s.source='offline_v2'
left join offline_b1_private.a42_disputes d on d.event_id=o.event_id and d.student_id=o.student_id and d.checkpoint_id=o.checkpoint_id
left join lateral (select x.revision,x.outcome from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id
  order by x.revision desc limit 1) v on true
left join offline_b1_private.a43_corrections clr on clr.event_id=o.event_id and clr.student_id=o.student_id
  and clr.checkpoint_id=o.checkpoint_id;

create or replace function offline_b1_private.a42_admin_visible(p_org uuid,p_dispute offline_b1_private.a42_disputes)
returns boolean language sql stable set search_path='' as $$
  select case when offline_b1_private.a43_locked(p_dispute.event_id) then false
    when not exists(select 1 from offline_b1_private.a42_decisions x where x.dispute_id=p_dispute.dispute_id)
      then offline_b1_private.a42_all_reviewers_conflicted(p_org,p_dispute.student_id,p_dispute.actor_id)
    else exists(select 1 from offline_b1_private.a42_decisions x where x.dispute_id=p_dispute.dispute_id
      and x.revision=2 and x.outcome='REJECTED' and x.authority_token<>'admin')
      and not exists(select 1 from offline_b1_private.a42_decisions x where x.dispute_id=p_dispute.dispute_id and x.revision=3)
    end;
$$;


create function public.correct_locked_attendance_v1(p_event_id uuid,p_student_id text,p_checkpoint_id uuid,p_disposition text,
  p_season_id uuid,p_expected_season_revision bigint,p_expected_schedule_revision bigint,p_expected_head_revision bigint,
  p_expected_effective_revision integer,p_request_id uuid,p_reason text)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); ev public.events%rowtype; token text; sid text;
  season offline_b1_private.a43_seasons%rowtype; schedule offline_b1_private.a43_schedules%rowtype;
  receipt offline_b1_private.a43_corrections%rowtype; slot offline_b1_private.a42_slots%rowtype;
  before_effective jsonb; after_effective jsonb; admitted timestamptz; replay boolean:=false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_event_id is null or p_student_id is null or p_student_id !~ '^[A-Za-z0-9-]{1,64}
    or p_checkpoint_id is null or p_disposition is null or p_disposition not in ('excused','reviewer-credited')
    or p_season_id is null or p_expected_season_revision is null or p_expected_season_revision<1
    or p_expected_schedule_revision is null or p_expected_schedule_revision<1
    or p_expected_head_revision is null or p_expected_head_revision<1
    or p_expected_effective_revision is null or p_expected_effective_revision<0 or p_request_id is null
    or not offline_b1_private.a42_reason_ok(p_reason) then
    raise exception 'Invalid clearance request' using errcode='22023';
  end if;
  if not exists(select 1 from public.events e join offline_b1_private.a43_locks l on l.event_id=e.id
    where e.id=p_event_id and offline_b1_private.a43_scope(e.organization_id,uid,false) is not null
      and offline_b1_private.a42_identity(uid)<>p_student_id) then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
  ev:=offline_b1_private.a42_event_lock(p_event_id);
  perform offline_b1_private.a43_season_fence(false);
  token:=offline_b1_private.a43_lock_scope(ev.organization_id,uid,false,true);
  sid:=offline_b1_private.a42_identity(uid);
  if sid is null or sid=p_student_id or not offline_b1_private.a43_locked(ev.id)
    or exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=ev.id and d.student_id=p_student_id
      and d.actor_id=uid) then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  if token<>('head:'||p_expected_head_revision::text) then raise exception 'Stale clearance authority' using errcode='55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('a43-correction:'||uid::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.a43_corrections x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.event_id<>ev.id or receipt.student_id<>p_student_id or receipt.checkpoint_id<>p_checkpoint_id
      or receipt.new_disposition<>p_disposition or receipt.season_id<>p_season_id
      or receipt.season_revision<>p_expected_season_revision or receipt.schedule_revision<>p_expected_schedule_revision
      or receipt.head_revision<>p_expected_head_revision or receipt.before_revision<>p_expected_effective_revision
      or receipt.reason<>p_reason then raise exception 'Clearance request conflicts' using errcode='23505'; end if;
    if receipt.reviewer_student_id<>sid then raise exception 'Stale clearance authority' using errcode='55000'; end if;
    replay:=true;
  else
    select * into season from offline_b1_private.a43_seasons s order by s.revision desc limit 1;
    select * into schedule from offline_b1_private.a43_schedules x where x.season_id=p_season_id
      and x.organization_id=ev.organization_id order by x.revision desc limit 1;
    if season.season_id is distinct from p_season_id or season.revision is distinct from p_expected_season_revision
      or schedule.revision is distinct from p_expected_schedule_revision then
      raise exception 'Stale clearance revision' using errcode='55000';
    end if;
    select x.* into slot from offline_b1_private.a42_slots x where x.event_id=ev.id and x.student_id=p_student_id
      and x.checkpoint_id=p_checkpoint_id;
    if not found or not slot.required or slot.accepted_evidence or slot.disposition<>'missed' then
      raise exception 'Clearance unavailable' using errcode='42501';
    end if;
    before_effective:=offline_b1_private.a42_projection(ev.id,p_student_id,false)->'effective';
    if before_effective is null or (before_effective->>'revision')::integer is distinct from p_expected_effective_revision then
      raise exception 'Stale clearance revision' using errcode='55000';
    end if;
    -- Admission instant is after every relevant potentially blocking lock.
    admitted:=clock_timestamp();
    if season.closed or admitted<season.starts_at or admitted>=season.ends_at
      or admitted<schedule.starts_at or admitted>=schedule.ends_at then
      raise exception 'Clearance period unavailable' using errcode='55000';
    end if;
    insert into offline_b1_private.a43_corrections(event_id,student_id,checkpoint_id,organization_id,season_id,season_revision,
      schedule_revision,head_revision,actor_id,reviewer_student_id,request_id,reason,prior_disposition,new_disposition,rate_centavos,
      before_assessed_centavos,after_assessed_centavos,before_revision,after_revision,corrected_at)
      values(ev.id,p_student_id,p_checkpoint_id,ev.organization_id,p_season_id,p_expected_season_revision,
        p_expected_schedule_revision,p_expected_head_revision,uid,sid,p_request_id,p_reason,'missed',p_disposition,slot.rate_centavos,
        (before_effective->>'assessed_centavos')::bigint,(before_effective->>'assessed_centavos')::bigint-slot.rate_centavos,
        p_expected_effective_revision,p_expected_effective_revision+1,admitted) returning * into receipt;
    after_effective:=offline_b1_private.a42_projection(ev.id,p_student_id,false)->'effective';
    if (after_effective->>'assessed_centavos')::bigint is distinct from receipt.after_assessed_centavos
      or (after_effective->>'revision')::integer is distinct from receipt.after_revision then
      raise exception 'Clearance projection mismatch' using errcode='55000';
    end if;
  end if;
  if offline_b1_private.a43_scope(ev.organization_id,uid,false) is distinct from token
    or offline_b1_private.a42_identity(uid) is distinct from sid then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  return offline_b1_private.a43_correction_json(receipt)||jsonb_build_object('replayed',replay);
end;
$$;

-- Narrow history for the affected student or verified current owning Head.
-- Existing effective and dispute wire keys are unchanged.
create function public.get_clearance_corrections_v1(p_event_id uuid,p_student_id text)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select (select coalesce(jsonb_agg(offline_b1_private.a43_correction_json(c) order by c.after_revision),'[]'::jsonb)
    from offline_b1_private.a43_corrections c where c.event_id=e.id and c.student_id=p_student_id)
    into result from public.events e join offline_b1_private.a43_locks l on l.event_id=e.id
    join offline_b1_private.a4_original_results x on x.event_id=e.id and x.student_id=p_student_id
    where e.id=p_event_id and (offline_b1_private.a42_identity(auth.uid())=p_student_id
      or (offline_b1_private.a42_identity(auth.uid()) is not null
        and offline_b1_private.a43_scope(e.organization_id,auth.uid(),false) is not null
        and not exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=e.id
          and d.student_id=p_student_id and d.actor_id=auth.uid())));
  if result is null then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

revoke all on offline_b1_private.a43_locks,offline_b1_private.a43_seasons,offline_b1_private.a43_schedules,
  offline_b1_private.a43_corrections from public,anon,authenticated,service_role;
revoke all on function offline_b1_private.a43_immutable(),offline_b1_private.a43_is_admin(uuid),
  offline_b1_private.a43_scope(uuid,uuid,boolean),offline_b1_private.a43_lock_admin(uuid),
  offline_b1_private.a43_lock_scope(uuid,uuid,boolean,boolean),offline_b1_private.a43_season_fence(boolean),
  offline_b1_private.a43_locked(uuid),offline_b1_private.a43_dispute_guard(),
  offline_b1_private.a43_season_json(offline_b1_private.a43_seasons),
  offline_b1_private.a43_schedule_json(offline_b1_private.a43_schedules),
  offline_b1_private.a43_correction_json(offline_b1_private.a43_corrections)
  from public,anon,authenticated,service_role;
revoke all on function public.lock_event_attendance_v1(uuid,uuid,text),
  public.get_event_administrative_lock_v1(uuid),public.get_clearance_season_v1(),
  public.set_clearance_season_v1(text,timestamptz,timestamptz,bigint,uuid,text),
  public.get_clearance_schedule_v1(uuid),
  public.set_clearance_schedule_v1(uuid,uuid,timestamptz,timestamptz,bigint,bigint,bigint,uuid,text),
  public.correct_locked_attendance_v1(uuid,text,uuid,text,uuid,bigint,bigint,bigint,integer,uuid,text),
  public.get_clearance_corrections_v1(uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.lock_event_attendance_v1(uuid,uuid,text),
  public.get_event_administrative_lock_v1(uuid),public.get_clearance_season_v1(),
  public.set_clearance_season_v1(text,timestamptz,timestamptz,bigint,uuid,text),
  public.get_clearance_schedule_v1(uuid),
  public.set_clearance_schedule_v1(uuid,uuid,timestamptz,timestamptz,bigint,bigint,bigint,uuid,text),
  public.correct_locked_attendance_v1(uuid,text,uuid,text,uuid,bigint,bigint,bigint,integer,uuid,text),
  public.get_clearance_corrections_v1(uuid,text) to authenticated;
commit;

    or p_checkpoint_id is null or p_disposition is null or p_disposition not in ('excused','reviewer-credited')
    or p_season_id is null or p_expected_season_revision is null or p_expected_season_revision<1
    or p_expected_schedule_revision is null or p_expected_schedule_revision<1
    or p_expected_head_revision is null or p_expected_head_revision<1
    or p_expected_effective_revision is null or p_expected_effective_revision<0 or p_request_id is null
    or not offline_b1_private.a42_reason_ok(p_reason) then
    raise exception 'Invalid clearance request' using errcode='22023';
  end if;
  if not exists(select 1 from public.events e join offline_b1_private.a43_locks l on l.event_id=e.id
    where e.id=p_event_id and offline_b1_private.a43_scope(e.organization_id,uid,false) is not null
      and offline_b1_private.a42_identity(uid)<>p_student_id) then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;
  ev:=offline_b1_private.a42_event_lock(p_event_id);
  perform offline_b1_private.a43_season_fence(false);
  token:=offline_b1_private.a43_lock_scope(ev.organization_id,uid,false,true);
  sid:=offline_b1_private.a42_identity(uid);
  if sid is null or sid=p_student_id or not offline_b1_private.a43_locked(ev.id)
    or exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=ev.id and d.student_id=p_student_id
      and d.actor_id=uid) then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  if token<>('head:'||p_expected_head_revision::text) then raise exception 'Stale clearance authority' using errcode='55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('a43-correction:'||uid::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.a43_corrections x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.event_id<>ev.id or receipt.student_id<>p_student_id or receipt.checkpoint_id<>p_checkpoint_id
      or receipt.new_disposition<>p_disposition or receipt.season_id<>p_season_id
      or receipt.season_revision<>p_expected_season_revision or receipt.schedule_revision<>p_expected_schedule_revision
      or receipt.head_revision<>p_expected_head_revision or receipt.before_revision<>p_expected_effective_revision
      or receipt.reason<>p_reason then raise exception 'Clearance request conflicts' using errcode='23505'; end if;
    if receipt.reviewer_student_id<>sid then raise exception 'Stale clearance authority' using errcode='55000'; end if;
    replay:=true;
  else
    select * into season from offline_b1_private.a43_seasons s order by s.revision desc limit 1;
    select * into schedule from offline_b1_private.a43_schedules x where x.season_id=p_season_id
      and x.organization_id=ev.organization_id order by x.revision desc limit 1;
    if season.season_id is distinct from p_season_id or season.revision is distinct from p_expected_season_revision
      or schedule.revision is distinct from p_expected_schedule_revision then
      raise exception 'Stale clearance revision' using errcode='55000';
    end if;
    select x.* into slot from offline_b1_private.a42_slots x where x.event_id=ev.id and x.student_id=p_student_id
      and x.checkpoint_id=p_checkpoint_id;
    if not found or not slot.required or slot.accepted_evidence or slot.disposition<>'missed' then
      raise exception 'Clearance unavailable' using errcode='42501';
    end if;
    before_effective:=offline_b1_private.a42_projection(ev.id,p_student_id,false)->'effective';
    if before_effective is null or (before_effective->>'revision')::integer is distinct from p_expected_effective_revision then
      raise exception 'Stale clearance revision' using errcode='55000';
    end if;
    -- Admission instant is after every relevant potentially blocking lock.
    admitted:=clock_timestamp();
    if season.closed or admitted<season.starts_at or admitted>=season.ends_at
      or admitted<schedule.starts_at or admitted>=schedule.ends_at then
      raise exception 'Clearance period unavailable' using errcode='55000';
    end if;
    insert into offline_b1_private.a43_corrections(event_id,student_id,checkpoint_id,organization_id,season_id,season_revision,
      schedule_revision,head_revision,actor_id,reviewer_student_id,request_id,reason,prior_disposition,new_disposition,rate_centavos,
      before_assessed_centavos,after_assessed_centavos,before_revision,after_revision,corrected_at)
      values(ev.id,p_student_id,p_checkpoint_id,ev.organization_id,p_season_id,p_expected_season_revision,
        p_expected_schedule_revision,p_expected_head_revision,uid,sid,p_request_id,p_reason,'missed',p_disposition,slot.rate_centavos,
        (before_effective->>'assessed_centavos')::bigint,(before_effective->>'assessed_centavos')::bigint-slot.rate_centavos,
        p_expected_effective_revision,p_expected_effective_revision+1,admitted) returning * into receipt;
    after_effective:=offline_b1_private.a42_projection(ev.id,p_student_id,false)->'effective';
    if (after_effective->>'assessed_centavos')::bigint is distinct from receipt.after_assessed_centavos
      or (after_effective->>'revision')::integer is distinct from receipt.after_revision then
      raise exception 'Clearance projection mismatch' using errcode='55000';
    end if;
  end if;
  if offline_b1_private.a43_scope(ev.organization_id,uid,false) is distinct from token
    or offline_b1_private.a42_identity(uid) is distinct from sid then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  return offline_b1_private.a43_correction_json(receipt)||jsonb_build_object('replayed',replay);
end;
$$;

-- Narrow history for the affected student or verified current owning Head.
-- Existing effective and dispute wire keys are unchanged.
create function public.get_clearance_corrections_v1(p_event_id uuid,p_student_id text)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select (select coalesce(jsonb_agg(offline_b1_private.a43_correction_json(c) order by c.after_revision),'[]'::jsonb)
    from offline_b1_private.a43_corrections c where c.event_id=e.id and c.student_id=p_student_id)
    into result from public.events e join offline_b1_private.a43_locks l on l.event_id=e.id
    join offline_b1_private.a4_original_results x on x.event_id=e.id and x.student_id=p_student_id
    where e.id=p_event_id and (offline_b1_private.a42_identity(auth.uid())=p_student_id
      or (offline_b1_private.a42_identity(auth.uid()) is not null
        and offline_b1_private.a43_scope(e.organization_id,auth.uid(),false) is not null
        and not exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=e.id
          and d.student_id=p_student_id and d.actor_id=auth.uid())));
  if result is null then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

revoke all on offline_b1_private.a43_locks,offline_b1_private.a43_seasons,offline_b1_private.a43_schedules,
  offline_b1_private.a43_corrections from public,anon,authenticated,service_role;
revoke all on function offline_b1_private.a43_immutable(),offline_b1_private.a43_is_admin(uuid),
  offline_b1_private.a43_scope(uuid,uuid,boolean),offline_b1_private.a43_lock_admin(uuid),
  offline_b1_private.a43_lock_scope(uuid,uuid,boolean,boolean),offline_b1_private.a43_season_fence(boolean),
  offline_b1_private.a43_locked(uuid),offline_b1_private.a43_dispute_guard(),
  offline_b1_private.a43_season_json(offline_b1_private.a43_seasons),
  offline_b1_private.a43_schedule_json(offline_b1_private.a43_schedules),
  offline_b1_private.a43_correction_json(offline_b1_private.a43_corrections)
  from public,anon,authenticated,service_role;
revoke all on function public.lock_event_attendance_v1(uuid,uuid,text),
  public.get_event_administrative_lock_v1(uuid),public.get_clearance_season_v1(),
  public.set_clearance_season_v1(text,timestamptz,timestamptz,bigint,uuid,text),
  public.get_clearance_schedule_v1(uuid),
  public.set_clearance_schedule_v1(uuid,uuid,timestamptz,timestamptz,bigint,bigint,bigint,uuid,text),
  public.correct_locked_attendance_v1(uuid,text,uuid,text,uuid,bigint,bigint,bigint,integer,uuid,text),
  public.get_clearance_corrections_v1(uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.lock_event_attendance_v1(uuid,uuid,text),
  public.get_event_administrative_lock_v1(uuid),public.get_clearance_season_v1(),
  public.set_clearance_season_v1(text,timestamptz,timestamptz,bigint,uuid,text),
  public.get_clearance_schedule_v1(uuid),
  public.set_clearance_schedule_v1(uuid,uuid,timestamptz,timestamptz,bigint,bigint,bigint,uuid,text),
  public.correct_locked_attendance_v1(uuid,text,uuid,text,uuid,bigint,bigint,bigint,integer,uuid,text),
  public.get_clearance_corrections_v1(uuid,text) to authenticated;
commit;
