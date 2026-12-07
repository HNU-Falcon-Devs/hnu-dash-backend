-- DASH-A4.2-DISPUTES-001: synthetic-only, original publication and evidence unchanged.
begin;

create table offline_b1_private.a42_review_grants (
  organization_id uuid not null,
  user_id uuid not null,
  revision bigint not null check(revision>0),
  membership_revision bigint not null check(membership_revision>0),
  head_revision bigint not null check(head_revision>0),
  active boolean not null,
  actor_id uuid not null references auth.users(id) on delete restrict,
  request_id uuid not null,
  recorded_at timestamptz not null check(isfinite(recorded_at)),
  primary key(organization_id,user_id,revision),
  unique(actor_id,request_id),
  foreign key(organization_id,user_id) references public.organization_memberships(organization_id,user_id) on delete restrict,
  check(actor_id<>user_id)
);
create table offline_b1_private.a42_disputes (
  dispute_id uuid primary key default gen_random_uuid(),
  event_id uuid not null references offline_b1_private.a4_publications(event_id) on delete restrict,
  student_id text not null,
  checkpoint_id uuid not null,
  actor_id uuid not null references auth.users(id) on delete restrict,
  request_id uuid not null,
  reason text not null check(length(btrim(reason,E' \t\r\n')) between 1 and 1000 and octet_length(reason)<=4000),
  submitted_at timestamptz not null check(isfinite(submitted_at)),
  unique(event_id,student_id,checkpoint_id),
  unique(actor_id,request_id),
  foreign key(event_id,student_id,checkpoint_id) references offline_b1_private.a2_obligations(event_id,student_id,checkpoint_id) on delete restrict
);
create table offline_b1_private.a42_decisions (
  dispute_id uuid not null references offline_b1_private.a42_disputes(dispute_id) on delete restrict,
  revision integer not null check(revision in (2,3)),
  actor_id uuid not null references auth.users(id) on delete restrict,
  reviewer_student_id text not null references public.students(student_id) on delete restrict,
  request_id uuid not null,
  authority_token text not null,
  outcome text not null check(outcome in ('APPROVED_EXCUSE','APPROVED_ATTENDANCE_CORRECTION','REJECTED')),
  reason text not null check(length(btrim(reason,E' \t\r\n')) between 1 and 1000 and octet_length(reason)<=4000),
  physical_evidence_examined boolean not null,
  decided_at timestamptz not null check(isfinite(decided_at)),
  primary key(dispute_id,revision),
  unique(actor_id,request_id),
  check(revision=2 or authority_token='admin')
);
alter table offline_b1_private.a42_review_grants enable row level security;
alter table offline_b1_private.a42_disputes enable row level security;
alter table offline_b1_private.a42_decisions enable row level security;

create function offline_b1_private.a42_immutable() returns trigger
language plpgsql set search_path='' as $$
begin
  raise exception 'Dispute history immutable' using errcode='42501';
end;
$$;
create trigger a42_grants_immutable before update or delete or truncate on offline_b1_private.a42_review_grants
  for each statement execute function offline_b1_private.a42_immutable();
create trigger a42_disputes_immutable before update or delete or truncate on offline_b1_private.a42_disputes
  for each statement execute function offline_b1_private.a42_immutable();
create trigger a42_decisions_immutable before update or delete or truncate on offline_b1_private.a42_decisions
  for each statement execute function offline_b1_private.a42_immutable();

-- Defense in depth for private inserts: original eligibility and valid chain.
-- RPCs still own live authority, the server admission clock and replay.
create function offline_b1_private.a42_dispute_insert_guard() returns trigger
language plpgsql set search_path='' as $$
begin
  if not exists(select 1 from offline_b1_private.a4_publications p
    join offline_b1_private.a2_obligations o on o.event_id=p.event_id
    join public.events e on e.id=p.event_id
    where p.event_id=new.event_id and e.state='FINALIZED'
      and o.student_id=new.student_id and o.checkpoint_id=new.checkpoint_id and o.required
      and new.submitted_at<p.dispute_deadline
      and not exists(select 1 from public.attendance_scans s where s.event_id=o.event_id
        and s.student_id=o.student_id and s.checkpoint_id=o.checkpoint_id
        and s.outcome='accepted' and s.source='offline_v2')) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  return new;
end;
$$;
create trigger a42_dispute_insert_guard before insert on offline_b1_private.a42_disputes
  for each row execute function offline_b1_private.a42_dispute_insert_guard();
create function offline_b1_private.a42_decision_insert_guard() returns trigger
language plpgsql set search_path='' as $$
begin
  if not exists(select 1 from offline_b1_private.a42_disputes d where d.dispute_id=new.dispute_id
      and d.student_id<>new.reviewer_student_id and d.actor_id<>new.actor_id)
    or (new.revision=3 and not exists(select 1 from offline_b1_private.a42_decisions d
      where d.dispute_id=new.dispute_id and d.revision=2 and d.outcome='REJECTED' and d.authority_token<>'admin')) then
    raise exception 'Invalid dispute decision chain' using errcode='55000';
  end if;
  return new;
end;
$$;
create trigger a42_decision_insert_guard before insert on offline_b1_private.a42_decisions
  for each row execute function offline_b1_private.a42_decision_insert_guard();

create function offline_b1_private.a42_verified_email(p_user uuid)
returns text language sql stable set search_path='' as $$
  select membership_private.valid_email(u.email) from auth.users u
  where u.id=p_user and u.email_confirmed_at is not null
    and membership_private.valid_email(u.email) is not null
    and (select count(*) from auth.users x where membership_private.normalized(x.email)=
      membership_private.valid_email(u.email))=1;
$$;
create function offline_b1_private.a42_identity(p_user uuid)
returns text language sql stable set search_path='' as $$
  select s.student_id from public.profiles p join public.students s on s.student_id=p.student_id
  where p.user_id=p_user and s.active and s.institutional_email=offline_b1_private.a42_verified_email(p_user);
$$;
-- Event first for event mutations; organization serialization then selected identity
-- and membership rows. Bounded locks, fresh snapshots. Managed Auth insert phantoms
-- are still possible after the last check, as in A1a.
create function offline_b1_private.a42_lock_identity(p_user uuid)
returns text language plpgsql volatile set search_path='' as $$
declare n text; sid text;
begin
  perform 1 from auth.users u where u.id=p_user for share;
  n:=offline_b1_private.a42_verified_email(p_user);
  select s.student_id into sid from public.students s where s.institutional_email=n and s.active for share;
  if sid is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  perform 1 from public.profiles p where p.user_id=p_user and p.student_id=sid for share;
  if not found or offline_b1_private.a42_identity(p_user) is distinct from sid then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  return sid;
end;
$$;
create function offline_b1_private.a42_read_committed() returns void
language plpgsql stable set search_path='' as $$
begin
  if current_setting('transaction_isolation')<>'read committed' then
    raise exception 'Unsupported transaction isolation' using errcode='55000';
  end if;
end;
$$;
create function offline_b1_private.a42_reason_ok(p_reason text) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(length(btrim(p_reason,E' \t\r\n')) between 1 and 1000 and octet_length(p_reason)<=4000,false);
$$;
create function offline_b1_private.a42_page(p_limit integer,p_offset integer) returns void
language plpgsql immutable set search_path='' as $$
begin
  if p_limit is null or p_limit not between 1 and 100 or p_offset is null or p_offset<0 then
    raise exception 'Invalid dispute page' using errcode='22023';
  end if;
end;
$$;

-- Latest grant, not a mutable permission flag. Any membership revision change
-- invalidates an old active grant even if the role/active values are restored.
create function offline_b1_private.a42_authority(p_org uuid,p_user uuid)
returns text language sql stable set search_path='' as $$
  select case
    when m.active and m.role='leader' then 'head:'||m.revision::text
    when m.active and m.role='staff' and g.active and g.membership_revision=m.revision
      then 'delegate:'||m.revision::text||':'||g.revision::text
    else null end
  from public.organizations o
  left join public.organization_memberships m on m.organization_id=o.id and m.user_id=p_user
  left join lateral (select x.active,x.membership_revision,x.revision from offline_b1_private.a42_review_grants x
    where x.organization_id=o.id and x.user_id=p_user order by x.revision desc limit 1) g on true
  where o.id=p_org and o.active and offline_b1_private.a42_identity(p_user) is not null;
$$;
-- Admin is not an ordinary reviewer. A dual-role caller may use independent
-- scoped ordinary authority, never the Admin row as an ordinary entitlement.
create function offline_b1_private.a42_admin_authority(p_org uuid,p_user uuid)
returns text language sql stable set search_path='' as $$
  select 'admin'::text from public.organizations o
  where o.id=p_org and o.active and offline_b1_private.a42_identity(p_user) is not null
    and exists(select 1 from public.platform_admins a where a.user_id=p_user);
$$;

-- A designation is a Head row or latest explicitly active review grant.
-- Inactive Heads and inactive/stale grants are unresolved designations, not
-- proof of conflict. A revoked grant is no longer a designation. Require at
-- least one Head and a nonempty set of independently verified conflicts.
create function offline_b1_private.a42_conflict_candidates(p_org uuid)
returns table(reviewer_id uuid,is_head boolean,current_designation boolean)
language sql stable set search_path='' as $$
  select m.user_id,m.role='leader',m.active and (m.role='leader' or
    (m.role='staff' and coalesce(g.active and g.membership_revision=m.revision,false)))
  from public.organization_memberships m
  left join lateral (select x.active,x.membership_revision from offline_b1_private.a42_review_grants x
    where x.organization_id=m.organization_id and x.user_id=m.user_id order by x.revision desc limit 1) g on true
  where m.organization_id=p_org and (m.role='leader' or coalesce(g.active,false));
$$;
create function offline_b1_private.a42_all_reviewers_conflicted(p_org uuid,p_student text,p_actor uuid)
returns boolean language sql stable set search_path='' as $$
  select coalesce(bool_or(c.is_head),false) and coalesce(bool_and(c.current_designation
    and i.sid is not null and (i.sid=p_student or c.reviewer_id=p_actor)),false)
  from offline_b1_private.a42_conflict_candidates(p_org) c
  cross join lateral (select offline_b1_private.a42_identity(c.reviewer_id) as sid) i;
$$;
create function offline_b1_private.a42_decision_authority(p_org uuid,p_user uuid,
  p_dispute offline_b1_private.a42_disputes,p_escalation boolean)
returns text language sql stable set search_path='' as $$
  select case when p_escalation then offline_b1_private.a42_admin_authority(p_org,p_user)
    else coalesce(offline_b1_private.a42_authority(p_org,p_user),
      case when offline_b1_private.a42_all_reviewers_conflicted(p_org,p_dispute.student_id,p_dispute.actor_id)
        then offline_b1_private.a42_admin_authority(p_org,p_user) end) end;
$$;
-- Only currently actionable Admin cases are discoverable. Exact authorized
-- receipt replay is separately checked by the mutation RPC, not by a list.
create function offline_b1_private.a42_admin_visible(p_org uuid,p_dispute offline_b1_private.a42_disputes)
returns boolean language sql stable set search_path='' as $$
  select case
    when not exists(select 1 from offline_b1_private.a42_decisions x where x.dispute_id=p_dispute.dispute_id)
      then offline_b1_private.a42_all_reviewers_conflicted(p_org,p_dispute.student_id,p_dispute.actor_id)
    else exists(select 1 from offline_b1_private.a42_decisions x where x.dispute_id=p_dispute.dispute_id
      and x.revision=2 and x.outcome='REJECTED' and x.authority_token<>'admin')
      and not exists(select 1 from offline_b1_private.a42_decisions x where x.dispute_id=p_dispute.dispute_id and x.revision=3)
    end;
$$;

create function offline_b1_private.a42_event_lock(p_event uuid)
returns public.events language plpgsql volatile set search_path='' as $$
declare ev public.events%rowtype;
begin
  perform offline_b1_private.a42_read_committed();
  select e.* into ev from public.events e where e.id=p_event and e.state='FINALIZED'
    and exists(select 1 from offline_b1_private.a4_publications p where p.event_id=e.id)
    for update of e;
  if not found then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return ev;
end;
$$;
create function offline_b1_private.a42_lock_reviewer(p_org uuid,p_user uuid,p_admin boolean,p_conflict boolean)
returns text language plpgsql volatile set search_path='' as $$
declare token text; reviewer uuid;
begin
  if p_conflict then
    -- Exclusive parent lock excludes grant changes and membership admission
    -- (existing assignment RPCs lock org SHARE; new FK references need KEY SHARE).
    perform 1 from public.organizations o where o.id=p_org and o.active for update;
  else
    perform 1 from public.organizations o where o.id=p_org and o.active for share;
  end if;
  if not found then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  perform offline_b1_private.a42_lock_identity(p_user);
  if p_admin then
    perform 1 from public.platform_admins a where a.user_id=p_user for share;
    if not found then raise exception 'Dispute unavailable' using errcode='42501'; end if;
    if p_conflict then
      -- Lock every existing membership, including inactive rows. A1b Admin
      -- deactivation need not take the org lock; this closes that race.
      perform m.user_id from public.organization_memberships m
        where m.organization_id=p_org order by m.user_id for share;
      -- Lock each designated identity, not merely the deciding Admin.
      for reviewer in select c.reviewer_id from offline_b1_private.a42_conflict_candidates(p_org) c
        order by c.reviewer_id loop
        perform offline_b1_private.a42_lock_identity(reviewer);
      end loop;
    end if;
    token:=offline_b1_private.a42_admin_authority(p_org,p_user);
  else
    perform 1 from public.organization_memberships m where m.organization_id=p_org and m.user_id=p_user for share;
    if not found then raise exception 'Dispute unavailable' using errcode='42501'; end if;
    token:=offline_b1_private.a42_authority(p_org,p_user);
  end if;
  if token is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return token;
end;
$$;

create function public.get_dispute_review_grant_v1(p_organization_id uuid,p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select jsonb_build_object('organization_id',o.id,'user_id',m.user_id,
    'head_revision',h.revision::text,'membership_revision',m.revision::text,
    'revision',coalesce(g.revision,0)::text,'active',coalesce(g.active and g.membership_revision=m.revision
      and m.active and m.role='staff' and offline_b1_private.a42_identity(m.user_id) is not null,false))
    into result from public.organizations o
    join public.organization_memberships h on h.organization_id=o.id and h.user_id=auth.uid() and h.active and h.role='leader'
    join public.organization_memberships m on m.organization_id=o.id and m.user_id=p_user_id
    left join lateral (select x.* from offline_b1_private.a42_review_grants x where x.organization_id=o.id
      and x.user_id=m.user_id order by x.revision desc limit 1) g on true
    where o.id=p_organization_id and o.active and m.user_id<>h.user_id
      and offline_b1_private.a42_verified_email(h.user_id) is not null;
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;
create function public.set_dispute_review_grant_v1(p_organization_id uuid,p_user_id uuid,p_active boolean,
  p_expected_head_revision bigint,p_expected_membership_revision bigint,p_expected_revision bigint,p_request_id uuid)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); h bigint; m public.organization_memberships%rowtype;
  prior offline_b1_private.a42_review_grants%rowtype; receipt offline_b1_private.a42_review_grants%rowtype;
  replay boolean:=false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_request_id is null or p_user_id is null or p_active is null
    or p_expected_head_revision is null or p_expected_head_revision<1
    or p_expected_membership_revision is null or p_expected_membership_revision<1
    or p_expected_revision is null or p_expected_revision<0 then
    raise exception 'Invalid review grant' using errcode='22023';
  end if;
  -- Non-authoritative admission filter avoids locking a foreign organization.
  if uid is null or uid=p_user_id or offline_b1_private.a42_verified_email(uid) is null
    or not exists(select 1 from public.organization_memberships head_member join public.organizations o on o.id=head_member.organization_id
      where head_member.organization_id=p_organization_id and head_member.user_id=uid
        and head_member.active and head_member.role='leader' and o.active) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  perform 1 from public.organizations o where o.id=p_organization_id and o.active for update;
  if not found or uid is null or uid=p_user_id then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  perform 1 from auth.users u where u.id=uid for share;
  select x.revision into h from public.organization_memberships x
    where x.organization_id=p_organization_id and x.user_id=uid and x.active and x.role='leader' for share;
  if h is null or offline_b1_private.a42_verified_email(uid) is null then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  if p_active then perform offline_b1_private.a42_lock_identity(p_user_id); end if;
  select * into m from public.organization_memberships x
    where x.organization_id=p_organization_id and x.user_id=p_user_id for share;
  if not found or (p_active and (not m.active or m.role<>'staff')) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  if h<>p_expected_head_revision or m.revision<>p_expected_membership_revision then
    raise exception 'Stale review grant' using errcode='55000';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('a42-grant:'||uid::text||':'||p_request_id::text,0));
  select * into prior from offline_b1_private.a42_review_grants g where g.organization_id=p_organization_id
    and g.user_id=p_user_id order by g.revision desc limit 1;
  select * into receipt from offline_b1_private.a42_review_grants g where g.actor_id=uid and g.request_id=p_request_id;
  if found then
    if receipt.organization_id<>p_organization_id or receipt.user_id<>p_user_id or receipt.active<>p_active
      or receipt.revision<>p_expected_revision+1 or receipt.membership_revision<>p_expected_membership_revision
      or receipt.head_revision<>p_expected_head_revision then
      raise exception 'Dispute request conflicts' using errcode='23505';
    end if;
    if receipt.revision<>prior.revision then raise exception 'Stale review grant' using errcode='55000'; end if;
    replay:=true;
  else
    if coalesce(prior.revision,0)<>p_expected_revision then
      raise exception 'Stale review grant' using errcode='55000';
    end if;
    if (p_active and coalesce(prior.active and prior.membership_revision=m.revision,false))
      or (not p_active and not coalesce(prior.active,false)) then
      raise exception 'Review grant unchanged' using errcode='55000';
    end if;
    insert into offline_b1_private.a42_review_grants(organization_id,user_id,revision,membership_revision,head_revision,
      active,actor_id,request_id,recorded_at)
    values(p_organization_id,p_user_id,p_expected_revision+1,m.revision,h,p_active,uid,p_request_id,clock_timestamp())
    returning * into receipt;
  end if;
  if offline_b1_private.a42_verified_email(uid) is null or
    (p_active and offline_b1_private.a42_identity(p_user_id) is null) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  return (to_jsonb(receipt)-'revision'-'membership_revision'-'head_revision')||jsonb_build_object(
    'revision',receipt.revision::text,'membership_revision',receipt.membership_revision::text,
    'head_revision',receipt.head_revision::text,'replayed',replay);
end;
$$;

create function offline_b1_private.a42_submission_json(d offline_b1_private.a42_disputes)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('dispute_id',d.dispute_id,'event_id',d.event_id,'checkpoint_id',d.checkpoint_id,
    'request_id',d.request_id,'reason',d.reason,'submitted_at',d.submitted_at,'revision',1,'status','SUBMITTED');
$$;
create function offline_b1_private.a42_decision_json(d offline_b1_private.a42_decisions)
returns jsonb language sql stable set search_path='' as $$
  select jsonb_build_object('dispute_id',d.dispute_id,'request_id',d.request_id,'revision',d.revision,
    'status',d.outcome,'reason',d.reason,'physical_evidence_examined',d.physical_evidence_examined,
    'decided_at',d.decided_at,'reviewer_id',d.actor_id,'authority',split_part(d.authority_token,':',1),
    'escalation',d.revision=3);
$$;
create function public.submit_attendance_dispute_v1(p_event_id uuid,p_checkpoint_id uuid,p_request_id uuid,p_reason text)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); sid text; ev public.events%rowtype; deadline timestamptz; admitted timestamptz;
  d offline_b1_private.a42_disputes%rowtype; replay boolean:=false;
begin
  if p_checkpoint_id is null or p_request_id is null or not offline_b1_private.a42_reason_ok(p_reason) then
    raise exception 'Invalid dispute request' using errcode='22023';
  end if;
  -- Cheap caller-only snapshot filter, then repeat authoritative checks after locking.
  perform offline_b1_private.a42_read_committed();
  if not exists(select 1 from offline_b1_private.a4_original_results r
    where r.event_id=p_event_id and r.student_id=offline_b1_private.a42_identity(uid)) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  ev:=offline_b1_private.a42_event_lock(p_event_id);
  sid:=offline_b1_private.a42_lock_identity(uid);
  if not exists(select 1 from offline_b1_private.a4_original_results r where r.event_id=ev.id and r.student_id=sid) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('a42-submit:'||uid::text||':'||p_request_id::text,0));
  select * into d from offline_b1_private.a42_disputes x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if d.student_id<>sid then raise exception 'Dispute unavailable' using errcode='42501'; end if;
    if d.event_id<>ev.id or d.checkpoint_id<>p_checkpoint_id or d.reason<>p_reason then
      raise exception 'Dispute request conflicts' using errcode='23505';
    end if;
    replay:=true;
  else
    if not exists(select 1 from offline_b1_private.a2_obligations o where o.event_id=ev.id
      and o.student_id=sid and o.checkpoint_id=p_checkpoint_id and o.required
      and not exists(select 1 from public.attendance_scans s where s.event_id=o.event_id and s.student_id=o.student_id
        and s.checkpoint_id=o.checkpoint_id and s.outcome='accepted' and s.source='offline_v2')) then
      raise exception 'Dispute unavailable' using errcode='42501';
    end if;
    if exists(select 1 from offline_b1_private.a42_disputes x where x.event_id=ev.id and x.student_id=sid
      and x.checkpoint_id=p_checkpoint_id) then raise exception 'Dispute already submitted' using errcode='23505'; end if;
    select p.dispute_deadline into deadline from offline_b1_private.a4_publications p where p.event_id=ev.id;
    admitted:=clock_timestamp();
    if deadline is null or admitted>=deadline then raise exception 'Dispute deadline elapsed' using errcode='55000'; end if;
    insert into offline_b1_private.a42_disputes(event_id,student_id,checkpoint_id,actor_id,request_id,reason,submitted_at)
      values(ev.id,sid,p_checkpoint_id,uid,p_request_id,p_reason,admitted) returning * into d;
  end if;
  if offline_b1_private.a42_identity(uid) is distinct from sid then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return offline_b1_private.a42_submission_json(d)||jsonb_build_object('replayed',replay);
end;
$$;

create function public.decide_attendance_dispute_v1(p_event_id uuid,p_dispute_id uuid,p_request_id uuid,
  p_expected_revision integer,p_authority_token text,p_outcome text,p_reason text,p_physical_evidence_examined boolean,
  p_escalation boolean)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); sid text; token text; ev public.events%rowtype; d offline_b1_private.a42_disputes%rowtype;
  prior offline_b1_private.a42_decisions%rowtype; receipt offline_b1_private.a42_decisions%rowtype; replay boolean:=false;
  admission_token text;
begin
  if p_dispute_id is null or p_request_id is null or p_expected_revision is null or p_expected_revision not in (1,2)
    or p_authority_token is null or length(p_authority_token)>100 or p_outcome is null
    or p_outcome not in ('APPROVED_EXCUSE','APPROVED_ATTENDANCE_CORRECTION','REJECTED')
    or not offline_b1_private.a42_reason_ok(p_reason) or p_physical_evidence_examined is null or p_escalation is null then
    raise exception 'Invalid dispute decision' using errcode='22023';
  end if;
  perform offline_b1_private.a42_read_committed();
  select offline_b1_private.a42_decision_authority(e.organization_id,uid,candidate_dispute,p_escalation)
    into admission_token from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
    join offline_b1_private.a42_disputes candidate_dispute on candidate_dispute.event_id=e.id and candidate_dispute.dispute_id=p_dispute_id
    where e.id=p_event_id and e.state='FINALIZED'
      and candidate_dispute.student_id<>offline_b1_private.a42_identity(uid) and candidate_dispute.actor_id<>uid;
  if admission_token is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  ev:=offline_b1_private.a42_event_lock(p_event_id);
  token:=offline_b1_private.a42_lock_reviewer(ev.organization_id,uid,admission_token='admin',
    admission_token='admin' and not p_escalation);
  sid:=offline_b1_private.a42_identity(uid);
  select * into d from offline_b1_private.a42_disputes x where x.event_id=ev.id and x.dispute_id=p_dispute_id;
  if not found or sid is null or (sid=d.student_id or uid=d.actor_id) or (p_escalation and token<>'admin') then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  if token='admin' and not p_escalation and not offline_b1_private.a42_all_reviewers_conflicted(ev.organization_id,d.student_id,d.actor_id) then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  if token<>p_authority_token then raise exception 'Stale review authority' using errcode='55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('a42-decision:'||uid::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.a42_decisions x where x.actor_id=uid and x.request_id=p_request_id;
  if found then
    if receipt.dispute_id<>d.dispute_id or receipt.revision<>p_expected_revision+1
      or (receipt.revision=3)<>p_escalation or receipt.outcome<>p_outcome or receipt.reason<>p_reason
      or receipt.physical_evidence_examined<>p_physical_evidence_examined then
      raise exception 'Dispute request conflicts' using errcode='23505';
    end if;
    if receipt.authority_token<>token or receipt.reviewer_student_id<>sid then
      raise exception 'Stale review authority' using errcode='55000';
    end if;
    replay:=true;
  else
    select * into prior from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id
      order by x.revision desc limit 1;
    if coalesce(prior.revision,1)<>p_expected_revision
      or (p_escalation and (prior.revision is distinct from 2 or prior.outcome is distinct from 'REJECTED' or prior.authority_token='admin'))
      or (not p_escalation and prior.revision is not null) then
      raise exception 'Stale dispute decision' using errcode='55000';
    end if;
    insert into offline_b1_private.a42_decisions(dispute_id,revision,actor_id,reviewer_student_id,request_id,
      authority_token,outcome,reason,physical_evidence_examined,decided_at)
      values(d.dispute_id,p_expected_revision+1,uid,sid,p_request_id,token,p_outcome,p_reason,p_physical_evidence_examined,clock_timestamp())
      returning * into receipt;
  end if;
  if offline_b1_private.a42_identity(uid) is distinct from sid or
    offline_b1_private.a42_decision_authority(ev.organization_id,uid,d,p_escalation) is distinct from token then
    raise exception 'Dispute unavailable' using errcode='42501';
  end if;
  return offline_b1_private.a42_decision_json(receipt)||jsonb_build_object('replayed',replay);
end;
$$;

-- All amounts are derived, never stored as a mutable second attendance balance.
create view offline_b1_private.a42_slots with (security_invoker=true) as
select r.event_id,r.student_id,c.id as checkpoint_id,c.label as checkpoint_label,
  c.direction as checkpoint_direction,c.sort_order as checkpoint_sort_order,o.required,o.rate_centavos,
  s.scan_id is not null as accepted_evidence,
  case when o.required and s.scan_id is null then o.rate_centavos else 0 end as missed_centavos,
  d.dispute_id,coalesce(v.revision,case when d.dispute_id is not null then 1 else 0 end) as revision,
  case when not o.required then 'optional' when s.scan_id is not null then 'scanned'
    when v.outcome='APPROVED_EXCUSE' then 'excused'
    when v.outcome='APPROVED_ATTENDANCE_CORRECTION' then 'reviewer-credited' else 'missed' end as disposition
from offline_b1_private.a4_original_results r
join offline_b1_private.a2_obligations o on o.event_id=r.event_id and o.student_id=r.student_id
join public.event_checkpoints c on c.event_id=o.event_id and c.id=o.checkpoint_id
left join public.attendance_scans s on s.event_id=o.event_id and s.student_id=o.student_id
  and s.checkpoint_id=o.checkpoint_id and s.outcome='accepted' and s.source='offline_v2'
left join offline_b1_private.a42_disputes d on d.event_id=o.event_id and d.student_id=o.student_id and d.checkpoint_id=o.checkpoint_id
left join lateral (select x.revision,x.outcome from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id
  order by x.revision desc limit 1) v on true;

create function offline_b1_private.a42_dispute_json(p_dispute uuid)
returns jsonb language sql stable set search_path='' as $$
  select offline_b1_private.a42_submission_json(d)||jsonb_build_object(
    'revision',coalesce((select max(x.revision) from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id),1),
    'status',coalesce((select x.outcome from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id order by x.revision desc limit 1),'SUBMITTED'),
    'decisions',(select coalesce(jsonb_agg(offline_b1_private.a42_decision_json(x) order by x.revision),'[]'::jsonb)
      from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id))
  from offline_b1_private.a42_disputes d where d.dispute_id=p_dispute;
$$;
create function offline_b1_private.a42_projection(p_event uuid,p_student text,p_detail boolean)
returns jsonb language sql stable set search_path='' as $$
  with slots as materialized (select x.* from offline_b1_private.a42_slots x
    where x.event_id=p_event and x.student_id=p_student order by x.checkpoint_sort_order,x.checkpoint_id limit 65),
  totals as (select count(*) as n, count(*) filter(where required and disposition<>'excused') as req,
    count(*) filter(where required and disposition in ('scanned','reviewer-credited')) as sat,
    count(*) filter(where disposition='excused') as excused,
    count(*) filter(where disposition='reviewer-credited') as credited,
    coalesce(sum(rate_centavos) filter(where disposition='missed'),0) as amount,
    coalesce(sum(revision),0) as rev from slots)
  select jsonb_build_object('original',to_jsonb(r)-'student_id','effective',jsonb_build_object(
    'status',case when t.req=0 then 'NOT_REQUIRED' when t.sat=t.req then 'PRESENT'
      when t.sat=0 then 'ABSENT' else 'INCOMPLETE' end,
    'required_checkpoint_count',t.req,'satisfied_checkpoint_count',t.sat,'excused_checkpoint_count',t.excused,
    'reviewer_credited_checkpoint_count',t.credited,'assessed_centavos',t.amount,'revision',t.rev))
    ||case when p_detail then jsonb_build_object('checkpoints',(select jsonb_agg(
      (to_jsonb(x)-'student_id'-'event_id'-'dispute_id')||jsonb_build_object(
        'effective_required',x.required and x.disposition<>'excused',
        'effective_satisfied',x.required and x.disposition in ('scanned','reviewer-credited'),
        'effective_missed_centavos',case when x.disposition='missed' then x.rate_centavos else 0 end,
        'dispute',offline_b1_private.a42_dispute_json(x.dispute_id))
      order by x.checkpoint_sort_order,x.checkpoint_id) from slots x)) else '{}'::jsonb end
  from offline_b1_private.a4_original_results r cross join totals t
  where r.event_id=p_event and r.student_id=p_student and t.n between 1 and 64;
$$;

create function public.list_my_effective_attendance_v1(p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  perform offline_b1_private.a42_page(p_limit,p_offset);
  with caller as materialized(select offline_b1_private.a42_identity(auth.uid()) as sid),
  page as materialized(select r.* from offline_b1_private.a4_original_results r cross join caller c
    where r.student_id=c.sid order by r.published_at desc,r.event_id desc limit p_limit offset p_offset)
  select case when c.sid is null then null else (select coalesce(jsonb_agg(
    offline_b1_private.a42_projection(p.event_id,p.student_id,false) order by p.published_at desc,p.event_id desc),'[]'::jsonb)
    from page p) end into result from caller c;
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;
create function public.get_my_effective_attendance_v1(p_event_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  result:=offline_b1_private.a42_projection(p_event_id,offline_b1_private.a42_identity(auth.uid()),true);
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;
create function offline_b1_private.a42_review_item(d offline_b1_private.a42_disputes)
returns jsonb language sql stable set search_path='' as $$
  select offline_b1_private.a42_dispute_json(d.dispute_id)||jsonb_build_object('student_id',d.student_id,
    'checkpoint',to_jsonb(x)-'student_id'-'event_id'-'dispute_id',
    'attendance',offline_b1_private.a42_projection(d.event_id,d.student_id,false))
  from offline_b1_private.a42_slots x where x.event_id=d.event_id and x.student_id=d.student_id
    and x.checkpoint_id=d.checkpoint_id;
$$;
create function public.list_event_disputes_v1(p_event_id uuid,p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  perform offline_b1_private.a42_page(p_limit,p_offset);
  with caller as materialized(select e.id,e.organization_id,offline_b1_private.a42_identity(auth.uid()) as sid,
    coalesce(offline_b1_private.a42_authority(e.organization_id,auth.uid()),
      offline_b1_private.a42_admin_authority(e.organization_id,auth.uid())) as token
    from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
    where e.id=p_event_id and e.state='FINALIZED'),
  eligible as not materialized(select d.* from offline_b1_private.a42_disputes d cross join caller c
    where c.token is not null and d.event_id=c.id and d.student_id<>c.sid and d.actor_id<>auth.uid()
      and (c.token<>'admin' or offline_b1_private.a42_admin_visible(c.organization_id,d))),
  page as materialized(select * from eligible d
    order by d.submitted_at desc,d.dispute_id desc limit p_limit offset p_offset)
  select jsonb_build_object('event_id',c.id,'authority_token',c.token,'items',(select coalesce(jsonb_agg(
    offline_b1_private.a42_review_item(p) order by p.submitted_at desc,p.dispute_id desc),'[]'::jsonb) from page p))
    into result from caller c where c.token is not null and c.sid is not null
      and (c.token<>'admin' or exists(select 1 from eligible));
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;
create function public.get_event_dispute_v1(p_event_id uuid,p_dispute_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  with caller as materialized(select e.id,e.organization_id,offline_b1_private.a42_identity(auth.uid()) as sid,
    coalesce(offline_b1_private.a42_authority(e.organization_id,auth.uid()),
      offline_b1_private.a42_admin_authority(e.organization_id,auth.uid())) as token
    from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
    where e.id=p_event_id and e.state='FINALIZED')
  select offline_b1_private.a42_review_item(d)||jsonb_build_object('authority_token',c.token)
    into result from caller c join offline_b1_private.a42_disputes d on d.event_id=c.id and d.dispute_id=p_dispute_id
    where c.token is not null and c.sid is not null and d.student_id<>c.sid and d.actor_id<>auth.uid()
      and (c.token<>'admin' or offline_b1_private.a42_admin_visible(c.organization_id,d));
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

revoke all on offline_b1_private.a42_review_grants,offline_b1_private.a42_disputes,
  offline_b1_private.a42_decisions,offline_b1_private.a42_slots from public,anon,authenticated,service_role;
revoke all on function offline_b1_private.a42_immutable(),offline_b1_private.a42_dispute_insert_guard(),
  offline_b1_private.a42_decision_insert_guard(),offline_b1_private.a42_verified_email(uuid),
  offline_b1_private.a42_identity(uuid),offline_b1_private.a42_lock_identity(uuid),offline_b1_private.a42_read_committed(),
  offline_b1_private.a42_reason_ok(text),offline_b1_private.a42_page(integer,integer),
  offline_b1_private.a42_authority(uuid,uuid),offline_b1_private.a42_admin_authority(uuid,uuid),
  offline_b1_private.a42_conflict_candidates(uuid),offline_b1_private.a42_all_reviewers_conflicted(uuid,text,uuid),
  offline_b1_private.a42_decision_authority(uuid,uuid,offline_b1_private.a42_disputes,boolean),
  offline_b1_private.a42_admin_visible(uuid,offline_b1_private.a42_disputes),
  offline_b1_private.a42_event_lock(uuid),offline_b1_private.a42_lock_reviewer(uuid,uuid,boolean,boolean),
  offline_b1_private.a42_submission_json(offline_b1_private.a42_disputes),
  offline_b1_private.a42_decision_json(offline_b1_private.a42_decisions),
  offline_b1_private.a42_dispute_json(uuid),offline_b1_private.a42_projection(uuid,text,boolean),
  offline_b1_private.a42_review_item(offline_b1_private.a42_disputes)
  from public,anon,authenticated,service_role;
revoke all on function public.get_dispute_review_grant_v1(uuid,uuid),
  public.set_dispute_review_grant_v1(uuid,uuid,boolean,bigint,bigint,bigint,uuid),
  public.submit_attendance_dispute_v1(uuid,uuid,uuid,text),
  public.decide_attendance_dispute_v1(uuid,uuid,uuid,integer,text,text,text,boolean,boolean),
  public.list_my_effective_attendance_v1(integer,integer),public.get_my_effective_attendance_v1(uuid),
  public.list_event_disputes_v1(uuid,integer,integer),public.get_event_dispute_v1(uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function public.get_dispute_review_grant_v1(uuid,uuid),
  public.set_dispute_review_grant_v1(uuid,uuid,boolean,bigint,bigint,bigint,uuid),
  public.submit_attendance_dispute_v1(uuid,uuid,uuid,text),
  public.decide_attendance_dispute_v1(uuid,uuid,uuid,integer,text,text,text,boolean,boolean),
  public.list_my_effective_attendance_v1(integer,integer),public.get_my_effective_attendance_v1(uuid),
  public.list_event_disputes_v1(uuid,integer,integer),public.get_event_dispute_v1(uuid,uuid)
  to authenticated;
commit;
