-- DASH-A2-OBLIGATIONS-001: additive obligation model, capture policy unchanged.
begin;

create table offline_b1_private.a2_enabled_organizations (
  organization_id uuid primary key references public.organizations(id) on delete restrict
);
create table offline_b1_private.a2_population (
  organization_id uuid not null references public.organizations(id) on delete restrict,
  program_code text not null check(program_code ~ '^[A-Z0-9-]{2,32}$'),
  year_level smallint not null check(year_level between 1 and 6),
  primary key(organization_id,program_code,year_level)
);
create table offline_b1_private.a2_events (
  event_id uuid primary key references public.events(id) on delete restrict,
  obligation_version smallint not null default 2 check(obligation_version=2),
  audience jsonb not null check(jsonb_typeof(audience)='object')
);
alter table public.event_checkpoints add constraint a2_checkpoint_event_key unique(event_id,id);
create table offline_b1_private.a2_checkpoint_rules (
  event_id uuid not null references offline_b1_private.a2_events(event_id) on delete restrict,
  checkpoint_id uuid not null,
  regular_required boolean not null,
  regular_rate_centavos integer not null check(regular_rate_centavos between 0 and 1000000),
  officer_required boolean not null,
  officer_rate_centavos integer not null check(officer_rate_centavos between 0 and 1000000),
  primary key(event_id,checkpoint_id),
  foreign key(event_id,checkpoint_id) references public.event_checkpoints(event_id,id) on delete cascade,
  check(regular_required or regular_rate_centavos=0),
  check(officer_required or officer_rate_centavos=0)
);
create table offline_b1_private.a2_participants (
  event_id uuid not null references offline_b1_private.a2_events(event_id) on delete restrict,
  student_id text not null,
  category text not null check(category in ('regular','officer')),
  primary key(event_id,student_id),
  foreign key(event_id,student_id) references public.event_roster(event_id,student_id) on delete restrict
);
create table offline_b1_private.a2_obligations (
  event_id uuid not null,
  student_id text not null,
  checkpoint_id uuid not null,
  required boolean not null,
  rate_centavos integer not null check(rate_centavos between 0 and 1000000),
  primary key(event_id,student_id,checkpoint_id),
  foreign key(event_id,student_id) references offline_b1_private.a2_participants(event_id,student_id) on delete restrict,
  foreign key(event_id,checkpoint_id) references offline_b1_private.a2_checkpoint_rules(event_id,checkpoint_id) on delete restrict,
  check(required or rate_centavos=0)
);
alter table offline_b1_private.a2_enabled_organizations enable row level security;
alter table offline_b1_private.a2_population enable row level security;
alter table offline_b1_private.a2_events enable row level security;
alter table offline_b1_private.a2_checkpoint_rules enable row level security;
alter table offline_b1_private.a2_participants enable row level security;
alter table offline_b1_private.a2_obligations enable row level security;

create function offline_b1_private.is_a2(eid uuid)
returns boolean language sql stable set search_path='' as $$
  select exists(select 1 from offline_b1_private.a2_events a where a.event_id=eid);
$$;
create function offline_b1_private.a2_require_version(eid uuid, expected boolean)
returns void language plpgsql stable set search_path='' as $$
begin
  if offline_b1_private.is_a2(eid) is distinct from expected then
    raise exception 'Obligation contract unavailable' using errcode='42501';
  end if;
end;
$$;

-- Private configuration and snapshot rows are fenced by the same parent lock.
create function offline_b1_private.a2_edit_guard()
returns trigger language plpgsql security definer set search_path='' as $$
declare eid uuid; ev public.events%rowtype;
begin
  eid:=case when tg_op='DELETE' then old.event_id else new.event_id end;
  if tg_op='UPDATE' and new.event_id is distinct from old.event_id then
    raise exception 'Event association immutable' using errcode='42501';
  end if;
  select * into ev from public.events e where e.id=eid for update;
  if not found or ev.policy_version<>2 or ev.state<>'DRAFT' or ev.roster_frozen_at is not null then
    raise exception 'Obligation setup is frozen' using errcode='55000';
  end if;
  if tg_table_name='a2_events' then
    if tg_op='DELETE' or not exists(select 1 from offline_b1_private.event_creation_receipts r
      where r.event_id=eid and r.original_payload->>'obligation_version'='2') then
      raise exception 'Obligation version immutable' using errcode='42501';
    end if;
  end if;
  if tg_table_name in ('a2_participants','a2_obligations') and tg_op<>'INSERT' then
    raise exception 'Obligation snapshot immutable' using errcode='42501';
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
create trigger a2_event_edit before insert or update or delete on offline_b1_private.a2_events
  for each row execute function offline_b1_private.a2_edit_guard();
create trigger a2_rule_edit before insert or update or delete on offline_b1_private.a2_checkpoint_rules
  for each row execute function offline_b1_private.a2_edit_guard();
create trigger a2_participant_edit before insert or update or delete on offline_b1_private.a2_participants
  for each row execute function offline_b1_private.a2_edit_guard();
create trigger a2_obligation_edit before insert or update or delete on offline_b1_private.a2_obligations
  for each row execute function offline_b1_private.a2_edit_guard();

-- A2 checkpoint changes via the existing parent guard; private rules cascade on draft deletion.
create function offline_b1_private.a2_roster_guard()
returns trigger language plpgsql security definer set search_path='' as $$
declare eid uuid;
begin
  eid:=case when tg_op='DELETE' then old.event_id else new.event_id end;
  if offline_b1_private.is_a2(eid) or (tg_op='UPDATE' and offline_b1_private.is_a2(old.event_id)) then
    if tg_op<>'INSERT' then raise exception 'Obligation roster immutable' using errcode='42501'; end if;
    perform 1 from public.events e where e.id=eid and e.state='DRAFT' and e.roster_frozen_at is null for update;
    if not found then raise exception 'Obligation roster frozen' using errcode='55000'; end if;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
create trigger a2_roster_edit before insert or update or delete on public.event_roster
  for each row execute function offline_b1_private.a2_roster_guard();

-- Canonical finite selections; reject rather than silently deduplicate.
create function offline_b1_private.a2_pairs(p jsonb)
returns jsonb language plpgsql immutable set search_path='' as $$
declare v jsonb; result jsonb;
begin
  if jsonb_typeof(p) is distinct from 'array' then
    raise exception 'Expected program/year pairs' using errcode='22023';
  end if;
  if jsonb_array_length(p)>384 then raise exception 'Population too large' using errcode='22023'; end if;
  for v in select value from jsonb_array_elements(p) loop
    if jsonb_typeof(v) is distinct from 'object' then raise exception 'Invalid pair' using errcode='22023'; end if;
    if (select count(*) from jsonb_object_keys(v))<>2
      or jsonb_typeof(v->'program_code') is distinct from 'string'
      or coalesce(v->>'program_code','') !~ '^[A-Z0-9-]{2,32}$'
      or jsonb_typeof(v->'year_level') is distinct from 'number'
      or coalesce(v->>'year_level','') !~ '^[1-6]$' then
      raise exception 'Invalid program/year pair' using errcode='22023';
    end if;
  end loop;
  if (select count(distinct value) from jsonb_array_elements(p))<>jsonb_array_length(p)
    or (select count(distinct value->>'program_code') from jsonb_array_elements(p))>64 then
    raise exception 'Duplicate or excessive program/year pairs' using errcode='22023';
  end if;
  select coalesce(jsonb_agg(value order by (value->>'program_code') collate "C",(value->>'year_level')::integer),'[]'::jsonb)
    into result from jsonb_array_elements(p);
  return result;
end;
$$;
create function offline_b1_private.a2_audience(p jsonb)
returns jsonb language plpgsql immutable set search_path='' as $$
declare k text; v jsonb; mode text; pairs jsonb; answer jsonb:='{}';
begin
  if jsonb_typeof(p) is distinct from 'object' then raise exception 'Invalid audience' using errcode='22023'; end if;
  if (select count(*) from jsonb_object_keys(p))<>2 then raise exception 'Invalid audience' using errcode='22023'; end if;
  foreach k in array array['regular','officer'] loop
    v:=p->k;
    if jsonb_typeof(v) is distinct from 'object' then raise exception 'Invalid category' using errcode='22023'; end if;
    if (select count(*) from jsonb_object_keys(v))<>2 then raise exception 'Invalid category' using errcode='22023'; end if;
    mode:=v->>'mode'; pairs:=offline_b1_private.a2_pairs(v->'pairs');
    if mode is null or mode not in ('disabled','selected','all_eligible')
      or (k='regular' and mode='all_eligible')
      or (mode='selected') is distinct from (jsonb_array_length(pairs)>0) then
      raise exception 'Invalid audience mode' using errcode='22023';
    end if;
    answer:=answer||jsonb_build_object(k,jsonb_build_object('mode',mode,'pairs',pairs));
  end loop;
  if answer->'regular'->>'mode'='disabled' and answer->'officer'->>'mode'='disabled' then
    raise exception 'At least one category required' using errcode='22023';
  end if;
  return answer;
end;
$$;
create function offline_b1_private.a2_population_json(org uuid)
returns jsonb language sql stable set search_path='' as $$
  select coalesce(jsonb_agg(jsonb_build_object('program_code',p.program_code,'year_level',p.year_level)
    order by p.program_code collate "C",p.year_level),'[]'::jsonb)
  from offline_b1_private.a2_population p where p.organization_id=org;
$$;
create function offline_b1_private.a2_years(audience jsonb, population jsonb)
returns smallint[] language plpgsql immutable set search_path='' as $$
declare pairs jsonb; years smallint[];
begin
  pairs:=(audience->'regular'->'pairs')||(audience->'officer'->'pairs');
  if jsonb_array_length(population)=0 or not population @> pairs then
    raise exception 'Audience outside organization population' using errcode='22023';
  end if;
  if audience->'officer'->>'mode'='all_eligible' then pairs:=pairs||population; end if;
  select array_agg(distinct (x->>'year_level')::smallint order by (x->>'year_level')::smallint)
    into years from jsonb_array_elements(pairs) x;
  return years;
end;
$$;
create function public.get_organization_population_v2(p_organization_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
begin
  perform offline_b1_private.entry_manager_org(p_organization_id,false);
  return jsonb_build_object('obligation_version',2,'organization_id',p_organization_id,
    'pairs',offline_b1_private.a2_population_json(p_organization_id));
end;
$$;
create function public.set_organization_population_v2(p_organization_id uuid,p_pairs jsonb)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='250ms' as $$
declare pairs jsonb;
begin
  if not public.is_platform_admin() then raise exception 'Population not permitted' using errcode='42501'; end if;
  perform offline_b1_private.entry_manager_org(p_organization_id,true);
  if not public.is_platform_admin() then raise exception 'Population not permitted' using errcode='42501'; end if;
  perform 1 from public.organizations where id=p_organization_id for update;
  pairs:=offline_b1_private.a2_pairs(p_pairs);
  delete from offline_b1_private.a2_population where organization_id=p_organization_id;
  insert into offline_b1_private.a2_population
    select p_organization_id,x->>'program_code',(x->>'year_level')::smallint from jsonb_array_elements(pairs) x;
  return jsonb_build_object('obligation_version',2,'organization_id',p_organization_id,'pairs',pairs);
end;
$$;


create function offline_b1_private.a2_event_item(ev public.events)
returns jsonb language sql stable set search_path='' set timezone='UTC' as $$
  select (offline_b1_private.entry_event_item(ev)-'target_year_levels')
    ||jsonb_build_object('obligation_version',2,'audience',a.audience)
    from offline_b1_private.a2_events a where a.event_id=ev.id;
$$;
create function public.create_event_obligations_v2(p_organization_id uuid,p_request_id uuid,p_title text,
  p_starts_at timestamptz,p_ends_at timestamptz,p_audience jsonb)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare actor uuid:=auth.uid(); years smallint[]; payload jsonb; audience jsonb;
  receipt offline_b1_private.event_creation_receipts%rowtype;
  ev public.events%rowtype; replay boolean:=false;
begin
  if p_organization_id is null or p_request_id is null then
    raise exception 'Organization and request identifiers required' using errcode='22023';
  end if;
  if not public.hnu_verified_user() then raise exception 'Entry not permitted' using errcode='42501'; end if;
  audience:=offline_b1_private.a2_audience(p_audience);
  perform offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,array[1]::smallint[]);
  payload:=jsonb_build_object('title',btrim(p_title),'starts_at',p_starts_at,'ends_at',p_ends_at,
    'obligation_version',2,'audience',audience);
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
    perform offline_b1_private.entry_manager_org(p_organization_id,true);
    perform 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id for share;
    if not found then raise exception 'Entry creation not permitted' using errcode='42501'; end if;
    perform 1 from offline_b1_private.a2_enabled_organizations g where g.organization_id=p_organization_id for share;
    if not found then raise exception 'Obligation creation not permitted' using errcode='42501'; end if;
    years:=offline_b1_private.a2_years(audience,offline_b1_private.a2_population_json(p_organization_id));
    insert into public.events(organization_id,created_by,title,starts_at,ends_at,target_year_levels,
      policy_version,state,created_at)
    values(p_organization_id,actor,btrim(p_title),p_starts_at,p_ends_at,years,2,'DRAFT',clock_timestamp())
    returning * into ev;
    insert into offline_b1_private.event_creation_receipts
      (event_id,creator_id,organization_id,request_id,original_payload,created_at)
    values(ev.id,actor,p_organization_id,p_request_id,payload,ev.created_at)
    returning * into receipt;
    insert into offline_b1_private.a2_events(event_id,audience) values(ev.id,audience);
  end if;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',receipt.event_id,
    'organization_id',receipt.organization_id,'request_id',receipt.request_id,
    'created_by',receipt.creator_id,'created_at',receipt.created_at,'state','DRAFT','replayed',replay);
end;
$$;
create function public.update_draft_event_obligations_v2(p_event_id uuid,p_title text,p_starts_at timestamptz,
  p_ends_at timestamptz,p_audience jsonb)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; years smallint[]; normalized_audience jsonb;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,true);
  perform offline_b1_private.entry_require_editable(ev);
  normalized_audience:=offline_b1_private.a2_audience(p_audience);
  years:=offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,offline_b1_private.a2_years(normalized_audience,offline_b1_private.a2_population_json(ev.organization_id)));
  if exists(select 1 from public.event_checkpoints c where c.event_id=ev.id
    and (c.opens_at<p_starts_at or c.closes_at>p_ends_at)) then
    raise exception 'Event schedule would exclude an existing checkpoint' using errcode='22023';
  end if;
  update public.events set title=btrim(p_title),starts_at=p_starts_at,ends_at=p_ends_at,
    target_year_levels=years where id=ev.id;
  update offline_b1_private.a2_events a set audience=normalized_audience where a.event_id=ev.id;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,'state','DRAFT');
end;
$$;
create function public.save_event_checkpoint_obligations_v2(p_event_id uuid,p_checkpoint_id uuid,p_mode text,
  p_label text,p_direction text,p_opens_at timestamptz,p_closes_at timestamptz,p_sort_order integer,p_regular_required boolean,p_regular_rate_centavos integer,
  p_officer_required boolean,p_officer_rate_centavos integer)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; c public.event_checkpoints%rowtype;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,true);
  perform offline_b1_private.entry_require_editable(ev);
  if p_regular_required is null or p_officer_required is null
    or p_regular_rate_centavos is null or p_regular_rate_centavos not between 0 and 1000000
    or p_officer_rate_centavos is null or p_officer_rate_centavos not between 0 and 1000000
    or (not p_regular_required and p_regular_rate_centavos<>0)
    or (not p_officer_required and p_officer_rate_centavos<>0) then
    raise exception 'Invalid obligation rate' using errcode='22023'; end if;
  if p_checkpoint_id is null or p_mode is null or p_mode not in ('create','update')
    or p_label is null or length(btrim(p_label)) not between 2 and 80
    or p_direction is null or p_direction not in ('IN','OUT')
    or p_opens_at is null or p_closes_at is null or not isfinite(p_opens_at) or not isfinite(p_closes_at)
    or p_opens_at>=p_closes_at or p_opens_at<ev.starts_at or p_closes_at>ev.ends_at
    or p_sort_order is null or p_sort_order<0 then
    raise exception 'Invalid checkpoint configuration' using errcode='22023';
  end if;
  if p_mode='create' then
    if (select count(*) from public.event_checkpoints x where x.event_id=ev.id)>=64 then
      raise exception 'Checkpoint limit exceeded' using errcode='22023'; end if;
    insert into public.event_checkpoints(id,event_id,label,direction,opens_at,closes_at,sort_order)
      values(p_checkpoint_id,ev.id,btrim(p_label),p_direction,p_opens_at,p_closes_at,p_sort_order)
      returning * into c;
  else
    update public.event_checkpoints x set label=btrim(p_label),direction=p_direction,
      opens_at=p_opens_at,closes_at=p_closes_at,sort_order=p_sort_order
      where x.id=p_checkpoint_id and x.event_id=ev.id returning * into c;
    if not found then raise exception 'Checkpoint not permitted' using errcode='42501'; end if;
  end if;
  insert into offline_b1_private.a2_checkpoint_rules values(ev.id,c.id,p_regular_required,p_regular_rate_centavos,p_officer_required,p_officer_rate_centavos)
    on conflict(event_id,checkpoint_id) do update set regular_required=excluded.regular_required,
      regular_rate_centavos=excluded.regular_rate_centavos,officer_required=excluded.officer_required,
      officer_rate_centavos=excluded.officer_rate_centavos;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,'checkpoint_id',c.id,
    'label',c.label,'direction',c.direction,'opens_at',c.opens_at,'closes_at',c.closes_at,'sort_order',c.sort_order,'regular_required',p_regular_required,'regular_rate_centavos',p_regular_rate_centavos,
    'officer_required',p_officer_required,'officer_rate_centavos',p_officer_rate_centavos);
end;
$$;
create or replace function public.update_draft_event_v2(p_event_id uuid,p_title text,p_starts_at timestamptz,
  p_ends_at timestamptz,p_target_year_levels smallint[])
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; years smallint[];
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,false);
  perform offline_b1_private.entry_require_editable(ev);
  years:=offline_b1_private.entry_validate_event(p_title,p_starts_at,p_ends_at,p_target_year_levels);
  if exists(select 1 from public.event_checkpoints c where c.event_id=ev.id
    and (c.opens_at<p_starts_at or c.closes_at>p_ends_at)) then
    raise exception 'Event schedule would exclude an existing checkpoint' using errcode='22023';
  end if;
  update public.events set title=btrim(p_title),starts_at=p_starts_at,ends_at=p_ends_at,
    target_year_levels=years where id=ev.id;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'state','DRAFT');
end;
$$;

create or replace function public.save_event_checkpoint_v2(p_event_id uuid,p_checkpoint_id uuid,p_mode text,
  p_label text,p_direction text,p_opens_at timestamptz,p_closes_at timestamptz,p_sort_order integer)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; c public.event_checkpoints%rowtype;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,false);
  perform offline_b1_private.entry_require_editable(ev);
  if p_checkpoint_id is null or p_mode is null or p_mode not in ('create','update')
    or p_label is null or length(btrim(p_label)) not between 2 and 80
    or p_direction is null or p_direction not in ('IN','OUT')
    or p_opens_at is null or p_closes_at is null or not isfinite(p_opens_at) or not isfinite(p_closes_at)
    or p_opens_at>=p_closes_at or p_opens_at<ev.starts_at or p_closes_at>ev.ends_at
    or p_sort_order is null or p_sort_order<0 then
    raise exception 'Invalid checkpoint configuration' using errcode='22023';
  end if;
  if p_mode='create' then
    insert into public.event_checkpoints(id,event_id,label,direction,opens_at,closes_at,sort_order)
      values(p_checkpoint_id,ev.id,btrim(p_label),p_direction,p_opens_at,p_closes_at,p_sort_order)
      returning * into c;
  else
    update public.event_checkpoints x set label=btrim(p_label),direction=p_direction,
      opens_at=p_opens_at,closes_at=p_closes_at,sort_order=p_sort_order
      where x.id=p_checkpoint_id and x.event_id=ev.id returning * into c;
    if not found then raise exception 'Checkpoint not permitted' using errcode='42501'; end if;
  end if;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'checkpoint_id',c.id,
    'label',c.label,'direction',c.direction,'opens_at',c.opens_at,'closes_at',c.closes_at,'sort_order',c.sort_order);
end;
$$;

create or replace function public.freeze_event_roster_v2(p_event_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; frozen timestamptz; roster_count bigint;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,false);
  perform offline_b1_private.entry_require_editable(ev);
  if not offline_b1_private.entry_checkpoints_valid(ev) then
    raise exception 'Cannot freeze without valid checkpoints' using errcode='22023';
  end if;
  frozen:=clock_timestamp();
  insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
    select ev.id,s.student_id,s.full_name,s.program_code,s.year_level,frozen
    from public.students s where s.active and s.program_code='BSIT' and s.year_level=any(ev.target_year_levels);
  get diagnostics roster_count=row_count;
  if roster_count=0 then raise exception 'Cannot freeze an empty eligible roster' using errcode='22023'; end if;
  update public.events set roster_frozen_at=frozen where id=ev.id;
  return jsonb_build_object('policy_version',2,'event_id',ev.id,'roster_frozen_at',frozen,'roster_count',roster_count);
end;
$$;

create or replace function public.get_managed_event_v2(p_event_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; active_org boolean; head_role boolean; admin_role boolean;
  editable boolean; counts record;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,false);
  select o.active into active_org from public.organizations o where o.id=ev.organization_id;
  admin_role:=public.is_platform_admin();
  select exists(select 1 from public.organization_memberships m where m.organization_id=ev.organization_id
    and m.user_id=auth.uid() and m.role='leader' and m.active and active_org) into head_role;
  editable:=active_org and ev.state='DRAFT' and ev.roster_frozen_at is null;
  select * into counts from offline_b1_private.entry_assignment_counts(ev);
  return offline_b1_private.entry_event_item(ev)||jsonb_build_object(
    'actor_id',auth.uid(),'role',case when head_role and admin_role then 'head_admin'
      when admin_role then 'admin' else 'head' end,
    'checkpoints',(select coalesce(jsonb_agg(jsonb_build_object('checkpoint_id',c.id,
      'label',c.label,'direction',c.direction,'sort_order',c.sort_order,
      'opens_at',c.opens_at,'closes_at',c.closes_at) order by c.sort_order,c.id),'[]'::jsonb)
      from public.event_checkpoints c where c.event_id=ev.id),
    'roster_count',case when ev.roster_frozen_at is null then null
      else (select count(*) from public.event_roster r where r.event_id=ev.id) end,
    'active_assignment_count',counts.active_assignment_count,
    'prepared_assignment_count',counts.prepared_assignment_count,
    'capabilities',jsonb_build_object('can_edit',editable,'can_freeze',editable,
      'can_assign',active_org and ev.state in ('DRAFT','OPEN'),
      'can_open',active_org and ev.state='DRAFT' and ev.opened_at is null
        and offline_b1_private.entry_setup_ready(ev)));
end;
$$;

create or replace function public.get_event_roster_v2(p_event_id uuid,p_limit integer default 100,
  p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,false);
  if ev.roster_frozen_at is null then raise exception 'Roster is not frozen' using errcode='55000'; end if;
  with page as (
    select r.student_id,r.student_name,r.program_code,r.year_level,r.frozen_at
    from public.event_roster r where r.event_id=ev.id
    order by r.student_id collate "C" limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'event_id',ev.id,
    'total',(select count(*) from public.event_roster r where r.event_id=ev.id),
    'items',(select coalesce(jsonb_agg(to_jsonb(p) order by p.student_id collate "C"),'[]'::jsonb)
      from page p)) into answer;
  return answer;
end;
$$;
create or replace function public.list_managed_events_v2(p_organization_id uuid,p_limit integer default 100,
  p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare active_org boolean; answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  active_org:=offline_b1_private.entry_manager_org(p_organization_id,false);
  with scoped as (
    select e as ev,e.starts_at,e.id from public.events e join offline_b1_private.event_creation_receipts r on r.event_id=e.id
    where e.organization_id=p_organization_id and e.policy_version=2 and not offline_b1_private.is_a2(e.id)
  ), page as (
    select s.* from scoped s order by s.starts_at desc,s.id limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'organization_id',p_organization_id,
    'creation_enabled',active_org and exists(select 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id),
    'items',(select coalesce(jsonb_agg(offline_b1_private.entry_event_item(p.ev)
      order by p.starts_at desc,p.id),'[]'::jsonb) from page p),
    'total',(select count(*) from scoped)) into answer;
  return answer;
end;
$$;
create function public.list_managed_events_obligations_v2(p_organization_id uuid,p_limit integer default 100,
  p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare active_org boolean; answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  active_org:=offline_b1_private.entry_manager_org(p_organization_id,false);
  with scoped as (
    select e as ev,e.starts_at,e.id from public.events e join offline_b1_private.event_creation_receipts r on r.event_id=e.id
    where e.organization_id=p_organization_id and e.policy_version=2 and offline_b1_private.is_a2(e.id)
  ), page as (
    select s.* from scoped s order by s.starts_at desc,s.id limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'obligation_version',2,'organization_id',p_organization_id,
    'creation_enabled',active_org and exists(select 1 from offline_b1_private.entry_enabled_organizations g
      where g.organization_id=p_organization_id) and exists(select 1 from offline_b1_private.a2_enabled_organizations g where g.organization_id=p_organization_id),
    'items',(select coalesce(jsonb_agg(offline_b1_private.a2_event_item(p.ev)
      order by p.starts_at desc,p.id),'[]'::jsonb) from page p),
    'total',(select count(*) from scoped)) into answer;
  return answer;
end;
$$;
create function public.get_managed_event_obligations_v2(p_event_id uuid)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; active_org boolean; head_role boolean; admin_role boolean;
  editable boolean; counts record;
begin
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,true);
  select o.active into active_org from public.organizations o where o.id=ev.organization_id;
  admin_role:=public.is_platform_admin();
  select exists(select 1 from public.organization_memberships m where m.organization_id=ev.organization_id
    and m.user_id=auth.uid() and m.role='leader' and m.active and active_org) into head_role;
  editable:=active_org and ev.state='DRAFT' and ev.roster_frozen_at is null;
  select * into counts from offline_b1_private.entry_assignment_counts(ev);
  return offline_b1_private.a2_event_item(ev)||jsonb_build_object(
    'actor_id',auth.uid(),'role',case when head_role and admin_role then 'head_admin'
      when admin_role then 'admin' else 'head' end,
    'checkpoints',(select coalesce(jsonb_agg(jsonb_build_object('checkpoint_id',c.id,
      'label',c.label,'direction',c.direction,'sort_order',c.sort_order,
      'opens_at',c.opens_at,'closes_at',c.closes_at,
      'regular_required',r.regular_required,'regular_rate_centavos',r.regular_rate_centavos,
      'officer_required',r.officer_required,'officer_rate_centavos',r.officer_rate_centavos)
      order by c.sort_order,c.id),'[]'::jsonb)
      from public.event_checkpoints c join offline_b1_private.a2_checkpoint_rules r
        on r.event_id=c.event_id and r.checkpoint_id=c.id where c.event_id=ev.id),
    'roster_count',case when ev.roster_frozen_at is null then null
      else (select count(*) from public.event_roster r where r.event_id=ev.id) end,
    'active_assignment_count',counts.active_assignment_count,
    'prepared_assignment_count',counts.prepared_assignment_count,
    'capabilities',jsonb_build_object('can_edit',editable,'can_freeze',editable,
      'can_assign',active_org and ev.state in ('DRAFT','OPEN'),
      'can_open',active_org and ev.state='DRAFT' and ev.opened_at is null
        and offline_b1_private.entry_setup_ready(ev)));
end;
$$;
create function public.get_event_roster_obligations_v2(p_event_id uuid,p_limit integer default 100,
  p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' as $$
declare ev public.events%rowtype; answer jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.entry_manager_event(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,true);
  if ev.roster_frozen_at is null then raise exception 'Roster is not frozen' using errcode='55000'; end if;
  with page as (
    select r.student_id,r.student_name,r.program_code,r.year_level,r.frozen_at,a.category
    from public.event_roster r join offline_b1_private.a2_participants a on a.event_id=r.event_id and a.student_id=r.student_id where r.event_id=ev.id
    order by r.student_id collate "C" limit p_limit offset p_offset
  )
  select jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,
    'total',(select count(*) from public.event_roster r where r.event_id=ev.id),
    'items',(select coalesce(jsonb_agg(to_jsonb(p) order by p.student_id collate "C"),'[]'::jsonb)
      from page p)) into answer;
  return answer;
end;
$$;


-- One statement snapshot for resolution; no repeated VOLATILE identity reads.
-- Limits apply before participant×checkpoint expansion.
create function offline_b1_private.a2_candidate(ev public.events)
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
    where (select count(*) from member_rows)<=10000 and s.active and not exists(select 1 from officer_rows u where u.resolution<>'resolved' and (u.student_id=s.student_id or u.profile_student_id=s.student_id))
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
create function offline_b1_private.a2_token(candidate jsonb)
returns text language sql immutable strict set search_path='' as $$
  select encode(sha256(convert_to(candidate::text,'UTF8')),'hex');
$$;
create function offline_b1_private.a2_candidate_ready(candidate jsonb)
returns boolean language sql immutable set search_path='' as $$
  select jsonb_array_length(candidate->'participants') between 1 and 10000
    and jsonb_array_length(candidate->'checkpoints') between 1 and 64
    and not exists(select 1 from jsonb_array_elements(candidate->'officers') x where x->>'resolution'<>'resolved')
    and not exists(select 1 from jsonb_array_elements(candidate->'checkpoints') x
      where x->>'regular_required' is null or x->>'officer_required' is null
        or x->>'regular_rate_centavos' is null or x->>'officer_rate_centavos' is null);
$$;
create function public.preview_event_obligations_v2(p_event_id uuid,p_limit integer default 100,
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
    'unresolved_officer_count',(select count(*) from jsonb_array_elements(candidate->'officers') x where x->>'resolution'<>'resolved'),
    'can_freeze',offline_b1_private.a2_candidate_ready(candidate) and offline_b1_private.entry_checkpoints_valid(ev));
end;
$$;
-- A bounded separate page for resolution diagnostics; same token and snapshot.
create function public.get_event_unresolved_officers_v2(p_event_id uuid,p_expected_token text,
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
    from jsonb_array_elements(candidate->'officers') x where x->>'resolution'<>'resolved'
  ), page as (select * from scoped order by user_id limit p_limit offset p_offset)
  select (select count(*) from scoped),coalesce(jsonb_agg(to_jsonb(page) order by user_id),'[]'::jsonb)
    into n,items from page;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,
    'preview_token',token,'total',n,'items',items);
end;
$$;

create function offline_b1_private.a2_snapshot_complete(eid uuid)
returns boolean language sql stable set search_path='' as $$
  with roster as (select count(*) n from public.event_roster r where r.event_id=eid),
    checkpoints as (select count(*) n from public.event_checkpoints c where c.event_id=eid)
  select roster.n between 1 and 10000 and checkpoints.n between 1 and 64
    and roster.n=(select count(*) from offline_b1_private.a2_participants a where a.event_id=eid)
    and checkpoints.n=(select count(*) from offline_b1_private.a2_checkpoint_rules c where c.event_id=eid)
    and roster.n*checkpoints.n=(select count(*) from offline_b1_private.a2_obligations o where o.event_id=eid)
    and not exists(select 1 from offline_b1_private.a2_obligations o
      join offline_b1_private.a2_participants p on p.event_id=o.event_id and p.student_id=o.student_id
      join offline_b1_private.a2_checkpoint_rules c on c.event_id=o.event_id and c.checkpoint_id=o.checkpoint_id
      where o.event_id=eid and
        (o.required is distinct from case when p.category='officer' then c.officer_required else c.regular_required end
        or o.rate_centavos is distinct from case when p.category='officer' then c.officer_rate_centavos else c.regular_rate_centavos end))
  from roster,checkpoints;
$$;
create function public.freeze_event_obligations_v2(p_event_id uuid,p_expected_token text)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC' set lock_timeout='250ms' as $$
declare ev public.events%rowtype; candidate jsonb; frozen timestamptz; n bigint;
begin
  if current_setting('transaction_isolation')<>'read committed' then raise exception 'Unsupported transaction isolation' using errcode='55000'; end if;
  ev:=offline_b1_private.entry_manager_event(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,true);
  perform offline_b1_private.entry_require_editable(ev);
  candidate:=offline_b1_private.a2_candidate(ev);
  if offline_b1_private.a2_token(candidate) is distinct from p_expected_token then
    raise exception 'Stale obligation preview' using errcode='55000';
  end if;
  if not offline_b1_private.a2_candidate_ready(candidate) or not offline_b1_private.entry_checkpoints_valid(ev) then
    raise exception 'Obligation freeze requires resolved officers, nonempty roster and valid checkpoint rules' using errcode='22023';
  end if;
  frozen:=clock_timestamp();
  insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
    select ev.id,x.student_id,x.student_name,x.program_code,x.year_level,frozen
    from jsonb_to_recordset(candidate->'participants') x(student_id text,student_name text,program_code text,year_level smallint);
  get diagnostics n=row_count;
  insert into offline_b1_private.a2_participants(event_id,student_id,category)
    select ev.id,x.student_id,x.category from jsonb_to_recordset(candidate->'participants') x(student_id text,category text);
  insert into offline_b1_private.a2_obligations(event_id,student_id,checkpoint_id,required,rate_centavos)
    select ev.id,x.student_id,c.checkpoint_id,
      case when x.category='officer' then c.officer_required else c.regular_required end,
      case when x.category='officer' then c.officer_rate_centavos else c.regular_rate_centavos end
    from jsonb_to_recordset(candidate->'participants') x(student_id text,category text)
    cross join jsonb_to_recordset(candidate->'checkpoints') c(checkpoint_id uuid,regular_required boolean,
      regular_rate_centavos integer,officer_required boolean,officer_rate_centavos integer);
  if not offline_b1_private.a2_snapshot_complete(ev.id) then raise exception 'Incomplete obligation snapshot' using errcode='55000'; end if;
  update public.events set roster_frozen_at=frozen,
    target_year_levels=offline_b1_private.a2_years(candidate->'audience',candidate->'population') where id=ev.id;
  return jsonb_build_object('policy_version',2,'obligation_version',2,'event_id',ev.id,
    'roster_frozen_at',frozen,'roster_count',n);
end;
$$;


-- Canonical record extensions are inert for old rows and default legacy inserts.
alter table public.attendance_records
  add column obligation_version smallint not null default 1,
  add column assessed_centavos bigint,
  drop constraint attendance_records_required_checkpoint_count_check,
  drop constraint attendance_record_coverage;
alter table public.attendance_records add constraint attendance_record_coverage check (
  (obligation_version=1 and assessed_centavos is null and required_checkpoint_count>0
    and accepted_checkpoint_count between 0 and required_checkpoint_count
    and status=case when accepted_checkpoint_count=required_checkpoint_count then 'PRESENT'
      when accepted_checkpoint_count=0 then 'ABSENT' else 'INCOMPLETE' end)
  or (obligation_version=2 and assessed_centavos is not null and assessed_centavos between 0 and 64000000
    and required_checkpoint_count between 0 and 64 and accepted_checkpoint_count between 0 and required_checkpoint_count
    and status=case when required_checkpoint_count=0 then 'NOT_REQUIRED'
      when accepted_checkpoint_count=required_checkpoint_count then 'PRESENT'
      when accepted_checkpoint_count=0 then 'ABSENT' else 'INCOMPLETE' end
    and (accepted_checkpoint_count<>required_checkpoint_count or assessed_centavos=0))
);
-- All winners remain evidence; only required obligations contribute to coverage.
create view offline_b1_private.a2_result_counts with (security_invoker=true) as
select o.event_id,o.student_id,count(*) filter(where o.required)::integer as required_count,
  count(w.capture_id) filter(where o.required)::integer as accepted_count,
  coalesce(sum(o.rate_centavos) filter(where o.required and w.capture_id is null),0)::bigint as assessed_centavos
from offline_b1_private.a2_obligations o
left join offline_b1_private.winners_v2 w on w.event_id=o.event_id and w.student_id=o.student_id and w.checkpoint_id=o.checkpoint_id
group by o.event_id,o.student_id;
create or replace function offline_b1_private.entry_setup_ready(ev public.events)
returns boolean language sql stable set search_path='' as $$
  select isfinite(ev.starts_at) and isfinite(ev.ends_at) and ev.starts_at<ev.ends_at
    and ev.roster_frozen_at is not null and isfinite(ev.roster_frozen_at)
    and exists (select 1 from public.event_roster r where r.event_id=ev.id)
    and offline_b1_private.entry_checkpoints_valid(ev)
    and (not offline_b1_private.is_a2(ev.id) or offline_b1_private.a2_snapshot_complete(ev.id));
$$;
create or replace function public.prepare_offline_capture_v2(
  p_event_id uuid,p_assignment_id uuid,p_request_id uuid
)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare
  ev public.events%rowtype;
  prep offline_b1_private.preparations%rowtype;
  a public.event_staff%rowtype;
  actor uuid:=auth.uid();
  issued timestamptz;
  scope_context jsonb;
  replay boolean:=false;
begin
  if p_event_id is null or p_assignment_id is null or p_request_id is null then
    raise exception 'Event, assignment and request identifiers required' using errcode='22023';
  end if;
  select * into ev from public.events e where e.id=p_event_id for update;
  if not found then raise exception 'Preparation not permitted' using errcode='42501'; end if;
  perform public.lock_offline_staff(ev.id,ev.organization_id,p_assignment_id);
  if ev.policy_version<>2 then raise exception 'Successor policy required' using errcode='55000'; end if;
  select * into prep from offline_b1_private.preparations p where p.request_id=p_request_id;
  if found then
    replay:=true;
  else
    if ev.state not in ('DRAFT','OPEN') then
      raise exception 'New preparation requires frozen DRAFT or OPEN' using errcode='55000';
    end if;
    if (offline_b1_private.is_a2(ev.id) and not offline_b1_private.a2_snapshot_complete(ev.id))
       or ev.roster_frozen_at is null or not isfinite(ev.roster_frozen_at)
       or not exists (select 1 from public.event_roster r where r.event_id=ev.id)
       or not exists (select 1 from public.event_checkpoints c where c.event_id=ev.id)
       or exists (select 1 from public.event_checkpoints c where c.event_id=ev.id
          and (not isfinite(c.opens_at) or not isfinite(c.closes_at)
            or c.opens_at<ev.starts_at or c.closes_at>ev.ends_at)) then
      raise exception 'Preparation requires frozen nonempty roster and finite checkpoints' using errcode='22023';
    end if;
    if exists (select 1 from offline_b1_private.preparations p where p.assignment_id=p_assignment_id) then
      raise exception 'An outstanding preparation already exists' using errcode='55000';
    end if;
    select * into a from public.event_staff x where x.id=p_assignment_id;
    issued:=clock_timestamp();
    if not isfinite(a.assigned_at) or a.assigned_at>issued or ev.roster_frozen_at>issued then
      raise exception 'Invalid preparation provenance' using errcode='22023';
    end if;
    scope_context:=jsonb_build_object('policy_version',2,'organization_id',ev.organization_id,
      'event_title',ev.title,'event_starts_at',ev.starts_at,'event_ends_at',ev.ends_at,
      'prepared_event_state',ev.state,'roster_frozen_at',ev.roster_frozen_at,
      'assignment_assigned_at',a.assigned_at,
      'checkpoints',(select jsonb_agg(jsonb_build_object('id',c.id,'label',c.label,
        'direction',c.direction,'opens_at',c.opens_at,'closes_at',c.closes_at)
        order by c.sort_order,c.id) from public.event_checkpoints c where c.event_id=ev.id));
    insert into offline_b1_private.preparations(request_id,event_id,assignment_id,staff_user_id,issued_at,context)
      values(p_request_id,ev.id,p_assignment_id,actor,issued,scope_context)
      on conflict(request_id) do nothing returning * into prep;
    if not found then
      select * into prep from offline_b1_private.preparations p where p.request_id=p_request_id;
      if not found then raise exception 'Preparation receipt unavailable' using errcode='40001'; end if;
      replay:=true;
    end if;
  end if;
  if prep.staff_user_id is distinct from actor then
    raise exception 'Preparation not permitted' using errcode='42501';
  end if;
  if prep.event_id is distinct from ev.id or prep.assignment_id is distinct from p_assignment_id then
    raise exception 'Preparation request identifier conflicts' using errcode='23505';
  end if;
  return prep.context || jsonb_build_object('preparation_id',prep.id,'request_id',prep.request_id,
    'event_id',prep.event_id,'assignment_id',prep.assignment_id,'staff_user_id',prep.staff_user_id,
    'issued_at',prep.issued_at,'replayed',replay);
end;
$$;
create or replace function offline_b1_private.guard_event()
returns trigger language plpgsql security invoker set search_path=''
as $$
declare c record; f record;
begin
  if tg_op='UPDATE' then
    if new.policy_version is distinct from old.policy_version then
      raise exception 'Event policy version is immutable' using errcode='42501';
    end if;
  end if;
  if new.policy_version=1 then return new; end if;
  if current_user <> 'postgres' then
    raise exception 'Successor events are restricted to isolated fixtures' using errcode='42501';
  end if;
  if tg_op='INSERT' then
    if new.state <> 'DRAFT' then
      raise exception 'Successor fixture must begin as DRAFT' using errcode='55000';
    end if;
    return new;
  end if;
  if offline_b1_private.is_a2(new.id) then
    if old.roster_frozen_at is not null and
      (new.roster_frozen_at is distinct from old.roster_frozen_at
       or new.organization_id is distinct from old.organization_id
       or new.title is distinct from old.title or new.starts_at is distinct from old.starts_at
       or new.ends_at is distinct from old.ends_at or new.target_year_levels is distinct from old.target_year_levels) then
      raise exception 'Frozen obligation setup immutable' using errcode='42501';
    end if;
    if (new.roster_frozen_at is not null and old.roster_frozen_at is null
      or new.state is distinct from old.state and new.state in ('OPEN','FINALIZED'))
      and (new.roster_frozen_at is null or not offline_b1_private.a2_snapshot_complete(new.id)
        or not offline_b1_private.entry_checkpoints_valid(new)) then
      raise exception 'Complete obligation snapshot required' using errcode='55000';
    end if;
  end if;
  if old.opened_at is not null and new.opened_at is distinct from old.opened_at then
    raise exception 'Successor opening time is immutable' using errcode='42501';
  end if;
  if new.state is distinct from old.state and not (
    (old.state='DRAFT' and new.state='OPEN') or
    (old.state='OPEN' and new.state='SYNCING') or
    (old.state='SYNCING' and new.state='FINALIZED')
  ) then
    raise exception 'Successor transition is unavailable' using errcode='55000';
  end if;
  if old.state='FINALIZED' and new is distinct from old then
    raise exception 'Finalized successor event is immutable' using errcode='42501';
  end if;
  if new.state in ('SYNCING','FINALIZED') then
    select * into c from offline_b1_private.closures where event_id=new.id;
    if not found then
      raise exception 'Successor closure requires immutable closure receipt' using errcode='55000';
    end if;
    if new.closed_at is distinct from c.closed_at or new.closed_by is distinct from c.closed_by then
      raise exception 'Successor closure requires immutable closure receipt' using errcode='55000';
    end if;
    if old.state='OPEN' and new.sync_deadline is distinct from c.initial_deadline then
      raise exception 'Successor closure requires initial deadline' using errcode='55000';
    end if;
    if old.state='SYNCING' and new.sync_deadline is distinct from old.sync_deadline
      and not exists (select 1 from offline_b1_private.deadline_extensions x
        where x.event_id=new.id and x.previous_deadline=old.sync_deadline
          and x.new_deadline=new.sync_deadline) then
      raise exception 'Successor deadline requires immutable extension receipt' using errcode='55000';
    end if;
  end if;
  if new.state='FINALIZED' and old.state<>'FINALIZED' then
    select * into f from offline_b1_private.finalizations_v2 x where x.event_id=new.id;
    if not found or new.finalized_at is distinct from f.finalized_at
      or new.finalized_by is distinct from f.finalized_by or auth.uid() is distinct from f.finalized_by
      or new.sync_deadline is distinct from old.sync_deadline
      or not offline_b1_private.ready_v2(new.id)
      or f.winner_count<>(select count(*) from public.attendance_scans s where s.event_id=new.id and s.source='offline_v2')
      or f.record_count<>(select count(*) from public.attendance_records a where a.event_id=new.id)
      or (offline_b1_private.is_a2(new.id) and (
        f.record_count<>(select count(*) from public.event_roster r where r.event_id=new.id)
        or f.winner_count<>(select count(*) from offline_b1_private.winners_v2 w where w.event_id=new.id)
        or exists(select 1 from public.attendance_records a where a.event_id=new.id and a.obligation_version<>2)
      )) then
      raise exception 'Successor finalization requires complete materialization' using errcode='55000';
    end if;
  end if;
  return new;
end;
$$;
create or replace function offline_b1_private.guard_record_v2()
returns trigger language plpgsql security definer set search_path=''
as $$
declare a2 boolean; counts record; canonical_count bigint;
begin
  a2:=offline_b1_private.is_a2(new.event_id);
  if new.obligation_version is distinct from (case when a2 then 2 else 1 end) then
    raise exception 'Obligation record version mismatch' using errcode='55000';
  end if;
  if a2 then
    if not exists(select 1 from offline_b1_private.finalizations_v2 f join public.events e on e.id=f.event_id
      where f.event_id=new.event_id and e.policy_version=2 and e.state='SYNCING' and f.finalized_by=auth.uid()) then
      raise exception 'Obligation finalization receipt required' using errcode='55000';
    end if;
    select * into counts from offline_b1_private.a2_result_counts c
      where c.event_id=new.event_id and c.student_id=new.student_id;
    if not found then raise exception 'Obligation participant required' using errcode='55000'; end if;
    select count(*) into canonical_count from public.attendance_scans s
      join offline_b1_private.a2_obligations o on o.event_id=s.event_id and o.student_id=s.student_id and o.checkpoint_id=s.checkpoint_id
      where s.event_id=new.event_id and s.student_id=new.student_id and s.source='offline_v2' and o.required;
    if new.required_checkpoint_count<>counts.required_count or new.accepted_checkpoint_count<>counts.accepted_count
      or new.accepted_checkpoint_count<>canonical_count or new.assessed_centavos is distinct from counts.assessed_centavos then
      raise exception 'Obligation assessment mismatch' using errcode='55000';
    end if;
    return new;
  end if;
  if exists(select 1 from public.events e where e.id=new.event_id and e.policy_version=2) then
    if not exists(select 1 from offline_b1_private.finalizations_v2 f
      join public.events e on e.id=f.event_id where f.event_id=new.event_id
      and e.state='SYNCING' and f.finalized_by=auth.uid())
      or new.required_checkpoint_count<>(select count(*) from public.event_checkpoints c where c.event_id=new.event_id)
      or new.accepted_checkpoint_count<>(select count(*) from offline_b1_private.winners_v2 w
        where w.event_id=new.event_id and w.student_id=new.student_id)
      or new.accepted_checkpoint_count<>(select count(*) from public.attendance_scans s
        where s.event_id=new.event_id and s.student_id=new.student_id and s.source='offline_v2') then
      raise exception 'Legacy evidence unavailable for successor events' using errcode='55000';
    end if;
  end if;
  return new;
end;
$$;
create function offline_b1_private.finalize_with_obligations(p_event_id uuid,p_a2 boolean)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; f offline_b1_private.finalizations_v2%rowtype;
  n bigint; w bigint; actual bigint; cp_count integer; replay boolean:=false;
begin
  ev:=offline_b1_private.lock_manager_v2(p_event_id,true);
  perform offline_b1_private.a2_require_version(ev.id,p_a2);
  select * into f from offline_b1_private.finalizations_v2 x where x.event_id=ev.id;
  if found then
    if ev.state<>'FINALIZED' then raise exception 'Incomplete successor finalization' using errcode='55000'; end if;
    replay:=true;
  else
    if ev.state<>'SYNCING' or ev.closed_at is null or ev.roster_frozen_at is null
      or not offline_b1_private.ready_v2(ev.id)
      or not exists(select 1 from offline_b1_private.confirmations_v2 c where c.event_id=ev.id) then
      raise exception 'Successor finalization requires sealed confirmed reconciliation' using errcode='55000';
    end if;
    select count(*) into n from public.event_roster r where r.event_id=ev.id;
    select count(*)::integer into cp_count from public.event_checkpoints c where c.event_id=ev.id;
    select count(*) into w from offline_b1_private.winners_v2 c where c.event_id=ev.id;
    if n=0 or cp_count=0 then raise exception 'Frozen roster and checkpoints required' using errcode='22023'; end if;
    if p_a2 and not offline_b1_private.a2_snapshot_complete(ev.id) then
      raise exception 'Incomplete obligation snapshot' using errcode='55000'; end if;
    insert into offline_b1_private.finalizations_v2 values(ev.id,clock_timestamp(),auth.uid(),w,n) returning * into f;
    insert into public.attendance_scans(scan_id,event_id,checkpoint_id,student_id,submitted_by,received_at,
      outcome,source,successor_capture_id)
      select gen_random_uuid(),win.event_id,win.checkpoint_id,win.student_id,p.staff_user_id,win.received_at,
        'accepted','offline_v2',win.capture_id
      from offline_b1_private.winners_v2 win join offline_b1_private.preparations p on p.id=win.preparation_id
      where win.event_id=ev.id;
    get diagnostics actual=row_count;
    if actual<>w then raise exception 'Winner materialization count mismatch' using errcode='55000'; end if;
    if p_a2 then
      insert into public.attendance_records(event_id,student_id,status,required_checkpoint_count,accepted_checkpoint_count,obligation_version,assessed_centavos)
        select c.event_id,c.student_id,case when c.required_count=0 then 'NOT_REQUIRED'
          when c.accepted_count=c.required_count then 'PRESENT' when c.accepted_count=0 then 'ABSENT' else 'INCOMPLETE' end,
          c.required_count,c.accepted_count,2,c.assessed_centavos
        from offline_b1_private.a2_result_counts c where c.event_id=ev.id;
    else
    insert into public.attendance_records(event_id,student_id,status,required_checkpoint_count,accepted_checkpoint_count)
      select ev.id,r.student_id,case when coalesce(s.n,0)=cp_count then 'PRESENT'
        when coalesce(s.n,0)=0 then 'ABSENT' else 'INCOMPLETE' end,
        cp_count,coalesce(s.n,0)::integer
      from public.event_roster r
      left join (select a.student_id,count(*) n from public.attendance_scans a
        where a.event_id=ev.id and a.source='offline_v2' group by a.student_id) s on s.student_id=r.student_id
      where r.event_id=ev.id;
    end if;
    get diagnostics actual=row_count;
    if actual<>n then raise exception 'Finalized result count mismatch' using errcode='55000'; end if;
    update public.events e set state='FINALIZED',finalized_at=f.finalized_at,finalized_by=f.finalized_by where e.id=ev.id;
  end if;
  return to_jsonb(f)||jsonb_build_object('policy_version',2,'event_state','FINALIZED','replayed',replay);
end;
$$;

create or replace function public.finalize_event_v2(p_event_id uuid)
returns jsonb language sql security definer set search_path='' set timezone='UTC' as $$
  select offline_b1_private.finalize_with_obligations(p_event_id,false);
$$;
create function public.finalize_event_obligations_v2(p_event_id uuid)
returns jsonb language sql security definer set search_path='' set timezone='UTC' as $$
  select offline_b1_private.finalize_with_obligations(p_event_id,true)||jsonb_build_object('obligation_version',2);
$$;
create or replace function public.get_event_checkpoint_coverage_v2(p_event_id uuid,p_limit integer default 200,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; result jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.lock_manager_v2(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,false);
  if ev.roster_frozen_at is null then raise exception 'Frozen roster required' using errcode='55000'; end if;
  with page as materialized (
    select r.student_id,c.id,c.label,c.direction,c.sort_order from public.event_roster r
      join public.event_checkpoints c on c.event_id=r.event_id where r.event_id=ev.id
      order by r.student_id collate "C",c.sort_order,c.id limit p_limit offset p_offset
  )
  select coalesce(jsonb_agg(jsonb_build_object('student_id',q.student_id,'checkpoint_id',q.id,
    'checkpoint_label',q.label,'checkpoint_direction',q.direction,'checkpoint_sort_order',q.sort_order,
    'provisional_capture_id',w.capture_id,'validated_capture_at',w.normalized_at,'received_at',w.received_at,
    'final_receipt_id',s.scan_id,'finalized',ev.state='FINALIZED')
    order by q.student_id collate "C",q.sort_order,q.id),'[]'::jsonb) into result
  from page q left join lateral (
    select c.capture_id,c.normalized_at,c.received_at from offline_b1_private.resolved_v2 c
    where c.event_id=ev.id and c.student_id=q.student_id and c.checkpoint_id=q.id and c.disposition='eligible'
    order by c.normalized_at,c.received_at,c.capture_id limit 1
  ) w on true left join public.attendance_scans s on s.successor_capture_id=w.capture_id;
  return result;
end;
$$;
create function public.get_event_checkpoint_coverage_obligations_v2(p_event_id uuid,p_limit integer default 200,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; result jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.lock_manager_v2(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,true);
  if ev.roster_frozen_at is null then raise exception 'Frozen roster required' using errcode='55000'; end if;
  with page as materialized (
    select r.student_id,c.id,c.label,c.direction,c.sort_order,p.category,r.required,r.rate_centavos
      from offline_b1_private.a2_obligations r join offline_b1_private.a2_participants p on p.event_id=r.event_id and p.student_id=r.student_id
      join public.event_checkpoints c on c.event_id=r.event_id and c.id=r.checkpoint_id where r.event_id=ev.id
      order by r.student_id collate "C",c.sort_order,c.id limit p_limit offset p_offset
  )
  select coalesce(jsonb_agg(jsonb_build_object('student_id',q.student_id,'checkpoint_id',q.id,
    'checkpoint_label',q.label,'checkpoint_direction',q.direction,'checkpoint_sort_order',q.sort_order,
    'provisional_capture_id',w.capture_id,'validated_capture_at',w.normalized_at,'received_at',w.received_at,
    'final_receipt_id',s.scan_id,'finalized',ev.state='FINALIZED',
    'obligation_version',2,'category',q.category,'required',q.required,'rate_centavos',q.rate_centavos,
    'missed_centavos',case when ev.state<>'FINALIZED' then null when q.required and s.scan_id is null then q.rate_centavos else 0 end)
    order by q.student_id collate "C",q.sort_order,q.id),'[]'::jsonb) into result
  from page q left join lateral (
    select c.capture_id,c.normalized_at,c.received_at from offline_b1_private.resolved_v2 c
    where c.event_id=ev.id and c.student_id=q.student_id and c.checkpoint_id=q.id and c.disposition='eligible'
    order by c.normalized_at,c.received_at,c.capture_id limit 1
  ) w on true left join public.attendance_scans s on s.successor_capture_id=w.capture_id;
  return result;
end;
$$;
create or replace function public.get_event_finalized_results_v2(p_event_id uuid,p_limit integer default 200,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; result jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.lock_manager_v2(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,false);
  if ev.state<>'FINALIZED' then raise exception 'Successor event is not finalized' using errcode='55000'; end if;
  select coalesce(jsonb_agg(to_jsonb(q) order by q.student_id collate "C"),'[]'::jsonb) into result
    from (select r.event_id,r.student_id,r.status,r.required_checkpoint_count,r.accepted_checkpoint_count from public.attendance_records r where r.event_id=ev.id
      order by r.student_id collate "C" limit p_limit offset p_offset) q;
  return result;
end;
$$;
create function public.get_event_finalized_results_obligations_v2(p_event_id uuid,p_limit integer default 200,p_offset integer default 0)
returns jsonb language plpgsql security definer set search_path='' set timezone='UTC'
as $$
declare ev public.events%rowtype; result jsonb;
begin
  perform offline_b1_private.check_page_v2(p_limit,p_offset);
  ev:=offline_b1_private.lock_manager_v2(p_event_id,false);
  perform offline_b1_private.a2_require_version(ev.id,true);
  if ev.state<>'FINALIZED' then raise exception 'Successor event is not finalized' using errcode='55000'; end if;
  select coalesce(jsonb_agg(to_jsonb(q) order by q.student_id collate "C"),'[]'::jsonb) into result
    from (select r.*,p.category from public.attendance_records r join offline_b1_private.a2_participants p on p.event_id=r.event_id and p.student_id=r.student_id where r.event_id=ev.id
      order by r.student_id collate "C" limit p_limit offset p_offset) q;
  return result;
end;
$$;

revoke all on all tables in schema offline_b1_private from public,anon,authenticated,service_role;
revoke all on all functions in schema offline_b1_private from public,anon,authenticated,service_role;
revoke all on public.attendance_records from public,anon,authenticated,service_role;
revoke all on function
  public.get_organization_population_v2(uuid),public.set_organization_population_v2(uuid,jsonb),
  public.create_event_obligations_v2(uuid,uuid,text,timestamptz,timestamptz,jsonb),
  public.update_draft_event_obligations_v2(uuid,text,timestamptz,timestamptz,jsonb),
  public.save_event_checkpoint_obligations_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer,boolean,integer,boolean,integer),
  public.preview_event_obligations_v2(uuid,integer,integer,text),
  public.get_event_unresolved_officers_v2(uuid,text,integer,integer),
  public.freeze_event_obligations_v2(uuid,text),public.list_managed_events_obligations_v2(uuid,integer,integer),
  public.get_managed_event_obligations_v2(uuid),public.get_event_roster_obligations_v2(uuid,integer,integer),
  public.finalize_event_obligations_v2(uuid),public.get_event_checkpoint_coverage_obligations_v2(uuid,integer,integer),
  public.get_event_finalized_results_obligations_v2(uuid,integer,integer)
from public,anon,authenticated,service_role;
grant execute on function
  public.get_organization_population_v2(uuid),public.set_organization_population_v2(uuid,jsonb),
  public.create_event_obligations_v2(uuid,uuid,text,timestamptz,timestamptz,jsonb),
  public.update_draft_event_obligations_v2(uuid,text,timestamptz,timestamptz,jsonb),
  public.save_event_checkpoint_obligations_v2(uuid,uuid,text,text,text,timestamptz,timestamptz,integer,boolean,integer,boolean,integer),
  public.preview_event_obligations_v2(uuid,integer,integer,text),
  public.get_event_unresolved_officers_v2(uuid,text,integer,integer),
  public.freeze_event_obligations_v2(uuid,text),public.list_managed_events_obligations_v2(uuid,integer,integer),
  public.get_managed_event_obligations_v2(uuid),public.get_event_roster_obligations_v2(uuid,integer,integer),
  public.finalize_event_obligations_v2(uuid),public.get_event_checkpoint_coverage_obligations_v2(uuid,integer,integer),
  public.get_event_finalized_results_obligations_v2(uuid,integer,integer)
to authenticated;
commit;
