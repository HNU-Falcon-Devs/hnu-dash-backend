-- Synthetic-only organization presentation authorization. No hosted execution.
begin;
select no_plan();
set local timezone='UTC';
create function pg_temp.id(n int) returns uuid language sql immutable as $$
  select ('db200000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
select pg_temp.id(n),'ux2-fictional-'||n||'@hnu.edu.ph',
  case when n=6 then null else now() end,'{"full_name":"Untrusted metadata"}'
from generate_series(1,7) n;
insert into public.platform_admins(user_id) values(pg_temp.id(4));
insert into public.organizations(id,slug,name) values
  (pg_temp.id(10),'ux2-fictional','Synthetic organization'),
  (pg_temp.id(11),'ux2-foreign','Synthetic foreign');
insert into public.organization_memberships(organization_id,user_id,role,active,granted_by)
select pg_temp.id(case when n=5 then 11 else 10 end),pg_temp.id(n),
  case when n=1 then 'leader' else 'staff' end,n<>7,pg_temp.id(4)
from unnest(array[1,2,3,5,6,7]) n;
insert into public.students(student_id,full_name,program_code,year_level,institutional_email)
values ('UX2-HEAD','Synthetic Head','TEST',1,'ux2-fictional-1@hnu.edu.ph'),
  ('UX2-STAFF','Synthetic Staff','TEST',2,'ux2-fictional-2@hnu.edu.ph');
insert into public.profiles(user_id,student_id) values
  (pg_temp.id(1),'UX2-HEAD'),(pg_temp.id(2),'UX2-STAFF');

-- Policy 1 and registered/unregistered Policy 2 fixtures. Registry rows are
-- owner-only synthetic setup, not a new creation API.
insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,policy_version)
select pg_temp.id(n),pg_temp.id(case when n=23 then 11 else 10 end),
  pg_temp.id(1),'Synthetic event '||n,'2090-01-01 09:00Z','2090-01-01 10:00Z',
  case when n>=24 then 2 else 1 end
from generate_series(20,26) n;
insert into offline_b1_private.event_creation_receipts
  (event_id,creator_id,organization_id,request_id,original_payload,created_at)
select pg_temp.id(n),pg_temp.id(1),pg_temp.id(10),pg_temp.id(n+100),
  case when n=26 then '{"obligation_version":2}'::jsonb else '{"fixture":true}'::jsonb end,
  now() from unnest(array[24,26]) n;
insert into offline_b1_private.a2_events(event_id,audience) values
  (pg_temp.id(26),'{"regular":{"mode":"disabled","pairs":[]},"officer":{"mode":"all_eligible","pairs":[]}}');
select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
insert into public.event_checkpoints(id,event_id,label,direction,opens_at,closes_at)
values(pg_temp.id(30),pg_temp.id(20),'Synthetic checkpoint','IN','2090-01-01 09:00Z','2090-01-01 10:00Z');
insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
values(pg_temp.id(20),'UX2-STAFF','Synthetic Staff','TEST',2,now());
update public.events set state='OPEN',opened_at=now(),roster_frozen_at=now()
where id in (pg_temp.id(20),pg_temp.id(23),pg_temp.id(24),pg_temp.id(25));
insert into public.event_staff(id,event_id,staff_user_id,assigned_by) values
  (pg_temp.id(40),pg_temp.id(21),pg_temp.id(2),pg_temp.id(1)),
  (pg_temp.id(41),pg_temp.id(24),pg_temp.id(2),pg_temp.id(1)),
  (pg_temp.id(42),pg_temp.id(25),pg_temp.id(2),pg_temp.id(1));

create function pg_temp.events() returns jsonb language sql as $$
  select public.list_organization_event_summaries_v1(pg_temp.id(10))
$$;
create function pg_temp.people() returns jsonb language sql as $$
  select public.list_organization_people_v1(pg_temp.id(10))
$$;
create function pg_temp.summary(n int) returns jsonb language sql as $$
  select item from jsonb_array_elements(pg_temp.events()) item
  where item->>'event_id'=pg_temp.id(n)::text
$$;

select ok(not exists (
  select from unnest(array['anon','service_role']) r cross join unnest(array[
    'public.list_organization_event_summaries_v1(uuid,integer,integer)',
    'public.list_organization_people_v1(uuid,integer,integer)']) f
  where has_function_privilege(r,f,'EXECUTE')
),'no anonymous/service role execution');
select ok(has_function_privilege('authenticated','public.list_organization_event_summaries_v1(uuid,integer,integer)','EXECUTE')
  and has_function_privilege('authenticated','public.list_organization_people_v1(uuid,integer,integer)','EXECUTE'),
  'authenticated-only API');
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(2)::text,true);
select is(jsonb_array_length(pg_temp.events()),3,'Staff sees opened summaries and assigned draft only');
select is(pg_temp.summary(20),jsonb_build_object(
  'event_id',pg_temp.id(20),'organization_id',pg_temp.id(10),'policy_version',1,
  'title','Synthetic event 20','starts_at','2090-01-01 09:00Z'::timestamptz,
  'ends_at','2090-01-01 10:00Z'::timestamptz,'state','OPEN','assigned',false),
  'exact minimal unassigned legacy summary');
select is(pg_temp.summary(21)->>'assigned','true','assigned legacy draft visible');
select is(pg_temp.summary(24)->>'assigned','true','registered successor assignment visible');
select ok(pg_temp.summary(22) is null and pg_temp.summary(23) is null
  and pg_temp.summary(25) is null and pg_temp.summary(26) is null,
  'unassigned drafts, foreign events and unregistered fixture excluded');
select is(public.list_organization_event_summaries_v1(pg_temp.id(10),1,1),
  jsonb_build_array(pg_temp.summary(21)),'deterministic schedule and ID paging');
select is(public.list_organization_event_summaries_v1(pg_temp.id(10),1,3),'[]'::jsonb,'terminal page');
select is(pg_temp.people(),
  '[{"role":"leader","full_name":"Synthetic Head"},{"role":"staff","full_name":"Synthetic Staff"},{"role":"staff","full_name":null}]'::jsonb,
  'exact directory projection, own and other admitted active members, no untrusted names');
select is(public.list_organization_people_v1(pg_temp.id(10),1,2),
  '[{"role":"staff","full_name":null}]'::jsonb,'directory paging');
select is(public.list_organization_people_v1(pg_temp.id(10),1,3),'[]'::jsonb,'directory terminal page');
select is((select count(*)::int from public.events where id=pg_temp.id(20)),0,'raw unassigned event remains hidden');
select is((select count(*)::int from public.event_checkpoints where event_id=pg_temp.id(20)),0,'checkpoint remains hidden');
select is((select count(*)::int from public.event_roster where event_id=pg_temp.id(20)),0,'roster remains hidden');
select is(public.can_access_assigned_event(pg_temp.id(20)),false,'summary is not assignment authority');
select throws_ok('select public.prepare_offline_capture(pg_temp.id(20),pg_temp.id(90))','42501');
select throws_ok('select public.list_organization_event_summaries_v1(pg_temp.id(11))','42501','Organization unavailable','foreign events denied');
select throws_ok('select public.list_organization_people_v1(pg_temp.id(11))','42501','Organization unavailable','foreign people denied');
select throws_ok('select public.list_organization_event_summaries_v1(null)','22023','Invalid organization read','null organization');
select throws_ok('select public.list_organization_event_summaries_v1(pg_temp.id(10),101)','22023','Invalid organization read','bounded event page');
select throws_ok('select public.list_organization_people_v1(pg_temp.id(10),null)','22023','Invalid organization read','null page size');
select throws_ok('select public.list_organization_people_v1(pg_temp.id(10),100,-1)','22023','Invalid organization read','negative offset');

select set_config('request.jwt.claim.sub',pg_temp.id(3)::text,true);
select is(jsonb_array_length(pg_temp.events()),2,'unassigned Staff sees both opened policies');
select is(pg_temp.summary(24)->>'assigned','false','no borrowed assignment');
select throws_ok('select public.get_assigned_event_v2(pg_temp.id(24),pg_temp.id(41))','42501');
select throws_ok('select public.prepare_offline_capture_v2(pg_temp.id(24),pg_temp.id(41),pg_temp.id(91))','42501');
select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
select is(jsonb_array_length(pg_temp.events()),5,'Head sees authorized drafts and opened summaries');
select is(pg_temp.summary(21)->>'assigned','false','Head membership does not imply Staff assignment');
select is(pg_temp.summary(26)->>'policy_version','2','registered A2 draft visible to Head');
select set_config('request.jwt.claim.sub',pg_temp.id(4)::text,true);
select throws_ok('select pg_temp.events()','42501','Organization unavailable','Admin without membership denied');
select throws_ok('select pg_temp.people()','42501','Organization unavailable','Admin alone cannot read directory');
select set_config('request.jwt.claim.sub',pg_temp.id(6)::text,true);
select throws_ok('select pg_temp.events()','42501','Organization unavailable','unconfirmed member denied');
select throws_ok('select pg_temp.people()','42501','Organization unavailable','unconfirmed directory denied');

reset role;
-- Revoked assignment remains historical evidence; only informational OPEN
-- summary remains, while the revoked DRAFT disappears.
update public.event_staff set revoked_at=clock_timestamp(),revoked_by=pg_temp.id(1)
where id in (pg_temp.id(40),pg_temp.id(41));
update public.students set active=false where student_id='UX2-STAFF';
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(2)::text,true);
select ok(pg_temp.summary(21) is null,'revoked draft no longer visible');
select is(pg_temp.summary(24)->>'assigned','false','revoked opened event only informational');
select throws_ok('select public.get_assigned_event_v2(pg_temp.id(24),pg_temp.id(41))','42501');
select is(pg_temp.people(),
  '[{"role":"leader","full_name":"Synthetic Head"},{"role":"staff","full_name":null},{"role":"staff","full_name":null}]'::jsonb,
  'stale identity removes name without untrusted fallback');
reset role;
update public.organization_memberships set active=false,revision=revision+1 where user_id=pg_temp.id(2);
set local role authenticated;
select throws_ok('select pg_temp.events()','42501','Organization unavailable','same-session membership revocation');
select throws_ok('select pg_temp.people()','42501','Organization unavailable','same-session directory revocation');
reset role;

-- Closed-alpha admission: caller and directory targets are checked directly.
update identity_private.admission set alpha_owner=pg_temp.id(4);
insert into identity_private.alpha_invites values ('ux2-fictional-3@hnu.edu.ph');
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(3)::text,true);
select is(jsonb_array_length(pg_temp.events()),2,'admitted member sees summaries');
select is(pg_temp.people(),'[{"role":"staff","full_name":null}]'::jsonb,'non-admitted directory targets excluded');
reset role;
delete from identity_private.alpha_invites where email='ux2-fictional-3@hnu.edu.ph';
set local role authenticated;
select throws_ok('select pg_temp.events()','42501','Organization unavailable','same-session alpha revocation');
select throws_ok('select pg_temp.people()','42501','Organization unavailable','alpha directory denied');
reset role;
update identity_private.admission set alpha_owner=null;
update public.organizations set active=false where id=pg_temp.id(10);
set local role authenticated;
select set_config('request.jwt.claim.sub',pg_temp.id(1)::text,true);
select throws_ok('select pg_temp.events()','42501','Organization unavailable','inactive organization denied');
select throws_ok('select pg_temp.people()','42501','Organization unavailable','inactive organization directory denied');
reset role;
select * from finish();
rollback;
