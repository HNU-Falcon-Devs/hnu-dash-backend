# Controlled-release preflight checker

[check_release_readiness.py](../../scripts/check_release_readiness.py) provides a
strictly read-only preflight check for local disposable HNU-DASH databases and
explicitly authorized remote release checks.

## Policy boundary

Approved offline-first policy v2 (`offline_b1_private.reviews_v2` and
`public.review_offline_capture_v2`) accepts **synthetic** exception
corroboration categories only:

* `synthetic_organizer_observation`
* `synthetic_event_record`
* Reference format: `^synthetic:[A-Za-z0-9_-]{1,128}$`

Non-synthetic operational exception corroboration categories are **not**
enabled in this revision and require explicit owner policy approval before any
forward migration introduces them.

## Target restrictions

* Command-line DSNs must not contain inline passwords. URI userinfo passwords
  (`user:pass@`), URI `?password=...` parameters, and libpq `password=...`
  parameters are rejected fail-closed with exit code `2`
  (`dsn_password_denied`). Use standard libpq password-file authentication via
  `PGPASSFILE`, `--passfile`, DSN `passfile=...`, or `~/.pgpass`
  (`chmod 0600`).
* Every query executes inside an explicit
  `BEGIN TRANSACTION READ ONLY; ... ROLLBACK;` block via `psql -f -` with
  `ON_ERROR_STOP=1` and `PGOPTIONS=-c default_transaction_read_only=on`
  (overwriting any caller `PGOPTIONS`). Caller-supplied DSN `options`
  parameters are rejected fail-closed with exit code `2`
  (`unsafe_connection_options`).
* By default, only local loopback and Unix socket targets are permitted
  (`127.0.0.1`, `localhost`, `::1`, or empty/Unix socket path, with no remote
  `hostaddr`, `service`, `PGHOST`, `PGHOSTADDR`, or `PGSERVICE`).
* Unparseable, ambiguous, or multi-host DSNs with any non-loopback entry fail
  closed with exit code `2`.
* Non-loopback targets are rejected with exit code `2` unless **both**
  `--allow-remote` and `HNU_DASH_ALLOW_REMOTE_PREFLIGHT=1` are explicitly set.

## Diagnostic confidentiality

* Output reports `target_class` (`local_loopback` or `remote_authorized`) rather
  than raw DSNs, credentials, or remote hostnames.
* Organization readiness is emitted as **aggregate counts only** (`active_count`,
  `ready_count`, `incomplete_count`, `entry_enabled_count`, `a2_enabled_count`,
  `populated_count`, `with_leader_count`, `with_staff_count`). No organization
  slugs, names, UUIDs, user emails, or signing key identifiers/bytes are emitted.
* `psql` failures are mapped to classified error codes (`psql_not_found`,
  `database_query_failed (exit_code=N)`, `database_response_invalid`) without
  printing raw `psql` stdout or stderr.

## Usage

```bash
# Default local disposable Supabase database (passwordless DSN; uses libpq passfile/PGPASSFILE if required)
python3 scripts/check_release_readiness.py

# Explicit libpq password file (chmod 0600)
PGPASSFILE=/path/to/dash.pgpass python3 scripts/check_release_readiness.py
python3 scripts/check_release_readiness.py --passfile /path/to/dash.pgpass

# Machine-readable JSON output
python3 scripts/check_release_readiness.py --json
```

Exit codes: `0` when no check fails (`PASS` or `WARN`), `1` when any check
reports `FAIL`, and `2` for rejected targets, missing `psql`, or database/parse
errors.

## Verification

Unit tests cover DSN parsing, loopback enforcement, dual-gate remote opt-in,
aggregate readiness evaluation, approved-policy migration checks, and diagnostic
confidentiality:

```bash
python3 -m unittest discover -s tests -v
```
