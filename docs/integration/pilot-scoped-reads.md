# Pilot Staff selection and publication eligibility

Both public RPCs return JSONB. Use an authenticated session. Each call checks current authority in one READ COMMITTED statement snapshot. Neither read reserves access. Discard prior results on actor or scope changes and refresh after mutations. Existing writes still validate their inputs and authority.

## Staff selection

`list_staff_candidates_v1(p_organization_id uuid, p_purpose text, p_event_id uuid default null, p_limit integer default 100, p_offset integer default 0)`

The result is an array ordered by ascending member UUID. Each item has exactly `user_id` (UUID string) and `full_name` (string or null). Show the UUID alongside the name and use it alone when the name is unavailable. Never infer identity from names or client metadata. Only the active institutional record linked to the account with a confirmed, unique matching institutional email supplies a name. Blank labels return null.

| Purpose | Caller and scope | Candidates |
| --- | --- | --- |
| `event` | Verified Head of the active organization or verified platform Admin. Supply a matching DRAFT or OPEN event, Policy 1 or registered Policy 2. | Active organization Staff with confirmed HNU Auth and no unrevoked assignment for this event. An absent or stale student link leaves the UUID selectable. |
| `settlement` | Current institutionally linked Head of the active organization. Omit the event or send null. Admin or delegate status alone gives no access. | Other active organization Staff with current distinct linked identity. Includes already designated Staff. |

Use exact UUIDs with [Policy 1 assignment](milestone-2-part-1.md) or [Entry assignment](offline-first-entry.md). Assignment has no request receipt. After an ambiguous response refresh assignment history before retrying. A duplicate active assignment can fail with 23505.

For [settlement](attendance-settlement-a4-4.md), fetch `get_settlement_grant_v1` for the selection before submitting revisions to `set_settlement_grant_v1`. Exact retries require the original request and payload, current authority and matching latest revision. Changed payload conflicts (23505). The list is for designation only. Keep the existing stale-grant revocation flow even when the target no longer qualifies for listing.

Page size is 1–100 and offset is nonnegative. A short page, including `[]`, ends the current result. Membership or eligibility changes between pages can shift rows. Refresh from offset zero.

## Publication before new A2 creation

`get_publication_eligibility_v1(p_organization_id uuid)` requires a verified owning Head or verified platform Admin and an active organization. The only response field is `status`.

| Value | Meaning at read time |
| --- | --- |
| `unavailable` | Entry or A2 creation gate closed. No A4 state disclosed. |
| `disabled` | Both creation gates open. A new event would lack publication enrollment. |
| `enabled` | Both creation gates and A4 open. A new event would enroll. |

This mirrors [A2](attendance-obligations-a2.md) organization-level `creation_enabled`. Population, audience and event inputs still require separate validation. Warn about disabled publication before creating. Only the first successful `create_event_obligations_v2` samples [A4](attendance-publication-a4-1.md). Gates can change after this read. Use the event's publication grace read to check actual enrollment. Never infer historical enrollment from current gates.

After an ambiguous create, preserve the actor, request UUID and original normalized payload. Current authorized exact replay returns the original receipt with `replayed=true` even after gate removal. It never resamples A4 or enrolls an earlier event. Changed payload conflicts (23505). Do not condition replay on this preflight.

## Failures

Invalid arguments (including null required values, unknown purpose, wrong event presence or invalid pagination) raise 22023. Invalid UUID syntax fails at PostgreSQL input conversion. Unsupported isolation raises 55000. Missing authority, unknown or inactive scope and ineligible event contexts raise 42501. Treat errors, missing RPCs and malformed results as unavailable. Clear stale choices and never interpret an error as an empty authorized page or a disabled gate.
