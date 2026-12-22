-- Synthetic-only institutional roster & population summary reads (R1/R2).
-- No hosted execution, no real student data.
begin;
select no_plan();
set local timezone = 'UTC';

create function pg_temp.id(n int) returns uuid language sql immutable as $$
  select ('db230000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid
$$;

-- Synthetic users:
-- 1: verified platform Admin
-- 2: verified active Head of org 10
-- 3: verified active Staff of org 10
-- 4: verified active Head of org 11 (foreign org)
-- 5: verified ordinary linked student (no org role, not admin)
-- 6: unverified user (listed in platform_admins & org 10 leader, email_confirmed_at null)
-- 7: verified Head of inactive org 12
-- 8: verified platform Admin #2 (for revocation & closed-alpha tests)
insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data)
select pg_temp.id(n),
  'roster-read-fictional-' || n || '@hnu.edu.ph',
  case when n = 6 then null else now() end,
  '{"full_name":"Untrusted Auth Metadata"}'
from generate_series(1, 8) n;

insert into public.platform_admins(user_id) values
  (pg_temp.id(1)),
  (pg_temp.id(6)),
  (pg_temp.id(8));

insert into public.organizations(id, slug, name, active) values
  (pg_temp.id(10), 'roster-org-a', 'Synthetic Org A', true),
  (pg_temp.id(11), 'roster-org-b', 'Synthetic Org B', true),
  (pg_temp.id(12), 'roster-org-inactive', 'Synthetic Inactive Org', false),
  (pg_temp.id(13), 'roster-org-empty', 'Synthetic Empty Pop Org', true);

insert into public.organization_memberships(organization_id, user_id, role, active, granted_by) values
  (pg_temp.id(10), pg_temp.id(2), 'leader', true, pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(3), 'staff', true, pg_temp.id(1)),
  (pg_temp.id(11), pg_temp.id(4), 'leader', true, pg_temp.id(1)),
  (pg_temp.id(10), pg_temp.id(6), 'leader', true, pg_temp.id(1)),
  (pg_temp.id(12), pg_temp.id(7), 'leader', true, pg_temp.id(1));

-- Synthetic students covering:
-- - active & inactive
-- - with & without institutional_email
-- - wildcard characters (%, _, \) in full_name
-- - multiple programs & year levels
-- - program/year with ONLY inactive students (BSN 4)
insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email) values
  ('2024-0001', 'Alice Reyes',       'BSCS', 1, true,  'alice.fictional@hnu.edu.ph'),
  ('2024-0002', 'Bob Santos',        'BSCS', 1, true,  null),
  ('2024-0003', 'Carol 100% Cruz',   'BSCS', 2, true,  'carol.fictional@hnu.edu.ph'),
  ('2024-0004', 'Dan_Underscore',    'BSIT', 1, true,  'dan.fictional@hnu.edu.ph'),
  ('2024-0005', 'Eve\Backslash',     'BSIT', 2, false, 'eve.fictional@hnu.edu.ph'),
  ('2024-0006', 'Frank Inactive',    'BSN',  4, false, null),
  ('2024-0007', 'Grace Ordinary',    'BSIT', 1, true,  'roster-read-fictional-5@hnu.edu.ph');

insert into public.profiles(user_id, student_id) values
  (pg_temp.id(5), '2024-0007');

-- Configure A2 population for org 10 (includes zero-active pair BSBA-3 and inactive-only BSN-4)
-- and org 11. Org 13 has no configured pairs.
insert into offline_b1_private.a2_population(organization_id, program_code, year_level) values
  (pg_temp.id(10), 'BSCS', 1),
  (pg_temp.id(10), 'BSCS', 2),
  (pg_temp.id(10), 'BSBA', 3),
  (pg_temp.id(10), 'BSN',  4),
  (pg_temp.id(11), 'BSIT', 1),
  (pg_temp.id(12), 'BSCS', 1);

-- 1. Function execute grants & direct table restrictions
select ok(not exists (
  select from unnest(array['anon', 'service_role']) r
  cross join unnest(array[
    'public.list_institutional_students_v1(text,text,integer,boolean,integer,integer)',
    'public.get_student_population_summary_v1(uuid,integer,integer)'
  ]) f
  where has_function_privilege(r, f, 'EXECUTE')
), 'no anonymous or service_role execution on R1/R2');

select ok(
  has_function_privilege('authenticated', 'public.list_institutional_students_v1(text,text,integer,boolean,integer,integer)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.get_student_population_summary_v1(uuid,integer,integer)', 'EXECUTE'),
  'authenticated-only execution granted'
);

select ok(
  not has_table_privilege('authenticated', 'public.students', 'SELECT')
  and not has_table_privilege('anon', 'public.students', 'SELECT')
  and not has_table_privilege('authenticated', 'offline_b1_private.a2_population', 'SELECT'),
  'direct table access remains revoked'
);

-- Switch to authenticated role for all runtime checks
set local role authenticated;

-- 2. Anonymous (no JWT sub) denied
select set_config('request.jwt.claim.sub', '', true);
select throws_ok('select public.list_institutional_students_v1()', '42501', 'Roster unavailable', 'no-sub R1 denied');
select throws_ok('select public.get_student_population_summary_v1(null)', '42501', 'Population summary unavailable', 'no-sub R2 institutional denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(10))', '42501', 'Population summary unavailable', 'no-sub R2 org denied');

-- 3. Unverified user (even with platform_admins and leader rows) denied
select set_config('request.jwt.claim.sub', pg_temp.id(6)::text, true);
select throws_ok('select public.list_institutional_students_v1()', '42501', 'Roster unavailable', 'unverified admin R1 denied');
select throws_ok('select public.get_student_population_summary_v1(null)', '42501', 'Population summary unavailable', 'unverified admin R2 institutional denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(10))', '42501', 'Population summary unavailable', 'unverified head R2 org denied');

-- 4. Staff denied on both R1 and R2
select set_config('request.jwt.claim.sub', pg_temp.id(3)::text, true);
select throws_ok('select public.list_institutional_students_v1()', '42501', 'Roster unavailable', 'staff R1 denied');
select throws_ok('select public.get_student_population_summary_v1(null)', '42501', 'Population summary unavailable', 'staff R2 institutional denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(10))', '42501', 'Population summary unavailable', 'staff R2 own org denied');

-- 5. Ordinary student denied on both R1 and R2
select set_config('request.jwt.claim.sub', pg_temp.id(5)::text, true);
select throws_ok('select public.list_institutional_students_v1()', '42501', 'Roster unavailable', 'student R1 denied');
select throws_ok('select public.get_student_population_summary_v1(null)', '42501', 'Population summary unavailable', 'student R2 institutional denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(10))', '42501', 'Population summary unavailable', 'student R2 org denied');

-- 6. Active Head of org 10: denied R1, denied institutional R2, denied foreign/inactive org R2, allowed own org R2
select set_config('request.jwt.claim.sub', pg_temp.id(2)::text, true);
select throws_ok('select public.list_institutional_students_v1()', '42501', 'Roster unavailable', 'head R1 denied');
select throws_ok('select public.get_student_population_summary_v1(null)', '42501', 'Population summary unavailable', 'head R2 institutional denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(11))', '42501', 'Population summary unavailable', 'head R2 cross-org denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(12))', '42501', 'Population summary unavailable', 'head R2 inactive org denied');
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(99))', '42501', 'Population summary unavailable', 'head R2 unknown org denied');

select is(
  public.get_student_population_summary_v1(pg_temp.id(10)),
  jsonb_build_object(
    'organization_id', pg_temp.id(10),
    'active_student_count', 3,
    'total_pairs', 4,
    'pairs', jsonb_build_array(
      jsonb_build_object('program_code', 'BSBA', 'year_level', 3, 'active_student_count', 0),
      jsonb_build_object('program_code', 'BSCS', 'year_level', 1, 'active_student_count', 2),
      jsonb_build_object('program_code', 'BSCS', 'year_level', 2, 'active_student_count', 1),
      jsonb_build_object('program_code', 'BSN',  'year_level', 4, 'active_student_count', 0)
    )
  ),
  'head sees exact own-org population summary including zero-active pairs'
);

-- Head pagination on R2 preserves total_pairs and active_student_count across pages
select is(
  public.get_student_population_summary_v1(pg_temp.id(10), 2, 1),
  jsonb_build_object(
    'organization_id', pg_temp.id(10),
    'active_student_count', 3,
    'total_pairs', 4,
    'pairs', jsonb_build_array(
      jsonb_build_object('program_code', 'BSCS', 'year_level', 1, 'active_student_count', 2),
      jsonb_build_object('program_code', 'BSCS', 'year_level', 2, 'active_student_count', 1)
    )
  ),
  'head R2 pagination keeps consistent total_pairs and active_student_count'
);
select is(
  public.get_student_population_summary_v1(pg_temp.id(10), 2, 10),
  jsonb_build_object(
    'organization_id', pg_temp.id(10),
    'active_student_count', 3,
    'total_pairs', 4,
    'pairs', '[]'::jsonb
  ),
  'head R2 offset past end returns empty pairs with accurate totals'
);

-- Head of inactive org 12 is denied
select set_config('request.jwt.claim.sub', pg_temp.id(7)::text, true);
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(12))', '42501', 'Population summary unavailable', 'head of inactive org denied');

-- 7. Verified platform Admin: full R1 and R2 access
select set_config('request.jwt.claim.sub', pg_temp.id(1)::text, true);

-- R1 default query: all 7 synthetic students, exact fields, deterministic student_id order
select is(
  (public.list_institutional_students_v1()->>'total')::int,
  7,
  'admin R1 returns total matching records'
);

select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(public.list_institutional_students_v1()->'items') x),
  array['2024-0001','2024-0002','2024-0003','2024-0004','2024-0005','2024-0006','2024-0007'],
  'admin R1 deterministic student_id ordering'
);

-- Exact item shape & sensitive field exclusion
select is(
  (public.list_institutional_students_v1(p_limit => 2, p_offset => 0)->'items'),
  jsonb_build_array(
    jsonb_build_object(
      'student_id', '2024-0001',
      'full_name', 'Alice Reyes',
      'program_code', 'BSCS',
      'year_level', 1,
      'active', true,
      'has_institutional_email', true
    ),
    jsonb_build_object(
      'student_id', '2024-0002',
      'full_name', 'Bob Santos',
      'program_code', 'BSCS',
      'year_level', 1,
      'active', true,
      'has_institutional_email', false
    )
  ),
  'R1 exact fields, email presence boolean only, no raw email/auth/profile fields'
);

select ok(
  not (public.list_institutional_students_v1()::text like '%@hnu.edu.ph%'),
  'R1 response never contains raw institutional email addresses'
);

-- R1 pagination
select is(
  public.list_institutional_students_v1(p_limit => 2, p_offset => 5),
  jsonb_build_object(
    'total', 7,
    'items', jsonb_build_array(
      jsonb_build_object('student_id','2024-0006','full_name','Frank Inactive','program_code','BSN','year_level',4,'active',false,'has_institutional_email',false),
      jsonb_build_object('student_id','2024-0007','full_name','Grace Ordinary','program_code','BSIT','year_level',1,'active',true,'has_institutional_email',true)
    )
  ),
  'R1 pagination slice and total'
);

select is(
  public.list_institutional_students_v1(p_limit => 2, p_offset => 20),
  jsonb_build_object('total', 7, 'items', '[]'::jsonb),
  'R1 offset past end returns total and empty items'
);

-- R1 search: trimmed, case-insensitive, student_id & full_name, literal wildcards
select is(
  (public.list_institutional_students_v1(p_search => '  aLiCe  ')->>'total')::int,
  1,
  'R1 search trims whitespace and matches full_name case-insensitively'
);
select is(
  (public.list_institutional_students_v1(p_search => '2024-0004')->'items'->0->>'student_id'),
  '2024-0004',
  'R1 search matches student_id'
);
select is(
  (public.list_institutional_students_v1(p_search => '   ')->>'total')::int,
  7,
  'R1 whitespace-only search treated as no search filter'
);
select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(public.list_institutional_students_v1(p_search => '%')->'items') x),
  array['2024-0003'],
  'R1 search treats % literally'
);
select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(public.list_institutional_students_v1(p_search => '_')->'items') x),
  array['2024-0004'],
  'R1 search treats _ literally'
);
select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(public.list_institutional_students_v1(p_search => '\')->'items') x),
  array['2024-0005'],
  'R1 search treats backslash literally'
);

-- R1 conjunctive filters & inactive records
select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(
    public.list_institutional_students_v1(p_program_code => 'BSIT', p_active => true)->'items'
  ) x),
  array['2024-0004', '2024-0007'],
  'R1 conjunctive program + active=true filter'
);
select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(
    public.list_institutional_students_v1(p_active => false)->'items'
  ) x),
  array['2024-0005', '2024-0006'],
  'R1 active=false filter returns inactive records'
);
select is(
  (select array_agg(x->>'student_id') from jsonb_array_elements(
    public.list_institutional_students_v1(p_program_code => 'BSCS', p_year_level => 1, p_active => true, p_search => 'bob')->'items'
  ) x),
  array['2024-0002'],
  'R1 all four filters conjunctive'
);
select is(
  public.list_institutional_students_v1(p_program_code => 'BSME'),
  jsonb_build_object('total', 0, 'items', '[]'::jsonb),
  'R1 valid program with no students returns zero total and empty items'
);

-- R1 boundary validation
select throws_ok('select public.list_institutional_students_v1(p_limit => 0)', '22023', 'Invalid roster request', 'R1 limit 0 rejected');
select throws_ok('select public.list_institutional_students_v1(p_limit => 201)', '22023', 'Invalid roster request', 'R1 limit 201 rejected');
select throws_ok('select public.list_institutional_students_v1(p_limit => null)', '22023', 'Invalid roster request', 'R1 null limit rejected');
select throws_ok('select public.list_institutional_students_v1(p_offset => -1)', '22023', 'Invalid roster request', 'R1 negative offset rejected');
select throws_ok('select public.list_institutional_students_v1(p_offset => null)', '22023', 'Invalid roster request', 'R1 null offset rejected');
select throws_ok('select public.list_institutional_students_v1(p_year_level => 0)', '22023', 'Invalid roster request', 'R1 year 0 rejected');
select throws_ok('select public.list_institutional_students_v1(p_year_level => 7)', '22023', 'Invalid roster request', 'R1 year 7 rejected');
select throws_ok('select public.list_institutional_students_v1(p_program_code => ''bsit'')', '22023', 'Invalid roster request', 'R1 lowercase program rejected');
select throws_ok('select public.list_institutional_students_v1(p_program_code => '''')', '22023', 'Invalid roster request', 'R1 empty program rejected');
select throws_ok('select public.list_institutional_students_v1(p_search => repeat(''a'', 161))', '22023', 'Invalid roster request', 'R1 search > 160 chars rejected');
select throws_ok('select public.list_institutional_students_v1(p_search => repeat('' '', 1025))', '22023', 'Invalid roster request', 'R1 raw search > 1024 bytes rejected');

-- R2 institutional scope (Admin): active pairs only (BSN-4 and BSIT-2 excluded because only inactive students)
select is(
  public.get_student_population_summary_v1(null),
  jsonb_build_object(
    'organization_id', null,
    'active_student_count', 5,
    'total_pairs', 3,
    'pairs', jsonb_build_array(
      jsonb_build_object('program_code', 'BSCS', 'year_level', 1, 'active_student_count', 2),
      jsonb_build_object('program_code', 'BSCS', 'year_level', 2, 'active_student_count', 1),
      jsonb_build_object('program_code', 'BSIT', 'year_level', 1, 'active_student_count', 2)
    )
  ),
  'admin R2 institutional scope exposes active program/year combinations only'
);

-- R2 organization scope (Admin): org 11, inactive org 12, empty-population org 13, unknown org 99
select is(
  public.get_student_population_summary_v1(pg_temp.id(11)),
  jsonb_build_object(
    'organization_id', pg_temp.id(11),
    'active_student_count', 2,
    'total_pairs', 1,
    'pairs', jsonb_build_array(
      jsonb_build_object('program_code', 'BSIT', 'year_level', 1, 'active_student_count', 2)
    )
  ),
  'admin R2 org 11 summary'
);

select is(
  public.get_student_population_summary_v1(pg_temp.id(12)),
  jsonb_build_object(
    'organization_id', pg_temp.id(12),
    'active_student_count', 2,
    'total_pairs', 1,
    'pairs', jsonb_build_array(
      jsonb_build_object('program_code', 'BSCS', 'year_level', 1, 'active_student_count', 2)
    )
  ),
  'admin R2 can inspect inactive org configured population'
);

select is(
  public.get_student_population_summary_v1(pg_temp.id(13)),
  jsonb_build_object(
    'organization_id', pg_temp.id(13),
    'active_student_count', 0,
    'total_pairs', 0,
    'pairs', '[]'::jsonb
  ),
  'admin R2 empty population org returns zero counts and empty pairs'
);

select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(99))', '42501', 'Population summary unavailable', 'admin R2 unknown org denied');

-- R2 boundary validation
select throws_ok('select public.get_student_population_summary_v1(null, 0, 0)', '22023', 'Invalid population summary request', 'R2 limit 0 rejected');
select throws_ok('select public.get_student_population_summary_v1(null, 201, 0)', '22023', 'Invalid population summary request', 'R2 limit 201 rejected');
select throws_ok('select public.get_student_population_summary_v1(null, null, 0)', '22023', 'Invalid population summary request', 'R2 null limit rejected');
select throws_ok('select public.get_student_population_summary_v1(null, 100, -1)', '22023', 'Invalid population summary request', 'R2 negative offset rejected');
select throws_ok('select public.get_student_population_summary_v1(null, 100, null)', '22023', 'Invalid population summary request', 'R2 null offset rejected');

-- 8. Existing imports & set_organization_population_v2 remain intact and reflect in R1/R2
select is(
  public.import_student_identities(jsonb_build_array(
    jsonb_build_object(
      'student_id', '2024-0008',
      'full_name', 'Helen Imported',
      'program_code', 'BSBA',
      'year_level', 3,
      'institutional_email', 'helen.fictional@hnu.edu.ph'
    )
  )),
  1,
  'existing import_student_identities still works'
);

select is(
  (public.get_student_population_summary_v1(pg_temp.id(10))->'pairs'->0->>'active_student_count')::int,
  1,
  'R2 reflects newly imported active student in previously zero-active pair BSBA-3'
);

select is(
  (public.set_organization_population_v2(pg_temp.id(13), '[{"program_code":"BSBA","year_level":3},{"program_code":"BSED","year_level":1}]'::jsonb)->'pairs'),
  '[{"program_code":"BSBA","year_level":3},{"program_code":"BSED","year_level":1}]'::jsonb,
  'existing set_organization_population_v2 still works'
);

select is(
  public.get_student_population_summary_v1(pg_temp.id(13)),
  jsonb_build_object(
    'organization_id', pg_temp.id(13),
    'active_student_count', 1,
    'total_pairs', 2,
    'pairs', jsonb_build_array(
      jsonb_build_object('program_code', 'BSBA', 'year_level', 3, 'active_student_count', 1),
      jsonb_build_object('program_code', 'BSED', 'year_level', 1, 'active_student_count', 0)
    )
  ),
  'R2 reflects updated org 13 population including zero-active BSED-1'
);

-- 9. Live revocation takes effect without JWT change
reset role;
delete from public.platform_admins where user_id = pg_temp.id(8);
update public.organization_memberships set active = false
  where organization_id = pg_temp.id(10) and user_id = pg_temp.id(2);

set local role authenticated;
select set_config('request.jwt.claim.sub', pg_temp.id(8)::text, true);
select throws_ok('select public.list_institutional_students_v1()', '42501', 'Roster unavailable', 'revoked admin immediately denied R1');
select throws_ok('select public.get_student_population_summary_v1(null)', '42501', 'Population summary unavailable', 'revoked admin immediately denied R2 institutional');

select set_config('request.jwt.claim.sub', pg_temp.id(2)::text, true);
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(10))', '42501', 'Population summary unavailable', 'deactivated head immediately denied R2');

-- 10. Event preview, freeze, and historical integrity
-- R2 reflects live active roster counts, independent of frozen event rosters.
reset role;
insert into offline_b1_private.entry_enabled_organizations(organization_id) values (pg_temp.id(11));
insert into offline_b1_private.a2_enabled_organizations(organization_id) values (pg_temp.id(11));
-- Link org 11 Head (user 4) to a synthetic student so A2 officer resolution passes
insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email)
values ('2024-0009', 'Head Org B', 'BSIT', 1, true, 'roster-read-fictional-4@hnu.edu.ph');
insert into public.profiles(user_id, student_id) values (pg_temp.id(4), '2024-0009');

set local role authenticated;
select set_config('request.jwt.claim.sub', pg_temp.id(4)::text, true);
select set_config('pg_temp.ev_id', (
  public.create_event_obligations_v2(
    pg_temp.id(11),
    pg_temp.id(200),
    'Synthetic A2 Event',
    '2090-02-01 09:00Z'::timestamptz,
    '2090-02-01 11:00Z'::timestamptz,
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb
  )->>'event_id'
), true);

select ok(
  (public.save_event_checkpoint_obligations_v2(
    current_setting('pg_temp.ev_id')::uuid,
    pg_temp.id(201),
    'create',
    'Check In',
    'IN',
    '2090-02-01 09:00Z'::timestamptz,
    '2090-02-01 10:00Z'::timestamptz,
    0,
    true, 5000,
    false, 0
  )->>'checkpoint_id') is not null,
  'A2 checkpoint setup works alongside R1/R2'
);

select set_config('pg_temp.preview_token', (
  public.preview_event_obligations_v2(current_setting('pg_temp.ev_id')::uuid)->>'preview_token'
), true);

select is(
  (public.freeze_event_obligations_v2(
    current_setting('pg_temp.ev_id')::uuid,
    current_setting('pg_temp.preview_token')
  )->>'roster_count')::int,
  2,
  'A2 freeze succeeds with 2 regular BSIT-1 students (officer excluded by disabled mode)'
);

-- R2 for org 11 counts all 3 active BSIT-1 students (including the officer), not just event-eligible regular students
select is(
  (public.get_student_population_summary_v1(pg_temp.id(11))->>'active_student_count')::int,
  3,
  'R2 counts active roster population (3), distinct from event-eligible frozen roster (2)'
);

-- Deactivating a student changes live R2 count without altering frozen event_roster
reset role;
update public.students set active = false where student_id = '2024-0004';

set local role authenticated;
select set_config('request.jwt.claim.sub', pg_temp.id(4)::text, true);
select is(
  (public.get_student_population_summary_v1(pg_temp.id(11))->>'active_student_count')::int,
  2,
  'R2 reflects live deactivation immediately'
);
select is(
  (public.get_event_roster_obligations_v2(current_setting('pg_temp.ev_id')::uuid)->>'total')::int,
  2,
  'frozen A2 event roster remains completely unaffected by later roster deactivation'
);

-- 11. Closed-alpha admission boundary respected via hnu_verified_user()
reset role;
update public.organization_memberships set active = true
  where organization_id = pg_temp.id(10) and user_id = pg_temp.id(2);
update identity_private.admission set alpha_owner = pg_temp.id(1);

set local role authenticated;
select set_config('request.jwt.claim.sub', pg_temp.id(1)::text, true);
select is((public.list_institutional_students_v1()->>'total')::int, 9, 'closed-alpha owner retains R1');
select set_config('request.jwt.claim.sub', pg_temp.id(2)::text, true);
select throws_ok('select public.get_student_population_summary_v1(pg_temp.id(10))', '42501', 'Population summary unavailable', 'non-invited head denied under closed-alpha');

select * from finish();
rollback;
