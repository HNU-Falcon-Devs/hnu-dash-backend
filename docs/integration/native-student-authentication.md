# Native Supabase Student Authentication Contract (`DASH-AUTH-IMPLEMENTATION-001`)

This contract defines the authoritative Backend authentication, onboarding, linking, and recovery semantics for HNU DASH Web and Mobile consumers using native Supabase Auth (GoTrue).

## 1. Required Supabase Auth Configuration

| Setting | Value | Reason |
|---|---|---|
| `[auth] enable_signup` (`GOTRUE_DISABLE_SIGNUP`) | `false` (`true`) | Blocks public signups and prevents unrecognized Google OAuth logins from creating accounts. |
| `[auth.email] enable_signup` (`GOTRUE_EXTERNAL_EMAIL_ENABLED`) | `true` | Keeps email/password logins enabled; disabling this breaks password login with `422 email_provider_disabled`. |
| `[auth] enable_manual_linking` (`GOTRUE_SECURITY_MANUAL_LINKING_ENABLED`) | `true` | Enables user-initiated Google identity linking and unlinking. |
| `[auth] minimum_password_length` (`GOTRUE_PASSWORD_MIN_LENGTH`) | `12` | Enforces >= 12-character DASH passwords natively in GoTrue. |
| `[auth.external.google] enabled` | `true` | Enables native Google OIDC linking and login. |

> **Server-side provisioning caveat:** `POST /auth/v1/admin/users` bypasses `before_user_created` hooks in GoTrue v2.197.0. Server-side provisioning handlers must explicitly validate identifier formats, domain policy (`<login_identifier>@id.hnudash.invalid` or verified `@hnu.edu.ph`), and authorization via `can_authorize_account_provisioning_v1` / `service_register_provisioned_account_v1`.

## 2. User-Facing Login Methods

Clients expose **exactly two** login methods:

1. **Student ID + DASH password:** Client submits `{identifier, password}` to a server-side endpoint which calls `service_resolve_login_email_v1(identifier)` (`service_role` only), authenticates against GoTrue `POST /auth/v1/token?grant_type=password` using the resolved `auth_email`, and returns generic invalid-credential errors on lookup or password failure.
2. **Continue with Google:** Client initiates standard GoTrue PKCE OAuth (`signInWithOAuth({ provider: 'google' })`). Unlinked or unprovisioned Google accounts are rejected by GoTrue (`signup_disabled`) without creating any `auth.users` row.

`HNU email + DASH password` is **not** exposed as a user-facing login method.

## 3. Mandatory First-Time Onboarding

- **Students (`account_kind = 'student'`):** Operational access (`public.hnu_verified_user()` and all dependent RLS/RPCs) remains blocked (`false` / `42501`) until **both**:
  1. Initial password is replaced with a >= 12-character password via GoTrue `PUT /auth/v1/user` and confirmed via `public.confirm_password_rotated_v1()`.
  2. A verified `@hnu.edu.ph` Google identity is manually linked (`linkIdentity({ provider: 'google' })`), validated via `public.sync_hnu_identity_link()`, and promoted onto `auth.users.email` (`PUT /auth/v1/admin/users/{uid}`, `email_confirm: true`, preserving exact `auth.users.id` and `encrypted_password`).
- **Non-student officers (`account_kind = 'non_student_officer'`):** Must complete mandatory >= 12-character password replacement (`confirm_password_rotated_v1()`); institutional `@hnu.edu.ph` Google linking is optional.
- **Legacy pre-migration `@hnu.edu.ph` accounts:** Preserved intact with zero UUID or attendance association changes.

## 4. RPC Contract Summary

### Server-Only (`service_role` execute only)

- `public.can_authorize_account_provisioning_v1(p_actor_user_id uuid, p_organization_id uuid default null) -> boolean`
- `public.service_register_provisioned_account_v1(p_user_id, p_account_kind, p_login_identifier, p_display_name, p_student_id, p_actor_user_id, p_organization_id default null) -> jsonb`
- `public.service_resolve_login_email_v1(p_identifier text) -> jsonb | null`
- `public.service_initiate_assisted_recovery_v1(p_target_user_id, p_actor_user_id, p_organization_id default null) -> jsonb` (requires CSPRNG temporary password written in GoTrue first; never reset to predictable masterlist credentials; revokes all `auth.sessions`/`auth.refresh_tokens`, sets `session_valid_after`, and re-arms `must_change_password = true`).

### Authenticated Client RPCs (`authenticated` execute)

- `public.my_dash_account_v1() -> jsonb | null`: Authoritative onboarding & account state (`user_id`, `account_kind`, `login_identifier`, `display_name`, `must_change_password`, `hnu_google_required`, `hnu_linked`, `verified_hnu_email`, `onboarding_complete`, `can_unlink_hnu`, `student`, `organization_roles`, `platform_admin`).
- `public.my_account_identity() -> jsonb`: Preserves exact 5-key Flutter/Web contract (`user_id`, `verified_email`, `student`, `organization_roles`, `platform_admin`).
- `public.confirm_password_rotated_v1() -> jsonb`: Verifies `sha256(auth.users.encrypted_password)` changed from initial/temporary digest before clearing `must_change_password`.
- `public.sync_hnu_identity_link() -> jsonb`: Enforces `must_change_password = false`, exact `@hnu.edu.ph`, `email_verified = true`, and global uniqueness; returns `{status: 'linked' | 'non_hnu_google' | 'unverified_google_email' | 'conflict' | 'not_linked' | 'busy', ...}`.
- `public.can_unlink_hnu_identity() -> jsonb`: Requires active email/password fallback before allowing Google unlink; returns `fallback_email` and `will_gate_student_access`.
- `public.finalize_hnu_unlink() -> jsonb`: Removes `institutional_identities` row after GoTrue unlink and email reversion; re-gates student operational access until re-linked.
- `public.fence_sessions_after_recovery_v1() -> jsonb`: Revokes all other active sessions for `auth.uid()` and advances `session_valid_after` so prior JWTs fail closed immediately.
