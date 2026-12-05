import {execFileSync} from 'node:child_process';
import {randomBytes,randomUUID} from 'node:crypto';

const assert=(condition,label)=>{if(!condition)throw Error(label);console.log('A1A_API_PASS '+label);};
assert(process.env.HNU_DASH_ISOLATED_TEST_DB==='1'&&
  process.env.GITHUB_ACTIONS==='true'&&process.env.RUNNER_ENVIRONMENT==='github-hosted',
  'isolated GitHub-hosted database guard');
const cfg=JSON.parse(execFileSync('./node_modules/.bin/supabase',['status','-o','json'],
  {encoding:'utf8',stdio:['ignore','pipe','pipe'],timeout:15000}));
const url=cfg.API_URL,anon=cfg.ANON_KEY||cfg.PUBLISHABLE_KEY;
const service=cfg.SERVICE_ROLE_KEY||cfg.SECRET_KEY;
assert(/^http:\/\/(localhost|127\.0\.0\.1):54321\/?$/.test(url)&&anon&&service&&anon!==service,
  'loopback API and separate client/server keys');
const db=(statement)=>execFileSync('docker',['exec','-i','supabase_db_hnu-dash-backend',
  'psql','-X','-qAt','-v','ON_ERROR_STOP=1','-U','postgres','-d','postgres'],
  {input:statement,encoding:'utf8',timeout:12000,stdio:['pipe','pipe','pipe']}).trim();
const request=async(path,key,token,body,method='POST')=>{
  const response=await fetch(url+path,{method,headers:{apikey:key,Authorization:'Bearer '+token,
    'Content-Type':'application/json'},body:body===undefined?undefined:JSON.stringify(body),
    signal:AbortSignal.timeout(10000)});
  return {ok:response.ok,status:response.status,data:await response.json()};
};
const actor=async()=>{
  const email='a1a-'+randomBytes(8).toString('hex')+'@hnu.edu.ph';
  const password=randomBytes(24).toString('hex')+'Aa1!';
  const created=await request('/auth/v1/admin/users',service,service,{email,password,email_confirm:true});
  assert(created.ok&&!!created.data.id,'synthetic Auth user created');
  const signed=await request('/auth/v1/token?grant_type=password',anon,anon,{email,password});
  assert(signed.ok&&signed.data.user?.id===created.data.id&&!!signed.data.access_token,
    'genuine Auth-issued session');
  return {id:created.data.id,email,token:signed.data.access_token};
};
const rpc=(who,name,body={})=>request('/rest/v1/rpc/'+name,anon,who?.token||anon,body);

const admin=await actor(),student=await actor(),other=await actor();
const sid='A1A'+randomBytes(5).toString('hex');
db(`insert into public.platform_admins(user_id) values ('${admin.id}');`);
const imported=await rpc(admin,'import_student_identities',{rows:[{student_id:sid,
  full_name:'Synthetic API Student',program_code:'BSIT',year_level:2,
  institutional_email:student.email.toUpperCase()}]});
assert(imported.ok&&imported.data===1,'admin imports authoritative email');
assert(!(await rpc(student,'import_student_identities',{rows:[]})).ok,
  'ordinary caller cannot import');
assert(!(await rpc(student,'bind_student_account',{actor_id:student.id,sid})).ok,
  'legacy arbitrary-target bind denied');
const bound=await rpc(student,'onboard_student_identity');
assert(bound.ok&&bound.data.status==='linked','caller-only onboard binds exact email');
const repeat=await rpc(student,'onboard_student_identity');
assert(repeat.ok&&repeat.data.status==='linked','onboard replay is idempotent');
const own=await rpc(student,'my_account_identity');
assert(own.ok&&own.data.student?.student_id===sid&&own.data.student?.full_name==='Synthetic API Student',
  'own session reads qualified student');
const foreign=await rpc(other,'my_account_identity');
assert(foreign.ok&&foreign.data.student===null&&foreign.data.user_id===other.id,
  'other session cannot read student');
const anonRead=await rpc(null,'my_account_identity');
assert(!anonRead.ok,'anonymous cannot call projection');
const raw=await request('/rest/v1/profiles?select=*',anon,student.token,undefined,'GET');
assert(!raw.ok,'direct historical profile read denied');
const duplicate=randomUUID();
db(`insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,is_sso_user,created_at,updated_at)
values ('${duplicate}','00000000-0000-0000-0000-000000000000','authenticated','authenticated',
'${student.email.toUpperCase()}',null,true,now(),now());`);
const ambiguous=await rpc(student,'my_account_identity');
assert(ambiguous.ok&&ambiguous.data.student===null,'observed Auth ambiguity hides student');
db(`delete from auth.users where id='${duplicate}';`);
db(`update auth.users set email='changed-${randomBytes(6).toString('hex')}@hnu.edu.ph' where id='${student.id}';`);
const stale=await rpc(student,'my_account_identity');
assert(stale.ok&&stale.data.student===null,'stale session cannot use old email binding');
