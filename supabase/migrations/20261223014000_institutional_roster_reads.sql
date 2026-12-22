-- DASH-BACKEND-INSTITUTIONAL-ROSTER-READ-001: additive, read-only institutional
-- roster and population summary contracts. No table grants or RLS changes.
begin;

create function public.list_institutional_students_v1(
  p_search text default null,
  p_program_code text default null,
  p_year_level integer default null,
  p_active boolean default null,
  p_limit integer default 100,
  p_offset integer default 0
)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_search text;
  v_result jsonb;
begin
  perform offline_b1_private.a42_read_committed();

  if not public.is_platform_admin() then
    raise exception 'Roster unavailable' using errcode = '42501';
  end if;

  if p_limit is null or p_limit not between 1 and 200
    or p_offset is null or p_offset < 0
    or (p_year_level is not null and p_year_level not between 1 and 6)
    or (p_program_code is not null and p_program_code !~ '^[A-Z0-9-]{2,32}$') then
    raise exception 'Invalid roster request' using errcode = '22023';
  end if;

  if p_search is not null then
    if octet_length(p_search) > 1024 then
      raise exception 'Invalid roster request' using errcode = '22023';
    end if;
    v_search := nullif(btrim(p_search, E' \t\r\n'), '');
    if v_search is not null and length(v_search) > 160 then
      raise exception 'Invalid roster request' using errcode = '22023';
    end if;
  end if;

  with matched as materialized (
    select
      s.student_id,
      s.full_name,
      s.program_code,
      s.year_level,
      s.active,
      (s.institutional_email is not null) as has_institutional_email
    from public.students s
    where (p_program_code is null or s.program_code = p_program_code)
      and (p_year_level is null or s.year_level = p_year_level)
      and (p_active is null or s.active = p_active)
      and (
        v_search is null
        or strpos(lower(s.student_id), lower(v_search)) > 0
        or strpos(lower(s.full_name), lower(v_search)) > 0
      )
  ),
  page as (
    select
      m.student_id,
      m.full_name,
      m.program_code,
      m.year_level,
      m.active,
      m.has_institutional_email
    from matched m
    order by m.student_id collate "C"
    limit p_limit offset p_offset
  )
  select jsonb_build_object(
    'total', (select count(*) from matched),
    'items', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'student_id', p.student_id,
          'full_name', p.full_name,
          'program_code', p.program_code,
          'year_level', p.year_level,
          'active', p.active,
          'has_institutional_email', p.has_institutional_email
        )
        order by p.student_id collate "C"
      )
      from page p
    ), '[]'::jsonb)
  ) into v_result;

  return v_result;
end;
$$;

create function public.get_student_population_summary_v1(
  p_organization_id uuid default null,
  p_limit integer default 100,
  p_offset integer default 0
)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_result jsonb;
begin
  perform offline_b1_private.a42_read_committed();

  if p_organization_id is null then
    if not public.is_platform_admin() then
      raise exception 'Population summary unavailable' using errcode = '42501';
    end if;
  else
    if not public.can_manage_org(p_organization_id)
      or not exists (
        select 1 from public.organizations o where o.id = p_organization_id
      ) then
      raise exception 'Population summary unavailable' using errcode = '42501';
    end if;
  end if;

  if p_limit is null or p_limit not between 1 and 200
    or p_offset is null or p_offset < 0 then
    raise exception 'Invalid population summary request' using errcode = '22023';
  end if;

  if p_organization_id is null then
    with pairs as materialized (
      select
        s.program_code,
        s.year_level,
        count(*)::integer as active_student_count
      from public.students s
      where s.active
      group by s.program_code, s.year_level
    ),
    page as (
      select
        p.program_code,
        p.year_level,
        p.active_student_count
      from pairs p
      order by p.program_code collate "C", p.year_level
      limit p_limit offset p_offset
    )
    select jsonb_build_object(
      'organization_id', null,
      'active_student_count', coalesce((select sum(p.active_student_count) from pairs p), 0),
      'total_pairs', (select count(*) from pairs),
      'pairs', coalesce((
        select jsonb_agg(
          jsonb_build_object(
            'program_code', pg.program_code,
            'year_level', pg.year_level,
            'active_student_count', pg.active_student_count
          )
          order by pg.program_code collate "C", pg.year_level
        )
        from page pg
      ), '[]'::jsonb)
    ) into v_result;
  else
    with active_counts as (
      select
        s.program_code,
        s.year_level,
        count(*)::integer as active_student_count
      from public.students s
      where s.active
      group by s.program_code, s.year_level
    ),
    pairs as materialized (
      select
        ap.program_code,
        ap.year_level,
        coalesce(ac.active_student_count, 0)::integer as active_student_count
      from offline_b1_private.a2_population ap
      left join active_counts ac
        on ac.program_code = ap.program_code
       and ac.year_level = ap.year_level
      where ap.organization_id = p_organization_id
    ),
    page as (
      select
        p.program_code,
        p.year_level,
        p.active_student_count
      from pairs p
      order by p.program_code collate "C", p.year_level
      limit p_limit offset p_offset
    )
    select jsonb_build_object(
      'organization_id', p_organization_id,
      'active_student_count', coalesce((select sum(p.active_student_count) from pairs p), 0),
      'total_pairs', (select count(*) from pairs),
      'pairs', coalesce((
        select jsonb_agg(
          jsonb_build_object(
            'program_code', pg.program_code,
            'year_level', pg.year_level,
            'active_student_count', pg.active_student_count
          )
          order by pg.program_code collate "C", pg.year_level
        )
        from page pg
      ), '[]'::jsonb)
    ) into v_result;
  end if;

  return v_result;
end;
$$;

revoke all on function
  public.list_institutional_students_v1(text, text, integer, boolean, integer, integer),
  public.get_student_population_summary_v1(uuid, integer, integer)
  from public, anon, authenticated, service_role;

grant execute on function
  public.list_institutional_students_v1(text, text, integer, boolean, integer, integer),
  public.get_student_population_summary_v1(uuid, integer, integer)
  to authenticated;

commit;
