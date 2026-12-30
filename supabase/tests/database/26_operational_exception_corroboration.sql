-- BE-22: Operational exception corroboration categories alongside retained
-- synthetic categories on offline_b1_private.reviews_v2 and
-- public.review_offline_capture_v2.
-- Runs in a rolled-back pgTAP transaction with synthetic fixtures only.
begin;
select no_plan();
set local timezone = 'UTC';

select set_config(
  'be22.anchor',
  to_char(date_trunc('second', clock_timestamp()) - interval '10 minutes', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
  true
);

-- 1. Schema & ACL checks.
select is(
  (select count(*)
   from pg_catalog.pg_constraint c
   where c.conrelid = 'offline_b1_private.reviews_v2'::regclass
     and c.contype = 'c'
     and pg_catalog.pg_get_constraintdef(c.oid) like '%basis_category%'),
  1::bigint,
  'exactly one approval-basis CHECK constraint exists on offline_b1_private.reviews_v2'
);
select ok(
  exists (
    select 1
    from pg_catalog.pg_constraint c
    where c.conrelid = 'offline_b1_private.reviews_v2'::regclass
      and c.conname = 'reviews_v2_approval_basis_check'
      and c.contype = 'c'
  ),
  'named constraint reviews_v2_approval_basis_check exists'
);
select ok(
  has_function_privilege(
    'authenticated',
    'public.review_offline_capture_v2(uuid,uuid,text,text,text,text,timestamptz)',
    'EXECUTE'
  )
  and not has_function_privilege(
    'anon',
    'public.review_offline_capture_v2(uuid,uuid,text,text,text,text,timestamptz)',
    'EXECUTE'
  )
  and not has_function_privilege(
    'service_role',
    'public.review_offline_capture_v2(uuid,uuid,text,text,text,text,timestamptz)',
    'EXECUTE'
  ),
  'review_offline_capture_v2 ACLs restrict execute to authenticated only'
);

-- 2. Fixture setup: sealed policy-v2 event with 5 unresolved exception claims.
insert into auth.users(id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at) values
  ('e2200000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'be22-admin@hnu.edu.ph', now(), now(), now()),
  ('e2200000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'be22-leader@hnu.edu.ph', now(), now(), now()),
  ('e2200000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'be22-staff@hnu.edu.ph', now(), now(), now());

insert into public.platform_admins(user_id) values
  ('e2200000-0000-4000-8000-000000000001');

insert into public.organizations(id, slug, name) values
  ('e2100000-0000-4000-8000-000000000001', 'be22-test-org', 'BE22 Test Org');

insert into public.organization_memberships(organization_id, user_id, role, active, granted_by) values
  ('e2100000-0000-4000-8000-000000000001', 'e2200000-0000-4000-8000-000000000002', 'leader', true, 'e2200000-0000-4000-8000-000000000001'),
  ('e2100000-0000-4000-8000-000000000001', 'e2200000-0000-4000-8000-000000000003', 'staff', true, 'e2200000-0000-4000-8000-000000000001');

insert into public.students(student_id, full_name, program_code, year_level) values
  ('BE22-STU-001', 'BE22 Student One', 'BSIT', 1),
  ('BE22-STU-002', 'BE22 Student Two', 'BSIT', 2),
  ('BE22-STU-003', 'BE22 Student Three', 'BSIT', 3),
  ('BE22-STU-004', 'BE22 Student Four', 'BSIT', 4),
  ('BE22-STU-005', 'BE22 Student Five', 'BSIT', 1);

select set_config('request.jwt.claim.sub', 'e2200000-0000-4000-8000-000000000001', true);

insert into public.events(id, organization_id, created_by, title, starts_at, ends_at, policy_version)
values (
  'e2300000-0000-4000-8000-000000000001',
  'e2100000-0000-4000-8000-000000000001',
  'e2200000-0000-4000-8000-000000000001',
  'BE22 Exception Review Fixture',
  (current_setting('be22.anchor')::timestamptz) - interval '60 seconds',
  (current_setting('be22.anchor')::timestamptz) + interval '180 seconds',
  2
);

insert into public.event_checkpoints(id, event_id, label, direction, opens_at, closes_at, sort_order)
values (
  'e2400000-0000-4000-8000-000000000001',
  'e2300000-0000-4000-8000-000000000001',
  'Main Entrance IN',
  'IN',
  (current_setting('be22.anchor')::timestamptz) + interval '10 seconds',
  (current_setting('be22.anchor')::timestamptz) + interval '80 seconds',
  1
);

insert into public.event_roster(event_id, student_id, student_name, program_code, year_level, frozen_at)
select
  'e2300000-0000-4000-8000-000000000001',
  student_id,
  full_name,
  program_code,
  year_level,
  (current_setting('be22.anchor')::timestamptz) - interval '30 seconds'
from public.students
where student_id like 'BE22-STU-%';

update public.events
set roster_frozen_at = (current_setting('be22.anchor')::timestamptz) - interval '30 seconds'
where id = 'e2300000-0000-4000-8000-000000000001';

insert into public.event_staff(id, event_id, staff_user_id, assigned_at, assigned_by)
values (
  'e2500000-0000-4000-8000-000000000001',
  'e2300000-0000-4000-8000-000000000001',
  'e2200000-0000-4000-8000-000000000003',
  (current_setting('be22.anchor')::timestamptz) - interval '20 seconds',
  'e2200000-0000-4000-8000-000000000001'
);

insert into offline_b1_private.preparations(id, request_id, event_id, assignment_id, staff_user_id, issued_at, context)
values (
  'e2600000-0000-4000-8000-000000000001',
  'e2800000-0000-4000-8000-000000000001',
  'e2300000-0000-4000-8000-000000000001',
  'e2500000-0000-4000-8000-000000000001',
  'e2200000-0000-4000-8000-000000000003',
  current_setting('be22.anchor')::timestamptz,
  '{}'::jsonb
);

update public.events
set state = 'OPEN',
    opened_at = (current_setting('be22.anchor')::timestamptz) + interval '3 seconds'
where id = 'e2300000-0000-4000-8000-000000000001';

insert into offline_b1_private.closures(event_id, request_id, closed_at, closed_by, reason, overlap_acknowledged, normalized_windows, initial_deadline)
values (
  'e2300000-0000-4000-8000-000000000001',
  'e2900000-0000-4000-8000-000000000001',
  (current_setting('be22.anchor')::timestamptz) + interval '100 seconds',
  'e2200000-0000-4000-8000-000000000002',
  'be22 test closure',
  false,
  jsonb_build_array(
    jsonb_build_object(
      'checkpoint_id', 'e2400000-0000-4000-8000-000000000001',
      'opens_at', (current_setting('be22.anchor')::timestamptz) + interval '5 seconds',
      'closes_at', (current_setting('be22.anchor')::timestamptz) + interval '90 seconds'
    )
  ),
  (current_setting('be22.anchor')::timestamptz) + interval '100 seconds' + interval '24 hours'
);

insert into offline_b1_private.effective_windows(event_id, checkpoint_id, opens_at, closes_at)
values (
  'e2300000-0000-4000-8000-000000000001',
  'e2400000-0000-4000-8000-000000000001',
  (current_setting('be22.anchor')::timestamptz) + interval '5 seconds',
  (current_setting('be22.anchor')::timestamptz) + interval '90 seconds'
);

update public.events
set state = 'SYNCING',
    closed_at = (current_setting('be22.anchor')::timestamptz) + interval '100 seconds',
    closed_by = 'e2200000-0000-4000-8000-000000000002',
    sync_deadline = (current_setting('be22.anchor')::timestamptz) + interval '100 seconds' + interval '24 hours'
where id = 'e2300000-0000-4000-8000-000000000001';

insert into offline_b1_private.claims_v2(
  capture_id, preparation_id, event_id, checkpoint_id, student_id, clock_payload,
  received_at, hard_start, hard_end, plausible_start, plausible_end,
  initial_disposition, timing_basis, validated_capture_at
)
select
  ('e2700000-0000-4000-8000-00000000000' || n)::uuid,
  'e2600000-0000-4000-8000-000000000001',
  'e2300000-0000-4000-8000-000000000001',
  'e2400000-0000-4000-8000-000000000001',
  'BE22-STU-00' || n,
  '{}'::jsonb,
  (current_setting('be22.anchor')::timestamptz) + interval '120 seconds',
  (current_setting('be22.anchor')::timestamptz) + interval '5 seconds',
  (current_setting('be22.anchor')::timestamptz) + interval '90 seconds',
  null,
  null,
  'exception',
  'anomaly',
  null
from generate_series(1, 5) as n;

insert into offline_b1_private.accounting_v2(preparation_id, disposition, uploaded_count, declared_count, reason, accounted_at, accounted_by)
values (
  'e2600000-0000-4000-8000-000000000001',
  'completed',
  5,
  5,
  null,
  (current_setting('be22.anchor')::timestamptz) + interval '130 seconds',
  'e2200000-0000-4000-8000-000000000003'
);

insert into public.offline_upload_seals(event_id, sealed_at, sealed_by)
values (
  'e2300000-0000-4000-8000-000000000001',
  (current_setting('be22.anchor')::timestamptz) + interval '140 seconds',
  'e2200000-0000-4000-8000-000000000002'
);

insert into offline_b1_private.seals_v2(event_id, early, unused_assignments, acknowledged_unused, reason)
values (
  'e2300000-0000-4000-8000-000000000001',
  true,
  0,
  false,
  'be22 test seal'
);

-- 3. Exercise review_offline_capture_v2 as authenticated owning leader.
set local role authenticated;
select set_config('request.jwt.claim.sub', 'e2200000-0000-4000-8000-000000000002', true);

-- 3a. Negative validation checks on capture 1 (leaves capture 1 unadjudicated).
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref whitespace','organizer_observation','gate log 01',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'operational reference with whitespace rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref empty','organizer_observation','',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'empty operational reference rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref short','organizer_observation','a',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'single-character operational reference rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref null','organizer_observation',null,(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'null operational reference rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref leading dash','organizer_observation','-gate-log-01',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'operational reference with leading hyphen rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref leading colon','event_record',':sheet-01',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'operational reference with leading colon rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref leading slash','event_record','/sheet-01',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'operational reference with leading slash rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref too long','event_record',repeat('a',129),(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'operational reference longer than 128 chars rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','bad ref newline','organizer_observation',E'gate-log:01\n',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'operational reference with trailing newline rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','unknown category','manual_override','gate-log:2026-12-31-01',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'unknown corroboration category rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','synthetic category non-synthetic ref','synthetic_event_record','gate-log:2026-12-31-01',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'synthetic_event_record still rejects non-synthetic reference'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','synthetic obs non-synthetic ref','synthetic_organizer_observation','obs/main-entrance-1',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'synthetic_organizer_observation still rejects non-synthetic reference'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','synthetic ref slash','synthetic_event_record','synthetic:bad/slash',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'synthetic_event_record still rejects slash inside synthetic reference'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','reject','reject with category','organizer_observation',null,null)$t$,
  '22023', null, 'reject decision with non-null basis_category rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','reject','reject with ref',null,'gate-log:2026-12-31-01',null)$t$,
  '22023', null, 'reject decision with non-null basis_reference rejected'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','reject','reject with timestamp',null,null,(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '22023', null, 'reject decision with non-null validated_capture_at rejected'
);

-- 3b. Approve capture 1 with organizer_observation + gate-log:2026-12-31-01, then replay & conflict.
select set_config(
  'be22.op1',
  public.review_offline_capture_v2(
    'e2300000-0000-4000-8000-000000000001',
    'e2700000-0000-4000-8000-000000000001',
    'approve',
    'Officer verified at gate log',
    'organizer_observation',
    'gate-log:2026-12-31-01',
    (current_setting('be22.anchor')::timestamptz) + interval '25 seconds'
  )::text,
  true
);
select ok(
  (current_setting('be22.op1')::jsonb->>'decision') = 'approve'
  and (current_setting('be22.op1')::jsonb->>'basis_category') = 'organizer_observation'
  and (current_setting('be22.op1')::jsonb->>'basis_reference') = 'gate-log:2026-12-31-01'
  and not (current_setting('be22.op1')::jsonb->>'replayed')::boolean,
  'approve with organizer_observation succeeds'
);
select set_config(
  'be22.op1_replay',
  public.review_offline_capture_v2(
    'e2300000-0000-4000-8000-000000000001',
    'e2700000-0000-4000-8000-000000000001',
    'approve',
    'Officer verified at gate log',
    'organizer_observation',
    'gate-log:2026-12-31-01',
    (current_setting('be22.anchor')::timestamptz) + interval '25 seconds'
  )::text,
  true
);
select ok(
  (current_setting('be22.op1_replay')::jsonb->>'replayed')::boolean
  and (current_setting('be22.op1_replay')::jsonb - 'replayed') = (current_setting('be22.op1')::jsonb - 'replayed'),
  'operational approval replays idempotently'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','approve','Officer verified at gate log','event_record','xmas-party/sheet-02',(current_setting('be22.anchor')::timestamptz)+interval '25 seconds')$t$,
  '23505', null, 'conflicting category/reference replay throws 23505'
);
select throws_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000001','reject','Officer verified at gate log',null,null,null)$t$,
  '23505', null, 'conflicting decision replay throws 23505'
);

-- 3c. Approve capture 2 with event_record + xmas-party/sheet-02.
select set_config(
  'be22.op2',
  public.review_offline_capture_v2(
    'e2300000-0000-4000-8000-000000000001',
    'e2700000-0000-4000-8000-000000000002',
    'approve',
    'Corroborated with sign-in sheet',
    'event_record',
    'xmas-party/sheet-02',
    (current_setting('be22.anchor')::timestamptz) + interval '30 seconds'
  )::text,
  true
);
select ok(
  (current_setting('be22.op2')::jsonb->>'decision') = 'approve'
  and (current_setting('be22.op2')::jsonb->>'basis_category') = 'event_record'
  and (current_setting('be22.op2')::jsonb->>'basis_reference') = 'xmas-party/sheet-02'
  and not (current_setting('be22.op2')::jsonb->>'replayed')::boolean,
  'approve with event_record succeeds'
);

-- 3d. Approve capture 3 with synthetic_event_record + synthetic:ok-1.
select set_config(
  'be22.syn3',
  public.review_offline_capture_v2(
    'e2300000-0000-4000-8000-000000000001',
    'e2700000-0000-4000-8000-000000000003',
    'approve',
    'Synthetic corroboration retained',
    'synthetic_event_record',
    'synthetic:ok-1',
    (current_setting('be22.anchor')::timestamptz) + interval '35 seconds'
  )::text,
  true
);
select ok(
  (current_setting('be22.syn3')::jsonb->>'decision') = 'approve'
  and (current_setting('be22.syn3')::jsonb->>'basis_category') = 'synthetic_event_record'
  and (current_setting('be22.syn3')::jsonb->>'basis_reference') = 'synthetic:ok-1'
  and not (current_setting('be22.syn3')::jsonb->>'replayed')::boolean,
  'synthetic_event_record with valid synthetic: reference still succeeds'
);

-- 3e. Reject capture 4 cleanly with null basis.
select lives_ok(
  $t$select public.review_offline_capture_v2('e2300000-0000-4000-8000-000000000001','e2700000-0000-4000-8000-000000000004','reject','Unverified exception',null,null,null)$t$,
  'reject with null basis succeeds'
);

reset role;

-- 4. Direct persistence, resolved view, and table CHECK constraint assertions (capture 5 unadjudicated).
select ok(
  exists (
    select 1 from offline_b1_private.reviews_v2
    where capture_id = 'e2700000-0000-4000-8000-000000000001'
      and decision = 'approve'
      and basis_category = 'organizer_observation'
      and basis_reference = 'gate-log:2026-12-31-01'
  )
  and exists (
    select 1 from offline_b1_private.reviews_v2
    where capture_id = 'e2700000-0000-4000-8000-000000000002'
      and decision = 'approve'
      and basis_category = 'event_record'
      and basis_reference = 'xmas-party/sheet-02'
  )
  and exists (
    select 1 from offline_b1_private.reviews_v2
    where capture_id = 'e2700000-0000-4000-8000-000000000003'
      and decision = 'approve'
      and basis_category = 'synthetic_event_record'
      and basis_reference = 'synthetic:ok-1'
  ),
  'approved operational and synthetic reviews persist accurately in reviews_v2'
);
select ok(
  exists (
    select 1 from offline_b1_private.resolved_v2
    where capture_id = 'e2700000-0000-4000-8000-000000000001'
      and disposition = 'eligible'
      and normalized_at is not null
  ),
  'approved operational exception resolves as eligible with normalized_at in resolved_v2'
);
select throws_ok(
  $t$insert into offline_b1_private.reviews_v2(capture_id,decision,reason,basis_category,basis_reference,validated_capture_at,reviewed_at,reviewed_by)
     values('e2700000-0000-4000-8000-000000000005','approve','direct bad synthetic','synthetic_event_record','gate-log:2026-12-31-01',(current_setting('be22.anchor')::timestamptz)+interval '40 seconds',clock_timestamp(),'e2200000-0000-4000-8000-000000000002')$t$,
  '23514', null, 'table CHECK constraint enforces synthetic prefix for synthetic categories'
);
select throws_ok(
  $t$insert into offline_b1_private.reviews_v2(capture_id,decision,reason,basis_category,basis_reference,validated_capture_at,reviewed_at,reviewed_by)
     values('e2700000-0000-4000-8000-000000000005','approve','direct bad operational','organizer_observation','bad ref',(current_setting('be22.anchor')::timestamptz)+interval '40 seconds',clock_timestamp(),'e2200000-0000-4000-8000-000000000002')$t$,
  '23514', null, 'table CHECK constraint rejects malformed operational reference'
);

select * from finish();
rollback;
