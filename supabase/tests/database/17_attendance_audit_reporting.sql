-- A4.5 report-generation privilege and default-off boundary.
begin;
select no_plan();
select ok(not exists(select 1 from offline_b1_private.a45_report_generations),'No implicit report generation');
select ok((select relrowsecurity from pg_class where oid='offline_b1_private.a45_report_generations'::regclass),'Private report audit RLS');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege_name
  where has_table_privilege(role_name,'offline_b1_private.a45_report_generations',privilege_name)
),'No direct report audit grants');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  where has_function_privilege(role_name,'offline_b1_private.a45_dataset(uuid,uuid,date,date)','EXECUTE')
),'No direct dataset helper execution');
select ok(not exists(
  select 1 from unnest(array['anon','service_role']) role_name
  where has_function_privilege(role_name,'public.generate_organization_audit_report_v1(uuid,bigint,uuid,date,date)','EXECUTE')
),'No anonymous or service_role report generation');
select ok(has_function_privilege('authenticated','public.generate_organization_audit_report_v1(uuid,bigint,uuid,date,date)','EXECUTE'),'Explicit authenticated-only RPC');
set local role authenticated;
select set_config('request.jwt.claim.sub','a4500000-0000-4000-8000-000000000001',true);
select throws_ok($t$select public.generate_organization_audit_report_v1('a4500000-0000-4000-8000-000000000002',1,'a4500000-0000-4000-8000-000000000003')$t$,'42501','Report unavailable','Unknown linked Head');
select throws_ok($t$select public.generate_organization_audit_report_v1('a4500000-0000-4000-8000-000000000002',1)$t$,'22023','Invalid report scope','Missing scope');
reset role;
select * from finish();
rollback;
