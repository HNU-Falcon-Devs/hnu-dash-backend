// S07 diagnostic: actual PostgREST + independent psql sessions on disposable CI.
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
const admin=await actor('admin'),head=await actor('head'),org=randomUUID();
db("insert into public.platform_admins(user_id) values(:'admin'); insert into public.organizations(id,slug,name) values(:'org',:'slug','S07 synthetic'); insert into public.organization_memberships(organization_id,user_id,role,granted_by) values(:'org',:'head','leader',:'admin');",{admin:admin.id,head:head.id,org,slug:'s07-'+org});
const vars={head:head.id,org};
const count=()=>Number(db("select count(*) from public.events where organization_id=:'org';",vars));
assert.equal(count(),0);
const body={organization_id:org,title:'S07 cold legacy',starts_at:'2090-01-01T09:00:00Z',ends_at:'2090-01-01T14:00:00Z',target_year_levels:[1]};
for(const prefer of ['return=representation','return=minimal']){
  const r=await req('/rest/v1/events',head.token,anon,body,prefer);
  console.log('S07 baseline PostgREST',prefer,'HTTP',r.status,'SQLSTATE',r.data?.code,'message',r.data?.message);
  assert.equal(r.status,403);assert.equal(r.data?.code,'42501');
  assert.equal(r.data?.message,'permission denied for schema offline_b1_private');
  assert.equal(count(),0,'no event delta');
}
const insert="insert into public.events(organization_id,title,starts_at,ends_at) values(:'org','S07 SQL cold','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z') returning policy_version;";
const asHead="set local role authenticated; select set_config('request.jwt.claim.sub',:'head',true); select current_user||':'||pg_backend_pid()||':'||public.hnu_verified_user()::text||':'||public.can_manage_org(:'org')::text;";
const cold=sqlRun('begin; '+asHead+insert+' rollback;',vars);
console.log('S07 baseline cold SQL role/pid/verified/scope:',cold.stdout.trim());
console.log('S07 baseline cold SQL stderr:',cold.stderr.trim());
assert.notEqual(cold.status,0);assert.match(cold.stdout,/authenticated:\d+:true:true/);
assert.match(cold.stderr,/42501:.*permission denied for schema offline_b1_private/);
assert.match(cold.stderr,/compilation of PL\/pgSQL function.*guard_event/i);
assert.equal(count(),0,'cold SQL rollback');
const warm=sqlRun("begin; select set_config('request.jwt.claim.sub',:'head',true); select current_user||':'||pg_backend_pid(); "+insert+asHead+insert+" rollback;",vars);
console.log('S07 baseline warmed SQL role/pid/verified/scope:',warm.stdout.trim());
assert.equal(warm.status,0,warm.stderr);assert.match(warm.stdout,/postgres:\d+/);assert.match(warm.stdout,/authenticated:\d+:true:true/);
assert.equal(warm.stdout.match(/^1$/gm)?.length,2,'privileged warm and authenticated insert both default to v1');
assert.equal(count(),0,'warmed SQL rollback');
// Existing update RPC is SECURITY DEFINER; test the actual supported cold invocation.
const event=db("select set_config('request.jwt.claim.sub',:'head',false); insert into public.events(organization_id,title,starts_at,ends_at) values(:'org','S07 update fixture','2090-01-01T09:00:00Z','2090-01-01T14:00:00Z') returning id;",vars).split('\n').at(-1);
const update=await req('/rest/v1/rpc/update_draft_event',head.token,anon,{eid:event,new_title:'S07 updated',new_starts_at:body.starts_at,new_ends_at:body.ends_at,new_target_year_levels:[1]});
console.log('S07 baseline supported update RPC HTTP',update.status,'SQLSTATE',update.data?.code);
assert(update.ok,'supported legacy update RPC must work');
assert.equal(db("select title from public.events where id=:'event';",{event}),'S07 updated');
assert.equal(count(),1);
console.log('S07 BASELINE REPRODUCED: cold PostgREST and SQL fail; warmed SQL and supported definer update succeed; no product correction applied.');
