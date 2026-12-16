-- DASH-MOBILE-UX2-BACKEND-001: presentation-only reads; no existing ACL/RLS changes.
begin;

create function public.list_organization_event_summaries_v1(
  p_organization_id uuid, p_limit integer default 100, p_offset integer default 0
) returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare actor uuid:=auth.uid(); member_role text; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset<0 then
    raise exception 'Invalid organization read' using errcode='22023';
  end if;
  -- Do not use can_manage_org/can_view_org: their platform-Admin exception
  -- is not an active organization affiliation.
  select m.role into member_role
  from public.organization_memberships m
  join public.organizations o on o.id=m.organization_id and o.active
  where m.organization_id=p_organization_id and m.user_id=actor and m.active
    and public.hnu_verified_user();
  if member_role is null then
    raise exception 'Organization unavailable' using errcode='42501';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'event_id',page.id,'organization_id',p_organization_id,
    'policy_version',page.policy_version,'title',page.title,
    'starts_at',page.starts_at,'ends_at',page.ends_at,'state',page.state,
    'assigned',page.assigned) order by page.starts_at desc,page.id),'[]'::jsonb)
  into result
  from (
    select e.id,e.policy_version,e.title,e.starts_at,e.ends_at,e.state,
      (member_role='staff' and exists (
        select from public.event_staff a where a.event_id=e.id
          and a.staff_user_id=actor and a.revoked_at is null
      )) as assigned
    from public.events e
    where e.organization_id=p_organization_id
      and (e.policy_version=1 or (e.policy_version=2 and exists (
        select from offline_b1_private.event_creation_receipts r
        where r.event_id=e.id and r.organization_id=e.organization_id)))
      -- Drafts retain the existing Head/effective-assignment visibility.
      -- Opened lifecycle summaries are informational, not attendance access.
      and (e.state in ('OPEN','SYNCING','FINALIZED','LOCKED')
        or (e.state='DRAFT' and (member_role='leader' or
          (member_role='staff' and exists (
            select from public.event_staff a where a.event_id=e.id
              and a.staff_user_id=actor and a.revoked_at is null)))))
    order by e.starts_at desc,e.id limit p_limit offset p_offset
  ) page;
  return result;
end;
$$;

create function public.list_organization_people_v1(
  p_organization_id uuid, p_limit integer default 100, p_offset integer default 0
) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset<0 then
    raise exception 'Invalid organization read' using errcode='22023';
  end if;
  if not public.hnu_verified_user() or not exists (
    select from public.organization_memberships m
    join public.organizations o on o.id=m.organization_id and o.active
    where m.organization_id=p_organization_id and m.user_id=auth.uid() and m.active
  ) then
    raise exception 'Organization unavailable' using errcode='42501';
  end if;

  -- Display names only from the existing unique, current institutional link.
  -- No Auth metadata, email, student ID, actor UUID or management revision returned.
  select coalesce(jsonb_agg(jsonb_build_object('role',page.role,'full_name',page.full_name)
    order by page.role,page.user_id),'[]'::jsonb)
  into result
  from (
    select m.role,m.user_id,nullif(btrim(s.full_name,E' \\t\\r\\n'),'') as full_name
    from public.organization_memberships m
    join auth.users u on u.id=m.user_id
    left join public.students s on s.student_id=offline_b1_private.a42_identity(m.user_id)
    where m.organization_id=p_organization_id and m.active
      and u.email_confirmed_at is not null and u.is_anonymous is not true
      and identity_private.admitted(u.email,u.id)
    order by m.role,m.user_id limit p_limit offset p_offset
  ) page;
  return result;
end;
$$;

revoke all on function public.list_organization_event_summaries_v1(uuid,integer,integer),
  public.list_organization_people_v1(uuid,integer,integer) from public,anon,authenticated,service_role;
grant execute on function public.list_organization_event_summaries_v1(uuid,integer,integer),
  public.list_organization_people_v1(uuid,integer,integer) to authenticated;
commit;
