#!/usr/bin/env python3
"""Read-only controlled-release preflight checker for HNU-DASH Backend.

Runs strictly read-only SELECT queries via psql inside an explicit
``BEGIN TRANSACTION READ ONLY; ... ROLLBACK;`` transaction with
``PGOPTIONS=-c default_transaction_read_only=on`` (overwriting caller
``PGOPTIONS`` and rejecting caller-supplied DSN ``options`` parameters).
Rejects command-line DSN passwords; use standard libpq password-file
authentication (``PGPASSFILE``, ``--passfile``, DSN ``passfile``, or
``~/.pgpass``). Restricts targets to local loopback / Unix socket endpoints by
default; remote targets require BOTH --allow-remote and
HNU_DASH_ALLOW_REMOTE_PREFLIGHT=1. Diagnostics are strictly non-identifying
and never print raw psql errors, DSNs, remote hostnames, org slugs, UUIDs,
emails, or signing key material.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import subprocess
import sys
from typing import Any, Mapping
from urllib.parse import parse_qs, urlsplit

DEFAULT_DSN = "postgresql://postgres@127.0.0.1:54322/postgres"
ALLOW_REMOTE_ENV = "HNU_DASH_ALLOW_REMOTE_PREFLIGHT"
PASSWORD_DENIED_ERROR = (
    "dsn_password_denied (use PGPASSFILE, --passfile, passfile, or ~/.pgpass)"
)

OWNER_CHECKLIST = [
    "Owner policy approval required before adding non-synthetic operational exception corroboration categories (approved policy v2 currently accepts synthetic_organizer_observation / synthetic_event_record with ^synthetic:[A-Za-z0-9_-]{1,128}$ references only)",
    "Hosted DB migration apply (including 20261230060000_admin_organization_admission.sql) with verified backup and clean state",
    "Hosted signing key bootstrap in membership_private.signing_keys (operator-only; never commit or print key bytes)",
    "Closed-alpha admission / exit decision: identity_private.admission.alpha_owner, identity_private.alpha_invites, and pgrst.db_pre_request = 'public.check_alpha_request'",
    "Mobile release build with --dart-define=DASH_CLOSED_ALPHA=true (or explicit owner-approved flag)",
    "Physical-device QA: QR camera scan, offline clock/reboot handling, drain, exception review, and reconciliation",
]

_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_CONTROL_OR_SPACE_RE = re.compile(r"[\x00-\x20\x7f]")


class PreflightError(RuntimeError):
    """Classified, non-sensitive preflight error safe to emit on stderr."""


def _is_loopback_ip(value: str) -> bool:
    try:
        return ipaddress.ip_address(value).is_loopback
    except ValueError:
        return False


def _is_loopback_host(value: str) -> bool:
    if value == "":
        return True
    if _CONTROL_OR_SPACE_RE.search(value) or "@" in value:
        return False
    if value.startswith("/"):
        return True
    if value.lower() == "localhost":
        return True
    unbracketed = value[1:-1] if value.startswith("[") and value.endswith("]") else value
    return _is_loopback_ip(unbracketed)


def _split_authority_hosts(netloc: str) -> list[str] | None:
    """Extract all host entries from a URI netloc, handling IPv6 and multi-host."""
    hostport = netloc.rsplit("@", 1)[-1]
    if hostport == "":
        return []
    hosts: list[str] = []
    for item in hostport.split(","):
        if item == "":
            return None
        if item.startswith("["):
            end = item.find("]")
            if end == -1:
                return None
            host = item[1:end]
            rest = item[end + 1 :]
            if rest and (not rest.startswith(":") or not rest[1:].isdigit()):
                return None
            hosts.append(host)
        else:
            if item.count(":") > 1:
                return None
            if ":" in item:
                host, port = item.split(":", 1)
                if not port.isdigit():
                    return None
                hosts.append(host)
            else:
                hosts.append(item)
    return hosts


def _parse_libpq_conninfo(dsn: str) -> dict[str, list[str]] | None:
    """Strictly parse a libpq keyword=value connection string."""
    if not dsn or not dsn.strip():
        return None
    params: dict[str, list[str]] = {}
    i = 0
    n = len(dsn)
    while i < n:
        while i < n and dsn[i].isspace():
            i += 1
        if i >= n:
            break
        key_start = i
        while i < n and dsn[i] not in "= \t\r\n\v\f":
            i += 1
        key = dsn[key_start:i]
        if not _KEY_RE.match(key):
            return None
        while i < n and dsn[i].isspace():
            i += 1
        if i >= n or dsn[i] != "=":
            return None
        i += 1
        while i < n and dsn[i].isspace():
            i += 1
        if i >= n:
            params.setdefault(key, []).append("")
            break
        if dsn[i] == "'":
            i += 1
            chars: list[str] = []
            closed = False
            while i < n:
                ch = dsn[i]
                if ch == "\\":
                    i += 1
                    if i >= n:
                        return None
                    chars.append(dsn[i])
                elif ch == "'":
                    i += 1
                    closed = True
                    break
                else:
                    chars.append(ch)
                i += 1
            if not closed:
                return None
            if i < n and not dsn[i].isspace():
                return None
            params.setdefault(key, []).append("".join(chars))
        else:
            chars = []
            while i < n and not dsn[i].isspace():
                ch = dsn[i]
                if ch == "\\":
                    i += 1
                    if i >= n:
                        return None
                    chars.append(dsn[i])
                elif ch == "'":
                    return None
                else:
                    chars.append(ch)
                i += 1
            params.setdefault(key, []).append("".join(chars))
    if not params:
        return None
    return params


def _extract_target_specs(
    dsn: str, env: Mapping[str, str]
) -> tuple[list[str], list[str], bool, bool, bool] | None:
    """Return (hosts, hostaddrs, uses_service, has_options, has_password) or None."""
    if not dsn or any((ord(ch) < 0x20 and ch != "\t") or ord(ch) == 0x7F for ch in dsn):
        return None

    hosts: list[str] = []
    hostaddrs: list[str] = []
    uses_service = False
    has_options = False
    has_password = False

    if dsn.lower().startswith(("postgresql://", "postgres://")):
        if any(ch.isspace() for ch in dsn):
            return None
        try:
            parts = urlsplit(dsn)
        except ValueError:
            return None
        authority_hosts = _split_authority_hosts(parts.netloc)
        if authority_hosts is None:
            return None
        hosts.extend(authority_hosts)
        if parts.password is not None or (
            "@" in parts.netloc and ":" in parts.netloc.rsplit("@", 1)[0]
        ):
            has_password = True
        query = parse_qs(parts.query, keep_blank_values=True)
        for value in query.get("host", []):
            hosts.extend(value.split(","))
        for value in query.get("hostaddr", []):
            hostaddrs.extend(value.split(","))
        if "service" in query:
            uses_service = True
        if any(k.lower() == "options" for k in query):
            has_options = True
        if any(k.lower() == "password" for k in query):
            has_password = True
    elif "://" in dsn:
        return None
    else:
        params = _parse_libpq_conninfo(dsn)
        if params is None:
            return None
        for value in params.get("host", []):
            hosts.extend(value.split(","))
        for value in params.get("hostaddr", []):
            hostaddrs.extend(value.split(","))
        if "service" in params:
            uses_service = True
        if any(k.lower() == "options" for k in params):
            has_options = True
        if any(k.lower() == "password" for k in params):
            has_password = True

    if not hosts and env.get("PGHOST"):
        hosts.extend(env["PGHOST"].split(","))
    if not hostaddrs and env.get("PGHOSTADDR"):
        hostaddrs.extend(env["PGHOSTADDR"].split(","))
    if env.get("PGSERVICE"):
        uses_service = True

    return hosts, hostaddrs, uses_service, has_options, has_password


def classify_target(
    dsn: str,
    allow_remote: bool = False,
    env: Mapping[str, str] | None = None,
) -> str:
    """Validate target DSN and return 'local_loopback' or 'remote_authorized'.

    Raises PreflightError with a non-sensitive error code if the DSN is
    malformed/ambiguous, supplies connection options, contains an inline
    password, or if a non-loopback target is not doubly authorized.
    """
    effective_env = os.environ if env is None else env
    specs = _extract_target_specs(dsn, effective_env)
    if specs is None:
        raise PreflightError("invalid_target_dsn")

    hosts, hostaddrs, uses_service, has_options, has_password = specs
    if has_options:
        raise PreflightError("unsafe_connection_options")
    if has_password:
        raise PreflightError(PASSWORD_DENIED_ERROR)

    is_loopback = (
        not uses_service
        and all(_is_loopback_host(h) for h in hosts)
        and all(_is_loopback_ip(addr) for addr in hostaddrs)
    )
    if is_loopback:
        return "local_loopback"

    if allow_remote and effective_env.get(ALLOW_REMOTE_ENV) == "1":
        return "remote_authorized"

    raise PreflightError(
        f"remote_target_denied (requires both --allow-remote and {ALLOW_REMOTE_ENV}=1)"
    )


def _validate_passfile(passfile: str | None) -> str | None:
    if passfile is None:
        return None
    if not passfile.strip() or any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in passfile):
        raise PreflightError("invalid_passfile")
    return passfile


def _build_readonly_transaction_sql(sql: str) -> str:
    statement = sql.strip().rstrip(";")
    if not statement:
        raise PreflightError("database_response_invalid")
    return f"BEGIN TRANSACTION READ ONLY;\n{statement};\nROLLBACK;\n"


def run_readonly_json(
    dsn: str,
    sql: str,
    env: Mapping[str, str] | None = None,
    passfile: str | None = None,
) -> Any:
    """Execute a single SQL query inside an explicit read-only transaction."""
    effective_env = os.environ if env is None else env
    specs = _extract_target_specs(dsn, effective_env)
    if specs is None:
        raise PreflightError("invalid_target_dsn")
    if specs[4]:
        raise PreflightError(PASSWORD_DENIED_ERROR)

    run_env = dict(effective_env)
    validated_passfile = _validate_passfile(passfile)
    if validated_passfile is not None:
        run_env["PGPASSFILE"] = validated_passfile
    run_env["PGOPTIONS"] = "-c default_transaction_read_only=on"
    tx_sql = _build_readonly_transaction_sql(sql)

    cmd = [
        "psql",
        dsn,
        "--no-psqlrc",
        "-X",
        "-q",
        "-t",
        "-A",
        "-v",
        "ON_ERROR_STOP=1",
        "-f",
        "-",
    ]
    try:
        proc = subprocess.run(
            cmd,
            env=run_env,
            input=tx_sql,
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError as exc:
        raise PreflightError("psql_not_found") from exc

    if proc.returncode != 0:
        raise PreflightError(f"database_query_failed (exit_code={proc.returncode})")

    raw = proc.stdout.strip()
    if not raw:
        raise PreflightError("database_response_invalid")
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise PreflightError("database_response_invalid") from exc


PREFLIGHT_SQL = r"""
SELECT jsonb_build_object(
  'migrations', jsonb_build_object(
    'admit_admin_created_org_trigger', EXISTS (
      SELECT 1
      FROM pg_catalog.pg_trigger t
      JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public'
        AND c.relname = 'organizations'
        AND t.tgname = 'admit_admin_created_organization'
        AND NOT t.tgisinternal
    ),
    'reviews_v2_approved_synthetic_basis_check', EXISTS (
      SELECT 1
      FROM pg_catalog.pg_constraint con
      JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'offline_b1_private'
        AND c.relname = 'reviews_v2'
        AND con.contype = 'c'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%basis_category%'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%synthetic_organizer_observation%'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%synthetic_event_record%'
        AND pg_catalog.strpos(
          pg_catalog.pg_get_constraintdef(con.oid),
          '^synthetic:[A-Za-z0-9_-]{1,128}$'
        ) > 0
        AND pg_catalog.strpos(
          pg_catalog.pg_get_constraintdef(con.oid),
          '''organizer_observation'''
        ) = 0
        AND pg_catalog.strpos(
          pg_catalog.pg_get_constraintdef(con.oid),
          '''event_record'''
        ) = 0
    )
  ),
  'signing_keys', jsonb_build_object(
    'active_signing_count', (
      SELECT count(*)::bigint FROM membership_private.signing_keys WHERE signing = true
    ),
    'verify_only_count', (
      SELECT count(*)::bigint FROM membership_private.signing_keys WHERE signing = false
    )
  ),
  'closed_alpha', jsonb_build_object(
    'admission_row_count', (
      SELECT count(*)::bigint FROM identity_private.admission
    ),
    'alpha_active', (
      SELECT coalesce(bool_or(alpha_owner IS NOT NULL), false) FROM identity_private.admission
    ),
    'alpha_invite_count', (
      SELECT count(*)::bigint FROM identity_private.alpha_invites
    ),
    'pre_request_function_present', EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'check_alpha_request'
    ),
    'pre_request_configured', EXISTS (
      SELECT 1
      FROM pg_catalog.pg_db_role_setting s
      JOIN pg_catalog.pg_roles r ON r.oid = s.setrole
      WHERE r.rolname = 'authenticator'
        AND s.setdatabase = 0
        AND EXISTS (
          SELECT 1
          FROM unnest(s.setconfig) AS cfg
          WHERE cfg = 'pgrst.db_pre_request=public.check_alpha_request'
        )
    )
  ),
  'platform_admins', jsonb_build_object(
    'count', (SELECT count(*)::bigint FROM public.platform_admins)
  ),
  'active_organizations', (
    WITH org_flags AS (
      SELECT
        EXISTS (
          SELECT 1 FROM offline_b1_private.entry_enabled_organizations e
          WHERE e.organization_id = o.id
        ) AS entry_enabled,
        EXISTS (
          SELECT 1 FROM offline_b1_private.a2_enabled_organizations a
          WHERE a.organization_id = o.id
        ) AS a2_enabled,
        EXISTS (
          SELECT 1 FROM offline_b1_private.a2_population p
          WHERE p.organization_id = o.id
        ) AS populated,
        EXISTS (
          SELECT 1 FROM public.organization_memberships m
          WHERE m.organization_id = o.id AND m.role = 'leader' AND m.active
        ) AS has_leader,
        EXISTS (
          SELECT 1 FROM public.organization_memberships m
          WHERE m.organization_id = o.id AND m.role = 'staff' AND m.active
        ) AS has_staff
      FROM public.organizations o
      WHERE o.active
    )
    SELECT jsonb_build_object(
      'active_count', count(*)::bigint,
      'ready_count', count(*) FILTER (
        WHERE entry_enabled AND a2_enabled AND populated AND has_leader AND has_staff
      )::bigint,
      'incomplete_count', count(*) FILTER (
        WHERE NOT (entry_enabled AND a2_enabled AND populated AND has_leader AND has_staff)
      )::bigint,
      'entry_enabled_count', count(*) FILTER (WHERE entry_enabled)::bigint,
      'a2_enabled_count', count(*) FILTER (WHERE a2_enabled)::bigint,
      'populated_count', count(*) FILTER (WHERE populated)::bigint,
      'with_leader_count', count(*) FILTER (WHERE has_leader)::bigint,
      'with_staff_count', count(*) FILTER (WHERE has_staff)::bigint
    )
    FROM org_flags
  ),
  'students', jsonb_build_object(
    'active_count', (SELECT count(*)::bigint FROM public.students WHERE active),
    'institutional_email_count', (
      SELECT count(*)::bigint FROM public.students
      WHERE active AND institutional_email IS NOT NULL
    )
  )
)::text;
"""


def evaluate_checks(data: dict[str, Any]) -> list[dict[str, Any]]:
    """Turn raw aggregate query snapshot into structured PASS/WARN/FAIL checks."""
    checks: list[dict[str, Any]] = []

    mig = data["migrations"]
    admit_ok = bool(mig["admit_admin_created_org_trigger"])
    basis_ok = bool(mig["reviews_v2_approved_synthetic_basis_check"])
    if admit_ok and basis_ok:
        checks.append({
            "name": "migrations",
            "status": "PASS",
            "detail": (
                "admit_admin_created_organization trigger and approved policy-v2 "
                "synthetic corroboration CHECK constraint present"
            ),
        })
    else:
        missing = []
        if not admit_ok:
            missing.append("admit_admin_created_organization trigger")
        if not basis_ok:
            missing.append("approved policy-v2 synthetic corroboration CHECK constraint")
        checks.append({
            "name": "migrations",
            "status": "FAIL",
            "detail": f"Missing or drifted: {', '.join(missing)}",
        })

    sk = data["signing_keys"]
    active_keys = int(sk["active_signing_count"])
    verify_keys = int(sk["verify_only_count"])
    if active_keys == 1:
        checks.append({
            "name": "signing_keys",
            "status": "PASS",
            "detail": f"active_signing_count=1, verify_only_count={verify_keys}",
        })
    else:
        checks.append({
            "name": "signing_keys",
            "status": "FAIL",
            "detail": f"Expected exactly 1 active signing key, found {active_keys} (verify_only_count={verify_keys})",
        })

    alpha = data["closed_alpha"]
    row_count = int(alpha["admission_row_count"])
    alpha_active = bool(alpha["alpha_active"])
    invite_count = int(alpha["alpha_invite_count"])
    hook_fn = bool(alpha["pre_request_function_present"])
    hook_cfg = bool(alpha["pre_request_configured"])
    if row_count != 1:
        checks.append({
            "name": "closed_alpha",
            "status": "FAIL",
            "detail": f"Expected exactly 1 identity_private.admission row, found {row_count}",
        })
    elif alpha_active:
        status = "PASS" if (invite_count > 0 and hook_fn and hook_cfg) else "WARN"
        checks.append({
            "name": "closed_alpha",
            "status": status,
            "detail": (
                f"mode=closed_alpha, alpha_invites={invite_count}, "
                f"check_alpha_request_fn={hook_fn}, pgrst_hook_configured={hook_cfg}"
            ),
        })
    else:
        checks.append({
            "name": "closed_alpha",
            "status": "WARN",
            "detail": (
                f"mode=open_institutional (alpha_owner IS NULL), alpha_invites={invite_count}, "
                f"check_alpha_request_fn={hook_fn}, pgrst_hook_configured={hook_cfg}"
            ),
        })

    admin_count = int(data["platform_admins"]["count"])
    checks.append({
        "name": "platform_admins",
        "status": "PASS" if admin_count >= 1 else "FAIL",
        "detail": f"count={admin_count}",
    })

    orgs = data["active_organizations"]
    active_count = int(orgs["active_count"])
    ready_count = int(orgs["ready_count"])
    incomplete_count = int(orgs["incomplete_count"])
    entry_count = int(orgs["entry_enabled_count"])
    a2_count = int(orgs["a2_enabled_count"])
    populated_count = int(orgs["populated_count"])
    leader_count = int(orgs["with_leader_count"])
    staff_count = int(orgs["with_staff_count"])
    agg_detail = (
        f"active_count={active_count}, ready_count={ready_count}, "
        f"incomplete_count={incomplete_count}, entry_enabled_count={entry_count}, "
        f"a2_enabled_count={a2_count}, populated_count={populated_count}, "
        f"with_leader_count={leader_count}, with_staff_count={staff_count}"
    )
    if active_count == 0:
        checks.append({
            "name": "active_organizations",
            "status": "FAIL",
            "detail": agg_detail,
            "counts": {
                "active_count": active_count,
                "ready_count": ready_count,
                "incomplete_count": incomplete_count,
                "entry_enabled_count": entry_count,
                "a2_enabled_count": a2_count,
                "populated_count": populated_count,
                "with_leader_count": leader_count,
                "with_staff_count": staff_count,
            },
        })
    else:
        checks.append({
            "name": "active_organizations",
            "status": "PASS" if incomplete_count == 0 else "WARN",
            "detail": agg_detail,
            "counts": {
                "active_count": active_count,
                "ready_count": ready_count,
                "incomplete_count": incomplete_count,
                "entry_enabled_count": entry_count,
                "a2_enabled_count": a2_count,
                "populated_count": populated_count,
                "with_leader_count": leader_count,
                "with_staff_count": staff_count,
            },
        })

    students = data["students"]
    active_students = int(students["active_count"])
    inst_emails = int(students["institutional_email_count"])
    checks.append({
        "name": "students",
        "status": "PASS" if (active_students > 0 and inst_emails > 0) else "WARN",
        "detail": f"active_count={active_students}, institutional_email_count={inst_emails}",
    })

    return checks


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Read-only controlled-release preflight checker for HNU-DASH Backend."
    )
    parser.add_argument(
        "--dsn",
        default=DEFAULT_DSN,
        help=(
            "Passwordless PostgreSQL URI or libpq conninfo string "
            "(local loopback/Unix socket only by default)."
        ),
    )
    parser.add_argument(
        "--passfile",
        default=None,
        help=(
            "Path to a libpq password file (sets PGPASSFILE for psql; "
            "alternatively use PGPASSFILE, DSN passfile=, or ~/.pgpass)."
        ),
    )
    parser.add_argument(
        "--allow-remote",
        action="store_true",
        help=f"Permit a non-loopback target when {ALLOW_REMOTE_ENV}=1 is also set.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit structured JSON report instead of human-readable text.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        passfile = _validate_passfile(args.passfile)
        target_class = classify_target(args.dsn, allow_remote=args.allow_remote)
        snapshot = run_readonly_json(args.dsn, PREFLIGHT_SQL, passfile=passfile)
    except PreflightError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    checks = evaluate_checks(snapshot)
    has_fail = any(c["status"] == "FAIL" for c in checks)
    has_warn = any(c["status"] == "WARN" for c in checks)
    overall = "FAIL" if has_fail else ("WARN" if has_warn else "PASS")

    if args.json:
        print(
            json.dumps(
                {
                    "overall": overall,
                    "target_class": target_class,
                    "checks": checks,
                    "owner_authorization_checklist": OWNER_CHECKLIST,
                },
                indent=2,
            )
        )
    else:
        print(f"HNU-DASH Controlled-Release Readiness Preflight (target_class={target_class})")
        print(f"Overall: {overall}")
        print()
        for check in checks:
            print(f"[{check['status']}] {check['name']}: {check['detail']}")
        print()
        print("Owner-Authorization Boundary Checklist (not verified automatically):")
        for idx, item in enumerate(OWNER_CHECKLIST, start=1):
            print(f"  {idx}. {item}")

    return 1 if has_fail else 0


if __name__ == "__main__":
    raise SystemExit(main())
