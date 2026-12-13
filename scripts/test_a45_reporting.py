#!/usr/bin/env python3
"""A4.5 coherent report/audit regression, disposable DB only."""
import json
import os
from pathlib import Path
import sys
from datetime import date, timedelta
import test_a44_settlement as a44

a43,a42,a4,a2,b1=a44.a43,a44.a42,a44.a4,a44.a2,a44.b1
sql,rpc,rows,q=a44.sql,a44.rpc,a44.rows,a44.q
HEAD,ADMIN,STAFF,ORG=a44.HEAD,a44.ADMIN,a44.STAFF,a44.ORG
REGULAR,ABSENT,EMPTY,PRESENT,DELEGATE,NONSTUDENT=(
    a44.REGULAR,a44.ABSENT,a44.EMPTY,a44.PRESENT,a44.DELEGATE,a44.NONSTUDENT)
PARTIAL,MISSING,UNREGISTERED=a44.PARTIAL,a44.MISSING,a44.UNREGISTERED
P=a44.P
UNAVAILABLE="Report unavailable"
INVALID="Invalid report scope"
TOO_LARGE="Report scope too large"
STALE="Stale report authority"
a42.DENIAL_CODES.update({UNAVAILABLE:"42501",INVALID:"22023",TOO_LARGE:"54000",
    STALE:"55000","Report source incomplete":"55000"})
denied=a42.denied

def check(label,condition):
    assert condition,label
    print("A45_PASS "+label,flush=True)

def report(event=None,start=None,end=None,org=ORG,rev=1):
    return (f"public.generate_organization_audit_report_v1('{org}',{rev},"
        f"{q(event) if event is not None else 'null'},"
        f"{q(start) if start is not None else 'null'},{q(end) if end is not None else 'null'})")

def audit_count():
    return int(sql(f"select count(*) from {P}a45_report_generations;"))

def snapshot(runtime=False):
    result=a44.snapshot(runtime)
    for name in ("a44_settlement_grants","a44_settlements"):
        result[P+name]=json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by to_jsonb(x)::text collate \"C\"),'[]') from {P}{name} x;"))
    return result

def participant(data,event,student):
    matches=[p for p in data["participants"] if p["event_id"]==event and p["student_id"]==student]
    assert len(matches)==1
    return matches[0]

def audit_matches(data):
    key=data["report_id"]
    rec=json.loads(sql(f"select to_jsonb(x) from {P}a45_report_generations x where report_id='{key}';"))
    check("minimal atomic audit matches generation",
          rec["actor_id"]==data["actor_id"] and rec["organization_id"]==data["organization_id"]
          and rec["head_revision"]==int(data["head_revision"]) and rec["as_of"]==data["as_of"]
          and all(rec[k]==data["scope"][k] for k in ("event_id","date_from","date_until"))
          and [rec[k] for k in ("event_count","participant_count","checkpoint_row_count","history_count")]
              ==[data["counts"][k] for k in ("events","participants","checkpoint_rows","history_rows")])

def verify(data):
    p=data["participants"]
    check("detail counts exact",data["counts"]==dict(events=len(data["events"]),participants=len(p),
        checkpoint_rows=sum(len(x["checkpoints"]) for x in p),
        history_rows=sum(len(data[k]) for k in ("disputes","decisions","corrections","settlements"))))
    check("participant deterministic unique order",[(x["event_id"],x["student_id"]) for x in p]
          ==sorted(set((x["event_id"],x["student_id"]) for x in p)))
    total=dict(original_assessed_centavos=0,effective_assessed_centavos=0,reduction_centavos=0,
               recorded_centavos=0,outstanding_centavos=0,excess_centavos=0)
    for x in p:
        due=x["effective"]["assessed_centavos"]
        paid=x["recorded_centavos"]
        assert x["outstanding_centavos"]==max(due-paid,0)
        assert x["excess_centavos"]==max(paid-due,0)
        assert x["reduction_centavos"]==x["original_assessed_centavos"]-due
        assert sum(y["effective_missed_centavos"] for y in x["checkpoints"])==due
        assert sum(y["original_missed_centavos"] for y in x["checkpoints"])==x["original_assessed_centavos"]
        assert sum(y["revision"] for y in x["checkpoints"])==x["effective"]["revision"]
        for k in total:
            total[k]+=due if k=="effective_assessed_centavos" else x[k]
    check("exact non-netted totals",data["totals"]=={k:str(v) for k,v in total.items()}
          and total["effective_assessed_centavos"]+total["excess_centavos"]
          ==total["recorded_centavos"]+total["outstanding_centavos"])
    excluded={"reason","physical_evidence_examined","reviewer_student_id","actor_student_id",
        "email","institutional_email","student_name","full_name","raw_user_meta_data","scan_id",
        "request_id","qr","capture_id","evidence_reference"}
    def walk(v):
        if isinstance(v,dict):
            assert not excluded.intersection(v)
            for x in v.values(): walk(x)
        elif isinstance(v,list):
            for x in v: walk(x)
    walk(data)
    check("privacy field allowlist",True)

def compare_source(data):
    for x in data["participants"]:
        e,s=x["event_id"],x["student_id"]
        actual=json.loads(sql(f"select {P}a42_projection('{e}',{q(s)},false);"))
        assert x["effective"]==actual["effective"]
        assert x["original_assessed_centavos"]==actual["original"]["assessed_centavos"]
        expected=json.loads(sql(f"select coalesce(jsonb_agg(jsonb_build_array(revision::text,action,amount_centavos,actor_id,recorded_at) order by revision),'[]') "
            f"from {P}a44_settlements where event_id='{e}' and student_id={q(s)};"))
        found=[[y["revision"],y["action"],y["amount_centavos"],y["actor_id"],y["recorded_at"]]
            for y in data["settlements"] if y["event_id"]==e and y["student_id"]==s]
        assert found==expected
        assert x["recorded_centavos"]==(expected[-1][2] if expected and expected[-1][1]=="record" else 0)
        assert x["settlement_revision"]==(expected[-1][0] if expected else "0")
    check("participant and full receipt chains reconcile to sources",True)

def upgrade(mode):
    path=Path(os.environ["RUNNER_TEMP"])/"a45-upgrade.json"
    if mode=="upgrade-seed":
        check("exact 21 migration baseline",sql("select count(*) from supabase_migrations.schema_migrations;")=="21")
        a2.entry.upgrade("correction-seed")
        legacy_path=Path(os.environ["RUNNER_TEMP"])/"hnu-dash-entry-correction-snapshot.json"
        legacy=json.loads(legacy_path.read_text())["replays"]
        legacy_path.unlink()
        a44.setup()
        sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
        event,c1,c2=a42.published(91,[(PARTIAL,2)])
        g=a42.grant(True,0,1); gr=rpc(HEAD,g)
        sx=a42.submit(event,c1,1); sub=rpc(REGULAR,sx)
        dx=a42.decide(event,sub["dispute_id"],1,"delegate:1:1","REJECTED"); dec=rpc(DELEGATE,dx)
        a43.age(event)
        lx=a43.lock(event,1); locked=rpc(HEAD,lx)
        key,_,_,period=a44.open_period()
        sg=a44.grant(True,0,1); sgr=rpc(HEAD,sg)
        wx=a44.write(event,PARTIAL,key,1,1,2,0,1,token="delegate:1:1",reference="SYNTHETIC-BOOK")
        paid=rpc(DELEGATE,wx)
        rx=a44.write(event,PARTIAL,key,1,1,2,1,2,reversal=1,reason="Synthetic mistaken entry")
        reversed_record=rpc(HEAD,rx)
        wx2=a44.write(event,PARTIAL,key,1,1,2,2,3); paid2=rpc(HEAD,wx2)
        cx=a43.correction(event,PARTIAL,c1,"excused",key,1,1,2,1); corr=rpc(HEAD,cx)
        old=[(HEAD,a4.creation(event)),(HEAD,f"public.finalize_event_obligations_v2('{event}')")]
        reads=[(REGULAR,a4.detail(event)),(REGULAR,a42.effective(event)),
            (HEAD,a42.review_detail(event,sub["dispute_id"])),(HEAD,a43.lock_read(event)),
            (HEAD,a43.schedule_read()),(REGULAR,a43.history(event,PARTIAL)),(REGULAR,a44.read(event)),
            (HEAD,a44.grant_read()),(HEAD,a42.get_grant()),(DELEGATE,a42.listing(event))]
        path.write_text(json.dumps(dict(event=event,snapshot=snapshot(),legacy=legacy,
            receipts=[(HEAD,g,gr),(REGULAR,sx,sub),(DELEGATE,dx,dec),(HEAD,lx,locked),
                *period,(HEAD,sg,sgr),(DELEGATE,wx,paid),(HEAD,rx,reversed_record),(HEAD,wx2,paid2),(HEAD,cx,corr)],
            old=[(actor,expr,rpc(actor,expr)) for actor,expr in old],
            reads=[(actor,expr,rows(actor,expr)) for actor,expr in reads])))
    else:
        before=json.loads(path.read_text())
        check("populated prior histories unchanged",snapshot()==before["snapshot"])
        check("no report backfill",audit_count()==0)
        for actor,expr,receipt in before["legacy"]+before["receipts"]:
            b1.same_receipt(receipt,rpc(actor,expr))
        for actor,expr,receipt in before["old"]:
            check("prior creation/finalization replay exact",rpc(actor,expr)==receipt)
        for actor,expr,receipt in before["reads"]:
            check("prior read wire exact",rows(actor,expr)==receipt)
        # The same populated pre-A4.5 upgrade also traverses the new
        # additive consumer-read migration. Historical v1 reads above remain exact.
        event=before["event"]
        item=rpc(DELEGATE,a42.review_event(event))
        check("populated upgrade preserves locked review event",
              item["administrative_state"]=="LOCKED" and item in rpc(DELEGATE,a42.review_events())["items"])
        a42.assert_grant_state(HEAD,DELEGATE,True,"1")
        disputes=rpc(DELEGATE,a42.listing(event))["items"]
        check("populated rejected dispute remains visible",len(disputes)==1 and disputes[0]["status"]=="REJECTED")
        a42.assert_escalation(DELEGATE,event,disputes[0]["dispute_id"],2,False)
        a42.denied(ADMIN,a42.escalation_read(event,disputes[0]["dispute_id"]),a42.UNAVAILABLE)
        a43.assert_clearance_projection(event,PARTIAL,REGULAR)
        # Existing populated legacy/B2 fixtures cannot enter the obligation-2 read.
        for wrong in (b1.E(103),a2.entry.b2.E(2)):
            org=sql(f"select organization_id from public.events where id='{wrong}';")
            check("W-F04 existing wrong-version fixture",bool(org)
                  and sql(f"select not {P}is_a2('{wrong}');")=="t")
            denied(HEAD,a43.clearance_read(wrong,PARTIAL,org),a43.UNAVAILABLE)
        check("new reads preserve populated prior histories",snapshot()==before["snapshot"])
        result=rpc(HEAD,report(before["event"]))
        verify(result); compare_source(result); audit_matches(result)
        check("populated reversal and active receipt retained",len(result["settlements"])==3
              and participant(result,before["event"],PARTIAL)["excess_centavos"]==5000)
        check("generation touches no prior history",snapshot()==before["snapshot"])
        path.unlink()

def concurrent_report(label,actor,mutation,expr,event,student,before,after):
    holder=b1.session(label+"-writer",actor,mutation,True)
    try:
        b1.barrier(label+"-writer",False)
        old=rpc(HEAD,expr)
        check(label+" report completed while writer held",holder.poll() is None)
        verify(old); audit_matches(old)
        check(label+" old snapshot exact",participant(old,event,student)==before)
        b1.result(holder)
        fresh=rpc(HEAD,expr)
        verify(fresh); audit_matches(fresh)
        check(label+" committed snapshot exact",after(participant(fresh,event,student)))
        return fresh
    finally:
        if holder.poll() is None:
            holder.terminate()
            holder.communicate(timeout=15)

def runtime():
    a44.setup()
    old,_,_=a42.published(60,[])
    sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
    event,c1,c2=a42.published(61,[(PARTIAL,2),("A2-CI-PRESENT",1),("A2-CI-PRESENT",2),
        ("A2-CI-HEAD",1)],True)
    second,d1,d2=a44.double_rate(62)
    unlocked,_,_=a42.published(63,[])
    draft,_,_,_,_=a2.setup(65)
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
        foreign,fc1,fc2,assignment,_=a2.setup(64)
        a4.finish(foreign,fc1,fc2,assignment,64,[])
        rpc(STAFF,f"public.finalize_event_obligations_v2('{foreign}')")
    finally:
        a2.ORG,a2.HEAD,a2.STAFF,a4.HEAD,a4.STAFF=saved
    rpc(HEAD,a42.grant(True,0,1))
    sub=rpc(REGULAR,a42.submit(event,c1,1,reason="PRIVATE-DISPUTE-NARRATIVE"))
    rpc(DELEGATE,a42.decide(event,sub["dispute_id"],1,"delegate:1:1","REJECTED"))
    own=rpc(HEAD,a42.submit(event,c2,2))
    rpc(DELEGATE,a42.decide(event,own["dispute_id"],2,"delegate:1:1","APPROVED_EXCUSE"))
    for n,e in enumerate((event,second),1):
        a43.age(e); rpc(HEAD,a43.lock(e,n))
    key,start,end,_=a44.open_period()
    rpc(HEAD,a44.grant(True,0,1))
    expr=report(event)
    for actor in (ADMIN,NONSTUDENT,STAFF,DELEGATE,REGULAR,ABSENT):
        denied(actor,expr,UNAVAILABLE)
    for e in (old,draft,foreign,a2.uid(3,999)):
        denied(HEAD,report(e),UNAVAILABLE)
    denied(HEAD,report(foreign,org=other),UNAVAILABLE)
    denied(HEAD,report(event,rev=2),STALE)
    denied(HEAD,report(event,start="2026-01-01",end="2026-02-01"),INVALID)
    for lo,hi in ((None,None),("2026-01-01",None),("2026-01-01","2026-01-01"),
                  ("2026-02-01","2026-01-01"),("2020-01-01","2022-01-01"),
                  ("infinity","2026-01-01"),("2026-01-01","infinity")):
        denied(HEAD,report(start=lo,end=hi),INVALID)
    check("denials no audit",audit_count()==0)
    frozen=snapshot()
    first=rpc(HEAD,expr)
    verify(first); compare_source(first); audit_matches(first)
    check("own Head and unregistered frozen participant",
          participant(first,event,"A2-CI-HEAD")["effective"]["status"]=="NOT_REQUIRED"
          and participant(first,event,UNREGISTERED)["outstanding_centavos"]==5000)
    check("optional winner and zero-rate missed slots",
          any(x["disposition"]=="optional" and x["accepted_evidence"] for x in participant(first,event,"A2-CI-HEAD")["checkpoints"])
          and any(x["disposition"]=="missed" and x["rate_centavos"]==0 for x in participant(first,event,MISSING)["checkpoints"]))
    check("approved/rejected outcomes attributable",
          {x["outcome"] for x in first["decisions"]}=={"APPROVED_EXCUSE","REJECTED"}
          and all(x["actor_id"]==DELEGATE for x in first["decisions"]))
    again=rpc(HEAD,expr)
    check("distinct generation IDs, stable unchanged dataset",first["report_id"]!=again["report_id"]
          and {k:v for k,v in first.items() if k not in ("report_id","as_of")}
              =={k:v for k,v in again.items() if k not in ("report_id","as_of")})
    check("only audit changes after report",snapshot()==frozen)
    n=audit_count()
    a42.injected_failure("a45_report_generations",HEAD,expr,
        f"select count(*)={n} from {P}a45_report_generations;")
    sql(b1.as_actor(HEAD,f"select ({expr})->>'report_id';").replace("commit;","rollback;"))
    check("caller rollback no audit",audit_count()==n)
    rec=a44.write(event,PARTIAL,key,1,1,2,0,1,token="delegate:1:1",reference="SYNTHETIC-BOOK")
    paid=concurrent_report("a45-record",DELEGATE,rec,expr,event,PARTIAL,participant(first,event,PARTIAL),
        lambda x:x["settlement_status"]=="PAID" and x["recorded_centavos"]==5000)
    fix=a43.correction(event,PARTIAL,c1,"reviewer-credited",key,1,1,2,1)
    excess=concurrent_report("a45-correction",HEAD,fix,expr,event,PARTIAL,participant(paid,event,PARTIAL),
        lambda x:x["settlement_status"]=="EXCESS_REQUIRES_RECONCILIATION" and x["recorded_centavos"]==5000
            and x["effective"]["assessed_centavos"]==0 and x["excess_centavos"]==5000)
    check("excess and unrelated outstanding not netted",
          int(excess["totals"]["excess_centavos"])==5000 and int(excess["totals"]["outstanding_centavos"])>=5000)
    rpc(HEAD,a43.correction(second,PARTIAL,d1,"excused",key,1,1,0,2))
    rpc(HEAD,a44.write(second,PARTIAL,key,1,1,1,0,2,amount=2000))
    second_expr=report(second)
    p2=rpc(HEAD,second_expr)
    reverse=a44.write(second,PARTIAL,key,1,1,1,1,3,reversal=1,reason="PRIVATE-REVERSAL-NARRATIVE")
    reversed_data=concurrent_report("a45-reverse",HEAD,reverse,second_expr,second,PARTIAL,participant(p2,second,PARTIAL),
        lambda x:x["settlement_status"]=="OUTSTANDING" and x["recorded_centavos"]==0 and x["outstanding_centavos"]==2000)
    check("reversal references original amount", [x["action"] for x in reversed_data["settlements"]]==["record","reverse"]
          and reversed_data["settlements"][1]["reversed_revision"]=="1")
    rpc(HEAD,a44.write(second,PARTIAL,key,1,1,1,2,4,amount=2000))
    dates=json.loads(sql(f"select jsonb_build_array(min((starts_at at time zone 'Asia/Manila')::date),max((starts_at at time zone 'Asia/Manila')::date)) from public.events where id in ('{event}','{second}','{unlocked}');"))
    lo,hi=date.fromisoformat(dates[0]),date.fromisoformat(dates[1])+timedelta(days=1)
    result=rpc(HEAD,report(start=lo.isoformat(),end=hi.isoformat()))
    verify(result); compare_source(result); audit_matches(result)
    check("range only own published events",set(x["event_id"] for x in result["events"])=={event,second,unlocked}
          and any(x["event_id"]==unlocked and x["provisional"] and x["administrative_status"]=="UNLOCKED" for x in result["events"]))
    check("full record reversal rerecord chain", [x["revision"] for x in result["settlements"]
        if x["event_id"]==second and x["student_id"]==PARTIAL]==["1","2","3"])
    check("private narratives excluded",all(x not in json.dumps(result) for x in
          ("PRIVATE-DISPUTE-NARRATIVE","PRIVATE-REVERSAL-NARRATIVE")))
    empty=rpc(HEAD,report(start=(hi+timedelta(days=1)).isoformat(),end=(hi+timedelta(days=2)).isoformat()))
    verify(empty); audit_matches(empty)
    check("authorized empty scope",empty["counts"]["events"]==0 and empty["participants"]==[])
    boundary=rpc(HEAD,report(start=(lo-timedelta(days=1)).isoformat(),end=lo.isoformat()))
    check("exclusive local date end",boundary["events"]==[])
    other_data=rpc(STAFF,report(foreign,org=other))
    check("other Head own event only",len(other_data["events"])==1 and other_data["events"][0]["event_id"]==foreign)
    n=audit_count()
    small=f"jsonb_build_object('report_id',({expr})->'report_id')"
    holder=b1.session("a45-report-first",HEAD,small,True)
    try:
        b1.barrier("a45-report-first",False)
        status=rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',false,1)")
        check("report holds authority against revocation",status["status"]=="busy")
        b1.result(holder)
    finally:
        if holder.poll() is None: holder.terminate(); holder.communicate(timeout=15)
    check("report first commits one audit",audit_count()==n+1)
    revoke=f"public.update_org_member('{ORG}','{HEAD}','leader',false,1)"
    a43.blocked("a45-revoke-first",ADMIN,revoke,HEAD,expr)
    denied(HEAD,expr,UNAVAILABLE)
    check("revocation first no audit",audit_count()==n+1)
    rpc(ADMIN,f"public.update_org_member('{ORG}','{HEAD}','leader',true,2)")
    denied(HEAD,expr,STALE)
    sql(f"update auth.users set email_confirmed_at=null where id='{HEAD}';")
    denied(HEAD,report(event,rev=3),UNAVAILABLE)
    sql(f"update auth.users set email_confirmed_at=now() where id='{HEAD}';")
    duplicate="a4500000-0000-4000-8000-000000000010"
    sql(f"insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) "
        f"values('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',"
        "'A2-CI-HEAD@hnu.edu.ph',now(),now(),now());")
    try:
        denied(HEAD,report(event,rev=3),UNAVAILABLE)
    finally:
        sql(f"delete from auth.users where id='{duplicate}';")
    check("stale and ambiguous identity failures no audit",audit_count()==n+1)
    rpc(HEAD,report(event,rev=3))
    # Real freeze/finalization of representative and oversized events.
    sql("insert into public.students(student_id,full_name,program_code,year_level) "
        "select 'A45-CI-'||lpad(n::text,5,'0'),'Synthetic report participant','BSIT',1 from generate_series(1,600) n;")
    big,_,_=a42.published(70,[])
    big_expr=report(big,rev=3)
    capacity=rpc(HEAD,big_expr)
    verify(capacity); audit_matches(capacity)
    check("representative >=600 participants, complete obligations",
          capacity["counts"]["participants"]>=600 and capacity["counts"]["checkpoint_rows"]==2*capacity["counts"]["participants"])
    sql("insert into public.students(student_id,full_name,program_code,year_level) "
        "select 'A45-OVER-'||lpad(n::text,5,'0'),'Synthetic oversized participant','BSIT',1 from generate_series(1,1401) n;")
    oversized,_,_=a42.published(71,[])
    n=audit_count()
    denied(HEAD,report(oversized,rev=3),TOO_LARGE)
    check("oversized denied without partial audit",audit_count()==n)
    check("narrow event still available",rpc(HEAD,big_expr)["counts"]==capacity["counts"])
    for mutation in (f"update {P}a45_report_generations set actor_id=actor_id;",
                     f"delete from {P}a45_report_generations;",f"truncate {P}a45_report_generations;"):
        try:
            sql(mutation)
        except AssertionError as exc:
            check("audit immutable","Clearance history immutable" in str(exc))
        else:
            raise AssertionError("generation history mutation allowed")

if __name__=="__main__":
    mode=sys.argv[1] if len(sys.argv)==2 else ""
    if mode in ("upgrade-seed","upgrade-check"):
        upgrade(mode)
    elif mode=="runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
