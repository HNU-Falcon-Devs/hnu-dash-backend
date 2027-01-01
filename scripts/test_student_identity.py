#!/usr/bin/env python3
"""A1a populated upgrade and deterministic row-lock races on disposable CI DB."""
import os
import subprocess
import sys
import time

_disposable = os.getenv("HNU_DASH_DISPOSABLE_PROJECT", "").strip()
_github = (
    os.getenv("GITHUB_ACTIONS") == "true"
    and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted"
)
if os.getenv("HNU_DASH_ISOLATED_TEST_DB") != "1" or not (_github or _disposable):
    raise SystemExit("A1a tests require the isolated test database")
if _disposable:
    if _disposable == "hnu-dash-backend" or not all(c.isalnum() or c in "-_" for c in _disposable):
        raise SystemExit("Invalid HNU_DASH_DISPOSABLE_PROJECT")
    DB_CONTAINER = f"supabase_db_{_disposable}"
else:
    DB_CONTAINER = "supabase_db_hnu-dash-backend"

PSQL = ["docker", "exec", "-i", DB_CONTAINER, "psql",
        "-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-U", "postgres", "-d", "postgres"]
ADMIN = "a1a20000-0000-4000-8000-000000000001"
STUDENT = "a1a20000-0000-4000-8000-000000000002"
ORG = "a1a20000-0000-4000-8000-000000000003"
EVENT = "a1a20000-0000-4000-8000-000000000004"
SID = "000A1A0001"


def sql(query):
    result = subprocess.run(PSQL, input=query, text=True, capture_output=True, timeout=30)
    if result.returncode:
        raise AssertionError(result.stderr)
    return result.stdout.strip()


def session(query):
    proc = subprocess.Popen(PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    proc.stdin.write(query)
    proc.stdin.close()
    proc.stdin = None
    return proc


def wait_for(query, expected="t"):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if sql(query) == expected:
            return
        time.sleep(0.05)
    raise AssertionError("barrier was not observed")


mode = sys.argv[1] if len(sys.argv) > 1 else "races"
if mode == "upgrade-seed":
    sql(f"""
    begin;
    insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
    values ('{ADMIN}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1a-admin@hnu.edu.ph',now(),now(),now()),
           ('{STUDENT}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1a-student@hnu.edu.ph',now(),now(),now());
    insert into public.platform_admins(user_id) values ('{ADMIN}');
    insert into public.students(student_id,full_name,program_code,year_level)
      values ('{SID}','Historic Synthetic','BSIT',2);
    insert into public.profiles(user_id,student_id) values ('{STUDENT}','{SID}');
    insert into public.organizations(id,slug,name) values ('{ORG}','a1a-upgrade','A1a Upgrade');
    insert into public.organization_memberships(organization_id,user_id,role,granted_by)
      values ('{ORG}','{STUDENT}','staff','{ADMIN}');
    insert into public.events(id,organization_id,created_by,title,starts_at,ends_at)
      values ('{EVENT}','{ORG}','{ADMIN}','Historic Event','2040-01-01','2040-01-02');
    set local role authenticated;
    select set_config('request.jwt.claim.sub','{ADMIN}',true);
    insert into public.event_checkpoints(event_id,label,direction,opens_at,closes_at)
      values ('{EVENT}','Morning In','IN','2040-01-01 08:00+08','2040-01-01 09:00+08');
    reset role;
    insert into public.event_roster(event_id,student_id,student_name,program_code,year_level,frozen_at)
      values ('{EVENT}','{SID}','Historic Synthetic','BSIT',2,now());
    commit;
    """)
    print("A1A_PASS populated pre-migration rows seeded")
    sys.exit(0)
if mode == "upgrade-check":
    result = sql(f"""select s.student_id,s.institutional_email is null,
      p.student_id,m.role,e.title,r.student_name
      from public.students s join public.profiles p on p.student_id=s.student_id
      join public.organization_memberships m on m.user_id=p.user_id
      join public.events e on e.organization_id=m.organization_id
      join public.event_roster r on r.event_id=e.id and r.student_id=s.student_id
      where s.student_id='{SID}'""")
    assert result == f"{SID}|t|{SID}|staff|Historic Event|Historic Synthetic", result
    print("A1A_PASS populated upgrade preserved IDs, links, roles, event and roster")
    sys.exit(0)
if mode != "races":
    raise SystemExit("unknown mode")

sql(f"""
insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
values ('{STUDENT}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1a-race@hnu.edu.ph',now(),now(),now()),
       ('{ADMIN}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','a1a-admin@hnu.edu.ph',now(),now(),now());
insert into public.platform_admins(user_id) values ('{ADMIN}');
insert into public.students(student_id,full_name,program_code,year_level,institutional_email)
values ('{SID}','Race Student','BSIT',1,'a1a-race@hnu.edu.ph');
""")
holder = session(f"""begin;
set application_name='a1a-student-lock';
set local role authenticated;
select set_config('request.jwt.claim.sub','{ADMIN}',true);
select public.import_student_identities('[{{"student_id":"{SID}","full_name":"Race Imported","program_code":"BSIT","year_level":1,"institutional_email":"a1a-race@hnu.edu.ph"}}]');
select pg_sleep(3);
commit;
""")
wait_for("select exists(select 1 from pg_stat_activity where application_name='a1a-student-lock' and wait_event='PgSleep')")
denied = sql(f"""begin; set local role authenticated;
select set_config('request.jwt.claim.sub','{STUDENT}',true);
select public.onboard_student_identity()->>'status'; rollback;""").splitlines()[-1]
assert denied == "not_linked", denied
out, err = holder.communicate(timeout=10)
assert holder.returncode == 0, (out, err)
linked = sql(f"""begin; set local role authenticated;
select set_config('request.jwt.claim.sub','{STUDENT}',true);
select public.onboard_student_identity()->>'status'; commit;""").splitlines()[-1]
assert linked == "linked", linked
assert sql(f"select count(*) from public.profiles where user_id='{STUDENT}' and student_id='{SID}'") == "1"
print("A1A_PASS concurrent import denies bind safely; retry binds once")

holder = session(f"""begin;
set application_name='a1a-import-lock';
select student_id from public.students where student_id='{SID}' for update;
select pg_sleep(3);
commit;
""")
wait_for("select exists(select 1 from pg_stat_activity where application_name='a1a-import-lock' and wait_event='PgSleep')")
attempt = subprocess.run(PSQL, input=f"""begin; set local role authenticated;
select set_config('request.jwt.claim.sub','{ADMIN}',true);
select public.import_student_identities('[{{"student_id":"{SID}","full_name":"Race Edited","program_code":"BSIT","year_level":1,"institutional_email":"a1a-race@hnu.edu.ph"}}]'); commit;""",
                         text=True, capture_output=True, timeout=10)
assert attempt.returncode != 0 and "lock timeout" in attempt.stderr.lower(), attempt.stderr
out, err = holder.communicate(timeout=10)
assert holder.returncode == 0, (out, err)
assert sql(f"select full_name from public.students where student_id='{SID}'") == "Race Imported"
print("A1A_PASS competing import times out without partial edit")

# Two transactions claim the same normalized email for different IDs. The
# winner reaches PgSleep only after its import has written the uncommitted row.
claim_email = "a1a-competing@hnu.edu.ph"
winner_sid = "000A1A0002"
loser_sid = "000A1A0003"
winner = session(f"""begin;
set application_name='a1a-email-winner';
set local role authenticated;
select set_config('request.jwt.claim.sub','{ADMIN}',true);
select public.import_student_identities('[{{"student_id":"{winner_sid}","full_name":"Claim Winner","program_code":"BSIT","year_level":1,"institutional_email":"{claim_email}"}}]');
select pg_sleep(3);
commit;
""")
wait_for("select exists(select 1 from pg_stat_activity where application_name='a1a-email-winner' and wait_event='PgSleep')")
assert sql(f"select count(*) from public.students where student_id in ('{winner_sid}','{loser_sid}')") == "0"
loser_query = f"""begin; set local role authenticated;
select set_config('request.jwt.claim.sub','{ADMIN}',true);
select public.import_student_identities('[{{"student_id":"{loser_sid}","full_name":"Claim Loser","program_code":"BSIT","year_level":1,"institutional_email":"{claim_email.upper()}"}}]'); commit;"""
loser = subprocess.run(PSQL, input=loser_query, text=True,
                       capture_output=True, timeout=10)
assert loser.returncode != 0 and "lock timeout" in loser.stderr.lower(), loser.stderr
assert sql(f"select count(*) from public.students where student_id='{loser_sid}'") == "0"
out, err = winner.communicate(timeout=10)
assert winner.returncode == 0, (out, err)
assert sql(f"select student_id from public.students where institutional_email='{claim_email}'") == winner_sid
retry = subprocess.run(PSQL, input=loser_query, text=True,
                       capture_output=True, timeout=10)
assert retry.returncode != 0 and "duplicate key value" in retry.stderr.lower(), retry.stderr
assert sql(f"select count(*) from public.students where student_id='{loser_sid}'") == "0"
assert sql(f"select count(*) from public.students where institutional_email='{claim_email}'") == "1"
print("A1A_PASS competing normalized email claim blocks, times out, and retry hits uniqueness")


def competing_onboarding(user_id, student_id, email, existing_null):
    sql(f"""insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,created_at,updated_at)
    values ('{user_id}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','{email}',now(),now(),now());
    insert into public.students(student_id,full_name,program_code,year_level,institutional_email)
    values ('{student_id}','Concurrent Student','BSIT',1,'{email}');""")
    if existing_null:
        sql(f"""insert into public.profiles(user_id,student_id,linked_at)
        values ('{user_id}',null,'2030-01-02 03:04:05+00');""")
    label = "null-profile" if existing_null else "absent-profile"
    winner = session(f"""begin;
    set application_name='a1a-onboard-{label}';
    set local role authenticated;
    select set_config('request.jwt.claim.sub','{user_id}',true);
    select public.onboard_student_identity()->>'status';
    select pg_sleep(3);
    commit;
    """)
    wait_for(f"select exists(select 1 from pg_stat_activity where application_name='a1a-onboard-{label}' and wait_event='PgSleep')")
    assert sql(f"select count(*) from public.profiles where user_id='{user_id}' and student_id='{student_id}'") == "0"
    contender = sql(f"""begin; set local role authenticated;
    select set_config('request.jwt.claim.sub','{user_id}',true);
    select public.onboard_student_identity()->>'status'; rollback;""").splitlines()[-1]
    assert contender == "not_linked", contender
    out, err = winner.communicate(timeout=10)
    assert winner.returncode == 0 and "linked" in out.splitlines(), (out, err)
    retry = sql(f"""begin; set local role authenticated;
    select set_config('request.jwt.claim.sub','{user_id}',true);
    select public.onboard_student_identity()->>'status'; commit;""").splitlines()[-1]
    assert retry == "linked", retry
    assert sql(f"select count(*) from public.profiles where user_id='{user_id}' and student_id='{student_id}'") == "1"
    if existing_null:
        assert sql(f"select (linked_at='2030-01-02 03:04:05+00')::int from public.profiles where user_id='{user_id}'") == "1"
    print(f"A1A_PASS simultaneous {label} onboarding denies contender, retries, keeps one association")


competing_onboarding("a1a20000-0000-4000-8000-000000000005",
                     "000A1A0004", "a1a-concurrent-null@hnu.edu.ph", True)
competing_onboarding("a1a20000-0000-4000-8000-000000000006",
                     "000A1A0005", "a1a-concurrent-absent@hnu.edu.ph", False)
