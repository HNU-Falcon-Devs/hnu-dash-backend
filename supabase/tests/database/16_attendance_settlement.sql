-- Synthetic A4.4 trust boundary and default-off checks.
begin;
select no_plan();
select ok(not exists(select 1 from offline_b1_private.a44_settlements)
  and not exists(select 1 from offline_b1_private.a44_settlement_grants),'No settlement or grant backfill');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join unnest(array['a44_settlements','a44_settlement_grants']) rel
  cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege_name
  where has_table_privilege(role_name,'offline_b1_private.'||rel,privilege_name)
),'No direct A4.4 relation grants');
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'offline_b1_private.a44_settlements'::regclass,'offline_b1_private.a44_settlement_grants'::regclass)),'Private history RLS');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='offline_b1_private' and p.proname like 'a44\_%' escape '\'
    and has_function_privilege(role_name,p.oid,'EXECUTE')
),'No private helper execution');
select ok(not exists(
  select 1 from unnest(array['anon','service_role']) role_name
  cross join pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public' and p.proname in ('get_settlement_grant_v1','set_settlement_grant_v1',
    'write_attendance_settlement_v1','get_attendance_settlement_v1',
    'list_settlement_events_v1','list_settlement_participants_v1')
    and has_function_privilege(role_name,p.oid,'EXECUTE')
),'No anon or service_role RPC execution');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public' and p.proname in ('get_settlement_grant_v1','set_settlement_grant_v1',
    'write_attendance_settlement_v1','get_attendance_settlement_v1',
    'list_settlement_events_v1','list_settlement_participants_v1')
    and has_function_privilege('authenticated',p.oid,'EXECUTE')),6::bigint,'Explicit authenticated RPC grants');
set local role authenticated;
select set_config('request.jwt.claim.sub','a4400000-0000-4000-8000-000000000001',true);
select throws_ok($t$select public.get_attendance_settlement_v1('a4400000-0000-4000-8000-000000000002')$t$,'42501','Settlement unavailable','Unknown caller/event');
select throws_ok($t$select public.get_settlement_grant_v1('a4400000-0000-4000-8000-000000000002','a4400000-0000-4000-8000-000000000003')$t$,'42501','Settlement unavailable','Unknown Head');
select throws_ok($t$select public.list_settlement_events_v1('a4400000-0000-4000-8000-000000000002')$t$,'42501','Settlement unavailable','Unknown discovery authority');
select throws_ok($t$select public.list_settlement_participants_v1('a4400000-0000-4000-8000-000000000002','a4400000-0000-4000-8000-000000000003')$t$,'42501','Settlement unavailable','Unknown participant discovery authority');
select throws_ok($t$select public.list_settlement_events_v1(null)$t$,'22023','Invalid settlement request','Null org');
select throws_ok($t$select public.list_settlement_events_v1('a4400000-0000-4000-8000-000000000002',101,0)$t$,'22023','Invalid settlement request','Event limit bounded');
select throws_ok($t$select public.list_settlement_events_v1('a4400000-0000-4000-8000-000000000002',1,-1)$t$,'22023','Invalid settlement request','Event negative offset');
select throws_ok($t$select public.list_settlement_events_v1('a4400000-0000-4000-8000-000000000002',null,0)$t$,'22023','Invalid settlement request','Event null limit');
select throws_ok($t$select public.list_settlement_participants_v1(null,'a4400000-0000-4000-8000-000000000003')$t$,'22023','Invalid settlement request','Participant null org');
select throws_ok($t$select public.list_settlement_participants_v1('a4400000-0000-4000-8000-000000000002',null)$t$,'22023','Invalid settlement request','Participant null event');
select throws_ok($t$select public.list_settlement_participants_v1('a4400000-0000-4000-8000-000000000002','a4400000-0000-4000-8000-000000000003',0,0)$t$,'22023','Invalid settlement request','Participant zero limit');
select throws_ok($t$select public.list_settlement_participants_v1('a4400000-0000-4000-8000-000000000002','a4400000-0000-4000-8000-000000000003',100,null)$t$,'22023','Invalid settlement request','Participant null offset');
reset role;
select * from finish();
rollback;
