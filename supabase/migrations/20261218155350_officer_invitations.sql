-- DASH-OFFICER-INVITATIONS-001. Staff only. Admission remains a separate operator action.
begin;

create table membership_private.staff_invitations (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  issuer uuid not null,
  head_revision bigint, -- null = issued under platform administrator authority
  request_id uuid not null,
  email text,
  event_ids uuid[] not null,
  issued_at timestamptz not null,
  expires_at timestamptz not null,
  status text not null default 'pending'
    check (status in ('pending','activated','cancelled','failed','expired')),
  resolved_at timestamptz,
  resolved_by uuid,
  failure text,
  membership jsonb,
  assignment_ids uuid[],
  unique (issuer,request_id),
  check (expires_at = issued_at + interval '336 hours'),
  check ((status='pending') = (email is not null)),
  check ((status='pending') = (resolved_at is null)),
  check ((status='activated') = (membership is not null)),
  check ((status='failed') = (failure is not null))
);
alter table membership_private.staff_invitations enable row level security;
revoke all on membership_private.staff_invitations from public, anon, authenticated, service_role;
create unique index staff_invitation_pending on membership_private.staff_invitations(email,organization_id)
  where status='pending';
create index staff_invitation_scope on membership_private.staff_invitations(organization_id,issued_at desc,id);

-- Admin grants have no revision. A later re-grant must not restore old intents.
create function membership_private.end_admin_invitations()
returns trigger language plpgsql security definer set search_path='' as $$
declare ts timestamptz:=clock_timestamp();
begin
  if tg_op='UPDATE' and new.user_id=old.user_id then return null; end if;
  update membership_private.staff_invitations
     set status=case when expires_at<=ts then 'expired' else 'failed' end,
         failure=case when expires_at>ts then 'authority_lost' end,
         resolved_at=least(ts,expires_at),email=null
   where issuer=old.user_id and head_revision is null and status='pending';
  return null;
end;
$$;
create trigger end_admin_invitations after delete or update of user_id on public.platform_admins
  for each row execute function membership_private.end_admin_invitations();

-- Share the existing serialized per-issuer membership budget. No target lookup at issuance.
alter table membership_private.operation_audit drop constraint operation_audit_operation_check,
  add constraint operation_audit_operation_check check
    (operation in ('assign','update','head_assign','head_update','rate_summary','deactivation_summary','invite')),
  drop constraint operation_audit_outcome_check,
  add constraint operation_audit_outcome_check check
    (outcome in ('assigned','already_member','updated','unchanged','state_conflict','membership_unavailable',
      'account_unavailable','organization_unavailable','invalid_input','request_mismatch','request_expired',
      'rate_limited','busy','deactivation_summary','issued','pending_conflict'));

-- Called only for the current manager. Never accept an actor or role from the client.
create function membership_private.invite_scope(org uuid)
returns bigint language plpgsql set search_path='' as $$
declare actor uuid:=membership_private.require_head();
begin
  if org is null or not public.hnu_verified_user() then
    raise insufficient_privilege using message='Forbidden';
  end if;
  if public.is_platform_admin() then
    perform membership_private.lock_authority(actor,null);
    perform 1 from public.organizations where id=org and active for share nowait;
    if not found then raise insufficient_privilege using message='Forbidden'; end if;
    return null;
  end if;
  return membership_private.lock_head(actor,org);
end;
$$;

-- Both legacy and registered successor events use the event row as serialization point.
create function membership_private.lock_invite_events(org uuid, ids uuid[])
returns boolean language plpgsql set search_path='' as $$
declare n integer;
begin
  perform e.id from public.events e
    where e.id=any(ids) and e.organization_id=org and e.state in ('DRAFT','OPEN')
      and (e.policy_version=1 or (e.policy_version=2 and exists (
        select from offline_b1_private.event_creation_receipts r
        where r.event_id=e.id and r.organization_id=org)))
    order by e.id for update of e;
  get diagnostics n=row_count;
  return n=cardinality(ids);
end;
$$;

create function membership_private.invite_view(i membership_private.staff_invitations)
returns jsonb language sql volatile set search_path='' as $$
  select jsonb_build_object('invitation_id',i.id,'organization_id',i.organization_id,
    'role','staff','event_ids',i.event_ids,'issued_at',i.issued_at,'expires_at',i.expires_at,
    'status',case when i.status='pending' and i.expires_at<=clock_timestamp() then 'expired' else i.status end,
    'email',case when i.status='pending' and i.expires_at>clock_timestamp() then i.email end,
    'failure',i.failure)
$$;

create function public.issue_staff_invitation(p_organization_id uuid,p_request_id uuid,
  p_email text,p_event_ids uuid[] default '{}')
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare
  actor uuid:=auth.uid();
  rev bigint:=membership_private.invite_scope(p_organization_id);
  addr text:=membership_private.valid_email(p_email);
  ids uuid[];
  i membership_private.staff_invitations;
  ts timestamptz;
  retry integer;
  outcome text;
begin
  if addr is null or p_request_id is null or p_event_ids is null or cardinality(p_event_ids)>32
     or array_ndims(p_event_ids)>1 then
    raise invalid_parameter_value using message='Invalid invitation';
  end if;
  ids:=array(select distinct x from unnest(p_event_ids) x where x is not null order by x);
  if cardinality(ids)<>cardinality(p_event_ids) or exists (
    select from auth.users u where u.id=actor and membership_private.normalized(u.email)=addr) then
    raise invalid_parameter_value using message='Invalid invitation';
  end if;

  perform membership_private.lock_rate(actor);
  select * into i from membership_private.staff_invitations
    where issuer=actor and request_id=p_request_id for update;
  if found then
    if i.organization_id<>p_organization_id or i.head_revision is distinct from rev
       or i.event_ids<>ids or (i.email is not null and i.email<>addr) then
      return jsonb_build_object('status','request_mismatch');
    end if;
    -- After erasure we cannot verify the recipient, even on an exact retry.
    if i.email is null then
      return jsonb_build_object('status','request_not_replayable');
    end if;
    return membership_private.invite_view(i);
  end if;
  ts:=clock_timestamp();
  retry:=membership_private.budget(actor,ts);
  if retry>0 then return jsonb_build_object('status','rate_limited','retry_after_seconds',retry); end if;
  if not membership_private.lock_invite_events(p_organization_id,ids) then
    outcome:='invalid_input';
  else
    update membership_private.staff_invitations set status='expired',email=null,resolved_at=expires_at
      where organization_id=p_organization_id and email=addr and status='pending' and expires_at<=clock_timestamp();
    ts:=clock_timestamp();
    insert into membership_private.staff_invitations
      (organization_id,issuer,head_revision,request_id,email,event_ids,issued_at,expires_at)
      values(p_organization_id,actor,rev,p_request_id,addr,ids,ts,ts+interval '336 hours')
      on conflict do nothing returning * into i;
    outcome:=case when found then 'issued' else 'pending_conflict' end;
  end if;
  perform membership_private.record_attempt(actor,ts,'invite',null,p_organization_id,'staff',
    outcome,true,null,null);
  if outcome='issued' then return membership_private.invite_view(i); end if;
  return jsonb_build_object('status',outcome);
end;
$$;

create function public.list_staff_invitations(p_organization_id uuid,p_limit integer default 50,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare rev bigint:=membership_private.invite_scope(p_organization_id);
begin
  if p_limit is null or p_limit not between 1 and 100 or p_offset is null or p_offset<0 then
    raise invalid_parameter_value using message='Invalid page';
  end if;
  return (select coalesce(jsonb_agg(membership_private.invite_view(i) order by i.issued_at desc,i.id),'[]')
    from (select * from membership_private.staff_invitations
          where organization_id=p_organization_id and (rev is null or (issuer=auth.uid() and head_revision=rev))
          order by issued_at desc,id limit p_limit offset p_offset) i);
end;
$$;

create function public.cancel_staff_invitation(p_organization_id uuid,p_invitation_id uuid)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare rev bigint:=membership_private.invite_scope(p_organization_id);
  i membership_private.staff_invitations;
  ts timestamptz;
begin
  select * into i from membership_private.staff_invitations where id=p_invitation_id
    and organization_id=p_organization_id and (rev is null or (issuer=auth.uid() and head_revision=rev))
    for update;
  if not found then raise insufficient_privilege using message='Forbidden'; end if;
  if i.status='pending' then
    ts:=clock_timestamp();
    update membership_private.staff_invitations set email=null,
      status=case when expires_at<=ts then 'expired' else 'cancelled' end,
      resolved_at=least(expires_at,ts),resolved_by=case when expires_at>ts then auth.uid() end
      where id=i.id returning * into i;
  end if;
  return membership_private.invite_view(i);
end;
$$;

-- A linked identity alone does not establish an OAuth sign-in. Bind to this
-- Auth session and the verified Google address, never user_metadata or JWT email.
create function membership_private.google_target(target uuid,addr text)
returns boolean language sql volatile set search_path='' as $$
  select public.hnu_verified_user() and identity_private.unique_auth_email(addr,target)
    and exists (
      select from auth.sessions s
      join auth.mfa_amr_claims c on c.session_id=s.id and c.authentication_method='oauth'
      join auth.identities i on i.user_id=s.user_id and i.provider='google'
      join auth.users u on u.id=s.user_id
      where s.id=(auth.jwt()->>'session_id')::uuid and s.user_id=target
        and u.deleted_at is null and (u.banned_until is null or u.banned_until<=clock_timestamp())
        and (s.not_after is null or s.not_after>clock_timestamp())
        and membership_private.valid_email(i.email)=addr and i.identity_data->>'email_verified'='true'
        and not exists (select from auth.identities other where other.user_id=target
                        and other.provider not in ('email','google')))
$$;

-- The caller is the invitee, NOT the manager. Recheck the stored grantor under
-- locks without rewriting auth.uid(), promoting a Head, or changing tenures.
create function membership_private.lock_invite_issuer(i membership_private.staff_invitations)
returns boolean language plpgsql set search_path='' as $$
begin
  perform 1 from public.organizations where id=i.organization_id and active for share;
  if not found then return false; end if;
  perform 1 from auth.users u where u.id=i.issuer and u.email_confirmed_at is not null
    and u.is_anonymous is not true and u.deleted_at is null
    and (u.banned_until is null or u.banned_until<=clock_timestamp())
    and identity_private.admitted(u.email,u.id) for share;
  if not found then return false; end if;
  if i.head_revision is null then
    perform 1 from public.platform_admins where user_id=i.issuer for share;
  else
    perform 1 from public.organization_memberships where organization_id=i.organization_id
      and user_id=i.issuer and role='leader' and active and revision=i.head_revision for share;
  end if;
  return found;
end;
$$;

create function public.activate_staff_invitations()
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare
  target uuid:=membership_private.require_head(); -- authenticated caller + READ COMMITTED
  addr text;
  i membership_private.staff_invitations;
  m public.organization_memberships;
  assignments uuid[];
  problem text;
  ts timestamptz;
  activated integer:=0;
  failed integer:=0;
  expired integer:=0;
begin
  select membership_private.valid_email(u.email) into addr from auth.users u where u.id=target for share;
  if addr is null or not membership_private.google_target(target,addr) then
    raise insufficient_privilege using message='Verified Google session required';
  end if;
  -- Lock before eligibility checks. PostgreSQL rechecks pending after a wait.
  for i in select * from membership_private.staff_invitations
    where email=addr and status='pending' order by id limit 10 for update
  loop
    problem:=null;
    if i.expires_at>clock_timestamp() then
      if i.issuer=target or not membership_private.lock_invite_events(i.organization_id,i.event_ids) then
        problem:='ineligible';
      elsif not membership_private.lock_invite_issuer(i) then
        problem:='authority_lost';
      else
        -- A unique conflict on even the last assignment undoes this invitation's
        -- entire write set. Never reuse, reactivate or overwrite existing grants.
        begin
          insert into public.organization_memberships(organization_id,user_id,role,granted_by)
            values(i.organization_id,target,'staff',i.issuer) returning * into m;
          with created as (
            insert into public.event_staff(event_id,staff_user_id,assigned_by)
              select x,target,i.issuer from unnest(i.event_ids) x returning id,event_id
          ) select coalesce(array_agg(id order by event_id),'{}') into assignments from created;
          -- A historical orphan period must not become effective by accident.
          if exists (select from public.event_staff a join public.events e on e.id=a.event_id
            where a.staff_user_id=target and e.organization_id=i.organization_id
              and a.revoked_at is null and not (a.id=any(assignments))) then
            raise sqlstate 'PZ003';
          end if;
          if not membership_private.google_target(target,addr) then
            raise insufficient_privilege using message='Verified Google session required';
          end if;
          ts:=clock_timestamp();
          if ts>=i.expires_at then raise sqlstate 'PZ002'; end if;
        exception
          when unique_violation or sqlstate 'PZ003' then problem:='conflict';
          when sqlstate 'PZ002' then problem:='expired';
        end;
        if problem is null then
          perform membership_private.record_attempt(i.issuer,ts,
            case when i.head_revision is null then 'assign' else 'head_assign' end,
            null,i.organization_id,'staff','assigned',false,membership_private.snapshot(m),null);
          update membership_private.staff_invitations set status='activated',email=null,
            resolved_by=target,resolved_at=ts,membership=membership_private.snapshot(m),
            assignment_ids=assignments where id=i.id;
          activated:=activated+1;
          continue;
        end if;
      end if;
    end if;
    ts:=clock_timestamp();
    if ts>=i.expires_at or problem='expired' then
      update membership_private.staff_invitations set status='expired',email=null,
        resolved_at=expires_at where id=i.id;
      expired:=expired+1;
    else
      update membership_private.staff_invitations set status='failed',email=null,
        resolved_at=ts,failure=problem where id=i.id;
      failed:=failed+1;
    end if;
  end loop;
  return jsonb_build_object('status','ok','activated',activated,'failed',failed,'expired',expired,
    'more',exists(select from membership_private.staff_invitations where email=addr and status='pending'));
exception when lock_not_available or deadlock_detected then
  return jsonb_build_object('status','busy');
end;
$$;

-- Same bounded, operator-only retention as membership telemetry. An untouched
-- expired invitation is already inert even if housekeeping never runs.
create function membership_private.prune_staff_invitations(p_limit integer)
returns integer language plpgsql set search_path='' as $$
declare n integer;
begin
  if p_limit is null or p_limit not between 1 and 1000 then
    raise invalid_parameter_value using message='Invalid cleanup limit';
  end if;
  delete from membership_private.staff_invitations where id in (
    select id from membership_private.staff_invitations
    where coalesce(resolved_at,expires_at) < clock_timestamp() -
      case when status='activated' then interval '365 days' else interval '30 days' end
    order by issued_at,id limit p_limit for update skip locked);
  get diagnostics n=row_count;
  return n;
end;
$$;

revoke all on function membership_private.end_admin_invitations(),
  membership_private.invite_scope(uuid),
  membership_private.lock_invite_events(uuid,uuid[]),
  membership_private.invite_view(membership_private.staff_invitations),
  membership_private.google_target(uuid,text),
  membership_private.lock_invite_issuer(membership_private.staff_invitations),
  membership_private.prune_staff_invitations(integer)
  from public,anon,authenticated,service_role;
revoke all on function public.issue_staff_invitation(uuid,uuid,text,uuid[]),
  public.list_staff_invitations(uuid,integer,integer),public.cancel_staff_invitation(uuid,uuid),
  public.activate_staff_invitations() from public,anon,authenticated,service_role;
grant execute on function public.issue_staff_invitation(uuid,uuid,text,uuid[]),
  public.list_staff_invitations(uuid,integer,integer),public.cancel_staff_invitation(uuid,uuid),
  public.activate_staff_invitations() to authenticated;
commit;
