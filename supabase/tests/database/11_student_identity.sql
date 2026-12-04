begin;
select no_plan();

insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
values
('a1000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','admin@hnu.edu.ph',now(),now(),now()),
('a1000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated',' Student@HNU.EDU.PH ',now(),now(),now()),
('a1000000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','missing@hnu.edu.ph',now(),now(),now()),
('a1000000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','unconfirmed@hnu.edu.ph',null,now(),now()),
('a1000000-0000-4000-8000-000000000005','00000000-0000-0000-0000-000000000000','authenticated','authenticated','retired@hnu.edu.ph',now(),now(),now()),
('a1000000-0000-4000-8000-000000000006','00000000-0000-0000-0000-000000000000','authenticated','authenticated','officer@hnu.edu.ph',now(),now(),now());
insert into public.platform_admins(user_id) values('a1000000-0000-4000-8000-000000000001');
insert into public.organizations(id,slug,name) values
('a1000000-0000-4000-8000-000000000011','first-org','First Org'),
('a1000000-0000-4000-8000-000000000012','second-org','Second Org');
insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
('a1000000-0000-4000-8000-000000000011','a1000000-0000-4000-8000-000000000006','leader','a1000000-0000-4000-8000-000000000001'),
('a1000000-0000-4000-8000-000000000012','a1000000-0000-4000-8000-000000000006','staff','a1000000-0000-4000-8000-000000000001');
insert into public.students(student_id,full_name,program_code,year_level,active) values
('00000001','Legacy Student','BSIT',1,true),
('00000002','Retired Student','BSIT',2,false);
insert into public.profiles(user_id,student_id) values
('a1000000-0000-4000-8000-000000000003','00000001');
select throws_ok($q$insert into public.students(student_id,full_name,program_code,year_level,institutional_email)
 values('BAD-EMAIL','Bad Synthetic','BSIT',1,'not-hnu@example.test')$q$,'23514');

select ok(not has_table_privilege('authenticated','public.profiles','SELECT'),
 'raw historical links are not selectable');
select ok(not has_table_privilege('authenticated','public.students','SELECT'),
 'roster remains private');
select ok(not has_schema_privilege('authenticated','identity_private','USAGE'),
 'internal identity schema is inaccessible');
select ok(not has_function_privilege('authenticated','public.bind_student_account(uuid,text)','EXECUTE'),
 'old binding RPC is no longer callable');

set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000001',true);
select is(public.import_student_identities('[{"student_id":"00000003","full_name":"Synthetic Student","program_code":"BSIT","year_level":3,"institutional_email":" Student@HNU.EDU.PH "}]'),1,
 'admin imports one five-field identity');
select is(public.import_student_identities('[{"student_id":"00000002","full_name":"Retired Student","program_code":"BSIT","year_level":2,"institutional_email":"retired@hnu.edu.ph"}]'),1,
 'retired row gains an email without activation');
select throws_ok($q$select public.import_student_identities('[{"student_id":"00000004","full_name":"Wrong","program_code":"BSIT","year_level":1,"institutional_email":"student@hnu.edu.ph"}]')$q$,'23505');
select throws_ok($q$select public.import_student_identities('[{"student_id":"00000003","full_name":"Wrong","program_code":"BSIT","year_level":1,"institutional_email":"changed@hnu.edu.ph"}]')$q$,'23505');
select throws_ok($q$select public.import_student_identities('[{"student_id":"00000004","full_name":"One","program_code":"BSIT","year_level":1,"institutional_email":"same@hnu.edu.ph"},{"student_id":"00000005","full_name":"Two","program_code":"BSIT","year_level":2,"institutional_email":"SAME@HNU.EDU.PH"}]')$q$,'23505');
select throws_ok($q$select public.import_student_identities('[{"student_id":"00000004","full_name":"One","program_code":"BSIT","year_level":1,"institutional_email":"one@hnu.edu.ph"},{"student_id":"00000005","full_name":"","program_code":"BSIT","year_level":2,"institutional_email":"two@hnu.edu.ph"}]')$q$,'22023');
select throws_ok($q$select public.bind_student_account('a1000000-0000-4000-8000-000000000002','00000001')$q$,'42501');
reset role;
select is((select count(*)::int from public.students),3,'failed batches are atomic');
select is((select institutional_email from public.students where student_id='00000003'),
 'student@hnu.edu.ph','import stores exact normalized email');
select ok(not (select active from public.students where student_id='00000002'),
 'import does not reactivate retired rows');
select is((select student_id from public.profiles where user_id='a1000000-0000-4000-8000-000000000003'),
 '00000001','legacy historical link preserved');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000001',true);
select is(public.import_students('[{"student_id":"00000003","full_name":"Four Field Edit","program_code":"BSIT","year_level":3}]'),1,
 'old import still supports non-identity maintenance');
reset role;
select is((select institutional_email from public.students where student_id='00000003'),
 'student@hnu.edu.ph','four-field import cannot overwrite identity');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000001',true);
select is(public.import_student_identities('[{"student_id":"00000006","full_name":"Unconfirmed Roster","program_code":"BSIT","year_level":1,"institutional_email":"unconfirmed@hnu.edu.ph"}]'),1,
 'active roster entry may await email confirmation');
reset role;
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
values
('a1000000-0000-4000-8000-000000000008','00000000-0000-0000-0000-000000000000','authenticated','authenticated','absent-profile@hnu.edu.ph',now(),now(),now()),
('a1000000-0000-4000-8000-000000000009','00000000-0000-0000-0000-000000000000','authenticated','authenticated',' padded@hnu.edu.ph ',now(),now(),now());
insert into public.platform_admins(user_id) values('a1000000-0000-4000-8000-000000000009');
insert into public.organization_memberships(organization_id,user_id,role,granted_by)
values('a1000000-0000-4000-8000-000000000011','a1000000-0000-4000-8000-000000000009','staff','a1000000-0000-4000-8000-000000000001');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000001',true);
select is(public.import_student_identities('[{"student_id":"00000007","full_name":"Absent Profile","program_code":"BSIT","year_level":1,"institutional_email":"absent-profile@hnu.edu.ph"}]'),1,
 'admin imports a separate absent-profile fixture');
select ok(public.my_account_identity()->>'platform_admin'='true',
 'verified platform administrator is projected as effective admin');
reset role;
insert into public.profiles(user_id,student_id) values
 ('a1000000-0000-4000-8000-000000000006','00000003');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000002',true);
select is(public.onboard_student_identity()->>'status','not_linked',
 'student already linked to another account cannot be taken');
select throws_ok($q$update public.students set full_name='Forgery' where student_id='00000003'$q$,'42501');
select throws_ok($q$insert into public.profiles(user_id,student_id)
 values('a1000000-0000-4000-8000-000000000002','00000002')$q$,'42501');
reset role;
delete from public.profiles where user_id='a1000000-0000-4000-8000-000000000006';
insert into public.profiles(user_id,student_id)
 values('a1000000-0000-4000-8000-000000000002','00000002');
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000002',true);
select is(public.onboard_student_identity()->>'status','not_linked',
 'caller linked to another student cannot silently rebind');
reset role;
delete from public.profiles where user_id='a1000000-0000-4000-8000-000000000002';
insert into public.profiles(user_id,student_id,linked_at)
 values('a1000000-0000-4000-8000-000000000002',null,'2030-01-02 03:04:05+00');
select is((select count(*)::int from public.profiles
 where user_id='a1000000-0000-4000-8000-000000000002' and student_id is null),1,
 'existing unlinked profile is present before onboarding');

set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000002',true);
select is(public.onboard_student_identity()->>'status','linked',
 'existing NULL-student profile links by exact normalized match');
select is(public.onboard_student_identity()->>'status','linked',
 'same existing-profile mapping is idempotent');
select is(public.my_account_identity()->'student'->>'student_id','00000003',
 'caller sees own canonical text ID');
select is(public.my_account_identity()->'student'->>'full_name','Four Field Edit',
 'caller sees only linked own name');
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'),0,
 'student cannot see foreign roles');

select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000003',true);
select is(public.onboard_student_identity()->>'status','not_linked','legacy link does not imply live binding');
select is(public.my_account_identity()->'student','null'::jsonb,'legacy mismatch cannot read student');
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000004',true);
select is(public.onboard_student_identity()->>'status','not_linked','unconfirmed caller denied');
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000005',true);
select is(public.onboard_student_identity()->>'status','not_linked','inactive roster denied');
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000006',true);
select is(public.onboard_student_identity()->>'status','not_linked','unlinked officer remains unlinked');
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'),2,
 'officer retains both independent org roles');
select ok(public.hnu_verified_user(),
 'ordinary confirmed officer passes existing Backend verification');
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000009',true);
select ok(not public.hnu_verified_user(),
 'outer-padded email does not pass existing Backend verification');
select is(public.my_account_identity()->>'verified_email','padded@hnu.edu.ph',
 'A1a normalization still recognizes the padded address');
select is(jsonb_array_length(public.my_account_identity()->'organization_roles'),0,
 'unverified account receives no effective organization roles');
select is(public.my_account_identity()->>'platform_admin','false',
 'unverified account receives no effective platform admin claim');
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000008',true);
select is(public.onboard_student_identity()->>'status','linked',
 'caller with absent profile row links successfully');
select is(public.onboard_student_identity()->>'status','linked',
 'absent-profile mapping retries idempotently');

reset role;
select is((select linked_at from public.profiles
 where user_id='a1000000-0000-4000-8000-000000000002'),
 '2030-01-02 03:04:05+00'::timestamptz,
 'linking existing NULL profile preserves unrelated profile data');
select is((select count(*)::int from public.profiles
 where user_id='a1000000-0000-4000-8000-000000000002' and student_id='00000003'),1,
 'NULL-profile onboarding keeps exactly one profile row');
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
values ('a1000000-0000-4000-8000-000000000007','00000000-0000-0000-0000-000000000000','authenticated','authenticated','STUDENT@hnu.edu.ph',null,now(),now());
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000002',true);
select is(public.my_account_identity()->'student','null'::jsonb,
 'observed ambiguous Auth email denies linked read');
select is(public.onboard_student_identity()->>'status','not_linked',
 'observed duplicate Auth email denies onboarding');
reset role;
delete from auth.users where id='a1000000-0000-4000-8000-000000000007';
update auth.users set email='changed@hnu.edu.ph'
where id='a1000000-0000-4000-8000-000000000002';
set local role authenticated;
select set_config('request.jwt.claim.sub','a1000000-0000-4000-8000-000000000002',true);
select is(public.my_account_identity()->'student','null'::jsonb,
 'Auth email change invalidates own linked read');
select is(public.onboard_student_identity()->>'status','not_linked',
 'stale profile cannot silently rebind');

select * from finish();
rollback;
