-- DASH-STAGE2-PRODUCT-EXPERIENCE-001 / WP-R1-01:
-- Additive, narrowly scoped operational contracts for:
-- 1. list_organization_members_admin_v1 (Admin / authorized Head org member list with masked emails)
-- 2. get_org_student_clearance_summary_v1 (Head-only student-centric clearance & settlement summary)
-- 3. get_org_student_settlement_summary_v1 (Head / active settlement delegate locked settlement summary)
-- 4. update_institutional_student_v1 (Admin-only single-student edit preserving institutional_email & frozen rosters)
-- No table grants, RLS relaxations, or existing write-contract changes.
begin;

create function membership_private.mask_email(p_email text)
returns text
language plpgsql immutable set search_path = '' as $$
declare
  v_valid text;
  v_at integer;
  v_local text;
  v_domain text;
begin
  if p_email is null then
    return null;
  end if;
  v_valid := membership_private.valid_email(p_email);
  if v_valid is null then
    return null;
  end if;
  v_at := position('@' in v_valid);
  v_local := left(v_valid, v_at - 1);
  v_domain := substring(v_valid from v_at + 1);
  -- Bullet U+2022 is rejected by membership_private.valid_email, so a masked
  -- value can never collide with or reproduce a valid institutional email.
  if length(v_local) <= 2 then
    return '•••@' || v_domain;
  end if;
  return left(v_local, 2) || '•••@' || v_domain;
end;
$$;

create function public.list_organization_members_admin_v1(
  p_organization_id uuid,
  p_limit integer default 100,
  p_offset integer default 0
)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_result jsonb;
begin
  perform offline_b1_private.a42_read_committed();

  if p_organization_id is null
    or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset < 0 then
    raise exception 'Invalid organization member request' using errcode = '22023';
  end if;

  if not public.can_manage_org(p_organization_id)
    or not exists (
      select 1 from public.organizations o where o.id = p_organization_id
    ) then
    raise exception 'Organization members unavailable' using errcode = '42501';
  end if;

  with members as materialized (
    select
      m.user_id,
      m.role,
      m.active,
      m.revision,
      nullif(btrim(s.full_name, E' \t\r\n'), '') as display_name,
      case when u.email_confirmed_at is not null
        then membership_private.mask_email(u.email) end as masked_email,
      case
        when u.email_confirmed_at is null then 'unverified'
        when u.is_anonymous is not true and identity_private.admitted(u.email, u.id) then 'verified'
        else 'inactive'
      end as account_state
    from public.organization_memberships m
    join auth.users u on u.id = m.user_id
    left join public.students s on s.student_id = offline_b1_private.a42_identity(m.user_id)
    where m.organization_id = p_organization_id
  ),
  page as (
    select *
    from members
    order by role asc, user_id asc
    limit p_limit offset p_offset
  )
  select jsonb_build_object(
    'organization_id', p_organization_id,
    'total', (select count(*) from members),
    'items', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'user_id', p.user_id,
          'role', p.role,
          'active', p.active,
          'revision', p.revision::text,
          'display_name', p.display_name,
          'masked_email', p.masked_email,
          'account_state', p.account_state
        )
        order by p.role asc, p.user_id asc
      )
      from page p
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$$;

-- Head-only student-centric clearance & settlement summary across published
-- Policy-2 A2 events in one organization. Settlement delegates are denied and
-- must use get_org_student_settlement_summary_v1 instead.
create function public.get_org_student_clearance_summary_v1(
  p_organization_id uuid,
  p_student_id text,
  p_limit integer default 50,
  p_offset integer default 0
)
returns jsonb
language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $$
declare
  v_uid uuid := auth.uid();
  v_sid text;
  v_token text;
  v_instant timestamptz := statement_timestamp();
  v_season offline_b1_private.a43_seasons%rowtype;
  v_schedule offline_b1_private.a43_schedules%rowtype;
  v_clearance_active boolean;
  v_student_name text;
  v_result jsonb;
begin
  perform offline_b1_private.a42_read_committed();

  if p_organization_id is null
    or p_student_id is null
    or p_student_id !~ '^[A-Za-z0-9-]{1,64}$'
    or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset < 0 then
    raise exception 'Invalid clearance request' using errcode = '22023';
  end if;

  v_sid := offline_b1_private.a42_identity(v_uid);
  v_token := offline_b1_private.a43_scope(p_organization_id, v_uid, false);
  if v_sid is null or v_sid = p_student_id or v_token is null then
    raise exception 'Clearance unavailable' using errcode = '42501';
  end if;

  if not exists (
    select 1
    from public.events e
    join offline_b1_private.a2_events a on a.event_id = e.id
    join offline_b1_private.a4_publications pub on pub.event_id = e.id
    join offline_b1_private.a4_original_results orig
      on orig.event_id = e.id
     and orig.organization_id = p_organization_id
     and orig.student_id = p_student_id
    where e.organization_id = p_organization_id
      and e.policy_version = 2
      and a.obligation_version = 2
      and e.state = 'FINALIZED'
      and e.roster_frozen_at is not null
  ) then
    raise exception 'Clearance unavailable' using errcode = '42501';
  end if;

  select nullif(btrim(er.student_name, E' \t\r\n'), '')
    into v_student_name
  from public.events e
  join offline_b1_private.a2_events a on a.event_id = e.id
  join offline_b1_private.a4_publications pub on pub.event_id = e.id
  join offline_b1_private.a4_original_results orig
    on orig.event_id = e.id
   and orig.organization_id = p_organization_id
   and orig.student_id = p_student_id
  join public.event_roster er
    on er.event_id = e.id
   and er.student_id = p_student_id
  where e.organization_id = p_organization_id
    and e.policy_version = 2
    and a.obligation_version = 2
    and e.state = 'FINALIZED'
    and e.roster_frozen_at is not null
  order by e.starts_at desc, e.id desc
  limit 1;

  select * into v_season
  from offline_b1_private.a43_seasons s
  order by s.revision desc
  limit 1;

  select * into v_schedule
  from offline_b1_private.a43_schedules sc
  where sc.season_id = v_season.season_id
    and sc.organization_id = p_organization_id
  order by sc.revision desc
  limit 1;

  v_clearance_active := coalesce(
    not v_season.closed
    and v_instant >= v_season.starts_at and v_instant < v_season.ends_at
    and v_instant >= v_schedule.starts_at and v_instant < v_schedule.ends_at
    and exists (select 1 from public.organizations o where o.id = p_organization_id and o.active),
    false
  );

  with base_events as materialized (
    select
      e.id as event_id,
      e.title,
      e.starts_at,
      pub.dispute_deadline,
      (lk.event_id is not null) as is_locked,
      lk.locked_at,
      not offline_b1_private.a44_nonself(e.id, p_student_id, v_uid) as is_conflicted,
      exists (
        select 1
        from offline_b1_private.a42_disputes d
        where d.event_id = e.id
          and d.student_id = p_student_id
          and not exists (
            select 1 from offline_b1_private.a42_decisions dec
            where dec.dispute_id = d.dispute_id
          )
      ) as has_unresolved_dispute
    from public.events e
    join offline_b1_private.a2_events a on a.event_id = e.id
    join offline_b1_private.a4_publications pub on pub.event_id = e.id
    join offline_b1_private.a4_original_results orig
      on orig.event_id = e.id
     and orig.organization_id = p_organization_id
     and orig.student_id = p_student_id
    left join offline_b1_private.a43_locks lk on lk.event_id = e.id
    where e.organization_id = p_organization_id
      and e.policy_version = 2
      and a.obligation_version = 2
      and e.state = 'FINALIZED'
      and e.roster_frozen_at is not null
  ),
  evaluated as materialized (
    select
      b.event_id,
      b.title,
      b.starts_at,
      b.dispute_deadline,
      b.is_locked,
      b.locked_at,
      b.is_conflicted,
      b.has_unresolved_dispute,
      (b.is_conflicted or b.has_unresolved_dispute) as review_required,
      case
        when b.is_conflicted or b.has_unresolved_dispute then null::jsonb
        else offline_b1_private.a42_projection(b.event_id, p_student_id, false)->'effective'
      end as eff,
      case
        when b.is_conflicted or b.has_unresolved_dispute then null::integer
        else (
          select count(*)::integer
          from offline_b1_private.a43_corrections c
          where c.event_id = b.event_id
            and c.student_id = p_student_id
        )
      end as correction_count,
      case
        when b.is_conflicted or b.has_unresolved_dispute or not b.is_locked then null::bigint
        else coalesce(ls.revision, 0)
      end as settlement_revision,
      case
        when b.is_conflicted or b.has_unresolved_dispute or not b.is_locked then null::bigint
        when ls.action = 'record' then ls.amount_centavos
        else 0::bigint
      end as recorded_centavos,
      case
        when b.is_conflicted or b.has_unresolved_dispute or not b.is_locked then null::bigint
        when ls.action = 'record' then ls.revision
        else null::bigint
      end as active_receipt_revision
    from base_events b
    left join lateral (
      select x.revision, x.action, x.amount_centavos
      from offline_b1_private.a44_settlements x
      where x.event_id = b.event_id
        and x.student_id = p_student_id
      order by x.revision desc
      limit 1
    ) ls on true
  ),
  computed as materialized (
    select
      ev.*,
      case when ev.eff is null then null::bigint else (ev.eff->>'assessed_centavos')::bigint end as assessed_centavos,
      case
        when ev.eff is null then null::bigint
        when ev.is_locked then greatest((ev.eff->>'assessed_centavos')::bigint - ev.recorded_centavos, 0)
        else (ev.eff->>'assessed_centavos')::bigint
      end as outstanding_centavos,
      case
        when ev.eff is null then null::bigint
        when ev.is_locked then greatest(ev.recorded_centavos - (ev.eff->>'assessed_centavos')::bigint, 0)
        else 0::bigint
      end as excess_centavos
    from evaluated ev
  ),
  page as (
    select *
    from computed
    order by starts_at desc, event_id desc
    limit p_limit offset p_offset
  )
  select jsonb_build_object(
    'organization_id', p_organization_id,
    'student_id', p_student_id,
    'student_name', v_student_name,
    'authority_token', v_token,
    'clearance_active', v_clearance_active,
    'season_id', v_season.season_id,
    'season_revision', v_season.revision::text,
    'schedule_revision', v_schedule.revision::text,
    'totals', jsonb_build_object(
      'event_count', (select count(*)::integer from computed),
      'locked_event_count', (select count(*)::integer from computed where is_locked),
      'unlocked_event_count', (select count(*)::integer from computed where not is_locked),
      'review_required_event_count', (select count(*)::integer from computed where review_required),
      'excluded_event_count', (select count(*)::integer from computed where review_required),
      'incomplete', exists (select 1 from computed where review_required),
      'total_assessed_centavos', coalesce((select sum(assessed_centavos)::bigint from computed where not review_required), 0),
      'total_recorded_centavos', coalesce((select sum(coalesce(recorded_centavos, 0))::bigint from computed where not review_required), 0),
      'total_outstanding_centavos', coalesce((select sum(outstanding_centavos)::bigint from computed where not review_required), 0),
      'total_excess_centavos', coalesce((select sum(excess_centavos)::bigint from computed where not review_required), 0)
    ),
    'total_events', (select count(*)::integer from computed),
    'events', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'event_id', p.event_id,
          'title', p.title,
          'starts_at', p.starts_at,
          'dispute_deadline', p.dispute_deadline,
          'administrative_state', case when p.is_locked then 'LOCKED' else 'UNLOCKED' end,
          'locked_at', p.locked_at,
          'review_required', p.review_required,
          'restricted', p.review_required,
          'has_unresolved_dispute', case when p.is_conflicted then null else p.has_unresolved_dispute end,
          'effective', case
            when p.eff is null then null
            else jsonb_build_object(
              'status', p.eff->'status',
              'required_checkpoint_count', p.eff->'required_checkpoint_count',
              'satisfied_checkpoint_count', p.eff->'satisfied_checkpoint_count',
              'excused_checkpoint_count', p.eff->'excused_checkpoint_count',
              'reviewer_credited_checkpoint_count', p.eff->'reviewer_credited_checkpoint_count',
              'assessed_centavos', p.assessed_centavos,
              'revision', (p.eff->>'revision')::integer
            )
          end,
          'correction_count', p.correction_count,
          'settlement', case
            when p.review_required or not p.is_locked or p.eff is null then null
            else jsonb_build_object(
              'status', case
                when p.recorded_centavos > p.assessed_centavos then 'EXCESS_REQUIRES_RECONCILIATION'
                when p.recorded_centavos > 0 and p.recorded_centavos = p.assessed_centavos then 'PAID'
                when p.assessed_centavos = 0 then 'NO_PAYMENT_REQUIRED'
                else 'OUTSTANDING'
              end,
              'assessment_revision', (p.eff->>'revision')::integer,
              'settlement_revision', p.settlement_revision::text,
              'assessed_centavos', p.assessed_centavos,
              'recorded_centavos', p.recorded_centavos,
              'outstanding_centavos', p.outstanding_centavos,
              'excess_centavos', p.excess_centavos,
              'active_receipt_revision', p.active_receipt_revision::text
            )
          end
        )
        order by p.starts_at desc, p.event_id desc
      )
      from page p
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$$;

-- Settlement-authorized (Head or active settlement delegate) student-centric
-- summary across LOCKED Policy-2 A2 published events only. Never exposes
-- unlocked events, Head-only checkpoint breakdowns, or correction counts.
create function public.get_org_student_settlement_summary_v1(
  p_organization_id uuid,
  p_student_id text,
  p_limit integer default 50,
  p_offset integer default 0
)
returns jsonb
language plpgsql stable security definer set search_path = '' set timezone = 'UTC' as $$
declare
  v_uid uuid := auth.uid();
  v_sid text;
  v_token text;
  v_instant timestamptz := statement_timestamp();
  v_season offline_b1_private.a43_seasons%rowtype;
  v_schedule offline_b1_private.a43_schedules%rowtype;
  v_clearance_active boolean;
  v_student_name text;
  v_result jsonb;
begin
  perform offline_b1_private.a42_read_committed();

  if p_organization_id is null
    or p_student_id is null
    or p_student_id !~ '^[A-Za-z0-9-]{1,64}$'
    or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset < 0 then
    raise exception 'Invalid settlement request' using errcode = '22023';
  end if;

  v_sid := offline_b1_private.a42_identity(v_uid);
  v_token := offline_b1_private.a44_authority(p_organization_id, v_uid);
  if v_sid is null or v_sid = p_student_id or v_token is null then
    raise exception 'Settlement unavailable' using errcode = '42501';
  end if;

  if not exists (
    select 1
    from public.events e
    join offline_b1_private.a2_events a on a.event_id = e.id
    join offline_b1_private.a4_publications pub on pub.event_id = e.id
    join offline_b1_private.a43_locks lk on lk.event_id = e.id
    join offline_b1_private.a4_original_results orig
      on orig.event_id = e.id
     and orig.organization_id = p_organization_id
     and orig.student_id = p_student_id
    where e.organization_id = p_organization_id
      and e.policy_version = 2
      and a.obligation_version = 2
      and e.state = 'FINALIZED'
      and e.roster_frozen_at is not null
  ) then
    raise exception 'Settlement unavailable' using errcode = '42501';
  end if;

  select nullif(btrim(er.student_name, E' \t\r\n'), '')
    into v_student_name
  from public.events e
  join offline_b1_private.a2_events a on a.event_id = e.id
  join offline_b1_private.a4_publications pub on pub.event_id = e.id
  join offline_b1_private.a43_locks lk on lk.event_id = e.id
  join offline_b1_private.a4_original_results orig
    on orig.event_id = e.id
   and orig.organization_id = p_organization_id
   and orig.student_id = p_student_id
  join public.event_roster er
    on er.event_id = e.id
   and er.student_id = p_student_id
  where e.organization_id = p_organization_id
    and e.policy_version = 2
    and a.obligation_version = 2
    and e.state = 'FINALIZED'
    and e.roster_frozen_at is not null
  order by e.starts_at desc, e.id desc
  limit 1;

  select * into v_season
  from offline_b1_private.a43_seasons s
  order by s.revision desc
  limit 1;

  select * into v_schedule
  from offline_b1_private.a43_schedules sc
  where sc.season_id = v_season.season_id
    and sc.organization_id = p_organization_id
  order by sc.revision desc
  limit 1;

  v_clearance_active := coalesce(
    not v_season.closed
    and v_instant >= v_season.starts_at and v_instant < v_season.ends_at
    and v_instant >= v_schedule.starts_at and v_instant < v_schedule.ends_at
    and exists (select 1 from public.organizations o where o.id = p_organization_id and o.active),
    false
  );

  with locked_events as materialized (
    select
      e.id as event_id,
      e.title,
      e.starts_at,
      lk.locked_at,
      not offline_b1_private.a44_nonself(e.id, p_student_id, v_uid) as is_conflicted
    from public.events e
    join offline_b1_private.a2_events a on a.event_id = e.id
    join offline_b1_private.a4_publications pub on pub.event_id = e.id
    join offline_b1_private.a43_locks lk on lk.event_id = e.id
    join offline_b1_private.a4_original_results orig
      on orig.event_id = e.id
     and orig.organization_id = p_organization_id
     and orig.student_id = p_student_id
    where e.organization_id = p_organization_id
      and e.policy_version = 2
      and a.obligation_version = 2
      and e.state = 'FINALIZED'
      and e.roster_frozen_at is not null
  ),
  evaluated as materialized (
    select
      b.event_id,
      b.title,
      b.starts_at,
      b.locked_at,
      b.is_conflicted as review_required,
      case
        when b.is_conflicted then null::jsonb
        else offline_b1_private.a42_projection(b.event_id, p_student_id, false)->'effective'
      end as eff,
      case
        when b.is_conflicted then null::bigint
        else coalesce(ls.revision, 0)
      end as settlement_revision,
      case
        when b.is_conflicted then null::bigint
        when ls.action = 'record' then ls.amount_centavos
        else 0::bigint
      end as recorded_centavos,
      case
        when b.is_conflicted then null::bigint
        when ls.action = 'record' then ls.revision
        else null::bigint
      end as active_receipt_revision
    from locked_events b
    left join lateral (
      select x.revision, x.action, x.amount_centavos
      from offline_b1_private.a44_settlements x
      where x.event_id = b.event_id
        and x.student_id = p_student_id
      order by x.revision desc
      limit 1
    ) ls on true
  ),
  computed as materialized (
    select
      ev.*,
      case when ev.eff is null then null::bigint else (ev.eff->>'assessed_centavos')::bigint end as assessed_centavos,
      case when ev.eff is null then null::bigint else greatest((ev.eff->>'assessed_centavos')::bigint - ev.recorded_centavos, 0) end as outstanding_centavos,
      case when ev.eff is null then null::bigint else greatest(ev.recorded_centavos - (ev.eff->>'assessed_centavos')::bigint, 0) end as excess_centavos
    from evaluated ev
  ),
  page as (
    select *
    from computed
    order by starts_at desc, event_id desc
    limit p_limit offset p_offset
  )
  select jsonb_build_object(
    'organization_id', p_organization_id,
    'student_id', p_student_id,
    'student_name', v_student_name,
    'authority_token', v_token,
    'clearance_active', v_clearance_active,
    'season_id', v_season.season_id,
    'season_revision', v_season.revision::text,
    'schedule_revision', v_schedule.revision::text,
    'totals', jsonb_build_object(
      'locked_event_count', (select count(*)::integer from computed),
      'review_required_event_count', (select count(*)::integer from computed where review_required),
      'excluded_event_count', (select count(*)::integer from computed where review_required),
      'incomplete', exists (select 1 from computed where review_required),
      'total_assessed_centavos', coalesce((select sum(assessed_centavos)::bigint from computed where not review_required), 0),
      'total_recorded_centavos', coalesce((select sum(recorded_centavos)::bigint from computed where not review_required), 0),
      'total_outstanding_centavos', coalesce((select sum(outstanding_centavos)::bigint from computed where not review_required), 0),
      'total_excess_centavos', coalesce((select sum(excess_centavos)::bigint from computed where not review_required), 0)
    ),
    'total_events', (select count(*)::integer from computed),
    'events', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'event_id', p.event_id,
          'title', p.title,
          'starts_at', p.starts_at,
          'administrative_state', 'LOCKED',
          'locked_at', p.locked_at,
          'review_required', p.review_required,
          'restricted', p.review_required,
          'settlement', case
            when p.review_required or p.eff is null then null
            else jsonb_build_object(
              'status', case
                when p.recorded_centavos > p.assessed_centavos then 'EXCESS_REQUIRES_RECONCILIATION'
                when p.recorded_centavos > 0 and p.recorded_centavos = p.assessed_centavos then 'PAID'
                when p.assessed_centavos = 0 then 'NO_PAYMENT_REQUIRED'
                else 'OUTSTANDING'
              end,
              'assessment_revision', (p.eff->>'revision')::integer,
              'settlement_revision', p.settlement_revision::text,
              'assessed_centavos', p.assessed_centavos,
              'recorded_centavos', p.recorded_centavos,
              'outstanding_centavos', p.outstanding_centavos,
              'excess_centavos', p.excess_centavos,
              'active_receipt_revision', p.active_receipt_revision::text
            )
          end
        )
        order by p.starts_at desc, p.event_id desc
      )
      from page p
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$$;

-- Admin-only single-student edit. Preserves institutional_email and frozen
-- historical event_roster snapshots untouched.
create function public.update_institutional_student_v1(
  p_student_id text,
  p_full_name text,
  p_program_code text,
  p_year_level integer,
  p_active boolean
)
returns jsonb
language plpgsql volatile security definer set search_path = '' set lock_timeout = '250ms' as $$
declare
  v_actor uuid := auth.uid();
  v_full_name text;
  v_row public.students%rowtype;
begin
  perform offline_b1_private.a42_read_committed();

  if not public.is_platform_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;

  perform 1 from auth.users u where u.id = v_actor for share nowait;
  perform 1 from public.platform_admins a where a.user_id = v_actor for share nowait;
  if not found or not public.is_platform_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;

  v_full_name := btrim(coalesce(p_full_name, ''));
  if p_student_id is null
    or p_student_id !~ '^[A-Za-z0-9-]{1,64}$'
    or length(v_full_name) not between 1 and 160
    or p_program_code is null
    or p_program_code !~ '^[A-Z0-9-]{2,32}$'
    or p_year_level is null
    or p_year_level not between 1 and 6
    or p_active is null then
    raise exception 'Invalid student update' using errcode = '22023';
  end if;

  select * into v_row
  from public.students s
  where s.student_id = p_student_id
  for update;

  if not found then
    raise exception 'Student not found' using errcode = 'P0002';
  end if;

  update public.students
  set
    full_name = v_full_name,
    program_code = p_program_code,
    year_level = p_year_level::smallint,
    active = p_active,
    updated_at = now()
  where student_id = p_student_id
  returning * into v_row;

  if not public.is_platform_admin() then
    raise exception 'Forbidden' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'student_id', v_row.student_id,
    'full_name', v_row.full_name,
    'program_code', v_row.program_code,
    'year_level', v_row.year_level,
    'active', v_row.active,
    'has_institutional_email', (v_row.institutional_email is not null)
  );
end;
$$;

revoke all on function membership_private.mask_email(text)
  from public, anon, authenticated, service_role;

revoke all on function
  public.list_organization_members_admin_v1(uuid, integer, integer),
  public.get_org_student_clearance_summary_v1(uuid, text, integer, integer),
  public.get_org_student_settlement_summary_v1(uuid, text, integer, integer),
  public.update_institutional_student_v1(text, text, text, integer, boolean)
  from public, anon, authenticated, service_role;

grant execute on function
  public.list_organization_members_admin_v1(uuid, integer, integer),
  public.get_org_student_clearance_summary_v1(uuid, text, integer, integer),
  public.get_org_student_settlement_summary_v1(uuid, text, integer, integer),
  public.update_institutional_student_v1(text, text, text, integer, boolean)
  to authenticated;

commit;
