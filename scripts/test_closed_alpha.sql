-- Disposable local database only. Run with psql -v ON_ERROR_STOP=1.
begin;
insert into auth.users(id,email,email_confirmed_at) values
 ('aaaaaaaa-aaaa-4000-8000-000000000001','alpha-owner@hnu.edu.ph',now()),
 ('aaaaaaaa-aaaa-4000-8000-000000000002','alpha-peer@hnu.edu.ph',now()),
 ('aaaaaaaa-aaaa-4000-8000-000000000003','alpha-other@example.test',now());
insert into public.platform_admins values ('aaaaaaaa-aaaa-4000-8000-000000000001');
set local request.jwt.claim.sub='aaaaaaaa-aaaa-4000-8000-000000000002';
do $$
begin
  assert public.hnu_verified_user(), 'institutional default';
  assert not has_schema_privilege('authenticated','identity_private','usage');
  assert not has_table_privilege('anon','identity_private.alpha_invites','select');
  update identity_private.admission set alpha_owner='aaaaaaaa-aaaa-4000-8000-000000000001';
  assert not public.hnu_verified_user(), 'existing session denied';
  assert public.restrict_hnu_signup('{"user":{"email":"alpha-peer@hnu.edu.ph"}}') ? 'error';
  insert into identity_private.alpha_invites values ('alpha-peer@hnu.edu.ph');
  assert public.restrict_hnu_signup('{"user":{"email":"ALPHA-peer@hnu.edu.ph"}}') = '{}'::jsonb;
  assert public.restrict_hnu_signup('{"user":{"email":"alpha-peer@hnu.edu.ph.invalid"}}') ? 'error';
  assert public.hnu_verified_user() and not public.is_platform_admin();
  perform public.check_alpha_request();
  update auth.users set email_confirmed_at=null where id=auth.uid();
  assert not public.hnu_verified_user();
  update auth.users set email_confirmed_at=now() where id=auth.uid();
  delete from identity_private.alpha_invites where email='alpha-peer@hnu.edu.ph';
  begin
    perform public.check_alpha_request();
    raise exception 'revoked session admitted';
  exception when insufficient_privilege then null;
  end;
  set local request.jwt.claim.sub='aaaaaaaa-aaaa-4000-8000-000000000003';
  assert not public.hnu_verified_user();
  set local request.jwt.claim.sub='aaaaaaaa-aaaa-4000-8000-000000000001';
  assert public.is_platform_admin(), 'verified owner retained';
  delete from identity_private.admission;
  assert not public.hnu_verified_user(), 'missing policy must deny';
end $$;
rollback;
