-- DASH-MOBILE-UX2-ROSTER-001: preparation-bound, display-only metadata.
-- Do not change the preparation, capture, accounting or recovery contracts.
begin;

create function offline_b1_private.roster_metadata_page(
  p_policy integer, p_preparation_id uuid, p_after_student_id text, p_limit integer
)
returns jsonb language plpgsql set search_path='' set timezone='UTC' as $$
declare
  actor uuid:=auth.uid();
  eid uuid;
  aid uuid;
  issued timestamptz;
  lease_expiry timestamptz;
  prepared_frozen timestamptz;
  ev public.events%rowtype;
  total integer;
  snapshot_matches boolean;
  students jsonb;
  cursor_id text;
  observed_at timestamptz;
begin
  if p_preparation_id is null or p_limit is null or p_limit not between 1 and 100
     or (p_after_student_id is not null and p_after_student_id !~ '^[A-Za-z0-9-]{1,64}$') then
    raise exception 'Invalid roster metadata page request' using errcode='22023';
  end if;
  if current_setting('transaction_isolation')<>'read committed' then
    raise exception 'Unsupported transaction isolation' using errcode='55000';
  end if;
  if not public.hnu_verified_user() then
    raise exception 'Roster metadata not permitted' using errcode='42501';
  end if;

  -- Resolve scope exclusively from the immutable original receipt, never a
  -- caller-supplied organization, event, assignment, actor or student list.
  if p_policy=1 then
    select p.event_id,p.assignment_id,p.issued_at,p.expires_at
      into eid,aid,issued,lease_expiry
      from public.offline_preparations p
      where p.id=p_preparation_id and p.staff_user_id=actor;
  elsif p_policy=2 then
    select p.event_id,p.assignment_id,p.issued_at,(p.context->>'roster_frozen_at')::timestamptz
      into eid,aid,issued,prepared_frozen
      from offline_b1_private.preparations p
      where p.id=p_preparation_id and p.staff_user_id=actor;
  else
    raise exception 'Roster metadata not permitted' using errcode='42501';
  end if;
  if not found then
    raise exception 'Roster metadata not permitted' using errcode='42501';
  end if;

  -- Serialize with existing event lifecycle, completion and seal writers.
  -- lock_offline_staff also locks the actual assignment, organization, member
  -- and verified user. The admission check is intentionally separate.
  select * into ev from public.events e where e.id=eid for share;
  if not found or ev.policy_version<>p_policy then
    raise exception 'Roster metadata not permitted' using errcode='42501';
  end if;
  perform public.lock_offline_staff(eid,ev.organization_id,aid);
  if not public.hnu_verified_user() then
    raise exception 'Roster metadata not permitted' using errcode='42501';
  end if;

  if (p_policy=1 and (ev.state<>'OPEN' or not ev.offline_enabled
       or lease_expiry<=clock_timestamp()
       or exists(select 1 from public.offline_preparation_accounting a where a.preparation_id=p_preparation_id)))
     or (p_policy=2 and (ev.state not in ('DRAFT','OPEN')
       or exists(select 1 from offline_b1_private.accounting_v2 a where a.preparation_id=p_preparation_id)))
     or exists(select 1 from public.offline_upload_seals s where s.event_id=eid)
     or ev.roster_frozen_at is null or not isfinite(ev.roster_frozen_at)
     or ev.roster_frozen_at>issued
     or (p_policy=2 and prepared_frozen is distinct from ev.roster_frozen_at) then
    raise exception 'Roster metadata unavailable' using errcode='55000';
  end if;

  -- Bound the count as well as the returned page. Oversized rosters fail
  -- without disclosing a partial page or introducing a capture restriction.
  select count(*)::integer,bool_and(r.frozen_at=ev.roster_frozen_at)
    into total,snapshot_matches
    from (select x.frozen_at from public.event_roster x where x.event_id=eid limit 1001) r;
  if total not between 1 and 1000 or snapshot_matches is not true then
    raise exception 'Roster metadata unavailable' using errcode='55000';
  end if;
  if p_after_student_id is not null and not exists(
    select 1 from public.event_roster r where r.event_id=eid
      and r.student_id collate pg_catalog."C" = p_after_student_id collate pg_catalog."C"
  ) then
    raise exception 'Invalid roster metadata cursor' using errcode='22023';
  end if;

  with candidates as materialized (
    select r.student_id,r.student_name,r.year_level
    from public.event_roster r where r.event_id=eid
      and (p_after_student_id is null or r.student_id collate pg_catalog."C" > p_after_student_id collate pg_catalog."C")
    order by r.student_id collate pg_catalog."C" limit p_limit+1
  ), page as (
    select * from candidates order by student_id collate pg_catalog."C" limit p_limit
  )
  select coalesce(jsonb_agg(jsonb_build_object('student_id',student_id,
    'full_name',student_name,'year_level',year_level) order by student_id collate pg_catalog."C"),'[]'::jsonb),
    case when (select count(*) from candidates)>p_limit then max(student_id collate pg_catalog."C") end
    into students,cursor_id from page;

  observed_at:=clock_timestamp();
  if p_policy=1 and lease_expiry<=observed_at then
    raise exception 'Roster metadata unavailable' using errcode='55000';
  end if;
  return jsonb_build_object('policy_version',p_policy,'preparation_id',p_preparation_id,
    'event_id',eid,'assignment_id',aid,'staff_user_id',actor,'roster_frozen_at',ev.roster_frozen_at,
    'server_now',observed_at,'display_expires_at',
    case when p_policy=1 then lease_expiry else observed_at+interval '24 hours' end,
    'total_count',total,'next_cursor',cursor_id,'students',students);
end;
$$;

revoke all on function offline_b1_private.roster_metadata_page(integer,uuid,text,integer)
  from public,anon,authenticated,service_role;

create function public.list_offline_preparation_roster(
  p_preparation_id uuid,p_after_student_id text default null,p_limit integer default 100
)
returns jsonb language sql security definer set search_path='' set timezone='UTC' as $$
  select offline_b1_private.roster_metadata_page(1,p_preparation_id,p_after_student_id,p_limit);
$$;

create function public.list_offline_preparation_roster_v2(
  p_preparation_id uuid,p_after_student_id text default null,p_limit integer default 100
)
returns jsonb language sql security definer set search_path='' set timezone='UTC' as $$
  select offline_b1_private.roster_metadata_page(2,p_preparation_id,p_after_student_id,p_limit);
$$;

revoke all on function public.list_offline_preparation_roster(uuid,text,integer),
  public.list_offline_preparation_roster_v2(uuid,text,integer) from public,anon,authenticated,service_role;
grant execute on function public.list_offline_preparation_roster(uuid,text,integer),
  public.list_offline_preparation_roster_v2(uuid,text,integer) to authenticated;

commit;
