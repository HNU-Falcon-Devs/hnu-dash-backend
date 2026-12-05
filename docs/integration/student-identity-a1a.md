# A1a institutional student identity (review candidate)

This Backend contract uses existing Supabase Auth, `students` and `profiles`.
It requires a confirmed current `@hnu.edu.ph` Auth email and a unique exact
normalized match to an active authoritative roster row. No account role or
student entitlement follows from the email domain alone. No real roster or
hosted project is changed by this candidate.

## RPCs

| Operation | Arguments | Result | Authority |
| --- | --- | --- | --- |
| `import_student_identities` | `rows` JSON array of 1–1000 objects, exactly `student_id`, `full_name`, `program_code`, `year_level`, `institutional_email` | Imported row count | Verified platform admin |
| `onboard_student_identity` | None | `{ "status": "linked" }` or `{ "status": "not_linked" }` | Current authenticated caller |
| `my_account_identity` | None | `user_id`, `verified_email`, `student` (null or `student_id`, `full_name`, `program_code`, `year_level`), `organization_roles` array (`organization_id`, `role`), `platform_admin` boolean | Current authenticated caller |

Import uses the existing `membership_private.valid_email` normalization:
ASCII case fold, outer space/tab/CR/LF trim, exact HNU domain and bounded
dot-atom local part. No aliases or name inference. The new email is nullable
for historical rows but required in every five-field import. The unique
nonnull roster email index, duplicate batch checks and row locks reject
conflicts atomically. Reimport of the same ID/email may update name, program
and year. It cannot transfer a nonnull email, activate an inactive student,
delete omitted rows or change a profile. The four-field `import_students`
remains for non-identity roster maintenance and never writes email or active
state. This is not an identity correction workflow.

Onboarding accepts no target selector. It counts **all** normalized Auth
matches, including unconfirmed identities; only one matching current,
confirmed Auth row qualifies. The active roster row must have the exact
normalized email. A different link for either the caller or student is a
conflict. The same valid link is idempotent. Every unavailable/conflicting
case returns `not_linked` without exposing a student or candidate count.
Existing profile rows remain historical. The retired `bind_student_account`
signature fails closed; direct `profiles` SELECT is removed. The own-account
projection supplies student fields only when the historical/new link passes
the same live checks. An unlinked officer/admin retains independently granted
active organization roles/admin status. One account can have several roles in
different organizations. Neither RPC accepts an actor ID or foreign lookup.

## Migration, compatibility and residuals

Migration `20261204083403_institutional_student_identity.sql` adds one nullable
column, unique nonnull index, private helper and narrow RPC grants. Historical
student IDs, profiles, memberships, assignments, events, evidence and results
are not rewritten. Old Web four-field import remains operational. Any old
client invoking `bind_student_account` receives denial and must use the new
caller-only flow; there is no fallback. Coordinate a student-binding write
pause and Backend migration before a consumer adopts the new read. If rollout
fails, keep the legacy bind disabled and fix forward. Reversing the migration
would lose new roster identity data and reopen the unsafe bind, so it is not a
routine rollback. Email correction/rebinding requires a separately approved,
audited administrative process and is outside A1a.

Selected Auth and student rows are locked for onboarding and checked again
with fresh READ COMMITTED snapshots. An independent managed Auth writer can
insert an identically normalized email after the final check and before
commit. Application-owned locks do not eliminate that phantom. Later own
student reads count all Auth matches again and deny observed ambiguity.
Production Auth uniqueness and OAuth/SSO behavior remain qualification gates.
Synthetic role/JWT tests do not prove a real issued session or actual Google
OAuth sign-in.
