-- Synthetic-only Stage 2 operational contracts (WP-R1-01) pgTAP suite.
-- No hosted execution, no real student data.
begin;
select no_plan();
set local timezone = 'UTC';

create function pg_temp.id(n int) returns uuid language sql immutable as $$
  select ('db240000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid
$$;

-- 1. Privilege & private helper boundary checks
select ok(not exists (
  select from unnest(array['anon', 'authenticated', 'service_role']) r
  where has_function_privilege(r, 'membership_private.mask_email(text)', 'EXECUTE')
), 'mask_email private helper is not executable by client roles');

select ok(not exists (
  select from unnest(array['anon', 'service_role']) r
  cross join unnest(array[
    'public.list_organization_members_admin_v1(uuid,integer,integer)',
    'public.get_org_student_clearance_summary_v1(uuid,text,integer,integer)',
    'public.get_org_student_settlement_summary_v1(uuid,text,integer,integer)',
    'public.update_institutional_student_v1(text,text,text,integer,boolean)'
  ]) f
  where has_function_privilege(r, f, 'EXECUTE')
), 'no anon or service_role execution on WP-R1-01 RPCs');

select ok(
  has_function_privilege('authenticated', 'public.list_organization_members_admin_v1(uuid,integer,integer)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.get_org_student_clearance_summary_v1(uuid,text,integer,integer)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.get_org_student_settlement_summary_v1(uuid,text,integer,integer)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.update_institutional_student_v1(text,text,text,integer,boolean)', 'EXECUTE'),
  'authenticated-only execution granted on WP-R1-01 RPCs'
);

-- 2. Synthetic fixtures
-- 1: verified platform Admin
-- 2: verified active Head of org 10 (linked to student 2024-1001)
-- 3: verified active Staff of org 10 (unlinked)
-- 4: verified inactive Staff of org 10 (short localpart email 'ab@hnu.edu.ph')
-- 5: verified active Head of org 11 (foreign org)
-- 6: unverified user (email_confirmed_at null) in org 10 (malformed/non-HNU email to verify null masking)
-- 7: verified ordinary student (no org role, not admin)
-- 8: verified active Staff of org 10 whose localpart contains asterisks (ab***@hnu.edu.ph)
insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data) values
  (pg_temp.id(1), 'stage2-admin@hnu.edu.ph',  now(), '{"full_name":"Untrusted Admin Meta"}'),
  (pg_temp.id(2), 'stage2-head@hnu.edu.ph',   now(), '{"full_name":"Untrusted Head Meta"}'),
  (pg_temp.id(3), 'stage2-staff@hnu.edu.ph',  now(), '{"full_name":"Untrusted Staff Meta"}'),
  (pg_temp.id(4), 'ab@hnu.edu.ph',            now(), '{"full_name":"Untrusted Short Meta"}'),
  (pg_temp.id(5), 'stage2-foreign@hnu.edu.ph',now(), '{"full_name":"Untrusted Foreign Meta"}'),
  (pg_temp.id(6), 'bad-domain@example.com',   null,  '{"full_name":"Untrusted Unver Meta"}'),
  (pg_temp.id(7), 'stage2-stud@hnu.edu.ph',   now(), '{"full_name":"Untrusted Student Meta"}'),
  (pg_temp.id(8), 'ab***@hnu.edu.ph',         now(), '{"full_name":"Untrusted Star Meta"}'),
  (pg_temp.id(9), 'unconfirmed-valid@hnu.edu.ph', null, '{"full_name":"Untrusted Unconfirmed Meta"}');

insert into public.platform_admins(user_id) values (pg_temp.id(1));

insert into public.organizations(id, slug, name, active) values
  (pg_temp.id(10), 'stage2-org-a', 'Stage2 Org A', true),
  (pg_temp.id(11), 'stage2-org-b', 'Stage2 Org B', true),
  (pg_temp.id(12), 'stage2-org-inactive', 'Stage2 Inactive Org', false);

insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email) values
  ('2024-1001', 'Maria Clara', 'BSCS', 3, true, 'stage2-head@hnu.edu.ph'),
  ('2024-1002', 'Jose Rizal',  'BSIT', 2, true, 'stage2-target@hnu.edu.ph'),
  ('2024-1003', 'No Email Student', 'BSN', 1, true, null);

insert into public.profiles(user_id, student_id) values
  (pg_temp.id(2), '2024-1001');

insert into public.organization_memberships(organization_id, user_id, role, active, granted_by) values
  (pg_temp.id(10), pg_temp.id(2), 'leader', true,  pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(3), 'staff',  true,  pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(4), 'staff',  false, pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(6), 'staff',  true,  pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(8), 'staff',  true,  pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(9), 'staff',  true,  pg_temp.id(1)),
  (pg_temp.id(11), pg_temp.id(5), 'leader', true,  pg_temp.id(1));

-- Frozen historical event roster row to verify update_institutional_student_v1 never mutates it
insert into public.events(id, organization_id, created_by, title, starts_at, ends_at, state, policy_version, roster_frozen_at)
values (pg_temp.id(20), pg_temp.id(10), pg_temp.id(2), 'Historical Frozen Event', now() - interval '2 days', now() - interval '1 day', 'OPEN', 1, now() - interval '2 days');

insert into public.event_roster(event_id, student_id, student_name, program_code, year_level, frozen_at)
values (pg_temp.id(20), '2024-1002', 'Jose Rizal', 'BSIT', 2, now() - interval '2 days');

set local role authenticated;

-- 3. Anonymous / unverified / unauthorized denials
select set_config('request.jwt.claim.sub', '', true);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s')$t$, pg_temp.id(10)),
  '42501', 'Organization members unavailable', 'anon denied list_organization_members_admin_v1'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', 'Edited', 'BSIT', 2, true)$t$,
  '42501', 'Forbidden', 'anon denied update_institutional_student_v1'
);

-- Unverified user denied
select set_config('request.jwt.claim.sub', pg_temp.id(6)::text, true);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s')$t$, pg_temp.id(10)),
  '42501', 'Organization members unavailable', 'unverified user denied list_organization_members_admin_v1'
);

-- Staff denied org member admin read and student update
select set_config('request.jwt.claim.sub', pg_temp.id(3)::text, true);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s')$t$, pg_temp.id(10)),
  '42501', 'Organization members unavailable', 'staff denied list_organization_members_admin_v1'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', 'Edited', 'BSIT', 2, true)$t$,
  '42501', 'Forbidden', 'staff denied update_institutional_student_v1'
);

-- Foreign Head denied org 10
select set_config('request.jwt.claim.sub', pg_temp.id(5)::text, true);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s')$t$, pg_temp.id(10)),
  '42501', 'Organization members unavailable', 'foreign head denied list_organization_members_admin_v1'
);

-- Ordinary student denied
select set_config('request.jwt.claim.sub', pg_temp.id(7)::text, true);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s')$t$, pg_temp.id(10)),
  '42501', 'Organization members unavailable', 'ordinary student denied list_organization_members_admin_v1'
);

-- 4. Platform Admin reads org 10 members: masked emails, linked display_name, no raw OAuth metadata, includes inactive
select set_config('request.jwt.claim.sub', pg_temp.id(1)::text, true);

select is(
  (public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->>'total')::int,
  6,
  'admin sees all 6 org 10 memberships including inactive and unverified'
);

select is(
  (
    select item->>'display_name'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(2)::text
  ),
  'Maria Clara',
  'linked Head gets verified student display_name (never OAuth metadata)'
);

select is(
  (
    select item->>'display_name'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(3)::text
  ),
  null,
  'unlinked Staff has null display_name (never untrusted OAuth metadata)'
);

select is(
  (
    select item->>'masked_email'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(2)::text
  ),
  'st•••@hnu.edu.ph',
  'standard institutional email is masked with non-RFC bullet characters'
);

select is(
  (
    select item->>'masked_email'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(4)::text
  ),
  '•••@hnu.edu.ph',
  'short local-part email (<=2 chars) is safely masked'
);

select is(
  (
    select item->>'masked_email'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(8)::text
  ),
  'ab•••@hnu.edu.ph',
  'email containing literal asterisks cannot collide with masked output'
);

select is(
  (
    select item->>'masked_email'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(6)::text
  ),
  null,
  'malformed or non-HNU email returns null instead of leaking domain'
);

select is(
  (
    select item->>'masked_email'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(9)::text
  ),
  null,
  'valid but unconfirmed institutional email is never masked or returned'
);

select is(
  (
    select item->>'account_state'
    from jsonb_array_elements(public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->'items') item
    where item->>'user_id' = pg_temp.id(6)::text
  ),
  'unverified',
  'unconfirmed email reports account_state = unverified'
);

-- Pagination check
select is(
  jsonb_array_length(public.list_organization_members_admin_v1(pg_temp.id(10), 2, 1)->'items'),
  2,
  'member list respects limit and offset'
);

-- Bounds & unknown org checks
select throws_ok(
  $t$select public.list_organization_members_admin_v1(null)$t$,
  '22023', 'Invalid organization member request', 'null org rejected'
);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s', 101, 0)$t$, pg_temp.id(10)),
  '22023', 'Invalid organization member request', 'limit > 100 rejected'
);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s', 10, -1)$t$, pg_temp.id(10)),
  '22023', 'Invalid organization member request', 'negative offset rejected'
);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s', 10, 0)$t$, pg_temp.id(99)),
  '42501', 'Organization members unavailable', 'unknown org rejected'
);

-- Active Head of org 10 can also read org 10 members, but not inactive org 12
select set_config('request.jwt.claim.sub', pg_temp.id(2)::text, true);
select is(
  (public.list_organization_members_admin_v1(pg_temp.id(10), 100, 0)->>'total')::int,
  6,
  'active Head can read own active org members'
);
select throws_ok(
  format($t$select public.list_organization_members_admin_v1('%s')$t$, pg_temp.id(12)),
  '42501', 'Organization members unavailable', 'Head denied inactive org'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', 'Edited', 'BSIT', 2, true)$t$,
  '42501', 'Forbidden', 'Head denied update_institutional_student_v1'
);

-- 5. Admin update_institutional_student_v1 checks
select set_config('request.jwt.claim.sub', pg_temp.id(1)::text, true);

select is(
  public.update_institutional_student_v1('2024-1002', '  Jose P. Rizal  ', 'BSCS', 3, false),
  jsonb_build_object(
    'student_id', '2024-1002',
    'full_name', 'Jose P. Rizal',
    'program_code', 'BSCS',
    'year_level', 3,
    'active', false,
    'has_institutional_email', true
  ),
  'admin updates student name, program, year, active while keeping has_institutional_email = true'
);

-- Validation errors & missing student
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-9999', 'Ghost', 'BSCS', 1, true)$t$,
  'P0002', 'Student not found', 'unknown student returns P0002'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', '   ', 'BSCS', 1, true)$t$,
  '22023', 'Invalid student update', 'blank name rejected'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', 'Valid', 'bad_prog', 1, true)$t$,
  '22023', 'Invalid student update', 'invalid program_code rejected'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', 'Valid', 'BSCS', 7, true)$t$,
  '22023', 'Invalid student update', 'year_level > 6 rejected'
);
select throws_ok(
  $t$select public.update_institutional_student_v1('2024-1002', 'Valid', 'BSCS', 1, null)$t$,
  '22023', 'Invalid student update', 'null active rejected'
);

-- 6. Clearance & settlement summary input validation checks
select throws_ok(
  $t$select public.get_org_student_clearance_summary_v1(null, '2024-1002')$t$,
  '22023', 'Invalid clearance request', 'clearance summary rejects null org'
);
select throws_ok(
  format($t$select public.get_org_student_clearance_summary_v1('%s', 'bad id!')$t$, pg_temp.id(10)),
  '22023', 'Invalid clearance request', 'clearance summary rejects invalid student_id'
);
select throws_ok(
  format($t$select public.get_org_student_settlement_summary_v1('%s', '2024-1002', 0, 0)$t$, pg_temp.id(10)),
  '22023', 'Invalid settlement request', 'settlement summary rejects limit 0'
);

-- Verify institutional_email and frozen event_roster are completely untouched
reset role;
select is(
  (select institutional_email from public.students where student_id = '2024-1002'),
  'stage2-target@hnu.edu.ph',
  'update_institutional_student_v1 preserves institutional_email untouched'
);
select is(
  (
    select jsonb_build_object(
      'student_name', student_name,
      'program_code', program_code,
      'year_level', year_level,
      'frozen_at', frozen_at
    )
    from public.event_roster
    where event_id = pg_temp.id(20) and student_id = '2024-1002'
  ),
  jsonb_build_object(
    'student_name', 'Jose Rizal',
    'program_code', 'BSIT',
    'year_level', 2,
    'frozen_at', to_jsonb(now() - interval '2 days')
  ),
  'update_institutional_student_v1 preserves complete frozen historical event_roster snapshot'
);

select * from finish();
rollback;
