#!/usr/bin/env python3
"""A1b R1 evidence: isolated populated upgrade and policy-2 revocation races."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

import test_offline_b1 as b1
import test_offline_b2 as b2
import test_offline_entry as entry

sql, rpc = b1.sql, b1.rpc
STALE = "a1b90000-0000-4000-8000-000000000001"
STALE_ASSIGNMENT = "a1b90000-0000-4000-8000-000000000002"


def check(label, condition):
    assert condition, label
    print("A1B_R1_PASS " + label, flush=True)


def membership_rows():
    return json.loads(sql("select coalesce(jsonb_agg(to_jsonb(m) order by organization_id,user_id),"
                          "'[]'::jsonb) from public.organization_memberships m;"))


def evidence_rows():
    rows = entry.snapshot(True)
    rows.pop("public.event_staff")
    return rows


def denied(actor, expression, message, label):
    result = subprocess.run(b1.PSQL, input=b1.as_actor(actor, f"select {expression};"),
                            text=True, capture_output=True, timeout=15)
    check(label + " denied", result.returncode != 0 and message in result.stderr)


def upgrade(mode):
    path = Path(os.environ["RUNNER_TEMP"]) / "dash-a1b-r1-upgrade.json"
    entry_path = Path(os.environ["RUNNER_TEMP"]) / "hnu-dash-entry-correction-snapshot.json"
    if mode == "upgrade-seed":
        entry.upgrade("correction-seed")
        sql(f"""
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
values ('{STALE}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',
  'a1b-r1-stale@hnu.edu.ph',now(),now(),now());
insert into public.organization_memberships(organization_id,user_id,role,active,revision,granted_by)
values ('{entry.ORG}','{STALE}','staff',false,7,'{entry.ADMIN}');
insert into public.event_staff(id,event_id,staff_user_id,assigned_by)
values ('{STALE_ASSIGNMENT}',
 (select event_id from offline_b1_private.event_creation_receipts where organization_id='{entry.ORG}' limit 1),
 '{STALE}','{entry.ADMIN}');
""")
        check("populated pre-A1b evidence and finalized history",
              bool(entry.snapshot(True)["public.offline_capture_claims"])
              and bool(entry.snapshot(True)["offline_b1_private.claims_v2"])
              and bool(entry.snapshot(True)["offline_b1_private.finalizations_v2"])
              and bool(entry.snapshot(True)["public.attendance_records"]))
        path.write_text(json.dumps({"rows": entry.snapshot(True), "memberships": membership_rows()}))
        print("A1B_R1_UPGRADE_SEEDED", flush=True)
    else:
        before = json.loads(path.read_text())
        check("populated A1b migration preserves all event/evidence/finalized rows",
              entry.snapshot(True) == before["rows"])
        check("populated A1b migration preserves memberships and revisions",
              membership_rows() == before["memberships"])
        check("stale period remains unrevoked at migration boundary",
              sql(f"select count(*) from public.event_staff where id='{STALE_ASSIGNMENT}' "
                  "and revoked_at is null;") == "1")
        receipts = json.loads(entry_path.read_text())["replays"]
        for actor, expression, original in receipts:
            b1.same_receipt(original, rpc(actor, expression))
        check("populated A1b migration preserves existing replay receipts", bool(receipts))
        changed = rpc(entry.ADMIN, f"public.update_org_member('{entry.ORG}','{STALE}','staff',true,7)")
        check("stale period closes before Staff restoration",
              changed["status"] == "updated" and changed["membership"]["revision"] == "8"
              and sql(f"select count(*) from public.event_staff where id='{STALE_ASSIGNMENT}' "
                      f"and revoked_at is not null and revoked_by='{entry.ADMIN}' "
                      f"and assigned_by='{entry.ADMIN}';") == "1")
        check("restoration preserves all historical evidence and finalization",
              evidence_rows() == {k: v for k, v in before["rows"].items()
                                  if k != "public.event_staff"})
        path.unlink()
        entry_path.unlink()
        print("A1B_R1_UPGRADE_PASS", flush=True)


def hold_assignment(assignment):
    label = "a1b-r1-held-assignment"
    statement = (f"begin; set application_name='{label}';"
                 f"select jsonb_build_object('id',id) from public.event_staff "
                 f"where id='{assignment}' for update; select pg_sleep(9); commit;")
    p = subprocess.Popen(b1.PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, text=True)
    p.stdin.write(statement)
    p.stdin.close()
    p.stdin = None
    b1.barrier(label, False)
    return p


def runtime():
    b2.actors()
    sql(f"""
insert into offline_b1_private.entry_enabled_organizations(organization_id) values('{b2.ORG}');
insert into offline_b1_private.a2_population(organization_id,program_code,year_level) values('{b2.ORG}','BSIT',1);
insert into public.students(student_id,full_name,program_code,year_level,active,institutional_email)
select 'A1B-R1-STAFF','A1b Staff Student','BSIT',1,true,u.email from auth.users u where u.id='{b2.STAFF}'
on conflict (student_id) do nothing;
insert into public.profiles(user_id,student_id) values('{b2.STAFF}','A1B-R1-STAFF')
on conflict (user_id) do nothing;
""")
    b2.fixture(11)
    sql(f"""
select set_config('request.jwt.claim.sub','{b2.ADMIN}',false);
insert into offline_b1_private.event_creation_receipts
 (event_id,creator_id,organization_id,request_id,original_payload,created_at)
values ('{b2.E(11)}','{b2.ADMIN}','{b2.ORG}','{b2.REQ(511)}','{{}}',clock_timestamp());
insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,policy_version)
values ('{b2.E(12)}','{b2.ORG}','{b2.ADMIN}','A1b fresh-period fixture',
 '2090-01-01T09:00:00Z','2090-01-01T14:00:00Z',2);
insert into offline_b1_private.event_creation_receipts
 (event_id,creator_id,organization_id,request_id,original_payload,created_at)
values ('{b2.E(12)}','{b2.ADMIN}','{b2.ORG}','{b2.REQ(512)}','{{}}',clock_timestamp());
insert into public.event_checkpoints(id,event_id,label,direction,opens_at,closes_at)
values ('{b2.C(12)}','{b2.E(12)}','R1 synthetic checkpoint','IN',
 '2090-01-01T10:00:00Z','2090-01-01T11:00:00Z');
insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
values ('{b2.E(12)}','{b2.STUDENT}','B2 CI synthetic student','BSIT',1,clock_timestamp());
update public.events set roster_frozen_at=clock_timestamp() where id='{b2.E(12)}';
""")
    old_draft = rpc(b2.HEAD, f"public.assign_event_staff_v2('{b2.E(12)}','{b2.STAFF}')")["assignment_id"]
    check("registered policy-2 original status available",
          rpc(b2.STAFF, f"public.get_assigned_event_v2('{b2.E(11)}','{b2.A(11)}')")
          ["assignment_id"] == b2.A(11))
    check("original preparation replay available before Staff loss",
          rpc(b2.STAFF, f"public.prepare_offline_capture_v2('{b2.E(11)}','{b2.A(11)}',"
                        f"'{b2.REQ(111)}')")["preparation_id"] == b2.P(11))
    claim = rpc(b2.STAFF, b2.upload(11, 11))
    check("original policy-2 claim admitted", claim["status"] == "submitted")
    b2.fixture(13)
    rpc(b2.STAFF, b2.upload(13, 13))
    rpc(b2.STAFF, b2.complete(13, 1))
    before = evidence_rows()
    update = f"public.update_head_staff('{b2.ORG}','{b2.STAFF}',false,1)"
    holder = hold_assignment(b2.A(11))
    try:
        started = time.monotonic()
        busy = rpc(b2.HEAD, update)
        check("held assignment causes bounded busy", busy["status"] == "busy"
              and time.monotonic() - started < 2)
        check("busy leaves membership, revision, assignments and audit unchanged",
              sql(f"select active and revision=1 from public.organization_memberships "
                  f"where organization_id='{b2.ORG}' and user_id='{b2.STAFF}';") == "t"
              and sql(f"select count(*) from public.event_staff where staff_user_id='{b2.STAFF}' "
                      "and revoked_at is not null;") == "0"
              and sql(f"select count(*) from membership_private.operation_audit "
                      f"where actor_uid='{b2.HEAD}' and operation='head_update' "
                      "and outcome='updated';") == "0")
        b1.result(holder)
    finally:
        if holder.poll() is None:
            holder.terminate()
            holder.communicate(timeout=15)
    changed = rpc(b2.HEAD, update)
    check("retry atomically revokes both policy-2 periods",
          changed["status"] == "updated" and changed["membership"]["revision"] == "2"
          and sql(f"select count(*) from public.event_staff where staff_user_id='{b2.STAFF}' "
                  f"and revoked_at is not null and revoked_by='{b2.HEAD}';") == "3")
    check("original evidence, attribution and accounting retained after Staff loss",
          evidence_rows() == before and
          sql(f"select count(*) from public.event_staff where id='{b2.A(11)}' "
              f"and assigned_by='{b2.ADMIN}' and revoked_by='{b2.HEAD}';") == "1")
    old_calls = (
        (f"public.get_assigned_event_v2('{b2.E(11)}','{b2.A(11)}')", "Entry not permitted", "old assignment status"),
        (f"public.prepare_offline_capture_v2('{b2.E(11)}','{b2.A(11)}','{b2.REQ(111)}')", "Offline evidence not permitted", "old preparation replay"),
        (b2.upload(11, 14), "Offline evidence not permitted", "old preparation new upload"),
        (b2.upload(11, 11), "Offline evidence not permitted", "old admitted claim replay"),
        (b2.complete(11, 1), "Offline evidence not permitted", "old preparation accounting"),
    )
    for state in ("lost", "restored"):
        if state == "restored":
            restored = rpc(b2.HEAD, f"public.update_head_staff('{b2.ORG}','{b2.STAFF}',true,2)")
            check("Staff restoration increments revision", restored["status"] == "updated"
                  and restored["membership"]["revision"] == "3")
        for expression, message, label in old_calls:
            denied(b2.STAFF, expression, message, label + " after " + state)
        check("old evidence and accounting unchanged after " + state, evidence_rows() == before)
    fresh = rpc(b2.HEAD, f"public.assign_event_staff_v2('{b2.E(12)}','{b2.STAFF}')")
    check("fresh permitted DRAFT assignment creates a new period",
          fresh["assignment_id"] != old_draft
          and sql(f"select count(*) from public.event_staff where id='{old_draft}' "
                  "and revoked_at is not null;") == "1"
          and sql(f"select count(*) from public.event_staff where id='{fresh['assignment_id']}' "
                  "and revoked_at is null;") == "1")
    check("closed event remained closed and prior claim retained",
          sql(f"select state from public.events where id='{b2.E(11)}';") == "SYNCING"
          and evidence_rows() == before)
    print("A1B_R1_RUNTIME_PASS", flush=True)


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) == 2 else ""
    if mode in ("upgrade-seed", "upgrade-check"):
        upgrade(mode)
    elif mode == "runtime":
        runtime()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check or runtime")
