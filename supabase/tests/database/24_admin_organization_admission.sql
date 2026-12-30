-- Track A: Ordinary Platform Admin organization creation -> atomic Entry-B & A2 admission.
-- Runs in a rolled-back pgTAP transaction with synthetic fixtures only.
begin;
select no_plan();
set local timezone = 'UTC';

insert into auth.users(id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at) values
  ('a3000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'm3-admin@hnu.edu.ph', now(), now(), now()),
  ('a3000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000000', 'authenticated', 'authenticated', 'm3-head@hnu.edu.ph', now(), now(), now()),
  ('a3000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000000', 'authenticated', 'authenticated', 'm3-outsider@hnu.edu.ph', now(), now(), now()),
  ('a3000000-0000-4000-8000-000000000004', '00000000-0000-4000-8000-000000000000', 'authenticated', 'authenticated', 'm3-unverified-admin@hnu.edu.ph', null, now(), now());

insert into public.platform_admins(user_id) values
  ('a3000000-0000-4000-8000-000000000001'),
  ('a3000000-0000-4000-8000-000000000004');

insert into public.students(student_id, full_name, program_code, year_level, institutional_email) values
  ('M3-HEAD-001', 'Synthetic M3 Head', 'BSIT', 3, 'm3-head@hnu.edu.ph'),
  ('M3-STU-001', 'Synthetic M3 Student', 'BSIT', 1, null);

-- 1. Existing private admission registries remain empty on migration and strictly private;
-- no extra receipt table is introduced.
select hasnt_table('offline_b1_private', 'organization_admission_receipts',
  'no extra persistent organization_admission_receipts table exists');
select is((select count(*) from offline_b1_private.entry_enabled_organizations), 0::bigint,
  'entry admission registry starts empty');
select is((select count(*) from offline_b1_private.a2_enabled_organizations), 0::bigint,
  'a2 admission registry starts empty');
select ok(
  not has_table_privilege('anon', 'offline_b1_private.entry_enabled_organizations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'offline_b1_private.entry_enabled_organizations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role', 'offline_b1_private.entry_enabled_organizations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', 'offline_b1_private.a2_enabled_organizations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'offline_b1_private.a2_enabled_organizations', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role', 'offline_b1_private.a2_enabled_organizations', 'SELECT,INSERT,UPDATE,DELETE'),
  'existing private admission registries remain closed to anon, authenticated, and service_role');
select ok(
  not has_function_privilege('anon', 'offline_b1_private.admit_admin_created_organization()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'offline_b1_private.admit_admin_created_organization()', 'EXECUTE')
  and not has_function_privilege('service_role', 'offline_b1_private.admit_admin_created_organization()', 'EXECUTE'),
  'admission trigger function cannot be invoked directly by client roles');

-- 2. Non-admin and unverified admin cannot create organizations or write registries.
set local role authenticated;
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000003', true);
select throws_ok($t$insert into public.organizations(slug, name) values ('m3-denied-outsider', 'Denied Outsider')$t$, '42501', null,
  'non-admin cannot create organization');
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000004', true);
select throws_ok($t$insert into public.organizations(slug, name) values ('m3-denied-unverified', 'Denied Unverified')$t$, '42501', null,
  'unverified platform admin cannot create organization');
reset role;

-- 3. Direct privileged SQL fixture insert (postgres) does NOT auto-admit, even if stale JWT sub remains set.
insert into public.organizations(id, slug, name) values
  ('a3100000-0000-4000-8000-000000000001', 'm3-sql-fixture', 'SQL Fixture Org');
select is((select count(*) from offline_b1_private.entry_enabled_organizations where organization_id = 'a3100000-0000-4000-8000-000000000001'), 0::bigint,
  'direct postgres fixture insert does not auto-admit Entry');
select is((select count(*) from offline_b1_private.a2_enabled_organizations where organization_id = 'a3100000-0000-4000-8000-000000000001'), 0::bigint,
  'direct postgres fixture insert does not auto-admit A2');

-- 4. Forced admission write failure rolls back the entire organization insert and prior registry write atomically.
create function offline_b1_private._m3_test_fail_a2_admission()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'Injected a2 admission write failure' using errcode = 'P0001';
end;
$$;
create trigger _m3_test_fail_a2_admission
  before insert on offline_b1_private.a2_enabled_organizations
  for each row execute function offline_b1_private._m3_test_fail_a2_admission();

set local role authenticated;
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000001', true);
select throws_ok(
  $t$insert into public.organizations(slug, name) values ('m3-failed-admission-org', 'Failed Admission Org')$t$,
  'P0001',
  'Injected a2 admission write failure',
  'forced a2 admission write failure aborts organization creation'
);
reset role;

drop trigger _m3_test_fail_a2_admission on offline_b1_private.a2_enabled_organizations;
drop function offline_b1_private._m3_test_fail_a2_admission();

select is((select count(*) from public.organizations where slug = 'm3-failed-admission-org'), 0::bigint,
  'failed admission write rolled back public.organizations row');
select is((select count(*) from offline_b1_private.entry_enabled_organizations), 0::bigint,
  'failed a2 admission write rolled back earlier entry_enabled_organizations write');
select is((select count(*) from offline_b1_private.a2_enabled_organizations), 0::bigint,
  'failed a2 admission write left zero a2_enabled_organizations rows');

-- 5. Ordinary Platform Admin creation atomically admits Entry + A2 with server-generated timestamp.
set local role authenticated;
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000001', true);

with created as (
  insert into public.organizations(slug, name)
  values ('m3-admin-org', 'M3 Platform Admin Org')
  returning id
)
select set_config('m3.org_id', id::text, true) from created;

select ok(current_setting('m3.org_id') is not null, 'Platform Admin created organization via ordinary insert');
select is((public.list_managed_events_obligations_v2(current_setting('m3.org_id')::uuid)->>'creation_enabled')::boolean, true,
  'Admin-created organization immediately reports A2 creation_enabled = true');
select is((public.list_managed_events_v2(current_setting('m3.org_id')::uuid)->>'creation_enabled')::boolean, true,
  'Admin-created organization immediately reports Entry creation_enabled = true');

-- Duplicate slug and invalid slug fail cleanly without altering admission state.
select throws_ok($t$insert into public.organizations(slug, name) values ('m3-admin-org', 'Duplicate Slug Org')$t$, '23505', null,
  'duplicate slug rejected');
select throws_ok($t$insert into public.organizations(slug, name) values ('INVALID_SLUG!', 'Invalid Slug Org')$t$, '23514', null,
  'invalid slug rejected');

-- 6. Explicit rollback atomicity: rolled-back transaction/savepoint leaves zero org or admission rows.
savepoint sp_rollback_org;
with rolled as (
  insert into public.organizations(slug, name)
  values ('m3-rolled-back-org', 'Rolled Back Org')
  returning id
)
select set_config('m3.rolled_org_id', id::text, true) from rolled;
rollback to savepoint sp_rollback_org;
release savepoint sp_rollback_org;

reset role;

select is((select count(*) from public.organizations where slug = 'm3-rolled-back-org'), 0::bigint,
  'rolled-back org insert leaves no organization row');
select is((select count(*) from offline_b1_private.entry_enabled_organizations where organization_id = current_setting('m3.org_id')::uuid), 1::bigint,
  'entry_enabled_organizations contains admitted org');
select is((select count(*) from offline_b1_private.a2_enabled_organizations where organization_id = current_setting('m3.org_id')::uuid), 1::bigint,
  'a2_enabled_organizations contains admitted org');
select is((select count(*) from offline_b1_private.entry_enabled_organizations), 1::bigint,
  'rolled-back and rejected inserts left no stray entry admissions');
select is((select count(*) from offline_b1_private.a2_enabled_organizations), 1::bigint,
  'rolled-back and rejected inserts left no stray a2 admissions');
select is((select count(*) from offline_b1_private.a4_enabled_organizations), 0::bigint,
  'a4_enabled_organizations remains untouched (out of scope)');
select ok(
  (select isfinite(e.enabled_at)
   from offline_b1_private.entry_enabled_organizations e
   where e.organization_id = current_setting('m3.org_id')::uuid),
  'server-generated entry admission timestamp is finite');

-- 7. Population gate remains enforced; after legitimate population config, Head creates A2 event normally.
insert into public.organization_memberships(organization_id, user_id, role, granted_by) values
  (current_setting('m3.org_id')::uuid, 'a3000000-0000-4000-8000-000000000002', 'leader', 'a3000000-0000-4000-8000-000000000001'),
  ('a3100000-0000-4000-8000-000000000001', 'a3000000-0000-4000-8000-000000000002', 'leader', 'a3000000-0000-4000-8000-000000000001');

set local role authenticated;
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000002', true);
select is(public.onboard_student_identity()->>'status', 'linked', 'Head links student identity');

-- Empty population still rejects A2 creation with 22023 (NOT 42501!).
select throws_ok(
  format($t$select public.create_event_obligations_v2(%L::uuid, 'a3200000-0000-4000-8000-000000000001'::uuid, 'Before Pop', '2090-01-01T09:00:00Z', '2090-01-01T14:00:00Z', '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb)$t$, current_setting('m3.org_id')),
  '22023', null, 'population prerequisite still enforced on admitted org');

-- Unadmitted SQL-fixture org still rejected with 42501 even if population is set.
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000001', true);
select lives_ok(
  format($t$select public.set_organization_population_v2(%L::uuid, '[{"program_code":"BSIT","year_level":1},{"program_code":"BSIT","year_level":3}]'::jsonb)$t$, current_setting('m3.org_id')),
  'Admin configures population for Admin-created org');
select lives_ok(
  $t$select public.set_organization_population_v2('a3100000-0000-4000-8000-000000000001'::uuid, '[{"program_code":"BSIT","year_level":1}]'::jsonb)$t$,
  'Admin configures population for unadmitted SQL fixture org');

select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000002', true);
select throws_ok(
  $t$select public.create_event_obligations_v2('a3100000-0000-4000-8000-000000000001'::uuid, 'a3200000-0000-4000-8000-000000000002'::uuid, 'Unadmitted Fixture Event', '2090-01-01T09:00:00Z', '2090-01-01T14:00:00Z', '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb)$t$,
  '42501', null, 'unadmitted org still denied Entry/A2 creation');

-- Head creates A2 event on Admin-created org without any manual SQL admission,
-- then completes checkpoint, preview, freeze, and open normally.
select set_config('m3.event_id',
  (public.create_event_obligations_v2(
    current_setting('m3.org_id')::uuid,
    'a3200000-0000-4000-8000-000000000003'::uuid,
    'Ordinary Head Event',
    '2090-01-01T09:00:00Z',
    '2090-01-01T14:00:00Z',
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb
  )->>'event_id'), true);
select ok(current_setting('m3.event_id') is not null,
  'Head creates A2 event on Platform Admin-created org after population setup');
select is(
  (public.create_event_obligations_v2(
    current_setting('m3.org_id')::uuid,
    'a3200000-0000-4000-8000-000000000003'::uuid,
    'Ordinary Head Event',
    '2090-01-01T09:00:00Z',
    '2090-01-01T14:00:00Z',
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb
  )->>'replayed')::boolean,
  true,
  'event creation remains idempotent on exact replay');
select lives_ok(
  format($t$select public.save_event_checkpoint_obligations_v2(%L::uuid, 'a3300000-0000-4000-8000-000000000001'::uuid, 'create', 'Morning IN', 'IN', '2090-01-01T09:30:00Z', '2090-01-01T10:30:00Z', 1, true, 0, false, 0)$t$, current_setting('m3.event_id')),
  'Head adds checkpoint to event in Admin-created org');
select set_config('m3.preview_token',
  (public.preview_event_obligations_v2(current_setting('m3.event_id')::uuid)->>'preview_token'), true);
select is(
  (public.freeze_event_obligations_v2(current_setting('m3.event_id')::uuid, current_setting('m3.preview_token'))->>'roster_count')::int,
  1,
  'Head freezes eligible roster in Admin-created org');
select is(
  (public.open_event_v2(current_setting('m3.event_id')::uuid, true)->>'event_state'),
  'OPEN',
  'Head opens frozen event in Admin-created org');

-- 8. Removing registry row still revokes new creation while preserving existing event reads.
reset role;
delete from offline_b1_private.a2_enabled_organizations where organization_id = current_setting('m3.org_id')::uuid;
set local role authenticated;
select set_config('request.jwt.claim.sub', 'a3000000-0000-4000-8000-000000000002', true);
select is((public.list_managed_events_obligations_v2(current_setting('m3.org_id')::uuid)->>'creation_enabled')::boolean, false,
  'removing a2_enabled_organizations row disables A2 creation');
select throws_ok(
  format($t$select public.create_event_obligations_v2(%L::uuid, 'a3200000-0000-4000-8000-000000000004'::uuid, 'After A2 Removal', '2090-01-01T09:00:00Z', '2090-01-01T14:00:00Z', '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb)$t$, current_setting('m3.org_id')),
  '42501', null, 'removing a2 registry row blocks new A2 creation');
select is((public.get_managed_event_obligations_v2(current_setting('m3.event_id')::uuid)->>'event_id'), current_setting('m3.event_id'),
  'existing event remains readable after registry removal');

select * from finish();
rollback;
