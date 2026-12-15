-- Included by the existing supabase test db step on a reset local database.
begin;
select plan(14);
insert into auth.users(id,email,email_confirmed_at) values
 ('aaaaaaaa-aaaa-4000-8000-000000000001','alpha-owner@hnu.edu.ph',now()),
 ('aaaaaaaa-aaaa-4000-8000-000000000002','alpha-peer@hnu.edu.ph',now()),
 ('aaaaaaaa-aaaa-4000-8000-000000000003','alpha-other@example.test',now());
insert into public.platform_admins values ('aaaaaaaa-aaaa-4000-8000-000000000001');
set local request.jwt.claim.sub='aaaaaaaa-aaaa-4000-8000-000000000002';
select ok(public.hnu_verified_user(), 'institutional default');
select ok(not has_schema_privilege('authenticated','identity_private','usage'), 'private policy schema');
select ok(not has_table_privilege('anon','identity_private.alpha_invites','select'), 'no anonymous invite reads');
update identity_private.admission set alpha_owner='aaaaaaaa-aaaa-4000-8000-000000000001';
select ok(not public.hnu_verified_user(), 'existing session denied');
select ok(public.restrict_hnu_signup('{"user":{"email":"alpha-peer@hnu.edu.ph"}}') ? 'error', 'uninvited signup denied');
insert into identity_private.alpha_invites values ('alpha-peer@hnu.edu.ph');
select is(public.restrict_hnu_signup('{"user":{"email":"ALPHA-peer@hnu.edu.ph"}}'), '{}'::jsonb, 'approved signup');
select ok(public.restrict_hnu_signup('{"user":{"email":"alpha-peer@hnu.edu.ph.invalid"}}') ? 'error', 'lookalike denied');
select ok(public.hnu_verified_user() and not public.is_platform_admin(), 'invite grants no role');
select lives_ok('select public.check_alpha_request()', 'invited session admitted');
update auth.users set email_confirmed_at=null where id=auth.uid();
select ok(not public.hnu_verified_user(), 'unconfirmed denied');
update auth.users set email_confirmed_at=now() where id=auth.uid();
delete from identity_private.alpha_invites where email='alpha-peer@hnu.edu.ph';
select throws_ok('select public.check_alpha_request()', '42501', 'Account not eligible', 'revoked session denied');
set local request.jwt.claim.sub='aaaaaaaa-aaaa-4000-8000-000000000003';
select ok(not public.hnu_verified_user(), 'outside domain denied');
set local request.jwt.claim.sub='aaaaaaaa-aaaa-4000-8000-000000000001';
select ok(public.is_platform_admin(), 'verified owner retained');
delete from identity_private.admission;
select ok(not public.hnu_verified_user(), 'missing policy must deny');
select * from finish();
rollback;
