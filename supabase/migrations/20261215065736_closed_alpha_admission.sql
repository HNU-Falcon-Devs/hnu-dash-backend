-- Institutional by default. Only an operator may select a closed-alpha owner.
create table identity_private.admission (
  singleton boolean primary key default true check (singleton),
  alpha_owner uuid references auth.users(id)
);
insert into identity_private.admission default values;

create table identity_private.alpha_invites (
  email text primary key check (
    email = lower(email) and email ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$')
);
revoke all on identity_private.admission, identity_private.alpha_invites
  from public, anon, authenticated, service_role;
alter table identity_private.admission enable row level security;
alter table identity_private.alpha_invites enable row level security;

-- No settings row means deny. The owner exception is pinned to one existing
-- administrator, never to every administrator or to a JWT email claim.
create function identity_private.admitted(address text, actor uuid)
returns boolean language sql stable set search_path = '' as $$
  select lower(coalesce(address,'')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'
    and exists (
      select from identity_private.admission a
      where a.alpha_owner is null
        or (actor = a.alpha_owner and exists (
          select from public.platform_admins p where p.user_id = actor))
        or exists (select from identity_private.alpha_invites i
                   where i.email = lower(address))
    );
$$;
revoke all on function identity_private.admitted(text,uuid)
  from public, anon, authenticated, service_role;

create or replace function public.restrict_hnu_signup(event jsonb)
returns jsonb language sql stable security definer set search_path = '' as $$
  select case when identity_private.admitted(event->'user'->>'email', null)
    then '{}'::jsonb
    else jsonb_build_object('error',
      jsonb_build_object('http_code',403,'message','Account not eligible'))
  end;
$$;

create or replace function public.hnu_verified_user()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select from auth.users u where u.id = auth.uid()
      and u.email_confirmed_at is not null and u.is_anonymous is not true
      and identity_private.admitted(u.email, u.id)
  );
$$;

-- Installed separately on the alpha project's authenticator only. Runs before
-- REST tables and RPCs, including security definers with their own actor locks.
create function public.check_alpha_request()
returns void language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select from identity_private.admission where alpha_owner is null)
     and not public.hnu_verified_user() then
    raise insufficient_privilege using message = 'Account not eligible';
  end if;
end;
$$;
revoke all on function public.check_alpha_request() from public;
grant execute on function public.check_alpha_request() to anon, authenticated;
