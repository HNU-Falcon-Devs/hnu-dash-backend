# Closed-alpha admission

[Scope and authority](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/24#issuecomment-7726427913).
The migration retains institutional admission by default. A single private row
pins the alpha owner by Auth UUID. Only that verified administrator and verified
accounts matching private, exact lowercase HNU emails may participate when enabled.
Use bound parameters over a private operator connection. Keep addresses out of
source, shell history, query logs and receipts. Delete an invite to revoke on the
next request. This does not cancel in-flight transactions or erase offline evidence.

## Enforcement inventory

The existing before-user-created hook filters new accounts. Existing accounts
may still authenticate with Supabase. The API checks the current Auth row on
each request, independent of token email or client navigation.

* The 12 policies on organizations, memberships, events, checkpoints, roster,
  assignments and scans use the verified-user helper directly or through
  organization, admin and assigned-event checks. Direct writes cover organization
  and draft creation and checkpoint edits. Existing policy/version gates remain.
* At the 27-migration baseline, 114 public functions are executable by
  authenticated clients, zero by anonymous clients. Some security definers
  perform their own identity and locking checks. Install the PostgREST
  pre-request function before enabling alpha to cover all reads and mutations,
  including account linking, imports, role management, online ingestion,
  both offline policies, disputes, clearance, settlement and reporting.
  The additional callable check returns no data.
* This covers DASH's Data API. Direct database connections, Auth sessions,
  Storage and Realtime are separate. Keep DB credentials private, application
  publications off and other transports disabled. The hook also denies
  service requests without an admitted user. Use the operator DB connection
  for maintenance. No participant receives a role, binding or roster entry.

## Activation and rollback

After exact acceptance and owner approval, verify backup, clean state, the
existing signup hook, and absence of a conflicting PostgREST hook. Apply the
migration. On this project alone run the following as the operator.

```sql
alter role authenticator set pgrst.db_pre_request = 'public.check_alpha_request';
notify pgrst, 'reload config';
```

Confirm reload before proceeding. In a transaction verify the sole confirmed
HNU administrator against the approved owner UUID, set
`identity_private.admission.alpha_owner` to that UUID and load only privately
approved emails into `identity_private.alpha_invites`. Verify one settings row,
owner access and counts. Commit only on agreement. Verify anonymous denial on
the REST endpoint, then verify consenting existing, invited, uninvited and
non-HNU sessions and same-session revocation before importing any roster.
Keep previews isolated and repeat after configuration changes.

On failure, stop traffic and keep alpha restrictive. Only with authorization
to reopen institutional access and after isolating alpha data, clear invites
and set alpha_owner to NULL in one transaction. Reset only the hook installed
above with `alter role authenticator reset pgrst.db_pre_request` and reload.
Keep migration history intact. To retire the code use a reviewed forward
migration restoring both original functions before dropping private objects.

The existing `npm run supabase -- test db` check runs `supabase/tests/database/19_closed_alpha.sql` on a fresh migrated database.
