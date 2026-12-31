-- Synthetic identities and session evidence live only inside this rolled-back test.
begin;
select no_plan();
create function pg_temp.id(n int) returns uuid language sql immutable as $$
  select ('db220000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
create function pg_temp.mail(n int) returns text language sql as $$
  select 'invite-test-'||n||'@hnu.edu.ph'
$$;
create function pg_temp.login(n int) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub',pg_temp.id(n)::text,true);
  perform set_config('request.jwt.claims',jsonb_build_object('sub',pg_temp.id(n),
    'session_id',pg_temp.id(n+100),'email',pg_temp.mail(3))::text,true);
end;
$$;
create function pg_temp.issue(n int, events uuid[] default '{}') returns jsonb language sql as $$
  select public.issue_staff_invitation(pg_temp.id(50),pg_temp.id(n+200),upper(pg_temp.mail(n)),events)
$$;

insert into auth.users(id,email,email_confirmed_at)
  select pg_temp.id(n),pg_temp.mail(n),now() from generate_series(1,15) n;
insert into auth.identities(user_id,provider,provider_id,identity_data)
  select pg_temp.id(n),'google',pg_temp.id(n)::text,
    jsonb_build_object('email',pg_temp.mail(n),'email_verified',true) from generate_series(1,15) n;
insert into auth.sessions(id,user_id)
  select pg_temp.id(n+100),pg_temp.id(n) from generate_series(1,15) n;
insert into auth.mfa_amr_claims(id,session_id,authentication_method,created_at,updated_at)
  select gen_random_uuid(),pg_temp.id(n+100),'oauth',now(),now() from generate_series(1,15) n;
insert into public.platform_admins(user_id) values(pg_temp.id(1));
insert into public.organizations(id,slug,name) values
  (pg_temp.id(50),'invites-one','Synthetic One'),(pg_temp.id(51),'invites-two','Synthetic Two');
insert into offline_b1_private.a2_population(organization_id,program_code,year_level)
  values(pg_temp.id(50),'BSCS',3);
insert into public.students(student_id,full_name,program_code,year_level,active,institutional_email)
  values('INV-0003','Invite Student Three','BSCS',3,true,pg_temp.mail(3)),
        ('INV-0005','Invite Student Five','BSCS',3,true,pg_temp.mail(5));
insert into public.profiles(user_id,student_id)
  values(pg_temp.id(3),'INV-0003'),(pg_temp.id(5),'INV-0005');
insert into public.organization_memberships(organization_id,user_id,role,granted_by)
  values(pg_temp.id(50),pg_temp.id(2),'leader',pg_temp.id(1));
insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,policy_version)
  select pg_temp.id(n),pg_temp.id(case when n=63 then 51 else 50 end),pg_temp.id(1),
    'Synthetic event '||n,'2090-01-01 09:00Z','2090-01-01 10:00Z',case when n in (61,62) then 2 else 1 end
  from generate_series(60,64) n;
insert into offline_b1_private.event_creation_receipts
  (event_id,creator_id,organization_id,request_id,original_payload,created_at)
  values(pg_temp.id(61),pg_temp.id(1),pg_temp.id(50),gen_random_uuid(),'{"fixture":true}',now());

select ok(not has_function_privilege('anon','public.activate_staff_invitations()','execute')
  and not has_table_privilege('authenticated','membership_private.staff_invitations','select')
  and not has_function_privilege('service_role','public.activate_staff_invitations()','execute'),'private ACLs');
set local role authenticated;
select pg_temp.login(3);
select throws_ok('select pg_temp.issue(4)','42501','Forbidden','ordinary actor denied');
select throws_ok('select public.list_staff_invitations(pg_temp.id(50))','42501','Forbidden','ordinary inspection denied');
select pg_temp.login(2);
select throws_ok($$select public.issue_staff_invitation(pg_temp.id(51),gen_random_uuid(),pg_temp.mail(3))$$,
  '42501','Forbidden','foreign Head denied');
select throws_ok('select pg_temp.issue(2)','22023','Invalid invitation','self grant refused');
select is(pg_temp.issue(3,array[pg_temp.id(63)])->>'status','invalid_input','foreign event denied');
select is(pg_temp.issue(3,array[pg_temp.id(62)])->>'status','invalid_input','unregistered v2 denied');
select is(pg_temp.issue(3,array[pg_temp.id(61),pg_temp.id(60)])->>'status','pending','Head can invite');
select is(pg_temp.issue(3,array[pg_temp.id(60),pg_temp.id(61)])->>'status','pending','canonical replay');
select is(pg_temp.issue(3)->>'status','request_mismatch','payload mismatch');
select is(public.issue_staff_invitation(pg_temp.id(50),pg_temp.id(203),pg_temp.mail(15),
  array[pg_temp.id(60),pg_temp.id(61)]),'{"status":"request_mismatch"}'::jsonb,'pending recipient mismatch');
select is(jsonb_array_length(public.list_staff_invitations(pg_temp.id(50))),1,'one visible pending row');
select is(pg_temp.issue(4)->>'status','pending','empty event list supported');
select is(pg_temp.issue(5)->>'status','pending','invite bound to Head tenure');
select pg_temp.login(1);
select is(public.issue_staff_invitation(pg_temp.id(50),gen_random_uuid(),pg_temp.mail(3))->>'status',
  'pending_conflict','another manager cannot replace the invitation');
select is(public.cancel_staff_invitation(pg_temp.id(50),
  (select (x->>'invitation_id')::uuid from jsonb_array_elements(public.list_staff_invitations(pg_temp.id(50))) x
    where x->>'email'=pg_temp.mail(4)))->>'status','cancelled','admin cancels');
select is(pg_temp.issue(6)->>'status','pending','admin issues');
select is(pg_temp.issue(7,array[pg_temp.id(60),pg_temp.id(64)])->>'status','pending','multi-event request');
select set_config('invites.admin_id',pg_temp.issue(6)->>'invitation_id',true);
select pg_temp.login(2);
select throws_ok($$select public.cancel_staff_invitation(pg_temp.id(50),
  current_setting('invites.admin_id')::uuid)$$,'42501','Forbidden','Head cannot cancel administrator request');
select pg_temp.login(4);
select is(public.activate_staff_invitations()->>'activated','0','cancelled target and forged JWT email grant nothing');
select pg_temp.login(3);
reset role;
select ok((select bool_and(expires_at-issued_at=interval '336 hours') from membership_private.staff_invitations),
  '14 elapsed days');
update identity_private.admission set alpha_owner=pg_temp.id(1);
select throws_ok('select public.activate_staff_invitations()','42501','Verified Google session required','not alpha admission');
insert into identity_private.alpha_invites values(pg_temp.mail(2)),(pg_temp.mail(3));
update auth.mfa_amr_claims set authentication_method='password' where session_id=pg_temp.id(103);
select throws_ok('select public.activate_staff_invitations()','42501','Verified Google session required','password session denied');
update auth.mfa_amr_claims set authentication_method='oauth' where session_id=pg_temp.id(103);
update auth.identities set identity_data=identity_data||jsonb_build_object('email',pg_temp.mail(4)) where user_id=pg_temp.id(3);
select throws_ok('select public.activate_staff_invitations()','42501','Verified Google session required','mismatched Google email');
update auth.identities set identity_data=identity_data||jsonb_build_object('email',pg_temp.mail(3)) where user_id=pg_temp.id(3);
insert into auth.users(id,email,is_sso_user) values(pg_temp.id(30),upper(pg_temp.mail(3)),true);
select throws_ok('select public.activate_staff_invitations()','42501','Verified Google session required','ambiguous identity denied');
delete from auth.users where id=pg_temp.id(30);
update auth.users set email_confirmed_at=null where id=pg_temp.id(3);
select throws_ok('select public.activate_staff_invitations()','42501','Verified Google session required','unconfirmed target');
update auth.users set email_confirmed_at=now() where id=pg_temp.id(3);
set local role authenticated;
select is(public.activate_staff_invitations()->>'activated','1','Google target activates');
select is(public.activate_staff_invitations()->>'activated','0','retry grants nothing');
select is(public.list_assigned_events_v2()->>'total','1','successor assignment discovered');
reset role;
select is((select count(*)::int from public.event_staff where staff_user_id=pg_temp.id(3)
  and assigned_by=pg_temp.id(2) and revoked_at is null),2,'both periods attributed to issuer');
select ok(exists(select from membership_private.operation_audit where actor_uid=pg_temp.id(2)
  and target_uid=pg_temp.id(3) and operation='head_assign' and outcome='assigned'
  and membership->>'revision'='1'),'existing audit snapshot');
select ok((select student_id from public.profiles where user_id=pg_temp.id(3))='INV-0003'
  and not public.is_platform_admin(),'existing student binding preserved and no admin grant');
update identity_private.admission set alpha_owner=null;
-- A cleared address cannot authenticate even an exact retry. Return no prior
-- outcome or details for either input. Keep issuer, tenure and event set fixed.
select pg_temp.login(2);
select is(public.issue_staff_invitation(pg_temp.id(50),pg_temp.id(200+n),pg_temp.mail(recipient),events),
  '{"status":"request_not_replayable"}'::jsonb, outcome || case when recipient=n then ' exact' else ' changed' end)
from (values (3,'activated',array[pg_temp.id(60),pg_temp.id(61)]),(4,'cancelled','{}'::uuid[])) t(n,outcome,events)
cross join lateral (values(n),(15)) r(recipient);
update public.organization_memberships set revision=revision+2 where user_id=pg_temp.id(2);
select pg_temp.login(5);
select is(public.activate_staff_invitations()->>'failed','1','changed Head tenure');
update membership_private.staff_invitations set issued_at=issued_at-interval '15 days',
  expires_at=expires_at-interval '15 days' where email=pg_temp.mail(6);
select pg_temp.login(6);
select is(public.activate_staff_invitations()->>'expired','1','expired invitation inert');
update public.events set state='OPEN',opened_at=now(),roster_frozen_at=now() where id=pg_temp.id(64);
update public.events set state='SYNCING',closed_at=now(),closed_by=pg_temp.id(1) where id=pg_temp.id(64);
select pg_temp.login(7);
select is(public.activate_staff_invitations()->>'failed','1','event closed after issuance');
select pg_temp.login(1);
select is(public.issue_staff_invitation(pg_temp.id(50),pg_temp.id(200+n),pg_temp.mail(recipient),events),
  '{"status":"request_not_replayable"}'::jsonb, outcome || case when recipient=n then ' exact' else ' changed' end)
from (values (6,'expired','{}'::uuid[]),(7,'failed',array[pg_temp.id(60),pg_temp.id(64)])) t(n,outcome,events)
cross join lateral (values(n),(15)) r(recipient);
select is(pg_temp.issue(8,array[pg_temp.id(60),pg_temp.id(61)])->>'status','pending','conflict setup');
insert into public.event_staff(event_id,staff_user_id,assigned_by)
  values(pg_temp.id(61),pg_temp.id(8),pg_temp.id(1));
select pg_temp.login(8);
select is(public.activate_staff_invitations()->>'failed','1','assignment conflict');
select ok(not exists(select from public.organization_memberships where user_id in (pg_temp.id(7),pg_temp.id(8)))
  and not exists(select from public.event_staff where event_id=pg_temp.id(60)
  and staff_user_id in (pg_temp.id(7),pg_temp.id(8))),'no partial membership or first assignment');
select pg_temp.login(1);
select is(pg_temp.issue(3)->>'status','pending','issue does not enumerate accounts');
select pg_temp.login(3);
select is(public.activate_staff_invitations()->>'failed','1','existing membership never overwritten');
select pg_temp.login(1);
select is(pg_temp.issue(9)->>'status','pending','issuer loss setup');
delete from public.platform_admins where user_id=pg_temp.id(1);
select pg_temp.login(9);
insert into public.platform_admins(user_id) values(pg_temp.id(1));
select is(public.activate_staff_invitations()->>'activated','0','admin regrant cannot revive an old invitation');
select is((select failure from membership_private.staff_invitations where request_id=pg_temp.id(209)),
  'authority_lost','admin removal persisted');
select pg_temp.login(1);
select is(pg_temp.issue(10)->>'status','pending','inactive organization setup');
update public.organizations set active=false where id=pg_temp.id(50);
select pg_temp.login(10);
select is(public.activate_staff_invitations()->>'failed','1','inactive organization');
update public.organizations set active=true where id=pg_temp.id(50);
select pg_temp.login(1);
select is(pg_temp.issue(11)->>'status','pending','membership only');
select pg_temp.login(11);
select is(public.activate_staff_invitations()->>'activated','1','no events required');
select ok(not exists(select from public.event_staff where staff_user_id=pg_temp.id(11)), 'no implicit events');
select pg_temp.login(1);
select is(public.update_org_member(pg_temp.id(50),pg_temp.id(3),'staff',false,1)->>'status',
  'updated','existing revocation path works');
select pg_temp.login(3);
select is(public.activate_staff_invitations()->>'activated','0','no resurrection on replay');
select is((select count(*)::int from public.event_staff where staff_user_id=pg_temp.id(3)
  and revoked_at is not null),2,'assignment history preserved');
select pg_temp.login(2);
select is(jsonb_array_length(public.list_staff_invitations(pg_temp.id(50))),0,'new Head tenure sees no previous targets');
select ok(not exists(select from membership_private.staff_invitations where email is not null or resolved_at is null),
  'terminal receipts retained without addresses');
select ok(exists(select from membership_private.staff_invitations where request_id=pg_temp.id(203)
  and status='activated' and issuer=pg_temp.id(2) and resolved_by=pg_temp.id(3)
  and cardinality(assignment_ids)=2 and membership->>'revision'='1'),
  'grant receipt survives later membership revocation');
select is(membership_private.prune_staff_invitations(100),0,'fresh outcomes retained');
select * from finish();
rollback;
