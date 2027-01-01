begin;
select plan(20);

insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) values
 ('a1b00000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1b-admin@hnu.edu.ph',now(),now(),now()),
 ('a1b00000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1b-head@hnu.edu.ph',now(),now(),now()),
 ('a1b00000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1b-staff@hnu.edu.ph',now(),now(),now()),
 ('a1b00000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1b-outsider@hnu.edu.ph',now(),now(),now());
insert into public.platform_admins(user_id) values('a1b00000-0000-4000-8000-000000000001');
insert into public.organizations(id,slug,name) values
 ('a1b10000-0000-4000-8000-000000000001','a1b-one','A1b synthetic one'),
 ('a1b10000-0000-4000-8000-000000000002','a1b-two','A1b synthetic two');
insert into offline_b1_private.a2_population(organization_id,program_code,year_level) values
 ('a1b10000-0000-4000-8000-000000000001','BSCS',3);
insert into public.students(student_id,full_name,program_code,year_level,active,institutional_email) values
 ('A1B-0003','A1b Staff Student','BSCS',3,true,'a1b-staff@hnu.edu.ph');
insert into public.profiles(user_id,student_id) values
 ('a1b00000-0000-4000-8000-000000000003','A1B-0003');
insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
 ('a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000002','leader','a1b00000-0000-4000-8000-000000000001'),
 ('a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000004','leader','a1b00000-0000-4000-8000-000000000001'),
 ('a1b10000-0000-4000-8000-000000000002','a1b00000-0000-4000-8000-000000000003','staff','a1b00000-0000-4000-8000-000000000001');
update public.organization_memberships set active=false where organization_id='a1b10000-0000-4000-8000-000000000001' and user_id='a1b00000-0000-4000-8000-000000000004';
insert into public.events(id,organization_id,created_by,title,starts_at,ends_at) values
 ('a1b20000-0000-4000-8000-000000000001','a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000001','Synthetic event','2040-01-01','2040-01-02'),
 ('a1b20000-0000-4000-8000-000000000002','a1b10000-0000-4000-8000-000000000002','a1b00000-0000-4000-8000-000000000001','Other org event','2040-01-01','2040-01-02');
insert into membership_private.signing_keys(audience,secret,signing)
 values('synthetic-a1b',extensions.gen_random_bytes(32),true);

select ok(not has_schema_privilege('authenticated','membership_private','USAGE'),'private helpers remain hidden');
select ok(not has_function_privilege('anon','public.assign_head_staff(uuid,text,uuid,text)','EXECUTE'),'anonymous lacks Head assignment grant');
select ok(has_function_privilege('authenticated','public.assign_head_staff(uuid,text,uuid,text)','EXECUTE'),'authenticated may invoke guarded Head RPC');

set local role authenticated;
select set_config('request.jwt.claim.sub','a1b00000-0000-4000-8000-000000000004',true);
select throws_ok($qa$select public.prepare_head_staff_assignment('a1b10000-0000-4000-8000-000000000001','a1b-staff@hnu.edu.ph')$qa$,'42501');
select set_config('request.jwt.claim.sub','a1b00000-0000-4000-8000-000000000002',true);
select throws_ok($qa$select public.prepare_head_staff_assignment('a1b10000-0000-4000-8000-000000000002','a1b-staff@hnu.edu.ph')$qa$,'42501');
select throws_ok($qa$select public.update_head_staff('a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000002',false,1)$qa$,'42501');
select is(public.prepare_head_staff_assignment('a1b10000-0000-4000-8000-000000000001','invalid')->>'status','invalid_input','invalid email denied');
do $qa$ begin perform set_config('a1b.intent',public.prepare_head_staff_assignment('a1b10000-0000-4000-8000-000000000001','a1b-staff@hnu.edu.ph')::text,true); end $qa$;
select is(current_setting('a1b.intent')::jsonb->>'status','intent_issued','Head intent issued');
do $qa$ begin perform set_config('a1b.grant',public.assign_head_staff('a1b10000-0000-4000-8000-000000000001','a1b-staff@hnu.edu.ph',
 (current_setting('a1b.intent')::jsonb->>'request_id')::uuid,current_setting('a1b.intent')::jsonb->>'intent_token')::text,true); end $qa$;
select is(current_setting('a1b.grant')::jsonb->>'status','assigned','Head grants Staff');
select is((public.assign_head_staff('a1b10000-0000-4000-8000-000000000001','a1b-staff@hnu.edu.ph',
 (current_setting('a1b.intent')::jsonb->>'request_id')::uuid,current_setting('a1b.intent')::jsonb->>'intent_token')->>'replayed')::boolean,true,'Head receipt replay');
select is(public.assign_head_staff('a1b10000-0000-4000-8000-000000000001','a1b-outsider@hnu.edu.ph',
 (current_setting('a1b.intent')::jsonb->>'request_id')::uuid,current_setting('a1b.intent')::jsonb->>'intent_token')->>'status','request_mismatch','changed target denied');
select throws_ok($qa$select public.update_head_staff('a1b10000-0000-4000-8000-000000000002','a1b00000-0000-4000-8000-000000000003',false,1)$qa$,'42501');
select is(public.update_head_staff('a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000004',false,2)->>'status','membership_unavailable','inactive leader row hidden from Head update');
do $qa$ begin perform set_config('a1b.assignment',public.assign_event_staff('a1b20000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000003')::text,true); end $qa$;
reset role;
insert into public.event_staff(event_id,staff_user_id,assigned_by)
 values('a1b20000-0000-4000-8000-000000000002','a1b00000-0000-4000-8000-000000000003','a1b00000-0000-4000-8000-000000000001');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1b00000-0000-4000-8000-000000000002',true);
select is(public.update_head_staff('a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000003',false,1)->>'status','updated','Head deactivates Staff');
select is((select count(*)::int from public.event_staff where id=current_setting('a1b.assignment')::uuid and revoked_by='a1b00000-0000-4000-8000-000000000002' and revoked_at is not null),1,'same-org period revoked with Head attribution');
reset role;
select is((select count(*)::int from public.event_staff where event_id='a1b20000-0000-4000-8000-000000000002' and revoked_at is null),1,'other org period unaffected');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1b00000-0000-4000-8000-000000000002',true);
select is(public.update_head_staff('a1b10000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000003',true,2)->>'status','updated','Head reactivates Staff');
select is((select count(*)::int from public.event_staff where id=current_setting('a1b.assignment')::uuid and revoked_at is not null),1,'reactivation does not revive old period');
select is((select count(*)::int from public.event_staff where event_id='a1b20000-0000-4000-8000-000000000001' and revoked_at is null),0,'fresh assignment required');
select isnt(public.assign_event_staff('a1b20000-0000-4000-8000-000000000001','a1b00000-0000-4000-8000-000000000003'),current_setting('a1b.assignment')::uuid,'explicit fresh assignment uses a new period');
select * from finish();
rollback;
