# Offline-first Entry-B — gated policy-2 operational entry

Authority: [approved work package](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/27#issuecomment-7258634394), [owner authorization](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/27#issuecomment-7258677981), [D01–D09](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/27#issuecomment-7258431107). Base: `c53cbdcfab92d99857f91de1b7046856e7e63de2`. This document describes Entry-B only; independent acceptance and coordinated consumer activation are separate gates.

## Boundaries

The [B1 foundation](offline-first-b1-foundation.md) and [B2 reconciliation](offline-first-b2-reconciliation.md) remain authoritative for preparation, closure, upload, deadline, reconciliation and finalization. Entry-B supersedes only their fixture-only *creation/discovery* boundary for registered policy-2 events. Unregistered privileged fixtures are invisible to Entry-B even when their organization is enabled. Existing scope-checked known-ID B1/B2 APIs remain unchanged. Policy 1 remains the database default, immutable and supported by legacy clients and RPCs; no legacy fallback for successor events. After the A2-only cutover, `create_event_v2` is retained only for exact replay of an existing durable receipt. A valid unreceipted request that passes the existing verified-identity, manager, active-organization and Entry-gate checks is rejected with SQLSTATE `55000`; any existing denial from those checks remains unchanged. `create_event_obligations_v2` is the sole path for new Policy-2 events. The upgraded UI may default to policy 2 only after coordinated approval. No hosted deployment, ordinary activation or real data is authorized.

`offline_b1_private.entry_enabled_organizations` (organization ID, enabled_at) is empty on migration. It is a creation-admission gate, not an emergency shutdown; removing a row prevents new creation, not existing registered event reads, management, draining, or authorized exact creation replay. When an authenticated verified Platform Admin creates an active organization through `public.organizations`, the `admit_admin_created_organization` trigger atomically inserts the organization into `offline_b1_private.entry_enabled_organizations` and `offline_b1_private.a2_enabled_organizations` and records an append-only server-generated attribution receipt in `offline_b1_private.organization_admission_receipts` (`organization_id`, `admitted_by`, `admitted_at`). Direct privileged SQL fixture inserts do not trigger automatic admission. No client toggle, naming/email heuristic, fixture promotion or runtime seed. The private `event_creation_receipts` table stores event ID, actor, organization, request UUID, canonical original payload and original server creation timestamp, unique by creator/request; append-only. Creation and receipt insertion are atomic, serialized for the actor/request even before the receipt exists.

Both relations have RLS and no public/anon/authenticated/service-role access or policies. No exposed table ACLs or legacy RLS changes. The effective B2 invoker event guard stays unchanged; new public security-definer RPCs are postgres-owned, use qualified relations, empty search path, UTC output and authenticated-only EXECUTE. No client actor/role authority. Manager = live verified HNU owning active leader or existing platform Admin; active organization required for new setup writes. Staff = verified live exact unrevoked assignment and active Staff membership in active organization. Reads are advisory; mutations recheck live authority and prerequisites. Existing event writes lock the event before authority; opening locks assignment, identity and membership rows before fresh readiness counts. Existing assignment revocation waits on the assignment row; verified membership onboarding uses NOWAIT/busy. Neither behavior is changed.

## Shared shape and validation

All RPCs return JSON objects; names and named arguments below are exact. UUID arguments are required/non-null. Page defaults are limit 100, offset 0; limit 1–200, offset nonnegative. Empty pages return [] and total reflects the scoped snapshot. Ordering is stable within a call, not an immutable multi-request snapshot. Clients must discard stale responses after scope/filter/remount changes.

Event title trimmed to 2–160 characters, finite ordered timestamps, 1–6 distinct nonnull target year levels (1–6), normalized ascending. Clients MUST send explicit UTC offsets on timestamp inputs; PostgreSQL's typed timestamptz arguments compare instants, not original offset spelling (a typed value cannot verify its original textual offset). JSON instants render UTC. Checkpoint labels trimmed 2–80, IN/OUT, finite ordered in-event windows, nonnegative integer sort order. No implicit IN/OUT pair requirement. Event setup validation never changes legacy validation.

Manager event item: `event_id,organization_id,policy_version,title,starts_at,ends_at,target_year_levels,state,roster_frozen_at,opened_at,closed_at,sync_deadline`. Policy version is 2. Unset lifecycle timestamps are null. `closed_at` is the actual recorded closure.

Staff item: `event_id,organization_id,assignment_id,staff_user_id,title,starts_at,ends_at,state,roster_frozen_at,opened_at,can_prepare,preparation_exists`. The envelope supplies policy_version=2 for lists; detail supplies the same item fields. Only the caller's effective assignment. No roster, evidence, other Staff or manager data. A verified identity without effective assignments receives an empty list. A saved preparation is not a renewed anchor. Terminal events remain discoverable when the exact assignment is still effective; no capture permission follows from discovery.

## Manager reads

| RPC and named args | Response |
| --- | --- |
| `list_managed_events_v2(p_organization_id uuid,p_limit integer=100,p_offset integer=0)` | policy_version, organization_id, creation_enabled, items (manager event items ordered starts_at DESC,id ASC), total. `creation_enabled` is true when the organization is active and on the Entry allowlist. This status does not authorize new Policy-2 v1 creation after the A2-only cutover. |
| `get_managed_event_v2(p_event_id uuid)` | Manager event item plus actor_id, role (head/admin/head_admin), checkpoints (checkpoint_id,label,direction,sort_order,opens_at,closes_at; sort_order,id), roster_count (null until frozen), active_assignment_count, prepared_assignment_count, capabilities (can_edit,can_freeze,can_assign,can_open) |
| `get_event_roster_v2(p_event_id uuid,p_limit integer=100,p_offset integer=0)` | policy_version,event_id,total,items (student_id,student_name,program_code,year_level,frozen_at; student_id COLLATE C); frozen only |

Both assignment counts refer to currently effective verified Staff; prepared count is a subset with an immutable preparation for that assignment. can_edit/can_freeze describe the unfrozen DRAFT editing phase, not a guarantee that roster selection or checkpoints are valid; can_open includes the frozen nonempty roster/checkpoint readiness check, but never bypasses acknowledgement. can_assign requires DRAFT/OPEN and active organization. Reuse existing eligible membership listing, B2 paged preparation/history and manager reconciliation reads. No unbounded roster export or pre-freeze preview.

## Manager writes

| RPC and named args | Response and rule |
| --- | --- |
| `create_event_v2(p_organization_id uuid,p_request_id uuid,p_title text,p_starts_at timestamptz,p_ends_at timestamptz,p_target_year_levels smallint[])` | Existing receipt replay only: policy_version,event_id,organization_id,request_id,created_by,created_at,state='DRAFT',replayed=true. If no receipt exists and the existing identity/manager/organization/Entry-gate checks pass, reject with `55000`; otherwise preserve their existing denial. No new event/receipt is written. |
| `update_draft_event_v2(p_event_id uuid,p_title text,p_starts_at timestamptz,p_ends_at timestamptz,p_target_year_levels smallint[])` | policy_version,event_id,state='DRAFT'. Unfrozen DRAFT only; new schedule must contain all checkpoints. |
| `save_event_checkpoint_v2(p_event_id uuid,p_checkpoint_id uuid,p_mode text,p_label text,p_direction text,p_opens_at timestamptz,p_closes_at timestamptz,p_sort_order integer)` | policy_version,event_id,checkpoint_id,label,direction,opens_at,closes_at,sort_order. Explicit create/update, client-stable UUID, no upsert or reparenting. Unfrozen DRAFT only. |
| `delete_event_checkpoint_v2(p_event_id uuid,p_checkpoint_id uuid)` | policy_version,event_id,checkpoint_id,deleted=true. Exact scoped unfrozen DRAFT checkpoint only. Not event cancellation. |
| `freeze_event_roster_v2(p_event_id uuid)` | policy_version,event_id,roster_frozen_at,roster_count. Once, valid nonempty checkpoints and nonempty active BSIT roster matching selected years. One atomic snapshot with server timestamp. |
| `assign_event_staff_v2(p_event_id uuid,p_staff_user_id uuid)` | policy_version,event_id,assignment_id,staff_user_id,assigned_at,assigned_by. DRAFT/OPEN only, eligible live verified active organization Staff, unique active assignment period. Use existing revoke_event_staff(assignment_id) for revocation. |
| `open_event_v2(p_event_id uuid,p_acknowledge_no_prepared_staff boolean)` | policy_version,event_id,event_state='OPEN',opened_at,active_assignment_count,prepared_assignment_count. DRAFT only, frozen valid nonempty roster/checkpoints; no implicit freeze or preparation. Explicit true required if zero effective prepared Staff, including zero assignments. No scheduled-clock gate, no reopening. |

For a historical receipt-backed v1 create, retain the request UUID and exact original normalized payload across ambiguous transport failures. Same actor/request, original org/payload, current authority returns the original receipt with replayed=true (historical DRAFT even after edits/opening and even after Entry allowlist removal). Other actors cannot recover it; the request namespace is per actor. Changed payload/org conflicts (no disclosure of the requested foreign organization). After the A2-only cutover, an unreceipted v1 request is not recoverable. When existing authority and Entry-gate checks pass, it returns `55000` without writes; if those checks deny access, their existing denial remains. Abandon the pending client-side intent once the Backend establishes that no receipt exists, then create a new A2 event with a new request UUID. No timestamp, UUID heuristic or grace-period grandfathering is permitted. Never fall back to v1. All other mutations lack durable request receipts: do NOT automatically retry ambiguous responses. Read authoritative state and reconcile before an explicit user action, particularly assignment after revocation (the signature cannot distinguish an intentional new assignment period from an ambiguous old request). Freeze/open retries reject without replacing their original timestamps; checkpoint duplicate creates reject.

## Staff reads

| RPC and named args | Response |
| --- | --- |
| `list_assigned_events_v2(p_limit integer=100,p_offset integer=0)` | policy_version,items (Staff items ordered starts_at DESC,event_id ASC),total |
| `get_assigned_event_v2(p_event_id uuid,p_assignment_id uuid)` | Staff item plus checkpoints (id,label,direction,opens_at,closes_at; sort_order,id, original windows) |

can_prepare requires exact live effective assignment, frozen nonempty DRAFT/OPEN, valid checkpoints/provenance, no existing preparation. Empty checkpoints in unconfigured drafts are not valid capture scope. Existing B1 prepare and B2 status/upload/complete remain authoritative. Offline saved owner-bound scope recovery is independent of online discovery; no offline login, roster cache, cross-policy queue conversion, background upload or deletion.

## Errors

| SQLSTATE | Boundary |
| --- | --- |
| 42501 | Missing live scope/identity, disabled new creation, unknown/foreign/unregistered/wrong-policy event, wrong checkpoint/assignment, denied direct access |
| 55000 | Scoped unavailable state, including repeated freeze/open or roster not frozen; inactive org for a new setup write by Admin; retired unreceipted Policy-2 v1 creation |
| 22023 | Null/malformed typed input, invalid page/configuration/schedule/target, empty roster or invalid checkpoints, missing zero-prepared acknowledgement |
| 23505 | Valid changed creation payload/org for actor's existing request, duplicate checkpoint ID/label or active assignment |
| 22P02/other cast/constraint errors | Typed conversion or existing database constraints; not a durable receipt |

Transport ambiguity is not a failed mutation or accepted attendance. No automatic activation, deadline transition, finalization or evidence rewrite. Preserve original event policy, frozen roster, assignments, receipts and queues. Forward repair only; no destructive rollback.

## Verification and downstream gates

The original Entry migration adds the two private tables and versioned entry functions; the A2-only cutover adds only a forward replacement of `create_event_v2` and no tables, gates, ACL or role changes. Existing B1/B2 and legacy tests remain mandatory. Entry database assertions, guarded two-session races, and populated B2 upgrade/snapshot/replay checks use disposable synthetic CI. No local QA, real data, production mutation, capacity or physical test inferred from this document. After S00 acceptance, freeze this contract and assign Entry-W/Entry-M separately; combined Entry-QA must exercise ordinary authenticated setup through finalize, and retain all [deferred S01 checks](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/27#issuecomment-7258611704). Recovery/cancellation expansion, ordinary activation and real institutional pilot remain separately gated.
