-- DASH-AUTH-IMPLEMENTATION-001 (Corrective Revision R1):
-- Native Supabase Student Authentication, Existing-Account Continuity, and Closed-Alpha Onboarding
--
-- Establishes:
--   1. Student-only account security registry (`identity_private.account_security`),
--      authoritative institutional Google identity registry (`identity_private.institutional_identities`),
--      and immutable append-only lifecycle audit log (`identity_private.account_lifecycle_audit`).
--   2. Server-only login identifier resolution (`service_resolve_login_email_v1`),
--      authorized student provisioning (`can_authorize_account_provisioning_v1`,
--      `service_register_provisioned_account_v1`), existing-account continuity transition &
--      exception classification (`service_transition_existing_account_v1`,
--      `service_list_legacy_account_exceptions_v1`), and assisted recovery
--      (`service_initiate_assisted_recovery_v1`).
--   3. Closed-alpha compatible mandatory two-step onboarding (`is_onboarding_eligible`,
--      updated `check_alpha_request`): every provisioned student must complete BOTH
--      >=12-character password replacement AND verified `@hnu.edu.ph` Google linking
--      before `hnu_verified_user()` unlocks normal operational RPCs and RLS.
--   4. Post-recovery session fencing (`fence_sessions_after_recovery_v1`, `session_valid_after`).
--   5. Removal of obsolete inline `@hnu.edu.ph` / `students.institutional_email` assumptions
--      across operational, attendance, dispute, and Mobile 5-key identity RPCs while
--      preserving 100% compatibility for pre-migration legacy `@hnu.edu.ph` accounts.

begin;

-- =============================================================================
-- 1. Private identity & security tables
-- =============================================================================

create table identity_private.account_security (
  user_id uuid primary key references auth.users(id) on delete restrict,
  account_kind text not null default 'student' check (account_kind = 'student'),
  login_identifier text not null unique check (
    login_identifier = lower(btrim(login_identifier))
    and login_identifier collate "C" ~ '^[a-z0-9][a-z0-9._-]{0,63}$'
  ),
  display_name text not null check (length(btrim(display_name)) between 1 and 160),
  must_change_password boolean not null default true,
  initial_pw_hash_digest text not null check (initial_pw_hash_digest ~ '^[0-9a-f]{64}$'),
  password_changed_at timestamptz,
  session_valid_after timestamptz,
  suspended_at timestamptz,
  provisioned_by uuid references auth.users(id) on delete restrict,
  provisioned_org_id uuid references public.organizations(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table identity_private.institutional_identities (
  user_id uuid primary key references auth.users(id) on delete restrict,
  hnu_email text not null unique check (
    hnu_email = membership_private.valid_email(hnu_email)
    and hnu_email collate "C" ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'
  ),
  google_identity_id uuid not null unique,
  linked_at timestamptz not null default now()
);

create table identity_private.account_lifecycle_audit (
  id bigint generated always as identity primary key,
  event_type text not null check (
    event_type in (
      'provisioned',
      'legacy_transitioned',
      'password_rotated',
      'hnu_linked',
      'hnu_unlinked',
      'recovery_fenced',
      'assisted_recovery'
    )
  ),
  target_user_id uuid not null references auth.users(id) on delete restrict,
  actor_user_id uuid references auth.users(id) on delete restrict,
  organization_id uuid references public.organizations(id) on delete restrict,
  occurred_at timestamptz not null default now()
);

create function identity_private.prevent_account_audit_mutation()
returns trigger language plpgsql set search_path = '' as $fn$
begin
  raise exception 'Account lifecycle audit rows are immutable' using errcode = '42501';
end;
$fn$;

create trigger account_lifecycle_audit_immutable
  before update or delete on identity_private.account_lifecycle_audit
  for each row execute function identity_private.prevent_account_audit_mutation();

alter table identity_private.account_security enable row level security;
alter table identity_private.institutional_identities enable row level security;
alter table identity_private.account_lifecycle_audit enable row level security;

revoke all on identity_private.account_security,
  identity_private.institutional_identities,
  identity_private.account_lifecycle_audit
  from public, anon, authenticated, service_role;
revoke all on function identity_private.prevent_account_audit_mutation()
  from public, anon, authenticated, service_role;

-- =============================================================================
-- 2. Private identity resolution, uniqueness, onboarding, and fencing helpers
-- =============================================================================

create function identity_private.unique_hnu_email(n text, uid uuid)
returns boolean language sql stable security definer set search_path = '' as $fn$
  select n is not null
    and uid is not null
    and membership_private.valid_email(n) = n
    and not exists (
      select 1 from auth.users u
      where u.id <> uid
        and u.deleted_at is null
        and membership_private.normalized(u.email) = n
    )
    and not exists (
      select 1 from auth.identities i
      where i.user_id <> uid
        and i.provider = 'google'
        and membership_private.normalized(coalesce(i.email, i.identity_data->>'email', '')) = n
    )
    and not exists (
      select 1 from identity_private.institutional_identities l
      where l.user_id <> uid
        and l.hnu_email = n
    );
$fn$;

-- Enforces post-recovery session fencing for the caller's own active JWT.
-- Fails closed if session_valid_after is set and the JWT carries neither session_id nor iat.
create function identity_private.session_fenced_ok(uid uuid, p_valid_after timestamptz)
returns boolean language plpgsql stable security definer set search_path = '' as $fn$
declare
  v_claims jsonb;
  v_sid_text text;
  v_sid uuid;
  v_iat_text text;
  v_iat bigint;
begin
  if p_valid_after is null then
    return true;
  end if;
  if auth.uid() is distinct from uid then
    return true;
  end if;

  v_claims := auth.jwt();
  v_sid_text := nullif(btrim(coalesce(v_claims->>'session_id', '')), '');
  if v_sid_text is not null then
    begin
      v_sid := v_sid_text::uuid;
    exception when invalid_text_representation then
      return false;
    end;
    return exists (
      select 1 from auth.sessions s
      where s.id = v_sid
        and s.user_id = uid
        and (s.not_after is null or s.not_after > now())
        and s.created_at >= p_valid_after
    );
  end if;

  v_iat_text := nullif(btrim(coalesce(v_claims->>'iat', '')), '');
  if v_iat_text is not null and v_iat_text ~ '^[0-9]+$' then
    v_iat := v_iat_text::bigint;
    return to_timestamp(v_iat) >= p_valid_after;
  end if;

  return false;
end;
$fn$;

-- Resolves a user's verified unique @hnu.edu.ph email:
--   - Provisioned/transitioned student accounts: ONLY from a live verified linked Google
--     identity recorded in identity_private.institutional_identities.
--   - Legacy pre-migration accounts: from verified linked Google or strict confirmed primary @hnu.edu.ph.
create function identity_private.resolved_hnu_email(uid uuid)
returns text language plpgsql stable security definer set search_path = '' as $fn$
declare
  u auth.users%rowtype;
  v_is_managed boolean;
  v_linked_email text;
  v_linked_gid uuid;
  primary_hnu text := null;
  google_hnu text := null;
  google_count integer := 0;
  hnu_addr text := null;
begin
  if uid is null then return null; end if;
  select * into u from auth.users
   where id = uid
     and email_confirmed_at is not null
     and is_anonymous is not true
     and deleted_at is null
     and (banned_until is null or banned_until <= now());
  if not found then return null; end if;

  select exists (select 1 from identity_private.account_security s where s.user_id = uid)
    into v_is_managed;

  if v_is_managed then
    select l.hnu_email, l.google_identity_id
      into v_linked_email, v_linked_gid
      from identity_private.institutional_identities l
     where l.user_id = uid;
    if v_linked_email is null or v_linked_gid is null then
      return null;
    end if;
    if not exists (
      select 1 from auth.identities i
       where i.id = v_linked_gid
         and i.user_id = uid
         and i.provider = 'google'
         and i.identity_data->>'email_verified' = 'true'
         and membership_private.valid_email(coalesce(i.email, i.identity_data->>'email')) = v_linked_email
    ) then
      return null;
    end if;
    if not identity_private.unique_hnu_email(v_linked_email, uid) then
      return null;
    end if;
    return v_linked_email;
  end if;

  if lower(coalesce(u.email, '')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$' then
    primary_hnu := membership_private.valid_email(u.email);
  end if;

  select count(distinct membership_private.valid_email(coalesce(i.email, i.identity_data->>'email'))),
         min(membership_private.valid_email(coalesce(i.email, i.identity_data->>'email')))
    into google_count, google_hnu
    from auth.identities i
   where i.user_id = uid
     and i.provider = 'google'
     and i.identity_data->>'email_verified' = 'true'
     and lower(coalesce(i.email, i.identity_data->>'email', '')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$';

  if google_count > 1 then return null; end if;
  if primary_hnu is not null and google_hnu is not null and primary_hnu <> google_hnu then
    return null;
  end if;

  hnu_addr := coalesce(google_hnu, primary_hnu);
  if hnu_addr is null then return null; end if;
  if not identity_private.unique_hnu_email(hnu_addr, uid) then return null; end if;
  return hnu_addr;
end;
$fn$;

-- True ONLY for an admin-provisioned/transitioned active student currently completing
-- mandatory onboarding (password rotation and/or HNU Google linking). Used by
-- check_alpha_request() so onboarding remains reachable under closed alpha without
-- relaxing hnu_verified_user() on any operational RPC or RLS policy.
create function identity_private.is_onboarding_eligible(uid uuid)
returns boolean language plpgsql stable security definer set search_path = '' as $fn$
declare
  acc identity_private.account_security%rowtype;
begin
  if uid is null then return false; end if;

  if not exists (select 1 from identity_private.admission) then
    return false;
  end if;

  if not exists (
    select 1 from auth.users u
     where u.id = uid
       and u.email_confirmed_at is not null
       and u.is_anonymous is not true
       and u.deleted_at is null
       and (u.banned_until is null or u.banned_until <= now())
  ) then
    return false;
  end if;

  select * into acc from identity_private.account_security s where s.user_id = uid;
  if not found then return false; end if;
  if acc.suspended_at is not null then return false; end if;
  if not identity_private.session_fenced_ok(uid, acc.session_valid_after) then
    return false;
  end if;

  if not exists (
    select 1
      from public.profiles p
      join public.students st on st.student_id = p.student_id
     where p.user_id = uid
       and st.active
       and lower(st.student_id) = acc.login_identifier
  ) then
    return false;
  end if;

  return acc.must_change_password or identity_private.resolved_hnu_email(uid) is null;
end;
$fn$;

-- Authoritative operational verification predicate shared by hnu_verified_user()
-- and all organization, event, staff, offline-capture, finalization, and dispute RPCs.
-- Student-only enforcement (R3): every provisioned/transitioned account requires an active
-- masterlist student binding, completed >=12-char password rotation, verified unique
-- @hnu.edu.ph Google identity, unsuspended status, and valid unfenced session.
create function identity_private.is_verified_account(uid uuid)
returns boolean language plpgsql stable security definer set search_path = '' as $fn$
declare
  u auth.users%rowtype;
  acc identity_private.account_security%rowtype;
begin
  if uid is null then return false; end if;

  if not exists (select 1 from identity_private.admission) then
    return false;
  end if;

  select * into u from auth.users
   where id = uid
     and email_confirmed_at is not null
     and is_anonymous is not true
     and deleted_at is null
     and (banned_until is null or banned_until <= now());
  if not found then return false; end if;

  select * into acc from identity_private.account_security s where s.user_id = uid;
  if found then
    if acc.suspended_at is not null or acc.must_change_password then
      return false;
    end if;
    if not identity_private.session_fenced_ok(uid, acc.session_valid_after) then
      return false;
    end if;
    if identity_private.resolved_hnu_email(uid) is null then
      return false;
    end if;
    return exists (
      select 1
        from public.profiles p
        join public.students st on st.student_id = p.student_id
       where p.user_id = uid
         and st.active
         and lower(st.student_id) = acc.login_identifier
    );
  end if;

  -- Legacy pre-migration account path: preserves exact institutional + closed-alpha semantics.
  return identity_private.admitted(u.email, u.id);
end;
$fn$;

-- Resolves an active student_id for either:
--   - Provisioned/transitioned student accounts (bound via profiles + account_security,
--     requiring zero students.institutional_email directory entry), or
--   - Legacy pre-migration @hnu.edu.ph accounts (preserving exact institutional_email matching).
create function identity_private.resolved_student_id(uid uuid)
returns text language plpgsql stable security definer set search_path = '' as $fn$
declare
  acc identity_private.account_security%rowtype;
  v_sid text;
  v_email text;
begin
  if uid is null then return null; end if;

  select * into acc from identity_private.account_security s where s.user_id = uid;
  if found then
    if not identity_private.is_verified_account(uid) then
      return null;
    end if;
    select s.student_id into v_sid
      from public.profiles p
      join public.students s on s.student_id = p.student_id
     where p.user_id = uid
       and s.active
       and lower(s.student_id) = acc.login_identifier;
    return v_sid;
  end if;

  -- Legacy pre-migration student resolution path (pure STABLE check).
  select membership_private.valid_email(u.email) into v_email
    from auth.users u
   where u.id = uid
     and u.email_confirmed_at is not null
     and u.deleted_at is null;
  if v_email is null or exists (
    select 1 from auth.users x
     where x.id <> uid
       and membership_private.valid_email(x.email) = v_email
  ) then
    return null;
  end if;

  select s.student_id into v_sid
    from public.profiles p
    join public.students s on s.student_id = p.student_id
   where p.user_id = uid
     and s.active
     and s.institutional_email = v_email;
  return v_sid;
end;
$fn$;

-- Derived organization membership (AUTH-R1-01 / AUTH-R1-02):
-- Reuses the single authoritative institutional masterlist (`public.students`) and
-- each organization's configured student population (`offline_b1_private.a2_population`).
-- Fails closed if the organization has no configured population or the student is inactive.
create function identity_private.student_in_org_population(
  p_organization_id uuid,
  p_student_id text
)
returns boolean language sql stable security definer set search_path = '' as $fn$
  select p_organization_id is not null
    and p_student_id is not null
    and exists (
      select 1
        from public.students s
        join offline_b1_private.a2_population pop
          on pop.organization_id = p_organization_id
         and pop.program_code = s.program_code
         and pop.year_level = s.year_level
       where s.student_id = p_student_id
         and s.active
    );
$fn$;

create function identity_private.user_in_org_population(
  p_organization_id uuid,
  p_user_id uuid
)
returns boolean language sql stable security definer set search_path = '' as $fn$
  select p_organization_id is not null
    and p_user_id is not null
    and identity_private.student_in_org_population(
      p_organization_id,
      identity_private.resolved_student_id(p_user_id)
    );
$fn$;

-- Authoritative per-organization officer eligibility check (AUTH-R2-02 / AUTH-R3):
-- Managed student accounts ALWAYS require current membership in the organization's
-- configured a2_population (including failing closed on an empty population).
-- Pre-migration un-transitioned accounts with a resolved student_id require current
-- population membership whenever a2_population is configured. Students who leave an
-- organization lose officer eligibility there while retaining their eligible DASH
-- account and all historical attendance, frozen rosters, and audit attribution.
create function identity_private.is_org_officer_eligible(
  p_organization_id uuid,
  p_user_id uuid
)
returns boolean language plpgsql stable security definer set search_path = '' as $fn$
begin
  if p_organization_id is null or p_user_id is null then
    return false;
  end if;
  if not identity_private.is_verified_account(p_user_id) then
    return false;
  end if;
  if exists (select 1 from identity_private.account_security s where s.user_id = p_user_id) then
    return identity_private.user_in_org_population(p_organization_id, p_user_id);
  end if;
  if exists (select 1 from offline_b1_private.a2_population pop where pop.organization_id = p_organization_id)
     and identity_private.resolved_student_id(p_user_id) is not null then
    return identity_private.user_in_org_population(p_organization_id, p_user_id);
  end if;
  return true;
end;
$fn$;

revoke all on function identity_private.unique_hnu_email(text, uuid),
  identity_private.session_fenced_ok(uuid, timestamptz),
  identity_private.resolved_hnu_email(uuid),
  identity_private.is_onboarding_eligible(uuid),
  identity_private.is_verified_account(uuid),
  identity_private.resolved_student_id(uuid),
  identity_private.student_in_org_population(uuid, text),
  identity_private.user_in_org_population(uuid, uuid),
  identity_private.is_org_officer_eligible(uuid, uuid)
  from public, anon, authenticated, service_role;

-- =============================================================================
-- 3. Central verification gate, closed-alpha pre-request compatibility, and
--    server-only provisioning / transition / login / recovery RPCs
-- =============================================================================

create or replace function public.hnu_verified_user()
returns boolean language sql stable security definer set search_path = '' as $fn$
  select identity_private.is_verified_account(auth.uid());
$fn$;

-- Closed-alpha PostgREST pre-request hook (R2): preserves strict fail-closed denial
-- for unprovisioned/revoked callers while allowing admin-provisioned students to reach
-- onboarding RPCs before operational admission. Operational RPCs/RLS still require
-- public.hnu_verified_user() = true.
create or replace function public.check_alpha_request()
returns void language plpgsql stable security definer set search_path = '' as $fn$
begin
  if not exists (select 1 from identity_private.admission) then
    raise insufficient_privilege using message = 'Account not eligible';
  end if;
  if not exists (select 1 from identity_private.admission where alpha_owner is null)
     and not public.hnu_verified_user()
     and not identity_private.is_onboarding_eligible(auth.uid()) then
    raise insufficient_privilege using message = 'Account not eligible';
  end if;
end;
$fn$;

-- Authorizes either a verified Platform Admin (global or org-scoped) OR an active
-- verified Organization Head (strictly scoped to their active organization).
create function public.can_authorize_account_provisioning_v1(
  p_actor_user_id uuid,
  p_organization_id uuid default null
)
returns boolean language plpgsql stable security definer set search_path = '' as $fn$
begin
  if p_actor_user_id is null or not identity_private.is_verified_account(p_actor_user_id) then
    return false;
  end if;

  if exists (select 1 from public.platform_admins a where a.user_id = p_actor_user_id) then
    return p_organization_id is null
      or exists (select 1 from public.organizations o where o.id = p_organization_id and o.active);
  end if;

  if p_organization_id is null then
    return false;
  end if;

  return exists (
    select 1
      from public.organization_memberships m
      join public.organizations o on o.id = m.organization_id
     where m.organization_id = p_organization_id
       and m.user_id = p_actor_user_id
       and m.role = 'leader'
       and m.active
       and o.active
       and identity_private.is_org_officer_eligible(p_organization_id, p_actor_user_id)
  );
end;
$fn$;

-- Server-only student provisioning registration called immediately after GoTrue
-- POST /auth/v1/admin/users. Enforces student-only identity (R3), authoritative
-- masterlist full_name as display_name, atomic profiles binding, and initial
-- password hash digest recording.
create function public.service_register_provisioned_account_v1(
  p_user_id uuid,
  p_login_identifier text,
  p_student_id text,
  p_actor_user_id uuid,
  p_organization_id uuid default null
)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  v_norm_id text := lower(btrim(coalesce(p_login_identifier, '')));
  v_raw_sid text := btrim(coalesce(p_student_id, ''));
  v_digest text;
  v_auth_email text;
  v_confirmed timestamptz;
  v_student_name text;
begin
  if not public.can_authorize_account_provisioning_v1(p_actor_user_id, p_organization_id) then
    raise exception 'Provisioning not authorized' using errcode = '42501';
  end if;

  if p_user_id is null
     or v_raw_sid = ''
     or lower(v_raw_sid) <> v_norm_id
     or v_norm_id !~ '^[a-z0-9][a-z0-9._-]{0,63}$' then
    raise exception 'Student login identifier must match canonical student_id' using errcode = '22023';
  end if;

  select encode(extensions.digest(u.encrypted_password, 'sha256'), 'hex'),
         lower(btrim(coalesce(u.email, ''))),
         u.email_confirmed_at
    into v_digest, v_auth_email, v_confirmed
    from auth.users u
   where u.id = p_user_id
     and u.deleted_at is null
   for update;

  if v_digest is null or v_confirmed is null then
    raise exception 'Auth user must exist with confirmed email and password' using errcode = '22023';
  end if;

  if v_auth_email <> v_norm_id || '@id.hnudash.invalid'
     and membership_private.valid_email(v_auth_email) is null then
    raise exception 'Auth email does not match provisioned account policy' using errcode = '22023';
  end if;

  select btrim(s.full_name) into v_student_name
    from public.students s
   where s.student_id = v_raw_sid
     and s.active
   for share;
  if v_student_name is null then
    raise exception 'Active masterlist student record required' using errcode = '22023';
  end if;

  -- AUTH-R1-01: Organization-scoped provisioning by an Organization Head (non-Platform Admin)
  -- is strictly bounded to active students in that organization's configured population.
  if not exists (select 1 from public.platform_admins a where a.user_id = p_actor_user_id)
     and not identity_private.student_in_org_population(p_organization_id, v_raw_sid) then
    raise exception 'Student is outside this organization population' using errcode = '42501';
  end if;

  if exists (
    select 1 from public.profiles p
     where p.student_id = v_raw_sid and p.user_id <> p_user_id
  ) then
    raise exception 'Student already bound to another account' using errcode = '23505';
  end if;

  insert into public.profiles(user_id, student_id)
  values (p_user_id, v_raw_sid)
  on conflict (user_id) do update
    set student_id = excluded.student_id
   where public.profiles.student_id is null
      or public.profiles.student_id = excluded.student_id;
  if not found then
    raise exception 'Account profile bound to a different student' using errcode = '23505';
  end if;

  insert into identity_private.account_security(
    user_id, account_kind, login_identifier, display_name,
    must_change_password, initial_pw_hash_digest,
    provisioned_by, provisioned_org_id
  ) values (
    p_user_id, 'student', v_norm_id, v_student_name,
    true, v_digest,
    p_actor_user_id, p_organization_id
  );

  insert into identity_private.account_lifecycle_audit(
    event_type, target_user_id, actor_user_id, organization_id
  ) values (
    'provisioned', p_user_id, p_actor_user_id, p_organization_id
  );

  return jsonb_build_object(
    'registered', true,
    'user_id', p_user_id,
    'account_kind', 'student',
    'login_identifier', v_norm_id,
    'display_name', v_student_name,
    'must_change_password', true
  );
end;
$fn$;

-- Server-only existing-account continuity transition (R1):
-- Transitions an existing pre-migration auth.users row onto Student ID login while
-- preserving its exact auth.users.id UUID, memberships, attendance history, and audit
-- attribution. Never merges accounts by matching name or email strings. Accounts without
-- an established profiles.student_id require explicit Platform Admin (p_user_id, p_student_id)
-- assignment after out-of-band verification.
create function public.service_transition_existing_account_v1(
  p_user_id uuid,
  p_student_id text,
  p_actor_user_id uuid
)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  v_raw_sid text := btrim(coalesce(p_student_id, ''));
  v_norm_id text := lower(v_raw_sid);
  u auth.users%rowtype;
  v_student public.students%rowtype;
  v_existing_profile_sid text;
  v_has_profile boolean := false;
  v_digest text;
  v_gid uuid;
  v_google_email text;
  v_google_count integer := 0;
  v_user_hnu text;
  v_ts timestamptz := clock_timestamp();
begin
  if p_actor_user_id is null
     or not identity_private.is_verified_account(p_actor_user_id)
     or not exists (select 1 from public.platform_admins a where a.user_id = p_actor_user_id) then
    raise exception 'Platform Admin authorization required for account transition' using errcode = '42501';
  end if;

  if p_user_id is null or v_raw_sid = '' or v_norm_id !~ '^[a-z0-9][a-z0-9._-]{0,63}$' then
    raise exception 'Valid existing user_id and canonical student_id required' using errcode = '22023';
  end if;

  select * into u from auth.users
   where id = p_user_id
     and email_confirmed_at is not null
     and is_anonymous is not true
     and deleted_at is null
     and (banned_until is null or banned_until <= v_ts)
   for update;
  if not found then
    raise exception 'Eligible existing Auth user not found' using errcode = '22023';
  end if;

  if exists (select 1 from identity_private.account_security s where s.user_id = p_user_id) then
    raise exception 'Account is already transitioned' using errcode = '23505';
  end if;

  if coalesce(u.encrypted_password, '') = '' then
    raise exception 'Set a single-use temporary password in Auth before transitioning a passwordless account'
      using errcode = '22023';
  end if;
  v_digest := encode(extensions.digest(u.encrypted_password, 'sha256'), 'hex');

  select * into v_student from public.students s
   where s.student_id = v_raw_sid and s.active
   for share;
  if not found then
    raise exception 'Active masterlist student record required for transition' using errcode = '22023';
  end if;

  -- Never merge accounts or rebind a conflicting student association.
  select p.student_id into v_existing_profile_sid
    from public.profiles p where p.user_id = p_user_id for update;
  v_has_profile := found;
  if v_existing_profile_sid is not null and v_existing_profile_sid <> v_raw_sid then
    raise exception 'Existing profile is already bound to a different student_id' using errcode = '23505';
  end if;
  if exists (
    select 1 from public.profiles p where p.student_id = v_raw_sid and p.user_id <> p_user_id
  ) then
    raise exception 'Target student_id is already bound to another Auth account' using errcode = '23505';
  end if;

  -- If the student masterlist row already records an institutional_email, verify it does not
  -- conflict with the existing Auth account's confirmed @hnu.edu.ph email.
  v_user_hnu := membership_private.valid_email(u.email);
  if v_student.institutional_email is not null
     and v_user_hnu is not null
     and v_student.institutional_email <> v_user_hnu then
    raise exception 'Existing Auth email conflicts with masterlist institutional_email' using errcode = '23505';
  end if;

  -- Preserve existing unique verified @hnu.edu.ph Google identity without forcing re-link.
  select count(*),
         (array_agg(i.id order by i.created_at, i.id))[1],
         (array_agg(membership_private.valid_email(coalesce(i.email, i.identity_data->>'email')) order by i.created_at, i.id))[1]
    into v_google_count, v_gid, v_google_email
    from auth.identities i
   where i.user_id = p_user_id
     and i.provider = 'google'
     and i.identity_data->>'email_verified' = 'true'
     and lower(coalesce(i.email, i.identity_data->>'email', '')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$';

  if v_google_count > 1 then
    raise exception 'Ambiguous multiple HNU Google identities on existing account' using errcode = '23505';
  end if;
  if v_google_count = 1 and v_google_email is not null then
    if not identity_private.unique_hnu_email(v_google_email, p_user_id) then
      raise exception 'Existing HNU Google identity conflicts with another account' using errcode = '23505';
    end if;
    if v_student.institutional_email is not null and v_student.institutional_email <> v_google_email then
      raise exception 'Existing Google email conflicts with masterlist institutional_email' using errcode = '23505';
    end if;
  end if;

  if not v_has_profile then
    insert into public.profiles(user_id, student_id) values (p_user_id, v_raw_sid);
  elsif v_existing_profile_sid is null then
    update public.profiles set student_id = v_raw_sid where user_id = p_user_id and student_id is null;
  end if;

  -- Owner Account Lifecycle Decision: mandatory password replacement ALWAYS applies
  -- to transitioned existing accounts (zero bypass parameter), and prior sessions are fenced.
  delete from auth.refresh_tokens where user_id = p_user_id::text;
  delete from auth.sessions where user_id = p_user_id;

  insert into identity_private.account_security(
    user_id, account_kind, login_identifier, display_name,
    must_change_password, initial_pw_hash_digest,
    password_changed_at, session_valid_after, provisioned_by, created_at, updated_at
  ) values (
    p_user_id, 'student', v_norm_id, btrim(v_student.full_name),
    true, v_digest,
    null, v_ts, p_actor_user_id, v_ts, v_ts
  );

  if v_google_count = 1 and v_gid is not null and v_google_email is not null then
    insert into identity_private.institutional_identities(user_id, hnu_email, google_identity_id, linked_at)
    values (p_user_id, v_google_email, v_gid, v_ts)
    on conflict (user_id) do update
      set hnu_email = excluded.hnu_email,
          google_identity_id = excluded.google_identity_id;
  end if;

  insert into identity_private.account_lifecycle_audit(
    event_type, target_user_id, actor_user_id, occurred_at
  ) values (
    'legacy_transitioned', p_user_id, p_actor_user_id, v_ts
  );

  return jsonb_build_object(
    'transitioned', true,
    'user_id', p_user_id,
    'login_identifier', v_norm_id,
    'display_name', btrim(v_student.full_name),
    'must_change_password', true,
    'hnu_google_preserved', (v_google_count = 1 and v_gid is not null),
    'exception_profile_bound', (v_existing_profile_sid is null)
  );
end;
$fn$;

-- Server-only read-only diagnostic classifying pre-migration accounts needing transition
-- or explicit Platform Admin exception handling (never auto-merges accounts).
create function public.service_list_legacy_account_exceptions_v1(
  p_actor_user_id uuid,
  p_limit integer default 100,
  p_offset integer default 0
)
returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare
  v_items jsonb;
begin
  if p_actor_user_id is null
     or not identity_private.is_verified_account(p_actor_user_id)
     or not exists (select 1 from public.platform_admins a where a.user_id = p_actor_user_id) then
    raise exception 'Platform Admin authorization required' using errcode = '42501';
  end if;
  if p_limit is null or p_limit not between 1 and 100 or p_offset is null or p_offset < 0 then
    raise exception 'Invalid pagination' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(to_jsonb(page) order by page.user_id), '[]'::jsonb)
    into v_items
    from (
      select
        u.id as user_id,
        p.student_id as existing_profile_student_id,
        (coalesce(u.encrypted_password, '') <> '') as has_password_identity,
        exists (
          select 1 from auth.identities i
           where i.user_id = u.id and i.provider = 'google'
             and i.identity_data->>'email_verified' = 'true'
             and lower(coalesce(i.email, i.identity_data->>'email', '')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'
        ) as has_verified_google_hnu,
        exists (
          select 1 from public.organization_memberships m where m.user_id = u.id and m.active
        ) as has_org_memberships,
        exists (
          select 1 from public.platform_admins a where a.user_id = u.id
        ) as is_platform_admin,
        case
          when u.deleted_at is not null or u.email_confirmed_at is null or u.is_anonymous is true
            or (u.banned_until is not null and u.banned_until > now())
            then 'ambiguous_or_unconfirmed'
          when membership_private.valid_email(u.email) is not null
            and not identity_private.unique_hnu_email(membership_private.valid_email(u.email), u.id)
            then 'ambiguous_or_unconfirmed'
          when p.student_id is null then 'missing_student_id'
          when s.student_id is null or not s.active then 'inactive_student_record'
          else 'ready_linked_profile'
        end as classification
      from auth.users u
      left join identity_private.account_security acc on acc.user_id = u.id
      left join public.profiles p on p.user_id = u.id
      left join public.students s on s.student_id = p.student_id
      where acc.user_id is null
      order by u.id
      limit p_limit offset p_offset
    ) page;

  return jsonb_build_object('items', v_items);
end;
$fn$;

-- Server-only Student ID -> current auth.users.email resolver.
-- Never granted to anon or authenticated; callers must return generic credential errors.
create function public.service_resolve_login_email_v1(p_identifier text)
returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare
  v_norm text := lower(btrim(coalesce(p_identifier, '')));
  v_row record;
begin
  if v_norm = '' or v_norm !~ '^[a-z0-9][a-z0-9._-]{0,63}$' then
    return null;
  end if;

  select u.id as user_id,
         u.email as auth_email,
         s.account_kind,
         s.must_change_password,
         (s.suspended_at is not null) as suspended,
         exists (
           select 1 from identity_private.institutional_identities ii where ii.user_id = u.id
         ) as hnu_linked
    into v_row
    from identity_private.account_security s
    join auth.users u on u.id = s.user_id
   where s.login_identifier = v_norm
     and s.suspended_at is null
     and u.email_confirmed_at is not null
     and u.deleted_at is null
     and (u.banned_until is null or u.banned_until <= now());

  if not found then
    return null;
  end if;

  return jsonb_build_object(
    'user_id', v_row.user_id,
    'auth_email', v_row.auth_email,
    'account_kind', v_row.account_kind,
    'must_change_password', v_row.must_change_password,
    'hnu_linked', v_row.hnu_linked
  );
end;
$fn$;

-- Server-only assisted recovery finalizer called immediately AFTER GoTrue Admin API
-- updates the target account to a single-use CSPRNG temporary password (never a
-- predictable initial password). Revokes all active sessions, fences prior JWTs,
-- and forces mandatory >=12-char password replacement.
create function public.service_initiate_assisted_recovery_v1(
  p_target_user_id uuid,
  p_actor_user_id uuid,
  p_organization_id uuid default null
)
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  v_acc identity_private.account_security%rowtype;
  v_target_sid text;
  v_new_digest text;
  v_revoked integer := 0;
  v_fence timestamptz := clock_timestamp();
begin
  if not public.can_authorize_account_provisioning_v1(p_actor_user_id, p_organization_id) then
    raise exception 'Assisted recovery not authorized' using errcode = '42501';
  end if;
  if p_target_user_id is null then
    raise exception 'Target user required' using errcode = '22023';
  end if;

  select * into v_acc
    from identity_private.account_security s
   where s.user_id = p_target_user_id
   for update;
  if not found then
    raise exception 'Target provisioned account not found' using errcode = '22023';
  end if;

  -- Former members are strictly outside the former organization's assisted-recovery scope.
  if not exists (select 1 from public.platform_admins a where a.user_id = p_actor_user_id) then
    select s.student_id into v_target_sid
      from public.profiles p
      join public.students s on s.student_id = p.student_id
     where p.user_id = p_target_user_id
       and s.active
       and lower(s.student_id) = v_acc.login_identifier;
    if not identity_private.student_in_org_population(p_organization_id, v_target_sid) then
      raise exception 'Assisted recovery outside organization scope' using errcode = '42501';
    end if;
  end if;

  select encode(extensions.digest(u.encrypted_password, 'sha256'), 'hex')
    into v_new_digest
    from auth.users u
   where u.id = p_target_user_id and u.deleted_at is null
   for update;

  if v_new_digest is null or v_new_digest = v_acc.initial_pw_hash_digest then
    raise exception 'Temporary password must be replaced in Auth before initiating assisted recovery'
      using errcode = '22023';
  end if;

  delete from auth.refresh_tokens where user_id = p_target_user_id::text;
  with removed as (
    delete from auth.sessions where user_id = p_target_user_id returning id
  ) select count(*) into v_revoked from removed;

  update identity_private.account_security
     set must_change_password = true,
         initial_pw_hash_digest = v_new_digest,
         password_changed_at = null,
         session_valid_after = v_fence,
         updated_at = v_fence
   where user_id = p_target_user_id;

  insert into identity_private.account_lifecycle_audit(
    event_type, target_user_id, actor_user_id, organization_id, occurred_at
  ) values (
    'assisted_recovery', p_target_user_id, p_actor_user_id, p_organization_id, v_fence
  );

  return jsonb_build_object(
    'recovered', true,
    'target_user_id', p_target_user_id,
    'revoked_sessions', v_revoked,
    'must_change_password', true,
    'session_valid_after', v_fence
  );
end;
$fn$;

revoke all on function public.can_authorize_account_provisioning_v1(uuid, uuid),
  public.service_register_provisioned_account_v1(uuid, text, text, uuid, uuid),
  public.service_transition_existing_account_v1(uuid, text, uuid),
  public.service_list_legacy_account_exceptions_v1(uuid, integer, integer),
  public.service_resolve_login_email_v1(text),
  public.service_initiate_assisted_recovery_v1(uuid, uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.can_authorize_account_provisioning_v1(uuid, uuid),
  public.service_register_provisioned_account_v1(uuid, text, text, uuid, uuid),
  public.service_transition_existing_account_v1(uuid, text, uuid),
  public.service_list_legacy_account_exceptions_v1(uuid, integer, integer),
  public.service_resolve_login_email_v1(text),
  public.service_initiate_assisted_recovery_v1(uuid, uuid, uuid)
  to service_role;

-- =============================================================================
-- 4. Authenticated onboarding, linking, unlinking, and recovery-fencing RPCs
-- =============================================================================

-- Confirms GoTrue replaced the initial/temporary password hash before clearing must_change_password.
-- Safe and idempotent on retry once password rotation has already been confirmed.
create function public.confirm_password_rotated_v1()
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  uid uuid := auth.uid();
  v_acc identity_private.account_security%rowtype;
  v_cur_digest text;
  v_ts timestamptz := clock_timestamp();
  v_linked boolean;
begin
  if uid is null then
    raise exception 'Not authenticated' using errcode = '42501';
  end if;

  select * into v_acc
    from identity_private.account_security s
   where s.user_id = uid
   for update;
  if not found or v_acc.suspended_at is not null then
    raise exception 'Account security record not found' using errcode = '42501';
  end if;

  if not identity_private.session_fenced_ok(uid, v_acc.session_valid_after) then
    raise exception 'Session expired or revoked' using errcode = '42501';
  end if;

  select encode(extensions.digest(u.encrypted_password, 'sha256'), 'hex')
    into v_cur_digest
    from auth.users u
   where u.id = uid
     and u.email_confirmed_at is not null
     and u.deleted_at is null
     and (u.banned_until is null or u.banned_until <= v_ts);

  if v_cur_digest is null then
    raise exception 'Initial password must be changed before continuing' using errcode = '42501';
  end if;

  -- Idempotent retry if password rotation already completed cleanly.
  if not v_acc.must_change_password then
    v_linked := identity_private.resolved_hnu_email(uid) is not null;
    return jsonb_build_object(
      'rotated', true,
      'replayed', true,
      'user_id', uid,
      'requires_hnu_google_link', (not v_linked)
    );
  end if;

  if v_cur_digest = v_acc.initial_pw_hash_digest then
    raise exception 'Initial password must be changed before continuing' using errcode = '42501';
  end if;

  update identity_private.account_security
     set must_change_password = false,
         initial_pw_hash_digest = v_cur_digest,
         password_changed_at = v_ts,
         updated_at = v_ts
   where user_id = uid;

  insert into identity_private.account_lifecycle_audit(
    event_type, target_user_id, actor_user_id, occurred_at
  ) values (
    'password_rotated', uid, uid, v_ts
  );

  v_linked := identity_private.resolved_hnu_email(uid) is not null;

  return jsonb_build_object(
    'rotated', true,
    'replayed', false,
    'user_id', uid,
    'requires_hnu_google_link', (not v_linked)
  );
end;
$fn$;

-- Synchronizes the caller's newly linked Google identity into institutional_identities.
-- Enforces password rotation completed first, exact @hnu.edu.ph domain, email_verified=true,
-- and global cross-account uniqueness. Idempotent on retry.
create function public.sync_hnu_identity_link()
returns jsonb language plpgsql volatile security definer set search_path = ''
set lock_timeout = '250ms' as $fn$
declare
  uid uuid := auth.uid();
  v_acc identity_private.account_security%rowtype;
  v_has_acc boolean := false;
  v_gid uuid := null;
  v_raw_email text := null;
  v_valid_email text := null;
  v_verified boolean := false;
  v_hnu_count integer := 0;
  v_existing_email text;
  v_existing_gid uuid;
  v_ts timestamptz := clock_timestamp();
begin
  if uid is null then
    raise exception 'Forbidden' using errcode = '42501';
  end if;

  perform 1 from auth.users u
   where u.id = uid
     and u.email_confirmed_at is not null
     and u.is_anonymous is not true
     and u.deleted_at is null
     and (u.banned_until is null or u.banned_until <= v_ts)
   for share nowait;
  if not found then
    raise exception 'Forbidden' using errcode = '42501';
  end if;

  select * into v_acc from identity_private.account_security s where s.user_id = uid;
  v_has_acc := found;
  if v_has_acc then
    if v_acc.suspended_at is not null then
      raise exception 'Forbidden' using errcode = '42501';
    end if;
    if v_acc.must_change_password then
      raise exception 'Complete mandatory password change before linking HNU Google identity'
        using errcode = '42501';
    end if;
    if not identity_private.session_fenced_ok(uid, v_acc.session_valid_after) then
      raise exception 'Session expired or revoked' using errcode = '42501';
    end if;
  end if;

  select count(*) into v_hnu_count
    from auth.identities i
   where i.user_id = uid
     and i.provider = 'google'
     and i.identity_data->>'email_verified' = 'true'
     and lower(coalesce(i.email, i.identity_data->>'email', '')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$';

  if v_hnu_count > 1 then
    delete from identity_private.institutional_identities where user_id = uid;
    return jsonb_build_object('status', 'conflict');
  end if;

  select i.id,
         coalesce(i.email, i.identity_data->>'email'),
         (i.identity_data->>'email_verified' = 'true')
    into v_gid, v_raw_email, v_verified
    from auth.identities i
   where i.user_id = uid
     and i.provider = 'google'
   order by i.created_at desc, i.id desc
   limit 1;

  if v_gid is null then
    delete from identity_private.institutional_identities where user_id = uid;
    return jsonb_build_object('status', 'not_linked');
  end if;

  v_valid_email := membership_private.valid_email(v_raw_email);
  if v_valid_email is null or lower(coalesce(v_raw_email, '')) !~ '^[^@[:space:]]+@hnu[.]edu[.]ph$' then
    return jsonb_build_object(
      'status', 'non_hnu_google',
      'google_identity_id', v_gid
    );
  end if;

  if not coalesce(v_verified, false) then
    return jsonb_build_object(
      'status', 'unverified_google_email',
      'google_identity_id', v_gid
    );
  end if;

  if not identity_private.unique_hnu_email(v_valid_email, uid) then
    return jsonb_build_object(
      'status', 'conflict',
      'google_identity_id', v_gid
    );
  end if;

  select l.hnu_email, l.google_identity_id
    into v_existing_email, v_existing_gid
    from identity_private.institutional_identities l
   where l.user_id = uid;

  begin
    insert into identity_private.institutional_identities(user_id, hnu_email, google_identity_id, linked_at)
    values (uid, v_valid_email, v_gid, v_ts)
    on conflict (user_id) do update
      set hnu_email = excluded.hnu_email,
          google_identity_id = excluded.google_identity_id,
          linked_at = case
            when identity_private.institutional_identities.hnu_email = excluded.hnu_email
             and identity_private.institutional_identities.google_identity_id = excluded.google_identity_id
            then identity_private.institutional_identities.linked_at
            else excluded.linked_at
          end;
  exception when unique_violation then
    return jsonb_build_object('status', 'conflict', 'google_identity_id', v_gid);
  end;

  if not identity_private.unique_hnu_email(v_valid_email, uid) then
    delete from identity_private.institutional_identities where user_id = uid;
    return jsonb_build_object('status', 'conflict', 'google_identity_id', v_gid);
  end if;

  if v_existing_email is distinct from v_valid_email or v_existing_gid is distinct from v_gid then
    insert into identity_private.account_lifecycle_audit(
      event_type, target_user_id, actor_user_id, occurred_at
    ) values (
      'hnu_linked', uid, uid, v_ts
    );
  end if;

  return jsonb_build_object(
    'status', 'linked',
    'hnu_email', v_valid_email,
    'google_identity_id', v_gid,
    'onboarding_complete', identity_private.is_verified_account(uid)
  );
exception when lock_not_available then
  return jsonb_build_object('status', 'busy');
end;
$fn$;

-- Precondition check before unlinking Google: requires another valid auth method (email/password).
create function public.can_unlink_hnu_identity()
returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare
  uid uuid := auth.uid();
  u auth.users%rowtype;
  v_acc identity_private.account_security%rowtype;
  v_has_acc boolean := false;
  v_gid uuid;
  v_has_pw boolean := false;
begin
  if uid is null then
    return jsonb_build_object('allowed', false, 'reason', 'unauthenticated');
  end if;

  select * into u from auth.users
   where id = uid
     and email_confirmed_at is not null
     and is_anonymous is not true
     and deleted_at is null
     and (banned_until is null or banned_until <= now());
  if not found then
    return jsonb_build_object('allowed', false, 'reason', 'unverified_account');
  end if;

  select * into v_acc from identity_private.account_security s where s.user_id = uid;
  v_has_acc := found;
  if v_has_acc then
    if v_acc.suspended_at is not null then
      return jsonb_build_object('allowed', false, 'reason', 'suspended');
    end if;
    if not identity_private.session_fenced_ok(uid, v_acc.session_valid_after) then
      return jsonb_build_object('allowed', false, 'reason', 'session_fenced');
    end if;
  end if;

  select i.id into v_gid
    from auth.identities i
   where i.user_id = uid and i.provider = 'google'
   order by i.created_at desc, i.id desc
   limit 1;
  if v_gid is null then
    return jsonb_build_object('allowed', false, 'reason', 'not_linked');
  end if;

  select exists (
    select 1 from auth.identities i
     where i.user_id = uid
       and i.provider = 'email'
       and coalesce(u.encrypted_password, '') <> ''
  ) into v_has_pw;

  if not v_has_pw then
    return jsonb_build_object('allowed', false, 'reason', 'last_auth_method');
  end if;

  return jsonb_build_object(
    'allowed', true,
    'reason', 'ok',
    'google_identity_id', v_gid,
    'fallback_email', case when v_has_acc then v_acc.login_identifier || '@id.hnudash.invalid' else null end,
    'will_gate_student_access', v_has_acc
  );
end;
$fn$;

-- Finalizes Google unlink after DELETE /auth/v1/user/identities/{id} and email reversion.
create function public.finalize_hnu_unlink()
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  uid uuid := auth.uid();
  v_acc identity_private.account_security%rowtype;
  v_has_acc boolean := false;
  v_ts timestamptz := clock_timestamp();
begin
  if uid is null then
    raise exception 'Forbidden' using errcode = '42501';
  end if;

  select * into v_acc from identity_private.account_security s where s.user_id = uid for update;
  v_has_acc := found;
  if v_has_acc then
    if v_acc.suspended_at is not null then
      raise exception 'Forbidden' using errcode = '42501';
    end if;
    if not identity_private.session_fenced_ok(uid, v_acc.session_valid_after) then
      raise exception 'Session expired or revoked' using errcode = '42501';
    end if;
  end if;

  if exists (select 1 from auth.identities i where i.user_id = uid and i.provider = 'google') then
    raise exception 'Google identity still attached in Auth' using errcode = '22023';
  end if;

  delete from identity_private.institutional_identities where user_id = uid;

  insert into identity_private.account_lifecycle_audit(
    event_type, target_user_id, actor_user_id, occurred_at
  ) values (
    'hnu_unlinked', uid, uid, v_ts
  );

  return jsonb_build_object(
    'unlinked', true,
    'user_id', uid,
    'onboarding_complete', identity_private.is_verified_account(uid)
  );
end;
$fn$;

-- Revokes all other active sessions and fences prior JWTs after self-service password recovery.
create function public.fence_sessions_after_recovery_v1()
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  uid uuid := auth.uid();
  v_sid_text text := nullif(btrim(coalesce(auth.jwt()->>'session_id', '')), '');
  v_sid uuid;
  v_cur_created timestamptz;
  v_cur_digest text;
  v_revoked integer := 0;
  v_ts timestamptz := clock_timestamp();
begin
  if uid is null or v_sid_text is null then
    raise exception 'Active recovery session required' using errcode = '42501';
  end if;
  begin
    v_sid := v_sid_text::uuid;
  exception when invalid_text_representation then
    raise exception 'Active recovery session required' using errcode = '42501';
  end;

  select s.created_at into v_cur_created
    from auth.sessions s
   where s.id = v_sid
     and s.user_id = uid
     and (s.not_after is null or s.not_after > v_ts);
  if v_cur_created is null then
    raise exception 'Active recovery session not found' using errcode = '42501';
  end if;

  delete from auth.refresh_tokens
   where user_id = uid::text
     and session_id is distinct from v_sid;

  with removed as (
    delete from auth.sessions
     where user_id = uid and id <> v_sid
     returning id
  ) select count(*) into v_revoked from removed;

  select encode(extensions.digest(u.encrypted_password, 'sha256'), 'hex')
    into v_cur_digest
    from auth.users u
   where u.id = uid;

  update identity_private.account_security
     set session_valid_after = greatest(coalesce(session_valid_after, '-infinity'::timestamptz), v_cur_created),
         must_change_password = case
           when v_cur_digest is not null and v_cur_digest <> initial_pw_hash_digest then false
           else must_change_password
         end,
         initial_pw_hash_digest = coalesce(v_cur_digest, initial_pw_hash_digest),
         password_changed_at = case
           when v_cur_digest is not null and v_cur_digest <> initial_pw_hash_digest then v_ts
           else password_changed_at
         end,
         updated_at = v_ts
   where user_id = uid;

  insert into identity_private.account_lifecycle_audit(
    event_type, target_user_id, actor_user_id, occurred_at
  ) values (
    'recovery_fenced', uid, uid, v_ts
  );

  return jsonb_build_object(
    'fenced', true,
    'revoked_other_sessions', v_revoked,
    'session_valid_after', v_cur_created
  );
end;
$fn$;

revoke all on function public.confirm_password_rotated_v1(),
  public.sync_hnu_identity_link(),
  public.can_unlink_hnu_identity(),
  public.finalize_hnu_unlink(),
  public.fence_sessions_after_recovery_v1()
  from public, anon, authenticated, service_role;
grant execute on function public.confirm_password_rotated_v1(),
  public.sync_hnu_identity_link(),
  public.can_unlink_hnu_identity(),
  public.finalize_hnu_unlink(),
  public.fence_sessions_after_recovery_v1()
  to authenticated;

-- =============================================================================
-- 5. Identity projection RPCs (preserving exact 5-key Mobile/Web contract)
-- =============================================================================

-- Provisioned/transitioned student accounts cannot self-claim via legacy onboard_student_identity().
create or replace function public.onboard_student_identity()
returns jsonb language plpgsql security definer set search_path = ''
set lock_timeout = '250ms' as $fn$
declare
  uid uuid := auth.uid();
  n text;
  sid text;
  prior_sid text;
  has_profile boolean;
begin
  if uid is null then return jsonb_build_object('status', 'not_linked'); end if;
  if exists (select 1 from identity_private.account_security s where s.user_id = uid) then
    return jsonb_build_object('status', 'not_linked');
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    return jsonb_build_object('status', 'not_linked');
  end if;
  begin
    perform 1 from auth.users u where u.id = uid and u.email_confirmed_at is not null for share nowait;
    if not found then return jsonb_build_object('status', 'not_linked'); end if;
    select membership_private.valid_email(u.email) into n
      from auth.users u where u.id = uid and u.email_confirmed_at is not null;
    if n is null or not identity_private.unique_auth_email(n, uid) then
      return jsonb_build_object('status', 'not_linked');
    end if;
    select s.student_id into sid from public.students s
     where s.institutional_email = n and s.active for update nowait;
    if sid is null then return jsonb_build_object('status', 'not_linked'); end if;
    select p.student_id into prior_sid from public.profiles p
     where p.user_id = uid for update nowait;
    has_profile := found;
    if (prior_sid is not null and prior_sid <> sid)
       or exists (select 1 from public.profiles p where p.student_id = sid and p.user_id <> uid) then
      return jsonb_build_object('status', 'not_linked');
    end if;
    if not has_profile then
      insert into public.profiles(user_id, student_id) values (uid, sid);
    elsif prior_sid is null then
      update public.profiles p set student_id = sid
       where p.user_id = uid and p.student_id is null;
      if not found then raise exception 'Stale profile' using errcode = 'PZ002'; end if;
    end if;
    if not identity_private.unique_auth_email(n, uid) or not exists (
      select 1 from public.students s join public.profiles p on p.student_id = s.student_id
       where s.student_id = sid and s.institutional_email = n and s.active and p.user_id = uid
    ) then
      raise exception 'Stale identity' using errcode = 'PZ002';
    end if;
    return jsonb_build_object('status', 'linked');
  exception when unique_violation or lock_not_available or sqlstate 'PZ002' then
    return jsonb_build_object('status', 'not_linked');
  end;
end;
$fn$;

-- Exact 5-key Flutter/Web contract: {user_id, verified_email, student, organization_roles, platform_admin}.
-- Under student-only enforcement (R3), every fully onboarded managed account projects a
-- non-null @hnu.edu.ph verified_email and non-null active student object.
create or replace function public.my_account_identity()
returns jsonb language plpgsql security definer set search_path = '' as $fn$
declare
  uid uuid := auth.uid();
  v_has_acc boolean := false;
  v_email text := null;
  v_sid text := null;
  linked jsonb := null;
  roles jsonb := '[]'::jsonb;
  is_admin boolean := false;
begin
  if uid is null then
    return jsonb_build_object('user_id', null, 'verified_email', null,
      'student', null, 'organization_roles', '[]'::jsonb, 'platform_admin', false);
  end if;

  select exists (select 1 from identity_private.account_security s where s.user_id = uid)
    into v_has_acc;

  if v_has_acc then
    v_email := identity_private.resolved_hnu_email(uid);
    if public.hnu_verified_user() then
      is_admin := public.is_platform_admin();
      select coalesce(jsonb_agg(jsonb_build_object('organization_id', m.organization_id,
          'role', m.role) order by m.organization_id), '[]'::jsonb)
        into roles
        from public.organization_memberships m
        join public.organizations o on o.id = m.organization_id
       where m.user_id = uid and m.active and o.active
         and identity_private.is_org_officer_eligible(m.organization_id, uid);

      v_sid := identity_private.resolved_student_id(uid);
      if v_sid is not null then
        select jsonb_build_object('student_id', s.student_id, 'full_name', s.full_name,
          'program_code', s.program_code, 'year_level', s.year_level)
          into linked
          from public.students s
         where s.student_id = v_sid and s.active;
      end if;
    end if;
    return jsonb_build_object('user_id', uid, 'verified_email', v_email,
      'student', linked, 'organization_roles', roles, 'platform_admin', is_admin);
  end if;

  -- Legacy pre-migration projection path.
  select membership_private.valid_email(u.email) into v_email
    from auth.users u where u.id = uid and u.email_confirmed_at is not null;
  if v_email is null then
    return jsonb_build_object('user_id', uid, 'verified_email', null,
      'student', null, 'organization_roles', '[]'::jsonb, 'platform_admin', false);
  end if;

  is_admin := public.is_platform_admin();
  if public.hnu_verified_user() then
    select coalesce(jsonb_agg(jsonb_build_object('organization_id', m.organization_id,
        'role', m.role) order by m.organization_id), '[]'::jsonb)
      into roles
      from public.organization_memberships m
      join public.organizations o on o.id = m.organization_id
     where m.user_id = uid and m.active and o.active
       and identity_private.is_org_officer_eligible(m.organization_id, uid);
  end if;
  if identity_private.unique_auth_email(v_email, uid) then
    select jsonb_build_object('student_id', s.student_id, 'full_name', s.full_name,
      'program_code', s.program_code, 'year_level', s.year_level)
      into linked
      from public.profiles p join public.students s on s.student_id = p.student_id
     where p.user_id = uid and s.active and s.institutional_email = v_email;
    if not identity_private.unique_auth_email(v_email, uid) then linked := null; end if;
  end if;
  return jsonb_build_object('user_id', uid, 'verified_email', v_email,
    'student', linked, 'organization_roles', roles, 'platform_admin', is_admin);
end;
$fn$;

-- Full onboarding & account status contract for Web and Mobile Phase 5 shells.
create function public.my_dash_account_v1()
returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare
  uid uuid := auth.uid();
  v_acc identity_private.account_security%rowtype;
  v_has_acc boolean := false;
  v_hnu_email text := null;
  v_ready boolean := false;
  v_can_unlink boolean := false;
  v_sid text := null;
  v_student jsonb := null;
  v_roles jsonb := '[]'::jsonb;
  v_admin boolean := false;
  v_step text := 'complete';
begin
  if uid is null then return null; end if;

  perform 1 from auth.users u
   where u.id = uid
     and u.email_confirmed_at is not null
     and u.is_anonymous is not true
     and u.deleted_at is null
     and (u.banned_until is null or u.banned_until <= now());
  if not found then return null; end if;

  select * into v_acc from identity_private.account_security s where s.user_id = uid;
  v_has_acc := found;
  if v_has_acc then
    if v_acc.suspended_at is not null then
      return null;
    end if;
    if not identity_private.session_fenced_ok(uid, v_acc.session_valid_after) then
      return null;
    end if;
  end if;

  v_hnu_email := identity_private.resolved_hnu_email(uid);
  v_ready := public.hnu_verified_user();
  v_can_unlink := coalesce((public.can_unlink_hnu_identity()->>'allowed')::boolean, false);

  if v_has_acc then
    if v_acc.must_change_password then
      v_step := 'change_password';
    elsif v_hnu_email is null then
      v_step := 'link_hnu_google';
    elsif v_ready then
      v_step := 'complete';
    else
      v_step := 'inactive_student';
    end if;
  elsif not v_ready then
    v_step := 'ineligible';
  end if;

  if v_ready then
    v_admin := public.is_platform_admin();
    select coalesce(jsonb_agg(jsonb_build_object('organization_id', m.organization_id,
        'role', m.role) order by m.organization_id), '[]'::jsonb)
      into v_roles
      from public.organization_memberships m
      join public.organizations o on o.id = m.organization_id
     where m.user_id = uid and m.active and o.active
       and identity_private.is_org_officer_eligible(m.organization_id, uid);

    v_sid := identity_private.resolved_student_id(uid);
    if v_sid is not null then
      select jsonb_build_object('student_id', s.student_id, 'full_name', s.full_name,
        'program_code', s.program_code, 'year_level', s.year_level)
        into v_student
        from public.students s
       where s.student_id = v_sid and s.active;
    end if;
  end if;

  return jsonb_build_object(
    'user_id', uid,
    'account_kind', case when v_has_acc then 'student' else 'legacy' end,
    'login_identifier', case when v_has_acc then v_acc.login_identifier else null end,
    'display_name', case
      when v_has_acc then v_acc.display_name
      when v_student is not null then v_student->>'full_name'
      else null
    end,
    'must_change_password', case when v_has_acc then v_acc.must_change_password else false end,
    'hnu_google_required', v_has_acc,
    'hnu_linked', (v_hnu_email is not null),
    'verified_hnu_email', v_hnu_email,
    'onboarding_step', v_step,
    'onboarding_complete', v_ready,
    'can_unlink_hnu', v_can_unlink,
    'student', v_student,
    'organization_roles', v_roles,
    'platform_admin', v_admin
  );
end;
$fn$;

revoke all on function public.my_dash_account_v1() from public, anon, authenticated, service_role;
grant execute on function public.my_dash_account_v1() to authenticated;

-- =============================================================================
-- 6. Organization population management, Staff appointment candidate discovery,
--    and decoupling of legacy operational & attendance functions
-- =============================================================================

create or replace function public.can_manage_org(org_id uuid)
returns boolean language sql stable security definer set search_path = '' as $fn$
  select public.hnu_verified_user() and (
    public.is_platform_admin() or exists (
      select 1 from public.organization_memberships m
      join public.organizations o on o.id = m.organization_id
      where m.organization_id = org_id and m.user_id = auth.uid()
        and m.role = 'leader' and m.active and o.active
        and identity_private.is_org_officer_eligible(org_id, auth.uid())
    )
  );
$fn$;

create or replace function public.can_view_org(org_id uuid)
returns boolean language sql stable security definer set search_path = '' as $fn$
  select public.hnu_verified_user() and (
    public.is_platform_admin() or exists (
      select 1 from public.organization_memberships m
      join public.organizations o on o.id = m.organization_id
      where m.organization_id = org_id and m.user_id = auth.uid()
        and m.active and o.active
        and identity_private.is_org_officer_eligible(org_id, auth.uid())
    )
  );
$fn$;

-- Organization-specific Staff appointment candidate selector for Web & Mobile (AUTH-R2-01).
-- Organization population configuration (set_organization_population_v2) remains exclusively
-- Platform Admin controlled per final owner decision (R4).
-- Reads exclusively from the single authoritative student masterlist intersected with the
-- organization's configured a2_population; never exposes students outside the organization.
create function public.list_staff_appointment_candidates_v1(
  p_organization_id uuid,
  p_search text default null,
  p_limit integer default 100,
  p_offset integer default 0
)
returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare
  v_search text := null;
  v_result jsonb;
begin
  perform offline_b1_private.a42_read_committed();

  if p_organization_id is null
     or p_limit is null or p_limit not between 1 and 100
     or p_offset is null or p_offset < 0 then
    raise exception 'Invalid Staff candidate request' using errcode = '22023';
  end if;

  if p_search is not null then
    if octet_length(p_search) > 1024 then
      raise exception 'Invalid Staff candidate request' using errcode = '22023';
    end if;
    v_search := nullif(btrim(p_search, E' \t\r\n'), '');
    if v_search is not null and length(v_search) > 160 then
      raise exception 'Invalid Staff candidate request' using errcode = '22023';
    end if;
  end if;

  if not public.can_manage_org(p_organization_id)
     or not exists (select 1 from public.organizations o where o.id = p_organization_id and o.active) then
    raise exception 'Staff candidates unavailable' using errcode = '42501';
  end if;

  with eligible as materialized (
    select
      p.user_id,
      s.student_id,
      btrim(s.full_name) as full_name,
      s.program_code,
      s.year_level,
      identity_private.resolved_hnu_email(p.user_id) as verified_email,
      (
        select m.revision
          from public.organization_memberships m
         where m.organization_id = p_organization_id
           and m.user_id = p.user_id
           and m.role = 'staff'
           and not m.active
      ) as inactive_staff_revision
    from public.students s
    join offline_b1_private.a2_population pop
      on pop.organization_id = p_organization_id
     and pop.program_code = s.program_code
     and pop.year_level = s.year_level
    join public.profiles p on p.student_id = s.student_id
    where s.active
      and p.user_id <> auth.uid()
      and identity_private.is_verified_account(p.user_id)
      and identity_private.resolved_student_id(p.user_id) = s.student_id
      and identity_private.resolved_hnu_email(p.user_id) is not null
      and not exists (
        select 1 from public.organization_memberships m
         where m.organization_id = p_organization_id
           and m.user_id = p.user_id
           and (m.active or m.role = 'leader')
      )
      and (
        v_search is null
        or strpos(lower(s.student_id), lower(v_search)) > 0
        or strpos(lower(s.full_name), lower(v_search)) > 0
      )
  ),
  page as (
    select *
      from eligible e
     order by e.student_id collate "C", e.user_id
     limit p_limit offset p_offset
  )
  select jsonb_build_object(
    'organization_id', p_organization_id,
    'total', (select count(*) from eligible),
    'items', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'user_id', pg.user_id,
          'student_id', pg.student_id,
          'full_name', pg.full_name,
          'program_code', pg.program_code,
          'year_level', pg.year_level,
          'verified_email', pg.verified_email,
          'inactive_staff_revision', case
            when pg.inactive_staff_revision is not null then pg.inactive_staff_revision::text
            else null
          end
        )
        order by pg.student_id collate "C", pg.user_id
      )
      from page pg
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$fn$;

revoke all on function public.list_staff_appointment_candidates_v1(uuid, text, integer, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.list_staff_appointment_candidates_v1(uuid, text, integer, integer)
  to authenticated;

create or replace function public.assign_event_staff(eid uuid, staff_uid uuid)
returns uuid language plpgsql security definer set search_path = ''
as $fn$
declare
  ev public.events%rowtype;
  assigned_id uuid;
begin
  select * into ev from public.events e where e.id = eid for update;
  if not found or not public.can_manage_org(ev.organization_id) then
    raise exception 'Event assignment not permitted in this organization'
      using errcode = '42501';
  end if;
  if ev.policy_version <> 1 then
    raise exception 'Legacy operation unavailable for successor events' using errcode = '55000';
  end if;
  if ev.state not in ('DRAFT', 'OPEN') then
    raise exception 'Staff assignment closed for this event state'
      using errcode = '55000';
  end if;
  if not exists (
    select 1 from public.organizations o
    where o.id = ev.organization_id and o.active
  ) then
    raise exception 'Organization is inactive' using errcode = '55000';
  end if;
  perform 1
    from public.organization_memberships m
    join auth.users u on u.id = m.user_id
   where m.organization_id = ev.organization_id
     and m.user_id = staff_uid and m.role = 'staff' and m.active
     and identity_private.is_org_officer_eligible(ev.organization_id, m.user_id)
   for share of m;
  if not found then
    raise exception 'Target account is not an active verified organization Staff member'
      using errcode = '22023';
  end if;

  insert into public.event_staff(event_id, staff_user_id, assigned_by)
    values (eid, staff_uid, auth.uid())
    returning id into assigned_id;
  return assigned_id;
end;
$fn$;

create or replace function public.lock_event_finalization_manager(org_id uuid)
returns boolean language plpgsql security definer set search_path = ''
as $fn$
declare
  actor uuid := auth.uid();
begin
  perform 1 from auth.users u
    where u.id = actor and identity_private.is_verified_account(actor)
    for share;
  if not found then return false; end if;
  perform 1 from public.platform_admins a where a.user_id = actor for share;
  if found then return true; end if;
  perform 1 from public.organization_memberships m
    join public.organizations o on o.id = m.organization_id
    where m.organization_id = org_id and m.user_id = actor
      and m.role = 'leader' and m.active and o.active
      and identity_private.is_org_officer_eligible(org_id, actor)
    for share of m, o;
  return found;
end;
$fn$;

create or replace function public.lock_offline_staff(
  p_event_id uuid, p_org_id uuid, p_assignment_id uuid
)
returns uuid language plpgsql security definer set search_path = ''
as $fn$
declare
  actor uuid := auth.uid();
  assignment uuid;
begin
  perform 1 from auth.users u
    where u.id = actor and identity_private.is_org_officer_eligible(p_org_id, actor)
    for share;
  if not found then
    raise exception 'Offline evidence not permitted' using errcode = '42501';
  end if;
  select a.id into assignment from public.event_staff a
    join public.organizations o on o.id = p_org_id
    join public.organization_memberships m
      on m.organization_id = o.id and m.user_id = a.staff_user_id
    where a.event_id = p_event_id and a.staff_user_id = actor
      and (p_assignment_id is null or a.id = p_assignment_id)
      and a.revoked_at is null and o.active and m.active and m.role = 'staff'
    for share of a, o, m;
  if not found then
    raise exception 'Offline evidence not permitted' using errcode = '42501';
  end if;
  return assignment;
end;
$fn$;

create or replace function offline_b1_private.lock_head(org_id uuid)
returns boolean language plpgsql security definer set search_path = ''
as $fn$
declare actor uuid := auth.uid();
begin
  perform 1 from auth.users u
    where u.id = actor and identity_private.is_org_officer_eligible(org_id, actor)
    for share;
  if not found then return false; end if;
  perform 1 from public.organization_memberships m
    join public.organizations o on o.id = m.organization_id
    where m.organization_id = org_id and m.user_id = actor
      and m.role = 'leader' and m.active and o.active
    for share of m, o;
  return found;
end;
$fn$;

create or replace function offline_b1_private.entry_assignment_counts(ev public.events)
returns table(active_assignment_count bigint, prepared_assignment_count bigint)
language sql stable set search_path = '' as $fn$
  select count(*), count(p.id)
  from public.event_staff a
  join public.organizations o on o.id = ev.organization_id and o.active
  join public.organization_memberships m on m.organization_id = o.id and m.user_id = a.staff_user_id
    and m.active and m.role = 'staff'
  join auth.users u on u.id = a.staff_user_id
    and identity_private.is_org_officer_eligible(ev.organization_id, a.staff_user_id)
  left join offline_b1_private.preparations p on p.assignment_id = a.id
  where a.event_id = ev.id and a.revoked_at is null;
$fn$;

create or replace function public.assign_event_staff_v2(p_event_id uuid, p_staff_user_id uuid)
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $fn$
declare ev public.events%rowtype; a public.event_staff%rowtype;
begin
  ev := offline_b1_private.entry_manager_event(p_event_id, true);
  if p_staff_user_id is null then raise exception 'Staff identifier required' using errcode = '22023'; end if;
  if ev.state not in ('DRAFT', 'OPEN') then
    raise exception 'Staff assignment closed for this event state' using errcode = '55000';
  end if;
  perform 1 from auth.users u
    where u.id = p_staff_user_id and identity_private.is_org_officer_eligible(ev.organization_id, p_staff_user_id)
    for share;
  if not found then
    raise exception 'Target account is not active verified organization Staff' using errcode = '22023';
  end if;
  perform 1 from public.organization_memberships m
    where m.organization_id = ev.organization_id
      and m.user_id = p_staff_user_id and m.role = 'staff' and m.active
    for share;
  if not found then
    raise exception 'Target account is not active verified organization Staff' using errcode = '22023';
  end if;
  insert into public.event_staff(event_id, staff_user_id, assigned_by)
    values(ev.id, p_staff_user_id, auth.uid()) returning * into a;
  return jsonb_build_object('policy_version', 2, 'event_id', ev.id, 'assignment_id', a.id,
    'staff_user_id', a.staff_user_id, 'assigned_at', a.assigned_at, 'assigned_by', a.assigned_by);
end;
$fn$;

create or replace function public.list_assigned_events_v2(p_limit integer default 100, p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path = '' set timezone = 'UTC' as $fn$
declare actor uuid := auth.uid(); answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit, p_offset);
  perform 1 from auth.users u
    where u.id = actor and identity_private.is_verified_account(actor)
    for share;
  if not found then raise exception 'Entry not permitted' using errcode = '42501'; end if;
  with scoped as (
    select e as ev, a as assignment, e.starts_at, e.id as event_id
    from public.event_staff a join public.events e on e.id = a.event_id and e.policy_version = 2
    join offline_b1_private.event_creation_receipts r on r.event_id = e.id
    join public.organizations o on o.id = e.organization_id and o.active
    join public.organization_memberships m on m.organization_id = o.id and m.user_id = a.staff_user_id
      and m.active and m.role = 'staff'
    where a.staff_user_id = actor and a.revoked_at is null
      and identity_private.is_org_officer_eligible(o.id, actor)
  ), page as (
    select * from scoped s order by s.starts_at desc, s.event_id limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version', 2, 'total', (select count(*) from scoped),
    'items', (select coalesce(jsonb_agg(offline_b1_private.entry_staff_item(p.ev, p.assignment)
      order by p.starts_at desc, p.event_id), '[]'::jsonb) from page p)) into answer;
  return answer;
end;
$fn$;

create or replace function membership_private.lock_head(a uuid, o uuid)
returns bigint language plpgsql volatile set search_path = '' as $fn$
declare rev bigint;
begin
  if o is null or a is null or auth.uid() is distinct from a then
    raise exception 'Forbidden' using errcode = '42501';
  end if;
  perform 1 from auth.users u
    where u.id = a and identity_private.is_org_officer_eligible(o, a)
    for share nowait;
  if not found then raise exception 'Forbidden' using errcode = '42501'; end if;
  perform 1 from public.organizations org where org.id = o and org.active for share nowait;
  if not found then raise exception 'Forbidden' using errcode = '42501'; end if;
  select m.revision into rev from public.organization_memberships m
   where m.organization_id = o and m.user_id = a and m.role = 'leader' and m.active
     for share nowait;
  if rev is null then raise exception 'Forbidden' using errcode = '42501'; end if;
  return rev;
end;
$fn$;

create or replace function public.list_staff_candidates_v1(
  p_organization_id uuid, p_purpose text,
  p_event_id uuid default null, p_limit integer default 100, p_offset integer default 0
)
returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare
  head_student text;
  result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_purpose is null or p_purpose not in ('event', 'settlement')
    or (p_purpose = 'event') <> (p_event_id is not null)
    or p_limit is null or p_limit not between 1 and 100 or p_offset is null or p_offset < 0 then
    raise exception 'Invalid Staff request' using errcode = '22023';
  end if;

  if p_purpose = 'event' then
    if not public.can_manage_org(p_organization_id) or not exists (
      select 1 from public.events e join public.organizations o on o.id = e.organization_id
      where e.id = p_event_id and e.organization_id = p_organization_id and o.active
        and e.state in ('DRAFT', 'OPEN') and (e.policy_version = 1 or
          (e.policy_version = 2 and exists (select 1 from offline_b1_private.event_creation_receipts r
            where r.event_id = e.id)))
    ) then raise exception 'Staff unavailable' using errcode = '42501'; end if;
  else
    if not coalesce(offline_b1_private.a44_authority(p_organization_id, auth.uid()) like 'head:%', false) then
      raise exception 'Staff unavailable' using errcode = '42501';
    end if;
    head_student := offline_b1_private.a42_identity(auth.uid());
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('user_id', page.user_id, 'full_name', page.full_name)
    order by page.user_id), '[]'::jsonb) into result
  from (
    select m.user_id,
           nullif(btrim(s.full_name, E' \t\r\n'), '') as full_name
    from public.organization_memberships m
    join auth.users u on u.id = m.user_id
    left join public.students s on s.student_id = offline_b1_private.a42_identity(m.user_id)
    where m.organization_id = p_organization_id and m.active and m.role = 'staff'
      and identity_private.is_org_officer_eligible(p_organization_id, m.user_id)
      and case when p_purpose = 'event' then
        not exists (select 1 from public.event_staff a where a.event_id = p_event_id
          and a.staff_user_id = m.user_id and a.revoked_at is null)
      else m.user_id <> auth.uid() and s.student_id <> head_student end
    order by m.user_id limit p_limit offset p_offset
  ) page;
  return result;
end;
$fn$;

create or replace function public.list_organization_event_summaries_v1(
  p_organization_id uuid, p_limit integer default 100, p_offset integer default 0
) returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $fn$
declare actor uuid := auth.uid(); member_role text; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset < 0 then
    raise exception 'Invalid organization read' using errcode = '22023';
  end if;
  select m.role into member_role
  from public.organization_memberships m
  join public.organizations o on o.id = m.organization_id and o.active
  where m.organization_id = p_organization_id and m.user_id = actor and m.active
    and public.hnu_verified_user()
    and identity_private.is_org_officer_eligible(p_organization_id, actor);
  if member_role is null then
    raise exception 'Organization unavailable' using errcode = '42501';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'event_id', page.id, 'organization_id', p_organization_id,
    'policy_version', page.policy_version, 'title', page.title,
    'starts_at', page.starts_at, 'ends_at', page.ends_at, 'state', page.state,
    'assigned', page.assigned) order by page.starts_at desc, page.id), '[]'::jsonb)
  into result
  from (
    select e.id, e.policy_version, e.title, e.starts_at, e.ends_at, e.state,
      (member_role = 'staff' and exists (
        select from public.event_staff a where a.event_id = e.id
          and a.staff_user_id = actor and a.revoked_at is null
      )) as assigned
    from public.events e
    where e.organization_id = p_organization_id
      and (e.policy_version = 1 or (e.policy_version = 2 and exists (
        select from offline_b1_private.event_creation_receipts r
        where r.event_id = e.id and r.organization_id = e.organization_id)))
      and (e.state in ('OPEN', 'SYNCING', 'FINALIZED', 'LOCKED')
        or (e.state = 'DRAFT' and (member_role = 'leader' or
          (member_role = 'staff' and exists (
            select from public.event_staff a where a.event_id = e.id
              and a.staff_user_id = actor and a.revoked_at is null)))))
    order by e.starts_at desc, e.id limit p_limit offset p_offset
  ) page;
  return result;
end;
$fn$;

create or replace function public.list_organization_people_v1(
  p_organization_id uuid, p_limit integer default 100, p_offset integer default 0
) returns jsonb language plpgsql stable security definer set search_path = '' as $fn$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset < 0 then
    raise exception 'Invalid organization read' using errcode = '22023';
  end if;
  if not public.hnu_verified_user() or not exists (
    select from public.organization_memberships m
    join public.organizations o on o.id = m.organization_id and o.active
    where m.organization_id = p_organization_id and m.user_id = auth.uid() and m.active
      and identity_private.is_org_officer_eligible(p_organization_id, auth.uid())
  ) then
    raise exception 'Organization unavailable' using errcode = '42501';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('role', page.role, 'full_name', page.full_name)
    order by page.role, page.user_id), '[]'::jsonb)
  into result
  from (
    select m.role, m.user_id,
           nullif(btrim(s.full_name, E' \t\r\n'), '') as full_name
    from public.organization_memberships m
    join auth.users u on u.id = m.user_id
    left join public.students s on s.student_id = offline_b1_private.a42_identity(m.user_id)
    where m.organization_id = p_organization_id and m.active
      and identity_private.is_org_officer_eligible(p_organization_id, m.user_id)
    order by m.role, m.user_id limit p_limit offset p_offset
  ) page;
  return result;
end;
$fn$;

-- Update A4 / A4.2 / A4.3 / A4.4 / A4.5 identity and former-member officer eligibility checks
-- so managed student accounts resolve without students.institutional_email and former members
-- lose dispute, lock/clearance, settlement, and Head reporting authority consistently across
-- empty or updated populations while preserving all historical decisions, settlements, and audits.
create or replace function offline_b1_private.a4_current_student()
returns text language sql stable set search_path = '' as $fn$
  select identity_private.resolved_student_id(auth.uid());
$fn$;

create or replace function offline_b1_private.a42_verified_email(p_user uuid)
returns text language sql stable set search_path = '' as $fn$
  select case
    when exists (select 1 from identity_private.account_security s where s.user_id = p_user) then
      case when identity_private.is_verified_account(p_user) then identity_private.resolved_hnu_email(p_user) else null end
    else (
      select membership_private.valid_email(u.email) from auth.users u
      where u.id = p_user and u.email_confirmed_at is not null
        and membership_private.valid_email(u.email) is not null
        and (select count(*) from auth.users x
             where membership_private.normalized(x.email) = membership_private.valid_email(u.email)) = 1
    )
  end;
$fn$;

create or replace function offline_b1_private.a42_identity(p_user uuid)
returns text language sql stable set search_path = '' as $fn$
  select identity_private.resolved_student_id(p_user);
$fn$;

create or replace function offline_b1_private.a42_authority(p_org uuid, p_user uuid)
returns text language sql stable set search_path = '' as $fn$
  select case
    when m.active and m.role = 'leader' then 'head:' || m.revision::text
    when m.active and m.role = 'staff' and g.active and g.membership_revision = m.revision
      then 'delegate:' || m.revision::text || ':' || g.revision::text
    else null end
  from public.organizations o
  left join public.organization_memberships m on m.organization_id = o.id and m.user_id = p_user
  left join lateral (select x.active, x.membership_revision, x.revision from offline_b1_private.a42_review_grants x
    where x.organization_id = o.id and x.user_id = p_user order by x.revision desc limit 1) g on true
  where o.id = p_org and o.active
    and offline_b1_private.a42_identity(p_user) is not null
    and identity_private.is_org_officer_eligible(o.id, p_user);
$fn$;

create or replace function offline_b1_private.a42_conflict_candidates(p_org uuid)
returns table(reviewer_id uuid, is_head boolean, current_designation boolean)
language sql stable set search_path = '' as $fn$
  select m.user_id, m.role = 'leader',
    m.active
    and identity_private.is_org_officer_eligible(m.organization_id, m.user_id)
    and (m.role = 'leader' or
      (m.role = 'staff' and coalesce(g.active and g.membership_revision = m.revision, false)))
  from public.organization_memberships m
  left join lateral (select x.active, x.membership_revision from offline_b1_private.a42_review_grants x
    where x.organization_id = m.organization_id and x.user_id = m.user_id order by x.revision desc limit 1) g on true
  where m.organization_id = p_org and (m.role = 'leader' or coalesce(g.active, false));
$fn$;

create or replace function public.get_dispute_review_grant_v1(p_organization_id uuid, p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $fn$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select jsonb_build_object('organization_id', o.id, 'user_id', m.user_id,
    'head_revision', h.revision::text, 'membership_revision', m.revision::text,
    'revision', coalesce(g.revision, 0)::text,
    'active', coalesce(g.active and g.membership_revision = m.revision
      and m.active and m.role = 'staff'
      and offline_b1_private.a42_identity(m.user_id) is not null
      and identity_private.is_org_officer_eligible(o.id, m.user_id), false))
    into result from public.organizations o
    join public.organization_memberships h on h.organization_id = o.id and h.user_id = auth.uid() and h.active and h.role = 'leader'
    join public.organization_memberships m on m.organization_id = o.id and m.user_id = p_user_id
    left join lateral (select x.* from offline_b1_private.a42_review_grants x where x.organization_id = o.id
      and x.user_id = m.user_id order by x.revision desc limit 1) g on true
    where o.id = p_organization_id and o.active and m.user_id <> h.user_id
      and offline_b1_private.a42_verified_email(h.user_id) is not null
      and identity_private.is_org_officer_eligible(o.id, h.user_id);
  if result is null then raise exception 'Dispute unavailable' using errcode = '42501'; end if;
  return result;
end;
$fn$;

create or replace function public.set_dispute_review_grant_v1(p_organization_id uuid, p_user_id uuid, p_active boolean,
  p_expected_head_revision bigint, p_expected_membership_revision bigint, p_expected_revision bigint, p_request_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' set timezone = 'UTC' set lock_timeout = '250ms' as $fn$
declare uid uuid := auth.uid(); h bigint; m public.organization_memberships%rowtype;
  prior offline_b1_private.a42_review_grants%rowtype; receipt offline_b1_private.a42_review_grants%rowtype;
  replay boolean := false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_request_id is null or p_user_id is null or p_active is null
    or p_expected_head_revision is null or p_expected_head_revision < 1
    or p_expected_membership_revision is null or p_expected_membership_revision < 1
    or p_expected_revision is null or p_expected_revision < 0 then
    raise exception 'Invalid review grant' using errcode = '22023';
  end if;
  if uid is null or uid = p_user_id or offline_b1_private.a42_verified_email(uid) is null
    or not identity_private.is_org_officer_eligible(p_organization_id, uid)
    or not exists(select 1 from public.organization_memberships head_member join public.organizations o on o.id = head_member.organization_id
      where head_member.organization_id = p_organization_id and head_member.user_id = uid
        and head_member.active and head_member.role = 'leader' and o.active) then
    raise exception 'Dispute unavailable' using errcode = '42501';
  end if;
  perform 1 from public.organizations o where o.id = p_organization_id and o.active for update;
  if not found or uid is null or uid = p_user_id then raise exception 'Dispute unavailable' using errcode = '42501'; end if;
  perform 1 from auth.users u where u.id = uid for share;
  select x.revision into h from public.organization_memberships x
    where x.organization_id = p_organization_id and x.user_id = uid and x.active and x.role = 'leader' for share;
  if h is null or offline_b1_private.a42_verified_email(uid) is null
    or not identity_private.is_org_officer_eligible(p_organization_id, uid) then
    raise exception 'Dispute unavailable' using errcode = '42501';
  end if;
  if p_active then
    perform offline_b1_private.a42_lock_identity(p_user_id);
    if not identity_private.is_org_officer_eligible(p_organization_id, p_user_id) then
      raise exception 'Dispute unavailable' using errcode = '42501';
    end if;
  end if;
  select * into m from public.organization_memberships x
    where x.organization_id = p_organization_id and x.user_id = p_user_id for share;
  if not found or (p_active and (not m.active or m.role <> 'staff')) then
    raise exception 'Dispute unavailable' using errcode = '42501';
  end if;
  if h <> p_expected_head_revision or m.revision <> p_expected_membership_revision then
    raise exception 'Stale review grant' using errcode = '55000';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('a42-grant:' || uid::text || ':' || p_request_id::text, 0));
  select * into prior from offline_b1_private.a42_review_grants g where g.organization_id = p_organization_id
    and g.user_id = p_user_id order by g.revision desc limit 1;
  select * into receipt from offline_b1_private.a42_review_grants g where g.actor_id = uid and g.request_id = p_request_id;
  if found then
    if receipt.organization_id <> p_organization_id or receipt.user_id <> p_user_id or receipt.active <> p_active
      or receipt.revision <> p_expected_revision + 1 or receipt.membership_revision <> p_expected_membership_revision
      or receipt.head_revision <> p_expected_head_revision then
      raise exception 'Dispute request conflicts' using errcode = '23505';
    end if;
    if receipt.revision <> prior.revision then raise exception 'Stale review grant' using errcode = '55000'; end if;
    replay := true;
  else
    if coalesce(prior.revision, 0) <> p_expected_revision then
      raise exception 'Stale review grant' using errcode = '55000';
    end if;
    if (p_active and coalesce(prior.active and prior.membership_revision = m.revision, false))
      or (not p_active and not coalesce(prior.active, false)) then
      raise exception 'Review grant unchanged' using errcode = '55000';
    end if;
    insert into offline_b1_private.a42_review_grants(organization_id, user_id, revision, membership_revision, head_revision,
      active, actor_id, request_id, recorded_at)
    values(p_organization_id, p_user_id, p_expected_revision + 1, m.revision, h, p_active, uid, p_request_id, clock_timestamp())
    returning * into receipt;
  end if;
  if offline_b1_private.a42_verified_email(uid) is null
    or not identity_private.is_org_officer_eligible(p_organization_id, uid)
    or (p_active and (offline_b1_private.a42_identity(p_user_id) is null
      or not identity_private.is_org_officer_eligible(p_organization_id, p_user_id))) then
    raise exception 'Dispute unavailable' using errcode = '42501';
  end if;
  return (to_jsonb(receipt) - 'revision' - 'membership_revision' - 'head_revision') || jsonb_build_object(
    'revision', receipt.revision::text, 'membership_revision', receipt.membership_revision::text,
    'head_revision', receipt.head_revision::text, 'replayed', replay);
end;
$fn$;

create or replace function offline_b1_private.a43_scope(p_org uuid, p_user uuid, p_allow_admin boolean)
returns text language sql stable set search_path = '' as $fn$
  select case
    when p_allow_admin and offline_b1_private.a43_is_admin(p_user) then 'admin'
    when m.active and m.role = 'leader' and identity_private.is_org_officer_eligible(o.id, p_user)
      then 'head:' || m.revision::text end
  from public.organizations o
  left join public.organization_memberships m on m.organization_id = o.id and m.user_id = p_user
  where o.id = p_org and o.active and offline_b1_private.a42_verified_email(p_user) is not null;
$fn$;

create or replace function offline_b1_private.a44_authority(p_org uuid, p_user uuid)
returns text language sql stable set search_path = '' as $fn$
  select case when m.active and m.role = 'leader' then 'head:' || m.revision::text
    when m.active and m.role = 'staff' and g.active and g.membership_revision = m.revision
      and g.target_student_id = offline_b1_private.a42_identity(p_user)
      then 'delegate:' || m.revision::text || ':' || g.revision::text end
  from public.organizations o
  join public.organization_memberships m on m.organization_id = o.id and m.user_id = p_user
  left join lateral (select x.* from offline_b1_private.a44_settlement_grants x
    where x.organization_id = o.id and x.user_id = p_user order by x.revision desc limit 1) g on true
  where o.id = p_org and o.active
    and offline_b1_private.a42_identity(p_user) is not null
    and identity_private.is_org_officer_eligible(o.id, p_user);
$fn$;

create or replace function public.get_settlement_grant_v1(p_organization_id uuid, p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $fn$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  select jsonb_build_object('organization_id', o.id, 'user_id', m.user_id,
    'head_revision', h.revision::text, 'membership_revision', m.revision::text,
    'revision', coalesce(g.revision, 0)::text, 'designated', coalesce(g.active, false),
    'active', coalesce(g.active and g.membership_revision = m.revision and m.active and m.role = 'staff'
      and g.target_student_id = offline_b1_private.a42_identity(m.user_id)
      and identity_private.is_org_officer_eligible(o.id, m.user_id), false))
    into result from public.organizations o
    join public.organization_memberships h on h.organization_id = o.id and h.user_id = auth.uid() and h.active and h.role = 'leader'
    join public.organization_memberships m on m.organization_id = o.id and m.user_id = p_user_id
    left join lateral (select x.* from offline_b1_private.a44_settlement_grants x where x.organization_id = o.id
      and x.user_id = m.user_id order by x.revision desc limit 1) g on true
    where o.id = p_organization_id and o.active and m.user_id <> h.user_id
      and offline_b1_private.a42_identity(h.user_id) is not null
      and identity_private.is_org_officer_eligible(o.id, h.user_id);
  if result is null then raise exception 'Settlement unavailable' using errcode = '42501'; end if;
  return result;
end;
$fn$;

create or replace function public.set_settlement_grant_v1(p_organization_id uuid, p_user_id uuid, p_active boolean,
  p_expected_head_revision bigint, p_expected_membership_revision bigint, p_expected_revision bigint, p_request_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = '' set timezone = 'UTC' set lock_timeout = '250ms' as $fn$
declare uid uuid := auth.uid(); token text; sid text; target_sid text; member_row public.organization_memberships%rowtype;
  prior offline_b1_private.a44_settlement_grants%rowtype; receipt offline_b1_private.a44_settlement_grants%rowtype;
  replay boolean := false;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_request_id is null or p_user_id is null or p_active is null
    or p_expected_head_revision is null or p_expected_head_revision < 1
    or p_expected_membership_revision is null or p_expected_membership_revision < 1
    or p_expected_revision is null or p_expected_revision < 0 then
    raise exception 'Invalid settlement request' using errcode = '22023';
  end if;
  if uid = p_user_id or coalesce(offline_b1_private.a44_authority(p_organization_id, uid) like 'head:%', false) = false then
    raise exception 'Settlement unavailable' using errcode = '42501';
  end if;
  perform 1 from public.organizations o where o.id = p_organization_id and o.active for update;
  if not found then raise exception 'Settlement unavailable' using errcode = '42501'; end if;
  token := offline_b1_private.a43_lock_scope(p_organization_id, uid, false, true);
  sid := offline_b1_private.a42_identity(uid);
  if not exists(select 1 from public.organization_memberships m where m.organization_id = p_organization_id
    and m.user_id = p_user_id and (not p_active or (m.active and m.role = 'staff'))) then
    raise exception 'Settlement unavailable' using errcode = '42501';
  end if;
  if p_active then
    if offline_b1_private.a42_identity(p_user_id) is null
       or not identity_private.is_org_officer_eligible(p_organization_id, p_user_id) then
      raise exception 'Settlement unavailable' using errcode = '42501';
    end if;
    target_sid := offline_b1_private.a42_lock_identity(p_user_id);
    if target_sid = sid then raise exception 'Settlement unavailable' using errcode = '42501'; end if;
  end if;
  select * into member_row from public.organization_memberships m where m.organization_id = p_organization_id
    and m.user_id = p_user_id for share;
  if not found or (p_active and (not member_row.active or member_row.role <> 'staff'
     or not identity_private.is_org_officer_eligible(p_organization_id, p_user_id))) then
    raise exception 'Settlement unavailable' using errcode = '42501';
  end if;
  if token <> ('head:' || p_expected_head_revision::text) or member_row.revision <> p_expected_membership_revision then
    raise exception 'Stale settlement authority' using errcode = '55000';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('a44-grant:' || uid::text || ':' || p_request_id::text, 0));
  select * into prior from offline_b1_private.a44_settlement_grants x where x.organization_id = p_organization_id
    and x.user_id = p_user_id order by x.revision desc limit 1;
  select * into receipt from offline_b1_private.a44_settlement_grants x where x.actor_id = uid and x.request_id = p_request_id;
  if found then
    if receipt.organization_id <> p_organization_id or receipt.user_id <> p_user_id or receipt.active <> p_active
      or receipt.revision <> p_expected_revision + 1 or receipt.membership_revision <> p_expected_membership_revision
      or receipt.head_revision <> p_expected_head_revision then raise exception 'Settlement request conflicts' using errcode = '23505'; end if;
    if receipt.revision is distinct from prior.revision or receipt.actor_student_id <> sid
      or (p_active and receipt.target_student_id is distinct from target_sid) then
      raise exception 'Stale settlement authority' using errcode = '55000';
    end if;
    replay := true;
  else
    if coalesce(prior.revision, 0) <> p_expected_revision then raise exception 'Stale settlement revision' using errcode = '55000'; end if;
    if (p_active and coalesce(prior.active and prior.membership_revision = member_row.revision
        and prior.target_student_id = target_sid, false))
      or (not p_active and not coalesce(prior.active, false)) then
      raise exception 'Settlement grant unchanged' using errcode = '55000';
    end if;
    if not p_active then target_sid := prior.target_student_id; end if;
    insert into offline_b1_private.a44_settlement_grants(organization_id, user_id, revision, membership_revision, head_revision,
      active, target_student_id, actor_id, actor_student_id, request_id, recorded_at)
      values(p_organization_id, p_user_id, p_expected_revision + 1, member_row.revision, p_expected_head_revision,
        p_active, target_sid, uid, sid, p_request_id, clock_timestamp()) returning * into receipt;
  end if;
  if offline_b1_private.a44_authority(p_organization_id, uid) is distinct from token
    or offline_b1_private.a42_identity(uid) is distinct from sid
    or (p_active and (offline_b1_private.a42_identity(p_user_id) is distinct from target_sid
      or not identity_private.is_org_officer_eligible(p_organization_id, p_user_id))) then
    raise exception 'Settlement unavailable' using errcode = '42501';
  end if;
  return (to_jsonb(receipt) - 'actor_student_id' - 'target_student_id') || jsonb_build_object(
    'revision', receipt.revision::text, 'membership_revision', receipt.membership_revision::text,
    'head_revision', receipt.head_revision::text, 'replayed', replay);
end;
$fn$;

create or replace function offline_b1_private.a42_lock_identity(p_user uuid)
returns text language plpgsql volatile set search_path = '' as $fn$
declare
  v_has_acc boolean := false;
  v_sid text;
  n text;
begin
  perform 1 from auth.users u where u.id = p_user for share;
  select exists (select 1 from identity_private.account_security s where s.user_id = p_user)
    into v_has_acc;

  if v_has_acc then
    perform 1 from identity_private.account_security s where s.user_id = p_user for share;
    v_sid := identity_private.resolved_student_id(p_user);
    if v_sid is null then
      raise exception 'Dispute unavailable' using errcode = '42501';
    end if;
    perform 1 from public.students s where s.student_id = v_sid and s.active for share;
    if not found then
      raise exception 'Dispute unavailable' using errcode = '42501';
    end if;
    perform 1 from public.profiles p where p.user_id = p_user and p.student_id = v_sid for share;
    if not found or offline_b1_private.a42_identity(p_user) is distinct from v_sid then
      raise exception 'Dispute unavailable' using errcode = '42501';
    end if;
    return v_sid;
  end if;

  n := offline_b1_private.a42_verified_email(p_user);
  select s.student_id into v_sid from public.students s where s.institutional_email = n and s.active for share;
  if v_sid is null then raise exception 'Dispute unavailable' using errcode = '42501'; end if;
  perform 1 from public.profiles p where p.user_id = p_user and p.student_id = v_sid for share;
  if not found or offline_b1_private.a42_identity(p_user) is distinct from v_sid then
    raise exception 'Dispute unavailable' using errcode = '42501';
  end if;
  return v_sid;
end;
$fn$;

-- Update A2 obligation candidate resolution (R3 student-only):
-- Managed student officers resolve via account_security + profiles + active students
-- (without requiring students.institutional_email); legacy pre-migration officers retain
-- exact email-based resolution.
create or replace function offline_b1_private.a2_candidate(ev public.events)
returns jsonb language plpgsql stable set search_path = '' set timezone = 'UTC' as $fn$
declare candidate jsonb;
begin
  with config as materialized (
    select a.audience, offline_b1_private.a2_population_json(ev.organization_id) as population
    from offline_b1_private.a2_events a where a.event_id = ev.id
  ), member_rows as materialized (
    select m.user_id, m.role, m.revision
    from public.organization_memberships m
    where m.organization_id = ev.organization_id and m.active and m.role in ('leader', 'staff')
    order by m.user_id limit 10001
  ), member_identity as materialized (
    select m.user_id, m.role, m.revision, p.student_id as profile_student_id,
      membership_private.valid_email(u.email) as email, u.email_confirmed_at,
      acc.account_kind, acc.login_identifier,
      identity_private.is_verified_account(m.user_id) as account_verified
    from member_rows m
    left join auth.users u on u.id = m.user_id
    left join public.profiles p on p.user_id = m.user_id
    left join identity_private.account_security acc on acc.user_id = m.user_id
    where (select count(*) from member_rows) <= 10000
  ), auth_counts as materialized (
    select e.email, count(*) as n
    from (select distinct i.email from member_identity i where i.email is not null and i.account_kind is null) e
    join auth.users x on membership_private.normalized(x.email) = e.email
    group by e.email
  ), officer_rows as materialized (
    select m.user_id, m.role, m.revision, m.profile_student_id, m.email,
      coalesce(sp.student_id, sl.student_id) as student_id,
      case
        when m.account_kind = 'student' then
          case
            when not m.account_verified then 'unverified'
            when sp.student_id is null then 'no_active_roster_match'
            when m.profile_student_id is distinct from sp.student_id then 'unlinked_or_conflicting_profile'
            else 'resolved'
          end
        else
          case
            when m.email_confirmed_at is null or m.email is null then 'unverified'
            when coalesce(a.n, 0) <> 1 then 'ambiguous_auth'
            when sl.student_id is null then 'no_active_roster_match'
            when m.profile_student_id is distinct from sl.student_id then 'unlinked_or_conflicting_profile'
            else 'resolved'
          end
      end as resolution
    from member_identity m
    left join auth_counts a on a.email = m.email
    left join public.students sp on m.account_kind = 'student'
      and lower(sp.student_id) = m.login_identifier and sp.active
    left join public.students sl on m.account_kind is null
      and sl.institutional_email = m.email and sl.active
  ), candidates as materialized (
    select s.student_id, s.full_name as student_name, s.program_code, s.year_level,
      case when o.user_id is null then 'regular' else 'officer' end as category
    from public.students s cross join config f
    left join officer_rows o on o.student_id = s.student_id and o.resolution = 'resolved'
    where (select count(*) from member_rows) <= 10000 and s.active
      and not exists(select 1 from officer_rows u where u.resolution <> 'resolved'
        and (u.student_id = s.student_id or u.profile_student_id = s.student_id))
      and f.population @> jsonb_build_array(jsonb_build_object('program_code', s.program_code, 'year_level', s.year_level))
      and case when o.user_id is not null then
        f.audience->'officer'->>'mode' = 'all_eligible'
        or (f.audience->'officer'->>'mode' = 'selected' and f.audience->'officer'->'pairs' @>
          jsonb_build_array(jsonb_build_object('program_code', s.program_code, 'year_level', s.year_level)))
      else f.audience->'regular'->>'mode' = 'selected' and f.audience->'regular'->'pairs' @>
          jsonb_build_array(jsonb_build_object('program_code', s.program_code, 'year_level', s.year_level)) end
    order by s.student_id collate "C" limit 10001
  ), rules as materialized (
    select c.id as checkpoint_id, c.label, c.direction, c.sort_order, c.opens_at, c.closes_at,
      r.regular_required, r.regular_rate_centavos, r.officer_required, r.officer_rate_centavos
    from public.event_checkpoints c left join offline_b1_private.a2_checkpoint_rules r
      on r.event_id = c.event_id and r.checkpoint_id = c.id
    where c.event_id = ev.id order by c.sort_order, c.id limit 65
  )
  select jsonb_build_object('event_id', ev.id, 'organization_id', ev.organization_id, 'title', ev.title,
    'starts_at', ev.starts_at, 'ends_at', ev.ends_at, 'audience', f.audience, 'population', f.population,
    'active_officer_count', (select count(*) from member_rows),
    'officers', (select coalesce(jsonb_agg(to_jsonb(o) order by o.user_id), '[]'::jsonb) from officer_rows o),
    'participants', (select coalesce(jsonb_agg(to_jsonb(c) order by c.student_id collate "C"), '[]'::jsonb) from candidates c),
    'checkpoints', (select coalesce(jsonb_agg(to_jsonb(c) order by c.sort_order, c.checkpoint_id), '[]'::jsonb) from rules c))
    || coalesce((select jsonb_build_object('publication_grace', jsonb_build_object(
      'days', g.grace_days, 'revision', g.revision))
      from offline_b1_private.a4_event_config g where g.event_id = ev.id), '{}'::jsonb)
  into candidate from config f;
  if candidate is null then raise exception 'Obligation contract unavailable' using errcode = '42501'; end if;
  perform offline_b1_private.a2_years(candidate->'audience', candidate->'population');
  if (candidate->>'active_officer_count')::bigint > 10000 or jsonb_array_length(candidate->'participants') > 10000
    or jsonb_array_length(candidate->'checkpoints') > 64 then
    raise exception 'Obligation setup exceeds synthetic limits' using errcode = '22023';
  end if;
  return candidate;
end;
$fn$;

-- Update staff invitation helpers so linked verified HNU Google identities work seamlessly.
create or replace function membership_private.google_target(target uuid, addr text)
returns boolean language sql volatile set search_path = '' as $fn$
  select public.hnu_verified_user()
    and identity_private.resolved_hnu_email(target) = addr
    and identity_private.unique_hnu_email(addr, target)
    and exists (
      select from auth.sessions s
      join auth.mfa_amr_claims c on c.session_id = s.id and c.authentication_method = 'oauth'
      join auth.identities i on i.user_id = s.user_id and i.provider = 'google'
      join auth.users u on u.id = s.user_id
      where s.id = (auth.jwt()->>'session_id')::uuid and s.user_id = target
        and u.deleted_at is null and (u.banned_until is null or u.banned_until <= clock_timestamp())
        and (s.not_after is null or s.not_after > clock_timestamp())
        and membership_private.valid_email(coalesce(i.email, i.identity_data->>'email')) = addr
        and i.identity_data->>'email_verified' = 'true'
        and not exists (select from auth.identities other where other.user_id = target
                        and other.provider not in ('email', 'google'))
    );
$fn$;

create or replace function membership_private.lock_invite_issuer(i membership_private.staff_invitations)
returns boolean language plpgsql set search_path = '' as $fn$
begin
  perform 1 from public.organizations where id = i.organization_id and active for share;
  if not found then return false; end if;
  perform 1 from auth.users u
    where u.id = i.issuer and identity_private.is_verified_account(i.issuer)
    for share;
  if not found then return false; end if;
  if i.head_revision is null then
    perform 1 from public.platform_admins where user_id = i.issuer for share;
  else
    perform 1 from public.organization_memberships where organization_id = i.organization_id
      and user_id = i.issuer and role = 'leader' and active and revision = i.head_revision
      and identity_private.is_org_officer_eligible(i.organization_id, i.issuer) for share;
  end if;
  return found;
end;
$fn$;

-- AUTH-R1-02: Enforce derived organization population membership exclusively on
-- Organization Head Staff appointments, reactivations, and invitations while preserving
-- Platform Admin authority, non-Staff member boundaries, and separate event assignment.
create or replace function membership_private.matches_target(n text, t uuid)
returns boolean language plpgsql volatile set search_path = '' as $fn$
declare
  v_is_managed boolean;
begin
  if n is null or t is null then return false; end if;
  select exists (select 1 from identity_private.account_security s where s.user_id = t)
    into v_is_managed;
  if v_is_managed then
    return identity_private.is_verified_account(t)
      and identity_private.resolved_hnu_email(t) = n
      and identity_private.unique_hnu_email(n, t);
  end if;
  return (
    select count(*) = 1 and coalesce(bool_and(u.id = t and u.email_confirmed_at is not null
      and lower(coalesce(u.email, '')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'), false)
    from auth.users u where membership_private.normalized(u.email) = n
  );
end;
$fn$;

create or replace function public.assign_head_staff(
  p_organization_id uuid, p_email text, p_request_id uuid, p_intent_token text
)
returns jsonb language plpgsql volatile security definer set search_path = ''
set statement_timeout = '2s' set lock_timeout = '250ms' as $fn$
declare
  a uuid; rev bigint; n text; fields text[]; k membership_private.signing_keys%rowtype;
  i bigint; e bigint; p bigint; token_rev bigint; at_time timestamptz; retry integer; s text;
  receipt membership_private.operation_audit%rowtype; rid uuid; t uuid; matches bigint;
  m public.organization_memberships%rowtype; snap jsonb;
begin
  a := membership_private.require_head();
  perform membership_private.lock_rate(a);
  rev := membership_private.lock_head(a, p_organization_id);
  n := membership_private.valid_email(p_email);
  if n is null or p_request_id is null or p_intent_token is null or octet_length(p_intent_token) > 512
    or p_intent_token collate "C" !~ '^v2[.][a-zA-Z0-9_-]{1,64}[.][0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.][0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.][0-9]{1,12}[.][0-9]{1,12}[.][0-9]{1,12}[.][0-9]{1,18}[.][0-9a-f]{64}$' then
    s := 'invalid_input';
  else
    fields := string_to_array(p_intent_token, '.');
    i := fields[5]::bigint; e := fields[6]::bigint; p := fields[7]::bigint; token_rev := fields[8]::bigint;
    select * into k from membership_private.signing_keys where key_id = fields[3]::uuid for share nowait;
    if not found or k.audience <> fields[2] or (not k.signing and clock_timestamp() >= k.verify_until)
       or e <> i + 300 or p <> i + 2592000 or i > extract(epoch from clock_timestamp()) then
      s := 'invalid_input';
    elsif fields[4]::uuid <> p_request_id or token_rev <> rev or
       not membership_private.blinded_equal(decode(fields[9], 'hex'),
        extensions.hmac(membership_private.head_canonical(a, p_request_id, p_organization_id, n,
          k.key_id, k.audience, i, e, p, rev), k.secret, 'sha256')) then
      s := 'request_mismatch';
    elsif extract(epoch from clock_timestamp()) >= p then s := 'request_expired';
    else
      select * into receipt from membership_private.operation_audit
        where actor_uid = a and request_id = p_request_id;
      if found then
        if receipt.operation <> 'head_assign' then return membership_private.result('request_mismatch'); end if;
        rev := membership_private.lock_head(a, p_organization_id);
        if rev <> token_rev then raise exception 'Forbidden' using errcode = '42501'; end if;
        if extract(epoch from clock_timestamp()) >= p then return membership_private.result('request_expired'); end if;
        return membership_private.result(receipt.outcome, receipt.membership, true);
      elsif extract(epoch from clock_timestamp()) >= e then s := 'request_expired';
      else rid := p_request_id;
      end if;
    end if;
  end if;
  at_time := clock_timestamp(); retry := membership_private.budget(a, at_time);
  if retry > 0 then
    if s = 'request_expired' then return membership_private.result(s); end if;
    return membership_private.result('rate_limited', null, false, retry);
  end if;
  if s is not null then
    perform membership_private.record_attempt(a, at_time, 'head_assign', null, p_organization_id, 'staff', s, true, null, null);
    return membership_private.result(s);
  end if;
  if extract(epoch from clock_timestamp()) >= e then
    perform membership_private.record_attempt(a, at_time, 'head_assign', null, p_organization_id, 'staff', 'request_expired', true, null, null);
    return membership_private.result('request_expired');
  end if;
  begin
    select count(distinct x.uid), min(x.uid::text)::uuid into matches, t
      from (
        select u.id as uid from auth.users u where membership_private.normalized(u.email) = n
        union
        select ii.user_id as uid from identity_private.institutional_identities ii where ii.hnu_email = n
      ) x;
    if matches <> 1 then t := null; end if;
    if t = a then raise exception 'Forbidden' using errcode = '42501'; end if;
    if t is not null then
      perform 1 from auth.users u where u.id = t for share nowait;
    end if;
    if membership_private.lock_head(a, p_organization_id) <> rev then
      raise exception 'Forbidden' using errcode = '42501';
    end if;
    if t is null
       or not membership_private.matches_target(n, t)
       or not identity_private.user_in_org_population(p_organization_id, t) then
      s := 'account_unavailable';
    else
      insert into public.organization_memberships(organization_id, user_id, role, granted_by)
        values(p_organization_id, t, 'staff', a) on conflict (organization_id, user_id) do nothing returning * into m;
      if found then s := 'assigned';
      else
        select * into strict m from public.organization_memberships
          where organization_id = p_organization_id and user_id = t for update nowait;
        if m.role <> 'staff' then s := 'membership_unavailable';
        else s := 'already_member'; snap := membership_private.snapshot(m);
        end if;
      end if;
      if s = 'assigned' then snap := membership_private.snapshot(m); end if;
      if not membership_private.matches_target(n, t)
         or not identity_private.user_in_org_population(p_organization_id, t) then
        raise exception 'Account unavailable' using errcode = 'PZ001';
      end if;
    end if;
  exception when sqlstate 'PZ001' then s := 'account_unavailable'; snap := null;
            when lock_not_available or deadlock_detected then s := 'busy'; snap := null;
  end;
  if s in ('busy', 'account_unavailable') then perform membership_private.lock_head(a, p_organization_id); end if;
  perform membership_private.record_attempt(a, at_time, 'head_assign', rid, p_organization_id, 'staff', s, true, snap, null);
  return membership_private.result(s, snap);
exception when lock_not_available or deadlock_detected then return membership_private.result('busy');
end;
$fn$;

create or replace function public.update_head_staff(
  p_organization_id uuid, p_user_id uuid, p_active boolean, p_expected_revision bigint
)
returns jsonb language plpgsql volatile security definer set search_path = ''
set statement_timeout = '2s' set lock_timeout = '250ms' as $fn$
declare
  a uuid; rev bigint; initial_m public.organization_memberships%rowtype;
  m public.organization_memberships%rowtype; exempt boolean; at_time timestamptz;
  retry integer; s text; n text; snap jsonb; prior jsonb;
begin
  a := membership_private.require_head();
  perform membership_private.lock_rate(a);
  rev := membership_private.lock_head(a, p_organization_id);
  if p_user_id = a then raise exception 'Forbidden' using errcode = '42501'; end if;
  select * into initial_m from public.organization_memberships
    where organization_id = p_organization_id and user_id = p_user_id;
  exempt := found and initial_m.role = 'staff' and p_active is false;
  at_time := clock_timestamp();
  if not exempt then
    retry := membership_private.budget(a, at_time);
    if retry > 0 then return membership_private.result('rate_limited', null, false, retry); end if;
  end if;
  if p_user_id is null or p_active is null or p_expected_revision is null or p_expected_revision <= 0 then
    s := 'invalid_input';
  else
    begin
      if p_active and initial_m.role = 'staff' and not initial_m.active
         and initial_m.revision = p_expected_revision then
        select coalesce(identity_private.resolved_hnu_email(u.id), membership_private.valid_email(u.email))
          into n from auth.users u where u.id = p_user_id;
        perform 1 from auth.users u where u.id = p_user_id for share nowait;
      end if;
      if membership_private.lock_head(a, p_organization_id) <> rev then
        raise exception 'Forbidden' using errcode = '42501';
      end if;
      select * into m from public.organization_memberships
        where organization_id = p_organization_id and user_id = p_user_id for update nowait;
      if not found or m.role <> 'staff' then s := 'membership_unavailable';
      elsif m.revision <> p_expected_revision or m.revision <> initial_m.revision
        or m.active <> initial_m.active or m.role <> initial_m.role then
        s := 'state_conflict'; snap := membership_private.snapshot(m);
      elsif m.active = p_active then s := 'unchanged'; snap := membership_private.snapshot(m);
      elsif p_active and (
        n is null
        or not membership_private.matches_target(n, p_user_id)
        or not identity_private.user_in_org_population(p_organization_id, p_user_id)
      ) then
        s := 'account_unavailable';
      else
        prior := membership_private.snapshot(m);
        update public.organization_memberships set active = p_active, revision = revision + 1
          where organization_id = p_organization_id and user_id = p_user_id
            and revision = p_expected_revision returning * into strict m;
        snap := membership_private.snapshot(m); s := 'updated';
        if p_active and (
          not membership_private.matches_target(n, p_user_id)
          or not identity_private.user_in_org_population(p_organization_id, p_user_id)
        ) then
          raise exception 'Account unavailable' using errcode = 'PZ001';
        end if;
      end if;
    exception when sqlstate 'PZ001' then s := 'account_unavailable'; snap := null; prior := null;
              when lock_not_available or deadlock_detected then s := 'busy'; snap := null; prior := null;
    end;
  end if;
  if s in ('busy', 'account_unavailable') then perform membership_private.lock_head(a, p_organization_id); end if;
  if not exempt or s = 'updated' then
    perform membership_private.record_attempt(a, at_time, 'head_update', null, p_organization_id, 'staff', s, not exempt, snap, prior);
  else perform membership_private.coarse(a, false, at_time); end if;
  return membership_private.result(s, snap);
exception when lock_not_available or deadlock_detected then return membership_private.result('busy');
end;
$fn$;

create or replace function public.issue_staff_invitation(
  p_organization_id uuid, p_request_id uuid, p_email text, p_event_ids uuid[] default '{}'
)
returns jsonb language plpgsql security definer set search_path = '' set lock_timeout = '250ms' as $fn$
declare
  actor uuid := auth.uid();
  rev bigint := membership_private.invite_scope(p_organization_id);
  addr text := membership_private.valid_email(p_email);
  ids uuid[];
  i membership_private.staff_invitations;
  ts timestamptz;
  retry integer;
  outcome text;
begin
  if addr is null or p_request_id is null or p_event_ids is null or cardinality(p_event_ids) > 32
     or array_ndims(p_event_ids) > 1 then
    raise invalid_parameter_value using message = 'Invalid invitation';
  end if;
  ids := array(select distinct x from unnest(p_event_ids) x where x is not null order by x);
  if cardinality(ids) <> cardinality(p_event_ids)
     or identity_private.resolved_hnu_email(actor) = addr
     or exists (select from auth.users u where u.id = actor and membership_private.normalized(u.email) = addr) then
    raise invalid_parameter_value using message = 'Invalid invitation';
  end if;

  perform membership_private.lock_rate(actor);
  select * into i from membership_private.staff_invitations
    where issuer = actor and request_id = p_request_id for update;
  if found then
    if i.organization_id <> p_organization_id or i.head_revision is distinct from rev
       or i.event_ids <> ids or (i.email is not null and i.email <> addr) then
      return jsonb_build_object('status', 'request_mismatch');
    end if;
    if i.email is null then
      return jsonb_build_object('status', 'request_not_replayable');
    end if;
    return membership_private.invite_view(i);
  end if;
  ts := clock_timestamp();
  retry := membership_private.budget(actor, ts);
  if retry > 0 then return jsonb_build_object('status', 'rate_limited', 'retry_after_seconds', retry); end if;
  if (rev is not null and not exists (
       select 1 from offline_b1_private.a2_population pop where pop.organization_id = p_organization_id
     ))
     or not membership_private.lock_invite_events(p_organization_id, ids) then
    outcome := 'invalid_input';
  else
    update membership_private.staff_invitations set status = 'expired', email = null, resolved_at = expires_at
      where organization_id = p_organization_id and email = addr and status = 'pending' and expires_at <= clock_timestamp();
    ts := clock_timestamp();
    insert into membership_private.staff_invitations
      (organization_id, issuer, head_revision, request_id, email, event_ids, issued_at, expires_at)
      values (p_organization_id, actor, rev, p_request_id, addr, ids, ts, ts + interval '336 hours')
      on conflict do nothing returning * into i;
    outcome := case when found then 'issued' else 'pending_conflict' end;
  end if;
  perform membership_private.record_attempt(actor, ts, 'invite', null, p_organization_id, 'staff',
    outcome, true, null, null);
  if outcome = 'issued' then return membership_private.invite_view(i); end if;
  return jsonb_build_object('status', outcome);
end;
$fn$;

create or replace function public.activate_staff_invitations()
returns jsonb language plpgsql security definer set search_path = '' set lock_timeout = '250ms' as $fn$
declare
  target uuid := membership_private.require_head();
  addr text;
  i membership_private.staff_invitations;
  m public.organization_memberships;
  assignments uuid[];
  problem text;
  ts timestamptz;
  activated integer := 0;
  failed integer := 0;
  expired integer := 0;
begin
  perform 1 from auth.users u where u.id = target for share;
  addr := identity_private.resolved_hnu_email(target);
  if addr is null or not membership_private.google_target(target, addr) then
    raise insufficient_privilege using message = 'Verified Google session required';
  end if;
  for i in select * from membership_private.staff_invitations
    where email = addr and status = 'pending' order by id limit 10 for update
  loop
    problem := null;
    if i.expires_at > clock_timestamp() then
      if i.issuer = target
         or (i.head_revision is not null and not identity_private.user_in_org_population(i.organization_id, target))
         or not membership_private.lock_invite_events(i.organization_id, i.event_ids) then
        problem := 'ineligible';
      elsif not membership_private.lock_invite_issuer(i) then
        problem := 'authority_lost';
      else
        begin
          insert into public.organization_memberships(organization_id, user_id, role, granted_by)
            values (i.organization_id, target, 'staff', i.issuer) returning * into m;
          with created as (
            insert into public.event_staff(event_id, staff_user_id, assigned_by)
              select x, target, i.issuer from unnest(i.event_ids) x returning id, event_id
          ) select coalesce(array_agg(id order by event_id), '{}') into assignments from created;
          if exists (select from public.event_staff a join public.events e on e.id = a.event_id
            where a.staff_user_id = target and e.organization_id = i.organization_id
              and a.revoked_at is null and not (a.id = any(assignments))) then
            raise sqlstate 'PZ003';
          end if;
          if i.head_revision is not null and not identity_private.user_in_org_population(i.organization_id, target) then
            raise sqlstate 'PZ004';
          end if;
          if not membership_private.google_target(target, addr) then
            raise insufficient_privilege using message = 'Verified Google session required';
          end if;
          ts := clock_timestamp();
          if ts >= i.expires_at then raise sqlstate 'PZ002'; end if;
        exception
          when unique_violation or sqlstate 'PZ003' then problem := 'conflict';
          when sqlstate 'PZ004' then problem := 'ineligible';
          when sqlstate 'PZ002' then problem := 'expired';
        end;
        if problem is null then
          perform membership_private.record_attempt(i.issuer, ts,
            case when i.head_revision is null then 'assign' else 'head_assign' end,
            null, i.organization_id, 'staff', 'assigned', false, membership_private.snapshot(m), null);
          update membership_private.staff_invitations set status = 'activated', email = null,
            resolved_by = target, resolved_at = ts, membership = membership_private.snapshot(m),
            assignment_ids = assignments where id = i.id;
          activated := activated + 1;
          continue;
        end if;
      end if;
    end if;
    ts := clock_timestamp();
    if ts >= i.expires_at or problem = 'expired' then
      update membership_private.staff_invitations set status = 'expired', email = null,
        resolved_at = expires_at where id = i.id;
      expired := expired + 1;
    else
      update membership_private.staff_invitations set status = 'failed', email = null,
        resolved_at = ts, failure = problem where id = i.id;
      failed := failed + 1;
    end if;
  end loop;
  return jsonb_build_object('status', 'ok', 'activated', activated, 'failed', failed, 'expired', expired,
    'more', exists (select from membership_private.staff_invitations where email = addr and status = 'pending'));
exception when lock_not_available or deadlock_detected then
  return jsonb_build_object('status', 'busy');
end;
$fn$;

commit;
