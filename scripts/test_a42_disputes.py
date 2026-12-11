#!/usr/bin/env python3
"""A4.2 isolated synthetic regression and populated upgrade. No hosted access."""
import json
import os
from pathlib import Path
import subprocess
import re
import sys

import test_a4_publication as a4

a2, b1 = a4.a2, a4.b1
sql, rpc, rows, q = a4.sql, a4.rpc, a4.rows, a4.q
HEAD, ADMIN, STAFF, ORG = a4.HEAD, a4.ADMIN, a4.STAFF, a4.ORG
P = "offline_b1_private."
REGULAR, ABSENT, EMPTY, PRESENT, DELEGATE, NONSTUDENT = [a2.uid(1,n) for n in range(10,16)]
UNAVAILABLE = "Dispute unavailable"

def check(label, condition):
    assert condition, label
    print("A42_PASS " + label, flush=True)

# Match the precise domain error, not just a failed process. Never print
# SQL, Auth identifiers, returned rows, stderr context or unexpected data.
DENIAL_CODES = {
    UNAVAILABLE: "42501",
    "Invalid dispute request": "22023",
    "Invalid dispute page": "22023",
    "Stale review grant": "55000",
    "Stale review authority": "55000",
    "Stale dispute decision": "55000",
    "Dispute deadline elapsed": "55000",
    "Dispute request conflicts": "23505",
    "Dispute already submitted": "23505",
    "A42 synthetic failure": "P0001",
}

def denied(actor, expr, message):
    expected_code = DENIAL_CODES[message]
    p = subprocess.run(b1.PSQL + ["-v", "VERBOSITY=verbose"],
                       input=b1.as_actor(actor, "select " + expr + ";"),
                       text=True, capture_output=True, timeout=30)
    match = re.search(r"(?m)^ERROR:[ \t]+([0-9A-Z]{5}):[ \t]*([^\r\n]*)", p.stderr)
    code, primary = match.groups() if match else ("missing", "")
    # Allow only fixed domain text and the shape of a known SQL name-resolution
    # error. Unexpected primary text may include input data; redact it.
    if primary in DENIAL_CODES:
        safe_message = primary
    elif code == "42702":
        safe_message = "ambiguous column reference (identifier redacted)"
    else:
        safe_message = "[redacted unexpected primary message]" if primary else "[no primary error]"
    check(f"denial expected={expected_code}/{message}; exit={p.returncode}; "
          f"actual={code}/{safe_message}",
          p.returncode != 0 and code == expected_code and primary == message)

def setup_actors():
    a2.actors()
    for actor,email,sid in (
        (REGULAR,"a42-ci-regular@hnu.edu.ph","A2-CI-PARTIAL"),
        (ABSENT,"a42-ci-absent@hnu.edu.ph","A2-CI-ABSENT"),
        (EMPTY,"a42-ci-empty@hnu.edu.ph","A2-CI-EXCLUDED"),
        (PRESENT,"a42-ci-present@hnu.edu.ph","A2-CI-PRESENT"),
    ):
        a4.identity(actor,email,sid)
    sql("""
insert into public.students(student_id,full_name,program_code,year_level,institutional_email) values
('A42-CI-ADMIN','Synthetic admin student','BSIT',1,'a2-ci-admin@hnu.edu.ph'),
('A42-CI-DELEGATE','Synthetic delegate','OTHER',3,null);
""")
    check("admin exact identity linked",rpc(ADMIN,"public.onboard_student_identity()")["status"]=="linked")
    a4.identity(DELEGATE,"a42-ci-delegate@hnu.edu.ph","A42-CI-DELEGATE")
    a4.identity(NONSTUDENT,"a42-ci-unlinked-admin@hnu.edu.ph")
    sql(f"insert into public.platform_admins(user_id) values('{NONSTUDENT}');"
        f"insert into public.organization_memberships(organization_id,user_id,role,granted_by) "
        f"values('{ORG}','{DELEGATE}','staff','{ADMIN}');")

def published(n, captures, officer_required=False):
    e,c1,c2,assignment,_ = a2.setup(n,a2.MIXED,officer_required)
    a4.finish(e,c1,c2,assignment,n,[(sid,c1 if slot==1 else c2,"approve") for sid,slot in captures])
    rpc(HEAD,f"public.finalize_event_obligations_v2('{e}')")
    return e,c1,c2

def snapshot(runtime=False):
    out=a4.snapshot()
    for t in ("a4_enabled_organizations","a4_event_config","a4_publications"):
        out[P+t]=json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by to_jsonb(x)::text collate \"C\"),'[]') from {P}{t} x;"))
    if runtime:
        for t in ("public.organization_memberships","public.students","public.profiles"):
            out.pop(t)
    return out

def no_new_rows():
    return sql(f"select not exists(select 1 from {P}a42_review_grants) and "
               f"not exists(select 1 from {P}a42_disputes) and not exists(select 1 from {P}a42_decisions);")=="t"

def upgrade(mode):
    path=Path(os.environ["RUNNER_TEMP"])/"a42-upgrade.json"
    if mode=="upgrade-seed":
        check("exact 18 migration baseline",sql("select count(*) from supabase_migrations.schema_migrations;")=="18")
        a2.entry.upgrade("correction-seed")
        legacy_path=Path(os.environ["RUNNER_TEMP"])/"hnu-dash-entry-correction-snapshot.json"
        legacy=json.loads(legacy_path.read_text())["replays"]
        legacy_path.unlink()
        setup_actors()
        sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
        e,c1,c2=published(81,[("A2-CI-PARTIAL",2)])
        expressions=[a4.creation(e),f"public.finalize_event_obligations_v2('{e}')"]
        path.write_text(json.dumps(dict(snapshot=snapshot(),event=e,legacy=legacy,
            receipts=[(expr,rpc(HEAD,expr)) for expr in expressions],
            own=rpc(REGULAR,a4.detail(e)),listing=a4.own_list(REGULAR))))
    else:
        before=json.loads(path.read_text())
        check("exact original populated A4.1 rows and deadline unchanged",snapshot()==before["snapshot"])
        check("no grants or disputes backfilled",no_new_rows())
        for expr,receipt in before["receipts"]:
            check("original A2/A4.1 replay exact",rpc(HEAD,expr)==receipt)
        for actor,expr,receipt in before["legacy"]:
            b1.same_receipt(receipt,rpc(actor,expr))
        check("legacy wire fields unchanged",set(rows(b1.HEAD,f"jsonb_agg(to_jsonb(x)) from public.get_event_finalized_results('{b1.E(103)}') x")[0])=={
            "event_id","student_id","status","required_checkpoint_count","accepted_checkpoint_count","finalized_at","finalized_by"})
        check("B2 wire fields unchanged",set(rows(a2.entry.b2.HEAD,f"public.get_event_finalized_results_v2('{a2.entry.b2.E(2)}')")[0])=={
            "event_id","student_id","status","required_checkpoint_count","accepted_checkpoint_count"})
        check("old A4.1 own wire exact",rpc(REGULAR,a4.detail(before["event"]))==before["own"] and a4.own_list(REGULAR)==before["listing"])
        check("new projection initially equals original",rpc(REGULAR,effective(before["event"]))["effective"]["assessed_centavos"]==before["own"]["assessed_centavos"])
        check("original rows unchanged after replay",snapshot()==before["snapshot"])
        path.unlink()

def grant(active,rev,n,membership=1,target=DELEGATE,head=1,org=ORG):
    return f"public.set_dispute_review_grant_v1('{org}','{target}',{str(active).lower()},{head},{membership},{rev},'{a2.uid(8,n)}')"

def get_grant(target=DELEGATE,org=ORG):
    return f"public.get_dispute_review_grant_v1('{org}','{target}')"

def review_events(org=ORG,limit=100,offset=0):
    return f"public.list_review_events_v1('{org}',{limit},{offset})"

def review_event(event,org=ORG):
    return f"public.get_review_event_v1('{org}','{event}')"

def grant_state(target=DELEGATE,org=ORG):
    return f"public.get_dispute_review_grant_v2('{org}','{target}')"

def escalation_read(event,dispute,org=ORG):
    return f"public.get_event_dispute_escalation_v1('{org}','{event}','{dispute}')"

def assert_grant_state(head,target,recorded,recorded_membership,org=ORG):
    old=rpc(head,get_grant(target,org))
    extended=rpc(head,grant_state(target,org))
    check("grant v2 exact v1 complement",
          extended==dict(old,recorded_active=recorded,recorded_membership_revision=recorded_membership))
    return extended

def assert_escalation(actor,event,dispute,revision,eligible,org=ORG):
    check("explicit case escalation fence",
          rpc(actor,escalation_read(event,dispute,org))==dict(
              organization_id=org,event_id=event,dispute_id=dispute,revision=revision,
              eligible=eligible,escalation_authority_token="admin" if eligible else None))

def submit(event,cp,n,reason="Synthetic factual reason"):
    return f"public.submit_attendance_dispute_v1('{event}','{cp}','{a2.uid(9,n)}',{q(reason)})"

def decide(event,dispute,n,token,outcome,rev=1,escalation=False,reason="Synthetic factual decision",examined=True):
    return (f"public.decide_attendance_dispute_v1('{event}','{dispute}','{a2.uid(10,n)}',{rev},{q(token)},"
            f"{q(outcome)},{q(reason)},{str(examined).lower()},{str(escalation).lower()})")

def effective(event):
    return f"public.get_my_effective_attendance_v1('{event}')"

def listing(event,limit=100,offset=0):
    return f"public.list_event_disputes_v1('{event}',{limit},{offset})"

def review_detail(event,dispute):
    return f"public.get_event_dispute_v1('{event}','{dispute}')"

def blocked(label,actor,expr,other,contender_expr,during_hold=None):
    first=b1.session(label+"-first",actor,expr,True)
    second=None
    try:
        b1.barrier(label+"-first",False)
        second=b1.session(label+"-second",other,contender_expr)
        b1.result(second,"lock timeout")
        if during_hold is not None:
            during_hold()
        out=b1.result(first)
        check(label+" competing transaction blocked",True)
        return out
    finally:
        for p in (first,second):
            if p is not None and p.poll() is None:
                p.terminate()
                p.communicate(timeout=15)

def publication_times(event):
    return json.loads(sql(f"select jsonb_build_object('published_at',published_at,'deadline',dispute_deadline) from {P}a4_publications where event_id='{event}';"))

def set_deadline_fixture(event,deadline):
    # Disposable, privileged clock fixture only. A4.1 guard is restored before
    # any RPC invocation. Preserve the table's elapsed-day CHECK; deliberately
    # age this publication independently of original finalization for the test.
    sql(f"begin; alter table {P}a4_publications disable trigger a4_publication_guard;"
        f"update {P}a4_publications set dispute_deadline={q(deadline)}::timestamptz,"
        f"published_at={q(deadline)}::timestamptz-make_interval(hours=>grace_days*24) where event_id='{event}';"
        f"alter table {P}a4_publications enable trigger a4_publication_guard; commit;")

def deadline_after_lock(event,cp):
    original=publication_times(event)
    deadline=sql("select clock_timestamp()+interval '6 seconds';")
    set_deadline_fixture(event,deadline)
    processes=[]
    try:
        def start(statement):
            p=subprocess.Popen(b1.PSQL,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            processes.append(p)
            p.stdin.write(statement)
            p.stdin.close()
            p.stdin=None
            return p
        holder=start(f"begin; set application_name='a42-deadline-holder';"
            f"select id from public.events where id='{event}' for update;"
            f"select pg_sleep_until({q(deadline)}::timestamptz+interval '50 milliseconds');"
            "select exists(select 1 from pg_stat_activity where application_name='a42-deadline-contender' "
            "and cardinality(pg_blocking_pids(pid))>0); commit;")
        b1.barrier("a42-deadline-holder",False)
        contender=start(f"begin; set application_name='a42-deadline-contender';"
            f"set local role authenticated; select set_config('request.jwt.claim.sub','{REGULAR}',true);"
            f"select pg_sleep_until({q(deadline)}::timestamptz-interval '100 milliseconds');"
            f"select clock_timestamp()<{q(deadline)}::timestamptz;"
            f"select {submit(event,cp,91)}; commit;")
        out,err=holder.communicate(timeout=20)
        check("actual contender waiting on event parent before release",holder.returncode==0 and out.splitlines()[-1]=="t")
        out,err=contender.communicate(timeout=20)
        check("request entered before deadline but rejected after lock",contender.returncode!=0
              and out.splitlines()[-1]=="t" and "Dispute deadline elapsed" in err)
        denied(REGULAR,submit(event,cp,92),"Dispute deadline elapsed")
        check("no expired receipt",sql(f"select not exists(select 1 from {P}a42_disputes where event_id='{event}' and student_id='A2-CI-PARTIAL' and checkpoint_id='{cp}');")=="t")
    finally:
        for p in processes:
            if p.poll() is None:
                p.terminate()
                p.communicate(timeout=15)
        set_deadline_fixture(event,original["deadline"])
        check("deadline fixture restored exactly",publication_times(event)==original)

def injected_failure(table,actor,expr,check_sql):
    sql(f"create function public.a42_ci_failure() returns trigger language plpgsql as $$begin raise exception 'A42 synthetic failure'; end;$$;"
        f"create trigger a42_ci_failure after insert on {P}{table} for each row execute function public.a42_ci_failure();")
    try:
        denied(actor,expr,"A42 synthetic failure")
        check("atomic rollback "+table,sql(check_sql)=="t")
    finally:
        sql(f"drop trigger a42_ci_failure on {P}{table}; drop function public.a42_ci_failure();")

def runtime():
    setup_actors()
    check("authorized empty review organization",rpc(HEAD,review_events())==dict(organization_id=ORG,authority_token="head:1",items=[]))
    old,oc1,oc2=published(20,[])
    sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
    event,c1,c2=published(21,[("A2-CI-HEAD",1),("A2-CI-PARTIAL",2),("A2-CI-PRESENT",1),("A2-CI-PRESENT",2)],True)
    second,d1,d2=published(22,[])
    original=snapshot(runtime=True)
    orig_detail=rpc(REGULAR,a4.detail(event))
    orig_list=a4.own_list(REGULAR)
    check("no unintended delegation or request",no_new_rows())
    check("empty linked caller",rows(EMPTY,"public.list_my_effective_attendance_v1()")==[])
    for actor in (STAFF,DELEGATE,EMPTY,NONSTUDENT):
        denied(actor,listing(event),UNAVAILABLE)
    denied(NONSTUDENT,effective(event),UNAVAILABLE)
    denied(HEAD,listing(old),UNAVAILABLE)
    denied(HEAD,listing(a2.uid(9,99)),UNAVAILABLE)
    denied(STAFF,get_grant(),UNAVAILABLE)
    denied(ADMIN,grant(True,0,1),UNAVAILABLE)
    check("Admin without scoped Head cannot persist grant history",no_new_rows())
    denied(STAFF,grant(True,0,1),UNAVAILABLE)
    denied(HEAD,grant(True,0,1,org=a2.OTHER),UNAVAILABLE)
    denied(HEAD,grant(True,0,1,target=HEAD),UNAVAILABLE)
    check("all unauthorized grant attempts leave history empty",no_new_rows())
    check("head gets initial guarded revisions",rpc(HEAD,get_grant())==dict(organization_id=ORG,user_id=DELEGATE,head_revision="1",membership_revision="1",revision="0",active=False))
    assert_grant_state(HEAD,DELEGATE,None,None)
    denied(ADMIN,grant_state(),UNAVAILABLE)
    denied(DELEGATE,grant_state(),UNAVAILABLE)
    denied(HEAD,grant_state(HEAD),UNAVAILABLE)
    denied(HEAD,grant_state(DELEGATE,a2.OTHER),UNAVAILABLE)
    g=rpc(HEAD,grant(True,0,1))
    assert_grant_state(HEAD,DELEGATE,True,"1")
    b1.same_receipt(g,rpc(HEAD,grant(True,0,1)))
    denied(HEAD,grant(False,0,1),"Dispute request conflicts")
    check("grant revision and authority",g["revision"]=="1" and rpc(DELEGATE,listing(event))["authority_token"]=="delegate:1:1")
    check("grant does not assign scanner",sql(f"select not exists(select 1 from public.event_staff where staff_user_id='{DELEGATE}');")=="t")
    check("authorized empty dispute list retains exact event binding",
          rpc(DELEGATE,listing(second))==dict(event_id=second,authority_token="delegate:1:1",items=[])
          and rpc(DELEGATE,review_event(second))["organization_id"]==ORG)
    denied(DELEGATE,grant(True,0,1,target=STAFF),UNAVAILABLE)
    check("onward delegation denial leaves only authorized grant",sql(f"select count(*) from {P}a42_review_grants;")=="1")

    for actor,ev,cp in ((REGULAR,event,c2),(PRESENT,event,c1),(HEAD,event,c1),(EMPTY,event,c1),(REGULAR,old,oc1),(REGULAR,a2.uid(9,99),c1),(NONSTUDENT,event,c1)):
        denied(actor,submit(ev,cp,1),UNAVAILABLE)
    for reason in (" \t\n","x"*1001):
        denied(REGULAR,submit(event,c1,1,reason),"Invalid dispute request")
    req=submit(event,c1,1)
    regular=blocked("duplicate-submission",REGULAR,req,REGULAR,req)
    b1.same_receipt(regular,rpc(REGULAR,req))
    denied(REGULAR,submit(event,c1,1,"Changed payload"),"Dispute request conflicts")
    denied(REGULAR,submit(event,c1,2),"Dispute already submitted")
    rid=regular["dispute_id"]
    abs_req=submit(event,c1,3)
    injected_failure("a42_disputes",ABSENT,abs_req,
        f"select not exists(select 1 from {P}a42_disputes where actor_id='{ABSENT}' and request_id='{a2.uid(9,3)}');")
    aid=rpc(ABSENT,abs_req)["dispute_id"]
    zid=rpc(ABSENT,submit(event,c2,4))["dispute_id"]
    hid=rpc(HEAD,submit(event,c2,5))["dispute_id"]
    did=rpc(DELEGATE,submit(event,c2,6))["dispute_id"]
    mid=rpc(ADMIN,submit(event,c1,7))["dispute_id"]
    check("pending does not alter assessment",rpc(REGULAR,effective(event))["effective"]["assessed_centavos"]==5000)
    pending=rpc(ABSENT,effective(event))
    check("pending zero-rate miss remains required",pending["effective"]["required_checkpoint_count"]==2
          and pending["effective"]["status"]=="ABSENT" and pending["effective"]["assessed_centavos"]==5000
          and pending["checkpoints"][1]["effective_required"] and pending["checkpoints"][1]["effective_missed_centavos"]==0)
    for actor,disp,token in ((HEAD,hid,"head:1"),(DELEGATE,did,"delegate:1:1"),(ADMIN,mid,"admin")):
        denied(actor,decide(event,disp,1,token,"APPROVED_EXCUSE"),UNAVAILABLE)
        denied(actor,review_detail(event,disp),UNAVAILABLE)
        if actor==ADMIN:
            denied(actor,listing(event),UNAVAILABLE)
        else:
            check("self dispute excluded from scoped list",all(x["dispute_id"]!=disp for x in rpc(actor,listing(event))["items"]))
    denied(NONSTUDENT,decide(event,rid,1,"admin","APPROVED_EXCUSE"),UNAVAILABLE)
    denied(ADMIN,decide(event,rid,1,"admin","APPROVED_EXCUSE"),UNAVAILABLE)
    denied(ADMIN,review_detail(event,rid),UNAVAILABLE)
    denied(ADMIN,decide(event,hid,1,"admin","APPROVED_EXCUSE"),UNAVAILABLE)
    denied(ADMIN,review_detail(event,hid),UNAVAILABLE)
    check("ordinary Admin and partially conflicted denials persist no decisions",
          sql(f"select count(*) from {P}a42_decisions;")=="0")
    denied(DELEGATE,decide(event,rid,1,"delegate:1:1","APPROVED_EXCUSE",2,True),UNAVAILABLE)

    duplicate=a2.uid(1,99)
    sql(f"insert into auth.users(id,instance_id,aud,role,email,created_at,updated_at) values "
        f"('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','A42-CI-DELEGATE@hnu.edu.ph',now(),now());")
    denied(DELEGATE,listing(event),UNAVAILABLE)
    denied(DELEGATE,decide(event,rid,1,"delegate:1:1","REJECTED"),UNAVAILABLE)
    sql(f"delete from auth.users where id='{duplicate}';")
    sql(f"update auth.users set email_confirmed_at=null where id='{ADMIN}';")
    denied(ADMIN,decide(event,rid,1,"admin","REJECTED"),UNAVAILABLE)
    sql(f"update auth.users set email_confirmed_at=now() where id='{ADMIN}';")
    check("current delegate restored",rpc(DELEGATE,listing(event))["authority_token"]=="delegate:1:1")
    ordinary=decide(event,rid,1,"delegate:1:1","REJECTED")
    rejection=blocked("review-first",DELEGATE,ordinary,HEAD,grant(False,1,2))
    b1.same_receipt(rejection,rpc(DELEGATE,ordinary))
    assert_escalation(ADMIN,event,rid,2,True)
    assert_escalation(HEAD,event,rid,2,False)
    assert_escalation(HEAD,event,aid,1,False)
    denied(NONSTUDENT,escalation_read(event,rid),UNAVAILABLE)
    denied(ADMIN,escalation_read(event,mid),UNAVAILABLE)
    denied(ADMIN,escalation_read(second,rid),UNAVAILABLE)
    denied(ADMIN,escalation_read(event,rid,a2.OTHER),UNAVAILABLE)
    # A dual-role Head must retain the old ordinary token while the new
    # case-specific read independently supplies the exact Admin fence.
    ordinary_detail=rpc(HEAD,review_detail(event,rid))
    sql(f"insert into public.platform_admins(user_id) values('{HEAD}');")
    try:
        check("dual-role old case read unchanged",rpc(HEAD,review_detail(event,rid))==ordinary_detail
              and ordinary_detail["authority_token"]=="head:1")
        assert_escalation(HEAD,event,rid,2,True)
        assert_escalation(HEAD,event,aid,1,False)
        denied(HEAD,escalation_read(event,hid),UNAVAILABLE)
    finally:
        sql(f"delete from public.platform_admins where user_id='{HEAD}';")
    assert_escalation(HEAD,event,rid,2,False)
    check("Admin discovers only ordinary rejection",
          [x["dispute_id"] for x in rpc(ADMIN,listing(event))["items"]]==[rid]
          and rpc(ADMIN,review_detail(event,rid))["authority_token"]=="admin")
    denied(ADMIN,review_detail(event,aid),UNAVAILABLE)
    denied(ADMIN,review_detail(event,hid),UNAVAILABLE)
    denied(ADMIN,review_detail(second,rid),UNAVAILABLE)
    revoked=rpc(HEAD,grant(False,1,2))
    assert_grant_state(HEAD,DELEGATE,False,"1")
    denied(DELEGATE,review_events(),UNAVAILABLE)
    denied(DELEGATE,review_event(event),UNAVAILABLE)
    b1.same_receipt(revoked,rpc(HEAD,grant(False,1,2)))
    denied(DELEGATE,ordinary,UNAVAILABLE)
    denied(HEAD,grant(True,0,1),"Stale review grant")
    rpc(HEAD,grant(True,2,3))
    denied(DELEGATE,ordinary,"Stale review authority")
    denied(DELEGATE,decide(event,aid,2,"delegate:1:1","APPROVED_EXCUSE"),"Stale review authority")
    blocked("revoke-first",HEAD,grant(False,3,4),DELEGATE,decide(event,aid,2,"delegate:1:3","APPROVED_EXCUSE"))
    denied(DELEGATE,listing(event),UNAVAILABLE)
    rpc(HEAD,grant(True,4,5))
    for active,rev in ((False,1),(True,2)):
        result=rpc(HEAD,f"public.update_head_staff('{ORG}','{DELEGATE}',{str(active).lower()},{rev})")
        check("membership tenure changed",result["status"]=="updated" and result["membership"]["revision"]==str(rev+1))
        denied(DELEGATE,listing(event),UNAVAILABLE)
    check("rejoined membership does not revive old grant",not rpc(HEAD,get_grant())["active"])
    stale=assert_grant_state(HEAD,DELEGATE,True,"1")
    check("recorded grant stays active but ineffective",stale["active"] is False and stale["membership_revision"]=="3" and stale["revision"]=="5")
    denied(DELEGATE,review_events(),UNAVAILABLE)
    denied(DELEGATE,review_event(event),UNAVAILABLE)
    denied(HEAD,grant(True,4,5),"Stale review grant")
    rpc(HEAD,grant(True,5,6,membership=3))
    check("fresh grant binds new tenure",rpc(DELEGATE,listing(event))["authority_token"]=="delegate:3:6")
    for role,rev in (("leader",3),("staff",4)):
        result=rpc(ADMIN,f"public.update_org_member('{ORG}','{DELEGATE}','{role}',true,{rev})")
        check("role tenure changed",result["status"]=="updated" and result["membership"]["revision"]==str(rev+1))
        if role=="leader":
            check("new Head authority independent of prior grant",rpc(DELEGATE,listing(event))["authority_token"]=="head:4")
            denied(DELEGATE,decide(event,aid,2,"delegate:3:6","APPROVED_EXCUSE"),"Stale review authority")
    denied(DELEGATE,listing(event),UNAVAILABLE)
    rpc(HEAD,grant(True,6,7,membership=5))
    denied(DELEGATE,decide(event,aid,2,"delegate:3:6","APPROVED_EXCUSE"),"Stale review authority")
    check("fresh role-tenure token",rpc(DELEGATE,listing(event))["authority_token"]=="delegate:5:7")
    denied(HEAD,decide(event,rid,20,"head:1","APPROVED_EXCUSE",2,True),UNAVAILABLE)
    denied(ADMIN,decide(event,aid,20,"admin","APPROVED_EXCUSE",2,True),"Stale dispute decision")

    # Already-admitted decisions and submission replays remain valid after deadline.
    times=publication_times(event)
    set_deadline_fixture(event,sql("select clock_timestamp()-interval '1 second';"))
    try:
        b1.same_receipt(regular,rpc(REGULAR,req))
        denied(ABSENT,submit(event,c1,21),"Dispute already submitted")
        exc=decide(event,aid,3,"head:1","APPROVED_EXCUSE")
        injected_failure("a42_decisions",HEAD,exc,
            f"select not exists(select 1 from {P}a42_decisions where dispute_id='{aid}');")
        check("rollback leaves pending and original amount",rpc(ABSENT,effective(event))["effective"]["assessed_centavos"]==5000)
        approved=rpc(HEAD,exc)
        b1.same_receipt(approved,rpc(HEAD,exc))
        denied(HEAD,decide(event,aid,3,"head:1","REJECTED"),"Dispute request conflicts")
        denied(ADMIN,decide(event,aid,21,"admin","REJECTED",2,True),"Stale dispute decision")
        credit=decide(event,zid,4,"delegate:5:7","APPROVED_ATTENDANCE_CORRECTION")
        rpc(DELEGATE,credit)
        escal=decide(event,rid,5,"admin","APPROVED_ATTENDANCE_CORRECTION",2,True)
        escalation=blocked("competing-escalation",ADMIN,escal,ADMIN,decide(event,rid,6,"admin","APPROVED_EXCUSE",2,True))
        b1.same_receipt(escalation,rpc(ADMIN,escal))
        assert_escalation(HEAD,event,rid,3,False)
        assert_escalation(HEAD,event,aid,2,False)
        sql(f"insert into public.platform_admins(user_id) values('{HEAD}');")
        try:
            assert_escalation(HEAD,event,rid,3,False)
            assert_escalation(HEAD,event,aid,2,False)
        finally:
            sql(f"delete from public.platform_admins where user_id='{HEAD}';")
        denied(ADMIN,escalation_read(event,rid),UNAVAILABLE)
        denied(ADMIN,escalation_read(event,aid),UNAVAILABLE)
        denied(ADMIN,review_detail(event,rid),UNAVAILABLE)
        denied(ADMIN,listing(event),UNAVAILABLE)
        denied(ADMIN,decide(event,rid,6,"admin","APPROVED_EXCUSE",2,True),"Stale dispute decision")
        denied(HEAD,decide(event,rid,7,"head:1","REJECTED"),"Stale dispute decision")
    finally:
        set_deadline_fixture(event,times["deadline"])
        check("original deadline restored",publication_times(event)==times)
    # Concurrent ordinary decisions: only first can commit.
    blocked("competing-ordinary",HEAD,decide(event,mid,8,"head:1","REJECTED"),DELEGATE,
            decide(event,mid,9,"delegate:5:7","APPROVED_EXCUSE"))
    denied(DELEGATE,decide(event,mid,9,"delegate:5:7","APPROVED_EXCUSE"),"Stale dispute decision")
    denied(ADMIN,decide(event,mid,9,"admin","APPROVED_EXCUSE",2,True),UNAVAILABLE)
    rpc(HEAD,decide(event,did,10,"head:1","REJECTED"))
    denied(ADMIN,decide(event,did,9,"admin","APPROVED_EXCUSE"),UNAVAILABLE)
    for cp,n in ((d1,30),(d2,31)):
        disp=rpc(ABSENT,submit(second,cp,n))["dispute_id"]
        rpc(HEAD,decide(second,disp,n,"head:1","APPROVED_EXCUSE"))
    deadline_after_lock(second,d1)
    e=rpc(REGULAR,effective(event))
    check("rejected then Admin credit preserves original",e["original"]["assessed_centavos"]==5000 and e["original"]["status"]=="INCOMPLETE"
          and e["effective"]["status"]=="PRESENT" and e["effective"]["assessed_centavos"]==0
          and e["effective"]["required_checkpoint_count"]==e["effective"]["satisfied_checkpoint_count"]==2
          and [x["disposition"] for x in e["checkpoints"]]==["reviewer-credited","scanned"]
          and [x["status"] for x in e["checkpoints"][0]["dispute"]["decisions"]]==["REJECTED","APPROVED_ATTENDANCE_CORRECTION"])
    e=rpc(ABSENT,effective(event))
    check("mixed excused and zero-rate reviewer credit",e["original"]["status"]=="ABSENT" and e["effective"]["status"]=="PRESENT"
          and e["effective"]["required_checkpoint_count"]==e["effective"]["satisfied_checkpoint_count"]==1
          and e["effective"]["assessed_centavos"]==0 and e["effective"]["revision"]==4
          and [x["disposition"] for x in e["checkpoints"]]==["excused","reviewer-credited"])
    e=rpc(ABSENT,effective(second))
    check("all excused becomes NOT_REQUIRED",e["effective"]["status"]=="NOT_REQUIRED" and e["effective"]["required_checkpoint_count"]==0
          and e["effective"]["satisfied_checkpoint_count"]==0 and e["effective"]["excused_checkpoint_count"]==2)
    e=rpc(HEAD,effective(event))
    check("optional original winner preserved separately",e["checkpoints"][0]["disposition"]=="optional"
          and e["checkpoints"][0]["accepted_evidence"] and not e["checkpoints"][0]["effective_satisfied"])
    check("original A4.1 RPCs byte-equivalent JSON",rpc(REGULAR,a4.detail(event))==orig_detail and a4.own_list(REGULAR)==orig_list)
    all_items=rpc(HEAD,listing(event))["items"]
    check("reviewer paging fixed snapshot",all_items==rpc(HEAD,listing(event,2,0))["items"]+rpc(HEAD,listing(event,100,2))["items"]
          and len(all_items)==5 and rpc(HEAD,review_detail(event,rid))["student_id"]=="A2-CI-PARTIAL")
    denied(HEAD,review_detail(second,rid),UNAVAILABLE)
    denied(EMPTY,review_detail(event,rid),UNAVAILABLE)
    for limit,offset in ((0,0),(101,0),(1,-1),("null",0),(1,"null")):
        denied(HEAD,listing(event,limit,offset),"Invalid dispute page")
        denied(REGULAR,f"public.list_my_effective_attendance_v1({limit},{offset})","Invalid dispute page")
    all_own=rows(REGULAR,"public.list_my_effective_attendance_v1()")
    check("own paging and no other student selector",all_own==rows(REGULAR,"public.list_my_effective_attendance_v1(1,0)")+
          rows(REGULAR,"public.list_my_effective_attendance_v1(1,1)") and len(all_own)==2
          and all(set(x)=={"original","effective"} for x in all_own))
    denied(EMPTY,effective(event),UNAVAILABLE)
    sql(f"update auth.users set email_confirmed_at=null where id='{REGULAR}';")
    denied(REGULAR,req,UNAVAILABLE)
    denied(REGULAR,effective(event),UNAVAILABLE)
    sql(f"update auth.users set email_confirmed_at=now() where id='{REGULAR}';")
    b1.same_receipt(regular,rpc(REGULAR,req))
    for table in ("a42_review_grants","a42_disputes","a42_decisions"):
        try:
            sql(f"delete from {P}{table};")
        except AssertionError as exc:
            check("immutable "+table,"Dispute history immutable" in str(exc))
        else:
            raise AssertionError("history delete allowed")
    check("all original frozen evidence, publications and receipts unchanged",snapshot(runtime=True)==original)
    other_event=r2_admin_boundaries(event,second,hid,did,mid)
    consumer_discovery(old,event,second,other_event,rid)

def r2_admin_boundaries(event,second,hid,did,mid):
    # Separate actually published other-organization case; reuse accepted
    # synthetic setup/closure/finalization, restore Python fixture globals.
    other=a2.OTHER
    sql(f"insert into public.organization_memberships(organization_id,user_id,role,granted_by) "
        f"values('{other}','{DELEGATE}','staff','{ADMIN}');"
        f"insert into {P}entry_enabled_organizations values('{other}');"
        f"insert into {P}a2_enabled_organizations values('{other}');"
        f"insert into {P}a4_enabled_organizations values('{other}');")
    rpc(ADMIN,f"public.set_organization_population_v2('{other}',{a2.j(a2.POP)})")
    saved=(a2.ORG,a2.HEAD,a2.STAFF,a4.HEAD,a4.STAFF)
    try:
        a2.ORG,a2.HEAD,a2.STAFF,a4.HEAD,a4.STAFF=other,STAFF,DELEGATE,STAFF,DELEGATE
        oe,oc1,oc2,assignment,_=a2.setup(23)
        a4.finish(oe,oc1,oc2,assignment,23,[])
        rpc(STAFF,f"public.finalize_event_obligations_v2('{oe}')")
    finally:
        a2.ORG,a2.HEAD,a2.STAFF,a4.HEAD,a4.STAFF=saved
    foreign=rpc(REGULAR,submit(oe,oc1,100))["dispute_id"]
    before=snapshot(runtime=True)
    # hid is the Head's own pending dispute; did is an ordinary rejection;
    # mid is an ordinary rejection of the Admin's own request.
    def admin_denied():
        denied(ADMIN,review_detail(event,hid),UNAVAILABLE)
        denied(ADMIN,decide(event,hid,100,"admin","REJECTED"),UNAVAILABLE)
        check("Admin conflict denial leaves no first-instance decision",
              sql(f"select count(*) from {P}a42_decisions where dispute_id='{hid}';")=="0")
    admin_denied()  # verified nonconflicted delegate still available
    denied(ADMIN,listing(oe),UNAVAILABLE)
    denied(ADMIN,review_detail(oe,foreign),UNAVAILABLE)
    denied(ADMIN,decide(oe,foreign,101,"admin","REJECTED"),UNAVAILABLE)
    denied(ADMIN,review_detail(oe,did),UNAVAILABLE)
    denied(HEAD,listing(oe),UNAVAILABLE)
    check("Admin sees ordinary rejection but not own rejection or ordinary pending cases",
          [x["dispute_id"] for x in rpc(ADMIN,listing(event))["items"]]==[did])
    denied(ADMIN,review_detail(event,mid),UNAVAILABLE)
    denied(ADMIN,escalation_read(event,mid),UNAVAILABLE)

    # Ambiguous, unlinked/unconfirmed and inactive/stale designations do not
    # turn the Head's proven conflict into an Admin fallback.
    duplicate=a2.uid(1,98)
    sql(f"insert into auth.users(id,instance_id,aud,role,email,created_at,updated_at) values "
        f"('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','A42-CI-DELEGATE@hnu.edu.ph',now(),now());")
    admin_denied()
    sql(f"delete from auth.users where id='{duplicate}';")
    sql(f"update auth.users set email_confirmed_at=null where id='{DELEGATE}';")
    admin_denied()
    sql(f"update auth.users set email_confirmed_at=now() where id='{DELEGATE}';")
    check("delegate deactivation",rpc(HEAD,f"public.update_head_staff('{ORG}','{DELEGATE}',false,5)")["status"]=="updated")
    admin_denied()
    check("delegate rejoin stale grant",rpc(HEAD,f"public.update_head_staff('{ORG}','{DELEGATE}',true,6)")["status"]=="updated")
    admin_denied()
    rpc(HEAD,grant(False,7,100,membership=7))
    # Absence of Head and inactive Head independently fail closed even when
    # no delegate is currently designated. Restore through accepted authority RPC.
    check("Head deactivation",rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',false,1)")["status"]=="updated")
    admin_denied()
    check("Head reactivation",rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',true,2)")["status"]=="updated")
    check("Head removed from reviewer role",rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','staff',true,3)")["status"]=="updated")
    admin_denied()
    check("Head restored",rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',true,4)")["status"]=="updated")
    # The only designated current reviewer is now the verified conflicted
    # Head. Verify the Admin independently, and reject uncertain Head proof.
    sql(f"update auth.users set email_confirmed_at=null where id='{HEAD}';")
    admin_denied()
    sql(f"update auth.users set email_confirmed_at=now() where id='{HEAD}';")
    # Verified Auth without an A1a link is an unresolved reviewer, never
    # a verified conflict. Synthetic membership fixture only.
    sql(f"insert into public.organization_memberships(organization_id,user_id,role,granted_by) "
        f"values('{ORG}','{NONSTUDENT}','leader','{ADMIN}');")
    try:
        admin_denied()
    finally:
        sql(f"delete from public.organization_memberships where organization_id='{ORG}' and user_id='{NONSTUDENT}';")
    sql(f"update auth.users set email_confirmed_at=null where id='{ADMIN}';")
    admin_denied()
    sql(f"update auth.users set email_confirmed_at=now() where id='{ADMIN}';")
    denied(NONSTUDENT,review_detail(event,hid),UNAVAILABLE)
    denied(NONSTUDENT,decide(event,hid,100,"admin","REJECTED"),UNAVAILABLE)
    check("only verified conflict and ordinary rejection visible to Admin",
          {x["dispute_id"] for x in rpc(ADMIN,listing(event))["items"]}=={hid,did}
          and rpc(ADMIN,review_detail(event,hid))["authority_token"]=="admin")
    assert_escalation(ADMIN,event,hid,1,False)
    assert_escalation(ADMIN,event,did,2,True)
    check("Admin page filters before pagination",
          len(rpc(ADMIN,listing(event,1,0))["items"])==1
          and len(rpc(ADMIN,listing(event,1,1))["items"])==1
          and rpc(ADMIN,listing(event,1,2))["items"]==[])
    denied(ADMIN,listing(second),UNAVAILABLE)
    denied(ADMIN,review_detail(oe,hid),UNAVAILABLE)
    # Dual-role Head still cannot act on own dispute even if also an Admin.
    sql(f"insert into public.platform_admins(user_id) values('{HEAD}');")
    try:
        denied(HEAD,review_detail(event,hid),UNAVAILABLE)
        denied(HEAD,decide(event,hid,102,"admin","REJECTED"),UNAVAILABLE)
    finally:
        sql(f"delete from public.platform_admins where user_id='{HEAD}';")
    # Both orders of the grant/proof race, with the same existing event-first
    # lock and actual competing sessions. Grant-first cannot admit the Admin.
    conflict=decide(event,hid,100,"admin","REJECTED")
    blocked("admin-conflict-grant-first",HEAD,grant(True,8,101,membership=7,head=5),
            ADMIN,conflict)
    admin_denied()
    rpc(HEAD,grant(False,9,102,membership=7,head=5))
    def membership_contender():
        # The A1b Admin deactivation path may skip the organization lock;
        # the proof must also hold the existing membership row lock.
        result=rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',false,5)")
        check("conflict proof fences concurrent Admin membership deactivation",result["status"]=="busy")
        check("Head membership unchanged under held conflict proof",
              sql(f"select active and revision=5 from public.organization_memberships "
                  f"where organization_id='{ORG}' and user_id='{HEAD}';")=="t")
    first=blocked("admin-conflict-first",ADMIN,conflict,
                  HEAD,grant(True,10,103,membership=7,head=5),membership_contender)
    check("conflict path recorded at first-instance revision",
          first["revision"]==2 and first["status"]=="REJECTED"
          and first["authority"]=="admin" and not first["escalation"])
    b1.same_receipt(first,rpc(ADMIN,conflict))
    denied(ADMIN,review_detail(event,hid),UNAVAILABLE)
    denied(ADMIN,decide(event,hid,103,"admin","APPROVED_EXCUSE",2,True),"Stale dispute decision")
    denied(ADMIN,decide(event,hid,104,"admin","APPROVED_EXCUSE"),"Stale dispute decision")
    denied(HEAD,decide(event,hid,105,"head:5","APPROVED_EXCUSE"),UNAVAILABLE)
    check("conflict first-instance finality",
          sql(f"select count(*)=1 and min(revision)=2 and max(revision)=2 from {P}a42_decisions where dispute_id='{hid}';")=="t")
    check("Admin visibility retains only eligible ordinary rejection",
          [x["dispute_id"] for x in rpc(ADMIN,listing(event))["items"]]==[did])
    # After a new nonconflicted delegation, even an exact conflict replay
    # cannot bypass the live proof. No new history is created.
    rpc(HEAD,grant(True,10,103,membership=7,head=5))
    denied(ADMIN,conflict,UNAVAILABLE)
    check("conflict history remains immutable after eligibility change",
          sql(f"select count(*)=1 and min(revision)=2 from {P}a42_decisions where dispute_id='{hid}';")=="t")
    check("R2 original evidence and publication snapshots unchanged",snapshot(runtime=True)==before)
    assert_escalation(DELEGATE,event,hid,2,False)
    denied(ADMIN,escalation_read(event,hid),UNAVAILABLE)
    return oe

def consumer_discovery(old,event,second,other_event,dispute):
    # This actor is linked and granted only after the two published rosters
    # exist. No scanner assignment or participation is manufactured.
    reviewer=a2.uid(1,16)
    student="A42-CI-REVIEW-ONLY"
    draft,_,_,_,_=a2.setup(24)
    sql(f"insert into public.students(student_id,full_name,program_code,year_level) "
        f"values('{student}','Synthetic review only','OTHER',3);")
    a4.identity(reviewer,"a42-ci-review-only@hnu.edu.ph",student)
    sql(f"insert into public.organization_memberships(organization_id,user_id,role,granted_by) "
        f"values('{ORG}','{reviewer}','staff','{ADMIN}'),('{a2.OTHER}','{reviewer}','staff','{ADMIN}');")
    check("review-only no own results, assignment or frozen roster participation",
          rows(reviewer,"public.list_my_effective_attendance_v1()")==[]
          and sql(f"select not exists(select 1 from public.event_staff where staff_user_id='{reviewer}') "
                  f"and not exists(select 1 from public.event_roster where student_id='{student}');")=="t")
    for actor in (reviewer,STAFF,REGULAR,ADMIN,NONSTUDENT,EMPTY):
        denied(actor,review_events(),UNAVAILABLE)
        denied(actor,review_event(event),UNAVAILABLE)
    assert_grant_state(HEAD,reviewer,None,None)
    admitted=grant(True,0,200,target=reviewer,head=5)
    first=rpc(HEAD,admitted)
    b1.same_receipt(first,rpc(HEAD,admitted))
    assert_grant_state(HEAD,reviewer,True,"1")

    def evidence():
        return dict(original=snapshot(),history=[
            json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by to_jsonb(x)::text collate \"C\"),'[]') from {P}{table} x;"))
            for table in ("a42_review_grants","a42_disputes","a42_decisions","a43_locks")])

    before=evidence()
    page=rpc(reviewer,review_events())
    expected=json.loads(sql(f"select jsonb_agg(e.id order by p.published_at desc,e.id desc) "
        f"from public.events e join {P}a4_publications p on p.event_id=e.id where e.organization_id='{ORG}';"))
    check("ordinary scoped discovery exact ordered published IDs",
          set(page)=={"organization_id","authority_token","items"}
          and page["organization_id"]==ORG and page["authority_token"]=="delegate:1:1"
          and [x["event_id"] for x in page["items"]]==expected and set(expected)=={event,second})
    fields={"event_id","organization_id","organization_name","title","published_at","grace_days",
            "dispute_deadline","capture_state","administrative_state","authority_token"}
    for item in page["items"]:
        check("minimal event projection and exact direct binding",
              set(item)==fields and item["organization_id"]==ORG and item["organization_name"]=="A2 CI synthetic"
              and item["capture_state"]=="FINALIZED" and item["administrative_state"]=="UNLOCKED"
              and item["authority_token"]==page["authority_token"]
              and item==rpc(reviewer,review_event(item["event_id"])))
        expected_item=json.loads(sql(f"select jsonb_build_object('title',e.title,'published_at',p.published_at,"
            f"'grace_days',p.grace_days,'dispute_deadline',p.dispute_deadline) from public.events e "
            f"join {P}a4_publications p on p.event_id=e.id where e.id='{item['event_id']}';"))
        check("discovery publication/title exact",all(item[k]==v for k,v in expected_item.items()))
    check("scope survives empty subsequent page",
          rpc(reviewer,review_events(limit=1,offset=0))["items"]+rpc(reviewer,review_events(limit=1,offset=1))["items"]==page["items"]
          and rpc(reviewer,review_events(limit=1,offset=2))==dict(page,items=[]))
    for limit,offset in ((0,0),(101,0),(1,-1),("null",0),(1,"null")):
        denied(reviewer,review_events(limit=limit,offset=offset),"Invalid dispute page")
    for unavailable in (old,draft,other_event,a2.uid(9,999)):
        denied(reviewer,review_event(unavailable),UNAVAILABLE)
    denied(reviewer,review_events(a2.OTHER),UNAVAILABLE)
    denied(reviewer,review_event(other_event,a2.OTHER),UNAVAILABLE)
    denied(reviewer,escalation_read(event,dispute,a2.OTHER),UNAVAILABLE)
    check("review-only delegate reaches existing nonself case",
          rpc(reviewer,review_detail(event,dispute))["authority_token"]==page["authority_token"])
    assert_escalation(reviewer,event,dispute,3,False)
    check("consumer reads and denials leave original evidence and history exact",evidence()==before)

    foreign_grant=grant(True,0,201,target=reviewer,head=1,org=a2.OTHER)
    rpc(STAFF,foreign_grant)
    check("multi-org membership does not union discovery",
          [x["event_id"] for x in rpc(reviewer,review_events(a2.OTHER))["items"]]==[other_event]
          and rpc(reviewer,review_events())==page
          and rpc(reviewer,review_event(other_event,a2.OTHER))["organization_id"]==a2.OTHER)
    denied(reviewer,review_event(other_event),UNAVAILABLE)
    denied(reviewer,review_event(event,a2.OTHER),UNAVAILABLE)
    sql(f"update public.organizations set active=false where id='{ORG}';")
    try:
        denied(reviewer,review_events(),UNAVAILABLE)
        denied(reviewer,review_event(event),UNAVAILABLE)
        check("inactive organization does not affect independent grant",
              rpc(reviewer,review_event(other_event,a2.OTHER))["authority_token"]=="delegate:1:1")
    finally:
        sql(f"update public.organizations set active=true where id='{ORG}';")
    check("active organization restored",rpc(reviewer,review_events())==page)
    # Invalid linked identity defeats both grants; recorded history persists.
    sql(f"update auth.users set email_confirmed_at=null where id='{reviewer}';")
    try:
        check("ineffective identity retains recorded designation",
              assert_grant_state(HEAD,reviewer,True,"1")["active"] is False)
        for org,ev in ((ORG,event),(a2.OTHER,other_event)):
            denied(reviewer,review_events(org),UNAVAILABLE)
            denied(reviewer,review_event(ev,org),UNAVAILABLE)
    finally:
        sql(f"update auth.users set email_confirmed_at=now() where id='{reviewer}';")
    check("verified identity restores same live grant",rpc(reviewer,review_events())==page)
    for active,rev in ((False,1),(True,2)):
        check("review-only membership tenure transition",rpc(HEAD,
              f"public.update_head_staff('{ORG}','{reviewer}',{str(active).lower()},{rev})")["status"]=="updated")
        denied(reviewer,review_events(),UNAVAILABLE)
        denied(reviewer,review_event(event),UNAVAILABLE)
        check("independent other-org grant retained",rpc(reviewer,review_event(other_event,a2.OTHER))["authority_token"]=="delegate:1:1")
    stale=assert_grant_state(HEAD,reviewer,True,"1")
    check("stale designation identified for explicit revocation",
          stale["active"] is False and stale["membership_revision"]=="3" and stale["revision"]=="1")
    revoke=grant(False,1,202,membership=3,target=reviewer,head=5)
    receipt=rpc(HEAD,revoke)
    b1.same_receipt(receipt,rpc(HEAD,revoke))
    check("recorded revoke remains ineffective",
          assert_grant_state(HEAD,reviewer,False,"3")["active"] is False)
    denied(reviewer,review_events(),UNAVAILABLE)
    denied(reviewer,review_event(event),UNAVAILABLE)

if __name__=="__main__":
    mode=sys.argv[1] if len(sys.argv)==2 else ""
    if mode in ("upgrade-seed","upgrade-check"):
        upgrade(mode)
    elif mode=="runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
