# Stage 2 Operational Contracts (`WP-R1-01`)

Additive, narrowly scoped Backend contracts supporting Admin organization/roster management and officer-facing student-centric clearance/settlement workflows without weakening RLS, A4.2/A4.3/A4.4 authority separation, or existing write RPCs.

Migration: `supabase/migrations/20261225123000_stage2_operational_contracts.sql`

## 1. `public.list_organization_members_admin_v1`

```sql
public.list_organization_members_admin_v1(
  p_organization_id uuid,
  p_limit integer default 100,
  p_offset integer default 0
) returns jsonb
```

- **Authorization:** Verified `@hnu.edu.ph` Platform Admin (for any existing organization) or active Head (`leader`) of an active organization (`public.can_manage_org(p_organization_id)`). Denies Staff, students, foreign Heads, unverified/unadmitted users, and unknown organization IDs with `42501`.
- **Bounds:** `p_limit` in `1..100`, `p_offset >= 0` (`22023`). No search or email-prefix parameter (prevents general account directory enumeration).
- **Response:**
  ```json
  {
    "organization_id": "<uuid>",
    "total": 2,
    "items": [
      {
        "user_id": "<uuid>",
        "role": "leader",
        "active": true,
        "revision": "1",
        "display_name": "Juan Dela Cruz",
        "masked_email": "ju•••@hnu.edu.ph",
        "account_state": "verified"
      }
    ]
  }
  ```
- **PII & Integrity:** `display_name` comes exclusively from `public.students.full_name` via verified `a42_identity` (never OAuth `raw_user_meta_data`). Raw institutional email is never returned. `masked_email` is returned only for accounts with a confirmed email; it is `null` for unconfirmed accounts and for malformed or non-institutional addresses. The mask uses U+2022 bullets, which the canonical email validator rejects, so a masked value can never be a valid email. Includes inactive memberships so managers can review or reactivate them.

## 2. `public.get_org_student_clearance_summary_v1` (Head-Only)

```sql
public.get_org_student_clearance_summary_v1(
  p_organization_id uuid,
  p_student_id text,
  p_limit integer default 50,
  p_offset integer default 0
) returns jsonb
```

- **Authorization:** Active linked Head (`a43_scope(p_organization_id, auth.uid(), false)` + `a42_identity(auth.uid())`) only. Self-lookup (`sid = p_student_id`), settlement delegates, Staff, Platform Admins without Head membership, foreign Heads, and inactive organizations are denied (`42501`).
- **Scope & Anti-Probing:** Exact `p_student_id` (`^[A-Za-z0-9-]{1,64}$`) across finalized, published Policy-2 A2 events (`a4_publications` + `a4_original_results`) belonging to `p_organization_id`. Returns `42501` if the student has no published participation in that organization.
- **Disputed & Conflicted Records:**
  - If the event has an unresolved A4.2 dispute or the caller has an A4.2 dispute-actor conflict (`not a44_nonself`), the event remains visible with `review_required: true`, `restricted: true`, and `effective`, `correction_count`, and `settlement` set to `null`.
  - Restricted events are excluded from monetary `totals`, `totals.excluded_event_count` is incremented, and `totals.incomplete` is set to `true`.
  - Dispute narratives and confidential evidence are never returned.
- **Write Separation:** Consumers still execute `lock_event_attendance_v1`, `correct_locked_attendance_v1`, and `write_attendance_settlement_v1` unchanged.

## 3. `public.get_org_student_settlement_summary_v1` (Head or Settlement Delegate)

```sql
public.get_org_student_settlement_summary_v1(
  p_organization_id uuid,
  p_student_id text,
  p_limit integer default 50,
  p_offset integer default 0
) returns jsonb
```

- **Authorization:** Live `a44_authority(p_organization_id, auth.uid())` (`head:<rev>` or active `delegate:<mrev>:<grev>`) + `a42_identity(auth.uid()) <> p_student_id`.
- **Role Separation:** Returns **LOCKED** (`a43_locks`) finalized Policy-2 A2 published events only, with settlement figures only. Never exposes unlocked events, Head-only checkpoint effective breakdowns, correction counts, or dispute narratives.
- **Conflict Handling:** Locked events where `not a44_nonself` remain visible with `review_required: true`, `restricted: true`, `settlement: null`, and `totals.incomplete: true`.

## 4. `public.update_institutional_student_v1` (Admin-Only)

```sql
public.update_institutional_student_v1(
  p_student_id text,
  p_full_name text,
  p_program_code text,
  p_year_level integer,
  p_active boolean
) returns jsonb
```

- **Authorization:** Verified Platform Admin only (`is_platform_admin()` + `FOR SHARE NOWAIT` on `auth.users` and `public.platform_admins`).
- **Validation:** Matches `import_student_identities` (`student_id` `^[A-Za-z0-9-]{1,64}$`, `full_name` 1–160 chars trimmed, `program_code` `^[A-Z0-9-]{2,32}$`, `year_level` `1..6`, non-null `active`). Returns `P0002` if `p_student_id` does not exist.
- **Invariants:** Locks the `public.students` row `FOR UPDATE`. Never modifies `institutional_email` and never mutates historical `public.event_roster` snapshots.
