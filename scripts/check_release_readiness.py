#!/usr/bin/env python3
"""Read-only controlled-release preflight checker for HNU-DASH Backend.

Runs strictly read-only SELECT queries via psql (with
default_transaction_read_only=on) against the local disposable Supabase
database or an explicit --dsn. Never mutates state and never prints secrets,
signing key bytes, user emails, or personal identifiers.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from typing import Any
from urllib.parse import urlsplit, urlunsplit

DEFAULT_DSN = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"

OWNER_CHECKLIST = [
    "Hosted DB migration apply (including 20261230060000_admin_organization_admission.sql and 20261230180500_operational_exception_corroboration.sql)",
    "Hosted signing key bootstrap in membership_private.signing_keys (operator-only; never commit or print key bytes)",
    "Closed-alpha admission / exit decision: identity_private.admission.alpha_owner, identity_private.alpha_invites, and pgrst.db_pre_request = 'public.check_alpha_request'",
    "Mobile release build with --dart-define=DASH_CLOSED_ALPHA=true (or explicit owner-approved flag)",
    "Physical-device QA: QR camera scan, offline clock/reboot handling, drain, exception corroboration, and reconciliation",
]


def redact_dsn(dsn: str) -> str:
    """Redact credentials if a URI-style DSN is supplied."""
    try:
        parts = urlsplit(dsn)
        if parts.password is None:
            return dsn
        host = parts.hostname or ""
        if parts.port is not None:
            host = f"{host}:{parts.port}"
        netloc = f"{parts.username}:***@{host}" if parts.username else f"***@{host}"
        return urlunsplit((parts.scheme, netloc, parts.path, parts.query, parts.fragment))
    except ValueError:
        return "<redacted-dsn>"


def run_readonly_json(dsn: str, sql: str) -> Any:
    """Execute a single read-only SQL query returning a JSON document."""
    env = os.environ.copy()
    existing_opts = env.get("PGOPTIONS", "").strip()
    ro_opt = "-c default_transaction_read_only=on"
    env["PGOPTIONS"] = f"{existing_opts} {ro_opt}".strip()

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
        "-c",
        sql,
    ]
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "psql failed").strip()
        raise RuntimeError(err)
    raw = proc.stdout.strip()
    if not raw:
        raise RuntimeError("Empty result from read-only query")
    return json.loads(raw)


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
    'reviews_v2_approval_basis_check', EXISTS (
      SELECT 1
      FROM pg_catalog.pg_constraint con
      JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'offline_b1_private'
        AND c.relname = 'reviews_v2'
        AND con.conname = 'reviews_v2_approval_basis_check'
        AND con.contype = 'c'
    ),
    'reviews_v2_allows_operational_categories', EXISTS (
      SELECT 1
      FROM pg_catalog.pg_constraint con
      JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'offline_b1_private'
        AND c.relname = 'reviews_v2'
        AND con.conname = 'reviews_v2_approval_basis_check'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%organizer_observation%'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%event_record%'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%synthetic_organizer_observation%'
        AND pg_catalog.pg_get_constraintdef(con.oid) LIKE '%synthetic_event_record%'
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
  'active_organizations', coalesce((
    SELECT jsonb_agg(
      jsonb_build_object(
        'slug', o.slug,
        'entry_enabled', EXISTS (
          SELECT 1 FROM offline_b1_private.entry_enabled_organizations e
          WHERE e.organization_id = o.id
        ),
        'a2_enabled', EXISTS (
          SELECT 1 FROM offline_b1_private.a2_enabled_organizations a
          WHERE a.organization_id = o.id
        ),
        'population_pairs_count', (
          SELECT count(*)::bigint FROM offline_b1_private.a2_population p
          WHERE p.organization_id = o.id
        ),
        'active_leaders', (
          SELECT count(*)::bigint FROM public.organization_memberships m
          WHERE m.organization_id = o.id AND m.role = 'leader' AND m.active
        ),
        'active_staff', (
          SELECT count(*)::bigint FROM public.organization_memberships m
          WHERE m.organization_id = o.id AND m.role = 'staff' AND m.active
        )
      )
      ORDER BY o.slug
    )
    FROM public.organizations o
    WHERE o.active
  ), '[]'::jsonb),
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
    """Turn raw read-only query snapshot into structured PASS/WARN/FAIL checks."""
    checks: list[dict[str, Any]] = []

    mig = data["migrations"]
    admit_ok = bool(mig["admit_admin_created_org_trigger"])
    basis_ok = bool(mig["reviews_v2_approval_basis_check"]) and bool(
        mig["reviews_v2_allows_operational_categories"]
    )
    if admit_ok and basis_ok:
        checks.append({
            "name": "migrations",
            "status": "PASS",
            "detail": "admit_admin_created_organization trigger and reviews_v2_approval_basis_check (operational + synthetic) present",
        })
    else:
        missing = []
        if not admit_ok:
            missing.append("admit_admin_created_organization trigger")
        if not mig["reviews_v2_approval_basis_check"]:
            missing.append("reviews_v2_approval_basis_check constraint")
        elif not mig["reviews_v2_allows_operational_categories"]:
            missing.append("operational+synthetic categories on reviews_v2_approval_basis_check")
        checks.append({
            "name": "migrations",
            "status": "FAIL",
            "detail": f"Missing: {', '.join(missing)}",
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
        detail = (
            f"mode=closed_alpha, alpha_invites={invite_count}, "
            f"check_alpha_request_fn={hook_fn}, pgrst_hook_configured={hook_cfg}"
        )
        checks.append({"name": "closed_alpha", "status": status, "detail": detail})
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
    if not orgs:
        checks.append({
            "name": "active_organizations",
            "status": "FAIL",
            "detail": "active_count=0 (no active organization found)",
        })
    else:
        not_ready = []
        for org in orgs:
            gaps = []
            if not org["entry_enabled"]:
                gaps.append("entry_enabled=false")
            if not org["a2_enabled"]:
                gaps.append("a2_enabled=false")
            if int(org["population_pairs_count"]) == 0:
                gaps.append("population_pairs=0")
            if int(org["active_leaders"]) == 0:
                gaps.append("active_leaders=0")
            if int(org["active_staff"]) == 0:
                gaps.append("active_staff=0")
            if gaps:
                not_ready.append(f"{org['slug']}({', '.join(gaps)})")
        if not_ready:
            checks.append({
                "name": "active_organizations",
                "status": "WARN",
                "detail": f"active_count={len(orgs)}; incomplete: {'; '.join(not_ready)}",
                "organizations": orgs,
            })
        else:
            checks.append({
                "name": "active_organizations",
                "status": "PASS",
                "detail": f"active_count={len(orgs)}; all active orgs have Entry, A2, population, leader, and staff",
                "organizations": orgs,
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
        help="PostgreSQL connection URI (default: local disposable Supabase DB).",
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
        snapshot = run_readonly_json(args.dsn, PREFLIGHT_SQL)
    except FileNotFoundError:
        print("ERROR: psql binary not found on PATH", file=sys.stderr)
        return 2
    except (RuntimeError, json.JSONDecodeError) as exc:
        print(f"ERROR: read-only preflight query failed ({redact_dsn(args.dsn)}): {exc}", file=sys.stderr)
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
                    "target": redact_dsn(args.dsn),
                    "checks": checks,
                    "owner_authorization_checklist": OWNER_CHECKLIST,
                },
                indent=2,
            )
        )
    else:
        print(f"HNU-DASH Controlled-Release Readiness Preflight ({redact_dsn(args.dsn)})")
        print(f"Overall: {overall}")
        print()
        for check in checks:
            print(f"[{check['status']}] {check['name']}: {check['detail']}")
            if check["name"] == "active_organizations" and check.get("organizations"):
                for org in check["organizations"]:
                    print(
                        "  - "
                        f"{org['slug']}: "
                        f"entry_enabled={org['entry_enabled']} "
                        f"a2_enabled={org['a2_enabled']} "
                        f"population_pairs={org['population_pairs_count']} "
                        f"active_leaders={org['active_leaders']} "
                        f"active_staff={org['active_staff']}"
                    )
        print()
        print("Owner-Authorization Boundary Checklist (not verified automatically):")
        for idx, item in enumerate(OWNER_CHECKLIST, start=1):
            print(f"  {idx}. {item}")

    return 1 if has_fail else 0


if __name__ == "__main__":
    raise SystemExit(main())
