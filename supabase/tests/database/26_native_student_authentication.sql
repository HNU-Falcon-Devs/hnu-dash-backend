-- DASH-AUTH-IMPLEMENTATION-001 (Corrective Revision R3):
-- Covers R1 existing-account continuity & mandatory password rotation, R2 closed-alpha
-- onboarding compatibility, R3 student-only identity enforcement, R4 idempotent retry &
-- fencing, R5 5-key/14-key contract compatibility, R6 graduated/suspended retirement,
-- AUTH-R1-01 / AUTH-R1-02 derived organization-population boundaries, and
-- AUTH-R2-01 / AUTH-R2-02 candidate discovery, Head population config & former-member bounds.
begin;
select plan(110);

-- ---------------------------------------------------------------------------
-- Fixtures: Platform Admin, SYCOMP Org + Head, Staff, 2 newly provisioned
-- students (institutional_email = NULL), and 3 pre-migration legacy accounts
-- (1 ready linked profile, 1 missing student_id exception, 1 inactive student)
-- ---------------------------------------------------------------------------
insert into auth.users(id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at)
values
  ('b1000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'platform-admin@hnu.edu.ph', '$2a$10$legacyadminhash000000000000000000000000000000000000001', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'sycomp-head@hnu.edu.ph', '$2a$10$legacyheadhash0000000000000000000000000000000000000002', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'regular-staff@hnu.edu.ph', '$2a$10$legacystaffhash000000000000000000000000000000000000003', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000010', '00000000-0000-4000-8000-000000000000', 'authenticated', 'authenticated',
   '06912334@id.hnudash.invalid', '$2a$10$initialstudenthash000000000000000000000000000000000010', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000011', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   '06912335@id.hnudash.invalid', '$2a$10$initialstudenthash000000000000000000000000000000000011', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000020', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'legacy-linked@hnu.edu.ph', '$2a$10$legacylinkedhash00000000000000000000000000000000000020', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000021', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'legacy-exception@hnu.edu.ph', '$2a$10$legacyexcephash000000000000000000000000000000000000021', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000022', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'uninvited-alpha@hnu.edu.ph', '$2a$10$uninvitedhash00000000000000000000000000000000000000022', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000030', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   '06912399@id.hnudash.invalid', '$2a$10$foreignstudenthash000000000000000000000000000000000030', now(), now(), now());

insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values
  ('b2000000-0000-4000-8000-000000000010', 'b1000000-0000-4000-8000-000000000010', 'b1000000-0000-4000-8000-000000000010',
   '{"sub":"b1000000-0000-4000-8000-000000000010","email":"06912334@id.hnudash.invalid"}', 'email', now(), now()),
  ('b2000000-0000-4000-8000-000000000011', 'b1000000-0000-4000-8000-000000000011', 'b1000000-0000-4000-8000-000000000011',
   '{"sub":"b1000000-0000-4000-8000-000000000011","email":"06912335@id.hnudash.invalid"}', 'email', now(), now()),
  ('b2000000-0000-4000-8000-000000000020', 'g-sub-legacy-20', 'b1000000-0000-4000-8000-000000000020',
   '{"sub":"g-sub-legacy-20","email":"legacy-linked@hnu.edu.ph","email_verified":true}', 'google', now(), now());

insert into public.platform_admins(user_id) values ('b1000000-0000-4000-8000-000000000001');
insert into public.organizations(id, slug, name) values
  ('b3000000-0000-4000-8000-000000000001', 'sycomp-r1', 'SYCOMP Synthetic R1'),
  ('b3000000-0000-4000-8000-000000000002', 'unconfigured-org', 'Unconfigured Synthetic Org');
insert into offline_b1_private.a2_population(organization_id, program_code, year_level) values
  ('b3000000-0000-4000-8000-000000000001', 'BSCS', 2),
  ('b3000000-0000-4000-8000-000000000001', 'BSCS', 3),
  ('b3000000-0000-4000-8000-000000000001', 'BSCS', 4);
insert into public.organization_memberships(organization_id, user_id, role, granted_by) values
  ('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000002', 'leader', 'b1000000-0000-4000-8000-000000000001'),
  ('b3000000-0000-4000-8000-000000000002', 'b1000000-0000-4000-8000-000000000002', 'leader', 'b1000000-0000-4000-8000-000000000001'),
  ('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000003', 'staff', 'b1000000-0000-4000-8000-000000000001'),
  ('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000020', 'staff', 'b1000000-0000-4000-8000-000000000001');

insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email) values
  ('06912334', 'Elena Aguiman', 'BSCS', 3, true, null),
  ('06912335', 'Marco Reyes', 'BSCS', 2, true, null),
  ('06912340', 'Legacy Officer', 'BSCS', 4, true, 'legacy-linked@hnu.edu.ph'),
  ('06912341', 'Exception Student', 'BSIT', 3, true, null),
  ('06912342', 'Graduated Student', 'BSCS', 4, false, null),
  ('06912399', 'Nursing Outsider', 'BSN', 2, true, null);

insert into public.profiles(user_id, student_id) values
  ('b1000000-0000-4000-8000-000000000020', '06912340');

-- ---------------------------------------------------------------------------
-- 1. Privilege boundaries & student-only schema enforcement (R3)
-- ---------------------------------------------------------------------------
select ok(not has_table_privilege('authenticated', 'identity_private.account_security', 'SELECT'),
  'authenticated cannot read account_security directly');
select ok(not has_table_privilege('authenticated', 'identity_private.institutional_identities', 'SELECT'),
  'authenticated cannot read institutional_identities directly');
select ok(not has_table_privilege('authenticated', 'identity_private.account_lifecycle_audit', 'SELECT'),
  'authenticated cannot read account_lifecycle_audit directly');
select ok(not has_function_privilege('authenticated', 'public.service_resolve_login_email_v1(text)', 'EXECUTE'),
  'authenticated cannot execute service_resolve_login_email_v1');
select ok(not has_function_privilege('anon', 'public.service_resolve_login_email_v1(text)', 'EXECUTE'),
  'anon cannot execute service_resolve_login_email_v1');
select ok(not has_function_privilege('authenticated', 'public.service_register_provisioned_account_v1(uuid,text,text,uuid,uuid)', 'EXECUTE'),
  'authenticated cannot execute service_register_provisioned_account_v1');
select ok(not has_function_privilege('authenticated', 'public.service_transition_existing_account_v1(uuid,text,uuid)', 'EXECUTE'),
  'authenticated cannot execute service_transition_existing_account_v1');
select ok(not has_function_privilege('authenticated', 'public.service_list_legacy_account_exceptions_v1(uuid,integer,integer)', 'EXECUTE'),
  'authenticated cannot execute service_list_legacy_account_exceptions_v1');
select ok(not has_function_privilege('authenticated', 'public.service_initiate_assisted_recovery_v1(uuid,uuid,uuid)', 'EXECUTE'),
  'authenticated cannot execute service_initiate_assisted_recovery_v1');

-- Student-only CHECK constraint blocks non-student account_kind
select throws_ok(
  $q$insert into identity_private.account_security(user_id, account_kind, login_identifier, display_name, initial_pw_hash_digest)
     values ('b1000000-0000-4000-8000-000000000003', 'non_student_officer', 'adviser-1', 'Adviser', repeat('a', 64))$q$,
  '23514', null, 'R3: account_security CHECK constraint rejects non_student_officer');

-- ---------------------------------------------------------------------------
-- 2. Provisioning authorization & student-only registration (R3)
-- ---------------------------------------------------------------------------
set local role service_role;
select ok(public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000001', null),
  'Platform Admin authorized for global provisioning');
select ok(public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000002', 'b3000000-0000-4000-8000-000000000001'),
  'Organization Head authorized for scoped organization provisioning');
select ok(not public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000002', null),
  'Organization Head denied global provisioning without organization scope');
select ok(not public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000003', 'b3000000-0000-4000-8000-000000000001'),
  'Staff denied account provisioning');

select throws_ok(
  $q$select public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000010','06912334','06912334',
    'b1000000-0000-4000-8000-000000000003','b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'Unauthorized Staff actor rejected during provisioning');

select throws_ok(
  $q$select public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000010','06912342','06912342',
    'b1000000-0000-4000-8000-000000000001',null)$q$,
  '22023', null, 'R3/R6: Inactive/graduated student cannot be provisioned');

select is(
  public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000010', '06912334', '06912334',
    'b1000000-0000-4000-8000-000000000002', 'b3000000-0000-4000-8000-000000000001')->>'display_name',
  'Elena Aguiman',
  'Student provisioning enforces authoritative masterlist full_name as display_name');

select is(
  public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000011', '06912335', '06912335',
    'b1000000-0000-4000-8000-000000000001', null)->>'registered',
  'true',
  'Platform Admin registers second student account');

select is(
  public.service_resolve_login_email_v1(' 06912334 ')->>'auth_email',
  '06912334@id.hnudash.invalid',
  'Student ID resolves to initial synthetic auth email');
select is(
  public.service_resolve_login_email_v1('unknown-student'),
  null::jsonb,
  'Unknown identifier resolves to NULL');
reset role;

-- ---------------------------------------------------------------------------
-- 3. R2 Closed-alpha onboarding compatibility (5-step sequence with alpha_owner set)
-- ---------------------------------------------------------------------------
update identity_private.admission set alpha_owner = 'b1000000-0000-4000-8000-000000000001';

-- Unprovisioned uninvited legacy caller MUST remain denied under closed alpha
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000022', true);
select throws_ok('select public.check_alpha_request()', '42501', 'Account not eligible',
  'R2: Unprovisioned uninvited account remains blocked by closed-alpha check_alpha_request');

-- Newly provisioned student passes check_alpha_request for onboarding while blocked from operations
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select lives_ok('select public.check_alpha_request()',
  'R2: Provisioned student can reach onboarding RPCs under active closed alpha');
select ok(not public.hnu_verified_user(),
  'R2: Newly provisioned student still blocked from operational access before onboarding');
select is(public.my_dash_account_v1()->>'onboarding_step', 'change_password',
  'R5: my_dash_account_v1 reports change_password step first');
select is(public.my_dash_account_v1()->>'hnu_google_required', 'true',
  'R3: HNU Google linking always required for student accounts');
select is(public.onboard_student_identity()->>'status', 'not_linked',
  'Provisioned student cannot self-claim via legacy onboard_student_identity');

-- Bypass attempts fail closed
select throws_ok('select public.confirm_password_rotated_v1()', '42501', null,
  'confirm_password_rotated_v1 fails when encrypted_password unchanged');
select throws_ok('select public.sync_hnu_identity_link()', '42501', null,
  'sync_hnu_identity_link blocked until password replaced');

-- Step 3: Password rotation
reset role;
update auth.users
   set encrypted_password = '$2a$10$rotatedstudenthash000000000000000000000000000000000010'
 where id = 'b1000000-0000-4000-8000-000000000010';

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(public.confirm_password_rotated_v1()->>'requires_hnu_google_link', 'true',
  'Password rotation succeeds and signals mandatory HNU Google link remains');
select is(public.confirm_password_rotated_v1()->>'replayed', 'true',
  'R4: Retrying confirm_password_rotated_v1 after completion is idempotent');
select lives_ok('select public.check_alpha_request()',
  'R2: Student awaiting Google link remains eligible for onboarding under closed alpha');
select ok(not public.hnu_verified_user(),
  'R2/R3: Student STILL blocked from operational access after password rotation without HNU Google link');
select is(public.my_dash_account_v1()->>'onboarding_step', 'link_hnu_google',
  'R5: my_dash_account_v1 advances cleanly to link_hnu_google');

-- Step 4a: Non-HNU Google rejected
reset role;
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values ('b2000000-0000-4000-8000-000000000090', 'g-sub-personal', 'b1000000-0000-4000-8000-000000000010',
  '{"sub":"g-sub-personal","email":"elena@gmail.com","email_verified":true}', 'google', now(), now());
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(public.sync_hnu_identity_link()->>'status', 'non_hnu_google',
  'Non-HNU Google identity rejected');
select ok(not public.hnu_verified_user(), 'Non-HNU Google does not unlock operational access');

-- Step 4b: Verified @hnu.edu.ph Google link completes onboarding under closed alpha (Step 5)
reset role;
delete from auth.identities where id = 'b2000000-0000-4000-8000-000000000090';
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values ('b2000000-0000-4000-8000-000000000091', 'g-sub-elena-hnu', 'b1000000-0000-4000-8000-000000000010',
  '{"sub":"g-sub-elena-hnu","email":"elena.aguiman@hnu.edu.ph","email_verified":true}', 'google', now(), now());
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(public.sync_hnu_identity_link()->>'onboarding_complete', 'true',
  'R2: Verified @hnu.edu.ph Google link completes onboarding under closed alpha');
select is(public.sync_hnu_identity_link()->>'status', 'linked',
  'R4: Retrying sync_hnu_identity_link is idempotent');
select ok(public.hnu_verified_user(),
  'R2: Operational access unlocked once BOTH password rotation and verified HNU Google link complete');
select lives_ok('select public.check_alpha_request()',
  'R2: Completed student passes check_alpha_request');
select is(public.my_dash_account_v1()->>'onboarding_step', 'complete',
  'R5: my_dash_account_v1 reports onboarding_step = complete');
select is(public.my_account_identity()->'student'->>'student_id', '06912334',
  'R5: my_account_identity resolves student without students.institutional_email');
select is(public.my_account_identity()->>'verified_email', 'elena.aguiman@hnu.edu.ph',
  'R5: my_account_identity projects non-null @hnu.edu.ph verified_email preserving 5-key contract');

reset role;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(offline_b1_private.a4_current_student(), '06912334',
  'a4_current_student resolves managed student without students.institutional_email');
select is(offline_b1_private.a42_identity('b1000000-0000-4000-8000-000000000010'), '06912334',
  'a42_identity resolves managed student without students.institutional_email');
select is(offline_b1_private.a42_lock_identity('b1000000-0000-4000-8000-000000000010'), '06912334',
  'a42_lock_identity locks and resolves managed student without students.institutional_email');

-- Reset closed-alpha to open institutional mode for remaining tests
update identity_private.admission set alpha_owner = null;

-- Duplicate @hnu.edu.ph Google identity claim rejected
update auth.users
   set encrypted_password = '$2a$10$rotatedstudenthash000000000000000000000000000000000011'
 where id = 'b1000000-0000-4000-8000-000000000011';
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000011', true);
select is(public.confirm_password_rotated_v1()->>'rotated', 'true', 'Second student rotates password');
reset role;
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values ('b2000000-0000-4000-8000-000000000092', 'g-sub-dup', 'b1000000-0000-4000-8000-000000000011',
  '{"sub":"g-sub-dup","email":"elena.aguiman@hnu.edu.ph","email_verified":true}', 'google', now(), now());
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000011', true);
select is(public.sync_hnu_identity_link()->>'status', 'conflict',
  'Duplicate @hnu.edu.ph Google claim rejected as conflict');
reset role;
delete from auth.identities where id = 'b2000000-0000-4000-8000-000000000092';

-- ---------------------------------------------------------------------------
-- 4. R1 Existing Account Continuity & Exception Process
-- ---------------------------------------------------------------------------
set local role service_role;
select ok(
  exists (
    select 1 from jsonb_array_elements(
      public.service_list_legacy_account_exceptions_v1('b1000000-0000-4000-8000-000000000001')->'items'
    ) x where x->>'user_id' = 'b1000000-0000-4000-8000-000000000020' and x->>'classification' = 'ready_linked_profile'
  ),
  'R1: Legacy account with active profile classified as ready_linked_profile');

select ok(
  exists (
    select 1 from jsonb_array_elements(
      public.service_list_legacy_account_exceptions_v1('b1000000-0000-4000-8000-000000000001')->'items'
    ) x where x->>'user_id' = 'b1000000-0000-4000-8000-000000000021' and x->>'classification' = 'missing_student_id'
  ),
  'R1: Legacy account without profiles.student_id classified as missing_student_id exception');

-- Non-Platform-Admin cannot transition existing accounts
select throws_ok(
  $q$select public.service_transition_existing_account_v1(
    'b1000000-0000-4000-8000-000000000020','06912340','b1000000-0000-4000-8000-000000000002')$q$,
  '42501', null, 'R1: Org Head denied existing-account transition');

-- Conflicting student_id rejected (never rebinds/merges existing profile)
select throws_ok(
  $q$select public.service_transition_existing_account_v1(
    'b1000000-0000-4000-8000-000000000020','06912341','b1000000-0000-4000-8000-000000000001')$q$,
  '23505', null, 'R1: Refuses to rebind legacy profile to a different student_id');

-- Transition ready legacy officer: preserves exact UUID, org membership, and Google HNU identity,
-- and ALWAYS enforces mandatory password replacement (Owner Account Lifecycle Decision).
select is(
  public.service_transition_existing_account_v1(
    'b1000000-0000-4000-8000-000000000020', '06912340', 'b1000000-0000-4000-8000-000000000001')->>'hnu_google_preserved',
  'true',
  'R1: Transition preserves existing verified HNU Google identity without forcing re-link');

select is(
  public.service_resolve_login_email_v1('06912340')->>'user_id',
  'b1000000-0000-4000-8000-000000000020',
  'R1: Transitioned legacy account resolves Student ID to exact preserved Auth UUID');

-- Explicit safe exception path binds missing student_id onto exact existing UUID
select is(
  public.service_transition_existing_account_v1(
    'b1000000-0000-4000-8000-000000000021', '06912341', 'b1000000-0000-4000-8000-000000000001')->>'exception_profile_bound',
  'true',
  'R1: Explicit Platform Admin exception binds missing student_id onto existing UUID');
reset role;

-- Verify mandatory password replacement before operational access, then preserved org membership
insert into auth.sessions(id, user_id, created_at, updated_at)
  values ('b4000000-0000-4000-8000-000000000020', 'b1000000-0000-4000-8000-000000000020',
          clock_timestamp() + interval '1 second', clock_timestamp() + interval '1 second');

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000020', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000020',
    'session_id', 'b4000000-0000-4000-8000-000000000020',
    'iat', extract(epoch from (clock_timestamp() + interval '1 second'))::bigint
  )::text, true);
select is(public.my_dash_account_v1()->>'must_change_password', 'true',
  'R3 lifecycle: Transitioned existing account requires mandatory password replacement');
select ok(not public.hnu_verified_user(),
  'R3 lifecycle: Transitioned existing account blocked until password replaced');
reset role;

update auth.users
   set encrypted_password = '$2a$10$legacyrotatedhash0000000000000000000000000000000000020'
 where id = 'b1000000-0000-4000-8000-000000000020';

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000020', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000020',
    'session_id', 'b4000000-0000-4000-8000-000000000020',
    'iat', extract(epoch from (clock_timestamp() + interval '1 second'))::bigint
  )::text, true);
select is(public.confirm_password_rotated_v1()->>'requires_hnu_google_link', 'false',
  'R3 lifecycle: Password rotation immediately completes onboarding when HNU Google was preserved');
select ok(public.hnu_verified_user(), 'R1: Transitioned legacy officer retains operational verification after rotation');
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'), 1,
  'R1: Transitioned legacy officer retains exact organization membership');
reset role;

-- ---------------------------------------------------------------------------
-- 5. R4 Recovery & Session Fencing (self-service + assisted recovery)
-- ---------------------------------------------------------------------------
insert into auth.sessions(id, user_id, created_at, updated_at) values
  ('b4000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000010', now() - interval '10 minutes', now() - interval '10 minutes'),
  ('b4000000-0000-4000-8000-000000000002', 'b1000000-0000-4000-8000-000000000010', now(), now());

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select is((public.fence_sessions_after_recovery_v1()->>'revoked_other_sessions')::int, 1,
  'Self-service recovery fencing revokes prior active sessions');
select ok(public.hnu_verified_user(), 'Current recovery session remains valid');

select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000001',
    'iat', extract(epoch from (now() - interval '10 minutes'))::bigint
  )::text, true);
select ok(not public.hnu_verified_user(), 'Prior session JWT fenced out after recovery');

-- Admin-assisted recovery revokes ALL sessions and re-arms must_change_password
reset role;
insert into auth.sessions(id, user_id, created_at, updated_at) values
  ('b4000000-0000-4000-8000-000000000003', 'b1000000-0000-4000-8000-000000000020', now() - interval '5 minutes', now() - interval '5 minutes');
update auth.users
   set encrypted_password = '$2a$10$csprngtemphash0000000000000000000000000000000000000020'
 where id = 'b1000000-0000-4000-8000-000000000020';

set local role service_role;
select is(
  (public.service_initiate_assisted_recovery_v1(
    'b1000000-0000-4000-8000-000000000020',
    'b1000000-0000-4000-8000-000000000001',
    'b3000000-0000-4000-8000-000000000001')->>'revoked_sessions')::int,
  2,
  'Assisted recovery revokes all active sessions and re-arms must_change_password');
reset role;

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000020', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000020',
    'session_id', 'b4000000-0000-4000-8000-000000000003',
    'iat', extract(epoch from (now() - interval '5 minutes'))::bigint
  )::text, true);
select ok(not public.hnu_verified_user(), 'Assisted recovery blocks operational access until re-rotated');

-- ---------------------------------------------------------------------------
-- 6. R6 Non-destructive Retirement (graduated/suspended) & Safe Unlink Re-Gating
-- ---------------------------------------------------------------------------
reset role;
update public.students set active = false where student_id = '06912334';
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select ok(not public.hnu_verified_user(), 'R6: Graduated/inactive student loses operational access without data deletion');

reset role;
update public.students set active = true where student_id = '06912334';
update identity_private.account_security set suspended_at = now() where user_id = 'b1000000-0000-4000-8000-000000000010';
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select ok(not public.hnu_verified_user(), 'R6: Suspended student blocked from operational access');

reset role;
update identity_private.account_security set suspended_at = null where user_id = 'b1000000-0000-4000-8000-000000000010';
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select is(public.can_unlink_hnu_identity()->>'allowed', 'true', 'Student with password method may unlink Google');
select is(public.can_unlink_hnu_identity()->>'fallback_email', '06912334@id.hnudash.invalid',
  'Unlink returns deterministic synthetic fallback email');

reset role;
delete from auth.identities where id = 'b2000000-0000-4000-8000-000000000091';
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select is(public.finalize_hnu_unlink()->>'onboarding_complete', 'false',
  'Finalizing student unlink marks onboarding incomplete until re-linked');
select ok(not public.hnu_verified_user(), 'Unlinked student is re-gated out of operational access');

-- ---------------------------------------------------------------------------
-- 7. AUTH-R1-01 & AUTH-R1-02: Derived Organization Population Boundaries
--    (Provisioning, Assisted Recovery, Head Staff Appointment & Invitations,
--     Platform Admin Preservation, Non-Staff Membership, Separate Event Assignment)
-- ---------------------------------------------------------------------------
reset role;

-- AUTH-R1-01: Org Head CANNOT provision a student outside their configured org population
set local role service_role;
select throws_ok(
  $q$select public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000030','06912399','06912399',
    'b1000000-0000-4000-8000-000000000002','b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'AUTH-R1-01: Org Head denied provisioning student outside org population');

-- Org Head CANNOT provision in an organization with unconfigured population (fail-closed)
select throws_ok(
  $q$select public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000030','06912399','06912399',
    'b1000000-0000-4000-8000-000000000002','b3000000-0000-4000-8000-000000000002')$q$,
  '42501', null, 'AUTH-R1-01: Org Head denied provisioning when org population is unconfigured');

-- Platform Admin retains global provisioning authority across any active masterlist student
select is(
  public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000030', '06912399', '06912399',
    'b1000000-0000-4000-8000-000000000001', null)->>'registered',
  'true',
  'AUTH-R1-01: Platform Admin retains global student provisioning authority');
reset role;

-- Complete onboarding for BOTH Marco (06912335, in SYCOMP BSCS-2) and Nursing Outsider (06912399, BSN-2)
update auth.users
   set encrypted_password = '$2a$10$rotatedforeignhash000000000000000000000000000000000030',
       email = 'nursing.outsider@hnu.edu.ph'
 where id = 'b1000000-0000-4000-8000-000000000030';
update auth.users set email = 'marco.reyes@hnu.edu.ph'
 where id = 'b1000000-0000-4000-8000-000000000011';
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at) values
  ('b2000000-0000-4000-8000-000000000095', 'g-sub-marco-hnu', 'b1000000-0000-4000-8000-000000000011',
   '{"sub":"g-sub-marco-hnu","email":"marco.reyes@hnu.edu.ph","email_verified":true}', 'google', now(), now()),
  ('b2000000-0000-4000-8000-000000000096', 'g-sub-nursing-hnu', 'b1000000-0000-4000-8000-000000000030',
   '{"sub":"g-sub-nursing-hnu","email":"nursing.outsider@hnu.edu.ph","email_verified":true}', 'google', now(), now());
insert into auth.sessions(id, user_id, created_at, updated_at) values
  ('b4000000-0000-4000-8000-000000000096', 'b1000000-0000-4000-8000-000000000030', now(), now());
insert into auth.mfa_amr_claims(id, session_id, authentication_method, created_at, updated_at) values
  (gen_random_uuid(), 'b4000000-0000-4000-8000-000000000096', 'oauth', now(), now());

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000011', true);
select is(public.sync_hnu_identity_link()->>'onboarding_complete', 'true', 'Marco completes onboarding');
-- Membership alone grants ZERO Staff privileges!
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'), 0,
  'AUTH-R1-02: Derived org population membership alone grants zero Staff roles');
select is((public.list_assigned_events_v2()->>'total')::int, 0,
  'AUTH-R1-02: Derived org member without Staff role has zero assigned events');

select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000030', true);
select is(public.confirm_password_rotated_v1()->>'rotated', 'true', 'Nursing student rotates password');
select is(public.sync_hnu_identity_link()->>'onboarding_complete', 'true', 'Nursing student completes onboarding');
reset role;

-- AUTH-R1-01: Org Head assisted recovery denied for student outside org population
update auth.users
   set encrypted_password = '$2a$10$csprngforeignhash000000000000000000000000000000000030'
 where id = 'b1000000-0000-4000-8000-000000000030';
set local role service_role;
select throws_ok(
  $q$select public.service_initiate_assisted_recovery_v1(
    'b1000000-0000-4000-8000-000000000030',
    'b1000000-0000-4000-8000-000000000002',
    'b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'AUTH-R1-01: Org Head denied assisted recovery for student outside org population');
reset role;

-- AUTH-R1-02: Head Staff appointment exclusively from own org population
insert into membership_private.signing_keys(audience, secret, signing)
  values ('synthetic-r2', extensions.gen_random_bytes(32), true);
insert into offline_b1_private.entry_enabled_organizations(organization_id)
  values ('b3000000-0000-4000-8000-000000000001');
insert into public.events(id, organization_id, title, starts_at, ends_at, state, policy_version, created_by)
  values ('b5000000-0000-4000-8000-000000000001', 'b3000000-0000-4000-8000-000000000001',
          'Synthetic R2 Event', now() + interval '1 day', now() + interval '2 days', 'DRAFT', 2,
          'b1000000-0000-4000-8000-000000000002');
insert into offline_b1_private.event_creation_receipts(event_id, creator_id, organization_id, request_id, original_payload, created_at)
  values ('b5000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000002',
          'b3000000-0000-4000-8000-000000000001', 'b5000000-0000-4000-8000-000000000099', '{}'::jsonb, now());

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);

-- Head trying to appoint Nursing Outsider (BSN-2, outside SYCOMP BSCS 2-4) -> account_unavailable
do $r2$ begin
  perform set_config('r2.out_intent',
    public.prepare_head_staff_assignment('b3000000-0000-4000-8000-000000000001', 'nursing.outsider@hnu.edu.ph')::text, true);
end $r2$;
select is(
  public.assign_head_staff(
    'b3000000-0000-4000-8000-000000000001', 'nursing.outsider@hnu.edu.ph',
    (current_setting('r2.out_intent')::jsonb->>'request_id')::uuid,
    current_setting('r2.out_intent')::jsonb->>'intent_token')->>'status',
  'account_unavailable',
  'AUTH-R1-02: Org Head cannot appoint Staff from outside own org population');

-- Head appointing Marco (BSCS-2, inside SYCOMP population) -> assigned!
do $r2$ begin
  perform set_config('r2.in_intent',
    public.prepare_head_staff_assignment('b3000000-0000-4000-8000-000000000001', 'marco.reyes@hnu.edu.ph')::text, true);
end $r2$;
select is(
  public.assign_head_staff(
    'b3000000-0000-4000-8000-000000000001', 'marco.reyes@hnu.edu.ph',
    (current_setting('r2.in_intent')::jsonb->>'request_id')::uuid,
    current_setting('r2.in_intent')::jsonb->>'intent_token')->>'status',
  'assigned',
  'AUTH-R1-02: Org Head appoints Staff from own org population');

-- Separate event-specific Staff assignment preserved: Marco is Staff but has 0 assigned events until assigned
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000011', true);
select is((public.list_assigned_events_v2()->>'total')::int, 0,
  'AUTH-R1-02: Org Staff role alone grants zero event access until separate event assignment');

select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select is(
  public.assign_event_staff_v2('b5000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000011')->>'staff_user_id',
  'b1000000-0000-4000-8000-000000000011',
  'AUTH-R1-02: Separate event-specific Staff assignment succeeds for appointed org member');

-- Head invitation for unconfigured org denied; Head invitation for out-of-population student fails activation
select is(
  public.issue_staff_invitation(
    'b3000000-0000-4000-8000-000000000002', 'b6000000-0000-4000-8000-000000000001',
    'nursing.outsider@hnu.edu.ph', '{}'::uuid[])->>'status',
  'invalid_input',
  'AUTH-R1-02: Org Head cannot issue invitation when org population is unconfigured');

select is(
  public.issue_staff_invitation(
    'b3000000-0000-4000-8000-000000000001', 'b6000000-0000-4000-8000-000000000002',
    'nursing.outsider@hnu.edu.ph', '{}'::uuid[])->>'status',
  'pending',
  'AUTH-R1-02: Head invitation issuance remains non-enumerating');

select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000030', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000030',
    'session_id', 'b4000000-0000-4000-8000-000000000096',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select is((public.activate_staff_invitations()->>'failed')::int, 1,
  'AUTH-R1-02: Head invitation activation fails closed for student outside org population');

-- Deactivation still works if member leaves org population, while Head reactivation is blocked
reset role;
delete from offline_b1_private.a2_population
 where organization_id = 'b3000000-0000-4000-8000-000000000001'
   and program_code = 'BSCS' and year_level = 2;
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select is(
  public.update_head_staff('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000011', false, 1)->>'status',
  'updated',
  'AUTH-R1-02: Org Head can still revoke Staff after student leaves org population');
select is(
  public.update_head_staff('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000011', true, 2)->>'status',
  'account_unavailable',
  'AUTH-R1-02: Org Head cannot reactivate Staff who is no longer in org population');

-- ---------------------------------------------------------------------------
-- 8. AUTH-R2-01 & AUTH-R2-02: Staff Appointment Candidate Discovery,
--    Head Population Configuration, and Former-Member Officer Loss & Recovery Bounds
-- ---------------------------------------------------------------------------
reset role;
-- Restore BSCS/2 in sycomp-r1, re-link Elena (06912334, BSCS/3), and bind Head 00000002 to student BSCS/4
insert into offline_b1_private.a2_population(organization_id, program_code, year_level)
  values ('b3000000-0000-4000-8000-000000000001', 'BSCS', 2) on conflict do nothing;
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
  values ('b2000000-0000-4000-8000-000000000097', 'g-sub-elena-r3', 'b1000000-0000-4000-8000-000000000010',
          '{"sub":"g-sub-elena-r3","email":"elena.aguiman@hnu.edu.ph","email_verified":true}', 'google', now(), now());
insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email)
  values ('06912350', 'SYCOMP Head Student', 'BSCS', 4, true, 'sycomp-head@hnu.edu.ph');
insert into public.profiles(user_id, student_id)
  values ('b1000000-0000-4000-8000-000000000002', '06912350');

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select is(public.sync_hnu_identity_link()->>'onboarding_complete', 'true', 'R3 setup: Elena re-linked for candidate tests');

-- AUTH-R2-01: Platform Admin and respective Head list ONLY own org population candidates
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000001', true);
select is(
  (public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000001')->>'total')::int,
  2,
  'AUTH-R2-01: Candidate selector returns exclusively own org verified active non-officer members (Elena + inactive Marco)');
select is(
  public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000001')->'items'->1->>'inactive_staff_revision',
  '2',
  'AUTH-R2-01: Candidate selector exposes inactive_staff_revision for safe reactivation');

select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select is(
  (public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000001', 'Elena')->>'total')::int,
  1,
  'AUTH-R2-01: Respective Head searches own org Staff appointment candidates');
select is(
  public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000001', 'Elena')->'items'->0->>'verified_email',
  'elena.aguiman@hnu.edu.ph',
  'AUTH-R2-01: Candidate item provides verified_email for existing signed-intent Staff appointment');
select is(
  (public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000002')->>'total')::int,
  0,
  'AUTH-R2-01: Unconfigured organization returns zero candidates');

select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000003', true);
select throws_ok(
  $q$select public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'AUTH-R2-01: Staff denied Staff appointment candidate listing');
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000030', true);
select throws_ok(
  $q$select public.list_staff_appointment_candidates_v1('b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'AUTH-R2-01: Outsider denied Staff appointment candidate listing');

-- Respective Head AND Platform Admin may configure organization populations
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select is(
  public.set_organization_population_v2('b3000000-0000-4000-8000-000000000002',
    '[{"program_code":"BSCS","year_level":4}]'::jsonb)->'pairs',
  '[{"program_code":"BSCS","year_level":4}]'::jsonb,
  'R3: Respective Organization Head may configure own organization population');
select throws_ok(
  $q$select public.set_organization_population_v2('b3000000-0000-4000-8000-000000000001',
    '[{"program_code":"BSN","year_level":2}]'::jsonb)$q$,
  '42501', null, 'R3: Non-admin Head cannot drop own student cohort from non-empty population');
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000003', true);
select throws_ok(
  $q$select public.set_organization_population_v2('b3000000-0000-4000-8000-000000000001',
    '[{"program_code":"BSCS","year_level":3}]'::jsonb)$q$,
  '42501', null, 'R3: Staff denied organization population configuration');
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000001', true);
select is(
  public.set_organization_population_v2('b3000000-0000-4000-8000-000000000002',
    '[{"program_code":"BSN","year_level":2}]'::jsonb)->'pairs',
  '[{"program_code":"BSN","year_level":2}]'::jsonb,
  'R3: Platform Admin retains unrestricted organization population authority');

-- AUTH-R2-02: Student leaving org loses officer eligibility & former-org assisted recovery while preserving account & history
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
do $r3$ begin
  perform set_config('r3.elena_intent',
    public.prepare_head_staff_assignment('b3000000-0000-4000-8000-000000000001', 'elena.aguiman@hnu.edu.ph')::text, true);
end $r3$;
select is(
  public.assign_head_staff(
    'b3000000-0000-4000-8000-000000000001', 'elena.aguiman@hnu.edu.ph',
    (current_setting('r3.elena_intent')::jsonb->>'request_id')::uuid,
    current_setting('r3.elena_intent')::jsonb->>'intent_token')->>'status',
  'assigned',
  'R3 setup: Elena appointed Staff in SYCOMP from candidate list');
select lives_ok(
  $q$select public.assign_event_staff_v2('b5000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000010')$q$,
  'R3 setup: Elena assigned to SYCOMP event');
reset role;

-- Seed historical frozen roster & attendance record for Elena before semester roster update
insert into public.events(id, organization_id, title, starts_at, ends_at, state, policy_version, created_by)
  values ('b5000000-0000-4000-8000-000000000002', 'b3000000-0000-4000-8000-000000000001',
          'Historical Finalized Event', now() - interval '2 days', now() - interval '1 day', 'DRAFT', 1,
          'b1000000-0000-4000-8000-000000000002');
insert into public.event_roster(event_id, student_id, student_name, program_code, year_level, frozen_at)
  values ('b5000000-0000-4000-8000-000000000002', '06912334', 'Elena Aguiman', 'BSCS', 3, now());
insert into public.attendance_records(event_id, student_id, status, required_checkpoint_count, accepted_checkpoint_count)
  values ('b5000000-0000-4000-8000-000000000002', '06912334', 'PRESENT', 1, 1);

-- Semester roster update: Elena shifts out of BSCS into BSN (leaves SYCOMP population)
update public.students set program_code = 'BSN', year_level = 3 where student_id = '06912334';

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000002',
    'iat', extract(epoch from now())::bigint
  )::text, true);
select ok(public.hnu_verified_user(),
  'AUTH-R2-02: Student leaving organization retains eligible DASH account');
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'), 0,
  'AUTH-R2-02: Student leaving organization immediately loses officer role in my_account_identity');
select is(jsonb_array_length(public.my_dash_account_v1()->'organization_roles'), 0,
  'AUTH-R2-02: Student leaving organization immediately loses officer role in my_dash_account_v1');
select is((public.list_assigned_events_v2()->>'total')::int, 0,
  'AUTH-R2-02: Former member immediately loses event scanning access in former organization');
reset role;

-- Former member is strictly outside former organization's assisted-recovery scope even while stale Staff row is active
update auth.users
   set encrypted_password = '$2a$10$csprngformerhash00000000000000000000000000000000000010'
 where id = 'b1000000-0000-4000-8000-000000000010';
set local role service_role;
select throws_ok(
  $q$select public.service_initiate_assisted_recovery_v1(
    'b1000000-0000-4000-8000-000000000010',
    'b1000000-0000-4000-8000-000000000002',
    'b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'AUTH-R2-02: Former member strictly outside former org assisted-recovery scope');
select is(
  public.service_initiate_assisted_recovery_v1(
    'b1000000-0000-4000-8000-000000000010',
    'b1000000-0000-4000-8000-000000000001',
    null)->>'must_change_password',
  'true',
  'AUTH-R2-02: Platform Admin retains global assisted-recovery authority');
reset role;

-- Respective Head can still explicitly revoke former member's Staff status; historical attendance/roster preserved
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select is(
  public.update_head_staff('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000010', false, 1)->>'status',
  'updated',
  'AUTH-R2-02: Respective Head can explicitly revoke former member Staff status');
reset role;

select ok(
  exists (select 1 from public.event_staff where event_id = 'b5000000-0000-4000-8000-000000000001' and staff_user_id = 'b1000000-0000-4000-8000-000000000010')
  and exists (select 1 from public.event_roster where event_id = 'b5000000-0000-4000-8000-000000000002' and student_id = '06912334')
  and exists (select 1 from public.attendance_records where event_id = 'b5000000-0000-4000-8000-000000000002' and student_id = '06912334'),
  'AUTH-R2-02: Historical event_staff, frozen event_roster, and attendance_records preserved after leaving org');

select * from finish();
rollback;
