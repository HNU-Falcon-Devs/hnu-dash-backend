-- DASH-MVP-CRUNCH-001 (BE-14): allow A2 preview/freeze with unresolved officers when officer.mode = 'disabled'.
begin;

create or replace function offline_b1_private.a2_candidate(ev public.events)
returns jsonb language plpgsql stable set search_path='' set timezone='UTC' as $$
declare candidate jsonb;
begin
  with config as materialized (
    select a.audience,offline_b1_private.a2_population_json(ev.organization_id) as population
    from offline_b1_private.a2_events a where a.event_id=ev.id
  ), member_rows as materialized (
    select m.user_id,m.role,m.revision
    from public.organization_memberships m
    where m.organization_id=ev.organization_id and m.active and m.role in ('leader','staff')
    order by m.user_id limit 10001
  ), member_identity as materialized (
    select m.user_id,m.role,m.revision,p.student_id as profile_student_id,
      membership_private.valid_email(u.email) as email,u.email_confirmed_at
    from member_rows m left join auth.users u on u.id=m.user_id
    left join public.profiles p on p.user_id=m.user_id
    where (select count(*) from member_rows)<=10000
  ), auth_counts as materialized (
    -- Count all normalized matches, including unconfirmed accounts, in the
    -- same statement snapshot; no per-officer full Auth table count.
    select e.email,count(*) as n
    from (select distinct i.email from member_identity i where i.email is not null) e
    join auth.users x on membership_private.normalized(x.email)=e.email
    group by e.email
  ), officer_rows as materialized (
    select m.user_id,m.role,m.revision,m.profile_student_id,m.email,s.student_id,
      case when m.email_confirmed_at is null or m.email is null then 'unverified'
        when coalesce(a.n,0)<>1 then 'ambiguous_auth'
        when s.student_id is null then 'no_active_roster_match'
        when m.profile_student_id is distinct from s.student_id then 'unlinked_or_conflicting_profile'
        else 'resolved' end as resolution
    from member_identity m left join auth_counts a on a.email=m.email
    left join public.students s on s.institutional_email=m.email and s.active
  ), candidates as materialized (
    select s.student_id,s.full_name as student_name,s.program_code,s.year_level,
      case when o.user_id is null then 'regular' else 'officer' end as category
    from public.students s cross join config f
    left join officer_rows o on o.student_id=s.student_id and o.resolution='resolved'
    where (select count(*) from member_rows)<=10000 and s.active
      -- When officer participation is disabled, unresolved active leader/staff
      -- memberships must not exclude regular student candidates. Resolved
      -- officers remain excluded (category first, no fallback to regular).
      and (f.audience->'officer'->>'mode'='disabled'
        or not exists(select 1 from officer_rows u where u.resolution<>'resolved' and (u.student_id=s.student_id or u.profile_student_id=s.student_id)))
      and f.population @> jsonb_build_array(jsonb_build_object('program_code',s.program_code,'year_level',s.year_level))
      and case when o.user_id is not null then
        f.audience->'officer'->>'mode'='all_eligible'
        or (f.audience->'officer'->>'mode'='selected' and f.audience->'officer'->'pairs' @>
          jsonb_build_array(jsonb_build_object('program_code',s.program_code,'year_level',s.year_level)))
      else f.audience->'regular'->>'mode'='selected' and f.audience->'regular'->'pairs' @>
          jsonb_build_array(jsonb_build_object('program_code',s.program_code,'year_level',s.year_level)) end
    order by s.student_id collate "C" limit 10001
  ), rules as materialized (
    select c.id as checkpoint_id,c.label,c.direction,c.sort_order,c.opens_at,c.closes_at,
      r.regular_required,r.regular_rate_centavos,r.officer_required,r.officer_rate_centavos
    from public.event_checkpoints c left join offline_b1_private.a2_checkpoint_rules r
      on r.event_id=c.event_id and r.checkpoint_id=c.id
    where c.event_id=ev.id order by c.sort_order,c.id limit 65
  )
  select jsonb_build_object('event_id',ev.id,'organization_id',ev.organization_id,'title',ev.title,
    'starts_at',ev.starts_at,'ends_at',ev.ends_at,'audience',f.audience,'population',f.population,
    'active_officer_count',(select count(*) from member_rows),
    'officers',(select coalesce(jsonb_agg(to_jsonb(o) order by o.user_id),'[]'::jsonb) from officer_rows o),
    'participants',(select coalesce(jsonb_agg(to_jsonb(c) order by c.student_id collate "C"),'[]'::jsonb) from candidates c),
    'checkpoints',(select coalesce(jsonb_agg(to_jsonb(c) order by c.sort_order,c.checkpoint_id),'[]'::jsonb) from rules c))
    || coalesce((select jsonb_build_object('publication_grace',jsonb_build_object(
      'days',g.grace_days,'revision',g.revision))
      from offline_b1_private.a4_event_config g where g.event_id=ev.id),'{}'::jsonb)
  into candidate from config f;
  if candidate is null then raise exception 'Obligation contract unavailable' using errcode='42501'; end if;
  perform offline_b1_private.a2_years(candidate->'audience',candidate->'population');
  if (candidate->>'active_officer_count')::bigint>10000 or jsonb_array_length(candidate->'participants')>10000
    or jsonb_array_length(candidate->'checkpoints')>64 then
    raise exception 'Obligation setup exceeds synthetic limits' using errcode='22023';
  end if;
  return candidate;
end;
$$;

create or replace function offline_b1_private.a2_candidate_ready(candidate jsonb)
returns boolean language sql immutable set search_path='' as $$
  select jsonb_array_length(candidate->'participants') between 1 and 10000
    and jsonb_array_length(candidate->'checkpoints') between 1 and 64
    and (coalesce(candidate->'audience'->'officer'->>'mode','')='disabled'
      or not exists(select 1 from jsonb_array_elements(candidate->'officers') x where x->>'resolution'<>'resolved'))
    and not exists(select 1 from jsonb_array_elements(candidate->'checkpoints') x
      where x->>'regular_required' is null or x->>'officer_required' is null
        or x->>'regular_rate_centavos' is null or x->>'officer_rate_centavos' is null);
$$;

create or replace function public.preview_event_obligations_v2(p_event_id uuid,p_limit integer default 100,
  p_offset integer default 0,p_expected_token text default null)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; candidate jsonb; token text; items jsonb;
begin
  if current_setting('transaction_isolation')<>'read committed' then raise exception 'Unsupported transaction isolation' using errcode='55000'; end if;
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,true);
  perform offline_b1_private.entry_manager_org(ev.organization_id,true);
  perform offline_b1_private.entry_require_editable(ev);
  if p_offset>0 and p_expected_token is null then raise exception 'Preview token required' using errcode='22023'; end if;
  candidate:=offline_b1_private.a2_candidate(ev);
  token:=offline_b1_private.a2_token(candidate);
  if p_expected_token is not null and p_expected_token is distinct from token then
    raise exception 'Stale obligation preview' using errcode='55000';
  end if;
  select coalesce(jsonb_agg(x order by n),'[]'::jsonb) into items
    from (select x,n from jsonb_array_elements(candidate->'participants') with ordinality a(x,n)
      order by n limit p_limit offset p_offset) page;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,'preview_token',token,
    'total',jsonb_array_length(candidate->'participants'),'items',items,'checkpoints',candidate->'checkpoints',
    'regular_count',(select count(*) from jsonb_array_elements(candidate->'participants') x where x->>'category'='regular'),
    'officer_count',(select count(*) from jsonb_array_elements(candidate->'participants') x where x->>'category'='officer'),
    'unresolved_officer_count',case when candidate->'audience'->'officer'->>'mode'='disabled' then 0
      else (select count(*) from jsonb_array_elements(candidate->'officers') x where x->>'resolution'<>'resolved') end,
    'can_freeze',offline_b1_private.a2_candidate_ready(candidate) and offline_b1_private.entry_checkpoints_valid(ev));
end;
$$;

create or replace function public.get_event_unresolved_officers_v2(p_event_id uuid,p_expected_token text,
  p_limit integer default 100,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; candidate jsonb; token text; items jsonb; n bigint;
begin
  if current_setting('transaction_isolation')<>'read committed' then raise exception 'Unsupported transaction isolation' using errcode='55000'; end if;
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,true);
  perform offline_b1_private.entry_manager_org(ev.organization_id,true);
  perform offline_b1_private.entry_require_editable(ev);
  candidate:=offline_b1_private.a2_candidate(ev); token:=offline_b1_private.a2_token(candidate);
  if token is distinct from p_expected_token then raise exception 'Stale obligation preview' using errcode='55000'; end if;
  with scoped as materialized (
    select x->>'user_id' as user_id,x->>'resolution' as reason
    from jsonb_array_elements(candidate->'officers') x
    where candidate->'audience'->'officer'->>'mode' is distinct from 'disabled'
      and x->>'resolution'<>'resolved'
  ), page as (select * from scoped order by user_id limit p_limit offset p_offset)
  select (select count(*) from scoped),coalesce(jsonb_agg(to_jsonb(page) order by user_id),'[]'::jsonb)
    into n,items from page;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,
    'preview_token',token,'total',n,'items',items);
end;
$$;

commit;
