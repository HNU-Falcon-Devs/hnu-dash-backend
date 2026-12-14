-- DASH-PILOT-SCOPED-READS-001. Statement snapshots only. Mutations recheck authority.
begin;

create function public.list_staff_candidates_v1(p_organization_id uuid, p_purpose text,
  p_event_id uuid default null, p_limit integer default 100, p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare
  head_student text;
  result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_purpose is null or p_purpose not in ('event','settlement')
    or (p_purpose='event') <> (p_event_id is not null)
    or p_limit is null or p_limit not between 1 and 100 or p_offset is null or p_offset<0 then
    raise exception 'Invalid Staff request' using errcode='22023';
  end if;

  if p_purpose='event' then
    -- Match assign_event_staff and assign_event_staff_v2 (registered Entry events only for v2).
    if not public.can_manage_org(p_organization_id) or not exists (
      select 1 from public.events e join public.organizations o on o.id=e.organization_id
      where e.id=p_event_id and e.organization_id=p_organization_id and o.active
        and e.state in ('DRAFT','OPEN') and (e.policy_version=1 or
          (e.policy_version=2 and exists (select 1 from offline_b1_private.event_creation_receipts r
            where r.event_id=e.id)))
    ) then raise exception 'Staff unavailable' using errcode='42501'; end if;
  else
    if not coalesce(offline_b1_private.a44_authority(p_organization_id,auth.uid()) like 'head:%',false) then
      raise exception 'Staff unavailable' using errcode='42501';
    end if;
    head_student:=offline_b1_private.a42_identity(auth.uid());
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('user_id',page.user_id,'full_name',page.full_name)
    order by page.user_id),'[]'::jsonb) into result
  from (
    select m.user_id, nullif(btrim(s.full_name,E' \t\r\n'),'') as full_name
    from public.organization_memberships m
    join auth.users u on u.id=m.user_id
    left join public.students s on s.student_id=offline_b1_private.a42_identity(m.user_id)
    where m.organization_id=p_organization_id and m.active and m.role='staff'
      and case when p_purpose='event' then
        u.email_confirmed_at is not null and lower(coalesce(u.email,'')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'
        and not exists (select 1 from public.event_staff a where a.event_id=p_event_id
          and a.staff_user_id=m.user_id and a.revoked_at is null)
      else m.user_id<>auth.uid() and s.student_id<>head_student end
    order by m.user_id limit p_limit offset p_offset
  ) page;
  return result;
end;
$$;

create function public.get_publication_eligibility_v1(p_organization_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null then
    raise exception 'Organization identifier required' using errcode='22023';
  end if;
  if not public.can_manage_org(p_organization_id) or not exists (
    select 1 from public.organizations o where o.id=p_organization_id and o.active
  ) then raise exception 'Publication eligibility unavailable' using errcode='42501'; end if;

  -- Same creation_enabled predicate as list_managed_events_obligations_v2.
  -- Do not disclose A4 state without Entry and A2 admission.
  return jsonb_build_object('status',case
    when not exists (select 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id)
      or not exists (select 1 from offline_b1_private.a2_enabled_organizations g
      where g.organization_id=p_organization_id) then 'unavailable'
    when exists (select 1 from offline_b1_private.a4_enabled_organizations g
      where g.organization_id=p_organization_id) then 'enabled'
    else 'disabled' end);
end;
$$;

revoke all on function public.list_staff_candidates_v1(uuid,text,uuid,integer,integer),
  public.get_publication_eligibility_v1(uuid) from public,anon,authenticated,service_role;
grant execute on function public.list_staff_candidates_v1(uuid,text,uuid,integer,integer),
  public.get_publication_eligibility_v1(uuid) to authenticated;
commit;
