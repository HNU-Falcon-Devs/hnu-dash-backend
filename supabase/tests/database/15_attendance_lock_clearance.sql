-- A4.3 direct privilege, empty-default and RPC boundary checks.
begin;
select no_plan();
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join unnest(array['a43_locks','a43_seasons','a43_schedules','a43_corrections']) rel
  cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege_name
  where has_table_privilege(role_name,'offline_b1_private.'||rel,privilege_name)
),'No direct grants on A4.3 relations');
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'offline_b1_private.a43_locks'::regclass,'offline_b1_private.a43_seasons'::regclass,
  'offline_b1_private.a43_schedules'::regclass,'offline_b1_private.a43_corrections'::regclass)),'A4.3 history RLS');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='offline_b1_private' and p.proname like 'a43\_%' escape '\'
    and has_function_privilege(role_name,p.oid,'EXECUTE')
),'No private helper execution');
select ok(not exists(
  select 1 from unnest(array['anon','service_role']) role_name
  cross join pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public' and p.proname in ('lock_event_attendance_v1','get_event_administrative_lock_v1',
    'get_clearance_season_v1','set_clearance_season_v1','get_clearance_schedule_v1','set_clearance_schedule_v1',
    'correct_locked_attendance_v1','get_clearance_corrections_v1','get_locked_attendance_effective_v1')
    and has_function_privilege(role_name,p.oid,'EXECUTE')
),'No anonymous or service role A4.3 RPC execution');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public' and p.proname in ('lock_event_attendance_v1','get_event_administrative_lock_v1',
    'get_clearance_season_v1','set_clearance_season_v1','get_clearance_schedule_v1','set_clearance_schedule_v1',
    'correct_locked_attendance_v1','get_clearance_corrections_v1','get_locked_attendance_effective_v1')
    and has_function_privilege('authenticated',p.oid,'EXECUTE')),9::bigint,'Explicit authenticated-only RPC grants');
select ok(not exists(select 1 from offline_b1_private.a43_locks)
  and not exists(select 1 from offline_b1_private.a43_seasons)
  and not exists(select 1 from offline_b1_private.a43_schedules)
  and not exists(select 1 from offline_b1_private.a43_corrections),'No backfill, default off');
set local role authenticated;
select set_config('request.jwt.claim.sub','a4300000-0000-4000-8000-000000000001',true);
select throws_ok($t$select public.get_clearance_season_v1()$t$,'42501','Clearance unavailable','Unknown Admin');
select throws_ok($t$select public.get_clearance_schedule_v1('a4300000-0000-4000-8000-000000000002')$t$,'42501','Clearance unavailable','Unknown Head');
select throws_ok($t$select public.get_event_administrative_lock_v1('a4300000-0000-4000-8000-000000000002')$t$,'42501','Clearance unavailable','Unknown event');
select throws_ok($t$select public.get_clearance_corrections_v1('a4300000-0000-4000-8000-000000000002','A43-SYNTHETIC')$t$,'42501','Clearance unavailable','Unknown correction history');
select throws_ok($t$select public.get_locked_attendance_effective_v1('a4300000-0000-4000-8000-000000000002','a4300000-0000-4000-8000-000000000003','A43-SYNTHETIC')$t$,'42501','Clearance unavailable','Unknown Head and scope');
select throws_ok($t$select public.get_locked_attendance_effective_v1(null,'a4300000-0000-4000-8000-000000000003','A43-SYNTHETIC')$t$,'22023','Invalid clearance request','Null organization');
select throws_ok($t$select public.get_locked_attendance_effective_v1('a4300000-0000-4000-8000-000000000002',null,'A43-SYNTHETIC')$t$,'22023','Invalid clearance request','Null event');
select throws_ok($t$select public.get_locked_attendance_effective_v1('a4300000-0000-4000-8000-000000000002','a4300000-0000-4000-8000-000000000003',null)$t$,'22023','Invalid clearance request','Null student');
select throws_ok($t$select public.get_locked_attendance_effective_v1('a4300000-0000-4000-8000-000000000002','a4300000-0000-4000-8000-000000000003',' A43-SYNTHETIC')$t$,'22023','Invalid clearance request','Noncanonical student');
select throws_ok($t$select public.get_locked_attendance_effective_v1('a4300000-0000-4000-8000-000000000002','a4300000-0000-4000-8000-000000000003',repeat('A',65))$t$,'22023','Invalid clearance request','Overlong student');
reset role;
select * from finish();
rollback;
