-- Synthetic actors 1 Head, 2 linked Staff, 3 unlinked Staff, 4 Admin, 5 foreign Staff.
begin;
select no_plan();
create function pg_temp.id(n int) returns uuid language sql immutable as $$
  select ('db180000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
select pg_temp.id(n),'pilot-test-'||n||'@hnu.edu.ph',now(),'{"full_name":"Untrusted"}'
from generate_series(1,5) n;
insert into public.platform_admins(user_id) values(pg_temp.id(4));
insert into public.organizations(id,slug,name) values
  (pg_temp.id(10),'pilot-test','Synthetic'),(pg_temp.id(11),'pilot-other','Synthetic other');
insert into public.organization_memberships(organization_id,user_id,role,granted_by)
select pg_temp.id(case when n=5 then 11 else 10 end),pg_temp.id(n),
  case when n=1 then 'leader' else 'staff' end,pg_temp.id(4)
from unnest(array[1,2,3,5]) n;
insert into public.students(student_id,full_name,program_code,year_level,institutional_email)
select 'TEST-'||n,'Synthetic '||n,'TEST',1,'pilot-test-'||n||'@hnu.edu.ph'
from generate_series(1,2) n;
insert into public.profiles(user_id,student_id) select pg_temp.id(n),'TEST-'||n from generate_series(1,2) n;
insert into offline_b1_private.entry_enabled_organizations values(pg_temp.id(10));
insert into offline_b1_private.a2_enabled_organizations values(pg_temp.id(10));

create function pg_temp.make_event(n int) returns jsonb language sql as $$
  select public.create_event_obligations_v2(pg_temp.id(10),pg_temp.id(n),'Synthetic event',
    now(),now()+interval '1 hour',
    '{"regular":{"mode":"disabled","pairs":[]},"officer":{"mode":"all_eligible","pairs":[]}}')
$$;
create function pg_temp.event_id() returns uuid language sql as $$
  select (current_setting('test.receipt')::jsonb->>'event_id')::uuid
$$;
create function pg_temp.candidates() returns jsonb language sql as $$
  select public.list_staff_candidates_v1(pg_temp.id(10),'event',pg_temp.event_id())
$$;
create function pg_temp.designations() returns jsonb language sql as $$
  select public.list_staff_candidates_v1(pg_temp.id(10),'settlement')
$$;
create function pg_temp.eligibility() returns jsonb language sql as $$
  select public.get_publication_eligibility_v1(pg_temp.id(10))
$$;

select ok(not exists (
  select from unnest(array['anon','service_role']) r cross join unnest(array[
    'public.list_staff_candidates_v1(uuid,text,uuid,integer,integer)',
    'public.get_publication_eligibility_v1(uuid)']) f where has_function_privilege(r,f,'EXECUTE')
),'anonymous and service roles have no execute');
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(4)::text,true);
select public.set_organization_population_v2(pg_temp.id(10),'[{"program_code":"TEST","year_level":1}]');
select is(pg_temp.eligibility(),'{"status":"disabled"}'::jsonb,'Admin sees disabled A4');
select throws_ok('select pg_temp.designations()','42501','Staff unavailable','Admin alone cannot designate');

select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
select set_config('test.receipt',pg_temp.make_event(20)::text,true);
select is(pg_temp.designations(), '[{"user_id":"db180000-0000-4000-8000-000000000002","full_name":"Synthetic 2"}]'::jsonb,
  'linked Head sees only linked Staff and exact fields');
select is(public.list_staff_candidates_v1(pg_temp.id(10),'event',pg_temp.event_id(),1,0),
  pg_temp.designations(),'first event page has institutional name');
select is(public.list_staff_candidates_v1(pg_temp.id(10),'event',pg_temp.event_id(),1,1),
  '[{"user_id":"db180000-0000-4000-8000-000000000003","full_name":null}]'::jsonb,
  'verified unlinked Staff retain UUID without metadata');
select is(public.list_staff_candidates_v1(pg_temp.id(10),'event',pg_temp.event_id(),1,2),
  '[]'::jsonb,'empty page excludes foreign Staff');
select throws_ok($$select public.list_staff_candidates_v1(pg_temp.id(10),'settlement',null,101)$$,
  '22023','Invalid Staff request','bounded pages');
select throws_ok($$select public.list_staff_candidates_v1(pg_temp.id(10),'event')$$,
  '22023','Invalid Staff request','no event-free enumeration');
select throws_ok($$select public.list_staff_candidates_v1(pg_temp.id(11),'event',pg_temp.event_id())$$,
  '42501','Staff unavailable','foreign organization');
select throws_ok($$select public.list_staff_candidates_v1(pg_temp.id(11),'settlement')$$,
  '42501','Staff unavailable','foreign designation');
select throws_ok('select public.get_publication_eligibility_v1(pg_temp.id(11))',
  '42501','Publication eligibility unavailable','foreign gate');
select is(public.assign_event_staff_v2(pg_temp.event_id(),pg_temp.id(3))->>'staff_user_id',
  pg_temp.id(3)::text,'unlinked verified Staff assignable');
select is(pg_temp.candidates(),pg_temp.designations(),'assigned user removed from event selection');
select set_config('request.jwt.claim.sub',pg_temp.id(2)::text,true);
select throws_ok('select pg_temp.candidates()','42501','Staff unavailable','ordinary Staff');
select throws_ok('select pg_temp.designations()','42501','Staff unavailable','Staff cannot designate');
select throws_ok('select pg_temp.eligibility()','42501','Publication eligibility unavailable','Staff cannot inspect gate');
select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
select is(public.set_settlement_grant_v1(pg_temp.id(10),pg_temp.id(2),true,1,1,0,pg_temp.id(22))->>'replayed',
  'false','linked Staff designation succeeds');
select is(public.set_settlement_grant_v1(pg_temp.id(10),pg_temp.id(2),true,1,1,0,pg_temp.id(22))->>'replayed',
  'true','exact designation retry');
select set_config('request.jwt.claim.sub',pg_temp.id(2)::text,true);
select throws_ok('select pg_temp.designations()','42501','Staff unavailable','delegate cannot designate');
select set_config('request.jwt.claim.sub',pg_temp.id(4)::text,true);
select is(jsonb_array_length(pg_temp.candidates()),1,'Admin can assign');
select throws_ok($$select public.list_staff_candidates_v1(pg_temp.id(11),'event',pg_temp.event_id())$$,
  '42501','Staff unavailable','even Admin must match event organization');
reset role;
update public.organization_memberships set active=false,revision=revision+1 where user_id=pg_temp.id(2);
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
select is(pg_temp.candidates(),'[]'::jsonb,'inactive Staff excluded');
select is(pg_temp.designations(),'[]'::jsonb,'inactive designation target excluded');
reset role;
update public.organization_memberships set active=true,revision=revision+1 where user_id=pg_temp.id(2);
update public.students set active=false where student_id='TEST-2';
insert into offline_b1_private.a4_enabled_organizations values(pg_temp.id(10));
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
select is(pg_temp.candidates(),'[{"user_id":"db180000-0000-4000-8000-000000000002","full_name":null}]'::jsonb,
  'inactive identity removes label');
select is(pg_temp.designations(),'[]'::jsonb,'inactive identity cannot be designated');
select is(pg_temp.eligibility(),'{"status":"enabled"}'::jsonb,'A4 enabled');
select is(pg_temp.make_event(20),current_setting('test.receipt')::jsonb||'{"replayed":true}'::jsonb,
  'exact replay after gate change preserves receipt');
select set_config('test.enrolled',pg_temp.make_event(21)->>'event_id',true);
reset role;
select ok(not exists(select from offline_b1_private.a4_event_config where event_id=pg_temp.event_id())
  and exists(select from offline_b1_private.a4_event_config where event_id=current_setting('test.enrolled')::uuid),
  'only new creation enrolled');

delete from offline_b1_private.entry_enabled_organizations where organization_id=pg_temp.id(10);
update auth.users set email_confirmed_at=null where id=pg_temp.id(2);
update public.students set active=false where student_id='TEST-1';
set local role authenticated;
select is(pg_temp.candidates(),'[]'::jsonb,'unconfirmed Staff excluded');
select throws_ok('select pg_temp.designations()','42501','Staff unavailable','stale Head link');
select is(pg_temp.eligibility(),'{"status":"unavailable"}'::jsonb,'Entry required even with A4');
reset role;
insert into offline_b1_private.entry_enabled_organizations values(pg_temp.id(10));
delete from offline_b1_private.a2_enabled_organizations where organization_id=pg_temp.id(10);
update public.students set active=true where student_id='TEST-1';
set local role authenticated;
select is(pg_temp.eligibility(),'{"status":"unavailable"}'::jsonb,'A2 required even with A4');
select is(pg_temp.make_event(20)->>'replayed','true','preflight cannot prohibit authorized replay');
reset role;
update public.organization_memberships set active=false,revision=revision+1 where user_id=pg_temp.id(1);
set local role authenticated;
select throws_ok('select pg_temp.candidates()','42501','Staff unavailable','revoked manager');
select throws_ok('select pg_temp.designations()','42501','Staff unavailable','revoked Head');
select throws_ok('select pg_temp.eligibility()','42501','Publication eligibility unavailable','revoked creator');
reset role;
update public.organizations set active=false where id=pg_temp.id(10);
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(4)::text,true);
select throws_ok('select pg_temp.candidates()','42501','Staff unavailable','inactive organization even for Admin');
select throws_ok('select pg_temp.eligibility()','42501','Publication eligibility unavailable','inactive creation context');
reset role;
select * from finish();
rollback;
