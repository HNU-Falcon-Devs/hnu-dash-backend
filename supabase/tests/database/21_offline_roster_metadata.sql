-- Synthetic-only rollback fixtures. The routine is exercised as authenticated
-- (not the database owner), with the original preparation RPCs unchanged.
begin;
select plan(48);
set local timezone='UTC';

insert into auth.users(id,email,email_confirmed_at) values
 ('d2100000-0000-4000-8000-000000000001','roster-synthetic-admin@hnu.edu.ph',now()),
 ('d2100000-0000-4000-8000-000000000002','roster-synthetic-owner@hnu.edu.ph',now()),
 ('d2100000-0000-4000-8000-000000000003','roster-synthetic-peer@hnu.edu.ph',now()),
 ('d2100000-0000-4000-8000-000000000004','roster-synthetic-other@hnu.edu.ph',now());
insert into public.platform_admins(user_id) values ('d2100000-0000-4000-8000-000000000001');
insert into public.organizations(id,slug,name) values
 ('d2200000-0000-4000-8000-000000000001','roster-synthetic','Synthetic roster org'),
 ('d2200000-0000-4000-8000-000000000002','roster-other','Synthetic other org');
insert into public.organization_memberships(organization_id,user_id,role,active,granted_by) values
 ('d2200000-0000-4000-8000-000000000001','d2100000-0000-4000-8000-000000000002','staff',true,'d2100000-0000-4000-8000-000000000001'),
 ('d2200000-0000-4000-8000-000000000001','d2100000-0000-4000-8000-000000000003','staff',true,'d2100000-0000-4000-8000-000000000001'),
 ('d2200000-0000-4000-8000-000000000002','d2100000-0000-4000-8000-000000000004','staff',true,'d2100000-0000-4000-8000-000000000001');
insert into public.students(student_id,full_name,program_code,year_level)
select 'TEST-'||lpad(i::text,4,'0'),'Synthetic Student '||i,'BSIT',3
from generate_series(1,1001) i;
insert into public.students(student_id,full_name,program_code,year_level) values
 ('000-A','Synthetic Upper', 'BSIT',2),('000-a','Synthetic Lower','BSIT',4);

set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000001';
insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,policy_version)
select ('d2300000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
 'd2200000-0000-4000-8000-000000000001','d2100000-0000-4000-8000-000000000001',
 'Synthetic metadata event '||i,now()-interval '1 hour',now()+interval '3 hours',
 case when i=1 then 1 else 2 end
from generate_series(1,5) i;
insert into public.event_checkpoints(event_id,label,direction,opens_at,closes_at)
select id,'Synthetic checkpoint','IN',starts_at,ends_at from public.events
where id::text like 'd2300000-%';
insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
select e.id,s.student_id,s.full_name,s.program_code,s.year_level,now()
from public.events e cross join public.students s
where (e.id='d2300000-0000-4000-8000-000000000001' and s.student_id in ('000-A','000-a'))
 or (e.id='d2300000-0000-4000-8000-000000000002' and (s.student_id in ('000-A','000-a') or s.student_id between 'TEST-0001' and 'TEST-0099'))
 or (e.id='d2300000-0000-4000-8000-000000000003' and s.student_id between 'TEST-0001' and 'TEST-1001')
 or (e.id='d2300000-0000-4000-8000-000000000004' and s.student_id between 'TEST-0001' and 'TEST-1000')
 or (e.id='d2300000-0000-4000-8000-000000000005' and s.student_id='TEST-0001');
update public.events set roster_frozen_at=now() where id::text like 'd2300000-%';
update public.events set offline_enabled=true where id='d2300000-0000-4000-8000-000000000001';
update public.events set state='OPEN',opened_at=now() where id='d2300000-0000-4000-8000-000000000001';
insert into public.event_staff(id,event_id,staff_user_id,assigned_by,assigned_at)
select ('d2400000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
 ('d2300000-0000-4000-8000-'||lpad(i::text,12,'0'))::uuid,
 'd2100000-0000-4000-8000-000000000002','d2100000-0000-4000-8000-000000000001',now()
from generate_series(1,5) i;
insert into public.event_staff(id,event_id,staff_user_id,assigned_by) values
 ('d2400000-0000-4000-8000-000000000006','d2300000-0000-4000-8000-000000000002',
  'd2100000-0000-4000-8000-000000000003','d2100000-0000-4000-8000-000000000001');

-- Separate historical Policy 1 preparation, already expired.
insert into public.offline_preparations(id,request_id,event_id,assignment_id,staff_user_id,issued_at,expires_at) values
 ('d2500000-0000-4000-8000-000000000009','d2600000-0000-4000-8000-000000000009',
  'd2300000-0000-4000-8000-000000000001','d2400000-0000-4000-8000-000000000001',
  'd2100000-0000-4000-8000-000000000002',now()-interval '2 hours',now()-interval '1 hour');

-- Change the current CSV-derived student identity, not the frozen snapshot.
update public.students set full_name='Synthetic revised name',year_level=5 where student_id='000-A';

select ok(not has_function_privilege('anon','public.list_offline_preparation_roster(uuid,text,integer)','execute'),'anon v1 ACL');
select ok(not has_function_privilege('anon','public.list_offline_preparation_roster_v2(uuid,text,integer)','execute'),'anon v2 ACL');
select ok(not has_function_privilege('service_role','public.list_offline_preparation_roster_v2(uuid,text,integer)','execute'),'no service-role grant');
select ok(not has_function_privilege('authenticated','offline_b1_private.roster_metadata_page(integer,uuid,text,integer)','execute'),'private helper cannot be called directly');

set local role authenticated;
set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000002';
select set_config('roster.p1',public.prepare_offline_capture('d2300000-0000-4000-8000-000000000001','d2600000-0000-4000-8000-000000000001')::text,true);
select set_config('roster.p2',public.prepare_offline_capture_v2('d2300000-0000-4000-8000-000000000002','d2400000-0000-4000-8000-000000000002','d2600000-0000-4000-8000-000000000002')::text,true);
select set_config('roster.big',public.prepare_offline_capture_v2('d2300000-0000-4000-8000-000000000003','d2400000-0000-4000-8000-000000000003','d2600000-0000-4000-8000-000000000003')::text,true);
select set_config('roster.cap',public.prepare_offline_capture_v2('d2300000-0000-4000-8000-000000000004','d2400000-0000-4000-8000-000000000004','d2600000-0000-4000-8000-000000000004')::text,true);
select set_config('roster.life',public.prepare_offline_capture_v2('d2300000-0000-4000-8000-000000000005','d2400000-0000-4000-8000-000000000005','d2600000-0000-4000-8000-000000000005')::text,true);
select set_config('roster.r1',public.list_offline_preparation_roster((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)::text,true);
select set_config('roster.r2',public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid)::text,true);

select is(current_setting('roster.r1')::jsonb->'students','[{"student_id":"000-A","full_name":"Synthetic Upper","year_level":2},{"student_id":"000-a","full_name":"Synthetic Lower","year_level":4}]'::jsonb,'v1 exact frozen projection despite student edits');
select is(current_setting('roster.r1')::jsonb->>'display_expires_at',current_setting('roster.p1')::jsonb->>'expires_at','v1 original lease expiry');
select is(current_setting('roster.r1')::jsonb->>'next_cursor',null::text,'v1 terminal cursor');
select is(current_setting('roster.r2')::jsonb->'students'->0,'{"student_id":"000-A","full_name":"Synthetic Upper","year_level":2}'::jsonb,'v2 frozen projection');
select is(current_setting('roster.r2')::jsonb->'students'->1->>'student_id','000-a','case-sensitive ordering');
select is(current_setting('roster.r2')::jsonb->>'roster_frozen_at',current_setting('roster.p2')::jsonb->>'roster_frozen_at','v2 original snapshot');
select is(current_setting('roster.r2')::jsonb->>'staff_user_id',current_setting('roster.p2')::jsonb->>'staff_user_id','original owner');
select is(current_setting('roster.r2')::jsonb->>'assignment_id',current_setting('roster.p2')::jsonb->>'assignment_id','original assignment');
select is((current_setting('roster.r2')::jsonb->>'display_expires_at')::timestamptz-(current_setting('roster.r2')::jsonb->>'server_now')::timestamptz,interval '24 hours','v2 independent display expiration');
select is((current_setting('roster.r2')::jsonb->>'total_count')::int,101,'whole roster count');
select is(jsonb_array_length(current_setting('roster.r2')::jsonb->'students'),100,'default page bound');
select is(current_setting('roster.r2')::jsonb->>'next_cursor','TEST-0098','cursor is last returned exact ID');
select set_config('roster.last',public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,current_setting('roster.r2')::jsonb->>'next_cursor')::text,true);
select is(current_setting('roster.last')::jsonb->'students','[{"student_id":"TEST-0099","full_name":"Synthetic Student 99","year_level":3}]'::jsonb,'last page no gap or duplicate');
select is(current_setting('roster.last')::jsonb->>'next_cursor',null::text,'final page terminal');
select is((current_setting('roster.last')::jsonb->>'total_count')::int,101,'stable count');
select is((public.list_offline_preparation_roster_v2((current_setting('roster.cap')::jsonb->>'preparation_id')::uuid)->>'total_count')::int,1000,'exact cap available');
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.big')::jsonb->>'preparation_id')::uuid)$q$,'55000');
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,null,101)$q$,'22023');
select throws_ok($q$select public.list_offline_preparation_roster((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid,null,0)$q$,'22023');
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,' 000-A')$q$,'22023');
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,'NONEXISTENT')$q$,'22023');
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)$q$,'42501');
select throws_ok($q$select public.list_offline_preparation_roster((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid)$q$,'42501');
select throws_ok($q$select public.list_offline_preparation_roster('d2500000-0000-4000-8000-000000000009')$q$,'55000');
select is(public.prepare_offline_capture('d2300000-0000-4000-8000-000000000001','d2600000-0000-4000-8000-000000000001')-'replayed',current_setting('roster.p1')::jsonb-'replayed','v1 preparation receipt unchanged');
select is(public.prepare_offline_capture_v2('d2300000-0000-4000-8000-000000000002','d2400000-0000-4000-8000-000000000002','d2600000-0000-4000-8000-000000000002')-'replayed',current_setting('roster.p2')::jsonb-'replayed','v2 preparation receipt unchanged');

set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000003';
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,'000-A')$q$,'42501');
set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000004';
select throws_ok($q$select public.list_offline_preparation_roster((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)$q$,'42501');
set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000001';
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid)$q$,'42501');

reset role;
update identity_private.admission set alpha_owner='d2100000-0000-4000-8000-000000000001';
set local role authenticated;
set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000002';
select throws_ok($q$select public.list_offline_preparation_roster((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)$q$,'42501');
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,'000-A')$q$,'42501');
reset role;
insert into identity_private.alpha_invites values ('roster-synthetic-owner@hnu.edu.ph');
set local role authenticated;
select lives_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,'000-A')$q$,'admitted owner can continue');
reset role;
update auth.users set email_confirmed_at=null where id='d2100000-0000-4000-8000-000000000002';
set local role authenticated;
select throws_ok($q$select public.list_offline_preparation_roster((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)$q$,'42501');
reset role;
update auth.users set email_confirmed_at=now() where id='d2100000-0000-4000-8000-000000000002';
update identity_private.admission set alpha_owner=null;

-- Policy 2 DRAFT and OPEN authorize display; the actual closure RPC ends
-- disclosure while status recovery remains available.
update public.events set roster_frozen_at=now()-interval '1 second'
where id='d2300000-0000-4000-8000-000000000005';
set local role authenticated;
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.life')::jsonb->>'preparation_id')::uuid)$q$,'55000');
reset role;
update public.events set roster_frozen_at=now(),state='OPEN',opened_at=now()
where id='d2300000-0000-4000-8000-000000000005';
set local role authenticated;
select lives_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.life')::jsonb->>'preparation_id')::uuid)$q$,'open v2 display');
reset role;
set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000001';
select public.close_event_v2('d2300000-0000-4000-8000-000000000005','d2600000-0000-4000-8000-000000000010',
  (select jsonb_agg(jsonb_build_object('checkpoint_id',id,'opens_at',opens_at,'closes_at',closes_at))
   from public.event_checkpoints where event_id='d2300000-0000-4000-8000-000000000005'),false,'Synthetic early closure');
set local role authenticated;
set local request.jwt.claim.sub='d2100000-0000-4000-8000-000000000002';
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.life')::jsonb->>'preparation_id')::uuid)$q$,'55000');
select is(public.get_offline_preparation_status_v2((current_setting('roster.life')::jsonb->>'preparation_id')::uuid)->>'event_state','SYNCING','closed v2 recovery remains available');
reset role;

-- Existing completion accounting/seal records block disclosure, not recovery.
insert into offline_b1_private.accounting_v2(preparation_id,disposition,uploaded_count,declared_count,accounted_at,accounted_by)
values ((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid,'completed',0,0,now(),'d2100000-0000-4000-8000-000000000002');
insert into public.offline_upload_seals(event_id,sealed_at,sealed_by)
values ('d2300000-0000-4000-8000-000000000001',now(),'d2100000-0000-4000-8000-000000000001');
set local role authenticated;
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid)$q$,'55000');
select throws_ok($q$select public.list_offline_preparation_roster((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)$q$,'55000');
select is(public.get_offline_preparation_status_v2((current_setting('roster.p2')::jsonb->>'preparation_id')::uuid)->>'disposition','completed','accounted status remains recoverable');
select ok((public.get_offline_preparation_status((current_setting('roster.p1')::jsonb->>'preparation_id')::uuid)->>'sealed_at') is not null,'sealed legacy status remains recoverable');

reset role;
update public.organizations set active=false where id='d2200000-0000-4000-8000-000000000001';
set local role authenticated;
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.cap')::jsonb->>'preparation_id')::uuid)$q$,'42501');
reset role;
update public.organizations set active=true where id='d2200000-0000-4000-8000-000000000001';
update public.organization_memberships set active=false where organization_id='d2200000-0000-4000-8000-000000000001' and user_id='d2100000-0000-4000-8000-000000000002';
set local role authenticated;
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.cap')::jsonb->>'preparation_id')::uuid)$q$,'42501');
reset role;
update public.organization_memberships set active=true where organization_id='d2200000-0000-4000-8000-000000000001' and user_id='d2100000-0000-4000-8000-000000000002';
insert into public.event_staff(event_id,staff_user_id,assigned_by) values
 ('d2300000-0000-4000-8000-000000000004','d2100000-0000-4000-8000-000000000002','d2100000-0000-4000-8000-000000000001');
set local role authenticated;
select throws_ok($q$select public.list_offline_preparation_roster_v2((current_setting('roster.cap')::jsonb->>'preparation_id')::uuid)$q$,'42501');
reset role;
select * from finish();
rollback;
