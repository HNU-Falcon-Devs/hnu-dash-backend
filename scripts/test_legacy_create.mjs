// S07 compatibility regression: real PostgREST + cold psql on disposable CI.
import {execFileSync, spawnSync} from 'node:child_process';
import {randomBytes, randomUUID} from 'node:crypto';
import assert from 'node:assert/strict';

assert(process.env.HNU_DASH_ISOLATED_TEST_DB==='1' &&
  process.env.GITHUB_ACTIONS==='true' &&
  process.env.RUNNER_ENVIRONMENT==='github-hosted', 'disposable GitHub-hosted CI only');
const args=['exec','-i','supabase_db_hnu-dash-backend','psql','-X','-qAt','-v','ON_ERROR_STOP=1','-v','VERBOSITY=verbose','-U','postgres','-d','postgres'];
const sqlRun=(query,vars={})=>spawnSync('docker',[...args,...Object.entries(vars).flatMap(([k,v])=>['-v',k+'='+v])],{input:query,encoding:'utf8',timeout:30000});
const db=(query,vars)=>{const r=sqlRun(query,vars);assert.equal(r.status,0,'isolated fixture SQL failed');return r.stdout.trim();};
const cfg=JSON.parse(execFileSync('./node_modules/.bin/supabase',['status','-o','json'],{encoding:'utf8',stdio:['ignore','pipe','pipe'],timeout:15000}));
const url=cfg.API_URL, anon=cfg.ANON_KEY||cfg.PUBLISHABLE_KEY, service=cfg.SERVICE_ROLE_KEY||cfg.SECRET_KEY;
assert(/^http:\/\/(localhost|127\.0\.0\.1):54321\/?$/.test(url)&&anon&&service&&anon!==service,'loopback-only synthetic Auth');
async function req(path,token,key,body,prefer='return=representation',method='POST'){
  const res=await fetch(url.replace(/\/$/,'')+path,{method,headers:{apikey:key,Authorization:'Bearer '+token,'Content-Type':'application/json',Prefer:prefer},body:body===undefined?undefined:JSON.stringify(body),signal:AbortSignal.timeout(15000)});
  const raw=await res.text();return {status:res.status,ok:res.ok,data:raw?JSON.parse(raw):null};
}
async function actor(label){
  const email='s07-'+label+'-'+randomBytes(6).toString('hex')+'@hnu.edu.ph',password=randomBytes(24).toString('hex')+'Aa1!';
  const c=await req('/auth/v1/admin/users',service,service,{email,password,email_confirm:true});
  assert(c.ok&&c.data.id,'synthetic Auth fixture');
  const a=await req('/auth/v1/token?grant_type=password',anon,anon,{email,password});
  assert(a.ok&&a.data.user?.id===c.data.id&&a.data.access_token,'actual Auth-issued session');
  return {id:c.data.id,token:a.data.access_token};
}
const admin=await actor('admin'),head=await actor('head'),staff=await actor('staff'),foreign=await actor('foreign'),unverified=await actor('unverified');
const org=randomUUID(),other=randomUUID(),student='S07-'+randomBytes(6).toString('hex');
db("insert into public.platform_admins(user_id) values(:'admin'); insert into public.organizations(id,slug,name) values(:'org',:'slug','S07 synthetic'),(:'other',:'other_slug','S07 foreign'); insert into public.organization_memberships(organization_id,user_id,role,granted_by) values(:'org',:'head','leader',:'admin'),(:'org',:'staff','staff',:'admin'),(:'other',:'foreign','leader',:'admin'),(:'org',:'unverified','leader',:'admin'); update auth.users set email_confirmed_at=null where id=:'unverified'; insert into public.students(student_id,full_name,program_code,year_level) values(:'student','S07 synthetic student','BSIT',6); insert into offline_b1_private.entry_enabled_organizations(organization_id) values(:'org');",{admin:admin.id,head:head.id,staff:staff.id,foreign:foreign.id,unverified:unverified.id,org,other,slug:'s07-'+org,other_slug:'s07-'+other,student});
const vars={org};
const body={organization_id:org,title:'S07 cold legacy',starts_at:'2090-01-01T09:00:00Z',ends_at:'2090-01-01T14:00:00Z',target_year_levels:[6]};
const count=()=>Number(db("select count(*) from public.events where organization_id=:'org';",vars));
const insert="insert into public.events(organization_id,title,starts_at,ends_at) values(:'org','S07 SQL cold','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z') returning policy_version;";
const coldActor="set local role authenticated; select set_config('request.jwt.claim.sub',:'actor',true); select current_user||':'||pg_backend_pid()||':'||public.hnu_verified_user()::text||':'||public.can_manage_org(:'org')::text;";
const pids=[];
for(const [label,who] of [['head',head],['admin',admin]]){
  const cold=sqlRun('begin; '+coldActor+insert+' rollback;',{actor:who.id,org});
  assert.equal(cold.status,0,cold.stderr);
  const proof=cold.stdout.match(/authenticated:(\d+):true:true/);
  assert(proof&&/^1$/m.test(cold.stdout),'cold authorized v1 default');
  pids.push(proof[1]);assert.equal(count(),0,'cold rollback');
  console.log('S07 cold SQL PASS',label,'role=authenticated pid='+proof[1],'policy=1 rollback');
}
assert.notEqual(pids[0],pids[1],'independent connections');
const acl=db("select not p.prosecdef and p.proconfig @> array['search_path=\"\"'] and not has_schema_privilege('authenticated','offline_b1_private','USAGE') and not has_schema_privilege('anon','offline_b1_private','USAGE') and not has_schema_privilege('service_role','offline_b1_private','USAGE') and not has_column_privilege('authenticated','public.events','policy_version','INSERT') and not has_column_privilege('authenticated','public.events','policy_version','UPDATE') from pg_proc p where p.oid='offline_b1_private.guard_event()'::regprocedure;");
assert.equal(acl,'t','invoker, empty search path, private ACL and policy column fences');
const priv=sqlRun('begin; '+coldActor+' select * from offline_b1_private.finalizations_v2; rollback;',{actor:head.id,org});
assert.notEqual(priv.status,0);assert.match(priv.stderr,/42501:.*permission denied for schema offline_b1_private/);
console.log('S07 private ACL and guard metadata PASS');
let event;
for(const [label,who] of [['head',head],['admin',admin]]){
  for(const prefer of ['return=representation','return=minimal']){
    const title='S07 '+label+' '+prefer;
    const before=count(),res=await req('/rest/v1/events',who.token,anon,{...body,title},prefer);
    assert.equal(res.status,201,'ordinary PostgREST create '+label+' '+prefer+' '+res.data?.code);
    const rows=JSON.parse(db("select coalesce(jsonb_agg(to_jsonb(e)),'[]') from public.events e where organization_id=:'org' and title=:'title';",{org,title}));
    assert.equal(rows.length,1);const row=rows[0];
    assert.equal(row.policy_version,1);assert.equal(row.state,'DRAFT');assert.equal(row.created_by,who.id);
    assert.equal(row.sync_deadline,null);assert.equal(row.roster_frozen_at,null);assert.equal(count(),before+1);
    if(prefer==='return=representation'){assert.equal(res.data.length,1);assert.equal(res.data[0].id,row.id);}
    else assert.equal(res.data,null);
    if(!event)event=row.id;
    console.log('S07 actual PostgREST PASS',label,prefer,'HTTP',res.status,'one v1 DRAFT');
  }
}
const rpc=(who,name,p)=>req('/rest/v1/rpc/'+name,who.token,anon,p);
const good=async(who,name,p)=>{const res=await rpc(who,name,p);assert(res.ok,name+' '+res.status+' '+res.data?.code);return res.data;};
const updateArgs={eid:event,new_title:'S07 updated',new_starts_at:'2000-01-01T09:00:00Z',new_ends_at:'2000-01-01T14:00:00Z',new_target_year_levels:[6]};
const coldUpdate=sqlRun("begin; "+coldActor+" select public.update_draft_event(:'event','S07 cold update','2000-01-01T09:00:00Z','2000-01-01T14:00:00Z',array[6]::smallint[]); rollback;",{actor:head.id,org,event});
assert.equal(coldUpdate.status,0,coldUpdate.stderr);
await good(head,'update_draft_event',updateArgs);
assert.equal(db("select title from public.events where id=:'event';",{event}),'S07 updated');
const checkpoint=await req('/rest/v1/event_checkpoints',head.token,anon,{event_id:event,label:'S07 IN',direction:'IN',opens_at:'2000-01-01T10:00:00Z',closes_at:'2000-01-01T11:00:00Z'});
assert(checkpoint.ok,'legacy checkpoint create');
await good(head,'freeze_event_roster',{eid:event});
await good(head,'assign_event_staff',{eid:event,staff_uid:staff.id});
await good(head,'open_event',{eid:event});
await good(head,'close_event',{eid:event});
const final=await good(head,'finalize_event',{eid:event}),replay=await good(head,'finalize_event',{eid:event});
assert.equal(final.event_state,'FINALIZED');assert(final.record_count>=1);assert.equal(final.replayed,false);assert.equal(replay.replayed,true);
assert.deepEqual({...replay,replayed:false},final);
assert.equal(db("select policy_version||':'||state from public.events where id=:'event';",{event}),'1:FINALIZED');
assert.equal(db("select count(*) from public.attendance_records where event_id=:'event' and student_id=:'student' and status='ABSENT';",{event,student}),'1');
console.log('S07 legacy cold update, checkpoint, roster, assignment, open, close, finalization and replay PASS');
const denied=async(label,promise)=>{const x=await promise;assert(!x.ok&&x.data?.code==='42501'&&[401,403].includes(x.status),label+' '+x.status+' '+x.data?.code);console.log('S07 deny PASS',label,x.status,x.data.code);};
const createArgs={p_organization_id:org,p_request_id:randomUUID(),p_title:'S07 v2 registered',p_starts_at:body.starts_at,p_ends_at:body.ends_at,p_target_year_levels:[6]};
const v1EventId=randomUUID();
db(`set timezone='UTC';
with e as (
  insert into public.events(id,organization_id,created_by,title,starts_at,ends_at,target_year_levels,policy_version,state,created_at)
  values (:'event',:'org',:'creator',:'title',:'starts_at'::timestamptz,:'ends_at'::timestamptz,array[6]::smallint[],2,'DRAFT',clock_timestamp())
  returning id,created_at
)
insert into offline_b1_private.event_creation_receipts(event_id,creator_id,organization_id,request_id,original_payload,created_at)
select id,:'creator',:'org',:'request_id',
  jsonb_build_object('title',:'title','starts_at',:'starts_at'::timestamptz,'ends_at',:'ends_at'::timestamptz,
    'target_year_levels',array[6]::smallint[]),created_at
from e;`,{event:v1EventId,org,creator:head.id,title:createArgs.p_title,starts_at:createArgs.p_starts_at,ends_at:createArgs.p_ends_at,request_id:createArgs.p_request_id});
const v1=await good(head,'create_event_v2',createArgs),v1Replay=await good(head,'create_event_v2',createArgs);
assert.equal(v1.policy_version,2);assert.equal(v1.state,'DRAFT');assert.equal(v1.replayed,true);assert.equal(v1Replay.replayed,true);
assert.deepEqual(v1Replay,v1);
assert.equal(db("select count(*) from offline_b1_private.event_creation_receipts where event_id=:'event';",{event:v1EventId}),'1');
const snapshot=()=>db("select jsonb_build_object('events',(select jsonb_agg(to_jsonb(e) order by id) from public.events e where organization_id in (:'org',:'other')),'receipts',(select jsonb_agg(to_jsonb(r) order by event_id) from offline_b1_private.event_creation_receipts r where organization_id=:'org'));",{org,other});
const before=snapshot();
const retired=async(label,who)=>{const x=await rpc(who,'create_event_v2',{...createArgs,p_request_id:randomUUID()});assert(!x.ok&&x.status===400&&x.data?.code==='55000',label+' unreceipted v1 creation '+x.status+' '+x.data?.code);console.log('S07 retire PASS',label,x.status,x.data.code);};
await retired('head',head);
await retired('admin',admin);
assert.equal(snapshot(),before,'unreceipted v1 denials leave events and receipts unchanged');

for(const [label,token] of [['foreign',foreign.token],['staff',staff.token],['unverified',unverified.token],['anon',anon]]){
  await denied(label+' v1 creation',req('/rest/v1/events',token,anon,body));
}
for(const [label,who] of [['head',head],['admin',admin]]){
  await denied(label+' direct v2 insert with gate enabled',req('/rest/v1/events',who.token,anon,{...body,policy_version:2}));
  await denied(label+' direct v2 update',req('/rest/v1/events?id=eq.'+v1.event_id,who.token,anon,{title:'denied'},'return=representation','PATCH'));
  await denied(label+' direct v2 downgrade',req('/rest/v1/events?id=eq.'+v1.event_id,who.token,anon,{policy_version:1},'return=representation','PATCH'));
}
await denied('foreign v2 creation',rpc(foreign,'create_event_v2',{...createArgs,p_request_id:randomUUID()}));
assert.equal(snapshot(),before,'denials leave events and receipts unchanged');
db("delete from offline_b1_private.entry_enabled_organizations where organization_id=:'org';",{org});
const replayAfterGateDisabled=await good(head,'create_event_v2',createArgs);
assert.equal(replayAfterGateDisabled.replayed,true,'receipt replay survives Entry gate removal');
assert.deepEqual(replayAfterGateDisabled,v1);
assert.equal(snapshot(),before,'receipt replay after gate removal is read-only');
console.log('S07 receipt-backed v1 recovery, retired v1 creation and compatibility fences PASS');
