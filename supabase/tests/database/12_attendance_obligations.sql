-- A2 synthetic contract tests, rolled back in the disposable CI database.
begin;
select no_plan();
set local timezone='UTC';
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) values
('a2200000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-synthetic-1@hnu.edu.ph',now(),now(),now()),
('a2200000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-synthetic-2@hnu.edu.ph',now(),now(),now()),
('a2200000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-synthetic-3@hnu.edu.ph',now(),now(),now()),
('a2200000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-synthetic-4@hnu.edu.ph',now(),now(),now());
insert into public.platform_admins(user_id) values('a2200000-0000-4000-8000-000000000001');
insert into public.organizations(id,slug,name) values('a2100000-0000-4000-8000-000000000001','a2-synthetic','A2 synthetic'),('a2100000-0000-4000-8000-000000000002','a2-other','A2 other');
insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
('a2100000-0000-4000-8000-000000000001','a2200000-0000-4000-8000-000000000002','leader','a2200000-0000-4000-8000-000000000001'),('a2100000-0000-4000-8000-000000000001','a2200000-0000-4000-8000-000000000003','staff','a2200000-0000-4000-8000-000000000001'),('a2100000-0000-4000-8000-000000000002','a2200000-0000-4000-8000-000000000004','leader','a2200000-0000-4000-8000-000000000001');
insert into public.students(student_id,full_name,program_code,year_level,institutional_email) values
('A2-HEAD','Head synthetic','OTHER',3,'a2-synthetic-2@hnu.edu.ph'),
('A2-STAFF','Staff synthetic','BSIT',1,'a2-synthetic-3@hnu.edu.ph'),
('A2-FOREIGN','Other org synthetic','BSIT',1,'a2-synthetic-4@hnu.edu.ph'),
('A2-REGULAR','No account synthetic','BSIT',1,null),
('A2-OUT','Outside audience synthetic','OTHER',3,null);
insert into public.profiles(user_id,student_id) values('a2200000-0000-4000-8000-000000000002','A2-HEAD');
select is((select count(*) from offline_b1_private.a2_enabled_organizations),0::bigint,'A2 gate empty');
select ok(not has_table_privilege('authenticated','offline_b1_private.a2_obligations','SELECT,INSERT,UPDATE,DELETE'),'obligations private');
select ok(not has_function_privilege('anon','public.preview_event_obligations_v2(uuid,integer,integer,text)','EXECUTE'),'anonymous preview denied');
select ok(not has_function_privilege('service_role','public.freeze_event_obligations_v2(uuid,text)','EXECUTE'),'service role freeze denied');
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000003',true);
select throws_ok($t$select public.set_organization_population_v2('a2100000-0000-4000-8000-000000000001','[{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]'::jsonb)$t$,'42501');
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000004',true);
select throws_ok($t$select public.set_organization_population_v2('a2100000-0000-4000-8000-000000000001','[{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]'::jsonb)$t$,'42501');
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000002',true);
select is(public.set_organization_population_v2('a2100000-0000-4000-8000-000000000001','[{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]'::jsonb)->'pairs','[{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]'::jsonb,'Respective Head sets normalized population');
select throws_ok($t$select public.create_event_obligations_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000001','A2 synthetic','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z','{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"all_eligible","pairs":[]}}'::jsonb)$t$,'42501');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000001',true);
select is(public.set_organization_population_v2('a2100000-0000-4000-8000-000000000001','[{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]'::jsonb)->'pairs','[{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]'::jsonb,'Admin sets normalized population');
reset role;
insert into offline_b1_private.entry_enabled_organizations values('a2100000-0000-4000-8000-000000000001');
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000002',true);
select throws_ok($t$select public.create_event_obligations_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000001','A2 synthetic','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z','{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"all_eligible","pairs":[]}}'::jsonb)$t$,'42501');
reset role;
insert into offline_b1_private.a2_enabled_organizations values('a2100000-0000-4000-8000-000000000001');
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000002',true);
select set_config('a2.event',public.create_event_obligations_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000001','A2 synthetic','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z','{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"all_eligible","pairs":[]}}'::jsonb)->>'event_id',true);
select is((public.create_event_obligations_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000001','A2 synthetic','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z','{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"all_eligible","pairs":[]}}'::jsonb)->>'replayed')::boolean,true,'creation replay');
select throws_ok($t$select public.create_event_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000001','A2 synthetic','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[1]::smallint[])$t$,'23505');
select throws_ok($t$select public.create_event_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000004','A2 retired v1','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[1]::smallint[])$t$,'55000',null,'fresh obligation-v1 creation rejected');
select is((public.list_managed_events_v2('a2100000-0000-4000-8000-000000000001')->>'total')::int,0,'old list does not expose A2');
select is((public.list_managed_events_obligations_v2('a2100000-0000-4000-8000-000000000001')->>'total')::int,1,'A2 list');
reset role;
with e as (
  insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,target_year_levels,policy_version,state,created_at)
  values ('a2600000-0000-4000-8000-000000000001','a2100000-0000-4000-8000-000000000001','a2200000-0000-4000-8000-000000000002','A2 legacy collision','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[1]::smallint[],2,'DRAFT',clock_timestamp())
  returning id,created_at
)
insert into offline_b1_private.event_creation_receipts(event_id,creator_id,organization_id,request_id,original_payload,created_at)
select id,'a2200000-0000-4000-8000-000000000002','a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000002',
  jsonb_build_object('title','A2 legacy collision','starts_at','2090-01-01T09:00:00Z'::timestamptz,'ends_at','2090-01-01T14:00:00Z'::timestamptz,'target_year_levels',array[1]::smallint[]),created_at
from e;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000002',true);
select set_config('a2.old_event',public.create_event_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000002','A2 legacy collision','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[1]::smallint[])->>'event_id',true);
select throws_ok($t$select public.create_event_obligations_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000002','A2 legacy collision','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z','{"regular":{"mode":"selected","pairs":[{"program_code":"BSIT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb)$t$,'23505');
select is((public.create_event_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000002','A2 legacy collision','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[1]::smallint[])->>'replayed')::boolean,true,'old creation receipt remains replayable after A2 conflict');
select throws_ok($t$select public.create_event_obligations_v2('a2100000-0000-4000-8000-000000000001','a2300000-0000-4000-8000-000000000003','Malformed audience','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z','{"regular":{"mode":"selected","pairs":[{"program_code":"BS_IT","year_level":1}]},"officer":{"mode":"disabled","pairs":[]}}'::jsonb)$t$,'22023');
select throws_ok($t$select public.get_managed_event_v2(current_setting('a2.event')::uuid)$t$,'42501');
select throws_ok($t$select public.freeze_event_roster_v2(current_setting('a2.event')::uuid)$t$,'42501');
select throws_ok($t$select public.save_event_checkpoint_obligations_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000001','create','Checkpoint 1','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1,false,1,true,0)$t$,'22023');
select lives_ok($t$select public.save_event_checkpoint_obligations_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000001','create','Checkpoint 1','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1,true,5000,false,0)$t$,'regular checkpoint required');
select lives_ok($t$select public.save_event_checkpoint_obligations_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000002','create','Checkpoint 2','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',2,true,0,false,0)$t$,'required zero rate');
select set_config('a2.token',public.preview_event_obligations_v2(current_setting('a2.event')::uuid)->>'preview_token',true);
select is((public.preview_event_obligations_v2(current_setting('a2.event')::uuid)->>'unresolved_officer_count')::int,1,'unlinked Staff surfaced');
select is(public.get_event_unresolved_officers_v2(current_setting('a2.event')::uuid,current_setting('a2.token'))->'items'->0->>'user_id','a2200000-0000-4000-8000-000000000003','scoped diagnostic');
select throws_ok($t$select public.freeze_event_obligations_v2(current_setting('a2.event')::uuid,current_setting('a2.token'))$t$,'22023');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000003',true);
select is(public.onboard_student_identity()->>'status','linked','A1a self-link');
select throws_ok($t$select public.preview_event_obligations_v2(current_setting('a2.event')::uuid)$t$,'42501');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000004',true);
select throws_ok($t$select public.preview_event_obligations_v2(current_setting('a2.event')::uuid)$t$,'42501');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000002',true);
select throws_ok($t$select public.freeze_event_obligations_v2(current_setting('a2.event')::uuid,current_setting('a2.token'))$t$,'55000');
select set_config('a2.token',public.preview_event_obligations_v2(current_setting('a2.event')::uuid)->>'preview_token',true);
select is((public.preview_event_obligations_v2(current_setting('a2.event')::uuid)->>'officer_count')::int,2,'all eligible officers across programs');
select is((public.preview_event_obligations_v2(current_setting('a2.event')::uuid)->>'regular_count')::int,2,'foreign org officer regular; unregistered regular included');
select is((public.preview_event_obligations_v2(current_setting('a2.event')::uuid,1,1,current_setting('a2.token'))->>'total')::int,4,'token-bound pagination');
select throws_ok($t$select public.preview_event_obligations_v2(current_setting('a2.event')::uuid,1,1)$t$,'22023');
select lives_ok($t$select public.delete_event_checkpoint_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000002')$t$,'shared deletion cascades rule');
select throws_ok($t$select public.freeze_event_obligations_v2(current_setting('a2.event')::uuid,current_setting('a2.token'))$t$,'55000');
select lives_ok($t$select public.save_event_checkpoint_obligations_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000002','create','Checkpoint 2','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',2,true,0,false,0)$t$,'checkpoint recreated');
select set_config('a2.token',public.preview_event_obligations_v2(current_setting('a2.event')::uuid)->>'preview_token',true);
select is((public.freeze_event_obligations_v2(current_setting('a2.event')::uuid,current_setting('a2.token'))->>'roster_count')::int,4,'freeze exact candidate');
select throws_ok($t$select public.save_event_checkpoint_obligations_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000001','update','Checkpoint 1','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1,true,100,false,0)$t$,'55000');
select throws_ok($t$select public.delete_event_checkpoint_v2(current_setting('a2.event')::uuid,'a2400000-0000-4000-8000-000000000001')$t$,'55000');
select throws_ok($t$select public.get_event_roster_v2(current_setting('a2.event')::uuid)$t$,'42501');
select is((public.get_event_roster_obligations_v2(current_setting('a2.event')::uuid)->>'total')::int,4,'A2 roster projection');
select is(public.get_managed_event_obligations_v2(current_setting('a2.event')::uuid)->'checkpoints'->0->>'regular_rate_centavos','5000','rate exposed only management');
select throws_ok($t$select public.finalize_event_v2(current_setting('a2.event')::uuid)$t$,'42501');
select set_config('a2.assignment',public.assign_event_staff_v2(current_setting('a2.event')::uuid,'a2200000-0000-4000-8000-000000000003')->>'assignment_id',true);
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000003',true);
select set_config('a2.prep',public.prepare_offline_capture_v2(current_setting('a2.event')::uuid,current_setting('a2.assignment')::uuid,'a2500000-0000-4000-8000-000000000001')->>'preparation_id',true);
select ok(not (public.prepare_offline_capture_v2(current_setting('a2.event')::uuid,current_setting('a2.assignment')::uuid,'a2500000-0000-4000-8000-000000000001') ? 'obligation_version'),'old preparation shape exact');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub','a2200000-0000-4000-8000-000000000002',true);
select is(public.open_event_v2(current_setting('a2.event')::uuid,false)->>'event_state','OPEN','open with prepared Staff');
reset role;
select is((select count(*) from offline_b1_private.a2_obligations where event_id=current_setting('a2.event')::uuid),8::bigint,'all participant/checkpoint pairs frozen');
select is((select count(*) from offline_b1_private.a2_obligations where event_id=current_setting('a2.event')::uuid and required),4::bigint,'only regular obligations required');
select throws_ok($t$update offline_b1_private.a2_obligations set rate_centavos=1 where event_id=current_setting('a2.event')::uuid$t$,'55000');
select * from finish();
rollback;
