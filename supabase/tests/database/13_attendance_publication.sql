-- A4.1 privilege and fail-closed boundary, isolated and rolled back.
begin;
select no_plan();
select is((select count(*) from offline_b1_private.a4_enabled_organizations),0::bigint,'A4 default off');
select is((select count(*) from offline_b1_private.a4_event_config),0::bigint,'No historical enrollment');
select is((select count(*) from offline_b1_private.a4_publications),0::bigint,'No backfill');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join unnest(array['a4_enabled_organizations','a4_event_config','a4_publications','a4_original_results']) rel
  cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege_name
  where has_table_privilege(role_name,'offline_b1_private.'||rel,privilege_name)
),'Private A4 relations have no direct grants');
select ok(not exists(
  select 1 from unnest(array['anon','service_role']) role_name
  cross join unnest(array['get_event_publication_grace_v1(uuid)','set_event_publication_grace_v1(uuid,integer,bigint)',
    'list_my_published_attendance_v1(integer,integer)','get_my_published_attendance_v1(uuid)']) fn
  where has_function_privilege(role_name,'public.'||fn,'EXECUTE')
),'RPC execution denied to anon and service role');
select ok(not exists(
  select 1 from unnest(array['get_event_publication_grace_v1(uuid)','set_event_publication_grace_v1(uuid,integer,bigint)',
    'list_my_published_attendance_v1(integer,integer)','get_my_published_attendance_v1(uuid)']) fn
  where not has_function_privilege('authenticated','public.'||fn,'EXECUTE')
),'Authenticated RPC execution explicitly available');
select ok(not has_function_privilege('authenticated','offline_b1_private.a4_current_student()','EXECUTE'),'Private identity helper denied');
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'offline_b1_private.a4_enabled_organizations'::regclass,'offline_b1_private.a4_event_config'::regclass,
  'offline_b1_private.a4_publications'::regclass)),'A4 private tables RLS enabled');
set local role authenticated;
select set_config('request.jwt.claim.sub','a4000000-0000-4000-8000-000000000001',true);
select throws_ok($t$select public.list_my_published_attendance_v1()$t$,'42501','Published attendance unavailable','Missing Auth identity');
select throws_ok($t$select public.get_my_published_attendance_v1('a4000000-0000-4000-8000-000000000002')$t$,'42501','Published attendance unavailable','Generic unavailable detail');
select throws_ok($t$select public.list_my_published_attendance_v1(101,0)$t$,'22023','Invalid publication page','Bounded list');
reset role;
select * from finish();
rollback;
