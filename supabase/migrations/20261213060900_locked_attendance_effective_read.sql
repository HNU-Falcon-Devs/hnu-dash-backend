-- DASH-MVP-CONSUMER-CORRECTION-001 / W-F04: exact locked participant read.
-- No mutation admission, private grants, or existing wire changes.
begin;

create function public.get_locked_attendance_effective_v1(
  p_organization_id uuid,p_event_id uuid,p_student_id text)
returns jsonb language plpgsql stable security definer set search_path='' set timezone='UTC' as $$
declare uid uuid:=auth.uid(); sid text; summary jsonb; result jsonb;
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_event_id is null or p_student_id is null
    or p_student_id !~ '^[A-Za-z0-9-]{1,64}$' then
    raise exception 'Invalid clearance request' using errcode='22023';
  end if;
  sid:=offline_b1_private.a42_identity(uid);
  if sid is null or sid=p_student_id
    or offline_b1_private.a43_scope(p_organization_id,uid,false) is null
    or not exists(
      select 1 from public.events e
      join offline_b1_private.a2_events a on a.event_id=e.id
      join offline_b1_private.a2_participants t on t.event_id=e.id and t.student_id=p_student_id
      join offline_b1_private.a4_publications p on p.event_id=e.id
      join offline_b1_private.a43_locks l on l.event_id=e.id
      where e.id=p_event_id and e.organization_id=p_organization_id
        and e.policy_version=2 and a.obligation_version=2 and e.state='FINALIZED'
        and e.roster_frozen_at is not null)
    or exists(select 1 from offline_b1_private.a42_disputes d where d.event_id=p_event_id
      and d.student_id=p_student_id and d.actor_id=uid) then
    raise exception 'Clearance unavailable' using errcode='42501';
  end if;

  -- STABLE uses the same statement snapshot for identity, admission, summary
  -- and slots. Do not invoke the detailed student projection (dispute narratives).
  summary:=offline_b1_private.a42_projection(p_event_id,p_student_id,false)->'effective';
  if summary is null then raise exception 'Clearance unavailable' using errcode='42501'; end if;
  select jsonb_build_object('organization_id',p_organization_id,'event_id',p_event_id,
    'student_id',p_student_id,'effective',jsonb_build_object(
      'status',summary->'status',
      'required_checkpoint_count',summary->'required_checkpoint_count',
      'satisfied_checkpoint_count',summary->'satisfied_checkpoint_count',
      'excused_checkpoint_count',summary->'excused_checkpoint_count',
      'reviewer_credited_checkpoint_count',summary->'reviewer_credited_checkpoint_count',
      'assessed_centavos',summary->'assessed_centavos','revision',summary->'revision'),
    'checkpoints',jsonb_agg(jsonb_build_object(
      'checkpoint_id',x.checkpoint_id,'checkpoint_label',x.checkpoint_label,
      'required',x.required,'accepted_evidence',x.accepted_evidence,
      'disposition',x.disposition,'rate_centavos',x.rate_centavos,'revision',x.revision)
      order by x.checkpoint_sort_order,x.checkpoint_id))
    into result from offline_b1_private.a42_slots x
    where x.event_id=p_event_id and x.student_id=p_student_id;
  return result;
end;
$$;

revoke all on function public.get_locked_attendance_effective_v1(uuid,uuid,text)
  from public,anon,authenticated,service_role;
grant execute on function public.get_locked_attendance_effective_v1(uuid,uuid,text) to authenticated;
commit;
