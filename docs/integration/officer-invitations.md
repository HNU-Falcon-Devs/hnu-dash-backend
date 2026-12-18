# Deferred Staff invitations

DASH-OFFICER-INVITATIONS-001 · Backend contract for Web and Mobile · synthetic qualification

A manager can invite an institutional address before the account exists. The recipient's
client invokes activation after Google authentication. Existing clients continue to
work but do not activate pending invitations. There is no signup trigger, email delivery,
account creation, automatic student link or administrator grant. [Closed-alpha admission](closed-alpha.md)
remains a separate prerequisite when enabled. Removing admission is not cancellation.

## Manager operations

Use authenticated PostgREST RPC POSTs in READ COMMITTED. Platform administrators
can manage invitations in any active organization. Head Staff must have a current
active leader membership there and can inspect and cancel only invitations they
issued during that membership revision. Administrator authority takes precedence
for a dual-role caller. Use [immediate membership](verified-membership-onboarding.md)
for existing accounts when appropriate.

| RPC | Named arguments | Result |
|---|---|---|
| `issue_staff_invitation` | `p_organization_id uuid, p_request_id uuid, p_email text, p_event_ids uuid[] default '{}'` | Invitation or issue status below |
| `list_staff_invitations` | `p_organization_id uuid, p_limit int default 50, p_offset int default 0` | Array ordered by issued_at descending then invitation_id ascending. Limit 1–100, offset ≥0. Restart at zero on refresh. |
| `cancel_staff_invitation` | `p_organization_id uuid, p_invitation_id uuid` | Current invitation after locking. Pending becomes cancelled. Terminal results are unchanged. |

An invitation has `invitation_id, organization_id, role` (always staff), `event_ids`
(sorted UUIDs), `issued_at, expires_at` (offset-aware instants), `email` (normalized
while pending, otherwise null), `status` (pending, activated, cancelled, expired,
failed) and `failure` (null except for conflict, ineligible or authority_lost).
Addresses must pass the existing exact HNU dot-atom validator. Only outer ASCII
whitespace and case normalize. No alias inference. Hide addresses from logs.
Issuance does not search Auth, so a pending result says nothing about account existence.

- Generate one random request UUID per confirmed intent. Reuse the identical payload
  on transport ambiguity. The issuer and UUID identify the retained result. A changed
  organization, authority revision, event set or retained address gives
  `request_mismatch`. Once the terminal row has discarded the address, issuance
  cannot verify the recipient. Both exact and changed-address retries with otherwise
  matching inputs return only `{"status":"request_not_replayable"}`. This is a
  non-success response. Never infer a grant or retry with a fresh UUID automatically.
  Refresh the authorized list and reconcile by the original invitation ID if known.
  If the ID is unknown, report the outcome as unconfirmed. Reissuing requires a new
  explicit action. Never replay an old request after retention.
- One pending invitation per normalized address and organization. A different request
  receives `pending_conflict` without the existing record. The original issuer or
  an administrator can cancel. A new Head tenure cannot inspect its predecessor's rows.
- Supply 0–32 distinct event IDs. Only same-organization DRAFT or OPEN Policy 1
  or receipt-registered Policy 2 events qualify. Invalid scope/state returns
  `invalid_input`. Malformed inputs including self-invites, duplicates or null IDs
  raise 22023. Missing authority raises 42501. Shared membership budget exhaustion
  returns `rate_limited` and `retry_after_seconds`. The existing ten admissions
  per rolling minute apply across organizations. Valid retained retries are free.
- Expiry is 336 elapsed hours from server issue time. An expired record is inert
  even before cleanup. Activation and cancellation race on the same invitation
  row. If activation won, use revision-checked membership deactivation or the
  existing assignment revocation RPC. Cancelling an activated invitation cannot
  undo a grant or erase its history.

## Client startup

1. After a successful Google exchange or authenticated cold start, establish the
   current verified session. Before fetching affiliations and assigned workspaces,
   call `activate_staff_invitations` with **an empty object**. Use the user's session,
   never a service key. Serialize by account and discard responses on account
   change. Do not invoke on every token refresh.
2. `{"status":"ok","activated":1,"failed":0,"expired":0,"more":false}` reports
   changes **this call**. Up to ten pending invitations are processed per call.
   Continue while `more` with bounded work and a fresh session check. Replays
   normally report zero operations. An invitation is atomic independently of
   other organizations. A conflict never reactivates a revoked membership.
3. For `{"status":"busy"}`, contention (55P03/40P01) or ambiguous delivery,
   retry with bounded backoff using the same account. Do not retry a terminal
   business failure. A rejected invitation or RPC failure must **never sign out
   the user or block normal authenticated startup**. Continue ordinary authorized
   reads, report a safe retry state and allow a later online refresh. The normal
   authentication and admission checks still apply. Offline startup must not
   invent access or discard evidence.
4. Refresh `my_account_identity`, organization summaries and both assigned-event
   feeds as applicable. Only those current reads confer workspace visibility.
   An assigned draft is not an open checkpoint. No automatic preparation or
   capture. Unlinked active officers continue to block new A2 freezes.

## Authorization and operations

The caller must have a confirmed, admitted, nonanonymous, live and unbanned
account, exactly one normalized Auth match including unconfirmed/SSO rows,
a matching verified Google identity and a current Auth session with OAuth
authentication evidence. Password sessions, JWT email alone and mutable user
metadata cannot activate. This contract targets DASH's Google-only OAuth
configuration. Auth records OAuth as a method rather than a provider. Accounts
with other linked providers besides Google/email fail closed. Qualify real
Google session evidence in the approved environment before rollout. As with A1a,
the final unique-match check cannot exclude a later concurrent managed Auth insert.

The Backend locks the invitation, requested events in UUID order, active
organization and issuer authority. Head revision changes invalidate old grants.
Administrator removal ends outstanding administrator invitations. The issuer
must remain verified and admitted. The caller never supplies the issuer or target.
Membership, all assignment periods, issuer attribution, grant audit and invitation
outcome commit together. Existing membership of any role or state, or a conflicting
assignment, fails the whole invitation. No grant replacement, partial assignment,
roster rewrite or lifecycle transition. A failed invitation requires a fresh
manager decision.

The private ledger records request and invitation IDs, issuer, authority revision,
organization, requested events, times, terminal outcome and, on success, activating
user, membership snapshot and assignment IDs. Issuance charges the shared audit
budget. The grant uses the existing assign/head_assign audit without charging twice.
Cancelled records retain the cancelling actor. No new public table permissions.
Operators can run `membership_private.prune_staff_invitations(1..1000)` alongside
`prune_telemetry` in bounded maintenance transactions. Retain activations 365 days,
other terminal outcomes 30 days from resolution or expiry. Untouched expired rows
may retain the address privately until processed, superseded or pruned. No scheduler
or hosted enablement is included.
