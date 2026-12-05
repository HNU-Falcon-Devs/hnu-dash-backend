# Migrations

Use `npm run supabase -- migration new <name>` from the repository root after the schema change is agreed. Review the generated SQL, then apply it to a fresh local database with `npm run supabase -- db reset` and check it with `npm run supabase -- db lint`. Keep domain migrations here; the web repository does not own copies.

- `20261205133800_attendance_obligations.sql` — A2 additive synthetic-only obligation-aware event setup and immutable assessment; policy-2 evidence unchanged, separate default-off gate; historical records version 1 with null assessment. See [A2 contract](../../docs/integration/attendance-obligations-a2.md).
