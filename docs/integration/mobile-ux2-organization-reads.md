# Mobile UX2 organization presentation reads

Mission: DASH-MOBILE-UX2-BACKEND-001. These additive, read-only contracts do not replace assignment discovery, event operation RPCs, roster reads or membership management. No new role, event lifecycle, grants on tables or changes to RLS are introduced.

## Shared request and authorization

Both RPCs return JSONB arrays. Supply a verified authenticated session and an active organization membership (`leader` or `staff`) in the specified active organization. Platform Admin status by itself is not an affiliation. The current Auth row, institutional verification and closed-alpha admission are checked through `hnu_verified_user()`; no caller-supplied role or identity is accepted. Both reads use a single READ COMMITTED statement snapshot; they reserve no authority. Revocation on a subsequent request takes effect without a new JWT.

Arguments: `p_organization_id uuid`, `p_limit integer default 100` (1–100), `p_offset integer default 0` (nonnegative). All three must be non-null. Unknown/inactive/inaccessible organizations and missing current authority return SQLSTATE `42501` with the same safe message. Malformed argument values return `22023` (or UUID conversion error); unsupported isolation returns `55000`. Anonymous and service-role execution is not granted.

Start at offset zero; a short page (including []) terminates the result. Changes between statements can shift rows; restart on refresh. Never present a failed request as an empty authorized organization. Discard responses after actor/scope changes. No persistent general metadata cache or offline login is authorized by these reads.

## Organization event summaries

`list_organization_event_summaries_v1(p_organization_id, p_limit, p_offset)`

Each item has exactly these fields:

| Field | Type | Meaning |
| --- | --- | --- |
| event_id | UUID string | Canonical event identifier |
| organization_id | UUID string | Requested organization |
| policy_version | integer | 1 or 2 |
| title | string | Event title |
| starts_at, ends_at | timestamp strings | Canonical event schedule, UTC |
| state | string | Existing event lifecycle state |
| assigned | boolean | Caller currently has an unrevoked effective Staff assignment in this organization |

Order: descending start time, then ascending event UUID. Return Policy 1 events and receipt-registered Policy 2 events (including A2); never expose unregistered fixture-only Policy 2 events. Creation gates are not read gates for previously registered events.

| Event state | Active Head | Active Staff assigned | Active Staff unassigned |
| --- | --- | --- | --- |
| DRAFT | Summary | Summary | Not visible |
| OPEN, SYNCING, FINALIZED, LOCKED (where supported by the existing policy) | Summary | Summary | Summary only |

The conservative DRAFT rule preserves existing visibility: never introduce pre-opening visibility for unassigned Staff. An opened event remains informationally visible to an active member after assignment revocation, but assigned becomes false; a revoked DRAFT disappears. There is no assignment ID, checkpoint, roster, eligibility, receipt, gate, obligation, review or attendance result in the response. Use the existing Policy 1 assignment and Policy 2 `list_assigned_events_v2` / `get_assigned_event_v2` contracts to discover and validate operational scope. Never treat this projection or its assigned flag as capture/prepare/upload authority. Do not route unassigned summaries into operational queries. No new capture or lifecycle state is implied by a summary.

## People directory

`list_organization_people_v1(p_organization_id, p_limit, p_offset)`

Each item has exactly `role` (`leader` or `staff`, displayed as Head or Staff) and `full_name` (string or null). Active organization members with a confirmed, non-anonymous and currently admitted institutional Auth account are included. Name is derived only from the current active institutional student record linked to the unique confirmed matching email via the existing `offline_b1_private.a42_identity` helper. Missing, stale, ambiguous or blank names return null. Do not use Google/Auth metadata, guess identity, or substitute email/student ID. Show a generic unavailable-name label; identical names need not denote the same person.

Order: role ascending (Head before Staff), then internal member UUID ascending. Internal UUID is deliberately not exposed; do not deduplicate by name. No emails, student IDs, membership revisions, grants, or mutation actions are returned. Membership management stays on Web. No new positions or branding fields.

## Existing roster and scanner boundary (inspection only)

`scripts/csv_to_import_json.py` converts the existing four-column CSV to `import_students`, including `full_name` and `year_level`. Institutional identity imports are separate. Both event policies retain `student_name` and `year_level` in frozen `event_roster` rows; the manager-only Policy 2 roster contract can read them. Neither Policy 1 `prepare_offline_capture` nor Policy 2 `prepare_offline_capture_v2` returns per-student roster metadata. They return immutable preparation scope, times and checkpoints. Mobile intentionally does not download/cache rosters or resolve a scanned student to name/year; confirmation uses a masked canonical ID. Directory labels cannot substitute for an event roster.

**Deferred decision:** If offline name/year confirmation is desired, authorize a distinct preparation-bound, display-only frozen-roster projection (student ID lookup key, frozen name, year level), available only to the original effectively assigned Staff under existing policy/version and preparation gates. Do not widen general roster RLS or change existing immutable preparation receipts. Approve the scope, pagination/completeness, bounded encrypted original-owner storage, retention/revocation/recovery policy and missing-match behavior with S00 before implementing. Metadata must not determine local eligibility or change evidence, confirmation, UUID, timing or upload semantics. Old preparations remain valid without metadata; no roster or Mobile changes are included here.
