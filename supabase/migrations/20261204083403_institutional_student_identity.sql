-- A1a: roster email is authoritative only when populated. Historical rows and links remain.
begin;

alter table public.students add column institutional_email text
  check (institutional_email is null or
    (membership_private.valid_email(institutional_email) is not null and
     institutional_email = membership_private.valid_email(institutional_email)));
create unique index students_institutional_email_unique
  on public.students(institutional_email) where institutional_email is not null;

-- Keep the old RPC shape so stale clients fail closed. The old implementation
-- could silently reassign a profile without an authoritative roster match.
create or replace function public.bind_student_account(actor_id uuid, sid text)
returns void language plpgsql security definer set search_path = ''
as $$ begin
  raise exception 'Student binding requires caller-only onboarding' using errcode='42501';
end; $$;
revoke all on function public.bind_student_account(uuid,text) from public, anon, authenticated;

-- A raw legacy profile link is historical data, not a student read entitlement.
revoke select on public.profiles from public, anon, authenticated;
drop policy profiles_read on public.profiles;

create schema identity_private;
revoke all on schema identity_private from public, anon, authenticated;

-- VOLATILE gives each invocation a new READ COMMITTED statement snapshot.
-- Count every normalized Auth match, including unconfirmed and SSO accounts.
create function identity_private.unique_auth_email(n text, uid uuid)
returns boolean language sql volatile security definer set search_path = '' as $$
  select count(*) = 1 and coalesce(bool_and(u.id = uid and
    u.email_confirmed_at is not null and
    membership_private.valid_email(u.email) = n), false)
  from auth.users u where membership_private.normalized(u.email) = n;
$$;
revoke all on function identity_private.unique_auth_email(text,uuid)
  from public, anon, authenticated;

create function public.import_student_identities(rows jsonb)
returns integer language plpgsql security definer set search_path = ''
set lock_timeout = '250ms' as $$
declare rec jsonb; sid text; n text; actor uuid := auth.uid();
  seen_ids text[] := array[]::text[];
  seen_emails text[] := array[]::text[]; total integer := 0; existing_email text;
begin
  if not public.is_platform_admin() then
    raise exception 'Forbidden' using errcode='42501';
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Unsupported transaction isolation' using errcode='55000';
  end if;
  perform 1 from auth.users u where u.id=actor for share nowait;
  perform 1 from public.platform_admins a where a.user_id=actor for share nowait;
  if not found or not public.is_platform_admin() then
    raise exception 'Forbidden' using errcode='42501';
  end if;
  if jsonb_typeof(rows) is distinct from 'array' or
     jsonb_array_length(rows) not between 1 and 1000 then
    raise exception 'Invalid roster batch' using errcode='22023';
  end if;
  -- Validate the complete bounded batch before the first write.
  for rec in select value from jsonb_array_elements(rows) loop
    if jsonb_typeof(rec) is distinct from 'object' or
       (select count(*) from jsonb_object_keys(rec)) <> 5 or
       jsonb_typeof(rec->'student_id') is distinct from 'string' or
       jsonb_typeof(rec->'full_name') is distinct from 'string' or
       jsonb_typeof(rec->'program_code') is distinct from 'string' or
       jsonb_typeof(rec->'year_level') is distinct from 'number' or
       jsonb_typeof(rec->'institutional_email') is distinct from 'string' or
       coalesce(rec->>'student_id','') !~ '^[A-Za-z0-9-]{1,64}$' or
       length(btrim(coalesce(rec->>'full_name',''))) not between 1 and 160 or
       coalesce(rec->>'program_code','') !~ '^[A-Z0-9-]{2,32}$' or
       coalesce(rec->>'year_level','') !~ '^[1-6]$' or
       membership_private.valid_email(rec->>'institutional_email') is null then
      raise exception 'Invalid roster batch' using errcode='22023';
    end if;
    sid := rec->>'student_id';
    n := membership_private.valid_email(rec->>'institutional_email');
    if sid = any(seen_ids) or n = any(seen_emails) then
      raise exception 'Duplicate roster identity' using errcode='23505';
    end if;
    seen_ids := array_append(seen_ids,sid);
    seen_emails := array_append(seen_emails,n);
  end loop;
  -- Stable order avoids import/import deadlocks. The row lock serializes with
  -- onboarding; the unique index serializes concurrent email claims.
  for rec in select value from jsonb_array_elements(rows)
    order by value->>'student_id' collate "C" loop
    sid := rec->>'student_id';
    n := membership_private.valid_email(rec->>'institutional_email');
    select s.institutional_email into existing_email from public.students s
      where s.student_id = sid for update;
    if existing_email is not null and existing_email <> n then
      raise exception 'Roster identity conflict' using errcode='23505';
    end if;
    insert into public.students(student_id,full_name,program_code,year_level,institutional_email)
      values(sid,btrim(rec->>'full_name'),rec->>'program_code',
        (rec->>'year_level')::smallint,n)
      on conflict (student_id) do update set
        full_name=excluded.full_name,program_code=excluded.program_code,
        year_level=excluded.year_level,
        institutional_email=coalesce(public.students.institutional_email,excluded.institutional_email),
        updated_at=now()
      where public.students.institutional_email is null or
            public.students.institutional_email=excluded.institutional_email;
    if not found then
      raise exception 'Roster identity conflict' using errcode='23505';
    end if;
    total := total + 1;
  end loop;
  if not public.is_platform_admin() then
    raise exception 'Forbidden' using errcode='42501';
  end if;
  return total;
end; $$;
revoke all on function public.import_student_identities(jsonb) from public,anon,authenticated;
grant execute on function public.import_student_identities(jsonb) to authenticated;

create function public.onboard_student_identity()
returns jsonb language plpgsql security definer set search_path = ''
set lock_timeout = '250ms' as $$
declare uid uuid := auth.uid(); n text; sid text; prior_sid text;
  has_profile boolean;
begin
  if uid is null then return jsonb_build_object('status','not_linked'); end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    return jsonb_build_object('status','not_linked');
  end if;
  begin
    -- A selected Auth row is locked against ordinary email edits. An
    -- independent provider insertion remains a documented phantom window.
    select membership_private.valid_email(u.email) into n from auth.users u
      where u.id=uid and u.email_confirmed_at is not null for share nowait;
    if n is null or not identity_private.unique_auth_email(n,uid) then
      return jsonb_build_object('status','not_linked');
    end if;
    select s.student_id into sid from public.students s
      where s.institutional_email=n and s.active for update nowait;
    if sid is null then return jsonb_build_object('status','not_linked'); end if;
    select p.student_id into prior_sid from public.profiles p
      where p.user_id=uid for update nowait;
    has_profile := found;
    if prior_sid is not null and prior_sid <> sid or
       exists(select 1 from public.profiles p where p.student_id=sid and p.user_id<>uid) then
      return jsonb_build_object('status','not_linked');
    end if;
    if not has_profile then
      insert into public.profiles(user_id,student_id) values(uid,sid);
    elsif prior_sid is null then
      -- Keep the existing profile row and its other fields intact.
      update public.profiles p set student_id=sid
        where p.user_id=uid and p.student_id is null;
      if not found then
        raise exception 'Stale profile' using errcode='PZ002';
      end if;
    end if;
    -- Fresh snapshots after the write catch observed Auth/roster changes.
    if not identity_private.unique_auth_email(n,uid) or not exists(
      select 1 from public.students s join public.profiles p on p.student_id=s.student_id
      where s.student_id=sid and s.institutional_email=n and s.active and p.user_id=uid
    ) then
      raise exception 'Stale identity' using errcode='PZ002';
    end if;
    return jsonb_build_object('status','linked');
  exception when unique_violation or lock_not_available or sqlstate 'PZ002' then
    return jsonb_build_object('status','not_linked');
  end;
end; $$;
revoke all on function public.onboard_student_identity() from public,anon,authenticated;
grant execute on function public.onboard_student_identity() to authenticated;

create function public.my_account_identity()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); n text; linked jsonb := null; roles jsonb := '[]'::jsonb;
  is_admin boolean := false;
begin
  if uid is null then return jsonb_build_object('user_id',null,'verified_email',null,
    'student',null,'organization_roles','[]'::jsonb,'platform_admin',false); end if;
  select membership_private.valid_email(u.email) into n from auth.users u
    where u.id=uid and u.email_confirmed_at is not null;
  if n is null then return jsonb_build_object('user_id',uid,'verified_email',null,
    'student',null,'organization_roles','[]'::jsonb,'platform_admin',false); end if;
  is_admin := public.is_platform_admin();
  if public.hnu_verified_user() then
    select coalesce(jsonb_agg(jsonb_build_object('organization_id',m.organization_id,
        'role',m.role) order by m.organization_id),'[]'::jsonb) into roles
      from public.organization_memberships m join public.organizations o
        on o.id=m.organization_id where m.user_id=uid and m.active and o.active;
  end if;
  if identity_private.unique_auth_email(n,uid) then
    select jsonb_build_object('student_id',s.student_id,'full_name',s.full_name,
      'program_code',s.program_code,'year_level',s.year_level) into linked
      from public.profiles p join public.students s on s.student_id=p.student_id
      where p.user_id=uid and s.active and s.institutional_email=n;
    if not identity_private.unique_auth_email(n,uid) then linked := null; end if;
  end if;
  return jsonb_build_object('user_id',uid,'verified_email',n,'student',linked,
    'organization_roles',roles,'platform_admin',is_admin);
end; $$;
revoke all on function public.my_account_identity() from public,anon,authenticated;
grant execute on function public.my_account_identity() to authenticated;

commit;
