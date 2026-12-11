-- DASH-A4.2-CONSUMER-READ-CORRECTION-001: additive, read-only consumer contracts.
-- No change to mutation admission, history, existing RPCs or table grants.
begin;

create function offline_b1_private.a42_review_event_item(
  p_event public.events,p_publication offline_b1_private.a4_publications,
  p_organization_name text,p_token text)
returns jsonb language sql stable set search_path='' set timezone='UTC' as $$
  select jsonb_build_object(
    'event_id',(p_event).id,'organization_id',(p_event).organization_id,
    'organization_name',p_organization_name,'title',(p_event).title,
    'published_at',(p_publication).published_at,'grace_days',(p_publication).grace_days,
    'dispute_deadline',(p_publication).dispute_deadline,'capture_state',(p_event).state,
    'administrative_state',case when offline_b1_private.a43_locked((p_event).id)
      then 'LOCKED' else 'UNLOCKED' end,
    'authority_token',p_token);
$$;

-- Ordinary authority is independent of capture assignment, roster and Admin.
-- The page and organization/token binding are from one STABLE snapshot.
create function public.list_review_events_v1(p_organization_id uuid,
  p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare token text; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  perform offline_b1_private.a42_page(p_limit,p_offset);
  token:=offline_b1_private.a42_authority(p_organization_id,auth.uid());
  if token is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  select jsonb_build_object('organization_id',p_organization_id,'authority_token',token,
    'items',coalesce(jsonb_agg(page.item order by page.published_at desc,page.event_id desc),'[]'::jsonb))
    into result
  from (
    select e.id as event_id,p.published_at,
      offline_b1_private.a42_review_event_item(e,p,o.name,token) as item
    from public.events e
    join public.organizations o on o.id=e.organization_id
    join offline_b1_private.a4_publications p on p.event_id=e.id
    where e.organization_id=p_organization_id and e.policy_version=2 and e.state='FINALIZED'
    order by p.published_at desc,e.id desc limit p_limit offset p_offset
  ) page;
  return result;
end;
$$;

-- Explicit org/event binding for deep links and empty per-event dispute lists.
create function public.get_review_event_v1(p_organization_id uuid,p_event_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare token text; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  token:=offline_b1_private.a42_authority(p_organization_id,auth.uid());
  if token is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  select offline_b1_private.a42_review_event_item(e,p,o.name,token)
    into result from public.events e
    join public.organizations o on o.id=e.organization_id
    join offline_b1_private.a4_publications p on p.event_id=e.id
    where e.organization_id=p_organization_id and e.id=p_event_id
      and e.policy_version=2 and e.state='FINALIZED';
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

-- Preserve v1's exact Head-only admission and fields. The historical
-- designation can remain active on record while current authority is absent.
create function public.get_dispute_review_grant_v2(p_organization_id uuid,p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb; recorded offline_b1_private.a42_review_grants%rowtype;
begin
  result:=public.get_dispute_review_grant_v1(p_organization_id,p_user_id);
  select g.* into recorded from offline_b1_private.a42_review_grants g
    where g.organization_id=p_organization_id and g.user_id=p_user_id
    order by g.revision desc limit 1;
  return result||jsonb_build_object('recorded_active',recorded.active,
    'recorded_membership_revision',recorded.membership_revision::text);
end;
$$;

-- Separate escalation from the ordinary token. Admission is exactly the
-- existing case visibility boundary, plus explicit organization binding.
-- Null token means no current escalation entitlement, never a replay denial.
create function public.get_event_dispute_escalation_v1(
  p_organization_id uuid,p_event_id uuid,p_dispute_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  with caller as materialized (
    select e.id,e.organization_id,offline_b1_private.a42_identity(auth.uid()) as sid,
      offline_b1_private.a42_authority(e.organization_id,auth.uid()) as ordinary_token,
      offline_b1_private.a42_admin_authority(e.organization_id,auth.uid()) as admin_token
    from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
    where e.id=p_event_id and e.organization_id=p_organization_id and e.state='FINALIZED'
      and e.policy_version=2
  ), visible as materialized (
    select d.dispute_id,c.id as event_id,c.organization_id,c.admin_token,
      v.revision,v.outcome,v.authority_token,
      not offline_b1_private.a43_locked(c.id) as unlocked
    from caller c
    join offline_b1_private.a42_disputes d on d.event_id=c.id and d.dispute_id=p_dispute_id
    left join lateral (
      select x.revision,x.outcome,x.authority_token
      from offline_b1_private.a42_decisions x where x.dispute_id=d.dispute_id
      order by x.revision desc limit 1
    ) v on true
    where c.sid is not null and d.student_id<>c.sid and d.actor_id<>auth.uid()
      and (c.ordinary_token is not null or
        (c.admin_token is not null and offline_b1_private.a42_admin_visible(c.organization_id,d)))
  ), fence as (
    select v.*,case when v.unlocked and v.revision=2 and v.outcome='REJECTED'
      and v.authority_token<>'admin' then v.admin_token else null end as escalation_token
    from visible v
  )
  select jsonb_build_object('organization_id',f.organization_id,'event_id',f.event_id,
    'dispute_id',f.dispute_id,'revision',coalesce(f.revision,1),
    'eligible',f.escalation_token is not null,'escalation_authority_token',f.escalation_token)
    into result from fence f;
  if result is null then raise exception 'Dispute unavailable' using errcode='42501'; end if;
  return result;
end;
$$;

revoke all on function offline_b1_private.a42_review_event_item(
  public.events,offline_b1_private.a4_publications,text,text)
  from public,anon,authenticated,service_role;
revoke all on function public.list_review_events_v1(uuid,integer,integer),
  public.get_review_event_v1(uuid,uuid),public.get_dispute_review_grant_v2(uuid,uuid),
  public.get_event_dispute_escalation_v1(uuid,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function public.list_review_events_v1(uuid,integer,integer),
  public.get_review_event_v1(uuid,uuid),public.get_dispute_review_grant_v2(uuid,uuid),
  public.get_event_dispute_escalation_v1(uuid,uuid,uuid) to authenticated;
commit;
