# Offline scanner identity metadata (UX2)

Owner authorization: [DASH-MOBILE-UX2-ROSTER-001, Backend #24](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/24#issuecomment-7774709447). Synthetic qualification only; no institutional activation, real student data, or participant QA authorization is inferred.

## Read contracts

- Policy 1: `list_offline_preparation_roster(p_preparation_id uuid, p_after_student_id text default null, p_limit integer default 100)`
- Policy 2: `list_offline_preparation_roster_v2(p_preparation_id uuid, p_after_student_id text default null, p_limit integer default 100)`

Both return JSON objects with exactly these fields:

| Field | Meaning |
|---|---|
| policy_version | 1 or 2, from the selected contract |
| preparation_id, event_id, assignment_id, staff_user_id | Immutable original preparation scope |
| roster_frozen_at | Frozen event snapshot timestamp; for Policy 2 matches the preparation context |
| server_now | UTC server time sampled for this page |
| display_expires_at | Policy 1 original lease expiry; Policy 2 server_now + 24 elapsed hours |
| total_count | Full frozen roster size, 1–1,000 inclusive |
| next_cursor | Last returned exact student ID if another page exists; otherwise null |
| students | Ordered array of objects containing only student_id (text), full_name (frozen student_name, text), year_level (integer) |

Only authenticated, verified, admitted original Staff with the original currently effective assignment and active organization/Staff membership may read a page. Policy 1 requires offline-enabled OPEN and a live original lease. Policy 2 permits frozen DRAFT or OPEN. Both deny accounted or sealed preparations and missing/inconsistent snapshots. Recovery authority is not disclosure authority. All requests recheck authorization, including continuation pages, in the ordinary read-committed transaction isolation. Neither RPC grants direct table access or changes existing receipts, accountings, evidence, or eligibility.

## Download, completeness and errors

Start with null cursor, limit 1–100 (default 100), follow next_cursor verbatim until null. Ordering and lookup are case-sensitive binary C collation; preserve zeroes, hyphens and case. Cursor must be an exact ID in this snapshot. No offset, filtering or mutable student table lookup. A terminal page may be empty if explicitly requesting after the last ID. A roster over 1,000 is unavailable in its entirety; this limit is not a capture limit.

Validate scope, snapshot, count and strict order for every page; commit only a complete exact-count dataset. Never display partial results. Errors: 22023 invalid inputs/cursor; 42501 unauthorized or missing/wrong-policy preparation (existing authority helper may use its own generic message); 55000 unavailable lifecycle, expiry, inconsistent or oversized snapshot. Transport failures are not evidence of revocation; do not treat them as completed downloads. Do not display raw database errors.

## Mobile consumer boundary (not implemented here)

Use the existing encrypted account-scoped store; max three cached preparations and 3,000 rows per installation. Bind all reads to owner, policy and original preparation. Anchor the display deadline conservatively to elapsed time at the **first request dispatch**, using server_now/display_expires_at (take the earliest conservative deadline across the download). Later pages must never extend it. A fresh fully authorized download may replace the metadata deadline only. Do not renew a preparation/capture anchor. Unknown elapsed time, reboot, completion intent, terminal state, known revocation or sign-out disables/removes metadata only; preserve evidence and recovery. Clear visible identity on backgrounding/account change. Revalidate with the same RPC when authenticated connectivity returns. Immediate disconnected revocation is impossible; its bounded residual exposure was approved for synthetic qualification.

Exact scanned ID may display the frozen name/year only during confirmation. Missing, incomplete, expired or unmatched metadata is nonblocking: show identity unavailable, not ineligible. A match is not proof of eligibility. Do not copy the projection to evidence, receipts, history, logs or analytics. No raw full ID UI/log disclosure. Existing capture, synchronization, finalization and recovery semantics remain authoritative.
