#!/usr/bin/env python3
"""A4.3 isolated synthetic runtime and populated exact-baseline upgrade."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import test_a42_disputes as a42

a4, a2, b1 = a42.a4, a42.a2, a42.b1
sql, rpc, rows, q = a42.sql, a42.rpc, a42.rows, a42.q
HEAD, ADMIN, STAFF, ORG = a42.HEAD, a42.ADMIN, a42.STAFF, a42.ORG
REGULAR, ABSENT, EMPTY, PRESENT, DELEGATE, NONSTUDENT = (
    a42.REGULAR, a42.ABSENT, a42.EMPTY, a42.PRESENT, a42.DELEGATE, a42.NONSTUDENT)
P = a42.P
UNAVAILABLE = "Clearance unavailable"
STALE = "Stale clearance revision"
PERIOD = "Clearance period unavailable"
LOCKED = "Event administratively locked"
a42.DENIAL_CODES.update({
    UNAVAILABLE: "42501", "Invalid clearance request": "22023",
    STALE: "55000", PERIOD: "55000", LOCKED: "55000",
    "Stale clearance authority": "55000", "Clearance request conflicts": "23505",
    "Dispute deadline not reached": "55000", "Unresolved attendance disputes": "55000",
    "Invalid clearance season transition": "55000",
})
denied = a42.denied

def check(label, condition):
    assert condition, label
    print("A43_PASS " + label, flush=True)

def snapshot(runtime=False):
    out = a42.snapshot(runtime=runtime)
    for table in ("a42_review_grants","a42_disputes","a42_decisions"):
        out[P+table] = json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by to_jsonb(x)::text collate \"C\"),'[]') from {P}{table} x;"))
    return out

def count(table):
    return int(sql(f"select count(*) from {P}a43_{table};"))

def lock(event,n,reason="Synthetic administrative resolution"):
    return f"public.lock_event_attendance_v1('{event}','{a2.uid(11,n)}',{q(reason)})"

def lock_read(event):
    return f"public.get_event_administrative_lock_v1('{event}')"

def stamp(interval):
    return sql(f"select clock_timestamp()+interval {q(interval)};")

def season(action,rev,n,start=None,end=None,reason="Synthetic institutional authorization"):
    return (f"public.set_clearance_season_v1({q(action)},{q(start) if start is not None else 'null'},"
            f"{q(end) if end is not None else 'null'},{rev},'{a2.uid(12,n)}',{q(reason)})")

def schedule(key,srev,rev,n,start,end,org=ORG,head=1,reason="Synthetic organization schedule"):
    return (f"public.set_clearance_schedule_v1('{org}','{key}',{q(start)},{q(end)},"
            f"{srev},{rev},{head},'{a2.uid(13,n)}',{q(reason)})")

def schedule_read(org=ORG):
    return f"public.get_clearance_schedule_v1('{org}')"

def correction(event,student,cp,disposition,key,srev,rev,erev,n,head=1,reason="Synthetic documented clearance"):
    return (f"public.correct_locked_attendance_v1('{event}',{q(student)},'{cp}',{q(disposition)},"
            f"'{key}',{srev},{rev},{head},{erev},'{a2.uid(14,n)}',{q(reason)})")

def history(event,student):
    return f"public.get_clearance_corrections_v1('{event}',{q(student)})"

def clearance_read(event,student,org=ORG):
    return f"public.get_locked_attendance_effective_v1('{org}','{event}',{q(student)})"

def assert_clearance_projection(event,student,owner,org=ORG,head=HEAD):
    item=rpc(head,clearance_read(event,student,org))
    own=rpc(owner,a42.effective(event))
    keys=("checkpoint_id","checkpoint_label","required","accepted_evidence","disposition","rate_centavos","revision")
    check("W-F04 exact scope, canonical summary and slot allowlist",
          item==dict(organization_id=org,event_id=event,student_id=student,effective=own["effective"],
                    checkpoints=[{k:x[k] for k in keys} for x in own["checkpoints"]]))
    return item

def age(event):
    # Test-only privileged fixture, same guard restoration as A4.2. Unlike
    # A4.2 temporary aging, this represents the elapsed deadline of the
    # disposable event permanently; never restore a future deadline after lock.
    a42.set_deadline_fixture(event,stamp("-1 second"))

def process(statement,verbose=False):
    p = subprocess.Popen(b1.PSQL+(["-v","VERBOSITY=verbose"] if verbose else []),
                         stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    p.stdin.write(statement)
    p.stdin.close()
    p.stdin=None
    return p

def lock_timeout(p):
    _,err=p.communicate(timeout=20)
    match=re.search(r"(?m)^ERROR:[ \t]+([0-9A-Z]{5}):[ \t]*([^\r\n]*)",err)
    check("contender exact SQLSTATE 55P03 and lock timeout",p.returncode!=0 and match is not None
          and match.groups()==("55P03","canceling statement due to lock timeout"))

def contender(label,actor,expr):
    return process(b1.as_actor(actor,f"set application_name={q(label)}; select {expr};"),True)

def blocked(label,actor,expr,other,other_expr,during_hold=None):
    holder=b1.session(label+"-holder",actor,expr,True)
    waiter=None
    try:
        b1.barrier(label+"-holder",False)
        waiter=contender(label+"-contender",other,other_expr)
        lock_timeout(waiter)
        if during_hold is not None:
            during_hold()
        result=b1.result(holder)
        check(label+" first committed; contender rejected",True)
        return result
    finally:
        for p in (holder,waiter):
            if p is not None and p.poll() is None:
                p.terminate()
                p.communicate(timeout=15)

def expiry_after_lock(expr,deadline):
    # Observe actual blocked contender. Hold org UPDATE through deadline;
    # contender entered beforehand but cannot acquire org SHARE until expiry.
    holder=process(f"begin; set application_name='a43-expiry-holder';"
        f"select id from public.organizations where id='{ORG}' for update;"
        f"select pg_sleep_until({q(deadline)}::timestamptz+interval '50 milliseconds');"
        "select exists(select 1 from pg_stat_activity where application_name='a43-expiry-contender' "
        "and cardinality(pg_blocking_pids(pid))>0); commit;")
    waiter=None
    try:
        b1.barrier("a43-expiry-holder",False)
        waiter=process(b1.as_actor(HEAD,
            "set application_name='a43-expiry-contender';"
            f"select pg_sleep_until({q(deadline)}::timestamptz-interval '100 milliseconds');"
            f"select clock_timestamp()<{q(deadline)}::timestamptz; select {expr};"),True)
        out,_=holder.communicate(timeout=20)
        check("expiry contender observed waiting before parent release",holder.returncode==0 and out.splitlines()[-1]=="t")
        out,err=waiter.communicate(timeout=20)
        match=re.search(r"(?m)^ERROR:[ \t]+([0-9A-Z]{5}):[ \t]*([^\r\n]*)",err)
        check("entered before expiry, denied after lock",waiter.returncode!=0 and out.splitlines()[-1]=="t"
              and match is not None and match.groups()==("55000",PERIOD))
    finally:
        for p in (holder,waiter):
            if p is not None and p.poll() is None:
                p.terminate()
                p.communicate(timeout=15)

def upgrade(mode):
    path=Path(os.environ["RUNNER_TEMP"])/"a43-upgrade.json"
    if mode=="upgrade-seed":
        check("exact 19 migration baseline",sql("select count(*) from supabase_migrations.schema_migrations;")=="19")
        a2.entry.upgrade("correction-seed")
        legacy_path=Path(os.environ["RUNNER_TEMP"])/"hnu-dash-entry-correction-snapshot.json"
        legacy=json.loads(legacy_path.read_text())["replays"]
        legacy_path.unlink()
        a42.setup_actors()
        sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
        event,c1,c2=a42.published(91,[("A2-CI-PARTIAL",2)])
        grant=a42.grant(True,0,1)
        g=rpc(HEAD,grant)
        sub=a42.submit(event,c1,1)
        d=rpc(REGULAR,sub)
        reject=a42.decide(event,d["dispute_id"],1,"delegate:1:1","REJECTED")
        rejection=rpc(DELEGATE,reject)
        escalation=a42.decide(event,d["dispute_id"],2,"admin","APPROVED_ATTENDANCE_CORRECTION",2,True)
        accepted=rpc(ADMIN,escalation)
        old_replays=[(HEAD,a4.creation(event)),(HEAD,f"public.finalize_event_obligations_v2('{event}')")]
        path.write_text(json.dumps(dict(event=event,snapshot=snapshot(),legacy=legacy,
            original=rpc(REGULAR,a4.detail(event)),effective=rpc(REGULAR,a42.effective(event)),
            listing=rpc(HEAD,a42.listing(event)),detail=rpc(HEAD,a42.review_detail(event,d["dispute_id"])),
            dispute=d["dispute_id"],old_replays=[(actor,expr,rpc(actor,expr)) for actor,expr in old_replays],
            receipts=[(HEAD,grant,g),(REGULAR,sub,d),(DELEGATE,reject,rejection),(ADMIN,escalation,accepted)])))
    else:
        before=json.loads(path.read_text())
        event=before["event"]
        check("populated A4.2 rows unchanged",snapshot()==before["snapshot"])
        check("no implicit administrative locks, season, schedules or corrections",
              all(count(t)==0 for t in ("locks","seasons","schedules","corrections")))
        check("preexisting original/effective and reviewer wire exact",
              rpc(REGULAR,a4.detail(event))==before["original"]
              and rpc(REGULAR,a42.effective(event))==before["effective"]
              and rpc(HEAD,a42.listing(event))==before["listing"]
              and rpc(HEAD,a42.review_detail(event,before["dispute"]))==before["detail"])
        for actor,expr,receipt in before["legacy"]+before["receipts"]:
            b1.same_receipt(receipt,rpc(actor,expr))
        for actor,expr,receipt in before["old_replays"]:
            check("original A2 receipt replay exact",rpc(actor,expr)==receipt)
        check("original and dispute histories unchanged after all replays",snapshot()==before["snapshot"])
        check("existing published event explicitly unlocked",rpc(REGULAR,lock_read(event))["status"]=="UNLOCKED")
        path.unlink()

def runtime():
    a42.setup_actors()
    old,_,_=a42.published(60,[])
    sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
    event,c1,c2=a42.published(61,[("A2-CI-PRESENT",1),("A2-CI-PRESENT",2),("A2-CI-PARTIAL",2)],True)
    second,d1,d2=a42.published(62,[])
    third,t1,t2=a42.published(63,[])
    denied(HEAD,lock(old,1),UNAVAILABLE)
    for actor in (STAFF,DELEGATE,REGULAR,EMPTY):
        denied(actor,lock(event,1),UNAVAILABLE)
    denied(EMPTY,lock_read(event),UNAVAILABLE)
    denied(HEAD,lock(event,1),"Dispute deadline not reached")
    denied(ADMIN,lock(event,1),"Dispute deadline not reached")
    check("initial administrative state and no lock mutation",rpc(REGULAR,lock_read(event))["status"]=="UNLOCKED" and count("locks")==0)

    req=a42.submit(event,c1,1)
    submitted=blocked("submission-first",REGULAR,req,HEAD,lock(event,1))
    rid=submitted["dispute_id"]
    # Current grant is explicit but it never grants locking/scheduling/clearance.
    rpc(HEAD,a42.grant(True,0,1))
    denied(DELEGATE,lock(event,1),UNAVAILABLE)
    # Separate ordinary rejection will be escalated before the second lock.
    second_sub=rpc(REGULAR,a42.submit(second,d1,2))
    second_rej=rpc(HEAD,a42.decide(second,second_sub["dispute_id"],2,"head:1","REJECTED"))
    esc=a42.decide(second,second_sub["dispute_id"],3,"admin","APPROVED_EXCUSE",2,True)
    # Age only after requests are durably admitted.
    for e in (event,second,third):
        age(e)
    denied(HEAD,lock(event,1),"Unresolved attendance disputes")
    rej=a42.decide(event,rid,1,"head:1","REJECTED")
    rejected=blocked("decision-first",HEAD,rej,ADMIN,lock(event,1))
    check("ordinary rejection no longer pending",rejected["status"]=="REJECTED")
    check("ordinary rejection eligible before lock",rpc(ADMIN,a42.review_detail(event,rid))["authority_token"]=="admin")
    a42.assert_escalation(ADMIN,event,rid,2,True)
    a42.assert_escalation(HEAD,event,rid,2,False)
    check("ordinary reviewer sees unlocked publication",rpc(DELEGATE,a42.review_event(event))["administrative_state"]=="UNLOCKED")
    escalated=blocked("escalation-first",ADMIN,esc,HEAD,lock(second,2))
    original=snapshot(runtime=True)
    a42.injected_failure("a43_locks",HEAD,lock(event,1),
        f"select not exists(select 1 from {P}a43_locks where event_id='{event}');")
    lock_expr=lock(event,1)
    unused_escalation=a42.decide(event,rid,4,"admin","APPROVED_EXCUSE",2,True)
    def submission_contender():
        lock_timeout(contender("lock-first-submission",ABSENT,a42.submit(event,c1,3)))
    locked=blocked("lock-first-escalation",HEAD,lock_expr,ADMIN,unused_escalation,submission_contender)
    b1.same_receipt(locked,rpc(HEAD,lock_expr))
    denied(HEAD,lock(event,1,"Changed reason"),"Clearance request conflicts")
    denied(ADMIN,lock(event,7),LOCKED)
    denied(ADMIN,unused_escalation,LOCKED)
    denied(ADMIN,a42.review_detail(event,rid),a42.UNAVAILABLE)
    denied(ADMIN,a42.listing(event),a42.UNAVAILABLE)
    denied(ABSENT,a42.submit(event,c1,3),"Dispute deadline elapsed")
    b1.same_receipt(submitted,rpc(REGULAR,req))
    b1.same_receipt(rejected,rpc(HEAD,rej))
    # An independently verified unlinked Admin may perform non-individual
    # administration, but still cannot use individual dispute/clearance authority.
    locked2=rpc(NONSTUDENT,lock(second,2))
    b1.same_receipt(locked2,rpc(NONSTUDENT,lock(second,2)))
    b1.same_receipt(escalated,rpc(ADMIN,esc))
    check("lock receipt admitted at or after deadline",
          sql(f"select bool_and(l.locked_at>=p.dispute_deadline) from {P}a43_locks l join {P}a4_publications p using(event_id);")=="t")
    check("separate permanent administrative state, original capture/history unchanged",
          rpc(REGULAR,lock_read(event))["status"]=="LOCKED"
          and rpc(DELEGATE,lock_read(event))["status"]=="LOCKED"
          and snapshot(runtime=True)==original)
    check("Head review history still available",rpc(HEAD,a42.review_detail(event,rid))["status"]=="REJECTED")
    locked_item=rpc(DELEGATE,a42.review_event(event))
    check("locked ordinary discovery and historical direct binding",
          locked_item["capture_state"]=="FINALIZED" and locked_item["administrative_state"]=="LOCKED"
          and locked_item in rpc(DELEGATE,a42.review_events())["items"]
          and rpc(DELEGATE,a42.review_detail(event,rid))["status"]=="REJECTED")
    a42.assert_escalation(HEAD,event,rid,2,False)
    denied(ADMIN,a42.escalation_read(event,rid),a42.UNAVAILABLE)
    denied(ADMIN,a42.review_event(event),a42.UNAVAILABLE)
    sql(f"insert into public.platform_admins(user_id) values('{HEAD}');")
    try:
        a42.assert_escalation(HEAD,event,rid,2,False)
        check("dual-role locked history remains ordinary",rpc(HEAD,a42.review_detail(event,rid))["authority_token"]=="head:1")
    finally:
        sql(f"delete from public.platform_admins where user_id='{HEAD}';")
    selected=assert_clearance_projection(second,"A2-CI-PARTIAL",REGULAR)
    check("W-F04 escalated excuse visible before any clearance season",
          selected["effective"]["revision"]==3 and selected["checkpoints"][0]["disposition"]=="excused")
    check("discovery and eligibility do not mutate locked evidence",snapshot(runtime=True)==original)

    check("season default off",rpc(ADMIN,"public.get_clearance_season_v1()")=={"season":None,"revision":"0"})
    denied(HEAD,"public.get_clearance_season_v1()",UNAVAILABLE)
    fstart,fend=stamp("1 day"),stamp("2 days")
    open_future=season("open",0,1,fstart,fend)
    denied(HEAD,open_future,UNAVAILABLE)
    denied(ADMIN,season("open",0,1,fend,fstart),"Invalid clearance request")
    future=rpc(ADMIN,open_future)
    b1.same_receipt(future,rpc(ADMIN,open_future))
    denied(ADMIN,season("open",0,1,fstart,fend,"Changed reason"),"Clearance request conflicts")
    key=future["season_id"]
    future_schedule=schedule(key,1,0,1,fstart,fend)
    rpc(HEAD,future_schedule)
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"reviewer-credited",key,1,1,2,1),PERIOD)
    rpc(ADMIN,season("close",1,2))
    start,end=stamp("-1 hour"),stamp("14 days")
    current=rpc(ADMIN,season("open",2,3,start,end))
    key=current["season_id"]
    check("new season has new identity and no schedule inheritance",
          key!=future["season_id"] and rpc(HEAD,schedule_read())["schedule"] is None)
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"reviewer-credited",key,3,1,2,1),STALE)
    denied(ADMIN,season("open",3,4,start,end),"Invalid clearance season transition")
    denied(ADMIN,season("extend",2,4,start,stamp("21 days")),STALE)
    future_s,future_e=stamp("1 hour"),stamp("2 hours")
    initial=schedule(key,3,0,2,future_s,future_e)
    for actor in (ADMIN,STAFF,DELEGATE,REGULAR):
        denied(actor,initial,UNAVAILABLE)
    denied(HEAD,schedule(key,3,0,2,start,stamp("15 days")),PERIOD)
    first_schedule=rpc(HEAD,initial)
    b1.same_receipt(first_schedule,rpc(HEAD,initial))
    denied(HEAD,schedule(key,3,0,2,future_s,future_e,reason="Changed reason"),"Clearance request conflicts")
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"reviewer-credited",key,3,1,2,1),PERIOD)
    other=schedule(key,3,0,3,start,stamp("1 day"),org=a2.OTHER)
    denied(HEAD,other,UNAVAILABLE)
    other_receipt=rpc(STAFF,other)
    denied(HEAD,schedule_read(a2.OTHER),UNAVAILABLE)
    check("organizations independently scheduled",
          rpc(STAFF,schedule_read(a2.OTHER))["schedule"]=={k:v for k,v in other_receipt.items() if k!="replayed"}
          and rpc(HEAD,schedule_read())["schedule"]["starts_at"]!=other_receipt["starts_at"])
    longer=stamp("21 days")
    extension=season("extend",3,4,start,longer)
    extended=rpc(ADMIN,extension)
    b1.same_receipt(extended,rpc(ADMIN,extension))
    check("season extension preserves season ID and accepts more than seven days",extended["season_id"]==key)
    denied(HEAD,schedule(key,3,1,4,start,end),STALE)
    current_schedule=schedule(key,4,1,4,start,stamp("2 days"))
    active=rpc(HEAD,current_schedule)
    b1.same_receipt(active,rpc(HEAD,current_schedule))
    check("schedule extension/edit increments only own revision",
          active["revision"]=="2" and rpc(STAFF,schedule_read(a2.OTHER))["schedule_revision"]=="1")
    reg=correction(event,"A2-CI-PARTIAL",c1,"reviewer-credited",key,4,2,2,10)
    for actor in (ADMIN,NONSTUDENT,DELEGATE,STAFF,REGULAR):
        denied(actor,reg,UNAVAILABLE)
    denied(HEAD,correction(event,"A2-CI-HEAD",c2,"excused",key,4,2,0,10),UNAVAILABLE)
    denied(HEAD,correction(event,"A2-CI-PRESENT",c1,"excused",key,4,2,0,10),UNAVAILABLE)
    denied(HEAD,correction(event,"A2-CI-DELEGATE",c1,"excused",key,4,2,0,10),UNAVAILABLE)
    denied(HEAD,correction(second,"A2-CI-PARTIAL",d1,"excused",key,4,2,3,10),UNAVAILABLE)
    denied(HEAD,correction(third,"A2-CI-ABSENT",t1,"excused",key,4,2,0,10),UNAVAILABLE)
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"missed",key,4,2,2,10),"Invalid clearance request")
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"excused",key,4,2,1,10),STALE)
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"excused",key,4,1,2,10),STALE)
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"excused",key,4,2,2,10,head=2),"Stale clearance authority")
    check("all denied corrections leave history empty",count("corrections")==0)
    a42.injected_failure("a43_corrections",HEAD,reg,
        f"select not exists(select 1 from {P}a43_corrections);")
    check("rollback leaves original effective amount and revision",
          rpc(REGULAR,a42.effective(event))["effective"]["assessed_centavos"]==5000
          and rpc(REGULAR,a42.effective(event))["effective"]["revision"]==2)
    edit=schedule(key,4,2,5,start,stamp("3 days"))
    def revoke_contender():
        res=rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',false,1)")
        check("Head membership revocation fenced by in-flight correction",res["status"]=="busy")
    fixed=blocked("correction-first-schedule",HEAD,reg,HEAD,edit,revoke_contender)
    b1.same_receipt(fixed,rpc(HEAD,reg))
    denied(HEAD,correction(event,"A2-CI-PARTIAL",c1,"excused",key,4,2,2,10),"Clearance request conflicts")
    check("beneficial correction audit exact",fixed["before_assessed_centavos"]==5000
          and fixed["after_assessed_centavos"]==0 and fixed["before_revision"]==2 and fixed["after_revision"]==3
          and fixed["prior_disposition"]=="missed" and fixed["new_disposition"]=="reviewer-credited")
    updated=rpc(HEAD,edit)
    check("schedule edit after correction commits",updated["revision"]=="3")
    # Explicit early end revokes this organization only; a new explicit
    # revision can schedule it again while the institutional season remains.
    close_org=schedule(key,4,3,6,start,stamp("-1 second"))
    ac1=correction(event,"A2-CI-ABSENT",c1,"excused",key,4,3,0,11)
    closed_org=blocked("schedule-close-first-correction",HEAD,close_org,HEAD,ac1)
    b1.same_receipt(closed_org,rpc(HEAD,close_org))
    denied(HEAD,ac1,STALE)
    denied(HEAD,correction(event,"A2-CI-ABSENT",c1,"excused",key,4,4,0,11),PERIOD)
    check("organization close does not close institutional season or other schedule",
          not rpc(ADMIN,"public.get_clearance_season_v1()")["season"]["closed"]
          and rpc(STAFF,schedule_read(a2.OTHER))["schedule_revision"]=="1")
    resumed=rpc(HEAD,schedule(key,4,4,60,start,stamp("4 days")))
    check("explicit reschedule after organization period closure",resumed["revision"]=="5")
    ac1=correction(event,"A2-CI-ABSENT",c1,"excused",key,4,5,0,11)
    a=rpc(HEAD,ac1)
    ac2=correction(event,"A2-CI-ABSENT",c2,"reviewer-credited",key,4,5,1,12)
    zero=assert_clearance_projection(event,"A2-CI-ABSENT",ABSENT)
    check("W-F04 zero-rate missed slot still selectable",
          zero["checkpoints"][1]["checkpoint_id"]==c2 and zero["checkpoints"][1]["required"]
          and not zero["checkpoints"][1]["accepted_evidence"] and zero["checkpoints"][1]["rate_centavos"]==0
          and zero["checkpoints"][1]["disposition"]=="missed" and zero["effective"]["revision"]==1)
    z=rpc(HEAD,ac2)
    assert_clearance_projection(event,"A2-CI-ABSENT",ABSENT)
    assert_clearance_projection(event,"A2-CI-PARTIAL",REGULAR)
    check("zero-rate required slot still advances revision",z["rate_centavos"]==0 and z["before_assessed_centavos"]==0
          and z["after_assessed_centavos"]==0 and z["after_revision"]==2)
    denied(HEAD,correction(event,"A2-CI-ABSENT",c1,"reviewer-credited",key,4,5,2,13),UNAVAILABLE)
    own=rpc(REGULAR,a42.effective(event))
    check("original vs effective and rejected history preserved",
          own["original"]["assessed_centavos"]==5000 and own["effective"]["assessed_centavos"]==0
          and own["effective"]["status"]=="PRESENT" and own["effective"]["revision"]==3
          and own["checkpoints"][0]["dispute"]["status"]=="REJECTED"
          and own["checkpoints"][0]["disposition"]=="reviewer-credited")
    absent=rpc(ABSENT,a42.effective(event))
    check("mixed excused and reviewer credit",absent["effective"]["status"]=="PRESENT"
          and absent["effective"]["revision"]==2 and absent["effective"]["required_checkpoint_count"]==1
          and absent["effective"]["satisfied_checkpoint_count"]==1 and absent["effective"]["assessed_centavos"]==0)
    check("own and owning Head correction history exact",
          rows(REGULAR,history(event,"A2-CI-PARTIAL"))==rows(HEAD,history(event,"A2-CI-PARTIAL"))
          and rows(HEAD,history(event,"A2-CI-PARTIAL"))==[{k:v for k,v in fixed.items() if k!="replayed"}])
    for actor in (ADMIN,DELEGATE,STAFF,EMPTY,ABSENT):
        denied(actor,history(event,"A2-CI-PARTIAL"),UNAVAILABLE)

    # Real revocation after the held transaction: live authority is required
    # on both mutations and receipt replays. Rejoining changes the fence.
    res=rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',false,1)")
    check("Head revocation committed",res["status"]=="updated")
    denied(HEAD,reg,UNAVAILABLE)
    denied(HEAD,schedule_read(),UNAVAILABLE)
    selected_expr=clearance_read(event,"A2-CI-PARTIAL")
    denied(HEAD,selected_expr,UNAVAILABLE)
    res=rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',true,2)")
    check("Head tenure changed",res["status"]=="updated" and res["membership"]["revision"]=="3")
    denied(HEAD,reg,"Stale clearance authority")
    assert_clearance_projection(event,"A2-CI-PARTIAL",REGULAR)
    sql(f"update auth.users set email_confirmed_at=null where id='{HEAD}';")
    denied(HEAD,selected_expr,UNAVAILABLE)
    denied(HEAD,correction(second,"A2-CI-ABSENT",d1,"excused",key,4,5,0,14,head=3),UNAVAILABLE)
    sql(f"update auth.users set email_confirmed_at=now() where id='{HEAD}';")
    duplicate=a2.uid(1,99)
    sql(f"insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) "
        f"values('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',"
        "'A2-CI-HEAD@hnu.edu.ph',null,now(),now());")
    try:
        denied(HEAD,selected_expr,UNAVAILABLE)
    finally:
        sql(f"delete from auth.users where id='{duplicate}';")
    sql(f"update public.profiles set student_id=null where user_id='{HEAD}';")
    try:
        denied(HEAD,selected_expr,UNAVAILABLE)
    finally:
        sql(f"update public.profiles set student_id='A2-CI-HEAD' where user_id='{HEAD}';")
    assert_clearance_projection(event,"A2-CI-PARTIAL",REGULAR)
    rpc(HEAD,correction(second,"A2-CI-ABSENT",d1,"excused",key,4,5,0,14,head=3))
    all_exc=correction(second,"A2-CI-ABSENT",d2,"excused",key,4,5,1,15,head=3)
    close=season("close",4,5)
    result=blocked("correction-first-close",HEAD,all_exc,ADMIN,close)
    b1.same_receipt(result,rpc(HEAD,all_exc))
    check("all excused NOT_REQUIRED",rpc(ABSENT,a42.effective(second))["effective"]["status"]=="NOT_REQUIRED"
          and rpc(ABSENT,a42.effective(second))["effective"]["required_checkpoint_count"]==0)
    still_missed=correction(second,"A2-CI-PARTIAL",d2,"excused",key,4,5,3,16,head=3)
    closed=blocked("season-close-first",ADMIN,close,HEAD,still_missed)
    b1.same_receipt(closed,rpc(ADMIN,close))
    denied(HEAD,still_missed,STALE)
    denied(HEAD,correction(second,"A2-CI-PARTIAL",d2,"excused",key,5,5,3,16,head=3),PERIOD)
    b1.same_receipt(result,rpc(HEAD,all_exc))
    denied(HEAD,schedule(key,5,5,7,start,stamp("5 days"),head=3),PERIOD)
    assert_clearance_projection(event,"A2-CI-PARTIAL",REGULAR)
    check("season close leaves locks permanent",rpc(REGULAR,lock_read(event))["status"]=="LOCKED"
          and rpc(REGULAR,lock_read(second))["status"]=="LOCKED")

    # Schedule expiry after waiting on organization, then season expiry.
    latest=rpc(ADMIN,season("open",5,6,start,stamp("1 day")))
    key=latest["season_id"]
    check("second new season does not revive prior organization periods",rpc(HEAD,schedule_read())["schedule_revision"]=="0")
    deadline=stamp("6 seconds")
    rpc(HEAD,schedule(key,6,0,8,start,deadline,head=3))
    expiry=correction(second,"A2-CI-PARTIAL",d2,"excused",key,6,1,3,17,head=3)
    expiry_after_lock(expiry,deadline)
    denied(HEAD,expiry,PERIOD)
    rpc(ADMIN,season("close",6,7))
    end_short=stamp("6 seconds")
    short=rpc(ADMIN,season("open",7,8,start,end_short))
    key=short["season_id"]
    rpc(HEAD,schedule(key,8,0,9,start,end_short,head=3))
    sql(f"select pg_sleep_until({q(end_short)}::timestamptz);")
    denied(HEAD,correction(second,"A2-CI-PARTIAL",d2,"excused",key,8,1,3,18,head=3),PERIOD)
    check("expiry and closure failures never create corrections",count("corrections")==5)
    check("all original frozen records, scans, disputes and publication histories unchanged",
          snapshot(runtime=True)==original)
    for table in ("locks","seasons","schedules","corrections"):
        for mutation in (f"delete from {P}a43_{table};",f"truncate {P}a43_{table} cascade;"):
            try:
                sql(mutation)
            except AssertionError as exc:
                check("immutable "+table,"Clearance history immutable" in str(exc))
            else:
                raise AssertionError("history mutation allowed")
    check("administrative lock marker never removed",count("locks")==2)

if __name__=="__main__":
    mode=sys.argv[1] if len(sys.argv)==2 else ""
    if mode in ("upgrade-seed","upgrade-check"):
        upgrade(mode)
    elif mode=="runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
