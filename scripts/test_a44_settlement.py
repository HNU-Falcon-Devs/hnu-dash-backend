#!/usr/bin/env python3
"""A4.4 isolated synthetic settlement upgrade, authority and transaction tests."""
import json
import os
from pathlib import Path
import sys
import test_a43_clearance as a43

a42,a4,a2,b1=a43.a42,a43.a4,a43.a2,a43.b1
sql,rpc,rows,q=a43.sql,a43.rpc,a43.rows,a43.q
HEAD,ADMIN,STAFF,ORG=a43.HEAD,a43.ADMIN,a43.STAFF,a43.ORG
REGULAR,ABSENT,EMPTY,PRESENT,DELEGATE,NONSTUDENT=(
    a43.REGULAR,a43.ABSENT,a43.EMPTY,a43.PRESENT,a43.DELEGATE,a43.NONSTUDENT)
P=a43.P
UNAVAILABLE="Settlement unavailable"
STALE="Stale settlement revision"
AUTH="Stale settlement authority"
PERIOD="Settlement period unavailable"
INVALID="Invalid settlement request"
CONFLICT="Settlement request conflicts"
PARTIAL="A2-CI-PARTIAL"
MISSING="A2-CI-ABSENT"
UNREGISTERED="A44-CI-UNREGISTERED"
a42.DENIAL_CODES.update({UNAVAILABLE:"42501",STALE:"55000",AUTH:"55000",PERIOD:"55000",
    INVALID:"22023",CONFLICT:"23505","Stale assessment revision":"55000",
    "Settlement amount mismatch":"55000","Settlement already recorded":"55000",
    "Settlement reversal unavailable":"55000","Settlement grant unchanged":"55000"})
denied=a42.denied

def check(label,condition):
    assert condition,label
    print("A44_PASS "+label,flush=True)

def snapshot(runtime=False):
    out=a43.snapshot(runtime)
    for name in ("locks","seasons","schedules","corrections"):
        table=P+"a43_"+name
        out[table]=json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by to_jsonb(x)::text collate \"C\"),'[]') from {table} x;"))
    return out

def history_rows():
    return json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by event_id,student_id,revision),'[]') from {P}a44_settlements x;"))

def grant(active,rev,n,target=DELEGATE,member=1,head=1,org=ORG):
    return f"public.set_settlement_grant_v1('{org}','{target}',{str(active).lower()},{head},{member},{rev},'{a2.uid(15,n)}')"

def grant_read(target=DELEGATE):
    return f"public.get_settlement_grant_v1('{ORG}','{target}')"

def read(event,student=None,limit=50,before=None):
    return f"public.get_attendance_settlement_v1('{event}',{q(student) if student is not None else 'null'},{limit},{before if before is not None else 'null'})"

def events(org=ORG,limit=100,offset=0):
    return f"public.list_settlement_events_v1('{org}',{limit},{offset})"

def participants(event,org=ORG,limit=100,offset=0):
    return f"public.list_settlement_participants_v1('{org}','{event}',{limit},{offset})"

def discovery_denied(actor,event,org=ORG):
    denied(actor,events(org),UNAVAILABLE)
    denied(actor,participants(event,org),UNAVAILABLE)

def assert_discovery(actor,event,token,expected,org=ORG):
    page=rpc(actor,participants(event,org))
    check("R1 exact participant envelope, ID-only filtered ordering",
          page==dict(organization_id=org,event_id=event,authority_token=token,
                     items=[dict(student_id=s) for s in sorted(expected)]))
    for i,item in enumerate(page["items"]):
        check("R1 filtered participant pagination",
              rpc(actor,participants(event,org,1,i))==dict(page,items=[item]))
    check("R1 authorized empty participant page",
          rpc(actor,participants(event,org,1,len(expected)))==dict(page,items=[]))
    return page

def write(event,student,key,srev,orev,erev,rev,n,token="head:1",amount=5000,reference=None,reversal=None,reason=None):
    action="record" if reversal is None else "reverse"
    if reversal is not None:
        amount=None
    return (f"public.write_attendance_settlement_v1('{event}',{q(student)},{q(action)},"
        f"{amount if amount is not None else 'null'},{q(reference) if reference is not None else 'null'},"
        f"{reversal if reversal is not None else 'null'},{q(reason) if reason is not None else 'null'},"
        f"{erev},{rev},{q(token)},'{key}',{srev},{orev},'{a2.uid(15,1000+n)}')")

def setup():
    a42.setup_actors()
    sql(f"insert into public.students(student_id,full_name,program_code,year_level) "
        f"values('{UNREGISTERED}','Synthetic unregistered','BSIT',1);")

def double_rate(n):
    event,c1,c2,assignment,save=a2.setup(n,a2.MIXED,True)
    rpc(HEAD,save(c2,"update","Afternoon IN",2,True,2000,True,10000))
    a4.finish(event,c1,c2,assignment,n,[])
    rpc(HEAD,f"public.finalize_event_obligations_v2('{event}')")
    return event,c1,c2

def open_period():
    start,end=a43.stamp("-1 hour"),a43.stamp("14 days")
    sx=a43.season("open",0,1,start,end)
    sr=rpc(ADMIN,sx)
    key=sr["season_id"]
    ox=a43.schedule(key,1,0,1,start,end)
    org=rpc(HEAD,ox)
    return key,start,end,[(ADMIN,sx,sr),(HEAD,ox,org)]

def upgrade(mode):
    path=Path(os.environ["RUNNER_TEMP"])/"a44-upgrade.json"
    if mode=="upgrade-seed":
        check("exact 20 migration baseline",sql("select count(*) from supabase_migrations.schema_migrations;")=="20")
        a2.entry.upgrade("correction-seed")
        legacy_path=Path(os.environ["RUNNER_TEMP"])/"hnu-dash-entry-correction-snapshot.json"
        legacy=json.loads(legacy_path.read_text())["replays"]
        legacy_path.unlink()
        setup()
        sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
        event,c1,c2=a42.published(91,[(PARTIAL,2)])
        g=a42.grant(True,0,1)
        gr=rpc(HEAD,g)
        sx=a42.submit(event,c1,1)
        sub=rpc(REGULAR,sx)
        dx=a42.decide(event,sub["dispute_id"],1,"delegate:1:1","REJECTED")
        dec=rpc(DELEGATE,dx)
        a43.age(event)
        lx=a43.lock(event,1)
        locked=rpc(HEAD,lx)
        key,_,_,period=open_period()
        cx=a43.correction(event,PARTIAL,c1,"excused",key,1,1,2,1)
        corr=rpc(HEAD,cx)
        old=[(HEAD,a4.creation(event)),(HEAD,f"public.finalize_event_obligations_v2('{event}')")]
        path.write_text(json.dumps(dict(event=event,snapshot=snapshot(),
            legacy=legacy,receipts=[(HEAD,g,gr),(REGULAR,sx,sub),(DELEGATE,dx,dec),(HEAD,lx,locked),
                *period,(HEAD,cx,corr)],old=[(actor,expr,rpc(actor,expr)) for actor,expr in old],
            reads=[(REGULAR,a4.detail(event),rpc(REGULAR,a4.detail(event))),
                (REGULAR,a42.effective(event),rpc(REGULAR,a42.effective(event))),
                (HEAD,a42.review_detail(event,sub["dispute_id"]),rpc(HEAD,a42.review_detail(event,sub["dispute_id"]))),
                (HEAD,a43.lock_read(event),rpc(HEAD,a43.lock_read(event))),
                (HEAD,a43.schedule_read(),rpc(HEAD,a43.schedule_read())),
                (REGULAR,a43.history(event,PARTIAL),rows(REGULAR,a43.history(event,PARTIAL)))])))
    else:
        before=json.loads(path.read_text())
        check("exact populated original, dispute and clearance histories preserved",snapshot()==before["snapshot"])
        check("no implicit grants or settlement backfill",sql(f"select not exists(select 1 from {P}a44_settlement_grants) and not exists(select 1 from {P}a44_settlements);")=="t")
        for actor,expr,receipt in before["legacy"]+before["receipts"]:
            b1.same_receipt(receipt,rpc(actor,expr))
        for actor,expr,receipt in before["old"]:
            check("original replay exact",rpc(actor,expr)==receipt)
        for actor,expr,receipt in before["reads"]:
            check("prior read wire exact",rows(actor,expr)==receipt)
        check("zero due no recorded payment",rpc(REGULAR,read(before["event"]))["status"]=="NO_PAYMENT_REQUIRED")
        event=before["event"]
        check("R1 populated upgrade exposes locked event only to authorized Head",
              [x["event_id"] for x in rpc(HEAD,events())["items"]]==[event])
        check("R1 populated upgrade contains exact selected student ID",
              {"student_id":PARTIAL} in rpc(HEAD,participants(event))["items"])
        discovery_denied(DELEGATE,event)
        for wrong in (b1.E(103),a2.entry.b2.E(2)):
            org=sql(f"select organization_id from public.events where id='{wrong}';")
            check("R1 existing wrong-version fixture",bool(org)
                  and sql(f"select not {P}is_a2('{wrong}');")=="t")
            denied(HEAD,participants(wrong,org),UNAVAILABLE)
            denied(HEAD,participants(wrong),UNAVAILABLE)
        check("all prior rows unchanged after replay",snapshot()==before["snapshot"])
        path.unlink()

def runtime():
    setup()
    old,_,_=a42.published(60,[])
    sql(f"insert into {P}a4_enabled_organizations values('{ORG}');")
    event,c1,c2=a42.published(61,[(PARTIAL,2),("A2-CI-PRESENT",1),("A2-CI-PRESENT",2)],True)
    second,d1,d2=double_rate(62)
    third,_,_=a42.published(63,[])
    # Real foreign published/locked event, not just unknown UUID.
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
    a43.age(foreign)
    rpc(STAFF,a43.lock(foreign,4))
    sx=a42.submit(event,c1,1)
    sub=rpc(REGULAR,sx)
    rpc(HEAD,a42.decide(event,sub["dispute_id"],1,"head:1","REJECTED"))
    rpc(HEAD,a42.grant(True,0,1))
    own_sub=rpc(HEAD,a42.submit(event,c2,2))
    rpc(DELEGATE,a42.decide(event,own_sub["dispute_id"],2,"delegate:1:1","REJECTED"))
    check("R1 authorized organization with no locked event",
          rpc(HEAD,events())==dict(organization_id=ORG,authority_token="head:1",items=[]))
    for e in (event,second):
        a43.age(e)
        rpc(HEAD,a43.lock(e,1 if e==event else 2))
    frozen=a43.snapshot(runtime=True)
    before_read=snapshot()
    selected=a43.clearance_read(event,PARTIAL)
    a43.assert_clearance_projection(event,PARTIAL,REGULAR)
    a43.assert_clearance_projection(foreign,PARTIAL,REGULAR,org=other,head=STAFF)
    for actor in (ADMIN,NONSTUDENT,DELEGATE,STAFF,REGULAR,EMPTY):
        denied(actor,selected,a43.UNAVAILABLE)
    for expr in (a43.clearance_read(foreign,PARTIAL),a43.clearance_read(foreign,PARTIAL,other),
                 a43.clearance_read(event,PARTIAL,other),a43.clearance_read(event,"A2-CI-HEAD"),
                 a43.clearance_read(event,"A2-CI-EXCLUDED"),a43.clearance_read(event,"UNKNOWN-SYNTHETIC"),
                 a43.clearance_read(a2.uid(3,99),PARTIAL),a43.clearance_read(old,PARTIAL),
                 a43.clearance_read(third,PARTIAL)):
        denied(HEAD,expr,a43.UNAVAILABLE)
    unregistered=rpc(HEAD,a43.clearance_read(event,UNREGISTERED))
    check("W-F04 unregistered frozen target and both required missed slots",
          unregistered["student_id"]==UNREGISTERED and unregistered["effective"]["assessed_centavos"]==5000
          and unregistered["effective"]["revision"]==0
          and len(unregistered["checkpoints"])==2
          and all(x["required"] and x["disposition"]=="missed" for x in unregistered["checkpoints"])
          and sql(f"select not exists(select 1 from public.profiles where student_id='{UNREGISTERED}');")=="t")
    sql(f"insert into public.platform_admins(user_id) values('{HEAD}');")
    try:
        a43.assert_clearance_projection(event,PARTIAL,REGULAR)
        denied(HEAD,a43.clearance_read(foreign,PARTIAL,other),a43.UNAVAILABLE)
        check("R1 dual role uses independent owning Head authority",
              rpc(HEAD,events())["authority_token"]=="head:1")
        discovery_denied(HEAD,foreign,other)
    finally:
        sql(f"delete from public.platform_admins where user_id='{HEAD}';")
    check("W-F04 reads and denials preserve prior rows and settlement defaults",
          snapshot()==before_read and history_rows()==[]
          and sql(f"select not exists(select 1 from {P}a44_settlement_grants);")=="t")
    event_page=rpc(HEAD,events())
    expected_events=json.loads(sql(f"select jsonb_agg(jsonb_build_object('organization_id',organization_id,"
        f"'event_id',id,'title',title,'starts_at',starts_at) order by starts_at desc,id desc) "
        f"from public.events where id in ('{event}','{second}');"))
    check("R1 exact Head event envelope, locked published scope, ordering",
          event_page==dict(organization_id=ORG,authority_token="head:1",items=expected_events))
    for i,item in enumerate(expected_events):
        check("R1 deterministic event page",rpc(HEAD,events(limit=1,offset=i))==dict(event_page,items=[item]))
    check("R1 empty event page retains token",rpc(HEAD,events(limit=1,offset=2))==dict(event_page,items=[]))
    for actor in (ADMIN,NONSTUDENT,DELEGATE,STAFF,REGULAR,EMPTY):
        discovery_denied(actor,event)
    for expr in (participants(foreign),participants(foreign,other),participants(event,other),
                 participants(old),participants(third),participants(a2.uid(3,99))):
        denied(HEAD,expr,UNAVAILABLE)
    denied(HEAD,events(other),UNAVAILABLE)
    check("R1 foreign owning Head scoped to foreign locked event",
          [x["event_id"] for x in rpc(STAFF,events(other))["items"]]==[foreign])
    denied(STAFF,participants(event,other),UNAVAILABLE)
    target_ids=json.loads(sql(f"select jsonb_agg(student_id order by student_id collate \"C\") "
        f"from {P}a4_original_results where event_id='{event}';"))
    check("R1 frozen fixture includes both own and unregistered targets",
          "A2-CI-HEAD" in target_ids and UNREGISTERED in target_ids)
    assert_discovery(HEAD,event,"head:1",[s for s in target_ids if s!="A2-CI-HEAD"])
    check("R1 discovery leaves original, grant and settlement histories unchanged",
          snapshot()==before_read and history_rows()==[]
          and sql(f"select not exists(select 1 from {P}a44_settlement_grants);")=="t")
    key,start,end,_=open_period()
    initial=write(event,PARTIAL,key,1,1,2,0,1,token="delegate:1:1",reference="SYNTHETIC-BOOK-1")
    # Dispute-review permission is independent of settlement capability.
    denied(HEAD,read(foreign,PARTIAL),UNAVAILABLE)
    denied(HEAD,write(foreign,PARTIAL,key,1,1,0,0,90),UNAVAILABLE)
    check("own foreign-event read independent",rpc(REGULAR,read(foreign))["assessed_centavos"]==5000)
    for actor in (ADMIN,NONSTUDENT,DELEGATE,STAFF,REGULAR,EMPTY):
        denied(actor,initial,UNAVAILABLE)
    for actor in (ADMIN,NONSTUDENT,DELEGATE,STAFF,ABSENT):
        denied(actor,read(event,PARTIAL),UNAVAILABLE)
    denied(HEAD,read(old,PARTIAL),UNAVAILABLE)
    denied(HEAD,read(third,PARTIAL),UNAVAILABLE)
    denied(HEAD,write(third,PARTIAL,key,1,1,0,0,2),UNAVAILABLE)
    denied(HEAD,write(old,PARTIAL,key,1,1,0,0,2),UNAVAILABLE)
    denied(HEAD,write(event,"A2-CI-EXCLUDED",key,1,1,0,0,2),UNAVAILABLE)
    denied(HEAD,write(event,"A2-CI-HEAD",key,1,1,0,0,2),UNAVAILABLE)
    denied(HEAD,grant(True,0,1,target=HEAD),UNAVAILABLE)
    for actor in (ADMIN,DELEGATE,STAFF):
        denied(actor,grant(True,0,1),UNAVAILABLE)
    denied(HEAD,grant(True,0,1,org=a2.OTHER),UNAVAILABLE)
    denied(HEAD,grant(True,0,1,member=2),AUTH)
    check("default no settlement capability",not rpc(HEAD,grant_read())["active"])
    g=rpc(HEAD,grant(True,0,1))
    b1.same_receipt(g,rpc(HEAD,grant(True,0,1)))
    denied(HEAD,grant(False,0,1),CONFLICT)
    check("explicit separate grant active",rpc(HEAD,grant_read())["active"])
    denied(DELEGATE,selected,a43.UNAVAILABLE)
    check("R1 own delegate participant exists in frozen fixture","A42-CI-DELEGATE" in target_ids)
    assert_discovery(DELEGATE,event,"delegate:1:1",[s for s in target_ids if s!="A42-CI-DELEGATE"])
    # Use existing linked EMPTY actor, added after freeze; no capture/review grant.
    sql(f"insert into public.organization_memberships(organization_id,user_id,role,granted_by) "
        f"values('{ORG}','{EMPTY}','staff','{ADMIN}');")
    rpc(HEAD,grant(True,0,80,target=EMPTY))
    check("R1 settlement-only Staff has neither capture nor review authority",
          sql(f"select not exists(select 1 from public.event_staff where staff_user_id='{EMPTY}') "
              f"and {P}a42_authority('{ORG}','{EMPTY}') is null;")=="t")
    check("R1 settlement-only Staff discovers eligible events and live token",
          rpc(EMPTY,events())==dict(event_page,authority_token="delegate:1:1"))
    assert_discovery(EMPTY,event,"delegate:1:1",target_ids)
    check("R1 selected unregistered target exact read remains authoritative",
          rpc(EMPTY,read(event,UNREGISTERED))["authority_token"]=="delegate:1:1")
    denied(EMPTY,selected,a43.UNAVAILABLE)
    denied(EMPTY,events(other),UNAVAILABLE)
    before_selection=snapshot()
    grants_before=sql(f"select jsonb_agg(to_jsonb(g) order by organization_id,user_id,revision) from {P}a44_settlement_grants g;")
    rpc(EMPTY,events()); rpc(EMPTY,participants(event))
    check("R1 selection no writes",snapshot()==before_selection and history_rows()==[]
          and grants_before==sql(f"select jsonb_agg(to_jsonb(g) order by organization_id,user_id,revision) from {P}a44_settlement_grants g;"))
    sql(f"update public.organizations set active=false where id='{ORG}';")
    try:
        discovery_denied(HEAD,event); discovery_denied(EMPTY,event)
    finally:
        sql(f"update public.organizations set active=true where id='{ORG}';")
    # Privileged disposable relink fixture tests original submitting actor
    # recusal independently of current linked student ID; restore in finally.
    sql(f"begin; update public.students set institutional_email=null where student_id='A2-CI-HEAD';"
        f"update public.students set institutional_email='a2-ci-head@hnu.edu.ph' where student_id='{UNREGISTERED}';"
        f"update public.profiles set student_id='{UNREGISTERED}' where user_id='{HEAD}'; commit;")
    try:
        denied(HEAD,write(event,"A2-CI-HEAD",key,1,1,2,0,90,amount=10000),UNAVAILABLE)
        denied(HEAD,read(event,"A2-CI-HEAD"),UNAVAILABLE)
        denied(HEAD,a43.clearance_read(event,"A2-CI-HEAD"),a43.UNAVAILABLE)
        denied(HEAD,a43.clearance_read(event,UNREGISTERED),a43.UNAVAILABLE)
        a43.assert_clearance_projection(event,PARTIAL,REGULAR)
        assert_discovery(HEAD,event,"head:1",
                         [s for s in target_ids if s not in ("A2-CI-HEAD",UNREGISTERED)])
    finally:
        sql(f"begin; update public.students set institutional_email=null where student_id='{UNREGISTERED}';"
            f"update public.students set institutional_email='a2-ci-head@hnu.edu.ph' where student_id='A2-CI-HEAD';"
            f"update public.profiles set student_id='A2-CI-HEAD' where user_id='{HEAD}'; commit;")
    denied(DELEGATE,write(event,"A42-CI-DELEGATE",key,1,1,0,0,2,token="delegate:1:1",amount=10000),UNAVAILABLE)
    denied(DELEGATE,write(event,PARTIAL,key,1,1,2,0,2,token="delegate:1:2"),AUTH)
    denied(HEAD,write(event,PARTIAL,key,1,1,1,0,2),"Stale assessment revision")
    denied(HEAD,write(event,PARTIAL,key,1,1,2,1,2),STALE)
    denied(HEAD,write(event,PARTIAL,key,1,1,2,0,2,amount=4999),"Settlement amount mismatch")
    denied(HEAD,write(event,PARTIAL,key,1,1,2,0,2,amount=0),INVALID)
    denied(HEAD,write(event,"A2-CI-PRESENT",key,1,1,0,0,2),"Settlement amount mismatch")
    denied(HEAD,write(event,PARTIAL,key,1,1,2,0,2,reference="x"*161),INVALID)
    check("denials leave no settlement history",history_rows()==[])
    check("own due and no payment required",
          rpc(REGULAR,read(event))["outstanding_centavos"]==5000
          and rpc(PRESENT,read(event))["status"]=="NO_PAYMENT_REQUIRED")
    denied(ABSENT,read(event,PARTIAL),UNAVAILABLE)
    denied(REGULAR,read(event,PARTIAL,101),INVALID)
    a42.injected_failure("a44_settlements",DELEGATE,initial,
        f"select not exists(select 1 from {P}a44_settlements);")

    # Exact concurrent retry and competing different request cannot double-pay.
    first=a43.blocked("a44-exact-retry",DELEGATE,initial,DELEGATE,initial)
    b1.same_receipt(first,rpc(DELEGATE,initial))
    denied(DELEGATE,write(event,PARTIAL,key,1,1,2,0,1,token="delegate:1:1",reference="Changed"),CONFLICT)
    denied(HEAD,write(event,PARTIAL,key,1,1,2,0,3),STALE)
    denied(HEAD,write(event,PARTIAL,key,1,1,2,1,3),"Settlement already recorded")
    check("paid exact once",rpc(REGULAR,read(event))["status"]=="PAID" and len(history_rows())==1)
    own_paid=rpc(DELEGATE,write(event,"A2-CI-HEAD",key,1,1,2,0,91,token="delegate:1:1",amount=10000))
    denied(HEAD,write(event,"A2-CI-HEAD",key,1,1,2,1,92,reversal=1,reason="Self reversal"),UNAVAILABLE)
    check("own student view remains independent",rpc(HEAD,read(event))["active_receipt"]["request_id"]==own_paid["request_id"])
    denied(DELEGATE,write(event,PARTIAL,key,1,1,2,1,3,token="delegate:1:1",reversal=1,reason="Erroneous entry"),UNAVAILABLE)
    # Payment fact survives the correction; race on a separate participant
    # demonstrates settlement-first against correction using the real event lock.
    pay_missing=write(event,MISSING,key,1,1,0,0,4,token="delegate:1:1")
    fix_missing=a43.correction(event,MISSING,c1,"reviewer-credited",key,1,1,0,1)
    paid_missing=a43.blocked("a44-record-first-correction",DELEGATE,pay_missing,HEAD,fix_missing)
    rpc(HEAD,fix_missing)
    rpc(HEAD,a43.correction(event,PARTIAL,c1,"excused",key,1,1,2,2))
    for actor in (REGULAR,ABSENT):
        p=rpc(actor,read(event))
        check("post-payment zero due retains recorded amount and exposes excess",
            p["status"]=="EXCESS_REQUIRES_RECONCILIATION" and p["assessed_centavos"]==0
            and p["recorded_centavos"]==5000 and p["outstanding_centavos"]==0 and p["excess_centavos"]==5000)
    b1.same_receipt(first,rpc(DELEGATE,initial))
    check("receipt not rewritten by correction",rpc(REGULAR,read(event))["active_receipt"]=={k:v for k,v in first.items() if k!="replayed"})

    # Correction-first changes the positive amount, not only the revision.
    fix=a43.correction(second,PARTIAL,d1,"excused",key,1,1,0,3)
    oldpay=write(second,PARTIAL,key,1,1,0,0,5,amount=7000)
    a43.blocked("a44-correction-first-record",HEAD,fix,HEAD,oldpay)
    denied(HEAD,oldpay,"Stale assessment revision")
    denied(HEAD,write(second,PARTIAL,key,1,1,1,0,5,amount=7000),"Settlement amount mismatch")
    newpay=write(second,PARTIAL,key,1,1,1,0,5,amount=2000)
    paid=rpc(HEAD,newpay)
    # Explicit reversal has no refund semantics; re-record only full live amount.
    reverse=write(second,PARTIAL,key,1,1,1,1,6,reversal=1,reason="Synthetic mistaken record")
    denied(HEAD,write(second,PARTIAL,key,1,1,1,1,6,reversal=1),INVALID)
    denied(HEAD,write(second,PARTIAL,key,1,1,1,1,6,reversal=3,reason="Wrong record"),"Settlement reversal unavailable")
    a42.injected_failure("a44_settlements",HEAD,reverse,
        f"select count(*)=1 from {P}a44_settlements where event_id='{second}' and student_id='{PARTIAL}';")
    competing=write(second,PARTIAL,key,1,1,1,1,7,reversal=1,reason="Competing reversal")
    rev=a43.blocked("a44-competing-reversal",HEAD,reverse,HEAD,competing)
    denied(HEAD,competing,STALE)
    b1.same_receipt(rev,rpc(HEAD,reverse))
    check("reversal preserves original and restores outstanding",rpc(REGULAR,read(second))["status"]=="OUTSTANDING"
          and rpc(REGULAR,read(second))["outstanding_centavos"]==2000 and rev["amount_centavos"]==2000)
    rerecord=write(second,PARTIAL,key,1,1,1,2,8,amount=2000)
    third_receipt=a43.blocked("a44-competing-record",HEAD,rerecord,HEAD,write(second,PARTIAL,key,1,1,1,2,9,amount=2000))
    check("re-record increments independent history",third_receipt["revision"]=="3" and rpc(REGULAR,read(second))["assessment_revision"]==1)
    page=rpc(REGULAR,read(second,limit=2))["history"]
    check("bounded deterministic keyset history", [x["revision"] for x in page]==["3","2"]
          and [x["revision"] for x in rpc(REGULAR,read(second,limit=2,before=2))["history"]]==["1"])
    check("one active receipt, preserved reversed record",rpc(REGULAR,read(second))["active_receipt"]["revision"]=="3")
    b1.same_receipt(paid,rpc(HEAD,newpay))

    # Unregistered frozen student is payable without Auth/profile. Grant
    # revocation races serialize on the organization; membership on its row.
    u=write(second,UNREGISTERED,key,1,1,0,0,10,token="delegate:1:1",amount=7000)
    revoke=grant(False,1,2)
    def membership_contender():
        res=rpc(ADMIN,f"public.update_org_member('{ORG}','{DELEGATE}','staff',false,1)")
        check("membership deactivation blocked by collection",res["status"]=="busy")
    unr=a43.blocked("a44-collect-first-revoke",DELEGATE,u,HEAD,revoke,membership_contender)
    check("unregistered frozen student recorded",unr["amount_centavos"]==7000
          and sql(f"select not exists(select 1 from public.profiles where student_id='{UNREGISTERED}');")=="t")
    rpc(HEAD,revoke)
    denied(DELEGATE,u,UNAVAILABLE)
    denied(DELEGATE,read(second,UNREGISTERED),UNAVAILABLE)
    discovery_denied(DELEGATE,event)
    rpc(HEAD,grant(True,2,3))
    check("R1 regrant exposes fresh token",rpc(DELEGATE,events())["authority_token"]=="delegate:1:3")
    un=write(event,UNREGISTERED,key,1,1,0,0,11,token="delegate:1:3")
    a43.blocked("a44-revoke-first-collect",HEAD,grant(False,3,4),DELEGATE,un)
    denied(DELEGATE,un,UNAVAILABLE)
    rpc(HEAD,grant(True,4,5))
    check("membership deactivation",rpc(ADMIN,f"public.update_org_member('{ORG}','{DELEGATE}','staff',false,1)")["status"]=="updated")
    denied(DELEGATE,un,UNAVAILABLE)
    discovery_denied(DELEGATE,event)
    check("membership rejoin",rpc(ADMIN,f"public.update_org_member('{ORG}','{DELEGATE}','staff',true,2)")["status"]=="updated")
    check("old grant not revived",not rpc(HEAD,grant_read())["active"])
    discovery_denied(DELEGATE,event)
    denied(DELEGATE,un,UNAVAILABLE)
    rpc(HEAD,grant(False,5,6,member=3))
    rpc(HEAD,grant(True,6,7,member=3))
    denied(DELEGATE,u,AUTH)
    # A live different linked identity cannot inherit the original designation.
    sql(f"begin; update public.students set institutional_email=null where student_id='A42-CI-DELEGATE';"
        f"update public.students set institutional_email='a42-ci-delegate@hnu.edu.ph' where student_id='{UNREGISTERED}';"
        f"update public.profiles set student_id='{UNREGISTERED}' where user_id='{DELEGATE}'; commit;")
    try:
        discovery_denied(DELEGATE,event)
    finally:
        sql(f"begin; update public.students set institutional_email=null where student_id='{UNREGISTERED}';"
            f"update public.students set institutional_email='a42-ci-delegate@hnu.edu.ph' where student_id='A42-CI-DELEGATE';"
            f"update public.profiles set student_id='A42-CI-DELEGATE' where user_id='{DELEGATE}'; commit;")
    duplicate=a2.uid(1,99)
    sql(f"insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) "
        f"values('{duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',"
        "'A42-CI-DELEGATE@hnu.edu.ph',null,now(),now());")
    try:
        discovery_denied(DELEGATE,event)
    finally:
        sql(f"delete from auth.users where id='{duplicate}';")
    sql(f"update auth.users set email_confirmed_at=null where id='{DELEGATE}';")
    discovery_denied(DELEGATE,event)
    denied(DELEGATE,un,UNAVAILABLE)
    # Stale target may be revoked without requiring an active identity.
    rpc(HEAD,grant(False,7,8,member=3))
    sql(f"update auth.users set email_confirmed_at=now() where id='{DELEGATE}';")
    denied(DELEGATE,un,UNAVAILABLE)

    # Period closure on both levels, with genuine contention. Remaining
    # unregistered event due is positive and has no active receipt.
    to_record=write(event,UNREGISTERED,key,1,1,0,0,12)
    close_org=a43.schedule(key,1,1,2,start,a43.stamp("-1 second"))
    a43.blocked("a44-org-close-first",HEAD,close_org,HEAD,to_record)
    denied(HEAD,to_record,STALE)
    denied(HEAD,write(event,UNREGISTERED,key,1,2,0,0,12),PERIOD)
    denied(HEAD,write(second,PARTIAL,key,1,2,1,3,13,reversal=3,reason="Outside window"),PERIOD)
    b1.same_receipt(third_receipt,rpc(HEAD,rerecord))
    future_start=a43.stamp("1 hour")
    rpc(HEAD,a43.schedule(key,1,2,3,future_start,end))
    denied(HEAD,write(event,UNREGISTERED,key,1,3,0,0,12),PERIOD)
    rpc(HEAD,a43.schedule(key,1,3,4,start,end))
    latest=write(event,UNREGISTERED,key,1,4,0,0,12)
    close_season=a43.season("close",1,2)
    newest=a43.blocked("a44-record-first-season-close",HEAD,latest,ADMIN,close_season)
    # Reverse after season closes is denied while historical replay succeeds.
    pending_reverse=write(event,UNREGISTERED,key,1,4,0,1,14,reversal=1,reason="Synthetic reversal")
    a43.blocked("a44-season-close-first-reverse",ADMIN,close_season,HEAD,pending_reverse)
    denied(HEAD,pending_reverse,STALE)
    denied(HEAD,write(event,UNREGISTERED,key,2,4,0,1,14,reversal=1,reason="Synthetic reversal"),PERIOD)
    b1.same_receipt(newest,rpc(HEAD,latest))
    b1.same_receipt(rev,rpc(HEAD,reverse))
    check("read-only after closure",not rpc(REGULAR,read(second))["clearance_active"])
    check("R1 historical selection outside active season",rpc(HEAD,events())==event_page)
    assert_discovery(EMPTY,event,"delegate:1:1",target_ids)

    # New season never inherits schedules; fresh time is checked after waiting.
    ns=rpc(ADMIN,a43.season("open",2,3,start,end))
    key=ns["season_id"]
    pending=write(event,UNREGISTERED,key,3,1,0,1,15,reversal=1,reason="Synthetic reversal")
    denied(HEAD,pending,STALE)
    deadline=a43.stamp("6 seconds")
    rpc(HEAD,a43.schedule(key,3,0,5,start,deadline))
    previous=a43.PERIOD
    try:
        a43.PERIOD=PERIOD
        a43.expiry_after_lock(pending,deadline)
    finally:
        a43.PERIOD=previous
    denied(HEAD,pending,PERIOD)
    rpc(ADMIN,a43.season("close",3,4))
    end_short=a43.stamp("6 seconds")
    short=rpc(ADMIN,a43.season("open",4,5,start,end_short))
    key=short["season_id"]
    rpc(HEAD,a43.schedule(key,5,0,6,start,end_short))
    sql(f"select pg_sleep_until({q(end_short)}::timestamptz);")
    denied(HEAD,write(event,UNREGISTERED,key,5,1,0,1,16,reversal=1,reason="Synthetic reversal"),PERIOD)
    check("expiry never reverses receipt",rpc(HEAD,read(event,UNREGISTERED))["settlement_revision"]=="1")
    # Frozen evidence and A4.2 histories unchanged.
    current=a43.snapshot(runtime=True)
    check("all original evidence, publication and dispute histories unchanged",current==frozen)
    check("no duplicate active receipt",sql(f"select count(*)=8 from {P}a44_settlements;")=="t")
    for table in ("a44_settlement_grants","a44_settlements"):
        for expr in (f"delete from {P}{table};",f"update {P}{table} set request_id=request_id;",f"truncate {P}{table} cascade;"):
            try:
                sql(expr)
            except AssertionError as exc:
                check("immutable "+table,"Clearance history immutable" in str(exc))
            else:
                raise AssertionError("history mutation allowed")

if __name__=="__main__":
    mode=sys.argv[1] if len(sys.argv)==2 else ""
    if mode in ("upgrade-seed","upgrade-check"):
        upgrade(mode)
    elif mode=="runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
