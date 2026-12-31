# Native Supabase Student Authentication Contract (`DASH-AUTH-IMPLEMENTATION-001` — R3)

Authoritative Backend authentication, onboarding, existing-account transition, lifecycle, and consumer-compatibility contract for HNU DASH using native Supabase Auth (GoTrue).

## 1. Required Supabase Auth Configuration

| Setting | Value | Reason |
|---|---|---|
| `[auth] enable_signup` (`GOTRUE_DISABLE_SIGNUP`) | `false` (`true`) | Blocks public signups and prevents unrecognized Google OAuth logins from creating accounts. |
| `[auth.email] enable_signup` (`GOTRUE_EXTERNAL_EMAIL_ENABLED`) | `true` | Keeps email/password logins enabled; setting `false` breaks password login with `422 email_provider_disabled`. |
| `[auth] enable_manual_linking` (`GOTRUE_SECURITY_MANUAL_LINKING_ENABLED`) | `true` | Enables user-initiated Google identity linking and unlinking. |
| `[auth] minimum_password_length` (`GOTRUE_PASSWORD_MIN_LENGTH`) | `12` | Enforces >= 12-character DASH passwords natively in GoTrue. |
| `[auth.external.google] enabled` | `true` | Enables native Google OIDC linking and login. |

> **Server-side provisioning caveat:** `POST /auth/v1/admin/users` bypasses `before_user_created` hooks in GoTrue v2.197.0. Server-side provisioning handlers must explicitly validate identifier formats, domain policy (`<student_id>@id.hnudash.invalid` or verified `@hnu.edu.ph`), rate limits, and authorization via `can_authorize_account_provisioning_v1` / `service_register_provisioned_account_v1`.

## 2. Student-Only Identity, Derived Organization Membership & Two-Method Login Policy (R3 / AUTH-R1-01 / AUTH-R1-02 / AUTH-R2-01 / AUTH-R2-02)

- **One authoritative institutional student masterlist (`public.students`):** Every DASH account represents an actual student bound to an active `public.students` row. Organization Heads and Staff are students holding explicit `public.organization_memberships` roles. No separate organization CSV, duplicate student directory, extra account type, or new application role is introduced.
- **Derived organization membership (`offline_b1_private.a2_population`):** An organization's student members are derived automatically from active `public.students` rows matching the organization's configured `(program_code, year_level)` pairs in `offline_b1_private.a2_population` (`identity_private.student_in_org_population` / `identity_private.user_in_org_population`), reflecting semester roster updates automatically.
  - **Organization population configuration (`set_organization_population_v2`):** Platform Admin **and** the respective active eligible Organization Head may configure an organization's population. Non-Platform-Admin Heads must keep their own student `(program_code, year_level)` cohort inside any non-empty population; Staff and foreign Heads remain denied (`42501`).
  - **Organization-specific Staff appointment candidate selection (AUTH-R2-01):** `public.list_staff_appointment_candidates_v1(p_organization_id, p_search, p_limit, p_offset)` provides Web and Mobile with a searchable, paginated list of verified active students in that organization's configured population who are not currently active officers or leaders in that organization (exposing `inactive_staff_revision` for safe reactivation of previously revoked Staff). Unconfigured organizations return `total = 0`.
  - **Organization-scoped provisioning & assisted recovery (AUTH-R1-01 / AUTH-R2-02):** An Organization Head (non-Platform Admin) may provision (`service_register_provisioned_account_v1`) or initiate assisted recovery (`service_initiate_assisted_recovery_v1`) exclusively for students currently in their own organization's configured population. Former members are **strictly outside** the former organization's assisted-recovery scope even if a stale `organization_memberships` row has not yet been revoked. Unconfigured populations fail closed (`42501`).
  - **Organization Head Staff appointment, reactivation, invitations & revocation (AUTH-R1-02 / AUTH-R2-02):** Staff appointments require explicit management action. `assign_head_staff`, `update_head_staff(p_active = true)`, `issue_staff_invitation`, and Head-issued `activate_staff_invitations` enforce that the target is a verified student member of that organization's configured population. Both Platform Admin (`update_org_member`) and respective Heads (`update_head_staff(p_active = false)`) may revoke Staff status, including for former members. Annual officer succession follows explicit manual turnover (no automatic expiration or renewal).
  - **Leaving an organization (`identity_private.is_org_officer_eligible`, AUTH-R2-02):** When a student's masterlist cohort leaves an organization's configured population, the student immediately loses officer eligibility in that organization (`can_manage_org`, `can_view_org`, `organization_roles`, `list_assigned_events_v2`, `lock_offline_staff`, `assign_event_staff_v2`, `list_staff_candidates_v1(p_purpose = 'event')`, and Head invitation authority) while retaining their otherwise eligible DASH account and preserving all historical attendance, frozen rosters, audit attribution, and outstanding attendance evidence.
  - **Platform Admin authority preserved:** Platform Admins retain platform-wide management authority across provisioning, assisted recovery, `assign_verified_org_member`, `update_org_member`, Platform Admin-issued invitations, and `set_organization_population_v2`.
  - **Membership != Staff != Event Assignment:** Derived organization membership alone grants zero Staff privileges; organization Staff appointment alone grants zero event scanning access until explicitly assigned per event via `assign_event_staff` / `assign_event_staff_v2`.
- **Reconciliation of R1/R2 review findings:**
  - `AUTH-R1-01` (R1 -> R2): Bound non-Platform-Admin Head account provisioning and assisted recovery to the organization's derived `a2_population` membership (tightened in R3 so former members are strictly outside former-org assisted-recovery scope).
  - `AUTH-R1-02` (R1 -> R2): Bound Head Staff appointment (`assign_head_staff`), Staff reactivation (`update_head_staff(p_active = true)`), and Head Staff invitations (`issue_staff_invitation` / `activate_staff_invitations`) to the organization's derived `a2_population` membership while preserving Platform Admin authority and separate event-specific Staff assignment.
  - `AUTH-R2-01` (R2 -> R3): Added `list_staff_appointment_candidates_v1` for Web/Mobile candidate selection from the single authoritative student masterlist intersected with `a2_population`, and enabled respective Organization Heads to configure `set_organization_population_v2`.
  - `AUTH-R2-02` (R2 -> R3): Enforced immediate officer-eligibility loss via `identity_private.is_org_officer_eligible` and strict former-member exclusion from former-org assisted recovery while preserving DASH accounts and historical attendance/audit records; executed previously deferred runtime regression suites against an isolated disposable local stack.
- **Exactly two user-facing login methods:**
  1. **Student ID + DASH password** (resolved server-side via `service_resolve_login_email_v1` with generic credential error responses).
  2. **Continue with Google** (using the student's previously linked and verified `@hnu.edu.ph` account via standard GoTrue PKCE OAuth).
- `HNU email + DASH password` is **not** exposed as a user-facing login method.

## 3. Closed-Alpha Compatible Mandatory Onboarding (R2)

Required sequence (works identically in open mode and under active closed alpha `identity_private.admission.alpha_owner IS NOT NULL`):

1. Authorized administrator (Platform Admin or scoped active Organization Head) provisions the student (`POST /auth/v1/admin/users` + `service_register_provisioned_account_v1`).
2. Student logs in using Student ID and initial masterlist-derived password.
3. Student replaces their initial password with one of at least 12 characters (`PUT /auth/v1/user` + `confirm_password_rotated_v1()`).
4. Student links and verifies their `@hnu.edu.ph` Google account (`linkIdentity({ provider: 'google' })` -> `sync_hnu_identity_link()` -> server promotes `auth.users.email` to the verified `@hnu.edu.ph` with `email_confirm: true`, preserving the exact `auth.users.id` UUID and `encrypted_password`).
5. `public.hnu_verified_user()` becomes `true`, unlocking normal authorized DASH operations (zero automatic roles granted).

During steps 2–4, `public.check_alpha_request()` permits onboarding calls via `identity_private.is_onboarding_eligible(auth.uid())`, while **every operational RPC and RLS policy** remains gated by `public.hnu_verified_user() = false`. Unprovisioned or revoked legacy callers remain blocked with `42501 Account not eligible`.

## 4. Existing Account Continuity & Exception Process (R1)

- Pre-migration `@hnu.edu.ph` accounts retain their exact `auth.users.id` UUID, `public.profiles`, `public.organization_memberships`, attendance records, and audit attribution.
- **`public.service_list_legacy_account_exceptions_v1(p_actor_user_id, p_limit, p_offset)`** (`service_role` only, Platform Admin required) classifies non-transitioned `auth.users` into:
  - `ready_linked_profile`: existing `profiles.student_id` points to an active `public.students` row.
  - `missing_student_id`: explicit exception requiring out-of-band Platform Admin verification before supplying exact `(p_user_id, p_student_id)`.
  - `inactive_student_record`: bound student is inactive in `public.students`.
  - `ambiguous_or_unconfirmed`: unconfirmed, deleted, banned, or duplicate email; blocked until resolved.
- **`public.service_transition_existing_account_v1(p_user_id, p_student_id, p_actor_user_id)`** (`service_role` only, Platform Admin required):
  - Reconciles legacy accounts strictly against the official `public.students` masterlist; never merges accounts based on matching names or email strings.
  - Fails closed (`23505`) on already-transitioned accounts, conflicting `profiles.student_id`, student IDs bound to another `user_id`, or conflicting masterlist/Auth/Google `@hnu.edu.ph` emails.
  - **Mandatory password replacement always enforced (Owner Lifecycle Decision):** Revokes existing `auth.sessions`/`auth.refresh_tokens`, advances `session_valid_after`, and sets `must_change_password = true` with no bypass parameter. (For passwordless Google-only legacy accounts, the server sets a single-use CSPRNG temporary password first.)
  - Automatically preserves an existing unique verified `@hnu.edu.ph` Google identity into `identity_private.institutional_identities` and activates Student ID login on the exact existing UUID.

## 5. RPC Contract Summary

### Server-Only (`service_role` execute only)

- `public.can_authorize_account_provisioning_v1(p_actor_user_id uuid, p_organization_id uuid default null) -> boolean`
- `public.service_register_provisioned_account_v1(p_user_id uuid, p_login_identifier text, p_student_id text, p_actor_user_id uuid, p_organization_id uuid default null) -> jsonb`
- `public.service_transition_existing_account_v1(p_user_id uuid, p_student_id text, p_actor_user_id uuid) -> jsonb`
- `public.service_list_legacy_account_exceptions_v1(p_actor_user_id uuid, p_limit integer default 100, p_offset integer default 0) -> jsonb`
- `public.service_resolve_login_email_v1(p_identifier text) -> jsonb | null`
- `public.service_initiate_assisted_recovery_v1(p_target_user_id uuid, p_actor_user_id uuid, p_organization_id uuid default null) -> jsonb` (requires CSPRNG temporary password written in GoTrue first; never reset to predictable credentials; revokes all `auth.sessions`/`auth.refresh_tokens`, advances `session_valid_after`, and re-arms `must_change_password = true`).

### Authenticated Client RPCs (`authenticated` execute)

- `public.my_dash_account_v1() -> jsonb | null`: Authoritative onboarding & account state (`user_id`, `account_kind`, `login_identifier`, `display_name`, `must_change_password`, `hnu_google_required`, `hnu_linked`, `verified_hnu_email`, `onboarding_step`, `onboarding_complete`, `can_unlink_hnu`, `student`, `organization_roles`, `platform_admin`).
- `public.my_account_identity() -> jsonb`: Preserves exact 5-key Flutter/Web contract (`user_id`, `verified_email`, `student`, `organization_roles`, `platform_admin`).
- `public.confirm_password_rotated_v1() -> jsonb`: Verifies password hash changed before clearing `must_change_password`; idempotent on retry (`replayed: true`).
- `public.sync_hnu_identity_link() -> jsonb`: Requires `must_change_password = false`, exact `@hnu.edu.ph`, `email_verified = true`, and global uniqueness; idempotent on retry.
- `public.can_unlink_hnu_identity() -> jsonb`: Requires active email/password fallback; returns `google_identity_id`, `fallback_email`, and `will_gate_student_access`.
- `public.finalize_hnu_unlink() -> jsonb`: Removes `institutional_identities` after GoTrue unlink and email reversion; re-gates operational access until re-linked.
- `public.fence_sessions_after_recovery_v1() -> jsonb`: Revokes all other sessions for `auth.uid()` and advances `session_valid_after` so prior JWTs fail closed immediately.
- `public.list_staff_appointment_candidates_v1(p_organization_id uuid, p_search text default null, p_limit integer default 100, p_offset integer default 0) -> jsonb`: Authorized for Platform Admin and respective active eligible Organization Heads; returns `{organization_id, total, items: [{user_id, student_id, full_name, program_code, year_level, verified_email, inactive_staff_revision}]}` derived strictly from active `public.students` ∩ `offline_b1_private.a2_population` ∩ verified `public.profiles`.
- `public.set_organization_population_v2(p_organization_id uuid, p_pairs jsonb) -> jsonb`: Authorized for Platform Admin and respective active eligible Organization Heads (non-Platform-Admin Heads must retain their own student cohort in non-empty populations).

## 6. Phase 5 Web & Mobile Compatibility Requirements (R5)

### Web (`hnu-dash-web` @ `f414895b` / `a0bd37f0`; prior `b16cdc85` superseded)

1. **Remove public registration** (`/register`) and replace `dash_verified_user()` calls from `b16cdc85` (`src/lib/auth.ts:61,98`) with `my_dash_account_v1()` + `hnu_verified_user()`.
2. **Update `parseDashAccount` (`src/lib/account-identity.ts`)** to parse the exact 14-key `my_dash_account_v1()` payload (`onboarding_step`: `'change_password' | 'link_hnu_google' | 'complete' | 'inactive_student' | 'ineligible'`).
3. **Update `parseIdentity` (`src/lib/account-identity.ts:28,66`)** so operational routes require `onboarding_complete` (and do not break if an email-promotion step is pending retry).
4. **Server-side Student ID login route:** Calls `service_resolve_login_email_v1` (`service_role` server-only), authenticates via GoTrue `grant_type=password`, enforces rate limiting, and returns identical generic credential errors on unknown ID or bad password.
5. **Mandatory two-step onboarding UI:** Gate authenticated sessions with `onboarding_step = 'change_password'` (12+ char password + `confirm_password_rotated_v1()`) followed by `onboarding_step = 'link_hnu_google'` (`linkIdentity({ provider: 'google' })` + `sync_hnu_identity_link()` + server email promotion to verified `@hnu.edu.ph`). Handle `non_hnu_google` / `unverified_google_email` / `conflict` with automatic unlink rollback (`DELETE /auth/v1/user/identities/{id}`).
6. **Unlink & recovery:** Call `can_unlink_hnu_identity()`, warn that unlinking re-gates student operational access (`will_gate_student_access: true`), revert `auth.users.email` to `fallback_email`, then call `finalize_hnu_unlink()`. Call `fence_sessions_after_recovery_v1()` immediately after recovery password update.
7. **Roster import & self-invite checks:** Allow optional `institutional_email` in `src/app/roster/import/roster-csv.ts:56,80` (using existing 4-field `import_students`), and compare self-invite guards (`src/features/officer-invitations/actions.ts:81`, `src/app/organizations/[id]/actions.ts:36`) against `verified_hnu_email` / `user_id`.

### Mobile (`hnu-dash-mobile` @ `e6574e09` / `e3338ba3`)

1. **Preserve SQLCipher v5 and offline guarantees untouched:** `PRAGMA user_version = 5`, `staff_user_id` UUID store keying (`lib/secure_attendance_store.dart:319-468`), blocked-claim non-starvation (`e3338ba3`), and all untouched `offline_v2` / `entry_v2` / `offline_roster_metadata` RPC contracts remain unchanged. Session-fencing `42501` responses preserve owner-scoped local SQLCipher rows.
2. **Exact 5-key `my_account_identity()` preserved:** Under student-only enforcement (R3), every onboarded officer returns non-null `@hnu.edu.ph` `verified_email` and non-null `student`, maintaining compatibility with `lib/account_identity.dart:20-45`.
3. **Add Student ID login & onboarding check:** Route Student ID + password login through the server-side Web/Edge login endpoint (never ship `service_role` in Mobile), check `my_dash_account_v1()` on sign-in, and enforce mandatory onboarding (`change_password` -> `link_hnu_google`) before enabling officer workspace / scanning.
4. **Update Google-only copy & invitation pre-gate:** Update `lib/staff_invitations.dart:31-56` to check linked verified `@hnu.edu.ph` identity rather than assuming pre-link `user.email` equality, and update sign-in/error copy (`lib/staff_workspace.dart:542-569`, `lib/ui/sign_in_view.dart:155`, `lib/ui/dash_drawer.dart:347`, `lib/ui/account_sheet.dart:9`).

## 7. Owner-Approved Account Lifecycle & Historical Attribution Policy (R3 / R6)

The following account lifecycle rules are owner-approved and enforced in R3 (permanent deletion and anonymization remain explicitly deferred):

- **Graduated or inactive students** (`public.students.active = false`) lose normal DASH access immediately (`is_verified_account()` and `is_onboarding_eligible()` return `false`).
- **Legacy accounts** must be reconciled against the official `public.students` masterlist via `service_list_legacy_account_exceptions_v1` / `service_transition_existing_account_v1`, with **mandatory password replacement** always enforced and **no permanent non-student exceptions**.
- **Annual officer succession** follows explicit manual turnover (`update_head_staff` / `update_org_member`), not automatic expiration or renewal.
- **Permanent deletion and anonymization** remain deferred; destructive deletes remain blocked by `ON DELETE RESTRICT`.

| Lifecycle Event | Supported Mechanism | Operational Effect | Historical Attribution & Retention |
|---|---|---|---|
| **Graduated / inactive student** | Set `public.students.active = false` | Excluded from future `a2_candidate` rosters; `is_verified_account()` and `is_onboarding_eligible()` return `false` (blocks new operational access). | Preserves `profiles`, `event_roster`, `attendance_records`, `offline_scans`, `a42_decisions`, and audit trails via `ON DELETE RESTRICT`. |
| **Student leaves organization** | Masterlist `(program_code, year_level)` update + explicit `organization_memberships.active = false` / `revoke_event_staff` | Immediately loses officer eligibility (`is_org_officer_eligible() = false`) and leaves former org's assisted-recovery scope, while retaining eligible DASH account. | Preserves `granted_by`, `assigned_by`, `recorded_by`, frozen rosters, attendance history, preparation receipts, and `membership_private` history. |
| **Organization role removal** | Revisioned membership update (`active = false`) | Invalidates prior Head tenure revisions (`head_revision`) and pending invitations from lost authority. | Retains immutable `membership_private` attempt records and event creation/finalization attribution. |
| **Account suspension & recovery** | Set `account_security.suspended_at` + `auth.users.banned_until` + revoke `auth.sessions` / `auth.refresh_tokens` | Fails closed on all onboarding and operational RPCs immediately; prior JWTs fenced via `session_valid_after`. | Re-enablement clears `suspended_at`/`banned_until`; password recovery uses verified `@hnu.edu.ph` email or authorized CSPRNG assisted recovery with forced rotation. |
| **Historical attendance & audit retention** | Append-only audit tables (`account_lifecycle_audit`, `event_finalization_audit`, `a42_decisions`, `a43_corrections`, `a44_settlements`, `offline_scans`) | Immutable via triggers and `ON DELETE RESTRICT` foreign keys. | Full actor UUID and student ID attribution remains verifiable across academic terms. |
| **Permanent account deletion limitations** | Intentionally blocked by `ON DELETE RESTRICT` across `profiles`, `account_security`, `institutional_identities`, `account_lifecycle_audit`, `event_staff`, `event_creation_receipts`, and attendance tables | `DELETE FROM auth.users` fails rather than silently cascading or orphaning attendance history. | Requires separate owner-approved retention/anonymization specification before any erasure workflow may be built. |
