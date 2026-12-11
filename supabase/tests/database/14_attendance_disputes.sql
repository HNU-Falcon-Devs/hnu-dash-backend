-- Synthetic A4.2 privileges, private history and fail-closed API.
begin;
select no_plan();
select is((select count(*) from offline_b1_private.a42_review_grants),0::bigint,'No review grant backfill');
select is((select count(*) from offline_b1_private.a42_disputes),0::bigint,'No dispute backfill');
select is((select count(*) from offline_b1_private.a42_decisions),0::bigint,'No decision backfill');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join unnest(array['a42_review_grants','a42_disputes','a42_decisions','a42_slots']) rel
  cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege_name
  where has_table_privilege(role_name,'offline_b1_private.'||rel,privilege_name)
),'No direct grants on A4.2 relations');
select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'offline_b1_private.a42_review_grants'::regclass,'offline_b1_private.a42_disputes'::regclass,
  'offline_b1_private.a42_decisions'::regclass)),'A4.2 private history RLS');
select ok(not exists(
  select 1 from unnest(array['anon','authenticated','service_role']) role_name
  cross join pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='offline_b1_private' and p.proname like 'a42\_%' escape '\'
    and has_function_privilege(role_name,p.oid,'EXECUTE')
),'No private helper execution');
select ok(not exists(
  select 1 from unnest(array['anon','service_role']) role_name
  cross join unnest(array['get_dispute_review_grant_v1(uuid,uuid)',
    'set_dispute_review_grant_v1(uuid,uuid,boolean,bigint,bigint,bigint,uuid)',
    'submit_attendance_dispute_v1(uuid,uuid,uuid,text)',
    'decide_attendance_dispute_v1(uuid,uuid,uuid,integer,text,text,text,boolean,boolean)',
    'list_my_effective_attendance_v1(integer,integer)','get_my_effective_attendance_v1(uuid)',
    'list_event_disputes_v1(uuid,integer,integer)','get_event_dispute_v1(uuid,uuid)',
    'list_review_events_v1(uuid,integer,integer)','get_review_event_v1(uuid,uuid)',
    'get_dispute_review_grant_v2(uuid,uuid)','get_event_dispute_escalation_v1(uuid,uuid,uuid)']) fn
  where has_function_privilege(role_name,'public.'||fn,'EXECUTE')
),'No anon/service_role RPC execution');
select ok(not exists(
  select 1 from unnest(array['get_dispute_review_grant_v1(uuid,uuid)',
    'set_dispute_review_grant_v1(uuid,uuid,boolean,bigint,bigint,bigint,uuid)',
    'submit_attendance_dispute_v1(uuid,uuid,uuid,text)',
    'decide_attendance_dispute_v1(uuid,uuid,uuid,integer,text,text,text,boolean,boolean)',
    'list_my_effective_attendance_v1(integer,integer)','get_my_effective_attendance_v1(uuid)',
    'list_event_disputes_v1(uuid,integer,integer)','get_event_dispute_v1(uuid,uuid)',
    'list_review_events_v1(uuid,integer,integer)','get_review_event_v1(uuid,uuid)',
    'get_dispute_review_grant_v2(uuid,uuid)','get_event_dispute_escalation_v1(uuid,uuid,uuid)']) fn
  where not has_function_privilege('authenticated','public.'||fn,'EXECUTE')
),'Explicit authenticated RPC grants');
select ok((select count(*)=4 and bool_and(p.provolatile='s' and p.prosecdef
  and 'search_path=""'=any(p.proconfig) and 'TimeZone=UTC'=any(p.proconfig))
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public' and p.proname in (
    'list_review_events_v1','get_review_event_v1','get_dispute_review_grant_v2',
    'get_event_dispute_escalation_v1')),'Consumer reads use stable restricted definer settings');
set local role authenticated;
select set_config('request.jwt.claim.sub','a4200000-0000-4000-8000-000000000001',true);
select throws_ok($t$select public.list_my_effective_attendance_v1()$t$,'42501','Dispute unavailable','Unknown identity');
select throws_ok($t$select public.get_my_effective_attendance_v1('a4200000-0000-4000-8000-000000000002')$t$,'42501','Dispute unavailable','Unknown event');
select throws_ok($t$select public.list_my_effective_attendance_v1(101,0)$t$,'22023','Invalid dispute page','Bounded page');
select throws_ok($t$select public.list_event_disputes_v1('a4200000-0000-4000-8000-000000000002')$t$,'42501','Dispute unavailable','Unknown scoped event');
select throws_ok($t$select public.list_review_events_v1('a4200000-0000-4000-8000-000000000002')$t$,'42501','Dispute unavailable','Unknown review org');
select throws_ok($t$select public.list_review_events_v1('a4200000-0000-4000-8000-000000000002',101,0)$t$,'22023','Invalid dispute page','Review page bounded');
select throws_ok($t$select public.get_review_event_v1('a4200000-0000-4000-8000-000000000002','a4200000-0000-4000-8000-000000000003')$t$,'42501','Dispute unavailable','Unknown review event');
select throws_ok($t$select public.get_dispute_review_grant_v2('a4200000-0000-4000-8000-000000000002','a4200000-0000-4000-8000-000000000003')$t$,'42501','Dispute unavailable','Unknown grant scope');
select throws_ok($t$select public.get_event_dispute_escalation_v1('a4200000-0000-4000-8000-000000000002','a4200000-0000-4000-8000-000000000003','a4200000-0000-4000-8000-000000000004')$t$,'42501','Dispute unavailable','Unknown escalation case');
reset role;
select * from finish();
rollback;
