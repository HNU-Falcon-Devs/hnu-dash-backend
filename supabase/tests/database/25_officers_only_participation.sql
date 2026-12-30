-- DASH-MVP-CRUNCH-R1: qualify the real officers-only A2 event workflow under approved owner policy.
-- Verifies:
--   1. Ordinary Platform Admin org creation auto-admits Entry-B and A2 (Track A).
--   2. Student import + self-onboarding + staff invitation activation onboard officers cleanly.
--   3. Unresolved active officers fail closed (SQLSTATE 22023) in both officers-only
--      (regular=disabled, officer=all_eligible) and regular-only (officer=disabled) events
--      with zero silent reclassification.
--   4. Resolved officers-only freeze locks exact rows in offline_b1_private.a2_participants
--      for both officer.mode='all_eligible' and officer.mode='selected' (by program/year pair),
--      excluding non-officer regular students in the same population.
--   5. Full officers-only lifecycle (assign -> prepare -> open -> close -> submit -> complete
--      -> seal -> review -> confirm -> finalize -> read results) completes with exact outcomes.
begin;
select plan(52);
set local timezone = 'UTC';

create function pg_temp.id(n int) returns uuid language sql immutable as $$
  select ('a2f90000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid
$$;
create function pg_temp.mail(n int) returns text language sql immutable as $$
  select 'r1-officer-' || n || '@hnu.edu.ph'
$$;
create function pg_temp.login(n int) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', pg_temp.id(n)::text, true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object(
      'sub', pg_temp.id(n),
      'session_id', pg_temp.id(n + 100),
      'email', pg_temp.mail(n)
    )::text,
    true
  );
end;
$$;

-- Synthetic actors: 1 = Platform Admin, 2 = Org Head (leader), 3 = Staff officer, 4 = Regular non-officer.
insert into auth.users(id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at)
select pg_temp.id(n), '00000000-0000-4000-8000-000000000000', 'authenticated', 'authenticated',
       pg_temp.mail(n), now(), now(), now()
from generate_series(1, 4) n;

insert into auth.identities(user_id, provider, provider_id, identity_data)
select pg_temp.id(n), 'google', pg_temp.id(n)::text,
       jsonb_build_object('email', pg_temp.mail(n), 'email_verified', true)
from generate_series(1, 4) n;

insert into auth.sessions(id, user_id)
select pg_temp.id(n + 100), pg_temp.id(n)
from generate_series(1, 4) n;

insert into auth.mfa_amr_claims(id, session_id, authentication_method, created_at, updated_at)
select gen_random_uuid(), pg_temp.id(n + 100), 'oauth', now(), now()
from generate_series(1, 4) n;

insert into public.platform_admins(user_id) values (pg_temp.id(1));

-- 1. Ordinary Platform Admin org creation atomically admits Entry-B and A2.
set local role authenticated;
select pg_temp.login(1);

with created as (
  insert into public.organizations(slug, name)
  values ('r1-officers-only-org', 'R1 Officers Only Synthetic Org')
  returning id
)
select set_config('r1.org_id', id::text, true) from created;

select is(
  (public.list_managed_events_obligations_v2(current_setting('r1.org_id')::uuid)->>'creation_enabled')::boolean,
  true,
  'Platform Admin org creation auto-admits A2 creation'
);
select is(
  (public.list_managed_events_v2(current_setting('r1.org_id')::uuid)->>'creation_enabled')::boolean,
  true,
  'Platform Admin org creation auto-admits Entry-B creation'
);

-- Configure organization population (BSIT-1 and BSIT-3).
select is(
  public.set_organization_population_v2(
    current_setting('r1.org_id')::uuid,
    '[{"program_code":"BSIT","year_level":1},{"program_code":"BSIT","year_level":3}]'::jsonb
  )->'pairs',
  '[{"program_code":"BSIT","year_level":1},{"program_code":"BSIT","year_level":3}]'::jsonb,
  'Admin sets organization obligation population'
);

-- Import student identities for Head (BSIT-3), Staff (BSIT-1), and non-officer regular student (BSIT-1).
select is(
  public.import_student_identities(
    jsonb_build_array(
      jsonb_build_object(
        'student_id', 'R1-HEAD',
        'full_name', 'R1 Head Officer',
        'program_code', 'BSIT',
        'year_level', 3,
        'institutional_email', pg_temp.mail(2)
      ),
      jsonb_build_object(
        'student_id', 'R1-STAFF',
        'full_name', 'R1 Staff Officer',
        'program_code', 'BSIT',
        'year_level', 1,
        'institutional_email', pg_temp.mail(3)
      ),
      jsonb_build_object(
        'student_id', 'R1-REG',
        'full_name', 'R1 Regular Student',
        'program_code', 'BSIT',
        'year_level', 1,
        'institutional_email', pg_temp.mail(4)
      )
    )
  ),
  3,
  'Admin imports student identities for Head, Staff, and regular student'
);
reset role;

-- Grant initial Head (leader) membership; Staff will onboard via invitation flow.
insert into public.organization_memberships(organization_id, user_id, role, granted_by)
values (current_setting('r1.org_id')::uuid, pg_temp.id(2), 'leader', pg_temp.id(1));

-- Head self-links student identity and issues a Staff invitation.
set local role authenticated;
select pg_temp.login(2);
select is(public.onboard_student_identity()->>'status', 'linked', 'Head links student identity via A1a');
select is(
  public.issue_staff_invitation(
    current_setting('r1.org_id')::uuid,
    pg_temp.id(201),
    pg_temp.mail(3),
    '{}'::uuid[]
  )->>'status',
  'pending',
  'Head issues pending staff invitation'
);

-- Staff activates invitation via verified Google OAuth session, BEFORE linking student profile.
select pg_temp.login(3);
select is(
  public.activate_staff_invitations()->>'activated',
  '1',
  'Staff activates invitation without auto-linking student profile'
);

-- Event window encloses clock_timestamp() so close_event_v2 + review_offline_capture_v2 satisfy hard bounds.
select set_config('r1.starts_at', (clock_timestamp() - interval '1 hour')::text, true);
select set_config('r1.ends_at', (clock_timestamp() + interval '1 hour')::text, true);

-- 2. Unresolved active officer safeguard (zero silent reclassification).
select pg_temp.login(2);

-- 2a. Officers-only event (regular=disabled, officer=all_eligible) with Staff still unlinked.
select set_config(
  'r1.ev1',
  public.create_event_obligations_v2(
    current_setting('r1.org_id')::uuid,
    pg_temp.id(301),
    'R1 Christmas Party Officers Only',
    current_setting('r1.starts_at')::timestamptz,
    current_setting('r1.ends_at')::timestamptz,
    '{"regular":{"mode":"disabled","pairs":[]},"officer":{"mode":"all_eligible","pairs":[]}}'::jsonb
  )->>'event_id',
  true
);
select lives_ok(
  format(
    $t$select public.save_event_checkpoint_obligations_v2(%L::uuid, %L::uuid, 'create', 'Morning IN', 'IN', %L::timestamptz, %L::timestamptz, 1, false, 0, true, 5000)$t$,
    current_setting('r1.ev1'), pg_temp.id(401), current_setting('r1.starts_at'), current_setting('r1.ends_at')
  ),
  'checkpoint 1 saved on officers-only event'
);
select lives_ok(
  format(
    $t$select public.save_event_checkpoint_obligations_v2(%L::uuid, %L::uuid, 'create', 'Afternoon OUT', 'OUT', %L::timestamptz, %L::timestamptz, 2, false, 0, true, 5000)$t$,
    current_setting('r1.ev1'), pg_temp.id(402), current_setting('r1.starts_at'), current_setting('r1.ends_at')
  ),
  'checkpoint 2 saved on officers-only event'
);

select set_config('r1.pv1_unresolved', public.preview_event_obligations_v2(current_setting('r1.ev1')::uuid)::text, true);
select set_config('r1.tok1_unresolved', (current_setting('r1.pv1_unresolved')::jsonb)->>'preview_token', true);

select is(((current_setting('r1.pv1_unresolved')::jsonb)->>'can_freeze')::boolean, false,
  'officers-only preview blocked while active Staff officer is unlinked');
select is(((current_setting('r1.pv1_unresolved')::jsonb)->>'unresolved_officer_count')::int, 1,
  'officers-only preview reports 1 unresolved officer');
select is(((current_setting('r1.pv1_unresolved')::jsonb)->>'regular_count')::int, 0,
  'officers-only preview has 0 regular participants');
select is(((current_setting('r1.pv1_unresolved')::jsonb)->>'officer_count')::int, 1,
  'officers-only preview includes only resolved Head before Staff links');
select is(
  public.get_event_unresolved_officers_v2(current_setting('r1.ev1')::uuid, current_setting('r1.tok1_unresolved'))->'items',
  jsonb_build_array(
    jsonb_build_object('user_id', pg_temp.id(3)::text, 'reason', 'unlinked_or_conflicting_profile')
  ),
  'officers-only diagnostic surfaces exact unlinked Staff reason'
);
select throws_ok(
  format($t$select public.freeze_event_obligations_v2(%L::uuid, %L)$t$, current_setting('r1.ev1'), current_setting('r1.tok1_unresolved')),
  '22023',
  null,
  'officers-only freeze fails closed (22023) while active Staff officer is unlinked'
);

-- 2b. Regular-only event (officer=disabled) while Staff is STILL unlinked:
--     must STILL block freeze and NEVER silently reclassify R1-STAFF as regular.
select set_config(
  'r1.ev_reg',
  public.create_event_obligations_v2(
    current_setting('r1.org_id')::uuid,
    pg_temp.id(302),
    'R1 Regular Only Safeguard Check',
    current_setting('r1.starts_at')::timestamptz,
    current_setting('r1.ends_at')::timestamptz,
    '{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb
  )->>'event_id',
  true
);
select lives_ok(
  format(
    $t$select public.save_event_checkpoint_obligations_v2(%L::uuid, %L::uuid, 'create', 'Regular IN', 'IN', %L::timestamptz, %L::timestamptz, 1, true, 5000, false, 0)$t$,
    current_setting('r1.ev_reg'), pg_temp.id(403), current_setting('r1.starts_at'), current_setting('r1.ends_at')
  ),
  'checkpoint saved on regular-only safeguard event'
);

select set_config('r1.pv_reg', public.preview_event_obligations_v2(current_setting('r1.ev_reg')::uuid)::text, true);
select set_config('r1.tok_reg', (current_setting('r1.pv_reg')::jsonb)->>'preview_token', true);

select is(((current_setting('r1.pv_reg')::jsonb)->>'can_freeze')::boolean, false,
  'regular-only (officer=disabled) preview STILL blocked by unresolved active officer');
select is(((current_setting('r1.pv_reg')::jsonb)->>'unresolved_officer_count')::int, 1,
  'regular-only (officer=disabled) preview STILL reports 1 unresolved officer');
select is(((current_setting('r1.pv_reg')::jsonb)->>'officer_count')::int, 0,
  'regular-only (officer=disabled) preview has 0 officers');
select is(
  (select jsonb_agg(x->>'student_id' order by x->>'student_id')
   from jsonb_array_elements((current_setting('r1.pv_reg')::jsonb)->'items') x),
  '["R1-REG"]'::jsonb,
  'unlinked student officer R1-STAFF is NOT silently reclassified as regular'
);
select is(
  public.get_event_unresolved_officers_v2(current_setting('r1.ev_reg')::uuid, current_setting('r1.tok_reg'))->'items',
  jsonb_build_array(
    jsonb_build_object('user_id', pg_temp.id(3)::text, 'reason', 'unlinked_or_conflicting_profile')
  ),
  'regular-only (officer=disabled) diagnostic still reports unlinked Staff'
);
select throws_ok(
  format($t$select public.freeze_event_obligations_v2(%L::uuid, %L)$t$, current_setting('r1.ev_reg'), current_setting('r1.tok_reg')),
  '22023',
  null,
  'regular-only (officer=disabled) freeze STILL fails closed (22023) with unresolved officer'
);

-- 3. Staff completes legitimate A1a self-onboarding; freeze locks exact officers-only rosters.
select pg_temp.login(3);
select is(public.onboard_student_identity()->>'status', 'linked', 'Staff links student identity via A1a');

select pg_temp.login(2);
-- Stale token from before Staff linked must be rejected.
select throws_ok(
  format($t$select public.freeze_event_obligations_v2(%L::uuid, %L)$t$, current_setting('r1.ev1'), current_setting('r1.tok1_unresolved')),
  '55000',
  'Stale obligation preview',
  'stale preview token invalidated after Staff self-onboarding'
);

-- 3a. officer.mode='all_eligible' freezes exact 2 onboarded officers.
select set_config('r1.pv1', public.preview_event_obligations_v2(current_setting('r1.ev1')::uuid)::text, true);
select set_config('r1.tok1', (current_setting('r1.pv1')::jsonb)->>'preview_token', true);

select is(((current_setting('r1.pv1')::jsonb)->>'can_freeze')::boolean, true,
  'officers-only preview ready after all officers linked');
select is(((current_setting('r1.pv1')::jsonb)->>'unresolved_officer_count')::int, 0,
  'officers-only preview reports 0 unresolved officers');
select is(((current_setting('r1.pv1')::jsonb)->>'regular_count')::int, 0,
  'officers-only preview excludes all regular students');
select is(((current_setting('r1.pv1')::jsonb)->>'officer_count')::int, 2,
  'officers-only preview includes exact 2 onboarded officers');
select is(
  (public.freeze_event_obligations_v2(current_setting('r1.ev1')::uuid, current_setting('r1.tok1'))->>'roster_count')::int,
  2,
  'officers-only all_eligible event freezes exact 2 officers'
);

reset role;
select is(
  (select jsonb_agg(jsonb_build_object('student_id', p.student_id, 'category', p.category) order by p.student_id collate "C")
   from offline_b1_private.a2_participants p
   where p.event_id = current_setting('r1.ev1')::uuid),
  '[{"student_id":"R1-HEAD","category":"officer"},{"student_id":"R1-STAFF","category":"officer"}]'::jsonb,
  'a2_participants locks exact Head and Staff as officer category'
);
select is(
  (select count(*) from offline_b1_private.a2_participants p
   where p.event_id = current_setting('r1.ev1')::uuid and p.student_id = 'R1-REG'),
  0::bigint,
  'non-officer regular student has 0 rows in officers-only a2_participants'
);
select is(
  (select count(*) from public.event_roster r
   where r.event_id = current_setting('r1.ev1')::uuid and r.student_id = 'R1-REG'),
  0::bigint,
  'non-officer regular student has 0 rows in officers-only event_roster'
);

-- 3b. officer.mode='selected' (by program/year pair BSIT-3) freezes ONLY R1-HEAD.
set local role authenticated;
select pg_temp.login(2);
select set_config(
  'r1.ev_sel',
  public.create_event_obligations_v2(
    current_setting('r1.org_id')::uuid,
    pg_temp.id(303),
    'R1 Selected Officers Event',
    current_setting('r1.starts_at')::timestamptz,
    current_setting('r1.ends_at')::timestamptz,
    '{"regular":{"mode":"disabled","pairs":[]},"officer":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":3}]}}'::jsonb
  )->>'event_id',
  true
);
select lives_ok(
  format(
    $t$select public.save_event_checkpoint_obligations_v2(%L::uuid, %L::uuid, 'create', 'Selected IN', 'IN', %L::timestamptz, %L::timestamptz, 1, false, 0, true, 5000)$t$,
    current_setting('r1.ev_sel'), pg_temp.id(404), current_setting('r1.starts_at'), current_setting('r1.ends_at')
  ),
  'checkpoint saved on selected-officer event'
);
select set_config('r1.pv_sel', public.preview_event_obligations_v2(current_setting('r1.ev_sel')::uuid)::text, true);
select set_config('r1.tok_sel', (current_setting('r1.pv_sel')::jsonb)->>'preview_token', true);

select is(((current_setting('r1.pv_sel')::jsonb)->>'regular_count')::int, 0,
  'selected-officer preview has 0 regular participants');
select is(((current_setting('r1.pv_sel')::jsonb)->>'officer_count')::int, 1,
  'selected-officer preview includes only BSIT-3 officer');
select is(
  (public.freeze_event_obligations_v2(current_setting('r1.ev_sel')::uuid, current_setting('r1.tok_sel'))->>'roster_count')::int,
  1,
  'selected-officer event freezes exact 1 officer'
);

reset role;
select is(
  (select jsonb_agg(jsonb_build_object('student_id', p.student_id, 'category', p.category) order by p.student_id collate "C")
   from offline_b1_private.a2_participants p
   where p.event_id = current_setting('r1.ev_sel')::uuid),
  '[{"student_id":"R1-HEAD","category":"officer"}]'::jsonb,
  'selected-officer a2_participants locks only R1-HEAD as officer'
);

-- 4. End-to-end officers-only lifecycle on r1.ev1 (Head scanned at both checkpoints, Staff unscanned).
set local role authenticated;
select pg_temp.login(2);
select set_config(
  'r1.assignment_id',
  public.assign_event_staff_v2(current_setting('r1.ev1')::uuid, pg_temp.id(3))->>'assignment_id',
  true
);
select ok(current_setting('r1.assignment_id') is not null, 'Head assigns Staff scanner to officers-only event');

select pg_temp.login(3);
select set_config(
  'r1.prep_id',
  public.prepare_offline_capture_v2(
    current_setting('r1.ev1')::uuid,
    current_setting('r1.assignment_id')::uuid,
    pg_temp.id(501)
  )->>'preparation_id',
  true
);
select ok(current_setting('r1.prep_id') is not null, 'Staff prepares offline capture in frozen DRAFT');

select pg_temp.login(2);
select set_config(
  'r1.opened_at',
  public.open_event_v2(current_setting('r1.ev1')::uuid, false)->>'opened_at',
  true
);
select is(
  public.get_managed_event_obligations_v2(current_setting('r1.ev1')::uuid)->>'state',
  'OPEN',
  'officers-only event opened with prepared Staff'
);

select set_config(
  'r1.windows',
  (select jsonb_agg(jsonb_build_object(
      'checkpoint_id', x->'checkpoint_id',
      'opens_at', x->'opens_at',
      'closes_at', x->'closes_at'
    ) order by x->>'checkpoint_id')
   from jsonb_array_elements(public.get_managed_event_obligations_v2(current_setting('r1.ev1')::uuid)->'checkpoints') x)::text,
  true
);
select is(
  public.close_event_v2(
    current_setting('r1.ev1')::uuid,
    pg_temp.id(601),
    current_setting('r1.windows')::jsonb,
    true,
    'synthetic early closure'
  )->>'event_state',
  'SYNCING',
  'officers-only event closed to SYNCING'
);

-- Staff submits captures for R1-HEAD at both checkpoints; R1-STAFF remains unscanned.
select pg_temp.login(3);
select is(
  public.submit_offline_capture_v2(
    current_setting('r1.prep_id')::uuid,
    pg_temp.id(701),
    pg_temp.id(401),
    'R1-HEAD',
    '{"anchor_request_elapsed_ms":null,"anchor_response_elapsed_ms":null,"qr_elapsed_ms":null,"confirmation_elapsed_ms":null,"qr_wall_at":null,"confirmation_wall_at":null,"anchor_boot_marker":null,"capture_boot_marker":null,"anchor_provenance":"missing","anomaly":"missing"}'::jsonb
  )->>'status',
  'submitted',
  'capture submitted for R1-HEAD checkpoint 1'
);
select is(
  public.submit_offline_capture_v2(
    current_setting('r1.prep_id')::uuid,
    pg_temp.id(702),
    pg_temp.id(402),
    'R1-HEAD',
    '{"anchor_request_elapsed_ms":null,"anchor_response_elapsed_ms":null,"qr_elapsed_ms":null,"confirmation_elapsed_ms":null,"qr_wall_at":null,"confirmation_wall_at":null,"anchor_boot_marker":null,"capture_boot_marker":null,"anchor_provenance":"missing","anomaly":"missing"}'::jsonb
  )->>'status',
  'submitted',
  'capture submitted for R1-HEAD checkpoint 2'
);
select is(
  public.complete_offline_preparation_v2(current_setting('r1.prep_id')::uuid, 2)->>'disposition',
  'completed',
  'Staff completes preparation with exact count 2'
);

select pg_temp.login(2);
select is(
  (public.seal_offline_uploads_v2(current_setting('r1.ev1')::uuid, true, false, 'synthetic seal')->>'unused_assignments')::int,
  0,
  'Head seals uploads with zero unused assignments'
);
select is(
  public.review_offline_capture_v2(
    current_setting('r1.ev1')::uuid,
    pg_temp.id(701),
    'approve',
    'synthetic review',
    'synthetic_event_record',
    'synthetic:r1-cp1',
    current_setting('r1.opened_at')::timestamptz
  )->>'decision',
  'approve',
  'Head approves R1-HEAD checkpoint 1 capture'
);
select is(
  public.review_offline_capture_v2(
    current_setting('r1.ev1')::uuid,
    pg_temp.id(702),
    'approve',
    'synthetic review',
    'synthetic_event_record',
    'synthetic:r1-cp2',
    current_setting('r1.opened_at')::timestamptz
  )->>'decision',
  'approve',
  'Head approves R1-HEAD checkpoint 2 capture'
);
select is(
  (public.confirm_offline_reconciliation_v2(current_setting('r1.ev1')::uuid, false, null)->>'unused_assignments')::int,
  0,
  'Head confirms offline reconciliation'
);
select is(
  public.finalize_event_obligations_v2(current_setting('r1.ev1')::uuid)->>'event_state',
  'FINALIZED',
  'Head finalizes officers-only A2 event'
);

select set_config(
  'r1.results',
  public.get_event_finalized_results_obligations_v2(current_setting('r1.ev1')::uuid)::text,
  true
);
select is(
  jsonb_array_length(current_setting('r1.results')::jsonb),
  2,
  'finalized results contain exact 2 officer rows'
);
select is(
  (select jsonb_agg(jsonb_build_object(
      'student_id', x->>'student_id',
      'category', x->>'category',
      'status', x->>'status',
      'required_checkpoint_count', (x->>'required_checkpoint_count')::int,
      'accepted_checkpoint_count', (x->>'accepted_checkpoint_count')::int,
      'assessed_centavos', (x->>'assessed_centavos')::int,
      'obligation_version', (x->>'obligation_version')::int
    ) order by x->>'student_id' collate "C")
   from jsonb_array_elements(current_setting('r1.results')::jsonb) x),
  '[{"student_id":"R1-HEAD","category":"officer","status":"PRESENT","required_checkpoint_count":2,"accepted_checkpoint_count":2,"assessed_centavos":0,"obligation_version":2},{"student_id":"R1-STAFF","category":"officer","status":"ABSENT","required_checkpoint_count":2,"accepted_checkpoint_count":0,"assessed_centavos":10000,"obligation_version":2}]'::jsonb,
  'R1-HEAD is PRESENT 2/2 (0 assessed) and R1-STAFF is ABSENT 0/2 (10000 centavos assessed)'
);
select is(
  (select count(*)
   from jsonb_array_elements(current_setting('r1.results')::jsonb) x
   where x->>'student_id' = 'R1-REG'),
  0::bigint,
  'excluded regular student R1-REG is absent from finalized results'
);

reset role;
select * from finish();
rollback;
