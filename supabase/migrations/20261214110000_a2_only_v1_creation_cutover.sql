-- A2-only authoritative Policy-2 creation cutover.
-- Existing receipt-backed v1 requests remain recoverable; new v1 events do not.
-- CREATE OR REPLACE preserves the existing owner and authenticated-only ACL.
create or replace function public.create_event_v2(p_organization_id uuid,p_request_id uuid,p_title text,
  p_starts_at timestamptz,p_ends_at timestamptz,p_target_year_levels smallint[])
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare actor uuid:=auth.uid(); years smallint[]; payload jsonb;
  receipt offline_b1_private.event_creation_receipts%rowtype;
  replay boolean:=false;
begin
  if p_organization_id is null or p_request_id is null then
    raise exception 'Organization and request identifiers required' using errcode='22023';
  end if;
  if not public.hnu_verified_user() then raise exception 'Entry not permitted' using errcode='42501'; end if;
  years:=offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,p_target_year_levels);
  payload:=jsonb_build_object('title',btrim(p_title),'starts_at',p_starts_at,'ends_at',p_ends_at,
    'target_year_levels',years);
  perform pg_advisory_xact_lock(hashtextextended(actor::text||':'||p_request_id::text,0));
  select * into receipt from offline_b1_private.event_creation_receipts r
    where r.creator_id=actor and r.request_id=p_request_id;
  if found then
    -- Authorize the original organization, not a caller-supplied foreign ID.
    perform offline_b1_private.entry_manager_org(receipt.organization_id,false);
    if receipt.organization_id is distinct from p_organization_id
      or receipt.original_payload is distinct from payload then
      raise exception 'Creation request identifier conflicts' using errcode='23505';
    end if;
    replay:=true;
  else
    -- Keep the original live manager and Entry admission checks, but do not
    -- create new obligation-version-1 events after the A2-only cutover.
    perform offline_b1_private.entry_manager_org(p_organization_id,true);
    perform 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id for share;
    if not found then raise exception 'Entry creation not permitted' using errcode='42501'; end if;
    raise exception 'Policy-2 obligation-version-1 creation is retired; use create_event_obligations_v2'
      using errcode='55000';
  end if;
  return jsonb_build_object('policy_version',2,'event_id',receipt.event_id,
    'organization_id',receipt.organization_id,'request_id',receipt.request_id,
    'created_by',receipt.creator_id,'created_at',receipt.created_at,'state','DRAFT','replayed',replay);
end;
$$;

comment on function public.create_event_v2(uuid,uuid,text,timestamptz,timestamptz,smallint[])
  is 'Historical Policy-2 obligation-version-1 receipt replay only. New Policy-2 events must use create_event_obligations_v2.';
