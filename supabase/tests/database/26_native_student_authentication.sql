-- DASH-AUTH-IMPLEMENTATION-001: Native Supabase Student Authentication & Onboarding Contracts
-- Exercises provisioning authorization, mandatory password rotation + HNU Google linking for students,
-- non-student officer access without institutional email, legacy institutional-email decoupling
-- across operational/attendance RPCs, session fencing after recovery, and privilege boundaries.
begin;
select plan(54);

-- ---------------------------------------------------------------------------
-- Fixtures: Platform Admin, SYCOMP Org + Head, Unauthorized Staff, 2 Students
-- (students have institutional_email = NULL to prove zero directory dependency)
-- ---------------------------------------------------------------------------
insert into auth.users(id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at)
values
  ('b1000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'platform-admin@hnu.edu.ph', '$2a$10$legacyadminhash000000000000000000000000000000000000001', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'sycomp-head@hnu.edu.ph', '$2a$10$legacyheadhash0000000000000000000000000000000000000002', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'regular-staff@hnu.edu.ph', '$2a$10$legacystaffhash000000000000000000000000000000000000003', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000010', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   '06912334@id.hnudash.invalid', '$2a$10$initialstudenthash000000000000000000000000000000000010', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000011', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   '06912335@id.hnudash.invalid', '$2a$10$initialstudenthash000000000000000000000000000000000011', now(), now(), now()),
  ('b1000000-0000-4000-8000-000000000012', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'officer-adviser@id.hnudash.invalid', '$2a$10$initialofficerhash000000000000000000000000000000000012', now(), now(), now());

insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values
  ('b2000000-0000-4000-8000-000000000010', 'b1000000-0000-4000-8000-000000000010', 'b1000000-0000-4000-8000-000000000010',
   '{"sub":"b1000000-0000-4000-8000-000000000010","email":"06912334@id.hnudash.invalid"}', 'email', now(), now()),
  ('b2000000-0000-4000-8000-000000000011', 'b1000000-0000-4000-8000-000000000011', 'b1000000-0000-4000-8000-000000000011',
   '{"sub":"b1000000-0000-4000-8000-000000000011","email":"06912335@id.hnudash.invalid"}', 'email', now(), now()),
  ('b2000000-0000-4000-8000-000000000012', 'b1000000-0000-4000-8000-000000000012', 'b1000000-0000-4000-8000-000000000012',
   '{"sub":"b1000000-0000-4000-8000-000000000012","email":"officer-adviser@id.hnudash.invalid"}', 'email', now(), now());

insert into public.platform_admins(user_id) values ('b1000000-0000-4000-8000-000000000001');
insert into public.organizations(id, slug, name) values
  ('b3000000-0000-4000-8000-000000000001', 'sycomp-poc', 'SYCOMP Synthetic');
insert into public.organization_memberships(organization_id, user_id, role, granted_by) values
  ('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000002', 'leader', 'b1000000-0000-4000-8000-000000000001'),
  ('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000003', 'staff', 'b1000000-0000-4000-8000-000000000001');
insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email) values
  ('06912334', 'Elena Aguiman', 'BSCS', 3, true, null),
  ('06912335', 'Marco Reyes', 'BSCS', 2, true, null);

-- ---------------------------------------------------------------------------
-- 1. Privilege boundaries: private tables and service-only RPCs locked down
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
select ok(not has_function_privilege('authenticated', 'public.service_register_provisioned_account_v1(uuid,text,text,text,text,uuid,uuid)', 'EXECUTE'),
  'authenticated cannot execute service_register_provisioned_account_v1');
select ok(not has_function_privilege('authenticated', 'public.service_initiate_assisted_recovery_v1(uuid,uuid,uuid)', 'EXECUTE'),
  'authenticated cannot execute service_initiate_assisted_recovery_v1');

-- ---------------------------------------------------------------------------
-- 2. Provisioning authorization & registration (Platform Admin + scoped Org Head)
-- ---------------------------------------------------------------------------
set local role service_role;
select ok(public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000001', null),
  'Platform Admin authorized for global provisioning');
select ok(public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000002', 'b3000000-0000-4000-8000-000000000001'),
  'Organization Head authorized for scoped organization provisioning');
select ok(not public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000002', null),
  'Organization Head denied platform-wide provisioning without organization scope');
select ok(not public.can_authorize_account_provisioning_v1('b1000000-0000-4000-8000-000000000003', 'b3000000-0000-4000-8000-000000000001'),
  'Staff denied account provisioning');

select throws_ok(
  $q$select public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000010','student','06912334','Elena Aguiman','06912334',
    'b1000000-0000-4000-8000-000000000003','b3000000-0000-4000-8000-000000000001')$q$,
  '42501', null, 'Unauthorized actor rejected during provisioning registration');

select is(
  public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000010', 'student', '06912334', 'Ignored Override', '06912334',
    'b1000000-0000-4000-8000-000000000002', 'b3000000-0000-4000-8000-000000000001')->>'display_name',
  'Elena Aguiman',
  'Student provisioning enforces authoritative masterlist full_name as display_name');

select is(
  public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000011', 'student', '06912335', 'Marco Reyes', '06912335',
    'b1000000-0000-4000-8000-000000000001', null)->>'registered',
  'true',
  'Platform Admin registers second student account');

select is(
  public.service_register_provisioned_account_v1(
    'b1000000-0000-4000-8000-000000000012', 'non_student_officer', 'officer-adviser', 'Prof. Adviser', null,
    'b1000000-0000-4000-8000-000000000001', 'b3000000-0000-4000-8000-000000000001')->>'account_kind',
  'non_student_officer',
  'Platform Admin registers non-student officer without student_id');

-- Login identifier resolution (pre-link)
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
-- 3. Mandatory first-time onboarding for students (BOTH password AND HNU Google)
-- ---------------------------------------------------------------------------
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);

select ok(not public.hnu_verified_user(), 'Newly provisioned student blocked from operational access');
select is(public.my_dash_account_v1()->>'must_change_password', 'true', 'Onboarding reports password change required');
select is(public.my_dash_account_v1()->>'hnu_google_required', 'true', 'Onboarding reports HNU Google link required for student');
select is(public.my_dash_account_v1()->>'onboarding_complete', 'false', 'Onboarding incomplete before both steps');
select is(public.onboard_student_identity()->>'status', 'not_linked', 'Provisioned student cannot self-claim via legacy onboard_student_identity');

-- Bypass attempt: calling confirm_password_rotated_v1 before changing password fails
select throws_ok('select public.confirm_password_rotated_v1()', '42501', null,
  'confirm_password_rotated_v1 fails when encrypted_password unchanged');
-- Bypass attempt: linking Google before rotating password fails
select throws_ok('select public.sync_hnu_identity_link()', '42501', null,
  'sync_hnu_identity_link blocked until password replaced');

-- Step 1: simulate GoTrue password replacement
reset role;
update auth.users
   set encrypted_password = '$2a$10$rotatedstudenthash000000000000000000000000000000000010'
 where id = 'b1000000-0000-4000-8000-000000000010';

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(public.confirm_password_rotated_v1()->>'requires_hnu_google_link', 'true',
  'Password rotation succeeds and signals mandatory HNU Google link step remains');
select ok(not public.hnu_verified_user(),
  'Student STILL blocked from operational access after password rotation alone without HNU Google link');

-- Step 2a: non-HNU Google identity rejected by sync_hnu_identity_link
reset role;
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values ('b2000000-0000-4000-8000-000000000090', 'g-sub-personal', 'b1000000-0000-4000-8000-000000000010',
  '{"sub":"g-sub-personal","email":"elena@gmail.com","email_verified":true}', 'google', now(), now());

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(public.sync_hnu_identity_link()->>'status', 'non_hnu_google',
  'Non-HNU Google identity rejected');
select ok(not public.hnu_verified_user(), 'Non-HNU Google does not unlock student access');

-- Rollback non-HNU Google and link verified @hnu.edu.ph Google identity
reset role;
delete from auth.identities where id = 'b2000000-0000-4000-8000-000000000090';
insert into auth.identities(id, provider_id, user_id, identity_data, provider, created_at, updated_at)
values ('b2000000-0000-4000-8000-000000000091', 'g-sub-elena-hnu', 'b1000000-0000-4000-8000-000000000010',
  '{"sub":"g-sub-elena-hnu","email":"elena.aguiman@hnu.edu.ph","email_verified":true}', 'google', now(), now());

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(public.sync_hnu_identity_link()->>'status', 'linked',
  'Verified @hnu.edu.ph Google identity links cleanly');
select ok(public.hnu_verified_user(),
  'Student operational access unlocked once BOTH password rotation AND verified HNU Google link complete');
select is(public.my_account_identity()->'student'->>'student_id', '06912334',
  'my_account_identity resolves provisioned student even when students.institutional_email is NULL');
select is(public.my_account_identity()->>'verified_email', 'elena.aguiman@hnu.edu.ph',
  'my_account_identity projects verified HNU email while preserving 5-key contract');
reset role;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000010', true);
select is(offline_b1_private.a4_current_student(), '06912334',
  'a4_current_student resolves provisioned student without students.institutional_email');
select is(offline_b1_private.a42_identity('b1000000-0000-4000-8000-000000000010'), '06912334',
  'a42_identity resolves provisioned student without students.institutional_email');
select is(offline_b1_private.a42_lock_identity('b1000000-0000-4000-8000-000000000010'), '06912334',
  'a42_lock_identity locks and resolves provisioned student without students.institutional_email');

-- Duplicate HNU Google claim by second student rejected
reset role;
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
  'Duplicate @hnu.edu.ph Google identity claim rejected as conflict');
reset role;
delete from auth.identities where id = 'b2000000-0000-4000-8000-000000000092';

-- ---------------------------------------------------------------------------
-- 4. Non-student officer works WITHOUT @hnu.edu.ph email after password change
-- ---------------------------------------------------------------------------
reset role;
insert into public.organization_memberships(organization_id, user_id, role, granted_by)
values ('b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000012', 'staff', 'b1000000-0000-4000-8000-000000000001');
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000012', true);
select ok(not public.hnu_verified_user(), 'Non-student officer blocked before password rotation');

reset role;
update auth.users
   set encrypted_password = '$2a$10$rotatedofficerhash000000000000000000000000000000000012'
 where id = 'b1000000-0000-4000-8000-000000000012';
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000012', true);
select is(public.confirm_password_rotated_v1()->>'requires_hnu_google_link', 'false',
  'Non-student officer does not require HNU Google link');
select ok(public.hnu_verified_user(),
  'Non-student officer passes hnu_verified_user without @hnu.edu.ph email');
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'), 1,
  'Non-student officer sees organization_roles in 5-key my_account_identity contract');
select is(public.my_account_identity()->>'verified_email', null,
  'Non-student officer verified_email remains null when unlinked');

-- Org Head can see non-student officer in list_organization_people_v1 with display_name fallback
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select ok(
  exists (
    select 1 from jsonb_array_elements(
      public.list_organization_people_v1('b3000000-0000-4000-8000-000000000001')
    ) x where x->>'full_name' = 'Prof. Adviser'
  ),
  'list_organization_people_v1 includes non-student officer with display_name fallback');

-- Non-student officer without @hnu.edu.ph email can be assigned to an Entry-v2 event and list it
reset role;
insert into offline_b1_private.entry_enabled_organizations(organization_id)
values ('b3000000-0000-4000-8000-000000000001');
insert into public.events(id, organization_id, title, starts_at, ends_at, state, policy_version, created_by)
values ('b5000000-0000-4000-8000-000000000001', 'b3000000-0000-4000-8000-000000000001',
        'Synthetic Auth Event', now() + interval '1 day', now() + interval '2 days', 'DRAFT', 2,
        'b1000000-0000-4000-8000-000000000002');
insert into offline_b1_private.event_creation_receipts(event_id, creator_id, organization_id, request_id, original_payload, created_at)
values ('b5000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000002',
        'b3000000-0000-4000-8000-000000000001', 'b5000000-0000-4000-8000-000000000099', '{}'::jsonb, now());
set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000002', true);
select is(
  public.assign_event_staff_v2('b5000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000012')->>'staff_user_id',
  'b1000000-0000-4000-8000-000000000012',
  'assign_event_staff_v2 accepts verified non-student officer without @hnu.edu.ph email');

-- ---------------------------------------------------------------------------
-- 5. Recovery & session fencing (self-service + assisted recovery)
-- ---------------------------------------------------------------------------
reset role;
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

-- Stolen/prior JWT with old session_id is immediately fenced out even before exp
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000010',
    'session_id', 'b4000000-0000-4000-8000-000000000001',
    'iat', extract(epoch from (now() - interval '10 minutes'))::bigint
  )::text, true);
select ok(not public.hnu_verified_user(), 'Prior session JWT fenced out after recovery');

-- Admin-assisted recovery revokes ALL sessions and re-enforces must_change_password
reset role;
set local role service_role;
select throws_ok(
  $q$select public.service_initiate_assisted_recovery_v1(
    'b1000000-0000-4000-8000-000000000012','b1000000-0000-4000-8000-000000000001',null)$q$,
  '22023', null, 'Assisted recovery fails if password hash was not replaced first');
reset role;

insert into auth.sessions(id, user_id, created_at, updated_at) values
  ('b4000000-0000-4000-8000-000000000003', 'b1000000-0000-4000-8000-000000000012', now() - interval '5 minutes', now() - interval '5 minutes');
update auth.users
   set encrypted_password = '$2a$10$csprngtemphash0000000000000000000000000000000000000012'
 where id = 'b1000000-0000-4000-8000-000000000012';

set local role service_role;
select is(
  (public.service_initiate_assisted_recovery_v1(
    'b1000000-0000-4000-8000-000000000012',
    'b1000000-0000-4000-8000-000000000001',
    'b3000000-0000-4000-8000-000000000001')->>'revoked_sessions')::int,
  1,
  'Assisted recovery revokes all active sessions and re-arms must_change_password');
reset role;

set local role authenticated;
select set_config('request.jwt.claim.sub', 'b1000000-0000-4000-8000-000000000012', true);
select set_config('request.jwt.claims',
  jsonb_build_object(
    'sub', 'b1000000-0000-4000-8000-000000000012',
    'session_id', 'b4000000-0000-4000-8000-000000000003',
    'iat', extract(epoch from (now() - interval '5 minutes'))::bigint
  )::text, true);
select ok(not public.hnu_verified_user(), 'Assisted recovery blocks operational access until re-rotated');

-- ---------------------------------------------------------------------------
-- 6. Safe unlink re-gates student access until re-linked
-- ---------------------------------------------------------------------------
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

select * from finish();
rollback;
