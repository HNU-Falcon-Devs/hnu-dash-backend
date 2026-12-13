-- DASH-MVP-CONSUMER-CORRECTION-001-R1: scoped settlement selection only.
begin;

create function public.list_settlement_events_v1(p_organization_id uuid,
  p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare token text; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset<0 then
    raise exception 'Invalid settlement request' using errcode='22023';
  end if;
  token:=offline_b1_private.a44_authority(p_organization_id,auth.uid());
  if token is null then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  select jsonb_build_object('organization_id',p_organization_id,'authority_token',token,
    'items',coalesce(jsonb_agg(jsonb_build_object('organization_id',p_organization_id,
      'event_id',page.id,'title',page.title,'starts_at',page.starts_at)
      order by page.starts_at desc,page.id desc),'[]'::jsonb))
    into result
  from (
    select e.id,e.title,e.starts_at from public.events e
    join offline_b1_private.a2_events a on a.event_id=e.id
    join offline_b1_private.a4_publications p on p.event_id=e.id
    join offline_b1_private.a43_locks l on l.event_id=e.id
    where e.organization_id=p_organization_id and e.policy_version=2
      and a.obligation_version=2 and e.state='FINALIZED' and e.roster_frozen_at is not null
    order by e.starts_at desc,e.id desc limit p_limit offset p_offset
  ) page;
  return result;
end;
$$;

create function public.list_settlement_participants_v1(p_organization_id uuid,p_event_id uuid,
  p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare uid uuid:=auth.uid(); token text; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_event_id is null or p_limit is null or p_limit not between 1 and 100
    or p_offset is null or p_offset<0 then
    raise exception 'Invalid settlement request' using errcode='22023';
  end if;
  token:=offline_b1_private.a44_authority(p_organization_id,uid);
  if token is null or not exists(
    select 1 from public.events e
    join offline_b1_private.a2_events a on a.event_id=e.id
    join offline_b1_private.a4_publications p on p.event_id=e.id
    join offline_b1_private.a43_locks l on l.event_id=e.id
    where e.id=p_event_id and e.organization_id=p_organization_id and e.policy_version=2
      and a.obligation_version=2 and e.state='FINALIZED' and e.roster_frozen_at is not null
  ) then raise exception 'Settlement unavailable' using errcode='42501'; end if;
  select jsonb_build_object('organization_id',p_organization_id,'event_id',p_event_id,
    'authority_token',token,'items',coalesce(jsonb_agg(
      jsonb_build_object('student_id',page.student_id) order by page.student_id collate "C"),'[]'::jsonb))
    into result
  from (
    select x.student_id from offline_b1_private.a4_original_results x
    where x.event_id=p_event_id and x.organization_id=p_organization_id
      and offline_b1_private.a44_nonself(p_event_id,x.student_id,uid)
    order by x.student_id collate "C" limit p_limit offset p_offset
  ) page;
  return result;
end;
$$;

revoke all on function public.list_settlement_events_v1(uuid,integer,integer),
  public.list_settlement_participants_v1(uuid,uuid,integer,integer)
  from public,anon,authenticated,service_role;
grant execute on function public.list_settlement_events_v1(uuid,integer,integer),
  public.list_settlement_participants_v1(uuid,uuid,integer,integer) to authenticated;
commit;
