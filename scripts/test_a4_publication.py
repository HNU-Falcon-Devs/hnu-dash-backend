#!/usr/bin/env python3
"""A4.1 isolated publication and upgrade regressions. Reuse approved A2 fixtures."""
import json
import os
from pathlib import Path
import sys

import test_a2_obligations as a2

b1 = a2.b1
sql, rpc, rows, q, j, denied = a2.sql, a2.rpc, a2.rows, a2.q, a2.j, a2.denied
HEAD, ADMIN, STAFF, ORG = a2.HEAD, a2.ADMIN, a2.STAFF, a2.ORG
PRIV = "offline_b1_private."
UNAVAILABLE = "Published attendance unavailable"


def check(label, condition):
    assert condition, label
    print("A4_PASS " + label, flush=True)


def create_expr(receipt):
    p = receipt["original_payload"]
    return (f"public.create_event_obligations_v2('{receipt['organization_id']}',"
            f"'{receipt['request_id']}',{q(p['title'])},{q(p['starts_at'])},"
            f"{q(p['ends_at'])},{j(p['audience'])})")


def creation(event):
    receipt = json.loads(sql(f"select to_jsonb(r) from {PRIV}event_creation_receipts r where event_id='{event}';"))
    return create_expr(receipt)


def finish(event, cp1, cp2, assignment, n, captures):
    preview = a2.preview(event)
    rpc(HEAD, a2.freeze_expr(event, preview["preview_token"]))
    prep = rpc(STAFF, a2.prepare_expr(event, assignment, n))["preparation_id"]
    a2.finish_evidence(event, cp1, cp2, prep, n, captures)


def snapshot():
    # Preserve original row values, including the A2 additions omitted by older snapshot helpers.
    tables = [
        "public.events", "public.event_checkpoints", "public.event_roster",
        "public.event_staff", "public.attendance_scans", "public.attendance_records",
        "public.students", "public.profiles", "public.organization_memberships",
        "public.offline_preparations", "public.offline_capture_claims",
        "public.offline_upload_seals", "public.offline_preparation_accounting",
        "public.offline_claim_reviews", "public.offline_reconciliation_confirmations",
        *[PRIV+t for t in ("event_creation_receipts", "a2_enabled_organizations",
            "a2_population", "a2_events", "a2_checkpoint_rules", "a2_participants",
            "a2_obligations", "entry_enabled_organizations", "closures", "effective_windows",
            "deadline_extensions", "preparations", "claims_v2", "accounting_v2",
            "seals_v2", "reviews_v2", "confirmations_v2", "finalizations_v2")]
    ]
    return {t:json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by "
                             f"to_jsonb(x)::text collate \"C\"),'[]'::jsonb) from {t} x;"))
            for t in tables}


def upgrade(mode):
    path = Path(os.environ["RUNNER_TEMP"]) / "a4-publication-upgrade.json"
    if mode == "upgrade-seed":
        check("exact 17 migration baseline", sql("select count(*) from supabase_migrations.schema_migrations;") == "17")
        # Seed actual legacy/B1/B2 receipts first, using the existing regression.
        # Its historical-record assertion runs before creating any A2 rows.
        a2.entry.upgrade("correction-seed")
        legacy_path = Path(os.environ["RUNNER_TEMP"]) / "hnu-dash-entry-correction-snapshot.json"
        legacy = json.loads(legacy_path.read_text())["replays"]
        legacy_path.unlink()
        a2.actors()
        # Historical DRAFT and fully finalized A2 rows. No publication migration yet.
        draft, *_ = a2.setup(81)
        event,c1,c2,assignment,_ = a2.setup(82)
        finish(event,c1,c2,assignment,82,[("A2-CI-HEAD",c1,"approve"),("A2-CI-PARTIAL",c2,"approve")])
        final = rpc(HEAD,f"public.finalize_event_obligations_v2('{event}')")
        expressions = [creation(draft), creation(event)]
        path.write_text(json.dumps(dict(snapshot=snapshot(), draft=draft, event=event,
                                        final=final, legacy=legacy,
                                        creates=[(x,rpc(HEAD,x)) for x in expressions])))
    else:
        before = json.loads(path.read_text())
        check("exact populated A2 upgrade unchanged", snapshot() == before["snapshot"])
        check("migration leaves gate/config/publication empty", sql(
            f"select not exists(select 1 from {PRIV}a4_enabled_organizations) and "
            f"not exists(select 1 from {PRIV}a4_event_config) and "
            f"not exists(select 1 from {PRIV}a4_publications);") == "t")
        sql(f"insert into {PRIV}a4_enabled_organizations values('{ORG}');")
        for expr,receipt in before["creates"]:
            check("historical creation replay exact", rpc(HEAD,expr)==receipt)
        b1.same_receipt(before["final"],rpc(HEAD,f"public.finalize_event_obligations_v2('{before['event']}')"))
        check("historical DRAFT and finalization replay never enroll", sql(
            f"select not exists(select 1 from {PRIV}a4_event_config) and "
            f"not exists(select 1 from {PRIV}a4_publications);")=="t")
        for actor,expr,receipt in before["legacy"]:
            b1.same_receipt(receipt,rpc(actor,expr))
        check("legacy wire fields unchanged",set(rows(b1.HEAD,f"jsonb_agg(to_jsonb(x)) from public.get_event_finalized_results(\'{b1.E(103)}\') x")[0])=={
            "event_id","student_id","status","required_checkpoint_count","accepted_checkpoint_count","finalized_at","finalized_by"})
        check("B2 wire fields unchanged",set(rows(a2.entry.b2.HEAD,f"public.get_event_finalized_results_v2(\'{a2.entry.b2.E(2)}\')")[0])=={
            "event_id","student_id","status","required_checkpoint_count","accepted_checkpoint_count"})
        check("historical replay preserves original rows", snapshot()==before["snapshot"])
        path.unlink()


def grace(event, days, rev):
    return f"public.set_event_publication_grace_v1('{event}',{days},{rev})"


def get_grace(event):
    return f"public.get_event_publication_grace_v1('{event}')"


def detail(event):
    return f"public.get_my_published_attendance_v1('{event}')"


def own_list(actor, limit=100, offset=0):
    return rows(actor,f"public.list_my_published_attendance_v1({limit},{offset})")


def identity(uid, email, sid=None):
    sql(f"insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) "
        f"values('{uid}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',{q(email)},now(),now(),now());")
    if sid:
        # Privileged disposable roster fixture; onboarding remains real RPC.
        sql(f"update public.students set institutional_email={q(email)} where student_id={q(sid)};")
        check("own synthetic identity links",rpc(uid,"public.onboard_student_identity()")["status"]=="linked")


def runtime():
    a2.actors()
    regular, absent, empty, unknown, foreign = [a2.uid(1,n) for n in range(10,15)]
    identity(regular,"a4-ci-regular@hnu.edu.ph","A2-CI-PARTIAL")
    identity(absent,"a4-ci-absent@hnu.edu.ph","A2-CI-ABSENT")
    identity(empty,"a4-ci-empty@hnu.edu.ph","A2-CI-EXCLUDED")
    identity(unknown,"a4-ci-unlinked@hnu.edu.ph")
    identity(foreign,"a4-ci-foreign@hnu.edu.ph")
    check("valid empty differs from unavailable",own_list(empty)==[])
    for expr in ("public.list_my_published_attendance_v1()",detail(a2.uid(9,99))):
        try:
            sql(f"begin isolation level repeatable read; set local role authenticated; "
                f"select set_config(\'request.jwt.claim.sub\',\'{empty}\',true); select {expr}; commit;")
        except AssertionError as exc:
            check("stale transaction snapshots denied","Unsupported transaction isolation" in str(exc))
        else:
            raise AssertionError("Unsupported isolation unexpectedly allowed")
    for actor in (unknown,ADMIN,foreign):
        denied(actor,"public.list_my_published_attendance_v1()",UNAVAILABLE)
    for limit,offset in ((0,0),(101,0),(1,-1),("null",0),(1,"null")):
        denied(regular,f"public.list_my_published_attendance_v1({limit},{offset})","Invalid publication page")

    old,oc1,oc2,oa,_=a2.setup(1)
    denied(HEAD,get_grace(old),"Publication unavailable")
    sql(f"insert into {PRIV}a4_enabled_organizations values('{ORG}');")
    check("old DRAFT exact replay remains unenrolled",rpc(HEAD,creation(old))["replayed"])
    denied(HEAD,get_grace(old),"Publication unavailable")
    event,c1,c2,assignment,_=a2.setup(2)
    check("new event default",rpc(HEAD,get_grace(event))==dict(event_id=event,grace_days=7,revision="1"))
    denied(STAFF,get_grace(event),"Entry not permitted")
    denied(STAFF,grace(event,8,1),"Entry not permitted")
    for value in (6,31,"null"):
        denied(HEAD,grace(event,value,1),"Invalid publication configuration")
    sql(f"delete from {PRIV}a4_enabled_organizations where organization_id='{ORG}';")
    check("gate removal affects future only",rpc(HEAD,get_grace(event))["grace_days"]==7)
    check("new creation replay stable after removal",rpc(HEAD,creation(event))["replayed"])
    later,*_=a2.setup(3)
    denied(HEAD,get_grace(later),"Publication unavailable")
    sql(f"insert into {PRIV}a4_enabled_organizations values('{ORG}');")
    second,d1,d2,da,_=a2.setup(4,a2.OFFICERS,True)

    old_token=a2.preview(event)["preview_token"]
    holder=b1.session("a4-grace-first",HEAD,grace(event,30,1),True)
    contender=None
    try:
        b1.barrier("a4-grace-first",False)
        contender=b1.session("a4-freeze-busy",HEAD,a2.freeze_expr(event,old_token))
        b1.result(contender,"lock timeout")
        check("config wins competing freeze",b1.result(holder)["revision"]=="2")
    finally:
        for p in (holder,contender):
            if p is not None and p.poll() is None:
                p.terminate()
                p.communicate(timeout=15)
    denied(HEAD,a2.freeze_expr(event,old_token),"Stale obligation preview")
    denied(HEAD,grace(event,9,1),"Stale publication configuration")
    check("same desired retry no mutation",rpc(ADMIN,grace(event,30,1))["revision"]=="2")
    check("change away and back increments revision",rpc(HEAD,grace(event,7,2))["revision"]=="3")
    denied(HEAD,a2.freeze_expr(event,old_token),"Stale obligation preview")
    check("upper bound can be restored",rpc(HEAD,grace(event,30,3))["revision"]=="4")

    # Freeze wins the opposite race; config cannot alter frozen values.
    token=a2.preview(event)["preview_token"]
    holder=b1.session("a4-freeze-first",HEAD,a2.freeze_expr(event,token),True)
    contender=None
    try:
        b1.barrier("a4-freeze-first",False)
        contender=b1.session("a4-config-busy",HEAD,grace(event,7,4))
        b1.result(contender,"lock timeout")
        check("freeze wins competing config",b1.result(holder)["roster_count"]==5)
    finally:
        for p in (holder,contender):
            if p is not None and p.poll() is None:
                p.terminate()
                p.communicate(timeout=15)
    denied(HEAD,grace(event,7,4),"unfrozen DRAFT")
    denied(HEAD,grace(event,30,4),"unfrozen DRAFT")
    denied(regular,detail(event),UNAVAILABLE)
    prep=rpc(STAFF,a2.prepare_expr(event,assignment,2))["preparation_id"]
    a2.finish_evidence(event,c1,c2,prep,2,[("A2-CI-HEAD",c1,"approve"),("A2-CI-PARTIAL",c2,"approve")])
    final=f"public.finalize_event_obligations_v2('{event}')"
    sql("""
create function public.a4_ci_fail_publication() returns trigger language plpgsql as $$
begin raise exception 'A4 synthetic publication failure'; end; $$;
create trigger a4_ci_fail_publication before insert on offline_b1_private.a4_publications
for each row execute function public.a4_ci_fail_publication();
""")
    try:
        denied(HEAD,final,"A4 synthetic publication failure")
        check("publication failure rolls back entire finalization",sql(
            f"select state='SYNCING' and finalized_at is null and "
            f"not exists(select 1 from {PRIV}finalizations_v2 where event_id='{event}') and "
            f"not exists(select 1 from public.attendance_records where event_id='{event}') and "
            f"not exists(select 1 from public.attendance_scans where event_id='{event}') and "
            f"not exists(select 1 from {PRIV}a4_publications where event_id='{event}') "
            f"from public.events where id='{event}';")=="t")
    finally:
        sql(f"drop trigger a4_ci_fail_publication on {PRIV}a4_publications; drop function public.a4_ci_fail_publication();")
    original,replay=b1.race("a4-finalize-replay",HEAD,final,ADMIN,final)
    b1.same_receipt(original,replay)
    check("30 elapsed day exact deadline",sql(
        f"select count(*)=1 and bool_and(p.published_at=f.finalized_at and "
        f"extract(epoch from p.dispute_deadline-p.published_at)=2592000 and p.grace_days=30) "
        f"from {PRIV}a4_publications p join {PRIV}finalizations_v2 f using(event_id) where p.event_id='{event}';")=="t")
    # Direct privileged mutations also hit the immutable receipt guard.
    for statement in (f"update {PRIV}a4_publications set published_at=published_at where event_id=\'{event}\';",
                      f"delete from {PRIV}a4_publications where event_id=\'{event}\';"):
        try:
            sql(statement)
        except AssertionError as exc:
            check("original publication mutation denied","Original publication immutable" in str(exc))
        else:
            raise AssertionError("Original publication mutation unexpectedly allowed")
    finish(second,d1,d2,da,4,[("A2-CI-HEAD",d1,"approve")])
    rpc(HEAD,f"public.finalize_event_obligations_v2('{second}')")
    check("7 elapsed day exact deadline",sql(
        f"select count(*)=1 and bool_and(extract(epoch from dispute_deadline-published_at)=604800 "
        f"and grace_days=7) from {PRIV}a4_publications where event_id='{second}';")=="t")
    finish(old,oc1,oc2,oa,1,[])
    rpc(HEAD,f"public.finalize_event_obligations_v2('{old}')")
    check("unenrolled event still finalizes without publication",sql(
        f"select not exists(select 1 from {PRIV}a4_publications where event_id='{old}');")=="t")

    expected_fields={"event_id","title","organization_id","organization_name","published_at","finalized_at",
                     "dispute_deadline","status","category","required_checkpoint_count","accepted_checkpoint_count","assessed_centavos"}
    reg=own_list(regular)
    check("own regular original projection only",len(reg)==1 and set(reg[0])==expected_fields
          and reg[0]["event_id"]==event and reg[0]["status"]=="INCOMPLETE" and reg[0]["category"]=="regular"
          and reg[0]["required_checkpoint_count"]==2 and reg[0]["accepted_checkpoint_count"]==1
          and reg[0]["assessed_centavos"]==5000)
    d=rpc(regular,detail(event))
    check("detail equals original list projection",{k:v for k,v in d.items() if k!="checkpoints"}==reg[0])
    check("required missed and accepted zero-rate slots",[(x["required"],x["rate_centavos"],x["accepted_evidence"],x["missed_centavos"])
           for x in d["checkpoints"]]==[(True,5000,False,5000),(True,0,True,0)])
    check("checkpoint fields narrow",all(set(x)=={"checkpoint_id","checkpoint_label","checkpoint_direction",
           "checkpoint_sort_order","required","rate_centavos","accepted_evidence","missed_centavos"} for x in d["checkpoints"]))
    d=rpc(absent,detail(event))
    check("zero-rate miss still required",d["status"]=="ABSENT" and d["required_checkpoint_count"]==2
          and d["checkpoints"][1]["required"] and not d["checkpoints"][1]["accepted_evidence"]
          and d["checkpoints"][1]["missed_centavos"]==0)
    d=rpc(HEAD,detail(event))
    check("officer optional winner and NOT_REQUIRED",d["category"]=="officer" and d["status"]=="NOT_REQUIRED"
          and d["required_checkpoint_count"]==d["accepted_checkpoint_count"]==d["assessed_centavos"]==0
          and d["checkpoints"][0]["accepted_evidence"] and not d["checkpoints"][0]["required"])
    check("fixed snapshot paging",own_list(HEAD)==own_list(HEAD,1,0)+own_list(HEAD,1,1)
          and [x["event_id"] for x in own_list(HEAD)]==[second,event] and own_list(HEAD,1,2)==[])
    for target in (old,second,later,a2.uid(9,99)):
        denied(regular,detail(target),UNAVAILABLE)
    denied(ADMIN,detail(event),UNAVAILABLE)
    check("linked nonparticipant empty",own_list(empty)==[])
    denied(empty,detail(event),UNAVAILABLE)
    # Current identity changes are observed without changing the simulated caller.
    for change,restore in [
        (f"update auth.users set email_confirmed_at=null where id='{regular}';",f"update auth.users set email_confirmed_at=now() where id='{regular}';"),
        ("update public.students set active=false where student_id='A2-CI-PARTIAL';","update public.students set active=true where student_id='A2-CI-PARTIAL';"),
        (f"update auth.users set email='a4-ci-conflict@hnu.edu.ph' where id='{regular}';",f"update auth.users set email='a4-ci-regular@hnu.edu.ph' where id='{regular}';"),
        (f"delete from public.profiles where user_id='{regular}';",f"insert into public.profiles(user_id,student_id) values('{regular}','A2-CI-PARTIAL');")
    ]:
        sql(change)
        denied(regular,"public.list_my_published_attendance_v1()",UNAVAILABLE)
        denied(regular,detail(event),UNAVAILABLE)
        sql(restore)
        check("restored current identity",own_list(regular)==reg)
    duplicate=a2.uid(1,99)
    sql(f"insert into auth.users(id,instance_id,aud,role,email,created_at,updated_at) values "
        f"('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','A4-CI-REGULAR@hnu.edu.ph',now(),now());")
    denied(regular,"public.list_my_published_attendance_v1()",UNAVAILABLE)
    denied(regular,detail(event),UNAVAILABLE)
    sql(f"delete from auth.users where id='{duplicate}';")
    check("publication remains original after replay and identity changes",own_list(regular)==reg)


if __name__=="__main__":
    mode=sys.argv[1] if len(sys.argv)==2 else ""
    if mode in ("upgrade-seed","upgrade-check"):
        upgrade(mode)
    elif mode=="runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
