// Run last on a disposable stack. Never accept a caller-supplied URL, token or DB.
import {execFileSync, spawn} from 'node:child_process';
import {randomBytes, randomUUID} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {once} from 'node:events';
import {setTimeout as sleep} from 'node:timers/promises';

function check(condition, label) {
  if (!condition) throw Error(label);
  console.log('INVITATIONS_PASS', label);
}
const github = process.env.GITHUB_ACTIONS === 'true' && process.env.RUNNER_ENVIRONMENT === 'github-hosted';
const local = process.argv[2] === '--disposable-local';
check(process.env.HNU_DASH_ISOLATED_TEST_DB === '1' && (github || local), 'isolated test opt-in');
const cli = fileURLToPath(new URL('../node_modules/.bin/supabase', import.meta.url));
const cfg = JSON.parse(execFileSync(cli, ['status','-o','json'],
  {encoding:'utf8', stdio:['ignore','pipe','pipe'], timeout:15000}));
const url = cfg.API_URL, anon = cfg.ANON_KEY, service = cfg.SERVICE_ROLE_KEY;
const project = local ? 'dash-invitations-001' : 'hnu-dash-backend';
check(['127.0.0.1','localhost'].some(h => url === 'http://' + h + ':' + (local ? 58921 : 54321))
  && anon && service && anon !== service, 'loopback and distinct keys');
const args = ['exec','-i','supabase_db_'+project,'psql','-XqAt','-v','ON_ERROR_STOP=1','-U','postgres'];
const db = input => execFileSync('docker', args,
  {input, encoding:'utf8', timeout:12000, stdio:['pipe','pipe','pipe']}).trim();
async function post(path, key, token, body) {
  const r = await fetch(url+path, {method:'POST', signal:AbortSignal.timeout(10000),
    headers:{apikey:key, Authorization:'Bearer '+token, 'Content-Type':'application/json'},
    body:JSON.stringify(body)});
  return {ok:r.ok, data:await r.json()};
}
async function login(email) {
  const password = randomBytes(24).toString('hex')+'Aa1!';
  const user = await post('/auth/v1/admin/users',service,service,{email,password,email_confirm:true});
  const r = await post('/auth/v1/token?grant_type=password',anon,anon,{email,password});
  check(user.ok && r.ok && r.data.user.id === user.data.id && r.data.access_token, 'local Auth session');
  return {id:user.data.id, token:r.data.access_token};
}
const mail = () => 'invite-'+randomUUID()+'@hnu.edu.ph';
const manager = await login(mail()), email = mail(), org = randomUUID(), event = randomUUID();
const rpc = (who,name,body={}) => post('/rest/v1/rpc/'+name,anon,who.token,body);
db(`insert into public.platform_admins(user_id) values ('${manager.id}');
    insert into public.organizations(id,slug,name) values ('${org}','${org}','Synthetic');
    insert into public.events(id,organization_id,created_by,title,starts_at,ends_at)
    values ('${event}','${org}','${manager.id}','Synthetic',now(),now()+interval '1 day');`);
const payload = {p_organization_id:org,p_email:email,p_request_id:randomUUID(),p_event_ids:[event]};
const invite = await rpc(manager,'issue_staff_invitation',payload);
check(invite.ok && invite.data.status==='pending', 'issue before account exists');
const target = await login(email);
check((await rpc(target,'issue_staff_invitation',payload)).data.code==='42501','non-manager denied');
check((await rpc(target,'activate_staff_invitations')).data.code==='42501','password login cannot activate');
check((await rpc(target,'my_account_identity')).data.organization_roles.length===0,'legitimate session remains usable');
check((await rpc(manager,'list_staff_invitations',{p_organization_id:org})).data[0].status==='pending',
  'denial left invitation pending');

// Model Google evidence only for the two SQL sessions, never mint a provider JWT.
const session = randomUUID();
db(`insert into auth.identities(user_id,provider,provider_id,identity_data)
    values ('${target.id}','google','${randomUUID()}','{"email":"${email}","email_verified":true}');
    insert into auth.sessions(id,user_id) values ('${session}','${target.id}');
    insert into auth.mfa_amr_claims(id,session_id,authentication_method,created_at,updated_at)
    values (gen_random_uuid(),'${session}','oauth',now(),now());`);
const activate = `begin; set local role authenticated;
    set local request.jwt.claims='{"sub":"${target.id}","session_id":"${session}"}';
    select public.activate_staff_invitations();`;
const writer = spawn('docker',args,{stdio:['pipe','pipe','ignore']});
const closed = once(writer,'close');
let output = '';
writer.stdout.on('data',chunk => output+=chunk);
writer.stdin.on('error',()=>{});
try {
  writer.stdin.write(activate+'\n');
  const end = Date.now()+5000;
  while (!output.includes('\n') && Date.now()<end) await sleep(10);
  check(JSON.parse(output).activated===1, 'first activation held uncommitted');
  check(JSON.parse(db(activate+'commit;')).status==='busy','competing session retries without partial grants');
  writer.stdin.end('commit;\n');
  check((await closed)[0]===0 && JSON.parse(db(activate+'commit;')).activated===0, 'commit and retry');
} finally {
  if (!writer.stdin.writableEnded) writer.stdin.end('rollback;\n');
}
check((await rpc(target,'my_account_identity')).data.organization_roles[0].role==='staff','API sees Staff');
check((await rpc(target,'list_organization_event_summaries_v1',{p_organization_id:org})).data[0].assigned,
  'API sees assigned draft');
check((await rpc(manager,'cancel_staff_invitation',{p_organization_id:org,p_invitation_id:invite.data.invitation_id}))
  .data.status==='activated', 'late cancellation cannot erase grant');
check(db(`select count(*) from membership_private.operation_audit where actor_uid='${manager.id}'
  and target_uid='${target.id}' and outcome='assigned';`)==='1','exactly one successful grant audit');
