-- Entry-B focused tests. Disposable pgTAP transaction, synthetic rows only.
begin;
select plan(159);
set local timezone='UTC';
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) values
('e1700000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-1@hnu.edu.ph',now(),now(),now()),
('e1700000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-2@hnu.edu.ph',now(),now(),now()),
('e1700000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-3@hnu.edu.ph',now(),now(),now()),
('e1700000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-4@hnu.edu.ph',now(),now(),now()),
('e1700000-0000-4000-8000-000000000005','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-5@hnu.edu.ph',now(),now(),now()),
('e1700000-0000-4000-8000-000000000006','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-6@hnu.edu.ph',now(),now(),now()),
('e1700000-0000-4000-8000-000000000007','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-synthetic-7@hnu.edu.ph',null,now(),now());
insert into public.platform_admins(user_id) values ('e1700000-0000-4000-8000-000000000001');
insert into public.organizations(id,slug,name) values ('e1710000-0000-4000-8000-000000000001','entry-synthetic','Entry synthetic'),('e1710000-0000-4000-8000-000000000002','entry-other','Entry other');
insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
('e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000002','leader','e1700000-0000-4000-8000-000000000001'),('e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000003','staff','e1700000-0000-4000-8000-000000000001'),
('e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000004','staff','e1700000-0000-4000-8000-000000000001'),('e1710000-0000-4000-8000-000000000002','e1700000-0000-4000-8000-000000000005','leader','e1700000-0000-4000-8000-000000000001'),
('e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000007','staff','e1700000-0000-4000-8000-000000000001');
insert into public.students(student_id,full_name,program_code,year_level)
select 'ENTRY-SYN-'||lpad(i::text,3,'0'),'Synthetic '||i,'BSIT',5 from generate_series(1,205) i;
insert into public.students(student_id,full_name,program_code,year_level,active) values
('ENTRY-SYN-EXCLUDED','Inactive synthetic','BSIT',5,false),
('ENTRY-SYN-OTHER','Other synthetic','OTHER',5,true);
insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,policy_version)
values ('e1720000-0000-4000-8000-000000000001','e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000002','Unregistered fixture','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',2),
('e1720000-0000-4000-8000-000000000002','e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000002','Legacy sentinel','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',1);
insert into public.event_staff(event_id,staff_user_id,assigned_by) values ('e1720000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000003','e1700000-0000-4000-8000-000000000002');
select is((select count(*) from offline_b1_private.entry_enabled_organizations)::text,(0)::text,'allowlist empty on migration');
select is((select count(*) from offline_b1_private.event_creation_receipts)::text,(0)::text,'registry empty on migration');
select ok((not has_schema_privilege('authenticated','offline_b1_private','USAGE') and not has_schema_privilege('service_role','offline_b1_private','USAGE')), 'private schema closed');
select ok((not has_table_privilege('anon','offline_b1_private.entry_enabled_organizations','SELECT,INSERT,UPDATE,DELETE')), 'anon cannot access entry_enabled_organizations');
select ok((not has_table_privilege('authenticated','offline_b1_private.entry_enabled_organizations','SELECT,INSERT,UPDATE,DELETE')), 'authenticated cannot access entry_enabled_organizations');
select ok((not has_table_privilege('service_role','offline_b1_private.entry_enabled_organizations','SELECT,INSERT,UPDATE,DELETE')), 'service_role cannot access entry_enabled_organizations');
select ok((not has_table_privilege('anon','offline_b1_private.event_creation_receipts','SELECT,INSERT,UPDATE,DELETE')), 'anon cannot access event_creation_receipts');
select ok((not has_table_privilege('authenticated','offline_b1_private.event_creation_receipts','SELECT,INSERT,UPDATE,DELETE')), 'authenticated cannot access event_creation_receipts');
select ok((not has_table_privilege('service_role','offline_b1_private.event_creation_receipts','SELECT,INSERT,UPDATE,DELETE')), 'service_role cannot access event_creation_receipts');
select ok((has_function_privilege('authenticated','public.list_managed_events_v2(uuid,integer,integer)','EXECUTE') and not has_function_privilege('anon','public.list_managed_events_v2(uuid,integer,integer)','EXECUTE') and not has_function_privilege('service_role','public.list_managed_events_v2(uuid,integer,integer)','EXECUTE')), 'list_managed_events_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.get_managed_event_v2(uuid)','EXECUTE') and not has_function_privilege('anon','public.get_managed_event_v2(uuid)','EXECUTE') and not has_function_privilege('service_role','public.get_managed_event_v2(uuid)','EXECUTE')), 'get_managed_event_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.get_event_roster_v2(uuid,integer,integer)','EXECUTE') and not has_function_privilege('anon','public.get_event_roster_v2(uuid,integer,integer)','EXECUTE') and not has_function_privilege('service_role','public.get_event_roster_v2(uuid,integer,integer)','EXECUTE')), 'get_event_roster_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.create_event_v2(uuid,uuid,text,timestamptz,timestamptz,smallint[])','EXECUTE') and not has_function_privilege('anon','public.create_event_v2(uuid,uuid,text,timestamptz,timestamptz,smallint[])','EXECUTE') and not has_function_privilege('service_role','public.create_event_v2(uuid,uuid,text,timestamptz,timestamptz,smallint[])','EXECUTE')), 'create_event_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.update_draft_event_v2(uuid,text,timestamptz,timestamptz,smallint[])','EXECUTE') and not has_function_privilege('anon','public.update_draft_event_v2(uuid,text,timestamptz,timestamptz,smallint[])','EXECUTE') and not has_function_privilege('service_role','public.update_draft_event_v2(uuid,text,timestamptz,timestamptz,smallint[])','EXECUTE')), 'update_draft_event_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.save_event_checkpoint_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer)','EXECUTE') and not has_function_privilege('anon','public.save_event_checkpoint_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer)','EXECUTE') and not has_function_privilege('service_role','public.save_event_checkpoint_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer)','EXECUTE')), 'save_event_checkpoint_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.delete_event_checkpoint_v2(uuid,uuid)','EXECUTE') and not has_function_privilege('anon','public.delete_event_checkpoint_v2(uuid,uuid)','EXECUTE') and not has_function_privilege('service_role','public.delete_event_checkpoint_v2(uuid,uuid)','EXECUTE')), 'delete_event_checkpoint_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.freeze_event_roster_v2(uuid)','EXECUTE') and not has_function_privilege('anon','public.freeze_event_roster_v2(uuid)','EXECUTE') and not has_function_privilege('service_role','public.freeze_event_roster_v2(uuid)','EXECUTE')), 'freeze_event_roster_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.assign_event_staff_v2(uuid,uuid)','EXECUTE') and not has_function_privilege('anon','public.assign_event_staff_v2(uuid,uuid)','EXECUTE') and not has_function_privilege('service_role','public.assign_event_staff_v2(uuid,uuid)','EXECUTE')), 'assign_event_staff_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.open_event_v2(uuid,boolean)','EXECUTE') and not has_function_privilege('anon','public.open_event_v2(uuid,boolean)','EXECUTE') and not has_function_privilege('service_role','public.open_event_v2(uuid,boolean)','EXECUTE')), 'open_event_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.list_assigned_events_v2(integer,integer)','EXECUTE') and not has_function_privilege('anon','public.list_assigned_events_v2(integer,integer)','EXECUTE') and not has_function_privilege('service_role','public.list_assigned_events_v2(integer,integer)','EXECUTE')), 'list_assigned_events_v2 authenticated only');
select ok((has_function_privilege('authenticated','public.get_assigned_event_v2(uuid,uuid)','EXECUTE') and not has_function_privilege('anon','public.get_assigned_event_v2(uuid,uuid)','EXECUTE') and not has_function_privilege('service_role','public.get_assigned_event_v2(uuid,uuid)','EXECUTE')), 'get_assigned_event_v2 authenticated only');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select is((public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001')->>'creation_enabled')::text,('false')::text,'disabled gate visible');
select is((public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001')->>'total')::text,('0')::text,'fixture and legacy excluded');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'42501');
select throws_ok($test$select public.get_managed_event_v2('e1720000-0000-4000-8000-000000000001')$test$,'42501');
select throws_ok($test$select public.get_managed_event_v2('e1720000-0000-4000-8000-000000000002')$test$,'42501');
select throws_ok($test$select public.list_managed_events_v2('e1710000-0000-4000-8000-000000000002')$test$,'42501');
select throws_ok($test$select public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',201,0)$test$,'22023');
select throws_ok($test$select public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',null,0)$test$,'22023');
select throws_ok($test$select public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',100,-1)$test$,'22023');
select throws_ok($test$insert into offline_b1_private.entry_enabled_organizations(organization_id) values ('e1710000-0000-4000-8000-000000000001')$test$,'42501');
reset role;
insert into offline_b1_private.entry_enabled_organizations(organization_id) values ('e1710000-0000-4000-8000-000000000001');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select throws_ok($test$insert into public.events(organization_id,title,starts_at,ends_at,policy_version) values ('e1710000-0000-4000-8000-000000000001','Direct denied','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',2)$test$,'42501');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000002','x','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'22023');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000002','Bad years','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,5]::smallint[])$test$,'22023');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000002','Null years','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,null]::smallint[])$test$,'22023');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000002','Infinite event','2090-01-01T09:00:00Z','infinity',array[5]::smallint[])$test$,'22023');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000003','Unreceipted v1 request','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5]::smallint[])$test$,'55000',null,'unreceipted v1 creation retired');
reset role;
select is(
  (select (select count(*)::text from public.events where organization_id='e1710000-0000-4000-8000-000000000001')||':'||
          (select count(*)::text from offline_b1_private.event_creation_receipts where organization_id='e1710000-0000-4000-8000-000000000001')),
  '2:0','retired v1 request creates neither event nor receipt');
with e as (
  insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,target_year_levels,policy_version,state,created_at)
  values ('e1720000-0000-4000-8000-000000000003','e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000002','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[4,5]::smallint[],2,'DRAFT',clock_timestamp())
  returning id,created_at
)
insert into offline_b1_private.event_creation_receipts(event_id,creator_id,organization_id,request_id,original_payload,created_at)
select id,'e1700000-0000-4000-8000-000000000002','e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001',
  jsonb_build_object('title','Entry synthetic original','starts_at','2090-01-01T09:00:00Z'::timestamptz,'ends_at','2090-01-01T14:00:00Z'::timestamptz,'target_year_levels',array[4,5]::smallint[]),created_at
from e;
delete from offline_b1_private.entry_enabled_organizations where organization_id='e1710000-0000-4000-8000-000000000001';
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select set_config('entry.receipt',(public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','  Entry synthetic original  ','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[]))::text,true);
select is(((select array_agg(k order by k) from jsonb_object_keys(current_setting('entry.receipt')::jsonb) k))::text,(array['created_at','created_by','event_id','organization_id','policy_version','replayed','request_id','state']::text[])::text,'creation receipt exact keys');
select is((current_setting('entry.receipt')::jsonb->>'replayed')::text,('true')::text,'receipt-backed recovery replay');
select is((current_setting('entry.receipt')::jsonb->>'created_by')::text,('e1700000-0000-4000-8000-000000000002')::text,'server actor');
select is((public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[4,5]::smallint[]) - 'replayed')::text,(current_setting('entry.receipt')::jsonb - 'replayed')::text,'normalized replay preserves receipt');
select is((public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])->>'replayed')::text,('true')::text,'exact retry replayed');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Different payload','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'23505');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000002','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'23505');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001')) k))::text,(array['creation_enabled','items','organization_id','policy_version','total']::text[])::text,'manager list exact envelope');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001')->'items'->0) k))::text,(array['closed_at','ends_at','event_id','opened_at','organization_id','policy_version','roster_frozen_at','starts_at','state','sync_deadline','target_year_levels','title']::text[])::text,'manager list item exact keys');
select is((public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001')->>'total')::text,('1')::text,'only registered event');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)) k))::text,(array['active_assignment_count','actor_id','capabilities','checkpoints','closed_at','ends_at','event_id','opened_at','organization_id','policy_version','prepared_assignment_count','role','roster_count','roster_frozen_at','starts_at','state','sync_deadline','target_year_levels','title']::text[])::text,'manager detail exact keys');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'role')::text,('head')::text,'live head role');
select ok((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->'roster_count'='null'::jsonb), 'pre-freeze count null');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->'checkpoints')::text,('[]'::jsonb)::text,'unconfigured draft allowed');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->'target_year_levels')::text,('[4,5]'::jsonb)::text,'sorted canonical years');
select is((select count(*) from public.events where id=(current_setting('entry.receipt')::jsonb->>'event_id')::uuid)::text,(0)::text,'registered v2 hidden from legacy RLS');
select throws_ok($test$select public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'55000');
select throws_ok($test$select public.freeze_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'22023');
select throws_ok($test$select public.open_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,true)$test$,'22023');
select throws_ok($test$insert into public.event_checkpoints(event_id,label,direction,opens_at,closes_at) values ((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'Direct denied','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z')$test$,'42501');
select throws_ok($test$update public.events set title='Direct denied' where id=(current_setting('entry.receipt')::jsonb->>'event_id')::uuid$test$,'42501');
select throws_ok($test$insert into public.event_staff(event_id,staff_user_id,assigned_by) values ((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1700000-0000-4000-8000-000000000003','e1700000-0000-4000-8000-000000000002')$test$,'42501');
select throws_ok($test$select public.update_draft_event((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'Legacy denied','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5]::smallint[])$test$,'42501');
select throws_ok($test$select public.assign_event_staff((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1700000-0000-4000-8000-000000000003')$test$,'55000');
select throws_ok($test$select public.open_event((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'55000');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.update_draft_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'  Updated synthetic  ','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])) k))::text,(array['event_id','policy_version','state']::text[])::text,'update exact keys');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'title')::text,('Updated synthetic')::text,'draft update persisted');
select set_config('entry.checkpoint',(public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000001','create','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1))::text,true);
select is(((select array_agg(k order by k) from jsonb_object_keys(current_setting('entry.checkpoint')::jsonb) k))::text,(array['checkpoint_id','closes_at','direction','event_id','label','opens_at','policy_version','sort_order']::text[])::text,'checkpoint exact keys');
select throws_ok($test$select public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000001','create','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1)$test$,'23505');
select throws_ok($test$select public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002','create','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1)$test$,'23505');
select throws_ok($test$select public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002','upsert','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1)$test$,'22023');
select throws_ok($test$select public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002','create','Other','OUT','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',-1)$test$,'22023');
select throws_ok($test$select public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002','update','Other','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1)$test$,'42501');
select throws_ok($test$select public.update_draft_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'Exclude','2090-01-01T09:00:00Z','2090-01-01T10:30:00Z',array[5]::smallint[])$test$,'22023');
select is((public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000001','update','  Updated checkpoint  ','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1)->>'label')::text,('Updated checkpoint')::text,'explicit checkpoint update');
select set_config('entry.checkpoint2',(public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002','create','Temporary checkpoint','OUT','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',0))::text,true);
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->'checkpoints'->0->>'checkpoint_id')::text,('e1730000-0000-4000-8000-000000000002')::text,'checkpoint sort order');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.delete_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002')) k))::text,(array['checkpoint_id','deleted','event_id','policy_version']::text[])::text,'delete exact keys');
select throws_ok($test$select public.delete_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002')$test$,'42501');
select throws_ok($test$select public.assign_event_staff_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1700000-0000-4000-8000-000000000007')$test$,'22023');
select throws_ok($test$select public.assign_event_staff_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1700000-0000-4000-8000-000000000005')$test$,'22023');
select set_config('entry.assignment',(public.assign_event_staff_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1700000-0000-4000-8000-000000000003'))::text,true);
select is(((select array_agg(k order by k) from jsonb_object_keys(current_setting('entry.assignment')::jsonb) k))::text,(array['assigned_at','assigned_by','assignment_id','event_id','policy_version','staff_user_id']::text[])::text,'assignment exact keys');
select throws_ok($test$select public.assign_event_staff_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1700000-0000-4000-8000-000000000003')$test$,'23505');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000003',true);
select is(((select array_agg(k order by k) from jsonb_object_keys(public.list_assigned_events_v2()) k))::text,(array['items','policy_version','total']::text[])::text,'staff list envelope keys');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.list_assigned_events_v2()->'items'->0) k))::text,(array['assignment_id','can_prepare','ends_at','event_id','opened_at','organization_id','preparation_exists','roster_frozen_at','staff_user_id','starts_at','state','title']::text[])::text,'staff item exact keys');
select is((public.list_assigned_events_v2()->>'total')::text,('1')::text,'unregistered fixture hidden from staff');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)) k))::text,(array['assignment_id','can_prepare','checkpoints','ends_at','event_id','opened_at','organization_id','preparation_exists','roster_frozen_at','staff_user_id','starts_at','state','title']::text[])::text,'staff detail exact keys');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->'checkpoints'->0) k))::text,(array['closes_at','direction','id','label','opens_at']::text[])::text,'original Staff checkpoint fields');
select is((public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->>'can_prepare')::text,('false')::text,'unfrozen draft cannot prepare');
select throws_ok($test$select public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'42501');
select throws_ok($test$select public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'42501');
select throws_ok($test$select public.open_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,true)$test$,'42501');
select throws_ok($test$select public.list_assigned_events_v2(0,0)$test$,'22023');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000004',true);
select is((public.list_assigned_events_v2()->>'total')::text,('0')::text,'other staff empty');
select throws_ok($test$select public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)$test$,'42501');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000005',true);
select throws_ok($test$select public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'42501');
select throws_ok($test$select public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'42501');
select throws_ok($test$select public.open_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,true)$test$,'42501');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000007','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'42501');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000007',true);
select throws_ok($test$select public.list_assigned_events_v2()$test$,'42501');
reset role;
with e as (
  insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,target_year_levels,policy_version,state,created_at)
  values ('e1720000-0000-4000-8000-000000000004','e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000001','Separate actor request','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[4,5]::smallint[],2,'DRAFT',clock_timestamp())
  returning id,created_at
)
insert into offline_b1_private.event_creation_receipts(event_id,creator_id,organization_id,request_id,original_payload,created_at)
select id,'e1700000-0000-4000-8000-000000000001','e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001',
  jsonb_build_object('title','Separate actor request','starts_at','2090-01-01T09:00:00Z'::timestamptz,'ends_at','2090-01-01T14:00:00Z'::timestamptz,'target_year_levels',array[4,5]::smallint[]),created_at
from e;
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000001',true);
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'role')::text,('admin')::text,'platform admin scoped detail');
select set_config('entry.admin_receipt',(public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Separate actor request','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[]))::text,true);
select ok(((current_setting('entry.admin_receipt')::jsonb->>'event_id')::uuid<>(current_setting('entry.receipt')::jsonb->>'event_id')::uuid), 'actor-specific request namespace');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select set_config('entry.freeze',(public.freeze_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid))::text,true);
select is(((select array_agg(k order by k) from jsonb_object_keys(current_setting('entry.freeze')::jsonb) k))::text,(array['event_id','policy_version','roster_count','roster_frozen_at']::text[])::text,'freeze exact keys');
select is((current_setting('entry.freeze')::jsonb->>'roster_count')::text,('205')::text,'only active matching BSIT roster');
select throws_ok($test$select public.freeze_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'55000');
select throws_ok($test$select public.update_draft_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'  Updated synthetic  ','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'55000');
select throws_ok($test$select public.save_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000001','create','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1)$test$,'55000');
select throws_ok($test$select public.delete_event_checkpoint_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1730000-0000-4000-8000-000000000002')$test$,'55000');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'roster_frozen_at')::text,(current_setting('entry.freeze')::jsonb->>'roster_frozen_at')::text,'original freeze time retained');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,0)) k))::text,(array['event_id','items','policy_version','total']::text[])::text,'roster envelope');
select is(((select array_agg(k order by k) from jsonb_object_keys(public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,0)->'items'->0) k))::text,(array['frozen_at','program_code','student_id','student_name','year_level']::text[])::text,'roster item shape');
select is((public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,0)->>'total')::text,('205')::text,'roster total across pages');
select is((jsonb_array_length(public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,0)->'items'))::text,(200)::text,'roster first page size');
select is((jsonb_array_length(public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,200)->'items'))::text,(5)::text,'roster second page size');
select is((public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,200)->'items'->0->>'student_id')::text,('ENTRY-SYN-201')::text,'stable C order');
select is((public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,205)->'items')::text,('[]'::jsonb)::text,'empty tail page');
select throws_ok($test$select public.open_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,false)$test$,'22023');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'state')::text,('DRAFT')::text,'failed warning leaves DRAFT');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000003',true);
select is((public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->>'can_prepare')::text,('true')::text,'frozen DRAFT preparation offered');
select set_config('entry.prep',(public.prepare_offline_capture_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid,'e1740000-0000-4000-8000-000000000050'))::text,true);
select is((current_setting('entry.prep')::jsonb->>'prepared_event_state')::text,('DRAFT')::text,'B1 ordinary frozen draft preparation');
select is((public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->>'can_prepare')::text,('false')::text,'existing preparation cannot reissue');
select is((public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->>'preparation_exists')::text,('true')::text,'existing prep informational');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select set_config('entry.opened',(public.open_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,false))::text,true);
select is(((select array_agg(k order by k) from jsonb_object_keys(current_setting('entry.opened')::jsonb) k))::text,(array['active_assignment_count','event_id','event_state','opened_at','policy_version','prepared_assignment_count']::text[])::text,'open exact keys');
select is((current_setting('entry.opened')::jsonb->>'prepared_assignment_count')::text,('1')::text,'prepared Staff counted');
select is((current_setting('entry.opened')::jsonb->>'active_assignment_count')::text,('1')::text,'effective active Staff counted');
select throws_ok($test$select public.open_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,true)$test$,'55000');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'opened_at')::text,(current_setting('entry.opened')::jsonb->>'opened_at')::text,'original opening retained');
reset role;
with fixtures(event_id,request_id,title,target_year_levels) as (
  values
    ('e1720000-0000-4000-8000-000000000005'::uuid,'e1740000-0000-4000-8000-000000000003'::uuid,'Warning event'::text,array[5]::smallint[]),
    ('e1720000-0000-4000-8000-000000000006'::uuid,'e1740000-0000-4000-8000-000000000004'::uuid,'Empty roster'::text,array[6]::smallint[])
  union all
  select ('e1750000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
    ('e1760000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
    'Page synthetic '||i,array[5]::smallint[]
  from generate_series(1,201) i
), inserted as (
  insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,target_year_levels,
    policy_version,state,created_at)
  select event_id,'e1710000-0000-4000-8000-000000000001','e1700000-0000-4000-8000-000000000002',
    title,'2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',target_year_levels,2,'DRAFT',clock_timestamp()
  from fixtures
  returning id,title,starts_at,ends_at,target_year_levels,created_at
)
insert into offline_b1_private.event_creation_receipts
  (event_id,creator_id,organization_id,request_id,original_payload,created_at)
select i.id,'e1700000-0000-4000-8000-000000000002','e1710000-0000-4000-8000-000000000001',
  f.request_id,jsonb_build_object('title',i.title,'starts_at',i.starts_at,'ends_at',i.ends_at,
    'target_year_levels',i.target_year_levels),i.created_at
from inserted i join fixtures f on f.event_id=i.id;
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select set_config('entry.warning','e1720000-0000-4000-8000-000000000005',true);
select set_config('entry.empty','e1720000-0000-4000-8000-000000000006',true);
-- Historical warning fixture was seeded with the other v1 event receipts above.
select set_config('entry.warning_cp',(public.save_event_checkpoint_v2(current_setting('entry.warning')::uuid,'e1730000-0000-4000-8000-000000000003','create','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1))::text,true);
select set_config('entry.warning_freeze',(public.freeze_event_roster_v2(current_setting('entry.warning')::uuid))::text,true);
select throws_ok($test$select public.open_event_v2(current_setting('entry.warning')::uuid,null)$test$,'22023');
select throws_ok($test$select public.open_event_v2(current_setting('entry.warning')::uuid,false)$test$,'22023');
select set_config('entry.warning_open',(public.open_event_v2(current_setting('entry.warning')::uuid,true))::text,true);
select is((current_setting('entry.warning_open')::jsonb->>'prepared_assignment_count')::text,('0')::text,'explicit warning allows zero prepared');
select is((current_setting('entry.warning_open')::jsonb->>'active_assignment_count')::text,('0')::text,'explicit warning allows zero assignments');
-- Historical empty-roster fixture was seeded with the other v1 event receipts above.
select set_config('entry.empty_cp',(public.save_event_checkpoint_v2(current_setting('entry.empty')::uuid,'e1730000-0000-4000-8000-000000000004','create','Checkpoint A','IN','2090-01-01T10:00:00Z','2090-01-01T11:00:00Z',1))::text,true);
select throws_ok($test$select public.freeze_event_roster_v2(current_setting('entry.empty')::uuid)$test$,'22023');
select ok((public.get_managed_event_v2(current_setting('entry.empty')::uuid)->'roster_frozen_at'='null'::jsonb), 'empty freeze rolled back');
select throws_ok($test$select public.open_event_v2(current_setting('entry.empty')::uuid,true)$test$,'22023');
reset role;
update public.students set full_name='Updated master synthetic' where student_id='ENTRY-SYN-001';
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select is((public.get_event_roster_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,200,0)->'items'->0->>'student_name')::text,('Synthetic 1')::text,'frozen roster immutable snapshot');
do $test$
declare i integer; id uuid;
begin
  for i in 1..201 loop
    id:=('e1750000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid;
    perform public.assign_event_staff_v2(id,'e1700000-0000-4000-8000-000000000003');
  end loop;
end;
$test$;
select is((public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,0)->>'total')::text,('205')::text,'manager total over 200');
select is((jsonb_array_length(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,0)->'items'))::text,(200)::text,'manager first page');
select is((jsonb_array_length(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,200)->'items'))::text,(5)::text,'manager tail page');
select ok((not exists(select 1 from jsonb_array_elements(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,0)->'items') a join jsonb_array_elements(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,200)->'items') b on a->>'event_id'=b->>'event_id')), 'manager pages nonoverlap');
select is((public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,0)->'items')::text,(public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001',200,0)->'items')::text,'manager stable repeat page');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000003',true);
select is((public.list_assigned_events_v2(200,0)->>'total')::text,('202')::text,'staff total over 200');
select is((jsonb_array_length(public.list_assigned_events_v2(200,0)->'items'))::text,(200)::text,'staff first page');
select is((jsonb_array_length(public.list_assigned_events_v2(200,200)->'items'))::text,(2)::text,'staff tail page');
select ok((not exists(select 1 from jsonb_array_elements(public.list_assigned_events_v2(200,0)->'items') a join jsonb_array_elements(public.list_assigned_events_v2(200,200)->'items') b on a->>'event_id'=b->>'event_id')), 'staff pages nonoverlap');
reset role;
delete from offline_b1_private.entry_enabled_organizations where organization_id='e1710000-0000-4000-8000-000000000001';
select throws_ok($test$update offline_b1_private.event_creation_receipts set original_payload='{}'::jsonb where event_id=(current_setting('entry.receipt')::jsonb->>'event_id')::uuid$test$,'42501');
select throws_ok($test$delete from offline_b1_private.event_creation_receipts where event_id=(current_setting('entry.receipt')::jsonb->>'event_id')::uuid$test$,'42501');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select is((public.list_managed_events_v2('e1710000-0000-4000-8000-000000000001')->>'creation_enabled')::text,('false')::text,'gate removal stops new create');
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000009','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'42501');
select is((public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[]) - 'replayed')::text,(current_setting('entry.receipt')::jsonb - 'replayed')::text,'exact original replay after edit open gate removal');
select is((public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])->>'state')::text,('DRAFT')::text,'receipt historical DRAFT');
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'state')::text,('OPEN')::text,'registered event remains accessible');
select set_config('entry.closed',(public.close_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,'e1740000-0000-4000-8000-000000000051',jsonb_build_array(jsonb_build_object('checkpoint_id','e1730000-0000-4000-8000-000000000001','opens_at','2090-01-01T10:00:00Z','closes_at','2090-01-01T11:00:00Z')),false,'synthetic early closure'))::text,true);
select is((public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)->>'closed_at')::text,(current_setting('entry.closed')::jsonb->>'closed_at')::text,'actual authoritative closure');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000003',true);
select set_config('entry.prep_replay',(public.prepare_offline_capture_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid,'e1740000-0000-4000-8000-000000000050'))::text,true);
select is((current_setting('entry.prep_replay')::jsonb - 'replayed')::text,(current_setting('entry.prep')::jsonb - 'replayed')::text,'B1 receipt retained on gate removal');
select set_config('entry.complete',(public.complete_offline_preparation_v2((current_setting('entry.prep')::jsonb->>'preparation_id')::uuid,0))::text,true);
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select set_config('entry.seal',(public.seal_offline_uploads_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,true,false,'synthetic drained'))::text,true);
select set_config('entry.confirm',(public.confirm_offline_reconciliation_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,false,null))::text,true);
select set_config('entry.final',(public.finalize_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid))::text,true);
select is((current_setting('entry.final')::jsonb->>'record_count')::text,('205')::text,'registered event drainable through B2');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000003',true);
select is((public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->>'state')::text,('FINALIZED')::text,'terminal context discoverable');
select is((public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)->>'can_prepare')::text,('false')::text,'terminal context not preparation authority');
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select public.revoke_event_staff((current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid);
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000003',true);
select throws_ok($test$select public.get_assigned_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid)$test$,'42501');
select throws_ok($test$select public.prepare_offline_capture_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid,(current_setting('entry.assignment')::jsonb->>'assignment_id')::uuid,'e1740000-0000-4000-8000-000000000050')$test$,'42501');
reset role;
update public.organization_memberships set active=false where organization_id='e1710000-0000-4000-8000-000000000001' and user_id='e1700000-0000-4000-8000-000000000002';
set local role authenticated;
select set_config('request.jwt.claim.sub','e1700000-0000-4000-8000-000000000002',true);
select throws_ok($test$select public.create_event_v2('e1710000-0000-4000-8000-000000000001','e1740000-0000-4000-8000-000000000001','Entry synthetic original','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',array[5,4]::smallint[])$test$,'42501');
select throws_ok($test$select public.get_managed_event_v2((current_setting('entry.receipt')::jsonb->>'event_id')::uuid)$test$,'42501');
reset role;
select is((select count(*) from public.events where id='e1720000-0000-4000-8000-000000000002' and policy_version=1 and title='Legacy sentinel' and state='DRAFT')::text,(1)::text,'legacy sentinel unchanged');
select is((select count(*) from offline_b1_private.event_creation_receipts where event_id='e1720000-0000-4000-8000-000000000001')::text,(0)::text,'unregistered fixture never promoted');
select * from finish();
rollback;
