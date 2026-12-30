-- Track A (M3): Atomic Entry-B and A2 admission for Platform Admin-created organizations.
-- Preserves existing private admission registries, RLS/REVOKE isolation, Entry-B/A2
-- enforcement, population prerequisites, and direct privileged SQL test fixtures.
begin;

create table offline_b1_private.organization_admission_receipts (
  organization_id uuid primary key references public.organizations(id) on delete restrict,
  admitted_by uuid not null references auth.users(id) on delete restrict,
  admitted_at timestamptz not null default clock_timestamp() check (isfinite(admitted_at))
);

alter table offline_b1_private.organization_admission_receipts enable row level security;

revoke all on offline_b1_private.organization_admission_receipts
  from public, anon, authenticated, service_role;

create trigger organization_admission_receipt_immutable
  before update or delete on offline_b1_private.organization_admission_receipts
  for each row execute function public.prevent_offline_evidence_mutation();

create function offline_b1_private.admit_admin_created_organization()
returns trigger
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_actor uuid := auth.uid();
  v_admitted_at timestamptz := clock_timestamp();
begin
  if not new.active then
    return new;
  end if;

  if v_actor is null or not public.is_platform_admin() then
    raise exception 'Organization admission not permitted' using errcode = '42501';
  end if;

  insert into offline_b1_private.entry_enabled_organizations(organization_id, enabled_at)
  values (new.id, v_admitted_at)
  on conflict (organization_id) do nothing;

  insert into offline_b1_private.a2_enabled_organizations(organization_id)
  values (new.id)
  on conflict (organization_id) do nothing;

  insert into offline_b1_private.organization_admission_receipts(
    organization_id,
    admitted_by,
    admitted_at
  )
  values (new.id, v_actor, v_admitted_at)
  on conflict (organization_id) do nothing;

  return new;
end;
$$;

revoke all on function offline_b1_private.admit_admin_created_organization()
  from public, anon, authenticated, service_role;

create trigger admit_admin_created_organization
  after insert on public.organizations
  for each row
  when (current_user = 'authenticated' and new.active)
  execute function offline_b1_private.admit_admin_created_organization();

comment on table offline_b1_private.organization_admission_receipts
  is 'Append-only server-generated attribution receipts for organizations automatically admitted to Entry-B and A2 upon authenticated Platform Admin creation.';

comment on function offline_b1_private.admit_admin_created_organization()
  is 'Atomically admits an active organization created by an authenticated Platform Admin into offline_b1_private.entry_enabled_organizations and offline_b1_private.a2_enabled_organizations with immutable actor attribution.';

commit;
