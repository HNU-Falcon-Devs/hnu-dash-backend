"""Unit tests for scripts/check_release_readiness.py (no live DB required)."""

from __future__ import annotations

import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import check_release_readiness as cr  # noqa: E402


def _make_snapshot(
    *,
    admit_trigger: bool = True,
    approved_basis: bool = True,
    active_keys: int = 1,
    verify_keys: int = 0,
    admission_rows: int = 1,
    alpha_active: bool = True,
    invite_count: int = 2,
    hook_fn: bool = True,
    hook_cfg: bool = True,
    admin_count: int = 1,
    orgs: dict[str, int] | None = None,
    active_students: int = 10,
    inst_emails: int = 10,
) -> dict:
    return {
        "migrations": {
            "admit_admin_created_org_trigger": admit_trigger,
            "reviews_v2_approved_synthetic_basis_check": approved_basis,
        },
        "signing_keys": {
            "active_signing_count": active_keys,
            "verify_only_count": verify_keys,
        },
        "closed_alpha": {
            "admission_row_count": admission_rows,
            "alpha_active": alpha_active,
            "alpha_invite_count": invite_count,
            "pre_request_function_present": hook_fn,
            "pre_request_configured": hook_cfg,
        },
        "platform_admins": {"count": admin_count},
        "active_organizations": orgs
        if orgs is not None
        else {
            "active_count": 2,
            "ready_count": 2,
            "incomplete_count": 0,
            "entry_enabled_count": 2,
            "a2_enabled_count": 2,
            "populated_count": 2,
            "with_leader_count": 2,
            "with_staff_count": 2,
        },
        "students": {
            "active_count": active_students,
            "institutional_email_count": inst_emails,
        },
    }


class TargetRestrictionTests(unittest.TestCase):
    def test_loopback_uris_and_libpq_permitted(self) -> None:
        cases = [
            "postgresql://postgres@127.0.0.1:54322/postgres",
            "postgresql://postgres@127.0.0.1:54322/postgres?passfile=/tmp/dash.pgpass",
            "postgres://postgres@localhost:5432/postgres",
            "postgresql://postgres@[::1]:54322/postgres",
            "postgresql:///postgres",
            "postgresql:///postgres?host=/var/run/postgresql",
            "postgresql:///postgres?hostaddr=127.0.0.1",
            "host=127.0.0.1 port=54322 dbname=postgres user=postgres",
            "host=127.0.0.1 port=54322 dbname=postgres user=postgres passfile=/tmp/dash.pgpass",
            "host=localhost dbname=postgres",
            "host='::1' dbname=postgres",
            "host='/var/run/postgresql' dbname=postgres",
            "hostaddr=127.0.0.1 dbname=postgres",
            "dbname=postgres",
        ]
        for dsn in cases:
            with self.subTest(dsn=dsn):
                self.assertEqual(
                    cr.classify_target(dsn, allow_remote=False, env={}),
                    "local_loopback",
                )

    def test_remote_targets_rejected_without_both_gates(self) -> None:
        remote_cases = [
            ("postgresql://user@db.example.supabase.co:5432/postgres", {}),
            ("POSTGRESQL://user@db.example.supabase.co:5432/postgres", {}),
            ("host=db.example.supabase.co port=5432 dbname=postgres", {}),
            ("hostaddr=203.0.113.10 dbname=postgres", {}),
            ("postgresql://127.0.0.1,db.example.supabase.co:5432/postgres", {}),
            ("postgresql:///postgres?host=db.example.supabase.co", {}),
            ("postgresql:///postgres?hostaddr=10.0.0.5", {}),
            ("postgresql:///postgres?service=prod", {}),
            ("service=prod", {}),
            ("dbname=postgres", {"PGHOST": "db.example.supabase.co"}),
            ("dbname=postgres", {"PGHOSTADDR": "198.51.100.7"}),
            ("dbname=postgres", {"PGSERVICE": "prod"}),
        ]
        for dsn, env in remote_cases:
            with self.subTest(dsn=dsn, env=env):
                with self.assertRaises(cr.PreflightError) as ctx:
                    cr.classify_target(dsn, allow_remote=False, env=env)
                self.assertIn("remote_target_denied", str(ctx.exception))

                with self.assertRaises(cr.PreflightError):
                    cr.classify_target(dsn, allow_remote=True, env=env)

                env_with_flag = dict(env)
                env_with_flag[cr.ALLOW_REMOTE_ENV] = "1"
                with self.assertRaises(cr.PreflightError):
                    cr.classify_target(dsn, allow_remote=False, env=env_with_flag)

                self.assertEqual(
                    cr.classify_target(dsn, allow_remote=True, env=env_with_flag),
                    "remote_authorized",
                )

    def test_malformed_or_ambiguous_dsns_fail_closed(self) -> None:
        bad_cases = [
            "",
            "   ",
            "db.example.supabase.co",
            "http://127.0.0.1:5432/postgres",
            "host='unterminated dbname=postgres",
            "postgresql://[::1:5432/postgres",
            "postgresql://127.0.0.1:notaport/postgres",
            "host=127.0.0.1 trailingtoken",
            "postgresql://127.0.0.1/postgres\n",
            "host='127.0.0.1\x01' dbname=postgres",
        ]
        env_remote = {cr.ALLOW_REMOTE_ENV: "1"}
        for dsn in bad_cases:
            with self.subTest(dsn=dsn):
                with self.assertRaises(cr.PreflightError) as ctx:
                    cr.classify_target(dsn, allow_remote=True, env=env_remote)
                self.assertEqual(str(ctx.exception), "invalid_target_dsn")

    def test_main_rejects_remote_without_leaking_hostname_or_secret(self) -> None:
        secret_dsn = "postgresql://admin@db.tenant-prod.supabase.co:5432/postgres"
        stderr = io.StringIO()
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = cr.main(["--dsn", secret_dsn])
        self.assertEqual(code, 2)
        combined = stdout.getvalue() + stderr.getvalue()
        self.assertIn("remote_target_denied", combined)
        self.assertNotIn("db.tenant-prod.supabase.co", combined)
        self.assertNotIn("admin", combined)

    def test_password_bearing_dsns_rejected_without_leaking_credentials(self) -> None:
        self.assertEqual(
            cr.classify_target(cr.DEFAULT_DSN, allow_remote=False, env={}),
            "local_loopback",
        )
        password_cases = [
            ("postgresql://postgres:postgres@127.0.0.1:54322/postgres", False, {}),
            ("postgres://user:Sup3rS3cret!@localhost:5432/postgres", False, {}),
            ("postgresql://:Sup3rS3cret!@127.0.0.1:54322/postgres", False, {}),
            ("postgresql://postgres:@127.0.0.1:54322/postgres", False, {}),
            ("postgresql://user:p@ss@127.0.0.1:54322/postgres", False, {}),
            (
                "postgresql://user:Sup3rS3cret!@db.example.supabase.co:5432/postgres",
                True,
                {cr.ALLOW_REMOTE_ENV: "1"},
            ),
            ("postgresql://postgres@127.0.0.1:54322/postgres?password=Sup3rS3cret!", False, {}),
            ("postgresql://postgres@127.0.0.1:54322/postgres?PASSWORD=Sup3rS3cret!", False, {}),
            ("postgresql://postgres@127.0.0.1:54322/postgres?password=", False, {}),
            ("host=127.0.0.1 port=54322 dbname=postgres user=postgres password=Sup3rS3cret!", False, {}),
            ("host=127.0.0.1 dbname=postgres password='my secret'", False, {}),
            ("host=127.0.0.1 dbname=postgres PASSWORD=Sup3rS3cret!", False, {}),
            ("host=127.0.0.1 dbname=postgres password=", False, {}),
        ]
        for dsn, allow_remote, env in password_cases:
            with self.subTest(dsn=dsn, allow_remote=allow_remote):
                with self.assertRaises(cr.PreflightError) as ctx:
                    cr.classify_target(dsn, allow_remote=allow_remote, env=env)
                self.assertIn("dsn_password_denied", str(ctx.exception))

        for bad_dsn in (
            "postgresql://admin:Sup3rS3cret!@127.0.0.1:54322/postgres",
            "host=127.0.0.1 dbname=postgres user=admin password=Sup3rS3cret!",
        ):
            with self.subTest(cli_dsn=bad_dsn):
                stderr = io.StringIO()
                stdout = io.StringIO()
                with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                    code = cr.main(["--dsn", bad_dsn])
                self.assertEqual(code, 2)
                combined = stdout.getvalue() + stderr.getvalue()
                self.assertIn("dsn_password_denied", combined)
                for leak in ("Sup3rS3cret", "admin", "127.0.0.1"):
                    self.assertNotIn(leak, combined)

    def test_connection_options_override_rejected_without_leaking_secrets(self) -> None:
        cases = [
            ("postgresql://127.0.0.1:54322/postgres?options=-c%20default_transaction_read_only%3Doff", False, {}),
            ("postgresql://127.0.0.1:54322/postgres?OPTIONS=-c%20default_transaction_read_only%3Doff", True, {cr.ALLOW_REMOTE_ENV: "1"}),
            ("host=127.0.0.1 dbname=postgres options='-c default_transaction_read_only=off'", False, {}),
            ("postgresql://admin:Sup3rS3cret!@db.example.supabase.co:5432/postgres?options=-c%20default_transaction_read_only%3Doff", True, {cr.ALLOW_REMOTE_ENV: "1"}),
        ]
        for dsn, allow_remote, env in cases:
            with self.subTest(dsn=dsn, allow_remote=allow_remote):
                with self.assertRaises(cr.PreflightError) as ctx:
                    cr.classify_target(dsn, allow_remote=allow_remote, env=env)
                self.assertEqual(str(ctx.exception), "unsafe_connection_options")

        secret_dsn = (
            "postgresql://admin:Sup3rS3cret!@127.0.0.1:54322/postgres"
            "?options=-c%20default_transaction_read_only%3Doff"
        )
        stderr = io.StringIO()
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = cr.main(["--dsn", secret_dsn])
        self.assertEqual(code, 2)
        combined = stdout.getvalue() + stderr.getvalue()
        self.assertIn("unsafe_connection_options", combined)
        for leak in ("Sup3rS3cret", "admin", "default_transaction_read_only", "127.0.0.1"):
            self.assertNotIn(leak, combined)


class ConfidentialityAndEvaluationTests(unittest.TestCase):
    def test_preflight_sql_omits_org_identifiers_and_enforces_approved_policy(self) -> None:
        self.assertNotIn("o.slug", cr.PREFLIGHT_SQL)
        self.assertNotIn("o.name", cr.PREFLIGHT_SQL)
        self.assertIn("synthetic_organizer_observation", cr.PREFLIGHT_SQL)
        self.assertIn("synthetic_event_record", cr.PREFLIGHT_SQL)
        self.assertIn("^synthetic:[A-Za-z0-9_-]{1,128}$", cr.PREFLIGHT_SQL)
        self.assertIn("'''organizer_observation'''", cr.PREFLIGHT_SQL)
        self.assertIn("'''event_record'''", cr.PREFLIGHT_SQL)

    def test_sanitizes_psql_error_and_enforces_readonly_option(self) -> None:
        fake_proc = subprocess.CompletedProcess(
            args=["psql"],
            returncode=2,
            stdout="leak_stdout_token",
            stderr="FATAL: password authentication failed for user secret_user at db.secret.internal",
        )
        with mock.patch.object(cr.subprocess, "run", return_value=fake_proc) as run_mock:
            stderr = io.StringIO()
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                code = cr.main(["--dsn", "postgresql://127.0.0.1:54322/postgres"])
        self.assertEqual(code, 2)
        called_env = run_mock.call_args.kwargs["env"]
        self.assertIn("default_transaction_read_only=on", called_env["PGOPTIONS"])
        combined = stdout.getvalue() + stderr.getvalue()
        self.assertIn("database_query_failed (exit_code=2)", combined)
        for leak in ("secret_user", "db.secret.internal", "password", "leak_stdout_token"):
            self.assertNotIn(leak, combined)

    def test_run_readonly_json_enforces_explicit_readonly_tx_rollback_and_sanitizes_pgoptions(
        self,
    ) -> None:
        fake_proc = subprocess.CompletedProcess(
            args=["psql"],
            returncode=0,
            stdout='{"ok": true}\n',
            stderr="",
        )
        sql = "SELECT jsonb_build_object('ok', true)::text;"
        dsn = "postgresql://127.0.0.1:54322/postgres"
        with mock.patch.object(cr.subprocess, "run", return_value=fake_proc) as run_mock:
            result = cr.run_readonly_json(
                dsn,
                sql,
                env={"PGOPTIONS": "-c default_transaction_read_only=off"},
            )
        self.assertEqual(result, {"ok": True})
        called_cmd = run_mock.call_args.args[0]
        called_kwargs = run_mock.call_args.kwargs
        self.assertEqual(
            called_kwargs["env"]["PGOPTIONS"],
            "-c default_transaction_read_only=on",
        )
        self.assertIn("-v", called_cmd)
        self.assertIn("ON_ERROR_STOP=1", called_cmd)
        self.assertIn("-f", called_cmd)
        self.assertIn("-", called_cmd)
        self.assertNotIn("-c", called_cmd)
        called_input = called_kwargs["input"]
        self.assertTrue(called_input.startswith("BEGIN TRANSACTION READ ONLY;\n"))
        self.assertIn("SELECT jsonb_build_object('ok', true)::text;", called_input)
        self.assertTrue(called_input.endswith("\nROLLBACK;\n"))

        with mock.patch.object(cr.subprocess, "run") as run_mock:
            with self.assertRaises(cr.PreflightError) as ctx:
                cr.run_readonly_json(
                    "postgresql://127.0.0.1:54322/postgres?options=-c%20default_transaction_read_only%3Doff",
                    sql,
                )
        self.assertEqual(str(ctx.exception), "unsafe_connection_options")
        run_mock.assert_not_called()

    def test_readonly_transaction_sql_error_and_invalid_json_handling(self) -> None:
        dsn = "postgresql://127.0.0.1:54322/postgres"
        err_proc = subprocess.CompletedProcess(
            args=["psql"],
            returncode=3,
            stdout="",
            stderr="ERROR: cannot execute INSERT in a read-only transaction\nDETAIL: secret_row",
        )
        with mock.patch.object(cr.subprocess, "run", return_value=err_proc):
            with self.assertRaises(cr.PreflightError) as ctx:
                cr.run_readonly_json(dsn, "INSERT INTO public.organizations VALUES (default);")
        self.assertEqual(str(ctx.exception), "database_query_failed (exit_code=3)")
        self.assertNotIn("secret_row", str(ctx.exception))

        for bad_stdout in ("not-json", ""):
            with self.subTest(stdout=bad_stdout):
                bad_proc = subprocess.CompletedProcess(
                    args=["psql"],
                    returncode=0,
                    stdout=bad_stdout,
                    stderr="",
                )
                with mock.patch.object(cr.subprocess, "run", return_value=bad_proc):
                    with self.assertRaises(cr.PreflightError) as ctx:
                        cr.run_readonly_json(dsn, "SELECT '{}'::text;")
                self.assertEqual(str(ctx.exception), "database_response_invalid")

    def test_passfile_and_pgpassfile_authentication_and_direct_password_guard(self) -> None:
        with mock.patch.object(cr.subprocess, "run") as run_mock:
            with self.assertRaises(cr.PreflightError) as ctx:
                cr.run_readonly_json(
                    "postgresql://postgres:Sup3rS3cret!@127.0.0.1:54322/postgres",
                    "SELECT '{}'::text;",
                )
        self.assertIn("dsn_password_denied", str(ctx.exception))
        run_mock.assert_not_called()

        fake_proc = subprocess.CompletedProcess(
            args=["psql"],
            returncode=0,
            stdout=json.dumps(_make_snapshot()) + "\n",
            stderr="",
        )
        with mock.patch.object(cr.subprocess, "run", return_value=fake_proc) as run_mock:
            result = cr.run_readonly_json(
                "postgresql://postgres@127.0.0.1:54322/postgres",
                "SELECT '{}'::text;",
                env={"PGPASSFILE": "/tmp/custom.pgpass"},
            )
        self.assertIsInstance(result, dict)
        called_env = run_mock.call_args.kwargs["env"]
        self.assertEqual(called_env["PGPASSFILE"], "/tmp/custom.pgpass")
        self.assertEqual(called_env["PGOPTIONS"], "-c default_transaction_read_only=on")
        self.assertTrue(
            run_mock.call_args.kwargs["input"].startswith("BEGIN TRANSACTION READ ONLY;\n")
        )
        self.assertTrue(run_mock.call_args.kwargs["input"].endswith("\nROLLBACK;\n"))

        with mock.patch.object(cr.subprocess, "run", return_value=fake_proc) as run_mock:
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                code = cr.main([
                    "--dsn",
                    "postgresql://postgres@127.0.0.1:54322/postgres",
                    "--passfile",
                    "/tmp/cli.pgpass",
                    "--json",
                ])
        self.assertEqual(code, 0)
        called_cmd = run_mock.call_args.args[0]
        called_env = run_mock.call_args.kwargs["env"]
        self.assertEqual(called_env["PGPASSFILE"], "/tmp/cli.pgpass")
        self.assertNotIn("password", " ".join(called_cmd).lower())

        for bad_passfile in ("", "   ", "/tmp/bad\n.pgpass"):
            with self.subTest(passfile=bad_passfile):
                stderr = io.StringIO()
                with mock.patch.object(cr.subprocess, "run") as run_mock:
                    with contextlib.redirect_stderr(stderr):
                        code = cr.main([
                            "--dsn",
                            "postgresql://postgres@127.0.0.1:54322/postgres",
                            "--passfile",
                            bad_passfile,
                        ])
                self.assertEqual(code, 2)
                self.assertIn("invalid_passfile", stderr.getvalue())
                run_mock.assert_not_called()

    def test_run_readonly_json_rejects_malformed_password_bearing_dsns_fail_closed(
        self,
    ) -> None:
        malformed_cases = [
            "postgresql://admin:Sup3rS3cret!@127.0.0.1:notaport/postgres",
            "postgresql://admin:Sup3rS3cret!@127.0.0.1:54322/postgres\n",
            "host='unterminated user=admin password=Sup3rS3cret! dbname=postgres",
            "host=127.0.0.1 user=admin password=Sup3rS3cret! trailingtoken",
        ]
        for bad_dsn in malformed_cases:
            with self.subTest(dsn=bad_dsn):
                with mock.patch.object(cr.subprocess, "run") as run_mock:
                    with self.assertRaises(cr.PreflightError) as ctx:
                        cr.run_readonly_json(bad_dsn, "SELECT '{}'::text;")
                self.assertEqual(str(ctx.exception), "invalid_target_dsn")
                run_mock.assert_not_called()
                err_msg = str(ctx.exception)
                for leak in ("Sup3rS3cret", "admin", "127.0.0.1", "password"):
                    self.assertNotIn(leak, err_msg)

    def test_run_readonly_json_enforces_target_authorization_fail_closed(self) -> None:
        denied_cases = [
            ("postgresql://user@db.example.supabase.co:5432/postgres", False, {}),
            ("host=db.example.supabase.co port=5432 dbname=postgres", False, {}),
            ("hostaddr=203.0.113.10 dbname=postgres", False, {}),
            ("postgresql:///postgres?hostaddr=10.0.0.5", False, {}),
            ("service=prod", False, {}),
            ("postgresql:///postgres?service=prod", False, {}),
            ("dbname=postgres", False, {"PGHOST": "db.example.supabase.co"}),
            ("dbname=postgres", False, {"PGHOSTADDR": "198.51.100.7"}),
            ("dbname=postgres", False, {"PGSERVICE": "prod"}),
            (
                "postgresql://postgres@127.0.0.1:54322/postgres",
                False,
                {"PGHOSTADDR": "198.51.100.7"},
            ),
            (
                "postgresql://postgres@127.0.0.1:54322/postgres",
                False,
                {"PGSERVICE": "prod"},
            ),
            ("postgresql://user@db.example.supabase.co:5432/postgres", True, {}),
            (
                "postgresql://user@db.example.supabase.co:5432/postgres",
                False,
                {cr.ALLOW_REMOTE_ENV: "1"},
            ),
        ]
        for dsn, allow_remote, env in denied_cases:
            with self.subTest(dsn=dsn, allow_remote=allow_remote, env=env):
                with mock.patch.object(cr.subprocess, "run") as run_mock:
                    with self.assertRaises(cr.PreflightError) as ctx:
                        cr.run_readonly_json(
                            dsn,
                            "SELECT '{}'::text;",
                            env=env,
                            allow_remote=allow_remote,
                        )
                self.assertIn("remote_target_denied", str(ctx.exception))
                run_mock.assert_not_called()
                for leak in (
                    "db.example.supabase.co",
                    "203.0.113.10",
                    "10.0.0.5",
                    "198.51.100.7",
                    "prod",
                ):
                    self.assertNotIn(leak, str(ctx.exception))

        fake_proc = subprocess.CompletedProcess(
            args=["psql"],
            returncode=0,
            stdout=json.dumps(_make_snapshot()) + "\n",
            stderr="",
        )
        remote_dsn = "postgresql://user@db.example.supabase.co:5432/postgres"
        with mock.patch.object(cr.subprocess, "run", return_value=fake_proc) as run_mock:
            result = cr.run_readonly_json(
                remote_dsn,
                "SELECT '{}'::text;",
                env={cr.ALLOW_REMOTE_ENV: "1"},
                allow_remote=True,
            )
        self.assertIsInstance(result, dict)
        run_mock.assert_called_once()
        self.assertEqual(
            run_mock.call_args.kwargs["env"]["PGOPTIONS"],
            "-c default_transaction_read_only=on",
        )
        self.assertTrue(
            run_mock.call_args.kwargs["input"].startswith("BEGIN TRANSACTION READ ONLY;\n")
        )
        self.assertTrue(run_mock.call_args.kwargs["input"].endswith("\nROLLBACK;\n"))

        with mock.patch.dict(cr.os.environ, {cr.ALLOW_REMOTE_ENV: "1"}, clear=False):
            with mock.patch.object(cr.subprocess, "run", return_value=fake_proc) as run_mock:
                stdout = io.StringIO()
                with contextlib.redirect_stdout(stdout):
                    code = cr.main([
                        "--dsn",
                        remote_dsn,
                        "--allow-remote",
                        "--json",
                    ])
        self.assertEqual(code, 0)
        run_mock.assert_called_once()
        payload = json.loads(stdout.getvalue())
        self.assertEqual(payload["target_class"], "remote_authorized")
        self.assertEqual(payload["overall"], "PASS")

    def test_json_and_text_output_contain_aggregate_counts_only(self) -> None:
        snap = _make_snapshot()
        with mock.patch.object(cr, "run_readonly_json", return_value=snap):
            json_out = io.StringIO()
            with contextlib.redirect_stdout(json_out):
                code = cr.main(["--json"])
        self.assertEqual(code, 0)
        payload = json.loads(json_out.getvalue())
        self.assertEqual(payload["overall"], "PASS")
        self.assertEqual(payload["target_class"], "local_loopback")
        self.assertNotIn("target", payload)
        self.assertNotIn("organizations", payload)
        org_check = next(c for c in payload["checks"] if c["name"] == "active_organizations")
        self.assertEqual(org_check["status"], "PASS")
        self.assertEqual(org_check["counts"]["active_count"], 2)
        self.assertEqual(org_check["counts"]["ready_count"], 2)
        self.assertNotIn("slug", json_out.getvalue())
        self.assertIn("owner policy approval", json_out.getvalue().lower())

        with mock.patch.object(cr, "run_readonly_json", return_value=snap):
            text_out = io.StringIO()
            with contextlib.redirect_stdout(text_out):
                code = cr.main([])
        self.assertEqual(code, 0)
        text = text_out.getvalue()
        self.assertIn("target_class=local_loopback", text)
        self.assertIn("ready_count=2", text)
        self.assertNotIn("127.0.0.1", text)
        self.assertNotIn("slug", text.lower())

    def test_warn_and_fail_states(self) -> None:
        warn_snap = _make_snapshot(
            alpha_active=False,
            orgs={
                "active_count": 3,
                "ready_count": 2,
                "incomplete_count": 1,
                "entry_enabled_count": 3,
                "a2_enabled_count": 2,
                "populated_count": 2,
                "with_leader_count": 3,
                "with_staff_count": 2,
            },
            active_students=0,
            inst_emails=0,
        )
        checks = {c["name"]: c for c in cr.evaluate_checks(warn_snap)}
        self.assertEqual(checks["closed_alpha"]["status"], "WARN")
        self.assertEqual(checks["active_organizations"]["status"], "WARN")
        self.assertEqual(checks["students"]["status"], "WARN")

        fail_snap = _make_snapshot(
            admit_trigger=False,
            approved_basis=False,
            active_keys=0,
            admission_rows=0,
            admin_count=0,
            orgs={
                "active_count": 0,
                "ready_count": 0,
                "incomplete_count": 0,
                "entry_enabled_count": 0,
                "a2_enabled_count": 0,
                "populated_count": 0,
                "with_leader_count": 0,
                "with_staff_count": 0,
            },
        )
        with mock.patch.object(cr, "run_readonly_json", return_value=fail_snap):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = cr.main(["--json"])
        self.assertEqual(code, 1)
        payload = json.loads(out.getvalue())
        self.assertEqual(payload["overall"], "FAIL")
        by_name = {c["name"]: c for c in payload["checks"]}
        self.assertEqual(by_name["migrations"]["status"], "FAIL")
        self.assertEqual(by_name["signing_keys"]["status"], "FAIL")
        self.assertEqual(by_name["closed_alpha"]["status"], "FAIL")
        self.assertEqual(by_name["platform_admins"]["status"], "FAIL")
        self.assertEqual(by_name["active_organizations"]["status"], "FAIL")


if __name__ == "__main__":
    unittest.main()
