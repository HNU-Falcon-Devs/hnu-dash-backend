# Institutional roster and population summary reads

Mission: DASH-BACKEND-INSTITUTIONAL-ROSTER-READ-001. These additive, read-only public RPCs expose the single administrator-managed `public.students` roster and `offline_b1_private.a2_population` aggregates for Web administration and structured program/year selection. No direct table grants, RLS changes, population mutation changes, or duplicate student tables are introduced.

## Shared authorization, snapshot, and failure semantics

- Both RPCs are `STABLE SECURITY DEFINER` with `SET search_path = ''` and `EXECUTE` granted only to `authenticated` (revoked from `public`, `anon`, and `service_role`).
- Each call enforces `READ COMMITTED` isolation via `offline_b1_private.a42_read_committed()` (`55000` otherwise) and executes in a single statement snapshot so totals and paginated items are mutually consistent.
- Live authority is checked for each statement via `public.is_platform_admin()` and `public.can_manage_org(uuid)` (both backed by `public.hnu_verified_user()`, including verified `@hnu.edu.ph` email confirmation, non-anonymous account check, and closed-alpha admission). A committed role or admission revocation denies subsequent statements without requiring a new JWT. An in-flight read may complete using its original authorization and data snapshot. An Auth ban flag alone does not revoke otherwise valid database authority.
- Direct `SELECT` on `public.students` and `offline_b1_private.a2_population` remains revoked for `anon` and `authenticated`.
- Error codes:
  - `42501`: unauthorized caller, revoked authority, cross-organization scope, inactive organization for a Head, or unknown organization UUID.
  - `22023`: invalid pagination bounds (`p_limit` not in `1..200`, `p_offset < 0`, or null), invalid `p_program_code`, invalid `p_year_level`, or oversized `p_search`.
  - `55000`: unsupported transaction isolation level.
- Never interpret an error as an empty roster or zero population. Discard cached responses on actor or scope changes and refresh from offset `0` after roster imports or population edits.

## R1 — Institutional roster browsing

```sql
public.list_institutional_students_v1(
  p_search text default null,
  p_program_code text default null,
  p_year_level integer default null,
  p_active boolean default null,
  p_limit integer default 100,
  p_offset integer default 0
) returns jsonb
```

**Authorization:** Verified platform Admin only (`public.is_platform_admin()`). Active organization Heads, Staff, ordinary students, unverified accounts, and anonymous callers are denied (`42501`).

**Parameters:**

| Parameter | Type | Default | Validation & behavior |
| --- | --- | --- | --- |
| `p_search` | `text` | `null` | Optional. Trimmed (`E' \t\r\n'`); empty or whitespace-only is treated as `null`. Raw byte length `<= 1024`, trimmed character length `<= 160` (`22023` if exceeded). Literal, case-insensitive substring match against `student_id` or `full_name` (`%`, `_`, `\` are matched literally, never as SQL wildcards). |
| `p_program_code` | `text` | `null` | Optional exact filter. When non-null, must match `^[A-Z0-9-]{2,32}$` (`22023` otherwise). |
| `p_year_level` | `integer` | `null` | Optional exact filter. When non-null, must be in `1..6` (`22023` otherwise). |
| `p_active` | `boolean` | `null` | Optional exact filter. `null` includes both active and inactive students; `true` active only; `false` inactive only. |
| `p_limit` | `integer` | `100` | Required non-null, `1..200` (`22023` otherwise). |
| `p_offset` | `integer` | `0` | Required non-null, `>= 0` (`22023` otherwise). |

All supplied filters are conjunctive (`AND`). Ordering is deterministic by `student_id COLLATE "C"` ascending.

**Response shape:**

```json
{
  "total": 42,
  "items": [
    {
      "student_id": "2024-0001",
      "full_name": "Alice Reyes",
      "program_code": "BSCS",
      "year_level": 1,
      "active": true,
      "has_institutional_email": true
    }
  ]
}
```

- `total`: total matching students across all pages from the same snapshot.
- `items`: bounded page of matching students (`[]` when `p_offset >= total` or zero matches).
- **Excluded fields:** raw `institutional_email`, `auth.users` identifiers, `public.profiles` data, and `updated_at` are never returned.

## R2 — Population summaries

```sql
public.get_student_population_summary_v1(
  p_organization_id uuid default null,
  p_limit integer default 100,
  p_offset integer default 0
) returns jsonb
```

**Authorization:**

| Scope | Verified platform Admin | Active Head (own active org) | Head (foreign/inactive org), Staff, student, unverified, anon |
| --- | --- | --- | --- |
| Institutional (`p_organization_id is null`) | Allowed | Denied (`42501`) | Denied (`42501`) |
| Organization (`p_organization_id` UUID) | Allowed for any existing organization | Allowed | Denied (`42501`) |

Unknown organization UUIDs return `42501` for all callers.

**Parameters:**

| Parameter | Type | Default | Validation & behavior |
| --- | --- | --- | --- |
| `p_organization_id` | `uuid` | `null` | `null` selects institutional scope; non-null selects that organization's configured A2 population scope. |
| `p_limit` | `integer` | `100` | Required non-null, `1..200` (`22023` otherwise). |
| `p_offset` | `integer` | `0` | Required non-null, `>= 0` (`22023` otherwise). |

**Scope semantics:**

- **Institutional scope (`p_organization_id is null`):** Exposes all `(program_code, year_level)` pairs that currently have at least one active student (`public.students.active = true`). Pairs with only inactive students are omitted.
- **Organization scope (`p_organization_id` non-null):** Preserves all configured pairs from `offline_b1_private.a2_population` for that organization, including configured pairs with `0` active students. An organization with no configured pairs returns `active_student_count: 0`, `total_pairs: 0`, `pairs: []`.
- Ordering is deterministic by `program_code COLLATE "C"` ascending, then `year_level` ascending (matching `offline_b1_private.a2_population_json`).
- **Important:** `active_student_count` reflects active institutional roster population only. It does **not** represent event eligibility, officer resolution, attendance obligations, or frozen `event_roster` membership. Organization populations are configured by Platform Admin or the respective Organization Head via `set_organization_population_v2`.

**Response shape:**

```json
{
  "organization_id": null,
  "active_student_count": 120,
  "total_pairs": 8,
  "pairs": [
    {
      "program_code": "BSCS",
      "year_level": 1,
      "active_student_count": 30
    }
  ]
}
```

- `organization_id`: `null` for institutional scope, or the requested organization UUID string.
- `active_student_count`: total active students across all pairs in the requested scope (not limited to the current page).
- `total_pairs`: total program/year pairs in the requested scope across all pages.
- `pairs`: bounded page of `{ program_code, year_level, active_student_count }` objects (`[]` when `p_offset >= total_pairs` or empty).

## Performance assessment

Measured on local PostgreSQL 17 with 15,000 synthetic students across 25 programs and 6 year levels (`EXPLAIN (ANALYZE, BUFFERS)`):

- R1 unfiltered page (`limit 100`): 17.7 ms (top-N heapsort, 38 kB memory).
- R1 filtered (`program_code`, `year_level`, `active`): 1.4 ms.
- R1 literal search: 9.9 ms.
- R2 institutional summary (135 active pairs): 2.9 ms.
- R2 organization summary (48 configured pairs): 2.8 ms.

No new indexes are justified at current institutional scale; `public.students` retains its existing primary key and unique partial email index.
