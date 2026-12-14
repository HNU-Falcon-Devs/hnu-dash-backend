#!/usr/bin/env python3
"""Entry-B populated upgrade and contention tests; isolated GitHub CI only."""
import json
import os
from datetime import timedelta
from pathlib import Path
import sys

# Import the existing disposable DB guard and observed blocking barriers.
import test_offline_b1 as b1
import test_offline_b2 as b2

sql, rpc, race = b1.sql, b1.rpc, b1.race


def snapshot(entry=False):
    # Compare populated rows, not only schema presence or empty-table counts.
    relations = (
        "public.events", "public.event_checkpoints", "public.event_roster",
        "public.event_staff", "public.attendance_scans", "public.attendance_records",
        "public.offline_preparations", "public.offline_capture_claims",
        "public.offline_upload_seals", "public.offline_preparation_accounting",
        "public.offline_claim_reviews", "public.offline_reconciliation_confirmations",
        "offline_b1_private.closures", "offline_b1_private.effective_windows",
        "offline_b1_private.deadline_extensions", "offline_b1_private.preparations",
        "offline_b1_private.claims_v2", "offline_b1_private.accounting_v2",
        "offline_b1_private.seals_v2", "offline_b1_private.reviews_v2",
        "offline_b1_private.confirmations_v2", "offline_b1_private.finalizations_v2",
    )
    if entry:
        relations += ("offline_b1_private.entry_enabled_organizations", "offline_b1_private.event_creation_receipts")
    result = {
        table: json.loads(sql(f"select coalesce(jsonb_agg(to_jsonb(x) order by "
                              f"to_jsonb(x)::text collate \"C\"),'[]'::jsonb) from {table} x;"))
        for table in relations
    }
    b1.historical_record_fields(result['public.attendance_records'])
    return result;


def upgrade(mode):
    correction = mode.startswith("correction-")
    path = Path(os.environ["RUNNER_TEMP"]) / f"hnu-dash-entry-{mode.split('-')[0]}-snapshot.json"
    if mode.endswith("-seed"):
        b1.actors()
        for i in (101, 102, 103):
            b1.fixture(i, False)
        legacy_prep = rpc(b1.STAFF, b1.legacy_prepare())
        legacy_claim = rpc(b1.STAFF, b1.legacy_claim(legacy_prep))
        legacy_scan = rpc(b1.STAFF, b1.legacy_scan())
        assert legacy_scan["outcome"] == "accepted"
        sql(f"""
insert into public.attendance_scans(scan_id,event_id,checkpoint_id,student_id,submitted_by,received_at,outcome)
select '{b1.R(104)}','{b1.E(103)}','{b1.C(103)}','{b1.STUDENT}','{b1.STAFF}',opens_at,'accepted'
from public.event_checkpoints where id='{b1.C(103)}';
""")
        rpc(b1.HEAD, f"public.close_event('{b1.E(103)}')")
        legacy_finalize = f"public.finalize_event('{b1.E(103)}')"
        legacy_final = rpc(b1.HEAD, legacy_finalize)
        b1.fixture(1, True)
        draft_preparation = rpc(b1.STAFF, b1.prepare(1, 1))
        assert draft_preparation["prepared_event_state"] == "DRAFT"
        b2.actors()
        b2.fixture(1)
        b2.fixture(2)
        pending_upload = b2.upload(1, 1)
        pending_receipt = rpc(b2.STAFF, pending_upload)
        exceptional_upload = b2.upload(2, 2, exceptional=True)
        exceptional_receipt = rpc(b2.STAFF, exceptional_upload)
        completed = rpc(b2.STAFF, b2.complete(2, 1))
        sealed = rpc(b2.HEAD, b2.seal(2))
        at = (b2.ANCHORS[2] + timedelta(seconds=20)).isoformat()
        review = (f"public.review_offline_capture_v2('{b2.E(2)}','{b2.R(2)}','approve',"
                  f"'synthetic review','synthetic_event_record','synthetic:entry-upgrade','{at}')")
        reviewed = rpc(b2.HEAD, review)
        confirmed = rpc(b2.HEAD, b2.confirm(2))
        finalized = rpc(b2.HEAD, b2.finalize(2))
        assert finalized["winner_count"] == 1 and finalized["record_count"] == 1
        assert pending_receipt["status"] == exceptional_receipt["status"] == "submitted"
        replays = [
            (b1.STAFF, b1.legacy_prepare(), legacy_prep),
            (b1.STAFF, b1.legacy_claim(legacy_prep), legacy_claim),
            (b1.STAFF, b1.legacy_scan(), legacy_scan),
            (b1.HEAD, legacy_finalize, legacy_final),
            (b1.STAFF, b1.prepare(1, 1), draft_preparation),
            (b2.STAFF, pending_upload, pending_receipt),
            (b2.STAFF, exceptional_upload, exceptional_receipt),
            (b2.STAFF, b2.complete(2, 1), completed),
            (b2.HEAD, b2.seal(2), sealed),
            (b2.HEAD, review, reviewed),
            (b2.HEAD, b2.confirm(2), confirmed),
            (b2.HEAD, b2.finalize(2), finalized),
        ]
        if correction:
            actors()
            receipt = rpc(HEAD, create(91))
            event = receipt["event_id"]
            rpc(HEAD, checkpoint(event, 91))
            rpc(HEAD, freeze(event))
            replays.append((HEAD, create(91), receipt))
        before = snapshot(correction)
        assert before["offline_b1_private.claims_v2"] and before["offline_b1_private.finalizations_v2"]
        assert before["public.offline_capture_claims"] and before["public.attendance_records"]
        path.write_text(json.dumps({"snapshot": before, "replays": replays}))
        print("Entry populated v1/B1/B2 snapshot seeded", flush=True)
    else:
        before = json.loads(path.read_text())
        assert snapshot(correction) == before["snapshot"], "Entry upgrade mutated existing rows"
        if not correction:
            for table in ("entry_enabled_organizations", "event_creation_receipts"):
                assert sql(f"select count(*) from offline_b1_private.{table};") == "0"
        else:
            assert before["snapshot"]["offline_b1_private.event_creation_receipts"]
            assert before["snapshot"]["offline_b1_private.entry_enabled_organizations"]
        for actor, expression, original in before["replays"]:
            b1.same_receipt(original, rpc(actor, expression))
        assert snapshot(correction) == before["snapshot"], "Entry upgrade replay mutated historical rows"
        assert rpc(b2.HEAD, f"public.list_managed_events_v2('{b2.ORG}')")["total"] == 0
        assert rpc(b2.STAFF, "public.list_assigned_events_v2()")["total"] == 0
        path.unlink()
        print(f"{mode}: populated rows and {len(before['replays'])} exact replays PASS", flush=True)


def ident(kind, number):
    return f"e18{kind:01x}0000-0000-4000-8000-{number:012d}"


ADMIN, HEAD, STAFF = (ident(2, i) for i in (1, 2, 3))
ORG = ident(1, 1)
REQ = lambda i: ident(4, i)
CP = lambda i: ident(5, i)
START, END = "2090-01-01T09:00:00Z", "2090-01-01T14:00:00Z"
OPENS, CLOSES = "2090-01-01T10:00:00Z", "2090-01-01T11:00:00Z"


def actors():
    sql(f"""
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at) values
 ('{ADMIN}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-ci-admin@hnu.edu.ph',now(),now(),now()),
 ('{HEAD}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-ci-head@hnu.edu.ph',now(),now(),now()),
 ('{STAFF}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','entry-ci-staff@hnu.edu.ph',now(),now(),now());
insert into public.platform_admins(user_id) values ('{ADMIN}');
insert into public.organizations(id,slug,name) values ('{ORG}','entry-ci-org','Entry CI synthetic');
insert into public.organization_memberships(organization_id,user_id,role,granted_by) values
 ('{ORG}','{HEAD}','leader','{ADMIN}'),('{ORG}','{STAFF}','staff','{ADMIN}');
insert into public.students(student_id,full_name,program_code,year_level)
values ('ENTRY-CI-SYNTHETIC','Entry CI synthetic student','BSIT',6);
insert into offline_b1_private.entry_enabled_organizations(organization_id) values ('{ORG}');
""")


def create(i, title=None):
    return (f"public.create_event_v2('{ORG}','{REQ(i)}','{title or f'Entry race {i}'}',"
            f"'{START}','{END}',array[6]::smallint[])")


def seed_v1(i):
    """Seed a synthetic historical v1 event/receipt; the public create path is retired."""
    event = ident(3, i)
    title = f"Entry race {i}"
    sql(f"""
set timezone='UTC';
with e as (
  insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,target_year_levels,
    policy_version,state,created_at)
  values ('{event}','{ORG}','{HEAD}','{title}','{START}','{END}',array[6]::smallint[],2,'DRAFT',clock_timestamp())
  returning id,created_at
)
insert into offline_b1_private.event_creation_receipts
  (event_id,creator_id,organization_id,request_id,original_payload,created_at)
select id,'{HEAD}','{ORG}','{REQ(i)}',
  jsonb_build_object('title','{title}','starts_at','{START}'::timestamptz,'ends_at','{END}'::timestamptz,
    'target_year_levels',array[6]::smallint[]),created_at
from e;
""")
    return event


def checkpoint(event, i):
    return (f"public.save_event_checkpoint_v2('{event}','{CP(i)}','create','Checkpoint {i}',"
            f"'IN','{OPENS}','{CLOSES}',{i})")


def freeze(event):
    return f"public.freeze_event_roster_v2('{event}')"


def assign(event):
    return f"public.assign_event_staff_v2('{event}','{STAFF}')"


def prepare(event, assignment, i):
    return f"public.prepare_offline_capture_v2('{event}','{assignment}','{REQ(1000+i)}')"


def opening(event, acknowledge=False):
    return f"public.open_event_v2('{event}',{str(acknowledge).lower()})"


def revoke(assignment):
    return f"jsonb_build_object('assignment_id',public.revoke_event_staff('{assignment}'))"


def draft(i, frozen=True, assigned=False, prepared=False):
    event = seed_v1(i)
    rpc(HEAD, checkpoint(event, i))
    if frozen:
        rpc(HEAD, freeze(event))
    a = rpc(HEAD, assign(event))["assignment_id"] if assigned else None
    if prepared:
        rpc(STAFF, prepare(event, a, i))
    return event, a


def races():
    actors()
    seed_v1(1)
    seed_v1(2)
    first, second = race("entry-create-receipt-replay", HEAD, create(1), HEAD, create(1))
    assert first == second and first["replayed"] and second["replayed"], (first, second)
    race("entry-create-conflict", HEAD, create(2), HEAD, create(2, "Conflicting payload"),
         "Creation request identifier conflicts")
    assert sql(f"select count(*) from public.events where organization_id='{ORG}';") == "2"
    assert sql(f"select count(*) from offline_b1_private.event_creation_receipts where organization_id='{ORG}';") == "2"

    retired = b1.session("entry-create-retired", HEAD, create(99))
    b1.result(retired, "Policy-2 obligation-version-1 creation is retired")
    assert sql(f"select count(*) from public.events where organization_id='{ORG}';") == "2"
    assert sql(f"select count(*) from offline_b1_private.event_creation_receipts where organization_id='{ORG}';") == "2"

    sql(f"delete from offline_b1_private.entry_enabled_organizations where organization_id='{ORG}';")
    replay_after_disable = rpc(HEAD, create(1))
    assert replay_after_disable == first and replay_after_disable["replayed"]

    event = seed_v1(3)
    _, frozen = race("entry-checkpoint-freeze", HEAD, checkpoint(event, 3), HEAD, freeze(event))
    assert frozen["roster_count"] > 0
    event, _ = draft(4, frozen=False)
    original, _ = race("entry-freeze-checkpoint", HEAD, freeze(event), HEAD, checkpoint(event, 40),
                       "Entry requires an unfrozen DRAFT")
    assert rpc(HEAD, f"public.get_managed_event_v2('{event}')")["roster_frozen_at"] == original["roster_frozen_at"]

    event, _ = draft(5)
    a, _ = race("entry-assign-open-warning", HEAD, assign(event), HEAD, opening(event),
                "Opening without prepared Staff requires acknowledgement")
    p, opened = race("entry-prepare-open", STAFF, prepare(event, a["assignment_id"], 5),
                     HEAD, opening(event))
    assert p["prepared_event_state"] == "DRAFT" and opened["prepared_assignment_count"] == 1
    event, a = draft(6, assigned=True, prepared=True)
    race("entry-revoke-open", HEAD, revoke(a), HEAD, opening(event),
         "Opening without prepared Staff requires acknowledgement")
    opened = rpc(HEAD, opening(event, True))
    assert opened["active_assignment_count"] == opened["prepared_assignment_count"] == 0

    event, a = draft(7, assigned=True, prepared=True)
    opened, _ = race("entry-open-revoke", HEAD, opening(event), HEAD, revoke(a))
    assert opened["prepared_assignment_count"] == 1
    assert rpc(HEAD, f"public.get_managed_event_v2('{event}')")["prepared_assignment_count"] == 0

    event, _ = draft(8, assigned=True, prepared=True)
    revision = sql(f"select revision from public.organization_memberships where organization_id='{ORG}' and user_id='{STAFF}';")
    deactivate = f"public.update_org_member('{ORG}','{STAFF}','staff',false,{revision})"
    p = b1.session("entry-open-membership-first", HEAD, opening(event), True)
    try:
        b1.barrier("entry-open-membership-first", False)
        assert rpc(ADMIN, deactivate)["status"] == "busy"
        assert b1.result(p)["prepared_assignment_count"] == 1
    finally:
        if p.poll() is None:
            p.terminate()
            p.communicate(timeout=15)

    event, _ = draft(9, assigned=True, prepared=True)
    changed, _ = race("entry-membership-open", ADMIN, deactivate, HEAD, opening(event),
                      "Opening without prepared Staff requires acknowledgement")
    assert changed["status"] == "updated"
    assert rpc(HEAD, opening(event, True))["prepared_assignment_count"] == 0

    event, _ = draft(10, frozen=False)
    revision = sql(f"select revision from public.organization_memberships where organization_id='{ORG}' and user_id='{HEAD}';")
    deactivate_head = f"public.update_org_member('{ORG}','{HEAD}','leader',false,{revision})"
    changed, _ = race("entry-manager-revocation", ADMIN, deactivate_head, HEAD, freeze(event),
                      "Entry not permitted")
    assert changed["status"] == "updated"
    assert rpc(ADMIN, f"public.get_managed_event_v2('{event}')")["roster_frozen_at"] is None
    print("Entry receipt replay, retired v1 creation, checkpoint/freeze, preparation/open, assignment revocation and live role races PASS", flush=True)


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) == 2 else ""
    if mode in ("upgrade-seed", "upgrade-check", "correction-seed", "correction-check"):
        upgrade(mode)
    elif mode == "races":
        races()
    else:
        raise SystemExit("Expected upgrade-seed, upgrade-check, correction-seed, correction-check or races")
