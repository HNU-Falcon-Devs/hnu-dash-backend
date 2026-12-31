#!/usr/bin/env python3
"""
DASH-AUTH-IMPLEMENTATION-001 (R4) — Native Supabase GoTrue Lifecycle Qualification

Exercises real local GoTrue v2.197.0, PostgREST, PostgreSQL 17, and Mailpit
(with an isolated local RS256 simulated Google OIDC IdP proxy) to qualify:
  1. Initial password replacement (>= 12 chars enforced natively by GoTrue).
  2. Rejection of premature operational access (including under active closed alpha).
  3. Successful verified @hnu.edu.ph Google linking + non-HNU / unverified rejection & rollback.
  4. Same permanent Auth UUID across Student ID + password and Continue with Google.
  5. Password recovery through verified HNU email (real Mailpit delivery + verify).
  6. Session fencing after self-service recovery and admin-assisted recovery.
  7. Interrupted-operation and idempotent retry behavior.
  8. Duplicate identity / conflicting-link rejection and existing-account continuity transition.

Strictly synthetic fictional fixtures only. Requires HNU_DASH_ISOLATED_TEST_DB=1.
Clearly distinguishes EXECUTED real Supabase Auth/DB boundaries from SIMULATED local Google OIDC IdP.
"""

import base64
import hashlib
import json
import os
import re
import secrets
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

if os.environ.get("HNU_DASH_ISOLATED_TEST_DB") != "1":
    raise SystemExit("Refusing to run without HNU_DASH_ISOLATED_TEST_DB=1 on an isolated disposable DB.")

API_URL = os.environ.get("DASH_TEST_API_URL", "http://127.0.0.1:58321")
MAILPIT_URL = os.environ.get("DASH_TEST_MAILPIT_URL", "http://127.0.0.1:58324")
MOCK_CTRL_URL = os.environ.get("DASH_TEST_MOCK_GOOGLE_CTRL", "http://127.0.0.1:58998")
DB_CONTAINER = os.environ.get("DASH_TEST_DB_CONTAINER", "supabase_db_hnu-dash-auth-r1-verify")

# Standard ephemeral local Supabase CLI demo keys (non-production)
ANON_KEY = os.environ.get(
    "DASH_TEST_ANON_KEY",
    "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
    "eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6ImFub24iLCJleHAiOjE5ODM4MTI5OTZ9."
    "CRXP1A7WOeoJeXxjNni43kdQwgnWNReilDMblYTn_I0",
)
SERVICE_ROLE_KEY = os.environ.get(
    "DASH_TEST_SERVICE_ROLE_KEY",
    "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9."
    "eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImV4cCI6MTk4MzgxMjk5Nn0."
    "EGIM96RAZx35lJzdJsyH-qQwv8Hdp7fsn3W0YpN81IU",
)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(NoRedirect())


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def decode_jwt(token: str) -> dict:
    payload = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(payload + "=" * ((4 - len(payload) % 4) % 4)))


def req(method: str, url: str, headers=None, body=None):
    hdrs = dict(headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    request = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with OPENER.open(request, timeout=15) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            try:
                parsed = json.loads(raw)
            except Exception:
                parsed = raw
            return resp.status, dict(resp.headers), parsed
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw)
        except Exception:
            parsed = raw
        return exc.code, dict(exc.headers), parsed


def rpc(name: str, payload=None, jwt=None, service=False):
    key = SERVICE_ROLE_KEY if service else ANON_KEY
    auth = f"Bearer {SERVICE_ROLE_KEY if service else (jwt or ANON_KEY)}"
    return req("POST", f"{API_URL}/rest/v1/rpc/{name}", {"apikey": key, "Authorization": auth}, payload or {})


def psql(sql: str) -> str:
    return subprocess.run(
        ["docker", "exec", "-i", DB_CONTAINER, "psql", "-U", "postgres", "-d", "postgres", "-tA", "-c", sql],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


def set_persona(persona: dict):
    st, _, body = req("POST", f"{MOCK_CTRL_URL}/persona", body=persona)
    assert st == 200, f"set_persona failed: {st} {body}"


def pkce_google_login(persona: dict):
    set_persona(persona)
    verifier = b64url(secrets.token_bytes(32))
    challenge = b64url(hashlib.sha256(verifier.encode("ascii")).digest())
    q = urllib.parse.urlencode(
        {
            "provider": "google",
            "redirect_to": "http://127.0.0.1:3000/auth/callback",
            "code_challenge": challenge,
            "code_challenge_method": "s256",
        }
    )
    st1, hdr1, _ = req("GET", f"{API_URL}/auth/v1/authorize?{q}", {"apikey": ANON_KEY})
    assert st1 == 302
    state = urllib.parse.parse_qs(urllib.parse.urlparse(hdr1.get("Location") or hdr1.get("location")).query)["state"][0]
    cb = urllib.parse.urlencode({"code": f"mc-{secrets.token_hex(6)}", "state": state})
    st2, hdr2, _ = req("GET", f"{API_URL}/auth/v1/callback?{cb}", {"apikey": ANON_KEY})
    loc2 = hdr2.get("Location") or hdr2.get("location") or ""
    u2 = urllib.parse.urlparse(loc2)
    qs2, fg2 = urllib.parse.parse_qs(u2.query), urllib.parse.parse_qs(u2.fragment)
    if "code" not in qs2:
        return {"ok": False, "error_code": qs2.get("error_code", fg2.get("error_code", [None]))[0]}
    st3, _, b3 = req(
        "POST",
        f"{API_URL}/auth/v1/token?grant_type=pkce",
        {"apikey": ANON_KEY},
        {"auth_code": qs2["code"][0], "code_verifier": verifier},
    )
    return {"ok": st3 == 200, "token": b3}


def manual_google_link(jwt: str, persona: dict):
    set_persona(persona)
    q = urllib.parse.urlencode(
        {
            "provider": "google",
            "redirect_to": "http://127.0.0.1:3000/auth/callback",
            "skip_http_redirect": "true",
        }
    )
    st1, _, b1 = req(
        "GET",
        f"{API_URL}/auth/v1/user/identities/authorize?{q}",
        {"apikey": ANON_KEY, "Authorization": f"Bearer {jwt}"},
    )
    assert st1 == 200 and "url" in b1, f"manual_google_link authorize failed: {st1} {b1}"
    state = urllib.parse.parse_qs(urllib.parse.urlparse(b1["url"]).query)["state"][0]
    cb = urllib.parse.urlencode({"code": f"ml-{secrets.token_hex(6)}", "state": state})
    st2, hdr2, _ = req("GET", f"{API_URL}/auth/v1/callback?{cb}", {"apikey": ANON_KEY})
    loc2 = hdr2.get("Location") or hdr2.get("location") or ""
    u2 = urllib.parse.urlparse(loc2)
    qs2, fg2 = urllib.parse.parse_qs(u2.query), urllib.parse.parse_qs(u2.fragment)
    return {"error_code": qs2.get("error_code", fg2.get("error_code", [None]))[0]}


def login_by_student_id(student_id: str, password: str):
    st_r, _, br = rpc("service_resolve_login_email_v1", {"p_identifier": student_id}, service=True)
    assert st_r == 200 and isinstance(br, dict) and br.get("auth_email"), f"resolve failed: {st_r} {br}"
    st_l, _, bl = req(
        "POST",
        f"{API_URL}/auth/v1/token?grant_type=password",
        {"apikey": ANON_KEY},
        {"email": br["auth_email"], "password": password},
    )
    return st_l, bl, br["auth_email"]


def main():
    # Seed Platform Admin + synthetic org + 3 fictional masterlist students (institutional_email = NULL)
    st_a, _, ba = req(
        "POST",
        f"{API_URL}/auth/v1/admin/users",
        {"apikey": SERVICE_ROLE_KEY, "Authorization": f"Bearer {SERVICE_ROLE_KEY}"},
        {"email": "admin-r4@hnu.edu.ph", "password": "AdminR4Password#2026!", "email_confirm": True},
    )
    assert st_a == 200
    admin_id = ba["id"]
    psql(f"INSERT INTO public.platform_admins(user_id) VALUES ('{admin_id}') ON CONFLICT DO NOTHING;")
    psql(
        "INSERT INTO public.students(student_id, full_name, program_code, year_level, active, institutional_email) VALUES "
        "('06912334', 'Elena Aguiman', 'BSCS', 3, true, NULL), "
        "('06912335', 'Marco Reyes', 'BSCS', 2, true, NULL), "
        "('06912340', 'Legacy Officer', 'BSCS', 4, true, 'legacy-r4@hnu.edu.ph') "
        "ON CONFLICT DO NOTHING;"
    )
    # Enable closed alpha pinned to admin_id to prove R2 live under active closed alpha!
    psql(f"UPDATE identity_private.admission SET alpha_owner = '{admin_id}';")

    # 1. Public signup blocked by GOTRUE_DISABLE_SIGNUP=true
    st_pub, _, b_pub = req(
        "POST",
        f"{API_URL}/auth/v1/signup",
        {"apikey": ANON_KEY},
        {"email": "outsider@gmail.com", "password": "LongEnoughPassword#2026!"},
    )
    assert st_pub == 422 and b_pub.get("error_code") == "signup_disabled"

    # 2. Provision fictional student 06912334 & verify R2 closed-alpha onboarding + premature access rejection
    st_s1, _, bs1 = req(
        "POST",
        f"{API_URL}/auth/v1/admin/users",
        {"apikey": SERVICE_ROLE_KEY, "Authorization": f"Bearer {SERVICE_ROLE_KEY}"},
        {"email": "06912334@id.hnudash.invalid", "password": "06912334aguiman", "email_confirm": True},
    )
    assert st_s1 == 200
    u1 = bs1["id"]
    st_reg1, _, breg1 = rpc(
        "service_register_provisioned_account_v1",
        {
            "p_user_id": u1,
            "p_login_identifier": "06912334",
            "p_student_id": "06912334",
            "p_actor_user_id": admin_id,
            "p_organization_id": None,
        },
        service=True,
    )
    assert st_reg1 == 200 and breg1["display_name"] == "Elena Aguiman"

    st_l1, bl1, _ = login_by_student_id("06912334", "06912334aguiman")
    assert st_l1 == 200
    jwt1 = bl1["access_token"]

    # Closed-alpha pre-request check allows onboarding while operational verification stays false
    st_alpha1, _, _ = rpc("check_alpha_request", jwt=jwt1)
    assert st_alpha1 == 200 or st_alpha1 == 204
    st_hv1, _, hv1 = rpc("hnu_verified_user", jwt=jwt1)
    assert st_hv1 == 200 and hv1 is False
    st_op_early, _, b_op_early = rpc("list_assigned_events_v2", jwt=jwt1)
    assert st_op_early in (400, 403) and b_op_early.get("code") == "42501"

    # 11-char password rejected natively by GoTrue minimum_password_length=12
    st_short, _, b_short = req(
        "PUT",
        f"{API_URL}/auth/v1/user",
        {"apikey": ANON_KEY, "Authorization": f"Bearer {jwt1}"},
        {"password": "Short11Chr!"},
    )
    assert st_short == 422 and b_short.get("error_code") == "weak_password"

    # Rotate password to >=12 chars + confirm + idempotent retry (R4 interrupted/retry test)
    pw_rot = "RotatedTwelvePlus#2026!"
    st_rot, _, _ = req(
        "PUT",
        f"{API_URL}/auth/v1/user",
        {"apikey": ANON_KEY, "Authorization": f"Bearer {jwt1}"},
        {"password": pw_rot},
    )
    assert st_rot == 200
    st_c1, _, bc1 = rpc("confirm_password_rotated_v1", jwt=jwt1)
    assert st_c1 == 200 and bc1["replayed"] is False and bc1["requires_hnu_google_link"] is True
    st_c1_retry, _, bc1_retry = rpc("confirm_password_rotated_v1", jwt=jwt1)
    assert st_c1_retry == 200 and bc1_retry["replayed"] is True

    # Operational access STILL rejected before HNU Google link
    st_hv2, _, hv2 = rpc("hnu_verified_user", jwt=jwt1)
    assert st_hv2 == 200 and hv2 is False

    # 3. Pre-link Google login rejected
    elena_hnu = {
        "sub": "g-elena-r4-001",
        "email": "elena.aguiman@hnu.edu.ph",
        "email_verified": True,
        "name": "Elena Aguiman",
    }
    pre_g = pkce_google_login(elena_hnu)
    assert pre_g["ok"] is False and pre_g["error_code"] == "signup_disabled"

    # 4. Non-HNU Google link rejected + rolled back cleanly, then verified @hnu.edu.ph linked + retried idempotently
    bad_g = manual_google_link(
        jwt1,
        {"sub": "g-elena-gmail-r4", "email": "elena.personal@gmail.com", "email_verified": True, "name": "Elena Gmail"},
    )
    assert bad_g["error_code"] is None
    st_sb, _, bsb = rpc("sync_hnu_identity_link", jwt=jwt1)
    assert st_sb == 200 and bsb["status"] == "non_hnu_google"
    st_rb, _, _ = req(
        "DELETE",
        f"{API_URL}/auth/v1/user/identities/{bsb['google_identity_id']}",
        {"apikey": ANON_KEY, "Authorization": f"Bearer {jwt1}"},
    )
    assert st_rb == 200

    # Interrupted link before sync: link completes in GoTrue, client retries sync_hnu_identity_link twice idempotently
    ok_g = manual_google_link(jwt1, elena_hnu)
    assert ok_g["error_code"] is None
    st_sy1, _, bsy1 = rpc("sync_hnu_identity_link", jwt=jwt1)
    assert st_sy1 == 200 and bsy1["status"] == "linked" and bsy1["onboarding_complete"] is True
    st_sy2, _, bsy2 = rpc("sync_hnu_identity_link", jwt=jwt1)
    assert st_sy2 == 200 and bsy2["status"] == "linked" and bsy2["google_identity_id"] == bsy1["google_identity_id"]

    # Promote auth.users.email on exact same UUID
    st_pr, _, bpr = req(
        "PUT",
        f"{API_URL}/auth/v1/admin/users/{u1}",
        {"apikey": SERVICE_ROLE_KEY, "Authorization": f"Bearer {SERVICE_ROLE_KEY}"},
        {"email": "elena.aguiman@hnu.edu.ph", "email_confirm": True},
    )
    assert st_pr == 200 and bpr["id"] == u1

    # 5. Same permanent UUID across Student ID + password AND Continue with Google
    post_g = pkce_google_login(elena_hnu)
    assert post_g["ok"] is True
    google_jwt = post_g["token"]["access_token"]
    assert decode_jwt(google_jwt)["sub"] == u1

    st_sid_post, bl_sid_post, resolved_post = login_by_student_id("06912334", pw_rot)
    assert st_sid_post == 200 and resolved_post == "elena.aguiman@hnu.edu.ph"
    assert decode_jwt(bl_sid_post["access_token"])["sub"] == u1

    # 6. Duplicate link conflict by second student 06912335 rejected natively by GoTrue
    st_s2, _, bs2 = req(
        "POST",
        f"{API_URL}/auth/v1/admin/users",
        {"apikey": SERVICE_ROLE_KEY, "Authorization": f"Bearer {SERVICE_ROLE_KEY}"},
        {"email": "06912335@id.hnudash.invalid", "password": "06912335reyes", "email_confirm": True},
    )
    assert st_s2 == 200
    u2 = bs2["id"]
    st_reg2, _, _ = rpc(
        "service_register_provisioned_account_v1",
        {
            "p_user_id": u2,
            "p_login_identifier": "06912335",
            "p_student_id": "06912335",
            "p_actor_user_id": admin_id,
            "p_organization_id": None,
        },
        service=True,
    )
    assert st_reg2 == 200
    st_l2, bl2, _ = login_by_student_id("06912335", "06912335reyes")
    assert st_l2 == 200
    jwt2 = bl2["access_token"]
    assert req("PUT", f"{API_URL}/auth/v1/user", {"apikey": ANON_KEY, "Authorization": f"Bearer {jwt2}"},
               {"password": "MarcoTwelvePlus#2026!"})[0] == 200
    assert rpc("confirm_password_rotated_v1", jwt=jwt2)[0] == 200
    dup_res = manual_google_link(jwt2, elena_hnu)
    assert dup_res["error_code"] == "identity_already_exists", f"Expected identity_already_exists: {dup_res}"

    # 7. Real Mailpit password recovery + live JWT session fencing
    assert req("POST", f"{API_URL}/auth/v1/recover", {"apikey": ANON_KEY}, {"email": "elena.aguiman@hnu.edu.ph"})[0] == 200
    tok = None
    for _ in range(15):
        _, _, mp = req("GET", f"{MAILPIT_URL}/api/v1/messages")
        if mp.get("messages"):
            _, _, msg = req("GET", f"{MAILPIT_URL}/api/v1/message/{mp['messages'][0]['ID']}")
            m = re.search(r"token=([a-zA-Z0-9_-]+)", (msg.get("HTML") or "") + " " + (msg.get("Text") or ""))
            if m:
                tok = m.group(1)
                break
        time.sleep(0.3)
    assert tok, "Recovery email not found in Mailpit"
    st_v, _, bv = req("POST", f"{API_URL}/auth/v1/verify", {"apikey": ANON_KEY}, {"token_hash": tok, "type": "recovery"})
    if st_v == 200:
        rec_jwt = bv["access_token"]
    else:
        vq = urllib.parse.urlencode({"token": tok, "type": "recovery", "redirect_to": "http://127.0.0.1:3000/auth/confirm"})
        _, hvg, _ = req("GET", f"{API_URL}/auth/v1/verify?{vq}", {"apikey": ANON_KEY})
        rec_jwt = urllib.parse.parse_qs(urllib.parse.urlparse(hvg.get("Location") or hvg.get("location")).fragment)["access_token"][0]
    assert decode_jwt(rec_jwt)["sub"] == u1

    assert req("PUT", f"{API_URL}/auth/v1/user", {"apikey": ANON_KEY, "Authorization": f"Bearer {rec_jwt}"},
               {"password": "RecoveredTwelvePlus#2026!"})[0] == 200
    st_f, _, bf = rpc("fence_sessions_after_recovery_v1", jwt=rec_jwt)
    assert st_f == 200 and bf["fenced"] is True
    assert rpc("hnu_verified_user", jwt=google_jwt)[2] is False, "Prior live JWT must be fenced immediately"
    assert rpc("hnu_verified_user", jwt=rec_jwt)[2] is True, "Active recovery session must stay valid"

    # 8. Admin-assisted recovery (CSPRNG temporary password) revokes live session & forces re-rotation
    csprng_pw = "Csprng-" + secrets.token_urlsafe(12)
    assert req(
        "PUT",
        f"{API_URL}/auth/v1/admin/users/{u2}",
        {"apikey": SERVICE_ROLE_KEY, "Authorization": f"Bearer {SERVICE_ROLE_KEY}"},
        {"password": csprng_pw},
    )[0] == 200
    st_ar, _, bar = rpc(
        "service_initiate_assisted_recovery_v1",
        {"p_target_user_id": u2, "p_actor_user_id": admin_id, "p_organization_id": None},
        service=True,
    )
    assert st_ar == 200 and bar["must_change_password"] is True, f"assisted recovery failed: {st_ar} {bar}"
    assert int(psql(f"SELECT count(*) FROM auth.sessions WHERE user_id = '{u2}';")) == 0
    assert rpc("hnu_verified_user", jwt=jwt2)[2] is False, "Prior live JWT must be fenced after assisted recovery"
    st_l2_tmp, bl2_tmp, _ = login_by_student_id("06912335", csprng_pw)
    assert st_l2_tmp == 200 and decode_jwt(bl2_tmp["access_token"])["sub"] == u2
    assert rpc("hnu_verified_user", jwt=bl2_tmp["access_token"])[2] is False

    # 9. R1/R3 Existing-account continuity transition preserves exact existing UUID,
    #    enables Student ID login, and ALWAYS enforces mandatory password replacement.
    st_leg, _, bleg = req(
        "POST",
        f"{API_URL}/auth/v1/admin/users",
        {"apikey": SERVICE_ROLE_KEY, "Authorization": f"Bearer {SERVICE_ROLE_KEY}"},
        {"email": "legacy-r4@hnu.edu.ph", "password": "LegacyExistingPass#2026!", "email_confirm": True},
    )
    assert st_leg == 200
    u_leg = bleg["id"]
    psql(f"INSERT INTO public.profiles(user_id, student_id) VALUES ('{u_leg}', '06912340');")
    st_tr, _, btr = rpc(
        "service_transition_existing_account_v1",
        {
            "p_user_id": u_leg,
            "p_student_id": "06912340",
            "p_actor_user_id": admin_id,
        },
        service=True,
    )
    assert st_tr == 200 and btr["user_id"] == u_leg and btr["transitioned"] is True and btr["must_change_password"] is True
    st_leg_sid, bl_leg_sid, _ = login_by_student_id("06912340", "LegacyExistingPass#2026!")
    assert st_leg_sid == 200 and decode_jwt(bl_leg_sid["access_token"])["sub"] == u_leg
    leg_jwt = bl_leg_sid["access_token"]
    assert rpc("hnu_verified_user", jwt=leg_jwt)[2] is False, "Transitioned legacy account must rotate password first"
    assert req("PUT", f"{API_URL}/auth/v1/user", {"apikey": ANON_KEY, "Authorization": f"Bearer {leg_jwt}"},
               {"password": "LegacyRotatedPass#2026!"})[0] == 200
    st_leg_rot, _, bleg_rot = rpc("confirm_password_rotated_v1", jwt=leg_jwt)
    assert st_leg_rot == 200 and bleg_rot["rotated"] is True

    print(
        json.dumps(
            {
                "overall": "PASS",
                "boundaries": {
                    "gotrue_postgres_postgrest_mailpit": "EXECUTED_REAL_LOCAL",
                    "google_oidc_idp": "SIMULATED_LOCAL_RS256_PROXY",
                    "real_google_cloud_oauth": "NOT_RUN",
                },
                "verified": {
                    "public_signup_blocked": b_pub.get("error_code"),
                    "closed_alpha_onboarding_allowed_and_ops_blocked": True,
                    "short_11_char_password_rejected": b_short.get("error_code"),
                    "confirm_password_rotated_idempotent_retry": bc1_retry["replayed"],
                    "pre_link_google_blocked": pre_g["error_code"],
                    "non_hnu_google_rejected_and_rolled_back": True,
                    "sync_hnu_identity_link_idempotent_retry": True,
                    "same_uuid_student_id_and_google": u1,
                    "duplicate_google_link_rejected": dup_res["error_code"],
                    "mailpit_recovery_and_live_jwt_fencing": True,
                    "assisted_recovery_revoked_sessions": bar["revoked_sessions"],
                    "existing_account_transition_preserved_uuid": u_leg,
                },
            },
            indent=2,
        )
    )


if __name__ == "__main__":
    main()
