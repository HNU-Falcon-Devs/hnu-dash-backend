#!/usr/bin/env python3
"""A2 isolated synthetic upgrade, race and evidence/assessment regression."""
import json
import subprocess
import sys
from datetime import datetime, timedelta

import test_offline_b1 as b1
import test_offline_entry as entry

sql, rpc = b1.sql, b1.rpc
ADMIN = "a2f10000-0000-4000-8000-000000000001"
HEAD = "a2f10000-0000-4000-8000-000000000002"
STAFF = "a2f10000-0000-4000-8000-000000000003"
ORG = "a2f20000-0000-4000-8000-000000000001"
OTHER = "a2f20000-0000-4000-8000-000000000002"


def uid(kind, n):
    return f"a2f{kind:01x}0000-0000-4000-8000-{n:012d}"


def q(v):
    return "'" + str(v).replace("'", "''") + "'"


def j(v):
    return q(json.dumps(v)) + "::jsonb"


def check(label, condition):
    assert condition, label
    print("A2_PASS " + label, flush=True)


def denied(actor, expr, message):
    p = subprocess.run(b1.PSQL, input=b1.as_actor(actor, "select " + expr + ";"),
                       text=True, capture_output=True, timeout=30)
    check("denied " + message, p.returncode != 0 and message in p.stderr)


def rows(actor, expr):
    return json.loads(sql(b1.as_actor(actor, "select " + expr + ";")).splitlines()[-1])


def upgrade(mode):
    if mode == "upgrade-seed":
        entry.upgrade("correction-seed")
        return
    entry.upgrade("correction-check")
    check("historical record defaults", sql(
        "select count(*)>0 and bool_and(obligation_version=1 and assessed_centavos is null) "
        "from public.attendance_records;") == "t")
    check("A2 gate and configuration empty", sql(
        "select not exists(select 1 from offline_b1_private.a2_enabled_organizations) "
        "and not exists(select 1 from offline_b1_private.a2_events);") == "t")
    legacy = rows(b1.HEAD, f"jsonb_agg(to_jsonb(x)) from public.get_event_finalized_results('{b1.E(103)}') x")
    old = rows(entry.b2.HEAD, f"public.get_event_finalized_results_v2('{entry.b2.E(2)}')")
    check("legacy v1 exact wire fields", set(legacy[0]) == {
        "event_id","student_id","status","required_checkpoint_count","accepted_checkpoint_count",
        "finalized_at","finalized_by"})
    check("legacy policy2 exact wire fields", set(old[0]) == {
        "event_id","student_id","status","required_checkpoint_count","accepted_checkpoint_count"})


def actors():
    sql(f"""
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) values
('{ADMIN}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-ci-admin@hnu.edu.ph',now(),now(),now()),
('{HEAD}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-ci-head@hnu.edu.ph',now(),now(),now()),
('{STAFF}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a2-ci-staff@hnu.edu.ph',now(),now(),now());
insert into public.platform_admins(user_id) values('{ADMIN}');
insert into public.organizations(id,slug,name) values('{ORG}','a2-ci','A2 CI synthetic'),('{OTHER}','a2-ci-other','A2 CI other');
insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
('{ORG}','{HEAD}','leader','{ADMIN}'),('{ORG}','{STAFF}','staff','{ADMIN}'),('{OTHER}','{STAFF}','leader','{ADMIN}');
insert into public.students(student_id,full_name,program_code,year_level,institutional_email) values
('A2-CI-HEAD','Synthetic head','OTHER',3,'a2-ci-head@hnu.edu.ph'),
('A2-CI-STAFF','Synthetic staff','BSIT',1,'a2-ci-staff@hnu.edu.ph'),
('A2-CI-PRESENT','Synthetic regular P','BSIT',1,null),
('A2-CI-PARTIAL','Synthetic regular I','BSIT',1,null),
('A2-CI-ABSENT','Synthetic regular A','BSIT',1,null),
('A2-CI-EXCLUDED','Synthetic regular excluded','OTHER',3,null);
insert into offline_b1_private.entry_enabled_organizations values('{ORG}');
insert into offline_b1_private.a2_enabled_organizations values('{ORG}');
""")
    for actor in HEAD, STAFF:
        check("officer self-link", rpc(actor, "public.onboard_student_identity()")["status"] == "linked")
    rpc(ADMIN, f"public.set_organization_population_v2('{ORG}',{j(POP)})")


POP = [{"program_code":"BSIT","year_level":1},{"program_code":"OTHER","year_level":3}]
MIXED = {"regular":{"mode":"selected","pairs":[POP[0]]},
         "officer":{"mode":"all_eligible","pairs":[]}}
OFFICERS = {"regular":{"mode":"disabled","pairs":[]},
            "officer":{"mode":"all_eligible","pairs":[]}}
NO_OFFICERS = {"regular":{"mode":"selected","pairs":POP},
               "officer":{"mode":"disabled","pairs":[]}}


def setup(n, audience=MIXED, officer_required=False):
    instant = datetime.fromisoformat(sql("select clock_timestamp();").replace(" ", "T"))
    starts, ends = (instant-timedelta(hours=1)).isoformat(), (instant+timedelta(hours=1)).isoformat()
    create = (f"public.create_event_obligations_v2('{ORG}','{uid(3,n)}','Synthetic A2 {n}',"
              f"{q(starts)},{q(ends)},{j(audience)})")
    receipt = rpc(HEAD, create)
    event = receipt["event_id"]
    b1.same_receipt(receipt, rpc(HEAD, create))
    cp1, cp2 = uid(4,n*2), uid(4,n*2+1)

    def save(cp, mode, label, order, required, rate, officer, officer_rate):
        return (f"public.save_event_checkpoint_obligations_v2('{event}','{cp}','{mode}','{label}',"
                f"'IN',{q(starts)},{q(ends)},{order},{str(required).lower()},{rate},"
                f"{str(officer).lower()},{officer_rate})")

    rpc(HEAD, save(cp1,"create","Morning IN",1,True,5000,False,0))
    rpc(HEAD, save(cp2,"create","Afternoon IN",2,True,0,officer_required,10000 if officer_required else 0))
    assignment = rpc(HEAD, f"public.assign_event_staff_v2('{event}','{STAFF}')")["assignment_id"]
    return event, cp1, cp2, assignment, save


def preview(event):
    return rpc(HEAD, f"public.preview_event_obligations_v2('{event}')")


def freeze_expr(event, preview_token):
    return f"public.freeze_event_obligations_v2('{event}',{q(preview_token)})"


def prepare_expr(event, assignment, n):
    return f"public.prepare_offline_capture_v2('{event}','{assignment}','{uid(5,n)}')"


def finish_evidence(event, cp1, cp2, prep, n, captures, unused_assignment=None):
    opened = rpc(HEAD, f"public.open_event_v2('{event}',false)")
    detail = rpc(HEAD, f"public.get_managed_event_obligations_v2('{event}')")
    windows = [{k:c[k] for k in ("checkpoint_id","opens_at","closes_at")} for c in detail["checkpoints"]]
    # The server OPEN and close are distinct calls; use the actual server OPEN
    # instant as synthetic corroboration (inside hard bounds, after prep).
    close = rpc(HEAD, f"public.close_event_v2('{event}','{uid(6,n)}',{j(windows)},true,'synthetic early closure')")
    check("close preserves policy2", close["event_state"] == "SYNCING")
    clock = dict(anchor_request_elapsed_ms=None, anchor_response_elapsed_ms=None,
                 qr_elapsed_ms=None, confirmation_elapsed_ms=None, qr_wall_at=None,
                 confirmation_wall_at=None, anchor_boot_marker=None, capture_boot_marker=None,
                 anchor_provenance="missing", anomaly="missing")
    submissions = []
    for i, (student, checkpoint, decision) in enumerate(captures):
        capture = uid(7,n*100+i)
        expr = f"public.submit_offline_capture_v2('{prep}','{capture}','{checkpoint}','{student}',{j(clock)})"
        receipt = rpc(STAFF, expr)
        check("capture acknowledged without classification", receipt["status"] == "submitted")
        b1.same_receipt(receipt, rpc(STAFF, expr))
        submissions.append((capture, decision, expr, receipt))
    complete = f"public.complete_offline_preparation_v2('{prep}',{len(captures)})"
    completion = rpc(STAFF, complete)
    b1.same_receipt(completion, rpc(STAFF, complete))
    unused = int(unused_assignment is not None)
    check("exact unused assignment count", sql(
        f"select offline_b1_private.unused_assignments_v2('{event}');") == str(unused))
    check("current preparation completed with exact durable count", sql(
        f"select count(*)=1 from offline_b1_private.preparations p "
        f"join offline_b1_private.accounting_v2 a on a.preparation_id=p.id "
        f"join public.event_staff s on s.id=p.assignment_id "
        f"where p.event_id='{event}' and p.id='{prep}' and s.revoked_at is null "
        f"and a.disposition='completed' and a.uploaded_count={len(captures)} "
        f"and a.declared_count={len(captures)};") == "t")
    check("completion receipt counts", completion["disposition"] == "completed" and
          completion["uploaded_count"] == completion["declared_count"] == len(captures))
    if unused_assignment is not None:
        check("original revoked unprepared assignment retained", sql(
            f"select count(*)=1 from public.event_staff a where a.id='{unused_assignment}' "
            f"and a.event_id='{event}' and a.staff_user_id='{STAFF}' and a.revoked_at is not null "
            f"and not exists(select 1 from offline_b1_private.preparations p where p.assignment_id=a.id);") == "t")
        denied(HEAD, f"public.seal_offline_uploads_v2('{event}',true,false,'synthetic seal')",
               "Acknowledge unused assignments or no preparations")
        check("denied seal created no receipt", sql(
            f"select not exists(select 1 from public.offline_upload_seals where event_id='{event}');") == "t")
    ack = str(bool(unused)).lower()
    seal_reason = "synthetic revoked unused assignment" if unused else "synthetic seal"
    seal_expr = f"public.seal_offline_uploads_v2('{event}',true,{ack},{q(seal_reason)})"
    seal = rpc(HEAD, seal_expr)
    b1.same_receipt(seal, rpc(HEAD, seal_expr))
    check("seal receipt exact unused count and acknowledgement",
          seal["unused_assignments"] == unused and seal["acknowledged_unused"] == bool(unused) and
          seal["reason"] == seal_reason)
    check("persisted seal acknowledgement", sql(
        f"select count(*)=1 from offline_b1_private.seals_v2 where event_id='{event}' "
        f"and unused_assignments={unused} and acknowledged_unused={ack} and reason={q(seal_reason)};") == "t")
    for capture, decision, _, _ in submissions:
        if decision == "approve":
            args = f"'synthetic_event_record','synthetic:a2-ci',{q(opened['opened_at'])}"
        else:
            args = "null,null,null"
        rpc(HEAD, f"public.review_offline_capture_v2('{event}','{capture}','{decision}','synthetic review',{args})")
    # Confirmation independently enforces the same unused-period evidence.
    reason = "synthetic acknowledge revoked unused period" if unused else None
    if unused:
        denied(HEAD, f"public.confirm_offline_reconciliation_v2('{event}',false,null)",
               "Missing preparations require explicit acknowledgement and reason")
        denied(HEAD, f"public.confirm_offline_reconciliation_v2('{event}',true,null)",
               "Missing preparations require explicit acknowledgement and reason")
        check("denied confirmation created no receipt", sql(
            f"select not exists(select 1 from offline_b1_private.confirmations_v2 where event_id='{event}');") == "t")
    why = q(reason) if reason else "null"
    confirm_expr = f"public.confirm_offline_reconciliation_v2('{event}',{ack},{why})"
    confirmation = rpc(HEAD, confirm_expr)
    b1.same_receipt(confirmation, rpc(HEAD, confirm_expr))
    check("confirmation receipt exact unused count and acknowledgement",
          confirmation["unused_assignments"] == unused and
          confirmation["acknowledged_unused"] == bool(unused) and confirmation["reason"] == reason)
    check("persisted confirmation acknowledgement", sql(
        f"select count(*)=1 from offline_b1_private.confirmations_v2 where event_id='{event}' "
        f"and unused_assignments={unused} and acknowledged_unused={ack} "
        f"and reason is not distinct from {why};") == "t")
    evidence = json.loads(sql(
        "select coalesce(jsonb_agg(jsonb_build_object('capture_id',c.capture_id,"
        "'preparation_id',c.preparation_id,'decision',r.decision) order by c.capture_id),'[]'::jsonb) "
        "from offline_b1_private.claims_v2 c join offline_b1_private.reviews_v2 r "
        f"on r.capture_id=c.capture_id where c.event_id='{event}';"))
    check("original capture identities and review decisions preserved",
          evidence == [{"capture_id":capture,"preparation_id":prep,"decision":decision}
                       for capture,decision,_,_ in submissions])
    return submissions


def runtime():
    actors()
    e, c1, c2, a, save = setup(1)
    unused_assignment = a
    denied(STAFF, prepare_expr(e,a,90), "Preparation requires frozen nonempty roster")
    denied(HEAD, f"public.open_event_v2('{e}',true)", "Event requires a valid frozen nonempty roster")
    old = preview(e)
    check("mixed categories", old["regular_count"] == 3 and old["officer_count"] == 2)
    # Live membership changes are observed without any login.
    sql(f"select set_config('request.jwt.claim.sub','{ADMIN}',false); "
        f"update public.organization_memberships set active=false where organization_id='{ORG}' and user_id='{STAFF}';")
    denied(HEAD, freeze_expr(e,old["preview_token"]), "Stale obligation preview")
    sql(f"select set_config('request.jwt.claim.sub','{ADMIN}',false); "
        f"update public.organization_memberships set active=true where organization_id='{ORG}' and user_id='{STAFF}';")
    # A1b permanently closed the assignment; explicit fresh period only.
    a = rpc(HEAD, f"public.assign_event_staff_v2('{e}','{STAFF}')")["assignment_id"]
    check("fresh assignment distinct from revoked period", a != unused_assignment)
    old = preview(e)
    imported = [{"student_id":"A2-CI-PARTIAL","full_name":"Synthetic changed","program_code":"BSIT",
                 "year_level":1,"institutional_email":"a2-ci-unregistered@hnu.edu.ph"}]
    check("authoritative import", sql(b1.as_actor(ADMIN,
        f"select public.import_student_identities({j(imported)});")).splitlines()[-1] == "1")
    denied(HEAD, freeze_expr(e,old["preview_token"]), "Stale obligation preview")
    old = preview(e)
    duplicate = uid(1,99)
    sql(f"insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) "
        f"values('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',"
        "'A2-CI-STAFF@hnu.edu.ph',null,now(),now());")
    ambiguous = preview(e)
    check("duplicate normalized Auth identity blocks freeze",
          ambiguous["unresolved_officer_count"] == 1 and not ambiguous["can_freeze"])
    diag = rpc(HEAD, f"public.get_event_unresolved_officers_v2('{e}',{q(ambiguous['preview_token'])})")
    check("diagnostic reports ambiguity without email",
          diag["items"] == [{"user_id":STAFF,"reason":"ambiguous_auth"}])
    denied(HEAD, freeze_expr(e,old["preview_token"]), "Stale obligation preview")
    sql(f"delete from auth.users where id='{duplicate}';")
    old = preview(e)
    sql(f"update auth.users set email_confirmed_at=null where id='{STAFF}';")
    unresolved = preview(e)
    check("unverified officer blocks", unresolved["unresolved_officer_count"] == 1 and not unresolved["can_freeze"])
    denied(HEAD, freeze_expr(e,old["preview_token"]), "Stale obligation preview")
    sql(f"update auth.users set email_confirmed_at=now() where id='{STAFF}';")
    old = preview(e)
    # Real held parent lock, bounded competing freeze. Do not rely on sleeps
    # alone: existing barrier inspects the holder's observed PgSleep state.
    holder = b1.session("a2-edit-first", HEAD, save(c1,"update","Morning IN",1,True,6000,False,0), True)
    try:
        b1.barrier("a2-edit-first",False)
        contender = b1.session("a2-freeze-busy", HEAD, freeze_expr(e,old["preview_token"]))
        b1.result(contender,"lock timeout")
        b1.result(holder)
    finally:
        if holder.poll() is None:
            holder.terminate()
            holder.communicate(timeout=15)
    denied(HEAD, freeze_expr(e,old["preview_token"]), "Stale obligation preview")
    old = preview(e)
    f, p = b1.race("a2-freeze-before-prepare",HEAD,freeze_expr(e,old["preview_token"]),
                   STAFF,prepare_expr(e,a,1))
    check("atomic freeze and DRAFT preparation", f["roster_count"] == 5 and p["prepared_event_state"] == "DRAFT")
    check("preparation exact replay", rpc(STAFF,prepare_expr(e,a,1))["preparation_id"] == p["preparation_id"])
    denied(HEAD, save(c1,"update","Morning IN",1,True,1,False,0), "unfrozen DRAFT")
    # Changes after freeze cannot affect frozen category or amounts.
    sql("update public.students set program_code='OTHER',year_level=3 where student_id='A2-CI-ABSENT';")
    captures = [
        ("A2-CI-HEAD",c1,"approve"), # optional winner
        ("A2-CI-HEAD",c1,"approve"), # duplicate optional
        ("A2-CI-STAFF",c2,"reject"), # optional rejected
        ("A2-CI-PRESENT",c1,"approve"),("A2-CI-PRESENT",c2,"approve"),
        ("A2-CI-PARTIAL",c2,"approve"), # zero-rate required satisfied
    ]
    submissions = finish_evidence(e,c1,c2,p["preparation_id"],1,captures,unused_assignment)
    final = f"public.finalize_event_obligations_v2('{e}')"
    denied(HEAD,f"public.finalize_event_v2('{e}')","Obligation contract unavailable")
    # Force a failure on one participant after the receipt/winner phase.
    sql("""
create function public.a2_ci_fail_record() returns trigger language plpgsql as $$
begin if new.obligation_version=2 and new.student_id='A2-CI-PARTIAL' then
  raise exception 'A2 synthetic materialization failure'; end if; return new; end; $$;
create trigger a2_ci_fail_record before insert on public.attendance_records
for each row execute function public.a2_ci_fail_record();
""")
    try:
        denied(HEAD,final,"A2 synthetic materialization failure")
        check("atomic rollback", sql(f"select state='SYNCING' and "
            f"not exists(select 1 from offline_b1_private.finalizations_v2 where event_id='{e}') and "
            f"not exists(select 1 from public.attendance_scans where event_id='{e}') and "
            f"not exists(select 1 from public.attendance_records where event_id='{e}') "
            f"from public.events where id='{e}';") == "t")
    finally:
        sql("drop trigger a2_ci_fail_record on public.attendance_records; drop function public.a2_ci_fail_record();")
    original,replay = b1.race("a2-finalize-replay",HEAD,final,ADMIN,final)
    b1.same_receipt(original,replay)
    check("all winners plus all participants", original["winner_count"] == 4 and original["record_count"] == 5)
    results = {x["student_id"]:x for x in rows(HEAD,f"public.get_event_finalized_results_obligations_v2('{e}')")}
    expected = {"A2-CI-HEAD":("NOT_REQUIRED",0,0,0),"A2-CI-STAFF":("NOT_REQUIRED",0,0,0),
                "A2-CI-PRESENT":("PRESENT",2,2,0),"A2-CI-PARTIAL":("INCOMPLETE",2,1,6000),
                "A2-CI-ABSENT":("ABSENT",2,0,6000)}
    check("required-only result and immutable centavos",
          {k:(v["status"],v["required_checkpoint_count"],v["accepted_checkpoint_count"],v["assessed_centavos"])
           for k,v in results.items()} == expected)
    coverage = rows(HEAD,f"public.get_event_checkpoint_coverage_obligations_v2('{e}')")
    check("optional winner visible and no optional assessment",
          any(x["student_id"]=="A2-CI-HEAD" and not x["required"] and
              x["final_receipt_id"] and x["missed_centavos"]==0 for x in coverage))
    check("zero-rate required miss remains a missed obligation",
          any(x["student_id"]=="A2-CI-ABSENT" and x["checkpoint_id"]==c2 and
              x["required"] and x["rate_centavos"]==0 and x["final_receipt_id"] is None and
              x["missed_centavos"]==0 for x in coverage))
    check("missed breakdown sums to record",
          all(sum(x["missed_centavos"] for x in coverage if x["student_id"]==k)==v["assessed_centavos"]
              for k,v in results.items()))
    check("deterministic optional winner", sql(f"select successor_capture_id from public.attendance_scans "
          f"where event_id='{e}' and student_id='A2-CI-HEAD' and checkpoint_id='{c1}';") == submissions[0][0])
    for _,_,expr,receipt in submissions:
        b1.same_receipt(receipt,rpc(STAFF,expr))
    denied(HEAD,f"public.get_event_finalized_results_v2('{e}')","Obligation contract unavailable")
    denied(HEAD,f"public.get_event_checkpoint_coverage_v2('{e}')","Obligation contract unavailable")

    # Officer-only, optional evidence alone does not satisfy required OUT/IN.
    e2,c3,c4,a2,_ = setup(2,OFFICERS,True)
    pv = preview(e2)
    check("officer-only selection", pv["total"]==2 and pv["regular_count"]==0)
    rpc(HEAD,freeze_expr(e2,pv["preview_token"]))
    p2 = rpc(STAFF,prepare_expr(e2,a2,2))
    finish_evidence(e2,c3,c4,p2["preparation_id"],2,[("A2-CI-HEAD",c3,"approve")])
    rpc(HEAD,f"public.finalize_event_obligations_v2('{e2}')")
    rs = rows(HEAD,f"public.get_event_finalized_results_obligations_v2('{e2}')")
    check("optional evidence cannot prevent absence", all(x["status"]=="ABSENT" and
          x["required_checkpoint_count"]==1 and x["accepted_checkpoint_count"]==0 and
          x["assessed_centavos"]==10000 for x in rs))
    e3,_,_,_,_ = setup(3,NO_OFFICERS)
    pv = preview(e3)
    check("excluded officers never fall back to regular",
          pv["officer_count"]==0 and pv["regular_count"]==4 and
          all(x["student_id"] not in ("A2-CI-HEAD","A2-CI-STAFF") for x in pv["items"]))

    # Canonical hyphenated program via authoritative A1a import; select the
    # Staff officer only, excluding the Head even within the regular audience.
    hyphen = {"program_code":"BS-IT","year_level":2}
    imported = [{"student_id":"A2-CI-HYPHEN","full_name":"Synthetic hyphen program",
                 **hyphen,"institutional_email":"a2-ci-hyphen@hnu.edu.ph"}]
    check("A1a import accepts hyphenated program", sql(b1.as_actor(ADMIN,
        f"select public.import_student_identities({j(imported)});")).splitlines()[-1] == "1")
    pop = POP + [hyphen]
    population = rpc(ADMIN, f"public.set_organization_population_v2('{ORG}',{j(pop)})")
    check("A2 population accepts canonical hyphenated code", hyphen in population["pairs"])
    for invalid in ("B_IT","bs-it","B","A"*33):
        denied(ADMIN, f"public.set_organization_population_v2('{ORG}',{j([{'program_code':invalid,'year_level':2}])})",
               "Invalid program/year pair")
    check("invalid population requests preserve configuration",
          rpc(HEAD,f"public.get_organization_population_v2('{ORG}')")["pairs"] == population["pairs"])
    selected = {"regular":{"mode":"selected","pairs":pop},
                "officer":{"mode":"selected","pairs":[POP[0]]}}
    e4,c5,c6,a4,save4 = setup(4,selected)
    rpc(HEAD,save4(c5,"update","Morning IN",1,True,5000,True,9000))
    pv = preview(e4)
    expected_categories = {"A2-CI-PRESENT":"regular","A2-CI-PARTIAL":"regular",
                           "A2-CI-ABSENT":"regular","A2-CI-EXCLUDED":"regular",
                           "A2-CI-HYPHEN":"regular","A2-CI-STAFF":"officer"}
    check("officer selected subset and hyphenated roster preview",
          {x["student_id"]:x["category"] for x in pv["items"]} == expected_categories and
          any(x["student_id"]=="A2-CI-HYPHEN" and x["program_code"]=="BS-IT" for x in pv["items"]))
    frozen = rpc(HEAD,freeze_expr(e4,pv["preview_token"]))
    roster = rpc(HEAD,f"public.get_event_roster_obligations_v2('{e4}')")["items"]
    check("hyphenated program frozen with exclusive categories", frozen["roster_count"]==6 and
          {x["student_id"]:x["category"] for x in roster} == expected_categories and
          any(x["student_id"]=="A2-CI-HYPHEN" and x["program_code"]=="BS-IT" for x in roster))
    denied(HEAD,save4(c5,"update","Morning IN",1,True,1,True,1),"unfrozen DRAFT")
    p4 = rpc(STAFF,prepare_expr(e4,a4,4))
    finish_evidence(e4,c5,c6,p4["preparation_id"],4,[("A2-CI-STAFF",c6,"approve")])
    # Change live scope and officer membership after freeze, before finalization.
    rpc(ADMIN,f"public.set_organization_population_v2('{ORG}',{j(POP)})")
    sql(f"select set_config('request.jwt.claim.sub','{ADMIN}',false); "
        f"update public.organization_memberships set active=false where organization_id='{ORG}' and user_id='{STAFF}';")
    check("postfreeze scope and membership edits preserve roster",
          rpc(HEAD,f"public.get_event_roster_obligations_v2('{e4}')")["items"]==roster)
    rpc(HEAD,f"public.finalize_event_obligations_v2('{e4}')")
    rs = rows(HEAD,f"public.get_event_finalized_results_obligations_v2('{e4}')")
    check("same checkpoint distinct nonzero category rates and zero-rate miss",
          {x["student_id"]:(x["category"],x["status"],x["required_checkpoint_count"],
                            x["accepted_checkpoint_count"],x["assessed_centavos"]) for x in rs} ==
          {student:(category,"ABSENT",1 if category=="officer" else 2,0,
                    9000 if category=="officer" else 5000)
           for student,category in expected_categories.items()})
    cv = rows(HEAD,f"public.get_event_checkpoint_coverage_obligations_v2('{e4}')")
    check("frozen per-category rate breakdown survives live changes",
          {x["student_id"]:x["missed_centavos"] for x in cv if x["checkpoint_id"]==c5} ==
          {student:9000 if category=="officer" else 5000 for student,category in expected_categories.items()} and
          all(x["required"] and x["missed_centavos"]==0 and x["final_receipt_id"] is None
              for x in cv if x["checkpoint_id"]==c6 and x["category"]=="regular"))


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv)==2 else ""
    if mode in ("upgrade-seed","upgrade-check"):
        upgrade(mode)
    elif mode=="runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
