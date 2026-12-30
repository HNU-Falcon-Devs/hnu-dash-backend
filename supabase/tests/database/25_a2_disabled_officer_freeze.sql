-- DASH-MVP-CRUNCH-001 (BE-14): A2 disabled officer mode allows freeze with unresolved officers
-- while preserving strict blocking when officer.mode IN ('all_eligible', 'selected') and preserving
-- resolved-officer non-fallback plus publication_grace preview-token invalidation.
begin;
select no_plan();
set local timezone='UTC';

insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) values
('a2d00000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000000','authenticated','authenticated','a2d-admin@hnu.edu.ph',now(),now(),now()),
('a2d00000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000000','authenticated','authenticated','a2d-head@hnu.edu.ph',now(),now(),now()),
('a2d00000-0000-4000-8000-000000000003','00000000-0000-4000-8000-000000000000','authenticated','authenticated','a2d-staff-unlinked@hnu.edu.ph',now(),now(),now()),
('a2d00000-0000-4000-8000-000000000004','00000000-0000-4000-8000-000000000000','authenticated','authenticated','a2d-shared-unverified@hnu.edu.ph',null,now(),now()),
('a2d00000-0000-4000-8000-000000000005','00000000-0000-4000-8000-000000000000','authenticated','authenticated','a2d-prof-nomatch@hnu.edu.ph',now(),now(),now()),
('a2d00000-0000-4000-8000-000000000006','00000000-0000-4000-8000-000000000000','authenticated','authenticated','a2d-resolved-staff@hnu.edu.ph',now(),now(),now());

insert into public.platform_admins(user_id) values('a2d00000-0000-4000-8000-000000000001');
insert into public.organizations(id,slug,name) values
('a2d10000-0000-4000-8000-000000000001','a2d-disabled-officer','A2D disabled officer synthetic');

insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
('a2d10000-0000-4000-8000-000000000001','a2d00000-0000-4000-8000-000000000002','leader','a2d00000-0000-4000-8000-000000000001'),
('a2d10000-0000-4000-8000-000000000001','a2d00000-0000-4000-8000-000000000003','staff','a2d00000-0000-4000-8000-000000000001'),
('a2d10000-0000-4000-8000-000000000001','a2d00000-0000-4000-8000-000000000004','staff','a2d00000-0000-4000-8000-000000000001'),
('a2d10000-0000-4000-8000-000000000001','a2d00000-0000-4000-8000-000000000005','staff','a2d00000-0000-4000-8000-000000000001'),
('a2d10000-0000-4000-8000-000000000001','a2d00000-0000-4000-8000-000000000006','staff','a2d00000-0000-4000-8000-000000000001');

insert into public.students(student_id,full_name,program_code,year_level,institutional_email) values
('A2D-REG-1','Regular One','BSIT',1,null),
('A2D-SHARED','Shared Email Student','BSIT',1,'a2d-shared-unverified@hnu.edu.ph'),
('A2D-PROF','Shared Profile Student','BSIT',1,null),
('A2D-RESOLVED','Resolved Staff Student','BSIT',1,'a2d-resolved-staff@hnu.edu.ph'),
('A2D-OUT','Outside Population','BSCS',2,null);

-- Unmatched staff membership pointing its profile row at an active regular student.
insert into public.profiles(user_id,student_id) values('a2d00000-0000-4000-8000-000000000005','A2D-PROF');

insert into offline_b1_private.entry_enabled_organizations values('a2d10000-0000-4000-8000-000000000001');
insert into offline_b1_private.a2_enabled_organizations values('a2d10000-0000-4000-8000-000000000001');
insert into offline_b1_private.a4_enabled_organizations values('a2d10000-0000-4000-8000-000000000001');

set local role authenticated;
select set_config('request.jwt.claim.sub','a2d00000-0000-4000-8000-000000000001',true);
select is(
  public.set_organization_population_v2(
    'a2d10000-0000-4000-8000-000000000001',
    '[{"program_code":"BSIT","year_level":1}]'::jsonb
  )->'pairs',
  '[{"program_code":"BSIT","year_level":1}]'::jsonb,
  'Admin sets BSIT-1 population'
);
reset role;

-- Link only the resolved staff member; Head and other staff remain unresolved.
set local role authenticated;
select set_config('request.jwt.claim.sub','a2d00000-0000-4000-8000-000000000006',true);
select is(public.onboard_student_identity()->>'status','linked','resolved staff self-links');
reset role;

-- Case 1: officer.mode = 'disabled' with unlinked active Head and unlinked Staff.
set local role authenticated;
select set_config('request.jwt.claim.sub','a2d00000-0000-4000-8000-000000000002',true);
select set_config(
  'a2d.ev_disabled',
  public.create_event_obligations_v2(
    'a2d10000-0000-4000-8000-000000000001',
    'a2d30000-0000-4000-8000-000000000001',
    'Disabled officer event',
    '2090-01-01T09:00:00Z',
    '2090-01-01T14:00:00Z',
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb
  )->>'event_id',
  true
);

-- Without checkpoints, unresolved count is still 0 but can_freeze remains false.
select is(
  (public.preview_event_obligations_v2(current_setting('a2d.ev_disabled')::uuid)->>'unresolved_officer_count')::int,
  0,
  'disabled mode reports zero unresolved officers before checkpoints'
);
select is(
  (public.preview_event_obligations_v2(current_setting('a2d.ev_disabled')::uuid)->>'can_freeze')::boolean,
  false,
  'disabled mode still blocks freeze without valid checkpoints'
);

select lives_ok($t$
  select public.save_event_checkpoint_obligations_v2(
    current_setting('a2d.ev_disabled')::uuid,
    'a2d40000-0000-4000-8000-000000000001',
    'create','Main IN','IN',
    '2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',
    1,true,5000,false,0
  )
$t$,'checkpoint saved for disabled-officer event');

select set_config('a2d.pv1', public.preview_event_obligations_v2(current_setting('a2d.ev_disabled')::uuid)::text, true);
select set_config('a2d.tok1', (current_setting('a2d.pv1')::jsonb)->>'preview_token', true);

select is(((current_setting('a2d.pv1')::jsonb)->>'can_freeze')::boolean, true, 'disabled mode preview ready to freeze');
select is(((current_setting('a2d.pv1')::jsonb)->>'unresolved_officer_count')::int, 0, 'disabled mode reports zero unresolved officers');
select is(((current_setting('a2d.pv1')::jsonb)->>'officer_count')::int, 0, 'disabled mode classifies zero officers');
select is(((current_setting('a2d.pv1')::jsonb)->>'regular_count')::int, 3, 'disabled mode includes regular plus students sharing unresolved officer email/profile');
select is(
  (select jsonb_agg(x->>'student_id' order by x->>'student_id')
   from jsonb_array_elements((current_setting('a2d.pv1')::jsonb)->'items') x),
  '["A2D-PROF","A2D-REG-1","A2D-SHARED"]'::jsonb,
  'disabled mode includes shared-email and shared-profile regular students and excludes resolved officer and outside population'
);
select ok(
  not exists(
    select 1 from jsonb_array_elements((current_setting('a2d.pv1')::jsonb)->'items') x
    where x->>'category'<>'regular'
  ),
  'disabled mode labels every participant regular'
);
select is(
  public.get_event_unresolved_officers_v2(current_setting('a2d.ev_disabled')::uuid, current_setting('a2d.tok1'))->>'total',
  '0',
  'disabled mode unresolved diagnostics total is zero'
);
select is(
  public.get_event_unresolved_officers_v2(current_setting('a2d.ev_disabled')::uuid, current_setting('a2d.tok1'))->'items',
  '[]'::jsonb,
  'disabled mode unresolved diagnostics items empty'
);

-- Verify publication_grace hash from 20261207101416 still invalidates stale preview token.
select is(
  public.set_event_publication_grace_v1(current_setting('a2d.ev_disabled')::uuid, 14, 1)->>'revision',
  '2',
  'publication grace updated to revision 2'
);
select throws_ok($t$
  select public.freeze_event_obligations_v2(current_setting('a2d.ev_disabled')::uuid, current_setting('a2d.tok1'))
$t$,'55000','Stale obligation preview','publication_grace change invalidates disabled-mode preview token');

select set_config('a2d.tok1b', public.preview_event_obligations_v2(current_setting('a2d.ev_disabled')::uuid)->>'preview_token', true);
select isnt(current_setting('a2d.tok1b'), current_setting('a2d.tok1'), 'refreshed preview token differs after grace change');
select is(
  (public.freeze_event_obligations_v2(current_setting('a2d.ev_disabled')::uuid, current_setting('a2d.tok1b'))->>'roster_count')::int,
  3,
  'disabled mode freezes cleanly with unlinked Head and Staff'
);
select is(
  (select count(*) from jsonb_array_elements(public.get_event_roster_obligations_v2(current_setting('a2d.ev_disabled')::uuid)->'items') x
   where x->>'category'='regular'),
  3::bigint,
  'frozen disabled-mode roster contains three regular participants'
);
select ok(
  (public.assign_event_staff_v2(current_setting('a2d.ev_disabled')::uuid, 'a2d00000-0000-4000-8000-000000000003')->>'assignment_id') is not null,
  'unlinked verified Staff can be assigned to event'
);
select is(
  public.open_event_v2(current_setting('a2d.ev_disabled')::uuid, true)->>'event_state',
  'OPEN',
  'disabled-mode event opens cleanly'
);

-- Case 2: officer.mode = 'all_eligible' still surfaces unresolved officers and blocks freeze.
select set_config(
  'a2d.ev_all',
  public.create_event_obligations_v2(
    'a2d10000-0000-4000-8000-000000000001',
    'a2d30000-0000-4000-8000-000000000002',
    'All eligible officers event',
    '2090-01-02T09:00:00Z',
    '2090-01-02T14:00:00Z',
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"all_eligible","pairs":[]}}'::jsonb
  )->>'event_id',
  true
);
select lives_ok($t$
  select public.save_event_checkpoint_obligations_v2(
    current_setting('a2d.ev_all')::uuid,
    'a2d40000-0000-4000-8000-000000000002',
    'create','Main IN','IN',
    '2090-01-02T10:00:00Z','2090-01-02T11:00:00Z',
    1,true,5000,true,10000
  )
$t$,'checkpoint saved for all_eligible event');

select set_config('a2d.pv_all', public.preview_event_obligations_v2(current_setting('a2d.ev_all')::uuid)::text, true);
select set_config('a2d.tok_all', (current_setting('a2d.pv_all')::jsonb)->>'preview_token', true);

select is(((current_setting('a2d.pv_all')::jsonb)->>'can_freeze')::boolean, false, 'all_eligible blocked by unresolved officers');
select is(((current_setting('a2d.pv_all')::jsonb)->>'unresolved_officer_count')::int, 4, 'all_eligible reports all four unresolved officers');
select is(((current_setting('a2d.pv_all')::jsonb)->>'officer_count')::int, 1, 'all_eligible includes resolved officer');
select is(((current_setting('a2d.pv_all')::jsonb)->>'regular_count')::int, 1, 'all_eligible excludes students matching unresolved officers');
select is(
  public.get_event_unresolved_officers_v2(current_setting('a2d.ev_all')::uuid, current_setting('a2d.tok_all'))->>'total',
  '4',
  'all_eligible unresolved diagnostics reports four rows'
);
select is(
  (select jsonb_agg(x->>'user_id' order by x->>'user_id')
   from jsonb_array_elements(public.get_event_unresolved_officers_v2(current_setting('a2d.ev_all')::uuid, current_setting('a2d.tok_all'))->'items') x),
  '["a2d00000-0000-4000-8000-000000000002","a2d00000-0000-4000-8000-000000000003","a2d00000-0000-4000-8000-000000000004","a2d00000-0000-4000-8000-000000000005"]'::jsonb,
  'all_eligible diagnostics identifies exact unresolved memberships'
);
select throws_ok($t$
  select public.freeze_event_obligations_v2(current_setting('a2d.ev_all')::uuid, current_setting('a2d.tok_all'))
$t$,'22023',null,'all_eligible freeze still rejected with unresolved officers');

-- Case 3: officer.mode = 'selected' still surfaces unresolved officers and blocks freeze.
select set_config(
  'a2d.ev_sel',
  public.create_event_obligations_v2(
    'a2d10000-0000-4000-8000-000000000001',
    'a2d30000-0000-4000-8000-000000000003',
    'Selected officers event',
    '2090-01-03T09:00:00Z',
    '2090-01-03T14:00:00Z',
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]}}'::jsonb
  )->>'event_id',
  true
);
select lives_ok($t$
  select public.save_event_checkpoint_obligations_v2(
    current_setting('a2d.ev_sel')::uuid,
    'a2d40000-0000-4000-8000-000000000003',
    'create','Main IN','IN',
    '2090-01-03T10:00:00Z','2090-01-03T11:00:00Z',
    1,true,5000,true,10000
  )
$t$,'checkpoint saved for selected-officer event');

select set_config('a2d.pv_sel', public.preview_event_obligations_v2(current_setting('a2d.ev_sel')::uuid)::text, true);
select set_config('a2d.tok_sel', (current_setting('a2d.pv_sel')::jsonb)->>'preview_token', true);

select is(((current_setting('a2d.pv_sel')::jsonb)->>'can_freeze')::boolean, false, 'selected mode blocked by unresolved officers');
select is(((current_setting('a2d.pv_sel')::jsonb)->>'unresolved_officer_count')::int, 4, 'selected mode reports all four unresolved officers');
select is(
  public.get_event_unresolved_officers_v2(current_setting('a2d.ev_sel')::uuid, current_setting('a2d.tok_sel'))->>'total',
  '4',
  'selected mode unresolved diagnostics reports four rows'
);
select throws_ok($t$
  select public.freeze_event_obligations_v2(current_setting('a2d.ev_sel')::uuid, current_setting('a2d.tok_sel'))
$t$,'22023',null,'selected mode freeze still rejected with unresolved officers');

reset role;
select * from finish();
rollback;
