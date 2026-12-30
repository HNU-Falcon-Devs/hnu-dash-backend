-- BE-22: Allow operational exception corroboration categories alongside retained
-- synthetic categories on offline_b1_private.reviews_v2 and
-- public.review_offline_capture_v2.
-- Backward compatible: synthetic categories still require ^synthetic:[A-Za-z0-9_-]{1,128}$.
-- Operational categories require ^[A-Za-z0-9][A-Za-z0-9:._/-]{1,127}$ (2..128 chars, no whitespace).
begin;

do $$
declare
  v_constraint_name text;
  v_dropped integer := 0;
begin
  for v_constraint_name in
    select c.conname
    from pg_catalog.pg_constraint c
    where c.conrelid = 'offline_b1_private.reviews_v2'::regclass
      and c.contype = 'c'
      and pg_catalog.pg_get_constraintdef(c.oid) like '%basis_category%'
  loop
    execute format('alter table offline_b1_private.reviews_v2 drop constraint %I', v_constraint_name);
    v_dropped := v_dropped + 1;
  end loop;

  if v_dropped = 0 then
    raise exception 'Expected existing approval basis CHECK constraint on offline_b1_private.reviews_v2';
  end if;
end;
$$;

alter table offline_b1_private.reviews_v2
  add constraint reviews_v2_approval_basis_check
  check (
    (
      decision = 'approve'
      and basis_category is not null
      and basis_reference is not null
      and (
        (basis_category in ('synthetic_organizer_observation', 'synthetic_event_record')
          and basis_reference ~ '^synthetic:[A-Za-z0-9_-]{1,128}$')
        or (basis_category in ('organizer_observation', 'event_record')
          and basis_reference ~ '^[A-Za-z0-9][A-Za-z0-9:._/-]{1,127}$')
      )
      and validated_capture_at is not null
      and isfinite(validated_capture_at)
    )
    or (
      decision = 'reject'
      and basis_category is null
      and basis_reference is null
      and validated_capture_at is null
    )
  );

create or replace function public.review_offline_capture_v2(
  p_event_id uuid,p_capture_id uuid,p_decision text,p_reason text,
  p_basis_category text,p_basis_reference text,p_validated_capture_at timestamptz
)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; c offline_b1_private.claims_v2%rowtype;
  review_receipt offline_b1_private.reviews_v2%rowtype; why text:=btrim(p_reason); replay boolean:=false;
  valid_basis boolean:=false;
begin
  valid_basis := p_basis_category is not null
    and p_basis_reference is not null
    and (
      (p_basis_category in ('synthetic_organizer_observation','synthetic_event_record')
        and p_basis_reference ~ '^synthetic:[A-Za-z0-9_-]{1,128}$')
      or (p_basis_category in ('organizer_observation','event_record')
        and p_basis_reference ~ '^[A-Za-z0-9][A-Za-z0-9:._/-]{1,127}$')
    );
  if p_capture_id is null or p_decision is null or p_decision not in ('approve','reject')
    or why is null or length(why) not between 1 and 500 or why !~ '[^[:space:]]'
    or (p_decision='approve' and (not valid_basis
      or p_validated_capture_at is null or not isfinite(p_validated_capture_at)))
    or (p_decision='reject' and (p_basis_category is not null or p_basis_reference is not null or p_validated_capture_at is not null)) then
    raise exception 'Expected bounded decision and corroboration for approval' using errcode='22023';
  end if;
  ev:=offline_b1_private.lock_manager_v2(p_event_id,true);
  select * into c from offline_b1_private.claims_v2 claim_row where claim_row.event_id=ev.id and claim_row.capture_id=p_capture_id;
  if not found then raise exception 'Capture not permitted' using errcode='42501'; end if;
  select * into review_receipt from offline_b1_private.reviews_v2 a where a.capture_id=c.capture_id;
  if found then
    if review_receipt.decision is distinct from p_decision or review_receipt.reason is distinct from why
      or review_receipt.basis_category is distinct from p_basis_category or review_receipt.basis_reference is distinct from p_basis_reference
      or review_receipt.validated_capture_at is distinct from p_validated_capture_at then
      raise exception 'Exception decision conflicts' using errcode='23505';
    end if;
    replay:=true;
  else
    if ev.state<>'SYNCING' or not exists(select 1 from offline_b1_private.seals_v2 s where s.event_id=ev.id)
      or c.initial_disposition<>'exception' then
      raise exception 'Only sealed unresolved exceptions may be adjudicated' using errcode='55000';
    end if;
    if p_decision='approve' and (p_validated_capture_at<c.hard_start or p_validated_capture_at>=c.hard_end
      or p_validated_capture_at>c.received_at or (c.plausible_start is not null
        and p_validated_capture_at not between c.plausible_start and c.plausible_end)
      or not exists(select 1 from public.event_roster r where r.event_id=ev.id and r.student_id=c.student_id)) then
      raise exception 'Adjudication cannot override hard bounds' using errcode='22023';
    end if;
    insert into offline_b1_private.reviews_v2 values(c.capture_id,p_decision,why,p_basis_category,p_basis_reference,
      p_validated_capture_at,clock_timestamp(),auth.uid()) returning * into review_receipt;
  end if;
  return to_jsonb(review_receipt)||jsonb_build_object('policy_version',2,'replayed',replay);
end;
$$;

revoke all on function public.review_offline_capture_v2(uuid,uuid,text,text,text,text,timestamptz)
  from public,anon,authenticated,service_role;
grant execute on function public.review_offline_capture_v2(uuid,uuid,text,text,text,text,timestamptz)
  to authenticated;

commit;
