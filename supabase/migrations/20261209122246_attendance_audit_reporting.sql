-- DASH-A4.5: bounded, coherent organization audit dataset and generation attribution.
-- No stored report dataset, financial mutation, activation or historical backfill.
begin;
create table offline_b1_private.a45_report_generations (
  report_id uuid primary key,
  organization_id uuid not null references public.organizations(id) on delete restrict,
  event_id uuid references offline_b1_private.a4_publications(event_id) on delete restrict,
  date_from date,
  date_until date,
  actor_id uuid not null references auth.users(id) on delete restrict,
  head_revision bigint not null check(head_revision>0),
  as_of timestamptz not null check(isfinite(as_of)),
  event_count integer not null check(event_count between 0 and 20),
  participant_count integer not null check(participant_count between 0 and 2000),
  checkpoint_row_count integer not null check(checkpoint_row_count between 0 and 40000),
  history_count integer not null check(history_count between 0 and 20000),
  check((event_id is not null and date_from is null and date_until is null and event_count=1)
    or (event_id is null and date_from is not null and date_until is not null
      and date_from>=date '1900-01-01' and date_until<=date '9999-12-31'
      and date_until-date_from between 1 and 366))
);
alter table offline_b1_private.a45_report_generations enable row level security;
create trigger a45_generations_immutable before update or delete or truncate
  on offline_b1_private.a45_report_generations for each statement
  execute function offline_b1_private.a43_immutable();

-- STABLE deliberately pins one statement snapshot for ALL queries here,
-- including nested stable A4.2 projection calls. No dynamic SQL or public RPC
-- calls, no per-participant mutable read/admission authority.
create function offline_b1_private.a45_dataset(p_org uuid,p_event uuid,p_from date,p_until date)
returns jsonb language plpgsql stable set search_path='' set timezone='UTC' as $$
declare ids uuid[]; n_events integer; n_participants integer; n_slots integer;
  n_submissions integer; n_decisions integer; n_corrections integer; n_settlements integer;
  n_history integer; n_built integer; n_bad integer; n_original integer;
  result jsonb; asof timestamptz:=clock_timestamp();
begin
  select coalesce(array_agg(x.id order by x.starts_at,x.id),array[]::uuid[])
    into ids from (select e.id,e.starts_at from public.events e
      join offline_b1_private.a4_publications p on p.event_id=e.id
      where e.organization_id=p_org and e.state='FINALIZED'
      and ((p_event is not null and e.id=p_event) or (p_event is null
        and e.starts_at>=p_from::timestamp at time zone 'Asia/Manila'
        and e.starts_at<p_until::timestamp at time zone 'Asia/Manila'))
      order by e.starts_at,e.id limit 21) x;
  n_events:=cardinality(ids);
  if p_event is not null and n_events=0 then raise exception 'Report unavailable' using errcode='42501'; end if;
  if n_events>20 then raise exception 'Report scope too large' using errcode='54000'; end if;
  select count(*) into n_participants from (select 1 from offline_b1_private.a2_participants a
    where a.event_id=any(ids) limit 2001) x;
  select count(*) into n_slots from (select 1 from offline_b1_private.a2_obligations a
    where a.event_id=any(ids) limit 40001) x;
  if n_participants>2000 or n_slots>40000 then
    raise exception 'Report scope too large' using errcode='54000';
  end if;
  select count(*) into n_submissions from (select 1 from offline_b1_private.a42_disputes d
    where d.event_id=any(ids) limit 20001) x;
  select count(*) into n_decisions from (select 1 from offline_b1_private.a42_decisions v
    join offline_b1_private.a42_disputes d on d.dispute_id=v.dispute_id where d.event_id=any(ids) limit 20001) x;
  select count(*) into n_corrections from (select 1 from offline_b1_private.a43_corrections c
    where c.event_id=any(ids) limit 20001) x;
  select count(*) into n_settlements from (select 1 from offline_b1_private.a44_settlements s
    where s.event_id=any(ids) limit 20001) x;
  n_history:=n_submissions+n_decisions+n_corrections+n_settlements;
  if n_history>20000 then raise exception 'Report scope too large' using errcode='54000'; end if;
  -- Missing frozen original assessment is an integrity failure, not zero due.
  select count(*) into n_original from offline_b1_private.a4_original_results x where x.event_id=any(ids);
  if n_original<>n_participants or exists(
    select 1 from offline_b1_private.a2_participants a where a.event_id=any(ids)
      and not exists(select 1 from offline_b1_private.a4_original_results x
        where x.event_id=a.event_id and x.student_id=a.student_id)) then
    raise exception 'Report source incomplete' using errcode='55000';
  end if;
  -- Project the same original/effective totals used by A4.2–A4.4. Slots are
  -- separately allowlisted; never include the detail=true dispute JSON.
  with participants as materialized (
    select r.event_id,r.student_id,r.category,r.status,r.required_checkpoint_count,
      r.accepted_checkpoint_count,r.assessed_centavos as original_amount,
      offline_b1_private.a42_projection(r.event_id,r.student_id,false)->'effective' as effective,
      coalesce(s.revision,0) as settlement_revision,
      case when s.action='record' then s.amount_centavos else 0 end as recorded,
      case when s.action='record' then s.revision end as active_revision,
      (select count(*) from offline_b1_private.a2_obligations o
        where o.event_id=r.event_id and o.student_id=r.student_id) as obligation_count,
      (select coalesce(jsonb_agg(jsonb_build_object(
        'checkpoint_id',x.checkpoint_id,'label',x.checkpoint_label,'direction',x.checkpoint_direction,
        'sort_order',x.checkpoint_sort_order,'required',x.required,'rate_centavos',x.rate_centavos,
        'accepted_evidence',x.accepted_evidence,'original_missed_centavos',x.missed_centavos,
        'disposition',x.disposition,'revision',x.revision,
        'effective_missed_centavos',case when x.disposition='missed' then x.rate_centavos else 0 end)
        order by x.checkpoint_sort_order,x.checkpoint_id),'[]'::jsonb)
        from offline_b1_private.a42_slots x where x.event_id=r.event_id and x.student_id=r.student_id) as checkpoints
    from offline_b1_private.a4_original_results r
    left join lateral (select y.revision,y.action,y.amount_centavos from offline_b1_private.a44_settlements y
      where y.event_id=r.event_id and y.student_id=r.student_id order by y.revision desc limit 1) s on true
    where r.event_id=any(ids)
  ), amounts as materialized (
    select x.*,(x.effective->>'assessed_centavos')::bigint as effective_amount from participants x
  ), details as materialized (
    select x.*,greatest(x.effective_amount-x.recorded,0) as outstanding,
      greatest(x.recorded-x.effective_amount,0) as excess,
      case when x.recorded>x.effective_amount then 'EXCESS_REQUIRES_RECONCILIATION'
        when x.recorded>0 and x.recorded=x.effective_amount then 'PAID'
        when x.effective_amount=0 then 'NO_PAYMENT_REQUIRED' else 'OUTSTANDING' end as settlement_status
    from amounts x
  )
  select count(*)::integer,count(*) filter(where x.effective is null or x.original_amount is null
      or x.effective_amount is null or x.effective_amount>x.original_amount
      or x.obligation_count not between 1 and 64
      or jsonb_array_length(x.checkpoints)<>x.obligation_count)::integer,
    jsonb_build_object(
      'as_of',asof,'organization_id',p_org,'organization_name',(select o.name from public.organizations o where o.id=p_org),
      'date_timezone','Asia/Manila',
      'counts',jsonb_build_object('events',n_events,'participants',n_participants,
        'checkpoint_rows',n_slots,'history_rows',n_history),
      'totals',jsonb_build_object(
        'original_assessed_centavos',coalesce(sum(x.original_amount),0)::text,
        'effective_assessed_centavos',coalesce(sum(x.effective_amount),0)::text,
        'reduction_centavos',coalesce(sum(x.original_amount-x.effective_amount),0)::text,
        'recorded_centavos',coalesce(sum(x.recorded),0)::text,
        'outstanding_centavos',coalesce(sum(x.outstanding),0)::text,
        'excess_centavos',coalesce(sum(x.excess),0)::text),
      'participants',coalesce(jsonb_agg(jsonb_build_object('event_id',x.event_id,'student_id',x.student_id,
        'category',x.category,'original_status',x.status,'original_required_checkpoint_count',x.required_checkpoint_count,
        'original_accepted_checkpoint_count',x.accepted_checkpoint_count,'original_assessed_centavos',x.original_amount,
        'effective',jsonb_build_object('status',x.effective->>'status',
          'required_checkpoint_count',(x.effective->>'required_checkpoint_count')::integer,
          'satisfied_checkpoint_count',(x.effective->>'satisfied_checkpoint_count')::integer,
          'excused_checkpoint_count',(x.effective->>'excused_checkpoint_count')::integer,
          'reviewer_credited_checkpoint_count',(x.effective->>'reviewer_credited_checkpoint_count')::integer,
          'assessed_centavos',x.effective_amount,'revision',(x.effective->>'revision')::integer),
        'reduction_centavos',x.original_amount-x.effective_amount,
        'settlement_revision',x.settlement_revision::text,'active_record_revision',x.active_revision::text,
        'recorded_centavos',x.recorded,'outstanding_centavos',x.outstanding,'excess_centavos',x.excess,
        'settlement_status',x.settlement_status,'checkpoints',x.checkpoints)
        order by x.event_id,x.student_id collate "C"),'[]'::jsonb),
      'events',(select coalesce(jsonb_agg(jsonb_build_object('event_id',e.id,'title',e.title,
        'starts_at',e.starts_at,'ends_at',e.ends_at,'local_start_date',(e.starts_at at time zone 'Asia/Manila')::date,
        'published_at',p.published_at,'finalized_at',f.finalized_at,'dispute_deadline',p.dispute_deadline,
        'administrative_status',case when l.event_id is null then 'UNLOCKED' else 'LOCKED' end,
        'provisional',l.event_id is null,'locked_at',l.locked_at,'lock_actor_id',l.actor_id,
        'lock_authority_token',l.authority_token,
        'participant_count',(select count(*) from details d where d.event_id=e.id),
        'checkpoint_count',(select count(*) from public.event_checkpoints c where c.event_id=e.id))
        order by e.starts_at,e.id),'[]'::jsonb)
        from public.events e join offline_b1_private.a4_publications p on p.event_id=e.id
        join offline_b1_private.finalizations_v2 f on f.event_id=e.id
        left join offline_b1_private.a43_locks l on l.event_id=e.id where e.id=any(ids)),
      'disputes',(select coalesce(jsonb_agg(jsonb_build_object('event_id',d.event_id,'student_id',d.student_id,
        'checkpoint_id',d.checkpoint_id,'dispute_id',d.dispute_id,'submitted_at',d.submitted_at,'actor_id',d.actor_id,
        'revision',coalesce(v.revision,1),'status',coalesce(v.outcome,'SUBMITTED'))
        order by d.event_id,d.student_id collate "C",d.checkpoint_id),'[]'::jsonb)
        from offline_b1_private.a42_disputes d
        left join lateral (select y.revision,y.outcome from offline_b1_private.a42_decisions y
          where y.dispute_id=d.dispute_id order by y.revision desc limit 1) v on true where d.event_id=any(ids)),
      'decisions',(select coalesce(jsonb_agg(jsonb_build_object('event_id',d.event_id,'student_id',d.student_id,
        'checkpoint_id',d.checkpoint_id,'dispute_id',d.dispute_id,'revision',v.revision,'actor_id',v.actor_id,
        'authority_token',v.authority_token,'outcome',v.outcome,'decided_at',v.decided_at)
        order by d.event_id,d.student_id collate "C",d.checkpoint_id,v.revision),'[]'::jsonb)
        from offline_b1_private.a42_decisions v join offline_b1_private.a42_disputes d on d.dispute_id=v.dispute_id
        where d.event_id=any(ids)),
      'corrections',(select coalesce(jsonb_agg(jsonb_build_object('event_id',c.event_id,'student_id',c.student_id,
        'checkpoint_id',c.checkpoint_id,'actor_id',c.actor_id,'head_revision',c.head_revision::text,
        'season_id',c.season_id,'season_revision',c.season_revision::text,'schedule_revision',c.schedule_revision::text,
        'prior_disposition',c.prior_disposition,'new_disposition',c.new_disposition,'rate_centavos',c.rate_centavos,
        'before_assessed_centavos',c.before_assessed_centavos,'after_assessed_centavos',c.after_assessed_centavos,
        'before_revision',c.before_revision,'after_revision',c.after_revision,'corrected_at',c.corrected_at)
        order by c.event_id,c.student_id collate "C",c.after_revision,c.checkpoint_id),'[]'::jsonb)
        from offline_b1_private.a43_corrections c where c.event_id=any(ids)),
      'settlements',(select coalesce(jsonb_agg(jsonb_build_object('event_id',s.event_id,'student_id',s.student_id,
        'revision',s.revision::text,'action',s.action,'reversed_revision',s.reversed_revision::text,
        'amount_centavos',s.amount_centavos,'assessment_revision',s.assessment_revision,
        'external_reference',s.external_reference,'actor_id',s.actor_id,'authority_token',s.authority_token,
        'season_id',s.season_id,'season_revision',s.season_revision::text,
        'schedule_revision',s.schedule_revision::text,'recorded_at',s.recorded_at)
        order by s.event_id,s.student_id collate "C",s.revision),'[]'::jsonb)
        from offline_b1_private.a44_settlements s where s.event_id=any(ids)))
    into n_built,n_bad,result from details x;
  if n_built<>n_participants or n_bad<>0 or jsonb_array_length(result->'events')<>n_events
    or jsonb_array_length(result->'disputes')<>n_submissions or jsonb_array_length(result->'decisions')<>n_decisions
    or jsonb_array_length(result->'corrections')<>n_corrections or jsonb_array_length(result->'settlements')<>n_settlements
    or (select coalesce(sum(jsonb_array_length(y->'checkpoints')),0) from jsonb_array_elements(result->'participants') y)<>n_slots
    or (result->'totals'->>'effective_assessed_centavos')::bigint+(result->'totals'->>'excess_centavos')::bigint
       <>(result->'totals'->>'recorded_centavos')::bigint+(result->'totals'->>'outstanding_centavos')::bigint then
    raise exception 'Report source incomplete' using errcode='55000';
  end if;
  return result;
end;
$$;

create function public.generate_organization_audit_report_v1(p_organization_id uuid,p_expected_head_revision bigint,
  p_event_id uuid default null,p_date_from date default null,p_date_until date default null)
returns jsonb language plpgsql volatile security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare uid uuid:=auth.uid(); sid text; token text; dataset jsonb; report_key uuid:=gen_random_uuid();
begin
  perform offline_b1_private.a42_read_committed();
  if p_organization_id is null or p_expected_head_revision is null or p_expected_head_revision<1
    or (p_event_id is not null and (p_date_from is not null or p_date_until is not null))
    or (p_event_id is null and (p_date_from is null or p_date_until is null
      or not isfinite(p_date_from) or not isfinite(p_date_until)
      or p_date_from not between date '1900-01-01' and date '9999-12-31'
      or p_date_until not between date '1900-01-01' and date '9999-12-31')) then
    raise exception 'Invalid report scope' using errcode='22023';
  end if;
  if p_event_id is null and p_date_until-p_date_from not between 1 and 366 then
    raise exception 'Invalid report scope' using errcode='22023';
  end if;
  if coalesce(offline_b1_private.a43_scope(p_organization_id,uid,false) like 'head:%',false)=false
    or offline_b1_private.a42_identity(uid) is null then raise exception 'Report unavailable' using errcode='42501'; end if;
  -- Non-event read: org SHARE and live Auth/roster/profile/membership SHARE.
  -- Never take an event lock after org lock; MVCC provides coherence without
  -- blocking correction/settlement transactions. Membership changes serialize.
  token:=offline_b1_private.a43_lock_scope(p_organization_id,uid,false,true);
  sid:=offline_b1_private.a42_identity(uid);
  if token<>('head:'||p_expected_head_revision::text) then raise exception 'Stale report authority' using errcode='55000'; end if;
  -- Separate statement after locks; stable builder sees one fresh snapshot.
  select offline_b1_private.a45_dataset(p_organization_id,p_event_id,p_date_from,p_date_until) into dataset;
  dataset:=dataset||jsonb_build_object('report_id',report_key,'actor_id',uid,'head_revision',p_expected_head_revision::text,
    'scope',jsonb_build_object('event_id',p_event_id,'date_from',p_date_from,'date_until',p_date_until));
  if octet_length(dataset::text)>33554432 then raise exception 'Report scope too large' using errcode='54000'; end if;
  insert into offline_b1_private.a45_report_generations(report_id,organization_id,event_id,date_from,date_until,
    actor_id,head_revision,as_of,event_count,participant_count,checkpoint_row_count,history_count)
    values(report_key,p_organization_id,p_event_id,p_date_from,p_date_until,uid,p_expected_head_revision,
      (dataset->>'as_of')::timestamptz,(dataset->'counts'->>'events')::integer,
      (dataset->'counts'->>'participants')::integer,(dataset->'counts'->>'checkpoint_rows')::integer,
      (dataset->'counts'->>'history_rows')::integer);
  if sid is null or offline_b1_private.a42_identity(uid) is distinct from sid
    or offline_b1_private.a43_scope(p_organization_id,uid,false) is distinct from token then
    raise exception 'Report unavailable' using errcode='42501';
  end if;
  return dataset;
end;
$$;
revoke all on offline_b1_private.a45_report_generations from public,anon,authenticated,service_role;
revoke all on function offline_b1_private.a45_dataset(uuid,uuid,date,date) from public,anon,authenticated,service_role;
revoke all on function public.generate_organization_audit_report_v1(uuid,bigint,uuid,date,date) from public,anon,authenticated,service_role;
grant execute on function public.generate_organization_audit_report_v1(uuid,bigint,uuid,date,date) to authenticated;
commit;
