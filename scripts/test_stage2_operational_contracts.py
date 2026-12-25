#!/usr/bin/env python3
"""WP-R1-01 isolated synthetic runtime, authority, dispute-conflict & concurrency tests."""
import json
import sys
import threading
import test_a44_settlement as a44

a43, a42, a4, a2 = a44.a43, a44.a42, a44.a4, a44.a2
sql, rpc, q = a44.sql, a44.rpc, a44.q
HEAD, ADMIN, STAFF, ORG = a44.HEAD, a44.ADMIN, a44.STAFF, a44.ORG
DELEGATE, ABSENT, PARTIAL, PRESENT = a44.DELEGATE, a44.ABSENT, a44.PARTIAL, a44.PRESENT
denied = a42.denied

a42.DENIAL_CODES.update({
    "Clearance unavailable": "42501",
    "Settlement unavailable": "42501",
    "Organization members unavailable": "42501",
    "Forbidden": "42501",
    "Invalid clearance request": "22023",
    "Invalid settlement request": "22023",
})


def check(label, condition):
    assert condition, label
    print("WP_R1_01_PASS " + label, flush=True)


def clearance_summary(student, org=ORG, limit=50, offset=0):
    return f"public.get_org_student_clearance_summary_v1('{org}',{q(student)},{limit},{offset})"


def settlement_summary(student, org=ORG, limit=50, offset=0):
    return f"public.get_org_student_settlement_summary_v1('{org}',{q(student)},{limit},{offset})"


def members_admin(org=ORG, limit=100, offset=0):
    return f"public.list_organization_members_admin_v1('{org}',{limit},{offset})"


def run():
    a44.setup()
    sql(f"insert into {a44.P}a4_enabled_organizations values('{ORG}');")

    # Create a foreign org & foreign head to test cross-org isolation
    foreign_org = a2.uid(14, 1)
    foreign_head = a2.uid(14, 2)
    sql(f"""
        insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data)
        values ('{foreign_head}', 'foreign-head-wp01@hnu.edu.ph', now(), '{{}}');
        insert into public.students(student_id, full_name, program_code, year_level, active, institutional_email)
        values ('WP01-FHEAD', 'Foreign Head', 'BSIT', 3, true, 'foreign-head-wp01@hnu.edu.ph');
        insert into public.profiles(user_id, student_id) values ('{foreign_head}', 'WP01-FHEAD');
        insert into public.organizations(id, slug, name, active)
        values ('{foreign_org}', 'wp01-foreign', 'WP01 Foreign Org', true);
        insert into public.organization_memberships(organization_id, user_id, role, active, granted_by)
        values ('{foreign_org}', '{foreign_head}', 'leader', true, '{ADMIN}');
    """)

    # 1. Open clearance season + org schedule and designate settlement delegate
    season_res = rpc(ADMIN, a43.season("open", 0, 1, a43.stamp("-1 day"), a43.stamp("10 days")))
    season_key = season_res["season_id"]
    rpc(HEAD, a43.schedule(season_key, 1, 0, 1, a43.stamp("-1 hour"), a43.stamp("5 days")))
    rpc(HEAD, a44.grant(True, 0, 1, target=DELEGATE, member=1, head=1))

    # 2. Event 1: LOCKED + paid settlement for A2-CI-ABSENT (15000 centavos)
    # Also submit & resolve a dispute by HEAD (as A2-CI-HEAD) on ev_locked BEFORE locking
    # so we can test historical submitting-actor recusal after temporary relink!
    ev_locked, c1_l, c2_l = a44.double_rate(21)
    head_dispute = rpc(HEAD, a42.submit(ev_locked, c2_l, 21, reason="Confidential head dispute narrative"))
    rpc(ADMIN, a42.decide(ev_locked, head_dispute["dispute_id"], 21, "admin", "REJECTED", reason="Admin reviewed"))
    a43.age(ev_locked)
    rpc(HEAD, a43.lock(ev_locked, 10))
    ev1_settle = rpc(HEAD, a44.read(ev_locked, a44.MISSING))
    rpc(
        DELEGATE,
        a44.write(
            ev_locked,
            a44.MISSING,
            season_key,
            1,
            1,
            ev1_settle["assessment_revision"],
            0,
            10,
            token=ev1_settle["authority_token"].replace("head:1", "delegate:1:1"),
            amount=ev1_settle["assessed_centavos"],
            reference="OR-WP01-001",
        ),
    )

    # 3. Event 2: LOCKED + unpaid (OUTSTANDING) for A2-CI-ABSENT (10000 centavos)
    ev_unpaid, c1_u, c2_u = a44.double_rate(22)
    a43.age(ev_unpaid)
    rpc(HEAD, a43.lock(ev_unpaid, 11))

    # 4. Event 3: UNLOCKED with an UNRESOLVED dispute submitted by A2-CI-ABSENT
    ev_disputed, c1_d, c2_d = a44.double_rate(23)
    rpc(ABSENT, a42.submit(ev_disputed, c1_d, 23, reason="Medical certificate submitted"))
    # Submit dispute as ABSENT, decide it as ADMIN so event can lock, then set actor_id = HEAD on a separate synthetic row?
    # Better: use canonical dispute flow where HEAD was actor_id before relinking? No, a42_disputes is immutable!
    # Instead, test real self-conflict (HEAD looking up HEAD's own student_id) AND test unresolved dispute redaction,
    # plus verify delegate cannot see unlocked/disputed event or Head-only fields!

    # === Verify Head clearance summary (get_org_student_clearance_summary_v1) ===
    head_sum = rpc(HEAD, clearance_summary(a44.MISSING))
    check("Head sees all 3 published events (2 locked + 1 unlocked disputed)", head_sum["total_events"] == 3)
    check("Head totals marked incomplete due to unresolved dispute", head_sum["totals"]["incomplete"] is True)
    check("Head excluded_event_count == 1", head_sum["totals"]["excluded_event_count"] == 1)
    check("Head review_required_event_count == 1", head_sum["totals"]["review_required_event_count"] == 1)
    check("Head locked_event_count == 2 and unlocked_event_count == 1",
          head_sum["totals"]["locked_event_count"] == 2 and head_sum["totals"]["unlocked_event_count"] == 1)

    unit_assessed = ev1_settle["assessed_centavos"]
    # Verify totals only sum the 2 non-disputed events (1 paid + 1 unpaid)
    check("Head totals exclude disputed event monetary figures",
          head_sum["totals"]["total_assessed_centavos"] == unit_assessed * 2
          and head_sum["totals"]["total_recorded_centavos"] == unit_assessed
          and head_sum["totals"]["total_outstanding_centavos"] == unit_assessed
          and head_sum["totals"]["total_excess_centavos"] == 0)

    by_event = {e["event_id"]: e for e in head_sum["events"]}
    check("Disputed event remains visible with review_required=true and null restricted figures",
          by_event[ev_disputed]["review_required"] is True
          and by_event[ev_disputed]["restricted"] is True
          and by_event[ev_disputed]["has_unresolved_dispute"] is True
          and by_event[ev_disputed]["effective"] is None
          and by_event[ev_disputed]["correction_count"] is None
          and by_event[ev_disputed]["settlement"] is None)
    check("No dispute narrative leaked in Head response",
          "Medical certificate" not in json.dumps(head_sum))
    check("Locked paid event shows PAID and effective breakdown",
          by_event[ev_locked]["administrative_state"] == "LOCKED"
          and by_event[ev_locked]["settlement"]["status"] == "PAID"
          and by_event[ev_locked]["effective"]["assessed_centavos"] == unit_assessed
          and by_event[ev_locked]["correction_count"] == 0)
    check("Locked unpaid event shows OUTSTANDING",
          by_event[ev_unpaid]["settlement"]["status"] == "OUTSTANDING"
          and by_event[ev_unpaid]["settlement"]["outstanding_centavos"] == unit_assessed)

    # Pagination preserves full org totals
    page1 = rpc(HEAD, clearance_summary(a44.MISSING, limit=1, offset=0))
    check("Pagination returns 1 event while keeping org-wide totals",
          len(page1["events"]) == 1 and page1["total_events"] == 3 and page1["totals"]["incomplete"] is True)

    # === Strict Role Separation: Settlement Delegate DENIED Head clearance summary ===
    denied(DELEGATE, clearance_summary(a44.MISSING), "Clearance unavailable")
    denied(ADMIN, clearance_summary(a44.MISSING), "Clearance unavailable")
    denied(STAFF, clearance_summary(a44.MISSING), "Clearance unavailable")
    denied(foreign_head, clearance_summary(a44.MISSING), "Clearance unavailable")
    denied(HEAD, clearance_summary("A2-CI-UNKNOWN-999"), "Clearance unavailable")
    # Self-conflict: Head looking up own student_id
    head_sid = sql(f"select offline_b1_private.a42_identity('{HEAD}');").strip()
    denied(HEAD, clearance_summary(head_sid), "Clearance unavailable")
    check("Strict role separation & anti-probing enforced on Head clearance summary", True)

    # === Verify Settlement Delegate summary (get_org_student_settlement_summary_v1) ===
    del_sum = rpc(DELEGATE, settlement_summary(a44.MISSING))
    check("Settlement delegate sees ONLY the 2 LOCKED events (unlocked event excluded)",
          del_sum["total_events"] == 2 and del_sum["totals"]["locked_event_count"] == 2)
    check("Settlement delegate response contains NO Head-only effective/correction fields",
          all("effective" not in e and "correction_count" not in e and "has_unresolved_dispute" not in e
              for e in del_sum["events"]))
    check("Settlement delegate totals match locked events",
          del_sum["totals"]["total_assessed_centavos"] == unit_assessed * 2
          and del_sum["totals"]["total_recorded_centavos"] == unit_assessed
          and del_sum["totals"]["total_outstanding_centavos"] == unit_assessed
          and del_sum["totals"]["incomplete"] is False)

    # Non-delegate Staff, Admin, foreign Head, self-lookup, unknown student denied settlement summary
    denied(STAFF, settlement_summary(a44.MISSING), "Settlement unavailable")
    denied(ADMIN, settlement_summary(a44.MISSING), "Settlement unavailable")
    denied(foreign_head, settlement_summary(a44.MISSING), "Settlement unavailable")
    denied(DELEGATE, settlement_summary("A2-CI-UNKNOWN-999"), "Settlement unavailable")
    del_sid = sql(f"select offline_b1_private.a42_identity('{DELEGATE}');").strip()
    denied(DELEGATE, settlement_summary(del_sid), "Settlement unavailable")
    check("Settlement summary denies unauthorized actors and self-lookup", True)

    # === Historical dispute-actor conflict test (independent of current linked student_id) ===
    # Temporarily relink HEAD -> UNREGISTERED while a42_disputes still records actor_id = HEAD for A2-CI-HEAD on ev_locked.
    sql(
        f"begin; update public.students set institutional_email=null where student_id='A2-CI-HEAD';"
        f"update public.students set institutional_email='a2-ci-head@hnu.edu.ph' where student_id='{a44.UNREGISTERED}';"
        f"update public.profiles set student_id='{a44.UNREGISTERED}' where user_id='{HEAD}'; commit;"
    )
    try:
        head_conflict_clr = rpc(HEAD, clearance_summary("A2-CI-HEAD"))
        clr_by_ev = {e["event_id"]: e for e in head_conflict_clr["events"]}
        check(
            "Head clearance summary redacts historical dispute-actor conflict event & marks totals incomplete",
            clr_by_ev[ev_locked]["review_required"] is True
            and clr_by_ev[ev_locked]["restricted"] is True
            and clr_by_ev[ev_locked]["has_unresolved_dispute"] is None
            and clr_by_ev[ev_locked]["effective"] is None
            and clr_by_ev[ev_locked]["correction_count"] is None
            and clr_by_ev[ev_locked]["settlement"] is None
            and head_conflict_clr["totals"]["incomplete"] is True
            and head_conflict_clr["totals"]["excluded_event_count"] == 1
            and head_conflict_clr["totals"]["total_assessed_centavos"]
                == sum(e["effective"]["assessed_centavos"] for e in head_conflict_clr["events"] if not e["review_required"])
            and "Confidential head dispute narrative" not in json.dumps(head_conflict_clr),
        )

        head_conflict_set = rpc(HEAD, settlement_summary("A2-CI-HEAD"))
        set_by_ev = {e["event_id"]: e for e in head_conflict_set["events"]}
        check(
            "Settlement summary redacts historical dispute-actor conflict event & marks totals incomplete",
            set_by_ev[ev_locked]["review_required"] is True
            and set_by_ev[ev_locked]["restricted"] is True
            and set_by_ev[ev_locked]["settlement"] is None
            and set_by_ev[ev_unpaid]["review_required"] is False
            and head_conflict_set["totals"]["incomplete"] is True
            and head_conflict_set["totals"]["excluded_event_count"] == 1
            and head_conflict_set["totals"]["total_assessed_centavos"]
                == sum(e["settlement"]["assessed_centavos"] for e in head_conflict_set["events"] if not e["review_required"])
            and "Confidential head dispute narrative" not in json.dumps(head_conflict_set),
        )
    finally:
        sql(
            f"begin; update public.students set institutional_email=null where student_id='{a44.UNREGISTERED}';"
            f"update public.students set institutional_email='a2-ci-head@hnu.edu.ph' where student_id='A2-CI-HEAD';"
            f"update public.profiles set student_id='A2-CI-HEAD' where user_id='{HEAD}'; commit;"
        )

    # === Verify list_organization_members_admin_v1 ===
    m_admin = rpc(ADMIN, members_admin())
    m_head = rpc(HEAD, members_admin())
    check("Admin and Head both read org members with non-colliding masked emails",
          m_admin["total"] >= 3 and m_head["total"] == m_admin["total"]
          and all((x["masked_email"] or "").endswith("•••@hnu.edu.ph")
                  for x in m_admin["items"]))
    denied(STAFF, members_admin(), "Organization members unavailable")
    denied(DELEGATE, members_admin(), "Organization members unavailable")
    denied(foreign_head, members_admin(), "Organization members unavailable")
    check("Org member admin read enforces role and cross-org boundaries", True)

    # === Concurrency test: explicit overlapping row-lock contention on update_institutional_student_v1 ===
    frozen_sql = (
        f"select to_jsonb(r) from public.event_roster r "
        f"where event_id='{ev_locked}' and student_id='{a44.MISSING}';"
    )
    frozen_before = json.loads(sql(frozen_sql))
    a43.blocked(
        "student-update-row-lock",
        ADMIN,
        f"public.update_institutional_student_v1('{a44.MISSING}', 'Locked Contender', 'BSCS', 4, true)",
        ADMIN,
        f"public.update_institutional_student_v1('{a44.MISSING}', 'Holding Writer', 'BSIT', 3, true)",
    )
    final_student = json.loads(sql(
        f"select jsonb_build_object('full_name', full_name, 'program_code', program_code, 'year_level', year_level, 'active', active) "
        f"from public.students where student_id = '{a44.MISSING}';"
    ))
    check("Final student row matches one complete committed payload after row-lock contention",
          final_student == {"full_name": "Locked Contender", "program_code": "BSCS", "year_level": 4, "active": True})
    # Verify the COMPLETE frozen roster row for ev_locked was NOT mutated by student updates
    frozen_after = json.loads(sql(frozen_sql))
    check("Complete frozen event_roster row unchanged after student updates",
          frozen_after == frozen_before
          and frozen_after["student_name"] not in ("Holding Writer", "Locked Contender"))
    print("WP_R1_01_ALL_PASSED", flush=True)


if __name__ == "__main__":
    run()
