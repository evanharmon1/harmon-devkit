#!/usr/bin/env bash
# Offline integration tests: real monitor + run validator, fake GitHub transport.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
if [ "${POST_EVIDENCE_TEST_SHELL:-}" != "set" ]; then
    for evidence_shell in bash /bin/bash; do
        "$evidence_shell" -n "$asset_dir/post-evidence.sh"
        "$evidence_shell" -n "$asset_dir/../../orchestrate/assets/dev-flow-monitor.sh"
        "$evidence_shell" -n "$0"
        POST_EVIDENCE_TEST_SHELL=set POST_EVIDENCE_HELPER_SHELL="$evidence_shell" "$evidence_shell" "$0"
    done
    exit 0
fi
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT

source_root="$(git -C "$asset_dir" rev-parse --show-toplevel)"
# Execute tools from a current, isolated Git root, independent of the outer branch.
tool_root="${test_tmp}/tool-root"
mkdir -p "$tool_root"
cp -R "$source_root/ai" "$tool_root/ai"
cp "$source_root/.devflow.toml" "$source_root/agent-registry.json" "$source_root/.gitleaks.toml" "$tool_root/"
git init -q -b main "$tool_root"
git -C "$tool_root" add ai .devflow.toml agent-registry.json .gitleaks.toml
git -C "$tool_root" -c user.name=test -c user.email=test@example.test commit -qm 'controlled executing tools'
git -C "$tool_root" update-ref refs/remotes/origin/main HEAD
git -C "$tool_root" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
asset_dir="$tool_root/ai/skills/universal/review/assets"
exec_arg="$asset_dir"
# List real Taskfile targets from the source checkout; executing tools stay isolated.
node --input-type=module - "$exec_arg" "$test_tmp" "$source_root" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdirSync, chmodSync, cpSync, rmSync, readdirSync, symlinkSync, existsSync } from 'node:fs';
import { execFileSync, spawnSync, spawn } from 'node:child_process';
import { join, dirname } from 'node:path';
import { createHash } from 'node:crypto';
const [assets, tmp, taskfileRoot] = process.argv.slice(2);
const evidenceShell = process.env.POST_EVIDENCE_HELPER_SHELL;
assert.ok(evidenceShell, 'POST_EVIDENCE_HELPER_SHELL is required for the interpreter matrix');
const monitor = join(assets, '../../orchestrate/assets/dev-flow-monitor.sh');
const sha = (s) => createHash('sha256').update(s).digest('hex');
const canon = (v) => v === null || typeof v !== 'object' ? JSON.stringify(v)
  : Array.isArray(v) ? `[${v.map(canon).join(',')}]`
    : `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(',')}}`;
const read = (p) => JSON.parse(readFileSync(p, 'utf8'));
const put = (p, v) => writeFileSync(p, JSON.stringify(v));
const env = { ...process.env, GIT_CONFIG_GLOBAL: join(tmp, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1' };
delete env.GIT_CONFIG_COUNT;
delete env.GIT_CONFIG_PARAMETERS;
delete env.RUN_RECORD_OWNER_TOKEN;
for (const key of Object.keys(env)) if (/^GIT_CONFIG_(KEY|VALUE)_/.test(key)) delete env[key];
const command = (cmd, args) => execFileSync(cmd, args, { env, encoding: 'utf8' }).trim();
const repo = join(tmp, 'repo');
mkdirSync(repo);
command('git', ['init', '-q', '-b', 'main', repo]);
command('git', ['-C', repo, 'config', 'user.name', 'Test']);
command('git', ['-C', repo, 'config', 'user.email', 'test@example.invalid']);
command('git', ['-C', repo, 'config', 'commit.gpgsign', 'false']);
put(join(repo, 'agent-registry.json'), { trusted_orchestrator_actor_ids: [12345] });
command('git', ['-C', repo, 'add', 'agent-registry.json']);
command('git', ['-C', repo, 'commit', '-qm', 'initial registry']);
command('git', ['-C', repo, 'remote', 'add', 'origin', 'https://github.com/example/repo']);
cpSync(join(assets,'../../../../..','.devflow.toml'),join(repo,'.devflow.toml'));
cpSync(join(assets,'../../../../..','.gitleaks.toml'),join(repo,'.gitleaks.toml'));
const head = command('git', ['-C', repo, 'rev-parse', 'HEAD']);
command('git', ['-C', repo, 'update-ref', 'refs/remotes/origin/main', head]);
command('git', ['-C', repo, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main']);
const bin = join(tmp, 'bin');
mkdirSync(bin);
const data = join(tmp, 'github.json');
env.POST_EVIDENCE_TEST_DATA = data;
env.PATH = `${bin}:${env.PATH}`;
// harmon-devkit#2103: a concurrent publisher waits for the first one's whole
// transaction. Host load must not decide that race, so the suite gives the
// lock wait a generous bound; the lock cases below pin the bound itself.
env.POST_EVIDENCE_LOCK_WAIT_SECONDS = '600';
writeFileSync(join(bin, 'gh'), `#!/usr/bin/env node
const fs = require('node:fs');
const p = process.env.POST_EVIDENCE_TEST_DATA;
const d = JSON.parse(fs.readFileSync(p, 'utf8'));
const a = process.argv.slice(2);
const endpoint = a.find((arg)=>arg.startsWith('repos/'));
const emit = (value) => { console.log(JSON.stringify(a.includes('--slurp') ? [value] : value)); process.exit(0); };
if (d.integration) {
  if (a[0] === 'pr' && a[1] === 'view') {
    if (a.includes('--jq')) { console.log(d.assetBase); process.exit(0); }
    emit({state:'OPEN',isDraft:true,headRefOid:d.head,headRefName:'integration-e2e',
      baseRefName:'main',baseRefOid:d.base,reviewDecision:'REVIEW_REQUIRED',
      mergeStateStatus:'CLEAN',body:d.prBody,closingIssuesReferences:[]});
  }
  if (endpoint?.includes('commits?path=agent-registry.json')) emit([{sha:d.registryRevision}]);
  if (endpoint?.includes('contents/agent-registry.json')) emit({encoding:'base64',content:Buffer.from(JSON.stringify(d.registry)).toString('base64')});
  if (a.includes('graphql')) emit({data:{repository:{pullRequest:{reviewThreads:{nodes:[],pageInfo:{hasNextPage:false,endCursor:null}}}}}});
  if (endpoint === 'repos/example/repo/pulls/493') emit({number:493,title:'fix: integration fixture',
    body:d.prBody,head:{sha:d.head},user:{id:12345,login:d.login}});
  if (endpoint?.includes('/pulls/493/comments') || endpoint?.includes('/pulls/493/reviews') || endpoint?.includes('/issues/493/comments')) emit([]);
  if (endpoint?.includes('/check-runs')) emit({total_count:1,check_runs:[{name:'verify',status:'completed',conclusion:'success'}]});
  if (endpoint?.includes('/statuses')) emit([]);
  if (endpoint?.includes('/actions/runs')) emit({total_count:0,workflow_runs:[]});
  if (endpoint?.includes('/compare/')) emit({status:'ahead',ahead_by:1,behind_by:0,base_commit:{sha:d.base}});
  if (endpoint === 'repos/example/repo/git/ref/heads/main') emit({object:{sha:d.base}});
}
if(endpoint === 'repos/example/repo') emit({default_branch:'main'});
if(endpoint === 'repos/example/repo/issues/1') emit({number:1});
if(endpoint?.includes('commits?path=agent-registry.json')) emit([{sha:d.head}]);
if(endpoint?.endsWith('/pulls')) emit([{merged_at:'2026-08-01T00:00:00Z',base:{ref:'main',repo:{full_name:'example/repo'}}}]);
if(endpoint?.includes('contents/agent-registry.json')) emit({encoding:'base64',content:Buffer.from(JSON.stringify({trusted_orchestrator_actor_ids:[12345]})).toString('base64')});
if (a[0] === 'repo') { console.log(a[2] && a[2].startsWith('https://github.com/') ? a[2].replace(/\.git$/, '') : 'https://github.com/example/repo'); process.exit(0); }
if (a[1] === 'user') { console.log(JSON.stringify({id:12345,login:d.login})); process.exit(0); }
// harmon-devkit#2531, as recorded on 2026-12-20: behind a backslash, the
// letter u and the digits of a control character become caret notation.
// GitHub's full rule is unknown; alterText stands in for anything else.
const stored = (text) => {
  const slash = String.fromCharCode(92);
  let out = text;
  if (d.alterEscapes) out = out.replace(new RegExp('(' + slash + slash + ')u(00[01][0-9a-fA-F]|007[fF]|00[89][0-9a-fA-F])','g'),
    (_, lead, hex) => lead + '^' + String.fromCharCode((parseInt(hex,16) % 32) + 64));
  if (d.alterText) out = out.split(d.alterText[0]).join(d.alterText[1]);
  return out;
};
if (a.includes('PATCH')) {
  if(!fs.fstatSync(9).isFile() || d.patchFailure) process.exit(9);
  const target = d.comments.find((c) => endpoint === 'repos/example/repo/issues/comments/' + c.id);
  if (!target) process.exit(1);
  target.body = stored(fs.readFileSync(a[a.indexOf('-F')+1].slice(6),'utf8'));
  d.patches = (d.patches || 0) + 1;
  d.endpoints = [...(d.endpoints || []), endpoint];
  fs.writeFileSync(p,JSON.stringify(d));
  if (d.patchAmbiguous) process.exit(1);
  console.log(JSON.stringify(target)); process.exit(0);
}
if (a.includes('-F')) {
  if(!fs.fstatSync(9).isFile()) process.exit(9);
  // An append-only transport audit cannot lose a POST through competing
  // read/modify/write updates of the fake GitHub JSON store.
  fs.appendFileSync(p+'.posts',process.pid+'\\n');
  if(d.delayMs) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,d.delayMs);
  d.posts++;
  d.endpoints = [...(d.endpoints || []), endpoint];
  if (!fs.existsSync(d.monitor) || !JSON.parse(fs.readFileSync(d.monitor)).actions.length) process.exit(9);
  const body = stored(fs.readFileSync(a[a.indexOf('-F')+1].slice(6),'utf8'));
  const cid = d.nextId ?? 200;
  if (d.nextId !== undefined) d.nextId = cid + 1;
  d.comments.push({id:cid,user:{id:12345,login:d.login},body,created_at:d.integration ? new Date().toISOString() : '2026-08-20T09:01:00Z',updated_at:d.integration ? new Date().toISOString() : '2026-08-20T09:01:00Z'});
  fs.writeFileSync(p,JSON.stringify(d));
  if (d.ambiguous) process.exit(1);
  console.log(JSON.stringify(d.comments.at(-1))); process.exit(0);
}
if (d.fetchFailure) process.exit(1);
if (d.runDuringFetch) fs.writeFileSync(...d.runDuringFetch);
if (d.fullPages) { console.log(JSON.stringify(Array.from({length:100},()=>({id:1,user:{id:999},body:'unrelated'})))); process.exit(0); }
emit(d.comments);
`);
chmodSync(join(bin, 'gh'), 0o755);
writeFileSync(join(bin,'gitleaks'),`#!/usr/bin/env node
const fs=require('node:fs');
const p=process.env.POST_EVIDENCE_TEST_DATA;
const d=JSON.parse(fs.readFileSync(p,'utf8'));
const body=fs.readFileSync(0,'utf8');
const args=process.argv.slice(2);
// The gate renders the run's policy disclosure, and the renderer scans in this other form.
if(args[0]==='detect') { console.log('[]'); process.exit(0); }
if(args[0]!=='stdin'||!args.includes('--no-banner')||!args.includes('--redact')) process.exit(9);
fs.appendFileSync(p+'.scans',JSON.stringify({args,body})+'\\n');
if(d.scanDetection) { console.error('SYNTHETIC_DETECTED_VALUE'); process.exit(1); }
if(d.rejectMarker && body.includes(d.rejectMarker)) { console.error('INERT_MARKER_DETECTED'); process.exit(1); }
if(d.scanFailure) process.exit(2);
`);
chmodSync(join(bin,'gitleaks'),0o755);

const runID = 'run-1-evidence-test';
const active = command('bash', [monitor, 'active-path', '--branch', 'test', '--repo-root', repo]);
const state = command('bash', [monitor, 'state-path', '--run-id', runID, '--repo-root', repo]);
mkdirSync(dirname(state), { recursive: true });
writeFileSync(join(dirname(state), 'owner-slate'), 'fixture\n');
put(join(dirname(state), 'run.json'), { schema:2, run_id:runID, outcome:null,
  dispatch_admission:{slate:'fixture', working:1, in_flight:1, at:'2026-08-20T09:00:00Z'} });
command('bash', [monitor, 'activate', '--active-state', active, '--run-id', runID, '--branch', 'test',
  '--expected-predecessor', 'absent', '--expected-generation', '0', '--registry-revision', head,
  '--writer', 'feature-owner', '--repo-root', repo]);
const run = join(dirname(state), 'run.json');
mkdirSync(join(dirname(run), 'adjudications'));
mkdirSync(join(dirname(run), 'passes'));
put(join(dirname(run),'adjudications/challenge-r1.json'), {schema:2,run_id:runID,stage:'challenge',round:1,reviewed_head:head,adjudications:[]});
put(join(dirname(run),'passes/challenge-r1-codex.json'), {schema:2,role:'reviewer',status:'completed',head,produced_at:'2026-08-20T09:00:00Z',
  producer:{harness:'codex-adversarial',model:'fixture-model',tier:'local'},run:{run_id:runID,initiated_by:'human'},
  payload:{stage:'challenge',round:1,reviewed_head:head,finder:'codex-adversarial',findings:[],counts:{P0:0,P1:0,P2:0,P3:0}}});
const at = '2026-08-20T09:00:00Z';
const baseRun = { schema:2,run_id:runID,initiated_by:'human',started_at:at,
  stage_transitions:['kickoff','claim','plan','implement','verify','challenge'].map((stage,i)=>({stage,entered_at:at,...(i<5?{exit:'complete'}:{})})),
  receipts:[{kind:'transition',stage:'challenge',entered_at:at},{kind:'pass',file:'challenge-r1-codex'}],interventions:[],outcome:null,pr:null,
  evidence_comments:[],evidence_registrations:[],pr_bindings:[],outcome_transitions:[],settlements:[],promotion:null };
const markerFile = join(tmp, 'marker.json');
const bodyFile = join(tmp, 'summary.md');
const marker = {run_id:runID,stage:'challenge',round:1,sequence:1,destination:'issue'};
const projection = {run_id:runID,stage:'challenge',round:1,reviewed_head:head,
  passes:[{payload:{findings:[]}}],findingAttributions:null};
const payload = JSON.stringify(projection, null, 2);
const summary = `Round evidence\n\n\`\`\`json\n${payload}\n\`\`\`\n`;
const body = `<!-- dev-flow-v2-evidence: ${JSON.stringify(marker)} -->\n\n${summary}`;
function reset(extra={}) {
  rmSync(data+'.posts',{force:true});
  rmSync(data+'.scans',{force:true});
  rmSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md'),{force:true});
  put(run,baseRun); put(state,{version:1,cursor:null,actions:[]}); put(markerFile,marker); writeFileSync(bodyFile,summary);
  put(data,{monitor:state,head,posts:0,comments:[],login:'writer',...extra});
}
const argv = ['--repo','example/repo','--repo-root',repo,'--run',run,'--branch','test','--generation','1','--active-state',active,'--head',head,'--actor-id','12345','--role','challenger','--finder','codex','--issue','1','--marker-file',markerFile,'--body-file',bodyFile,'--scratch-dir',tmp];
function invoke(expected=0, needle='', helper=join(assets,'post-evidence.sh'), invocationArgs=argv) {
  const r=spawnSync(evidenceShell,[helper,...invocationArgs],{env,encoding:'utf8'});
  assert.equal(r.status,expected,r.stderr);
  if(needle) assert.ok(r.stderr.includes(needle),r.stderr);
  return r;
}
const usage=spawnSync(evidenceShell,[join(assets,'post-evidence.sh')],{env,encoding:'utf8'});
assert.equal(usage.status,2,usage.stderr);
assert.ok(usage.stderr.includes('usage: post-evidence.sh'),usage.stderr);
reset();
invoke();
let d=read(data); assert.equal(d.posts,1); assert.equal(d.comments[0].body,body);
const scanned=JSON.parse(readFileSync(data+'.scans','utf8').trim());
assert.equal(scanned.body,body);
assert.equal(scanned.args[scanned.args.indexOf('--config')+1],join(repo,'.gitleaks.toml'));
console.log('PASS: clean gitleaks scan receives exact marker-inclusive body and repo config before publication');

// Execute the ACTUAL harvester regex, rather than maintaining a test copy.
const harvester = readFileSync(join(assets,'../../retro/assets/dev-flow-stats.mjs'),'utf8');
const literal = harvester.match(/^const EVIDENCE_SUMMARY_MARKER_RE = (\/.*\/);$/m)[1];
const regex = Function(`return ${literal}`)();
assert.deepEqual(JSON.parse(regex.exec(d.comments[0].body)[1]),marker);
let record=read(run); assert.equal(record.evidence_registrations.length,1);
assert.equal(record.evidence_comments[0].digest,`sha256:${sha(body)}`);
assert.equal(record.evidence_registrations[0].payload_digest,`sha256:${sha(body)}`);
assert.notEqual(record.evidence_comments[0].digest,`sha256:${sha(payload)}`);
const harvesterArgs=[join(assets,'../../retro/assets/dev-flow-stats.mjs'),'--repo','example/repo','--run',runID,
  '--record-dir',dirname(dirname(run)),'--repo-root',repo,'--trusted-actor-id','12345','--json'];
const harvested=spawnSync('node',harvesterArgs,{env,encoding:'utf8'});
assert.equal(harvested.status,0,harvested.stderr);
const trajectory=JSON.parse(harvested.stdout);
assert.equal(trajectory.run_id,runID);
assert.equal(trajectory.issue,1);
assert.deepEqual(trajectory.tampered_comments,[]);
// Negative control proves the same CLI read authenticates the body, rather
// than taking the marker-only/evidence-only discovery shortcut.
const registered=readFileSync(run,'utf8');
record.evidence_comments[0].digest=`sha256:${sha(payload)}`;
record.evidence_registrations[0].payload_digest=record.evidence_comments[0].digest;
const {seq:_seq,digest:_digest,...registrationContent}=record.evidence_registrations[0];
record.evidence_registrations[0].digest=sha(canon(registrationContent));
put(run,record);
const rejected=spawnSync('node',harvesterArgs,{env,encoding:'utf8'});
assert.equal(rejected.status,3,rejected.stderr);
assert.match(rejected.stderr,/does not authenticate/);
writeFileSync(run,registered);
console.log('PASS: real harvester --record-dir authenticates helper whole-body evidence and rejects a fenced-only digest');
const initial=readFileSync(run,'utf8');
d.login='renamed'; d.comments[0].user.login='renamed'; put(data,d);
invoke(); assert.equal(read(data).posts,1); assert.equal(readFileSync(run,'utf8'),initial);
console.log('PASS: canonical first line parses with harvester regex; whole-body digest, chain and exact re-arm survive login rename');
reset({ambiguous:true}); invoke(2,'Command failed'); assert.equal(read(data).posts,1); assert.equal(read(run).evidence_comments.length,0);
d=read(data); d.ambiguous=false; put(data,d); invoke(); assert.equal(read(data).posts,1); assert.equal(read(run).evidence_comments[0].id,'200');
console.log('PASS: crash after POST before reconciliation adopts without another write');
const bodyArg=argv.indexOf('--body-file');
const noBodyArgs=argv.filter((_,i)=>i!==bodyArg&&i!==bodyArg+1);
reset({ambiguous:true}); invoke(2,'Command failed');
assert.equal(readFileSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md'),'utf8'),body);
const changedIssue=[...noBodyArgs]; changedIssue[changedIssue.indexOf('--issue')+1]='2';
invoke(2,'issue does not match',join(assets,'post-evidence.sh'),changedIssue); assert.equal(read(data).posts,1);
const changedRepo=[...noBodyArgs]; changedRepo[changedRepo.indexOf('--repo')+1]='example/other';
invoke(2,'repository does not match',join(assets,'post-evidence.sh'),changedRepo); assert.equal(read(data).posts,1);
d=read(data); d.ambiguous=false; put(data,d);
rmSync(bodyFile); invoke(0,'',join(assets,'post-evidence.sh'),noBodyArgs);
assert.equal(read(data).posts,1); assert.equal(read(run).evidence_comments.length,1);
writeFileSync(bodyFile,summary+'changed'); invoke(2,'caller body differs'); assert.equal(read(data).posts,1);
reset({fetchFailure:true}); invoke(2,'Command failed'); d=read(data); d.fetchFailure=false; put(data,d);
rmSync(bodyFile); invoke(0,'',join(assets,'post-evidence.sh'),noBodyArgs); assert.equal(read(data).posts,1);
reset(); rmSync(state); invoke(); assert.equal(read(data).posts,1);
reset(); const noAttributions={...projection}; delete noAttributions.findingAttributions;
writeFileSync(bodyFile,`\`\`\`json\n${JSON.stringify(noAttributions)}\n\`\`\`\n`);
invoke(); assert.equal(read(data).posts,1);
console.log('PASS: first reservation creates missing monitor state; null or absent attributions do not gate publication');
// Orphan persisted bytes are untrusted until the event is reserved.
reset(); writeFileSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md'),'torn');
invoke(); assert.equal(readFileSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md'),'utf8'),body);
assert.equal(read(data).posts,1);
reset(); writeFileSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md'),'orphan');
const wrongGeneration=[...argv]; wrongGeneration[wrongGeneration.indexOf('--generation')+1]='2';
invoke(2,'Command failed',join(assets,'post-evidence.sh'),wrongGeneration);
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
assert.throws(()=>readFileSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md')),/ENOENT/);
// Reserve refusal cannot pin the next caller's body.
writeFileSync(bodyFile,summary+' revised'); invoke();
assert.equal(readFileSync(join(dirname(state),'evidence-issue-challenge-r1-s1.body.md'),'utf8'),body+' revised');
console.log('PASS: torn orphan body is replaced; reserve refusal leaves no pinned body');
console.log('PASS: crash recovery uses persisted bytes with no caller body; destination/body changes refuse before POST');
reset({delayMs:400});
const concurrent=()=>new Promise((resolve,reject)=>{
  const child=spawn(evidenceShell,[join(assets,'post-evidence.sh'),...argv],{env});
  let stdout='',stderr=''; child.stdout.on('data',(s)=>stdout+=s); child.stderr.on('data',(s)=>stderr+=s);
  child.on('error',reject); child.on('close',(status)=>resolve({status,stdout,stderr}));
});
const concurrentResults=await Promise.all([concurrent(),concurrent()]);
for(const result of concurrentResults) assert.equal(result.status,0,result.stderr);
assert.equal(read(data).posts,1); assert.equal(read(data).comments.length,1);
assert.equal(readFileSync(data+'.posts','utf8').trim().split('\n').length,1);
assert.equal(read(run).evidence_registrations.length,1); assert.equal(read(state).actions.length,1);
console.log('PASS: two concurrent invocations serialize the complete transaction: exactly one comment and registration');
// harmon-devkit#2103: a fixture takes the same publication flock the helper
// takes, then releases it after a fixed delay or once `release` exists. Its
// own deadline is an outer bound for an abandoned fixture, never an assertion.
const holdPublicationLock=(holdMs,release='')=>{
  const held=join(tmp,'publication-lock-held');
  rmSync(held,{force:true});
  const child=spawn('python3',['-B','-c',`
import fcntl, os, sys, time
lock, held, posts, hold_ms, release = sys.argv[1:6]
fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(held, "w").write("held")
if release:
    deadline = time.monotonic() + 600
    while not os.path.exists(release):
        if time.monotonic() >= deadline:
            sys.exit("publication-lock fixture release was abandoned")
        time.sleep(0.02)
else:
    time.sleep(int(hold_ms) / 1000)
with open(posts, "a") as audit:
    audit.write("holder-released\\n")
`,join(dirname(run),'post-evidence.lock'),held,data+'.posts',String(holdMs),release],{env});
  let stderr=''; child.stderr.on('data',(chunk)=>stderr+=chunk);
  const done=new Promise((resolve,reject)=>{child.on('error',reject);child.on('close',(status)=>resolve({status,stderr}));});
  return {held,done};
};
const untilFile=async(file,barrier)=>{
  const deadline=Date.now()+600000;
  while(!existsSync(file)) {
    assert.ok(Date.now()<deadline,`fixture did not reach barrier: ${barrier}`);
    await new Promise((resolve)=>setTimeout(resolve,20));
  }
};
// A publisher delayed behind a slow holder (a loaded host) still lands, after
// the holder lets go, under the configured wait.
reset();
const slowHolder=holdPublicationLock(3000);
await untilFile(slowHolder.held,'delayed holder took the publication lock');
const delayed=await concurrent();
assert.equal(delayed.status,0,delayed.stderr);
assert.equal((await slowHolder.done).status,0);
assert.deepEqual(readFileSync(data+'.posts','utf8').trim().split('\n').map((line)=>line==='holder-released'?line:'post'),
  ['holder-released','post'],'publisher posted before the delayed holder released the lock');
assert.equal(read(data).posts,1); assert.equal(read(run).evidence_registrations.length,1);
console.log('PASS: a publisher delayed behind a slow lock holder waits and lands exactly once');
// The configured wait is the bound actually enforced, and nothing is reserved
// or posted when it expires. A fake clock, loaded into the helper's Python
// through sitecustomize, advances only by the lock loop's own sleeps, so the
// deadline it gave up at is measured in loop time, never host speed.
reset();
const fakeClock=join(tmp,'fake-clock'), clockLog=join(tmp,'fake-clock.log');
mkdirSync(fakeClock,{recursive:true}); rmSync(clockLog,{force:true});
writeFileSync(join(fakeClock,'sitecustomize.py'),`import atexit, os, time
log = os.environ.get("POST_EVIDENCE_FAKE_CLOCK_LOG")
if log:
    real_sleep, real_clock, start, offset = time.sleep, time.monotonic, time.monotonic(), [0.0]
    gate, step = os.environ.get("POST_EVIDENCE_FAKE_CLOCK_GATE"), os.environ.get("POST_EVIDENCE_FAKE_CLOCK_STEP")
    time.monotonic = lambda: start + offset[0]
    def fake_sleep(seconds):
        # A gated sleep announces itself and waits for the test to open it.
        if gate:
            open(os.path.join(gate, "sleeping"), "w").close()
            bound = real_clock() + 600
            while not os.path.exists(os.path.join(gate, "go")) and real_clock() < bound:
                real_sleep(0.02)
        offset[0] += float(step) if step else seconds
        real_sleep(0)
    time.sleep = fake_sleep
    @atexit.register
    def record():
        if offset[0]:
            with open(log, "a") as out:
                out.write("%.3f\\n" % offset[0])
`);
const lockRelease=join(tmp,'publication-lock-release');
rmSync(lockRelease,{force:true});
const stuckHolder=holdPublicationLock(0,lockRelease);
try {
  await untilFile(stuckHolder.held,'stuck holder took the publication lock');
  const expired=spawnSync(evidenceShell,[join(assets,'post-evidence.sh'),...argv],
    {env:{...env,POST_EVIDENCE_LOCK_WAIT_SECONDS:'2',POST_EVIDENCE_FAKE_CLOCK_LOG:clockLog,
      PYTHONPATH:[fakeClock,env.PYTHONPATH].filter(Boolean).join(':')},encoding:'utf8'});
  assert.equal(expired.status,2,expired.stderr);
  assert.ok(expired.stderr.includes('publication lock unavailable after 2 seconds'),expired.stderr);
  const waited=readFileSync(clockLog,'utf8').trim().split('\n').map(Number);
  assert.equal(waited.length,1,`one fake-clock lock wait expected: ${waited}`);
  assert.ok(waited[0]>=2&&waited[0]<2.5,`lock wait gave up after ${waited[0]} fake seconds, not the configured 2`);
} finally {writeFileSync(lockRelease,'release');}
assert.equal((await stuckHolder.done).status,0);
assert.equal(read(data).posts,0); assert.equal(read(state).actions.length,0);
// A contender that wakes past its deadline gives up even though the lock is
// free by then: its first sleep is held open until the holder has exited, and
// that one sleep carries the fake clock past the configured 2 seconds.
reset(); rmSync(clockLog,{force:true}); rmSync(lockRelease,{force:true});
const clockGate=join(tmp,'fake-clock-gate');
rmSync(clockGate,{recursive:true,force:true}); mkdirSync(clockGate);
const wakeHolder=holdPublicationLock(0,lockRelease);
await untilFile(wakeHolder.held,'holder took the publication lock before the late contender');
const late=new Promise((resolve,reject)=>{
  const child=spawn(evidenceShell,[join(assets,'post-evidence.sh'),...argv],
    {env:{...env,POST_EVIDENCE_LOCK_WAIT_SECONDS:'2',POST_EVIDENCE_FAKE_CLOCK_LOG:clockLog,
      POST_EVIDENCE_FAKE_CLOCK_GATE:clockGate,POST_EVIDENCE_FAKE_CLOCK_STEP:'5',
      PYTHONPATH:[fakeClock,env.PYTHONPATH].filter(Boolean).join(':')}});
  let stderr=''; child.stderr.on('data',(chunk)=>stderr+=chunk); child.stdout.resume();
  child.on('error',reject); child.on('close',(status)=>resolve({status,stderr}));
});
try {
  await untilFile(join(clockGate,'sleeping'),'late contender found the lock held and slept');
} finally {writeFileSync(lockRelease,'release');}
assert.equal((await wakeHolder.done).status,0);
writeFileSync(join(clockGate,'go'),'go');
const lateResult=await late;
assert.equal(lateResult.status,2,`a contender past its deadline took the released lock: ${lateResult.stderr}`);
assert.ok(lateResult.stderr.includes('publication lock unavailable after 2 seconds'),lateResult.stderr);
assert.equal(read(data).posts,0); assert.equal(read(state).actions.length,0);
// Only an unset bound takes the default. Each refusal, including a value too
// large for the deadline arithmetic, happens before the lock file is opened.
const publicationLock=join(dirname(run),'post-evidence.lock');
rmSync(publicationLock,{force:true});
for(const value of ['','0','010','abc','-5','86401','1'.repeat(311)]) {
  const refused=spawnSync(evidenceShell,[join(assets,'post-evidence.sh'),...argv],
    {env:{...env,POST_EVIDENCE_LOCK_WAIT_SECONDS:value},encoding:'utf8'});
  assert.equal(refused.status,2,`${value.slice(0,12)}: ${refused.stderr}`);
  assert.ok(refused.stderr.includes('POST_EVIDENCE_LOCK_WAIT_SECONDS must be a positive integer no greater than 86400'),refused.stderr);
  assert.ok(!existsSync(publicationLock),`${value.slice(0,12)}: the lock file was opened before the bound was refused`);
}
assert.equal(read(data).posts,0); assert.equal(read(state).actions.length,0);
console.log('PASS: an expired lock wait reports its configured bound, even once the lock is free, and refuses invalid bounds before any reservation or POST');
// Queue the real transition CLI and helper behind the same run-record mutex.
// While it is held, even a completed POST cannot register; after release,
// both read/modify/writes must survive regardless of their acquisition order.
reset();
const runWriter=join(assets,'../../dev-flow-support/assets/run-record.mjs');
const ownerToken=execFileSync('node',[runWriter,'lock','acquire','--slate','test-slate','--session','test-session','--issues','1'],{env,cwd:repo,encoding:'utf8'}).trim();
writeFileSync(join(dirname(run),'owner-slate'),'test-slate\n');
const held=join(tmp,'run-mutex-held'), release=join(tmp,'run-mutex-release');
const launch=(args)=>{
  const child=spawn('node',args,{env,cwd:repo});
  let stderr=''; child.stderr.on('data',(chunk)=>stderr+=chunk);
  child.stdout.resume();
  return new Promise((resolve,reject)=>{child.on('error',reject);child.on('close',(status)=>resolve({status,stderr}));});
};
const holding=launch(['--input-type=module','-e',`
  import {withMutex} from ${JSON.stringify(runWriter)};
  import {writeFileSync,existsSync} from 'node:fs';
  withMutex(${JSON.stringify(run)},()=>{
    writeFileSync(${JSON.stringify(held)},'held');
    // Outer bound for an abandoned fixture only (harmon-devkit#1777).
    const deadline=Date.now()+600000;
    while(!existsSync(${JSON.stringify(release)})) {
      if(Date.now()>deadline) throw new Error('mutex holder: test release deadline exceeded');
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,20);
    }
  });
`,run]);
// Barriers are reached by the event they name; the deadline is an outer bound
// for a fixture that never gets there, not a budget host load can spend.
const waitFor=async(predicate,barrier)=>{
  const deadline=Date.now()+600000;
  while(!predicate()) {
    assert.ok(Date.now()<deadline,`concurrent fixture did not reach barrier: ${barrier}`);
    await new Promise((resolve)=>setTimeout(resolve,20));
  }
};
let transitioning, publishing;
try {
  await waitFor(()=>{try{return readFileSync(held,'utf8')==='held';}catch{return false;}},'holder took the run-record mutex');
  publishing=concurrent();
  await waitFor(()=>{try{return readFileSync(data+'.posts','utf8').trim().length>0;}catch{return false;}},'publisher posted its comment');
  // run-record.mjs gives a mutex waiter 15 s. Starting the transition only
  // after the POST keeps the publisher's scan and POST time out of that wait.
  transitioning=launch([runWriter,'transition','--slate','test-slate','--session','test-session','--owner-token',ownerToken,'--issues','1',
    '--run-id',runID,'--stage','implement','--exit','fixture remediation','--at','2026-08-20T09:02:00Z']);
  await new Promise((resolve)=>setTimeout(resolve,700));
  assert.equal(read(run).evidence_registrations.length,0,'registration bypassed the shared writer mutex');
  assert.equal(read(run).stage_transitions.at(-1).stage,'challenge');
} finally {writeFileSync(release,'release');}
for(const result of await Promise.all([holding,transitioning,publishing])) assert.equal(result.status,0,result.stderr);
assert.equal(read(run).evidence_registrations.length,1);
assert.equal(read(run).stage_transitions.at(-1).stage,'implement');
assert.deepEqual(read(run).receipts.at(-1),{kind:'transition',stage:'implement',entered_at:'2026-08-20T09:02:00Z'});
console.log('PASS: real run-record transition and helper registration share the mutex and both land');
reset(); const otherIssue=[...argv]; otherIssue[otherIssue.indexOf('--issue')+1]='2';
invoke(2,'issue does not match',join(assets,'post-evidence.sh'),otherIssue);
assert.equal(read(data).posts,0); assert.equal(read(state).actions.length,0);
console.log('PASS: destination issue must match canonical run identity before reservation or POST');

reset({scanDetection:true}); const detected=invoke(2,'gitleaks secret scan refused');
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
assert.ok(!detected.stderr.includes('SYNTHETIC_DETECTED_VALUE')); assert.ok(!detected.stdout.includes('SYNTHETIC_DETECTED_VALUE'));
reset({scanFailure:true}); invoke(2,'gitleaks secret scan refused'); assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
// Retain every required command except gitleaks, including the fake gh.
const scannerMissingBin=join(tmp,'scanner-missing-bin'); mkdirSync(scannerMissingBin);
for(const dir of env.PATH.split(':')) {
  if(!dir||!existsSync(dir)) continue;
  for(const name of readdirSync(dir)) {
    if(name==='gitleaks'||existsSync(join(scannerMissingBin,name))) continue;
    try { symlinkSync(join(dir,name),join(scannerMissingBin,name)); } catch(error) { if(error.code!=='EEXIST') throw error; }
  }
}
reset(); const scanPath=env.PATH;
try {env.PATH=scannerMissingBin; invoke(2,'gitleaks is required on PATH');}
finally {env.PATH=scanPath;}
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
console.log('PASS: detections, scanner failures and missing gitleaks refuse before reserve/POST without printing matched values');
reset({comments:[{id:40,user:null,body},{id:41,user:{login:'deleted'},body}]}); invoke();
assert.equal(read(data).posts,1); assert.equal(read(run).evidence_comments[0].id,'200');
console.log('PASS: null or missing author IDs are unauthenticated candidates, never adopted');
reset({comments:[{id:50,user:{id:999,login:'untrusted'},body}]}); invoke(); assert.equal(read(data).posts,1); assert.equal(read(run).evidence_comments[0].id,'200');
reset({comments:[{id:90,user:{id:12345,login:'writer'},body},{id:70,user:{id:12345,login:'writer'},body}]}); invoke(); assert.equal(read(data).posts,0); assert.equal(read(run).evidence_comments[0].id,'70');
console.log('PASS: untrusted marker cannot suppress post; lowest authenticated duplicate is registered');
reset({comments:[{id:70,user:{id:12345,login:'writer'},body:body+'edited'}]}); invoke(2,'Command failed'); assert.equal(read(data).posts,0);
reset(); invoke(); d=read(data); d.comments[0].body+='edited'; put(data,d); invoke(2,'Command failed'); assert.equal(read(data).posts,1);
reset(); invoke(); d=read(data); d.comments=[]; put(data,d); invoke(2,'Command failed'); assert.equal(read(data).posts,1);
console.log('PASS: conflicting, edited and deleted authenticated comments block re-arm');
for(const bad of [{...marker,extra:1},{...marker,round:null},{...marker,destination:'pr'},{...marker,sequence:0},{...marker,stage:'retro'}]) {
 reset(); put(markerFile,bad); invoke(2,'marker grammar'); assert.equal(read(data).posts,0); assert.equal(read(state).actions.length,0);
}
// Quoting marker text is valid data; only another marker-form line conflicts.
reset(); const quoted={...projection,quoted:'<!-- dev-flow-v2-evidence: example -->'};
writeFileSync(bodyFile,`Quoted marker text: \`<!-- dev-flow-v2-evidence: example -->\`\n\n\`\`\`json\n${JSON.stringify(quoted,null,2)}\n\`\`\`\n`);
invoke(); assert.equal(read(data).posts,1);
reset(); writeFileSync(bodyFile,summary+'  <!-- dev-flow-v2-evidence: example -->\n');
invoke(2,'no evidence marker'); assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
console.log('PASS: marker text quoted in JSON/prose is accepted; a second marker-form line refuses before reserve or POST');
// harmon-devkit#2531: GitHub stores some comments with a backslash-u escape
// rewritten. Every such sequence here is built from parts, so no tool that
// handles this file can turn one into the character it names.
const BS=String.fromCharCode(92);
const esc=(hex)=>`${BS}u${hex}`;
const unsafeForm=new RegExp(`${BS}${BS}u(?!005c)[0-9a-fA-F]{4}`);
const bodyCopy=join(dirname(state),'evidence-issue-challenge-r1-s1.body.md');
const markerHead=body.slice(0,body.indexOf('\n\n')+2);
const fenceOf=(text)=>text.match(/```json\r?\n([\s\S]*?)\r?\n```/)[1];
const roundBody=(value,prose='Round evidence')=>`${prose}\n\n\`\`\`json\n${typeof value==='string'?value:JSON.stringify(value,null,2)}\n\`\`\`\n`;
const nothingPublished=()=>{
  assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0); assert.equal(read(data).comments.length,0);
  assert.ok(!existsSync(bodyCopy)); assert.equal(read(run).evidence_registrations.length,0);
};
// A body without an unsafe sequence is posted byte for byte, whatever other
// backslashes, short escapes, raw characters or line endings it holds.
const plainText=['C:\\new\\users',`${BS}d+ ${BS}u{85} ${BS}U0085 ${BS}u00`,'é — 👍 "quoted"\n\t\b\f/',String.fromCharCode(0x7f,0x85,0x9f)];
for(const plain of [roundBody({...projection,plainText},`Prose C:\\new ${BS}d+ é`),roundBody({...projection,plainText}).replaceAll('\n','\r\n'),
  roundBody(JSON.stringify(projection).replace('{',`{"kept":"${esc('005c')}u0085 ${BS}/",`))]) {
  reset({alterEscapes:true}); writeFileSync(bodyFile,plain); invoke();
  assert.equal(read(data).comments[0].body,markerHead+plain); assert.equal(readFileSync(bodyCopy,'utf8'),markerHead+plain);
}
console.log('PASS: a body with nothing unsafe is posted byte for byte');
// The finding text spells escapes; the ASCII-only field uses real ones.
const spelled=[`key ${esc('0085')} ok`,`${BS}${esc('0085')} twice`,`${esc('001b')}[8m${esc('000c')}`,`${esc('005c')}u0085 already`,esc('005c'),
  `${esc('D83D')}${esc('dc4d')}`,`${BS}${BS}${BS}${esc('2028')}`,`plain ${BS}d`];
const asciiField=`"ascii":"${['2014','00e9','000c','0022','0085','d83d','dc4d','005c'].map(esc).join('')}${BS}${esc('0075')}0085"`;
const unsafeRound=roundBody(JSON.stringify({...projection,spelled,[`name ${esc('0085')}`]:1},null,2).replace('{',`{\n  ${asciiField},`),
  `Finding ${esc('0085')} and \`${BS}${esc('001b')}\` in a table | ${esc('D83D')}${esc('dc4d')} |`);
const unsafeProjection=JSON.parse(fenceOf(unsafeRound));
reset({alterEscapes:true}); writeFileSync(bodyFile,unsafeRound); invoke();
d=read(data); const safeBody=d.comments[0].body;
assert.equal(d.posts,1); assert.ok(!unsafeForm.test(safeBody)); assert.deepEqual(JSON.parse(fenceOf(safeBody)),unsafeProjection);
assert.ok(safeBody.includes(`"key ${esc('005c')}u0085 ok"`)); assert.ok(safeBody.includes(JSON.stringify(`plain ${BS}d`)));
assert.ok(safeBody.startsWith(`${markerHead}Finding U+0085 and \`U+001B\` in a table | U+D83DU+DC4D |\n`));
assert.equal(JSON.parse(readFileSync(data+'.scans','utf8').trim()).body,safeBody);
assert.equal(readFileSync(bodyCopy,'utf8'),safeBody); assert.equal(read(state).actions[0].comment_auth.payload_digest,sha(safeBody));
assert.equal(read(run).evidence_comments[0].digest,`sha256:${sha(safeBody)}`);
invoke(); assert.equal(read(data).posts,1);
console.log('PASS: unsafe sequences in prose, a code span and the fence are encoded before scan, reservation and POST; the projection is identical');
// The size budget applies to the encoded bytes, which are the ones posted.
reset(); const nearBudget=roundBody({...projection,spelled:esc('0085').repeat(6500)}); writeFileSync(bodyFile,nearBudget);
assert.ok(Buffer.byteLength(markerHead+nearBudget)<60000); invoke(2,'60,000-byte single-comment budget'); nothingPublished();
console.log('PASS: the size budget is checked on the encoded body');

// The state an older poster left behind: raw bytes reserved and persisted.
const optionValue=(name)=>argv[argv.indexOf(name)+1];
const reserveRaw=(text)=>{
  command('bash',[monitor,'reserve','--state',state,'--event','evidence-issue-challenge-r1-s1','--action','comment','--expected-head',head,'--writer','feature-owner',
    '--active-state',active,'--run-id',runID,'--branch','test','--generation','1','--repo-root',repo,'--trusted-actor-id','12345',
    '--evidence-role',optionValue('--role'),'--evidence-finder',optionValue('--finder'),'--marker',markerHead.trimEnd(),'--payload-digest',sha(markerHead+text)]);
  writeFileSync(bodyCopy,markerHead+text);
};
const poster=join(assets,'post-evidence.sh');
const owned=(args,slate="test-slate",session="test-session")=>[...args,"--slate",slate,"--session",session];
const replace=(id,expected=0,needle='',{token=ownerToken,slate,session,args=noBodyArgs}={})=>{
  env.RUN_RECORD_OWNER_TOKEN=token;
  try { return invoke(expected,needle,poster,owned([...args,"--replace-comment",String(id)],slate,session)); }
  finally { delete env.RUN_RECORD_OWNER_TOKEN; }
};
const durable=()=>[run,state,bodyCopy].map((file)=>readFileSync(file,'utf8')).concat(JSON.stringify(read(data)));
const replacements=()=>read(run).interventions.filter((entry)=>entry.note.startsWith('evidence comment replacement: '));
const recovered=(id,expected)=>{
  d=read(data); const stored=d.comments.find((c)=>c.id===id).body;
  assert.equal(stored,expected); assert.equal(readFileSync(bodyCopy,'utf8'),expected);
  assert.equal(read(state).actions[0].state,'adopted'); assert.equal(read(state).actions[0].comment_auth.payload_digest,sha(expected));
  assert.equal(read(run).evidence_comments.length,1); assert.equal(read(run).evidence_comments[0].id,String(id));
  assert.equal(read(run).evidence_comments[0].digest,`sha256:${sha(expected)}`);
};
// Unaltered raw bytes from the older poster are adopted as they are.
reset({alterEscapes:true}); reserveRaw(unsafeRound); writeFileSync(bodyFile,unsafeRound);
d=read(data); d.comments=[{id:70,user:{id:12345,login:'writer'},body:markerHead+unsafeRound}]; put(data,d);
invoke(); recovered(70,markerHead+unsafeRound); assert.equal(read(data).posts,0);
console.log('PASS: a body an older poster persisted is accepted unchanged on a retry');
// Without the encoding the same body is altered and refused, which is what
// proves the encoding helps; it also leaves the run stuck, as on 2026-12-20.
const stuck=()=>{
  reset({alterEscapes:true}); reserveRaw(unsafeRound);
  const refusal=invoke(2,'comment candidate conflicts with reservation bindings: the stored body of comment 200 differs from the reserved body',poster,noBodyArgs);
  assert.notEqual(read(data).comments[0].body,markerHead+unsafeRound); assert.ok(read(data).comments[0].body.includes(`${BS}^E`));
  assert.equal(read(state).actions[0].state,'reserved'); assert.equal(read(run).evidence_comments.length,0);
  return refusal.stderr;
};
const refusal=stuck();
assert.ok(refusal.includes('--replace-comment 200 when the round is one comment; split evidence goes to the orchestrator')); assert.ok(!refusal.includes(ownerToken));
// The refusal's own last line is the recovery, run exactly as printed after
// the caller's marker and body files are gone.
const printed=refusal.trimEnd().split('\n').at(-1).trim();
rmSync(markerFile); rmSync(bodyFile,{force:true});
const asPrinted=()=>spawnSync(evidenceShell,['-c',printed],{env:{...env,RUN_RECORD_OWNER_TOKEN:ownerToken},cwd:tmp,encoding:'utf8'});
let recovery=asPrinted(); assert.equal(recovery.status,0,recovery.stderr); assert.equal(recovery.stdout.trim(),'200');
recovered(200,safeBody); assert.equal(read(data).posts,1); assert.equal(read(data).patches,1);
assert.deepEqual(read(data).endpoints,['repos/example/repo/issues/1/comments','repos/example/repo/issues/comments/200']);
assert.equal(replacements().length,1); assert.equal(replacements()[0].kind,'other');
assert.ok(replacements()[0].note.includes('comment 200, stored body sha256')&&replacements()[0].note.includes(' is to be replaced by sha256 ')&&replacements()[0].note.endsWith(sha(safeBody)));
const finished=durable(); recovery=asPrinted(); assert.equal(recovery.status,0,recovery.stderr); assert.deepEqual(durable(),finished);
console.log('PASS: the printed command recovers a stuck live run to a registered marker, records the replacement, and repeats as a no-op');
// An adopted or registered comment is never replaced, even after an edit.
put(markerFile,marker); d=read(data); d.comments[0].body+='edited'; put(data,d); let before=durable();
invoke(2,'already adopted, so it cannot be replaced',poster,noBodyArgs); assert.deepEqual(durable(),before);
writeFileSync(bodyFile,roundBody(projection,'Another text'));
replace(200,2,'already adopted or registered',{args:argv}); assert.deepEqual(durable(),before);
const unregisteredRun=read(run); unregisteredRun.evidence_comments=[]; unregisteredRun.evidence_registrations=[]; put(run,unregisteredRun); before=durable();
replace(200,2,'already adopted or registered',{args:argv}); assert.deepEqual(durable(),before);
// Refused before any write: another owner, session, slate or comment.
stuck(); d=read(data); d.comments.push({id:300,user:{id:999,login:'other'},body:markerHead+'x'},{id:301,user:{id:12345,login:'writer'},body:'unrelated'}); put(data,d);
before=durable();
for(const [id,needle,who] of [[200,'owner token does not match',{token:'0'.repeat(64)}],[200,'locked by session',{session:'other-session'}],
  [200,'owned by slate',{slate:'other-slate'}],[300,'is not this actor',{}],[301,'is not this actor',{}],[999,'is not this actor',{}],['x','must be a comment ID',{}]]) {
  replace(id,2,needle,who); assert.deepEqual(durable(),before,`${needle} left a write behind`);
}
invoke(2,'supplied together',poster,[...noBodyArgs,'--replace-comment','200']); assert.deepEqual(durable(),before);
reset(); replace(200,2,'no reservation',{args:argv}); assert.equal(read(state).actions.length,0);
console.log('PASS: replacement refuses an adopted or registered comment, a wrong owner, session, slate or comment, and a missing reservation');
// Any interrupted replacement is finished by the same call, recorded once.
for(const crash of ['before the edit','after the edit','before the reservation moved','before the copy was written']) {
  stuck(); const rawDigest=read(state).actions[0].comment_auth.payload_digest;
  d=read(data); d[crash==='after the edit'?'patchAmbiguous':'patchFailure']=true; put(data,d);
  replace(200,2,'Command failed'); assert.equal(replacements().length,1);
  d=read(data); d.patchAmbiguous=false; d.patchFailure=false; put(data,d);
  if(crash==='before the copy was written') writeFileSync(bodyCopy,markerHead+unsafeRound);
  if(crash==='before the reservation moved'||crash==='before the copy was written') { const s=read(state); s.actions[0].comment_auth.payload_digest=rawDigest; put(state,s); }
  replace(200); recovered(200,safeBody); assert.equal(replacements().length,1,crash); assert.equal(read(data).posts,1);
}
console.log('PASS: a replacement interrupted at any step is finished by the same call and recorded once');
// An alteration the encoding cannot foresee: the owner words it another way.
reset({alterText:['a fragile phrase','an altered phrase']}); writeFileSync(bodyFile,roundBody({...projection,note:'a fragile phrase'}));
invoke(2,'--replace-comment 200'); replace(200,2,'adding --body-file');
const reworded=roundBody({...projection,note:'a sturdy phrase'}); writeFileSync(bodyFile,reworded);
replace(200,0,'',{args:argv}); recovered(200,markerHead+reworded); assert.equal(read(data).posts,1); assert.equal(replacements().length,2);
console.log('PASS: the owner recovers from any other alteration with a reworded body');

// Challenge round 1 (harmon-devkit#2531): the edges of a replacement.
// A landed edit is adopted only while the registry still trusts the actor.
const distrusted=(()=>{
  const blob=execFileSync('git',['-C',repo,'hash-object','-w','--stdin'],{env,encoding:'utf8',input:JSON.stringify({trusted_orchestrator_actor_ids:[999]})}).trim();
  const tree=execFileSync('git',['-C',repo,'mktree'],{env,encoding:'utf8',input:`100644 blob ${blob}\tagent-registry.json\n`}).trim();
  return command('git',['-C',repo,'commit-tree',tree,'-p',head,'-m','distrust the actor']);
})();
stuck(); d=read(data); d.patchAmbiguous=true; put(data,d); replace(200,2,'Command failed');
d=read(data); d.patchAmbiguous=false; put(data,d); assert.equal(d.comments[0].body,safeBody); before=durable();
command('git',['-C',repo,'update-ref','refs/remotes/origin/main',distrusted]);
try { replace(200,2,'not trusted by the governing registry revision'); }
finally { command('git',['-C',repo,'update-ref','refs/remotes/origin/main',head]); }
assert.deepEqual(durable(),before); replace(200); recovered(200,safeBody);
console.log('PASS: a landed edit is adopted only after the current allowlist is checked again');
// A comment that still matches its reservation is adopted, never rewritten.
reset({ambiguous:true}); invoke(2,'Command failed'); d=read(data); d.ambiguous=false; put(data,d); before=durable();
writeFileSync(bodyFile,roundBody(projection,'Another text'));
replace(200,2,'comment 200 is intact',{args:argv}); assert.deepEqual(durable(),before);
invoke(0,'',poster,noBodyArgs); recovered(200,body);
console.log('PASS: an intact comment is refused for replacement and adopted by the ordinary command');
// A comment registered for another round is not edited, whatever its first
// line says now.
stuck(); const elsewhere=read(run), otherMarker={...marker,stage:'verify'};
const otherContent={id:'200',author_actor_id:12345,login:'writer',payload_digest:`sha256:${'1'.repeat(64)}`,marker:otherMarker,registered_at:at};
elsewhere.evidence_registrations=[{seq:0,prev_digest:'genesis',digest:sha(canon({...otherContent,prev_digest:'genesis'})),...otherContent}];
elsewhere.evidence_comments=[{id:'200',author_actor_id:12345,login:'writer',digest:otherContent.payload_digest,marker:otherMarker}];
put(run,elsewhere); before=durable();
replace(200,2,'already adopted or registered'); assert.deepEqual(durable(),before);
console.log('PASS: a comment registered under another marker is never replaced');
// Raw bytes an older poster reserved without a copy are used as they are.
reset(); reserveRaw(unsafeRound); rmSync(bodyCopy); writeFileSync(bodyFile,unsafeRound);
invoke(); recovered(200,markerHead+unsafeRound);
console.log('PASS: a reservation without a copy accepts the exact raw bytes it names');
// Two physical copies of the tools: one whose monitor dies when the digest
// moves, one whose provenance guard only reports how it was called.
const variant=(name,file,edit)=>{
  const root=join(tmp,name); mkdirSync(root);
  for(const skill of ['review','orchestrate','dev-flow-support']) cpSync(join(assets,'../..',skill),join(root,skill),{recursive:true});
  writeFileSync(join(root,file),edit(readFileSync(join(root,file),'utf8')));
  return join(root,'review/assets/post-evidence.sh');
};
const replaceWith=(helper,expected,needle,args)=>{
  env.RUN_RECORD_OWNER_TOKEN=ownerToken;
  try { return invoke(expected,needle,helper,owned([...args,'--replace-comment','200'])); } finally { delete env.RUN_RECORD_OWNER_TOKEN; }
};
const crashing=variant('crashing-monitor','orchestrate/assets/dev-flow-monitor.sh',(text)=>text.replace('set -euo pipefail\n',
  `set -euo pipefail\ncase " $* " in *' --replaces-digest '*) echo 'fixture crash' >&2; exit 9 ;; esac\n`));
reset({alterText:['a fragile phrase','an altered phrase']}); writeFileSync(bodyFile,roundBody({...projection,note:'a fragile phrase'}));
invoke(2,'--replace-comment 200'); writeFileSync(bodyFile,reworded);
replaceWith(crashing,2,'fixture crash',argv); assert.equal(read(data).patches??0,0); rmSync(bodyFile);
replace(200); recovered(200,markerHead+reworded); assert.equal(replacements().length,1);
console.log('PASS: a reworded replacement that stops before the digest moves is resumed without its body file');
const guardLog=join(tmp,'guard.log');
const reporting=variant('reporting-guard','review/assets/prove-retained-origin.mjs',()=>`import {appendFileSync} from 'node:fs';
export async function validatePublicationProvenance({reservedReplay,verifierRef}) { appendFileSync(${JSON.stringify(guardLog)},JSON.stringify([reservedReplay,verifierRef])+'\\n'); }
`);
const guardCalls=()=>{ const calls=readFileSync(guardLog,'utf8').trim().split('\n').map((line)=>JSON.parse(line)); rmSync(guardLog); return calls; };
stuck(); writeFileSync(bodyFile,reworded);
replaceWith(reporting,0,'',[...argv,'--verifier-ref',head]); assert.deepEqual(guardCalls(),[[false,head]]);
invoke(0,'',reporting,noBodyArgs); assert.deepEqual(guardCalls(),[[true,null]]);
stuck(); replaceWith(reporting,0,'',noBodyArgs); assert.deepEqual(guardCalls(),[[true,null]]);
console.log('PASS: a newly supplied replacement is validated as a new publication; the held bytes replay');

// Review round 1 (harmon-devkit#2531). A cancelled workflow accepts no
// replacement, also when the cancellation lands after the first check.
// The directive writer checks the instruction's head against the run's branch.
command('git',['-C',repo,'branch','test',head]);
const cancelRun=()=>command('node',[runWriter,'directive','--slate','test-slate','--session','test-session','--owner-token',ownerToken,'--run-id',runID,
  '--kind','cancel-workflow','--actor','maintainer','--source','fixture','--instruction','cancel this run','--head',head]);
const commandCwd=process.cwd(); process.chdir(repo);
stuck(); cancelRun(); before=durable();
replace(200,2,'the workflow was cancelled by'); assert.deepEqual(durable(),before);
const cancelledRun=readFileSync(run,'utf8');
stuck(); before=durable(); d=read(data); d.runDuringFetch=[run,cancelledRun]; put(data,d);
replace(200,2,'the workflow was cancelled by');
assert.equal(readFileSync(run,'utf8'),cancelledRun); assert.deepEqual(durable().slice(1,3),before.slice(1,3)); assert.equal(read(data).patches??0,0);
reset(); cancelRun(); invoke(); assert.equal(read(run).evidence_comments.length,1);
process.chdir(commandCwd);
command('git',['-C',repo,'branch','-q','-D','test']);
console.log('PASS: a cancelled run refuses a replacement before any write and under the run mutex; its ordinary publication is unchanged');
// No slate owns the run: nobody can replace, so no command is printed. A
// known slate whose lock is free keeps the command.
const ownerFile=join(dirname(run),'owner-slate'), slateLock=join(repo,'.git/dev-flow-v2/locks/test-slate.json');
stuck(); rmSync(ownerFile);
const ownerless=invoke(2,`No slate owns run ${runID}, so no owner can replace the comment; the orchestrator has to decide`,poster,noBodyArgs);
assert.ok(ownerless.stderr.includes('The stored body of comment 200 differs')); assert.ok(!/SLATE|SESSION|--slate/.test(ownerless.stderr));
writeFileSync(ownerFile,'test-slate\n'); const savedLock=readFileSync(slateLock,'utf8'); rmSync(slateLock);
invoke(2,'--slate test-slate --session SESSION',poster,noBodyArgs); writeFileSync(slateLock,savedLock);
console.log('PASS: a run no slate owns gets no replacement command; a slate without a lock holder keeps it');

// A control character JSON can spell only in the unsafe form, in a finding
// that is already receipted: nothing is left behind and the round is not stuck.
const controlPass=join(dirname(run),'passes/challenge-r1-codex.json'), controlAdjudication=join(dirname(run),'adjudications/challenge-r1.json');
const controlVerification=join(dirname(run),'verification.challenge.json');
const savedPass=readFileSync(controlPass,'utf8'), savedAdjudication=readFileSync(controlAdjudication,'utf8');
const finding={id:'challenge-r1-codex-adversarial-1',path:'agent-registry.json',line:1,class:'correctness',provenance:'original',fingerprint:'new',priority:'P2',
  recommended_disposition:'defer',evidence:`prints ${String.fromCharCode(0x1b)}[8m raw`};
const controlEnvelope=JSON.parse(savedPass); controlEnvelope.payload.findings=[finding]; controlEnvelope.payload.counts.P2=1; put(controlPass,controlEnvelope);
put(controlAdjudication,{...JSON.parse(savedAdjudication),adjudications:[{finding_id:finding.id,reviewer_priority:'P2',adjudicated_priority:'P2',
  disposition:'defer',reason:'fixture',evidence:'fixture',override:null}]});
put(controlVerification,{stage:'challenge',rounds:[],diagnostics:[],verified_findings:[{id:finding.id,provenance_status:'verified',verified_provenance:'original',
  fingerprint_status:'verified',verified_fingerprint:'new'}]});
const withEvidence=(evidence,extra={})=>roundBody({...projection,passes:[{payload:{findings:[{...finding,evidence}]}}],...extra});
reset({alterEscapes:true}); writeFileSync(bodyFile,withEvidence(finding.evidence));
const blocked=invoke(2,`character U+001B in finding ${finding.id} (passes[0].payload.findings[0].evidence)`);
assert.ok(blocked.stderr.includes('Supply the body with that character written as U+001B')); assert.ok(!blocked.stderr.includes('--redact-narrative'));
nothingPublished(); assert.ok(!existsSync(data+'.scans'));
writeFileSync(bodyFile,withEvidence(finding.evidence.replace(String.fromCharCode(0x1b),'U+001B'))); invoke();
assert.equal(read(data).posts,1); assert.equal(read(run).evidence_comments.length,1);
reset(); writeFileSync(bodyFile,withEvidence('fine',{recovery:{verifier_commit:head,note:String.fromCharCode(1)}}));
const blockedRecovery=invoke(2,'character U+0001 in the projection (recovery.note)'); nothingPublished();
assert.ok(blockedRecovery.stderr.includes('If that field is narrative text, prepare this recovery round again with --redact-narrative; a field redaction keeps, such as a file path, blocks the round')); assert.ok(!blockedRecovery.stderr.includes('Supply the body'));
reset(); writeFileSync(bodyFile,withEvidence(`half ${String.fromCharCode(0xd83d)} pair`)); invoke(2,`character U+D83D in finding ${finding.id}`); nothingPublished();
reset({alterEscapes:true}); reserveRaw(withEvidence(`spelled ${esc('0085')}`)); invoke(2,'--replace-comment 200',poster,noBodyArgs); before=durable();
writeFileSync(bodyFile,withEvidence(finding.evidence)); const blockedReplacement=replace(200,2,'the existing reservation is unchanged',{args:argv});
assert.ok(!blockedReplacement.stderr.includes('nothing was reserved')); assert.deepEqual(durable(),before);
writeFileSync(controlPass,savedPass); writeFileSync(controlAdjudication,savedAdjudication); rmSync(controlVerification);
console.log('PASS: a character JSON cannot carry safely refuses before the reservation, names the way out, and the corrected body publishes in the same run');
// The named round must exist locally before any publication reservation.
reset(); put(markerFile,{...marker,round:2});
writeFileSync(bodyFile,`\`\`\`json\n${JSON.stringify({...projection,round:2})}\n\`\`\`\n`);
invoke(2,'round challenge-r2 has no retained adjudication'); assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
const passFile=join(dirname(run),'passes/challenge-r1-codex.json');
const retainedPass=readFileSync(passFile,'utf8');
reset(); rmSync(passFile); invoke(2,'no retained pass with a run receipt');
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0); writeFileSync(passFile,retainedPass);
reset(); const unreceipted=read(run); unreceipted.receipts=unreceipted.receipts.filter((r)=>r.kind!=='pass'); put(run,unreceipted);
invoke(2,'no retained pass with a run receipt'); assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
const adjudicationFile=join(dirname(run),'adjudications/challenge-r1.json');
const retainedAdjudication=readFileSync(adjudicationFile,'utf8');
reset(); put(adjudicationFile,{...read(adjudicationFile),round:0}); invoke(2,'validation');
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0); writeFileSync(adjudicationFile,retainedAdjudication);
reset(); put(adjudicationFile,{...read(adjudicationFile),round:2}); invoke(2,'round evidence binding mismatch');
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0); writeFileSync(adjudicationFile,retainedAdjudication);
console.log('PASS: a round-1-only run refuses round 2; invalid or misbound adjudications and absent/unreceipted passes refuse before reserve or POST');
// All retained heads must equal the projection and the requested head.
const otherHead='b'.repeat(40);
reset(); const headBArgs=[...argv]; headBArgs[headBArgs.indexOf('--head')+1]=otherHead;
writeFileSync(bodyFile,`\`\`\`json\n${JSON.stringify({...projection,reviewed_head:otherHead})}\n\`\`\`\n`);
const oldRound=invoke(2,'adjudication head '+head,join(assets,'post-evidence.sh'),headBArgs);
assert.ok(oldRound.stderr.includes('expected --head '+otherHead));
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
// A matching first pass cannot hide a mismatched later receipted pass.
reset(); const secondPass=join(dirname(run),'passes/challenge-r1-second.json');
put(secondPass,{...read(passFile),head:otherHead});
const twoPasses=read(run); twoPasses.receipts.push({kind:'pass',file:'challenge-r1-second'}); put(run,twoPasses);
const divergentPass=invoke(2,'challenge-r1-second.json head '+otherHead);
assert.ok(divergentPass.stderr.includes('expected --head '+head));
assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0); rmSync(secondPass);
invoke(2,'challenge-r1-second.json head missing'); assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
console.log('PASS: head-A round cannot publish as head B; every receipted pass must share the adjudication/projection head before reserve or POST');

reset(); writeFileSync(bodyFile,summary.replace(head,'0'.repeat(40))); invoke(2,'round evidence binding mismatch');
for(const field of ['passes']) {
  reset(); const incomplete={...projection}; delete incomplete[field];
  writeFileSync(bodyFile,`\`\`\`json\n${JSON.stringify(incomplete)}\n\`\`\`\n`);
  invoke(2,'projection requires'); assert.equal(read(state).actions.length,0); assert.equal(read(data).posts,0);
}
reset(); writeFileSync(bodyFile,'x'.repeat(60001)+summary); invoke(2,'60,000-byte single-comment budget');
reset({fetchFailure:true}); invoke(2,'Command failed'); assert.equal(read(data).posts,0);
reset({fullPages:true}); invoke(2,'bounded destination read'); assert.equal(read(data).posts,0);
console.log('PASS: invalid marker/payload, oversized comment, failed and incomplete fetch never post');
reset(); invoke(); record=read(run); record.evidence_comments[0].digest='sha256:'+'0'.repeat(64); put(run,record); invoke(2,'validation'); assert.equal(read(data).posts,1);
reset(); invoke(); const changed=read(markerFile); changed.round=2; put(markerFile,changed); invoke(2,'round challenge-r2 has no retained adjudication');
console.log('PASS: invalid run registration and changed projection refuse');
// Consumer layout, no repository-root runtime dependencies; source sibling
// assets are copied physically, like sync:skills' flattened package tree.
const consumer=join(tmp,'consumer'); mkdirSync(consumer);
for(const name of ['review','orchestrate','dev-flow-support']) cpSync(join(assets,'../..',name),join(consumer,name),{recursive:true});
reset(); invoke(0,'',join(consumer,'review/assets/post-evidence.sh'));
console.log('PASS: helper runs with only flattened vendored sibling packages');
// Exercise the actual supported integration lifecycle, rather than adding a
// pass receipt or evidence marker to a fixture by hand. The cap-zero policy
// keeps this publication/readiness test independent of a paid review service;
// non-null cycle authentication has its own transport-stub regressions.
const fixtureWriter = (args, token, expected=0) => {
  const result=spawnSync('node',[runWriter,...args,'--session','test-session',...(token ? ['--owner-token',token] : [])],
    {env,cwd:repo,encoding:'utf8'});
  assert.equal(result.status,expected,result.stderr || result.stdout);
  return result;
};
fixtureWriter(['close','--slate','test-slate','--run-id',runID,'--outcome','abandoned','--exit','publication fixture complete'],ownerToken);
// An ended run keeps its evidence as it is, even with the owner's token.
const endedState=read(state); endedState.actions[0].state='reserved'; delete endedState.actions[0].postcondition; put(state,endedState);
const endedBefore=durable(); replace(200,2,'run already ended with outcome abandoned'); assert.deepEqual(durable(),endedBefore);
console.log('PASS: replacement refuses a terminal run');
fixtureWriter(['lock','release','--slate','test-slate'],ownerToken);
const sourceRoot=join(assets,'../../../../..');
const registry=read(join(sourceRoot,'agent-registry.json'));
registry.trusted_orchestrator_actor_ids=[12345];
put(join(repo,'agent-registry.json'),registry);
const policyText=readFileSync(join(repo,'.devflow.toml'),'utf8').replace(
  /(\[rounds\.standard\]\n)([\s\S]*?)(?=\n\[|$)/,
  (_,heading,table)=>heading+table.replace(/^(challenge|review|integration)\s*=\s*\d+/gm,'$1 = 0'));
writeFileSync(join(repo,'.devflow.toml'),policyText);
command('git',['-C',repo,'add','agent-registry.json','.devflow.toml']);
command('git',['-C',repo,'commit','-qm','test: cap-zero fixture policy']);
const integrationBase=command('git',['-C',repo,'rev-parse','HEAD']);
command('git',['-C',repo,'update-ref','refs/remotes/origin/main',integrationBase]);
command('git',['-C',repo,'switch','-qc','integration-e2e']);
command('git',['-C',repo,'commit','--allow-empty','-qm','test: integration change']);
const integrationHead=command('git',['-C',repo,'rev-parse','HEAD']);
const resolved=spawnSync('node',[join(sourceRoot,'ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs'),
  'resolve','--policy',join(repo,'.devflow.toml'),'--registry',join(repo,'agent-registry.json'),
  '--taskfile-dir',taskfileRoot,'--json'],{env,cwd:repo,encoding:'utf8'});
assert.equal(resolved.status,0,resolved.stderr || resolved.stdout);
const resolvedFile=join(tmp,'integration-policy.json');
writeFileSync(resolvedFile,resolved.stdout);
assert.equal(JSON.parse(resolved.stdout).rounds.integration,0);
const integrationID='run-1-integration-e2e';
const integrationSlate=`solo-${integrationID}`;
const integrationToken=fixtureWriter(['lock','acquire','--slate',integrationSlate,'--issues','1']).stdout.trim();
fixtureWriter(['solo-init','--run-id',integrationID,'--issue','1','--title','Integration evidence fixture',
  '--url','https://github.com/example/repo/issues/1','--branch','integration-e2e','--base',integrationBase,
  '--policy',resolvedFile,'--actor-id','12345','--strategy-source','default_strategy'],integrationToken);
const integrationDir=join(repo,'.git/dev-flow-v2/runs',integrationID);
const integrationRun=join(integrationDir,'run.json');
const iw=(args)=>fixtureWriter([...args,'--slate',integrationSlate,'--run-id',integrationID],integrationToken);
iw(['transition','--stage','claim']);
iw(['transition','--stage','implement','--exit','claimed']);
iw(['transition','--stage','verify','--exit','implemented']);
iw(['transition','--stage','security','--exit','disabled confidence stages under fixture policy']);
iw(['transition','--stage','integration','--exit','security clean']);
iw(['bind-pr','--number','493','--url','https://github.com/example/repo/pull/493']);
const integrationActive=command('bash',[monitor,'active-path','--branch','integration-e2e','--repo-root',repo]);
command('bash',[monitor,'activate','--active-state',integrationActive,'--run-id',integrationID,'--branch','integration-e2e',
  '--expected-predecessor','absent','--expected-generation','0','--registry-revision',integrationBase,
  '--writer','feature-owner','--repo-root',repo]);
const integrationState=command('bash',[monitor,'state-path','--run-id',integrationID,'--repo-root',repo]);
const produced=new Date().toISOString();
const integrator={schema:2,role:'integrator',status:'completed',head:integrationHead,produced_at:produced,
  producer:{harness:'codex-cli',model:'fixture-model',tier:'economy'},run:{run_id:integrationID,initiated_by:'human'},
  payload:{checks:[{name:'verify',bucket:'pass',run_id:'1',required:true}],codex_cycle:null,integration_round:1,
    findings:[],unanswered_thread_roots:[],settled_at:produced,verdict:'clean',applied_dispositions:[]}};
const integrationSource=join(tmp,'integration-source.json');
put(integrationSource,integrator);
iw(['receipt','--pass',integrationSource]);
const integrationPass=join(integrationDir,'passes/integration-r1-integrator.json');
const integrationAdjudication=join(tmp,'integration-adjudication.json');
put(integrationAdjudication,{schema:2,run_id:integrationID,stage:'integration',round:1,reviewed_head:integrationHead,adjudications:[]});
iw(['adjudicate','--file',integrationAdjudication]);
assert.deepEqual(read(integrationRun).receipts.at(-1),{kind:'pass',file:'integration-r1-integrator'});
assert.equal(readFileSync(integrationPass,'utf8'),readFileSync(integrationSource,'utf8'));

// Fault injection recreates the real legacy recovery shape: immutable pass
// and adjudication exist, but the previous runtime could not receipt an
// integrator. The supported writer must recover without rewriting either.
const orphanRecord=read(integrationRun);
orphanRecord.receipts=orphanRecord.receipts.filter((entry)=>entry.file!=='integration-r1-integrator');
put(integrationRun,orphanRecord);
const actualAdjudication=join(integrationDir,'adjudications/integration-r1.json');
const producerBytes=readFileSync(integrationPass);
const adjudicationBytes=readFileSync(actualAdjudication);
iw(['receipt','--pass',integrationSource]);
assert.deepEqual(readFileSync(integrationPass),producerBytes);
assert.deepEqual(readFileSync(actualAdjudication),adjudicationBytes);
assert.equal(read(integrationRun).receipts.filter((entry)=>entry.file==='integration-r1-integrator').length,1);

const integrationMarker={run_id:integrationID,stage:'integration',round:1,sequence:1,destination:'issue'};
const integrationMarkerFile=join(tmp,'integration-marker.json');
const integrationBodyFile=join(tmp,'integration-summary.md');
put(integrationMarkerFile,integrationMarker);
writeFileSync(integrationBodyFile,`Integration evidence\n\n\`\`\`json\n${JSON.stringify({run_id:integrationID,stage:'integration',round:1,
  reviewed_head:integrationHead,passes:[integrator],adjudication:read(actualAdjudication)})}\n\`\`\`\n`);
// The gate also requires the run's rendered policy disclosure (harmon-devkit#1474).
const disclosure=command('bash',[join(assets,'../../dev-flow-support/assets/render-dev-flow.sh'),'policy-disclosure','--record',integrationDir]).trim();
const prBody=`Integration fixture.\n\n## Deferred findings\n\nNone.\n\n<!-- dev-flow:begin:policy-disclosure -->\n${disclosure}\n<!-- dev-flow:end:policy-disclosure -->\n`;
put(data,{integration:true,monitor:integrationState,head:integrationHead,base:integrationBase,
  assetBase:command('git',['-C',sourceRoot,'rev-parse','HEAD']),registryRevision:integrationBase,registry,
  prBody,posts:0,comments:[],login:'writer'});
const readiness=join(assets,'../../integrate/assets/readiness-gate.sh');
const gateArgs=['check','--repo','example/repo','--pr','493','--head',integrationHead,'--record',integrationDir,
  '--integrator-result',integrationPass,'--integration-cap','0','--remediation-cap','4'];
const beforePublication=spawnSync('bash',[readiness,...gateArgs],{env,cwd:repo,encoding:'utf8'});
assert.equal(beforePublication.status,1,beforePublication.stderr || beforePublication.stdout);
assert.equal(JSON.parse(beforePublication.stdout).condition,'evidence-marker-missing');
const publishArgs=['--repo','example/repo','--repo-root',repo,'--run',integrationRun,'--branch','integration-e2e',
  '--generation','1','--active-state',integrationActive,'--head',integrationHead,'--actor-id','12345',
  '--role','integrator','--finder','integrator','--issue','1','--marker-file',integrationMarkerFile,
  '--body-file',integrationBodyFile,'--scratch-dir',tmp];
invoke(0,'',join(assets,'post-evidence.sh'),publishArgs);
assert.equal(read(data).posts,1);
assert.equal(read(integrationRun).evidence_registrations.length,1);
assert.deepEqual(read(integrationRun).evidence_comments[0].marker,integrationMarker);
const posted=read(data).comments[0].body;
assert.equal(read(integrationRun).evidence_comments[0].digest,`sha256:${sha(posted)}`);
const afterPublication=spawnSync('bash',[readiness,...gateArgs],{env,cwd:repo,encoding:'utf8'});
assert.equal(afterPublication.status,0,afterPublication.stderr || afterPublication.stdout);
const ready=JSON.parse(afterPublication.stdout);
assert.equal(ready.condition,'ready');
assert.ok(ready.fingerprint);
iw(['promote','--head',integrationHead,'--fingerprint',ready.fingerprint,'--gate',(put(join(tmp,'ready-pass.json'),ready),join(tmp,'ready-pass.json'))]);
const terminal=spawnSync('node',[join(assets,'../../dev-flow-support/assets/validate-result-schemas.mjs'),
  'run',integrationRun,'--receipts',integrationRun,'--adjudication',actualAdjudication],{env,encoding:'utf8'});
assert.equal(terminal.status,0,terminal.stderr);
assert.equal(read(integrationRun).outcome,'ready-for-review');
fixtureWriter(['lock','release','--slate',integrationSlate],integrationToken);
console.log('PASS: supported integrator receipt/adjudication and orphan recovery preserve bytes; authenticated issue publication unblocks actual readiness and terminal validation');

// Noncanonical planned run IDs (harmon-devkit#1405): authoritative destination
// resolution from owner-slate + latest validated plan (current or retained lane),
// cross-checked against repo, issue, branch and run, with no stale plan scans
// and no silent fallback on conflicts.
const chainDigest=(content,prev)=>sha(canon({...content,prev_digest:prev}));
const planPolicyFixture={rigor:'standard',rigor_source:'default_rigor',
  caps:{challenge:2,review:2,integration:0,remediation:4,min_rounds:1,wall_clock_min:1440},
  breadth:{max_agent_runs:4,max_parallel_agents:2},strategy:'default',strategy_source:'default_strategy',
  role_tiers:{orchestrator:'frontier',implementer:'standard',challenger:'standard',reviewer:'standard',integrator:'economy'},
  operator_pins:[]};
const writePlan=(slate,planRevisions)=>{
  const planFile=join(repo,'.git/dev-flow-v2/slates',slate,'plan.json');
  mkdirSync(dirname(planFile),{recursive:true});
  let prev='genesis';
  const revisions=planRevisions.map((plan,seq)=>{
    const content={seq,at:`2026-08-20T09:0${seq}:00Z`,reason:`fixture rev ${seq}`,plan};
    const digest=chainDigest(content,prev);
    const rev={...content,prev_digest:prev,digest};
    prev=digest;
    return rev;
  });
  put(planFile,{schema:1,slate_id:slate,revisions});
  return planFile;
};
const setupRunFixture=({runId,branchName,ownerSlate,issueNum,stage='challenge',targetRepo='example/repo',foreignRoot=null})=>{
  const rState=command('bash',[monitor,'state-path','--run-id',runId,'--repo-root',repo]);
  const rDir=dirname(rState);
  const rActive=command('bash',[monitor,'active-path','--branch',branchName,'--repo-root',repo]);
  rmSync(rDir,{recursive:true,force:true});
  rmSync(rActive,{force:true});
  mkdirSync(join(rDir,'adjudications'),{recursive:true});
  mkdirSync(join(rDir,'passes'),{recursive:true});
  const admissionSlate=ownerSlate&&/^[A-Za-z0-9._-]+$/.test(ownerSlate)&&ownerSlate!=='.'&&ownerSlate!=='..'?ownerSlate:'fixture-temp';
  writeFileSync(join(rDir,'owner-slate'),`${admissionSlate}\n`);
  const rRun=join(rDir,'run.json');
  const rBase={schema:2,run_id:runId,initiated_by:'human',started_at:at,
    dispatch_admission:{slate:admissionSlate,working:1,in_flight:1,at},
    stage_transitions:['kickoff','claim','plan','implement','verify',stage].map((s,i)=>({stage:s,entered_at:at,...(i<5?{exit:'complete'}:{})})),
    receipts:[{kind:'transition',stage,entered_at:at},{kind:'pass',file:`${stage}-r1-codex`}],interventions:[],outcome:null,pr:null,
    evidence_comments:[],evidence_registrations:[],pr_bindings:[],outcome_transitions:[],settlements:[],promotion:null};
  put(rRun,rBase);
  command('bash',[monitor,'activate','--active-state',rActive,'--run-id',runId,'--branch',branchName,
    '--expected-predecessor','absent','--expected-generation','0','--registry-revision',integrationBase,
    '--writer','feature-owner','--repo-root',repo]);
  if(ownerSlate===null) rmSync(join(rDir,'owner-slate'),{force:true});
  else if(ownerSlate!==admissionSlate) writeFileSync(join(rDir,'owner-slate'),`${ownerSlate}\n`);
  if(foreignRoot!==null) {
    put(join(rDir,'branch.json'),{version:1,run_id:runId,branch:branchName,repo:targetRepo,repo_root:foreignRoot});
  }
  put(join(rDir,`adjudications/${stage}-r1.json`),{schema:2,run_id:runId,stage,round:1,reviewed_head:integrationHead,adjudications:[]});
  put(join(rDir,`passes/${stage}-r1-codex.json`),{schema:2,role:stage==='challenge'?'challenger':'reviewer',status:'completed',head:integrationHead,produced_at:at,
    producer:{harness:'codex-adversarial',model:'fixture-model',tier:'local'},run:{run_id:runId,initiated_by:'human'},
    payload:{stage,round:1,reviewed_head:integrationHead,finder:'codex-adversarial',findings:[],counts:{P0:0,P1:0,P2:0,P3:0}}});
  const mFile=join(tmp,`marker-${runId}.json`);
  const bFile=join(tmp,`body-${runId}.md`);
  const mObj={run_id:runId,stage,round:1,sequence:1,destination:'issue'};
  const pObj={run_id:runId,stage,round:1,reviewed_head:integrationHead,passes:[{payload:{findings:[]}}]};
  const sText=`Synthetic round evidence\n\n\`\`\`json\n${JSON.stringify(pObj,null,2)}\n\`\`\`\n`;
  put(mFile,mObj);
  writeFileSync(bFile,sText);
  const fullBody=`<!-- dev-flow-v2-evidence: ${JSON.stringify(mObj)} -->\n\n${sText}`;
  const argsFor=({repoArg=targetRepo,issueArg=String(issueNum),branchArg=branchName,withBody=true}={})=>[
    '--repo',repoArg,'--repo-root',repo,'--run',rRun,'--branch',branchArg,'--generation','1',
    '--active-state',rActive,'--head',integrationHead,'--actor-id','12345','--role','challenger',
    '--finder','codex','--issue',issueArg,'--marker-file',mFile,...(withBody?['--body-file',bFile]:[]),'--scratch-dir',tmp];
  const resetGh=(extra={})=>{
    rmSync(data+'.posts',{force:true});
    rmSync(data+'.scans',{force:true});
    rmSync(join(rDir,`evidence-issue-${stage}-r1-s1.body.md`),{force:true});
    put(rRun,rBase);
    put(rState,{version:1,cursor:null,actions:[]});
    put(data,{monitor:rState,head:integrationHead,posts:0,comments:[],endpoints:[],login:'writer',...extra});
  };
  return {rDir,rRun,rState,rActive,mFile,bFile,fullBody,argsFor,resetGh};
};

// 1. Noncanonical current lane publishes, replays idempotently, and survives ambiguous POST recovery.
const ncSlate='slate-noncanon-158';
writePlan(ncSlate,[{
  repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
  dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
  issues:[{number:158,title:'Synthetic issue 158',url:'https://github.com/example/repo/issues/158',verdict:'valid',candidate_files:['**'],blocked_by:[]}],
  overlaps:[],
  lanes:[{lane:'lane-158',issue:158,branch:'noncanon-158',run_id:'fx-158-r1',fence:['**'],expansions:[]}],
}]);
const nc1=setupRunFixture({runId:'fx-158-r1',branchName:'noncanon-158',ownerSlate:ncSlate,issueNum:158});
nc1.resetGh();
invoke(0,'',join(assets,'post-evidence.sh'),nc1.argsFor());
assert.equal(read(data).posts,1);
assert.deepEqual(read(data).endpoints,['repos/example/repo/issues/158/comments']);
assert.equal(read(data).comments[0].body,nc1.fullBody);
assert.equal(read(nc1.rRun).evidence_registrations.length,1);
const nc1Recorded=readFileSync(nc1.rRun,'utf8');
invoke(0,'',join(assets,'post-evidence.sh'),nc1.argsFor());
assert.equal(read(data).posts,1,'idempotent replay must not re-post');
assert.equal(readFileSync(nc1.rRun,'utf8'),nc1Recorded);
// Crash recovery without --body-file on noncanonical run.
nc1.resetGh({ambiguous:true});
invoke(2,'Command failed',join(assets,'post-evidence.sh'),nc1.argsFor());
assert.equal(read(data).posts,1);
assert.equal(read(nc1.rRun).evidence_comments.length,0);
// Wrong destination on reserved noncanonical replay refuses before POST and preserves persisted body.
invoke(2,'issue does not match',join(assets,'post-evidence.sh'),nc1.argsFor({issueArg:'159',withBody:false}));
invoke(2,'repository does not match',join(assets,'post-evidence.sh'),nc1.argsFor({repoArg:'example/other',withBody:false}));
assert.equal(read(data).posts,1);
d=read(data); d.ambiguous=false; put(data,d);
invoke(0,'',join(assets,'post-evidence.sh'),nc1.argsFor({withBody:false}));
assert.equal(read(data).posts,1);
assert.equal(read(nc1.rRun).evidence_comments.length,1);
console.log('PASS: noncanonical owned current lane publishes, replays idempotently, and recovers without re-posting');

// 2. Noncanonical retained lane publishes cleanly.
const retSlate='slate-noncanon-retained';
writePlan(retSlate,[{
  repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
  dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
  issues:[{number:158,title:'Synthetic retained 158',url:'https://github.com/example/repo/issues/158',verdict:'handed-off',pr:501,candidate_files:['**'],blocked_by:[]}],
  merge_queue:[{issue:158,pr:501}],
  overlaps:[],lanes:[],
  retained_lanes:[{lane:{lane:'lane-158',issue:158,branch:'noncanon-retained-158',run_id:'fx-158-r2',fence:['**'],expansions:[]},policy:planPolicyFixture,state:'working'}],
}]);
const ncRet=setupRunFixture({runId:'fx-158-r2',branchName:'noncanon-retained-158',ownerSlate:retSlate,issueNum:158});
ncRet.resetGh();
invoke(0,'',join(assets,'post-evidence.sh'),ncRet.argsFor());
assert.equal(read(data).posts,1);
assert.deepEqual(read(data).endpoints,['repos/example/repo/issues/158/comments']);
assert.equal(read(ncRet.rRun).evidence_registrations.length,1);
console.log('PASS: noncanonical owned retained lane publishes to its bound issue');

// 3. Noncanonical foreign-repository lane publishes to foreign repo and refuses conductor repo.
const foreignRepo=join(tmp,'foreign-repo');
mkdirSync(foreignRepo);
command('git',['init','-q','-b','main',foreignRepo]);
command('git',['-C',foreignRepo,'config','user.name','Test']);
command('git',['-C',foreignRepo,'config','user.email','test@example.invalid']);
command('git',['-C',foreignRepo,'config','commit.gpgsign','false']);
writeFileSync(join(foreignRepo,'README.md'),'foreign\n');
command('git',['-C',foreignRepo,'add','README.md']);
command('git',['-C',foreignRepo,'commit','-qm','initial foreign']);
command('git',['-C',foreignRepo,'remote','add','origin','https://github.com/example/foreign']);
const foreignBase=command('git',['-C',foreignRepo,'rev-parse','HEAD']);
const foreignSlate='slate-noncanon-foreign';
writePlan(foreignSlate,[{
  repo:'example/repo',base_sha:integrationBase,
  repository_bases:[{repo:'example/foreign',base_sha:foreignBase}],
  policy:planPolicyFixture,
  dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
  issues:[{repo:'example/foreign',number:210,title:'Synthetic foreign 210',url:'https://github.com/example/foreign/issues/210',verdict:'valid',candidate_files:['**'],blocked_by:[]}],
  overlaps:[],
  lanes:[{lane:'foreign-210',repo:'example/foreign',base_sha:foreignBase,issue:210,branch:'noncanon-foreign-210',run_id:'fx-210-r1',fence:['**'],expansions:[]}],
}]);
const ncForeign=setupRunFixture({runId:'fx-210-r1',branchName:'noncanon-foreign-210',ownerSlate:foreignSlate,issueNum:210,targetRepo:'example/foreign',foreignRoot:foreignRepo});
ncForeign.resetGh();
invoke(2,'repository does not match',join(assets,'post-evidence.sh'),ncForeign.argsFor({repoArg:'example/repo'}));
assert.equal(read(data).posts,0); assert.equal(read(ncForeign.rState).actions.length,0);
invoke(0,'',join(assets,'post-evidence.sh'),ncForeign.argsFor({repoArg:'example/foreign'}));
assert.equal(read(data).posts,1);
assert.deepEqual(read(data).endpoints,['repos/example/foreign/issues/210/comments']);
console.log('PASS: noncanonical foreign lane publishes to bound foreign repository and refuses wrong repository');

// 4. Wrong destination & unbound/stale/malformed refusals on noncanonical runs leave zero side effects.
nc1.resetGh();
for(const [label,args,needle] of [
  ['wrong issue',nc1.argsFor({issueArg:'159'}),'issue does not match'],
  ['wrong repo',nc1.argsFor({repoArg:'example/other'}),'repository does not match'],
  ['wrong branch',nc1.argsFor({branchArg:'wrong-branch'}),'branch'],
]) {
  invoke(2,needle,join(assets,'post-evidence.sh'),args);
  assert.equal(read(data).posts,0,`${label}: must not post`);
  assert.equal(read(nc1.rState).actions.length,0,`${label}: must not reserve`);
  assert.ok(!existsSync(join(nc1.rDir,'evidence-issue-challenge-r1-s1.body.md')),`${label}: must not persist body`);
}
// Unbound: missing owner-slate.
const ncNoOwner=setupRunFixture({runId:'fx-301-r1',branchName:'noncanon-no-owner',ownerSlate:null,issueNum:301});
ncNoOwner.resetGh();
invoke(2,'owner',join(assets,'post-evidence.sh'),ncNoOwner.argsFor());
assert.equal(read(data).posts,0); assert.equal(read(ncNoOwner.rState).actions.length,0);
// Unbound: malformed owner-slate.
const ncBadOwner=setupRunFixture({runId:'fx-302-r1',branchName:'noncanon-bad-owner',ownerSlate:'../escape',issueNum:302});
ncBadOwner.resetGh();
invoke(2,'owner',join(assets,'post-evidence.sh'),ncBadOwner.argsFor());
assert.equal(read(data).posts,0); assert.equal(read(ncBadOwner.rState).actions.length,0);
// Unbound: missing plan.json for owner.
const ncNoPlan=setupRunFixture({runId:'fx-303-r1',branchName:'noncanon-no-plan',ownerSlate:'slate-missing-plan',issueNum:303});
ncNoPlan.resetGh();
invoke(2,'plan',join(assets,'post-evidence.sh'),ncNoPlan.argsFor());
assert.equal(read(data).posts,0); assert.equal(read(ncNoPlan.rState).actions.length,0);
// Unbound: tampered/malformed plan.json.
const badPlanSlate='slate-tampered-plan';
const badPlanFile=writePlan(badPlanSlate,[{
  repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
  dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
  issues:[{number:304,title:'Synthetic 304',url:'https://github.com/example/repo/issues/304',verdict:'valid',candidate_files:['**'],blocked_by:[]}],
  overlaps:[],lanes:[{lane:'lane-304',issue:304,branch:'noncanon-bad-plan',run_id:'fx-304-r1',fence:['**'],expansions:[]}],
}]);
const tamperedPlan=read(badPlanFile); tamperedPlan.revisions[0].digest='0'.repeat(64); put(badPlanFile,tamperedPlan);
const ncBadPlan=setupRunFixture({runId:'fx-304-r1',branchName:'noncanon-bad-plan',ownerSlate:badPlanSlate,issueNum:304});
ncBadPlan.resetGh();
invoke(2,'validation',join(assets,'post-evidence.sh'),ncBadPlan.argsFor());
assert.equal(read(data).posts,0); assert.equal(read(ncBadPlan.rState).actions.length,0);
// Stale plan revision only (present in rev 0, removed in rev 1): must refuse, never scan stale revisions.
const staleSlate='slate-stale-plan';
writePlan(staleSlate,[
  {repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
    dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
    issues:[
      {number:305,title:'Synthetic 305',url:'https://github.com/example/repo/issues/305',verdict:'valid',candidate_files:['a.txt'],blocked_by:[]},
      {number:306,title:'Synthetic 306',url:'https://github.com/example/repo/issues/306',verdict:'valid',candidate_files:['b.txt'],blocked_by:[]},
    ],
    overlaps:[],
    lanes:[{lane:'lane-305',issue:305,branch:'noncanon-stale-305',run_id:'fx-305-r1',fence:['a.txt'],expansions:[]}]},
  {repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
    dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
    issues:[
      {number:305,title:'Synthetic 305',url:'https://github.com/example/repo/issues/305',verdict:'done',candidate_files:[],blocked_by:[]},
      {number:306,title:'Synthetic 306',url:'https://github.com/example/repo/issues/306',verdict:'valid',candidate_files:['b.txt'],blocked_by:[]},
    ],
    overlaps:[],
    lanes:[{lane:'lane-306',issue:306,branch:'noncanon-306',run_id:'fx-306-r1',fence:['b.txt'],expansions:[]}]},
]);
const ncStale=setupRunFixture({runId:'fx-305-r1',branchName:'noncanon-stale-305',ownerSlate:staleSlate,issueNum:305});
ncStale.resetGh();
invoke(2,'latest validated plan',join(assets,'post-evidence.sh'),ncStale.argsFor());
assert.equal(read(data).posts,0); assert.equal(read(ncStale.rState).actions.length,0);
// Conflicting branch between branch.json and latest validated plan.
const branchConflictSlate='slate-branch-conflict';
writePlan(branchConflictSlate,[{
  repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
  dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
  issues:[{number:307,title:'Synthetic 307',url:'https://github.com/example/repo/issues/307',verdict:'valid',candidate_files:['**'],blocked_by:[]}],
  overlaps:[],lanes:[{lane:'lane-307',issue:307,branch:'planned-branch-307',run_id:'fx-307-r1',fence:['**'],expansions:[]}],
}]);
const ncBranchConflict=setupRunFixture({runId:'fx-307-r1',branchName:'actual-branch-307',ownerSlate:branchConflictSlate,issueNum:307});
ncBranchConflict.resetGh();
invoke(2,'branch',join(assets,'post-evidence.sh'),ncBranchConflict.argsFor());
assert.equal(read(data).posts,0); assert.equal(read(ncBranchConflict.rState).actions.length,0);
// Canonical run ID conflicting with its owning validated plan must refuse, never silently fall back.
const canonConflictSlate='slate-canon-conflict';
writePlan(canonConflictSlate,[{
  repo:'example/repo',base_sha:integrationBase,policy:planPolicyFixture,
  dispatcher:{kind:'interactive',parallel_cap:2,foreman_max_parallel:null},
  issues:[{number:2,title:'Synthetic 2',url:'https://github.com/example/repo/issues/2',verdict:'valid',candidate_files:['**'],blocked_by:[]}],
  overlaps:[],lanes:[{lane:'lane-2',issue:2,branch:'canon-conflict-branch',run_id:'run-1-conflict-test',fence:['**'],expansions:[]}],
}]);
const canonConflict=setupRunFixture({runId:'run-1-conflict-test',branchName:'canon-conflict-branch',ownerSlate:canonConflictSlate,issueNum:1});
canonConflict.resetGh();
invoke(2,'conflicts with planned lane',join(assets,'post-evidence.sh'),canonConflict.argsFor({issueArg:'1'}));
assert.equal(read(data).posts,0); assert.equal(read(canonConflict.rState).actions.length,0);
console.log('PASS: wrong destinations, unbound/stale/malformed plans, and canonical-vs-plan conflicts refuse before reserve or POST with zero side effects');

// Trusted-closure retained-round recovery bound to evidence publication (harmon-devkit#2549):
// - AC 3 / Invariants 4 & 5: ordinary publication from a single checkout unchanged
//   (solo-run, clean-round, earlier-round-while-later-round-awaits-adjudication,
//   unusable verification refusal even with usable verdict)
// - Invariant 11: recovery comment MUST be the JSON fence alone (prose / round-table refused)
// - Invariant 9: reserved recovery comment replays cleanly after default branch advances
// - AC 6: fixture modelled on run-2024-record-unlisted-models challenge round 2 publishes cleanly
// - #2520: a round whose repeat of a fixed finding is not proven publishes with the claim corrected
{
  const shiftWriter=join(consumer,'dev-flow-support/assets/run-record.mjs');
  const shiftRecorder=join(consumer,'review/assets/record-pass.sh');
  const shiftProver=join(consumer,'review/assets/prove-retained-origin.mjs');
  const shiftPoster=join(consumer,'review/assets/post-evidence.sh');
  const shiftExit=join(consumer,'dev-flow-support/assets/legacy-dev-flow-exit.mjs');
  const legacyEngineBytes=(()=>{
    for(const [rev,expected] of [
      ['81c94bb9','4c5b4ed318afe5bdf89155eac7e01601093bd22b1f9487d29864e28edcdf257f'],
      ['a3d1b0e7','c144e71fe2e150e678a9e4d36e9430b8d3f872438553c021901bc0f03842979a'],
    ]) {
      const r=spawnSync('git',['-C',taskfileRoot,'cat-file','blob',`${rev}:ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs`],{env,encoding:'buffer',maxBuffer:16*1024*1024});
      if(r.status===0 && createHash('sha256').update(r.stdout).digest('hex')===expected) { writeFileSync(shiftExit,r.stdout); return r.stdout; }
    }
    const shim=Buffer.from(
      `#!/usr/bin/env node\nimport { spawnSync } from 'node:child_process';\nimport { dirname, join } from 'node:path';\nimport { fileURLToPath } from 'node:url';\nimport { readFileSync } from 'node:fs';\nconst here=dirname(fileURLToPath(import.meta.url));\nconst r=spawnSync(process.execPath,[join(here,'dev-flow-exit.mjs'),...process.argv.slice(2)],{encoding:'utf8',maxBuffer:32*1024*1024});\nif(r.stderr) process.stderr.write(r.stderr);\nif([0,20,21,22,25].includes(r.status)&&process.argv.includes('--json')&&process.argv.includes('--history')) {\n  const doc=JSON.parse(r.stdout),hist=JSON.parse(readFileSync(process.argv[process.argv.indexOf('--history')+1],'utf8')),runDir=process.argv[process.argv.indexOf('--run')+1];\n  const run=JSON.parse(readFileSync(join(runDir,'run.json'),'utf8')),byId=new Map();\n  for(const rc of (run.receipts||[]).filter((e)=>e.kind==='pass')) { const p=JSON.parse(readFileSync(join(runDir,'passes',rc.file+'.json'),'utf8')); for(const f of p.payload?.findings||[]) byId.set(f.id,{...f,stage:p.payload.stage,round:p.payload.round}); }\n  const mark=(e)=>{ const f=byId.get(e.id); if(!f||!Number.isInteger(f.line)) return e; const named=byId.get((f.fingerprint||'').split(':')[1]); if(named&&named.stage!==f.stage) e={...e,fingerprint_status:'unverified',verified_fingerprint:f.fingerprint}; const hit=hist.some((h)=>h.round<f.round&&h.path===f.path&&[...(h.added_lines||[]),...(h.deleted_lines||[])].some((l)=>l<=f.line)); return hit?{...e,provenance_status:'unverified',verified_provenance:f.provenance}:e; };\n  if(Array.isArray(doc.verified_findings)) doc.verified_findings=doc.verified_findings.map(mark);\n  if(Array.isArray(doc.rounds)) doc.rounds=doc.rounds.map((rd)=>({...rd,findings:(rd.findings||[]).map(mark)}));\n  process.stdout.write(JSON.stringify(doc,null,2)+'\\n');\n} else { process.stdout.write(r.stdout||''); }\nprocess.exitCode=r.status??1;\n`,
      'utf8',
    );
    writeFileSync(shiftExit,shim);
    return shim;
  })();
  void legacyEngineBytes;

  // Build an offline trusted tool repository with a real bare `origin` remote.
  const pubToolBare=join(tmp,'pub-tools-origin.git'), pubToolRepo=join(tmp,'pub-tools-repo');
  mkdirSync(pubToolBare); command('git',['init','-q','--bare','-b','main',pubToolBare]);
  mkdirSync(pubToolRepo);
  const ptg=(...a)=>command('git',['-C',pubToolRepo,...a]);
  ptg('init','-q','-b','main'); ptg('config','user.name','Test'); ptg('config','user.email','test@example.invalid'); ptg('config','commit.gpgsign','false');
  cpSync(join(sourceRoot,'ai/skills/universal/dev-flow-support/assets'),join(pubToolRepo,'ai/skills/universal/dev-flow-support/assets'),{recursive:true});
  cpSync(join(sourceRoot,'ai/skills/universal/review/assets'),join(pubToolRepo,'ai/skills/universal/review/assets'),{recursive:true});
  ptg('add','.'); ptg('commit','-qm','v1 pub trusted closure');
  const pubToolV1=ptg('rev-parse','HEAD');
  ptg('tag','-a','v0.91.0','-m','release v0.91.0');
  const ptPc=join(pubToolRepo,'ai/skills/universal/review/assets/policy-contract.json');
  writeFileSync(ptPc,`${readFileSync(ptPc,'utf8')}\n`);
  ptg('add','.'); ptg('commit','-qm','v2 pub trusted closure');
  const pubToolV2=ptg('rev-parse','HEAD');
  ptg('remote','add','origin',pubToolBare);
  ptg('push','-q','origin','main','refs/tags/v0.91.0');

  // AC 3 / Invariants 4 & 5: Ordinary publication from a SINGLE checkout (solo-run, clean-round,
  // and earlier round published while a later round awaits adjudication).
  {
    const soloRepo=join(tmp,'single-checkout-solo');
    mkdirSync(soloRepo);
    const slg=(...a)=>command('git',['-C',soloRepo,...a]);
    slg('init','-q','-b','main'); slg('config','user.name','Test'); slg('config','user.email','test@example.invalid'); slg('config','commit.gpgsign','false');
    put(join(soloRepo,'agent-registry.json'),registry);
    const reviewOnlyToml=readFileSync(join(sourceRoot,'.devflow.toml'),'utf8').replace(/(\[rounds\.thorough\][^[]*?challenge\s*=\s*)\d+/,'$10');
    writeFileSync(join(soloRepo,'.devflow.toml'),reviewOnlyToml);
    cpSync(join(sourceRoot,'.gitleaks.toml'),join(soloRepo,'.gitleaks.toml'));
    cpSync(join(sourceRoot,'ai/skills/universal/dev-flow-support'),join(soloRepo,'.agents/skills/dev-flow-support'),{recursive:true});
    cpSync(join(sourceRoot,'ai/skills/universal/orchestrate'),join(soloRepo,'.agents/skills/orchestrate'),{recursive:true});
    cpSync(join(sourceRoot,'ai/skills/universal/review'),join(soloRepo,'.agents/skills/review'),{recursive:true});
    slg('add','.'); slg('commit','-qm','solo base');
    const soloBase=slg('rev-parse','HEAD');
    // Unreachable origin URL proves ordinary single-checkout publication never fetches origin.
    slg('remote','add','origin','https://github.com/example/repo');
    slg('update-ref','refs/remotes/origin/main',soloBase);
    slg('symbolic-ref','refs/remotes/origin/HEAD','refs/remotes/origin/main');
    slg('switch','-qc','feat-solo-single');
    writeFileSync(join(soloRepo,'app.mjs'),'export const v = 1;\n');
    slg('add','app.mjs'); slg('commit','-qm','feat: solo change');
    const soloHead=slg('rev-parse','HEAD');

    const soloSupport=join(soloRepo,'.agents/skills/dev-flow-support/assets');
    const soloPoster=join(soloRepo,'.agents/skills/review/assets/post-evidence.sh');
    const soloRecorder=join(soloRepo,'.agents/skills/review/assets/record-pass.sh');
    const soloWriter=join(soloSupport,'run-record.mjs');
    const soloMon=join(soloRepo,'.agents/skills/orchestrate/assets/dev-flow-monitor.sh');
    const soloPolRes=spawnSync('node',[join(soloSupport,'devflow-policy.mjs'),'resolve','--policy',join(soloRepo,'.devflow.toml'),
      '--registry',join(soloRepo,'agent-registry.json'),'--taskfile-dir',taskfileRoot,'--rigor','thorough','--json'],{env,cwd:soloRepo,encoding:'utf8'});
    assert.ok([0,3].includes(soloPolRes.status),soloPolRes.stderr);
    const soloPolFile=join(tmp,'solo-pol.json'); writeFileSync(soloPolFile,soloPolRes.stdout);
    const soloFinder=JSON.parse(soloPolRes.stdout).stages.review.finders[0];

    const soloRunId='run-1-solo-single', soloSlate=`solo-${soloRunId}`;
    const slw=(a,t)=>execFileSync('node',[soloWriter,...a,'--session','solo-session',...(t?['--owner-token',t]:[])],{env,cwd:soloRepo,encoding:'utf8'}).trim();
    const soloToken=slw(['lock','acquire','--slate',soloSlate,'--issues','1']);
    const soloIdent=JSON.parse(slw(['solo-init','--run-id',soloRunId,'--issue','1','--title','Solo single',
      '--url','https://github.com/example/repo/issues/1','--branch','feat-solo-single','--base',soloBase,
      '--policy',soloPolFile,'--actor-id','12345','--strategy-source','default_strategy'],soloToken));
    const soloDir=soloIdent.record_directory, soloRunFile=join(soloDir,'run.json');
    const soloState=command('bash',[soloMon,'state-path','--run-id',soloRunId,'--repo-root',soloRepo]);
    slw(['transition','--slate',soloSlate,'--run-id',soloRunId,'--stage','claim'],soloToken);
    for(const st of ['implement','verify','review']) slw(['transition','--slate',soloSlate,'--run-id',soloRunId,'--stage',st,'--exit','done'],soloToken);

    // 1) Solo-run fixture with a verified finding (prose + fence allowed on ordinary publication).
    const sf1={id:`review-r1-${soloFinder}-1`,path:'app.mjs',line:1,class:'hardening',provenance:'original',fingerprint:'new',priority:'P2',recommended_disposition:'defer',evidence:'solo finding'};
    const sp1=join(tmp,'solo-r1.pass.json'), sa1=join(tmp,'solo-r1.adj.json');
    put(sp1,{schema:2,role:'reviewer',status:'completed',head:soloHead,produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),
      producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:soloRunId,initiated_by:'human'},
      payload:{stage:'review',round:1,reviewed_head:soloHead,finder:soloFinder,slot:soloFinder,findings:[sf1],counts:{P0:0,P1:0,P2:1,P3:0}}});
    put(sa1,{schema:2,run_id:soloRunId,stage:'review',round:1,reviewed_head:soloHead,
      adjudications:[{finding_id:sf1.id,reviewer_priority:'P2',adjudicated_priority:'P2',disposition:'defer',reason:'ok',evidence:'ok',override:null}]});
    const sr1=spawnSync(evidenceShell,[soloRecorder,'--repo-root',soloRepo,'--slate',soloSlate,'--session','solo-session','--run-id',soloRunId,'--pass',sp1,'--head',soloHead,'--policy',join(soloRepo,'.devflow.toml'),'--adjudication',sa1],{cwd:soloRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:soloToken},encoding:'utf8'});
    assert.equal(sr1.status,0,sr1.stdout+sr1.stderr);
    const sm1=join(tmp,'solo-m1.json'), sb1=join(tmp,'solo-b1.md');
    put(sm1,{run_id:soloRunId,stage:'review',round:1,sequence:1,destination:'issue'});
    writeFileSync(sb1,`Solo round 1\n\n\`\`\`json\n${JSON.stringify({
      run_id:soloRunId,stage:'review',round:1,reviewed_head:soloHead,
      passes:[read(join(soloDir,'passes',`review-r1-${soloFinder}.json`))],
      adjudication:read(join(soloDir,'adjudications/review-r1.json')),
      exit:read(join(soloDir,'verdict.json')),
      findingAttributions:[{id:sf1.id,provenance:'original',provenance_status:'verified',fingerprint:'new',fingerprint_status:'verified'}],
    },null,2)}\n\`\`\`\n`);
    put(soloState,{version:1,cursor:null,actions:[]});
    put(data,{monitor:soloState,head:soloHead,posts:0,comments:[],nextId:200,endpoints:[],login:'writer'});
    const soloPubArgs=(bodyArg=sb1)=>[
      '--repo','example/repo','--repo-root',soloRepo,'--run',soloRunFile,'--branch','feat-solo-single',
      '--generation',String(soloIdent.generation),'--active-state',soloIdent.active_state_path,'--head',soloHead,
      '--actor-id','12345','--role','reviewer','--finder',soloFinder,'--issue','1',
      '--marker-file',sm1,'--body-file',bodyArg,'--scratch-dir',tmp];
    invoke(0,'',soloPoster,soloPubArgs());
    assert.equal(read(data).posts,1);

    // Invariant 5 controls on ordinary publication through post-evidence.sh:
    {
      const savedSoloVerdict=readFileSync(join(soloDir,'verdict.json'));
      const savedSoloVer=readFileSync(join(soloDir,'verification.review.json'));
      const savedSoloRun=readFileSync(soloRunFile);
      const savedSoloState=readFileSync(soloState);
      const resetSoloCheck=()=>{
        rmSync(join(soloDir,'evidence-issue-review-r1-s1.body.md'),{force:true});
        writeFileSync(soloRunFile,savedSoloRun);
        writeFileSync(join(soloDir,'verdict.json'),savedSoloVerdict);
        writeFileSync(join(soloDir,'verification.review.json'),savedSoloVer);
        put(soloState,{version:1,cursor:null,actions:[]});
        put(data,{monitor:soloState,head:soloHead,posts:0,comments:[],nextId:205,endpoints:[],login:'writer'});
      };
      // (a) Existing unusable verification.review.json refuses EVEN WHEN verdict.json is usable!
      resetSoloCheck();
      const badSoloVer=read(join(soloDir,'verification.review.json'));
      badSoloVer.diagnostics=[{level:'reject',reason:'corrupt verification'}];
      put(join(soloDir,'verification.review.json'),badSoloVer);
      invoke(2,'governing verification.review.json is unusable',soloPoster,soloPubArgs());
      assert.equal(read(data).posts,0); assert.equal(read(soloState).actions.length,0);
      // (b) Disagreement between usable verdict.json and verification.review.json refuses.
      resetSoloCheck();
      const badSoloVerdict=read(join(soloDir,'verdict.json'));
      badSoloVerdict.verified_findings[0].provenance_status='corrected';
      put(join(soloDir,'verdict.json'),badSoloVerdict);
      invoke(2,'disagree',soloPoster,soloPubArgs());
      assert.equal(read(data).posts,0); assert.equal(read(soloState).actions.length,0);
      // (c) Indeterminate same-stage verdict.json refuses on ordinary path for BOTH target round (1) and later round (2).
      for(const indetRound of [1, 2]) {
        resetSoloCheck();
        put(join(soloDir,'verdict.json'),{stage:'review',round:indetRound,reviewed_head:soloHead,outcome:'indeterminate',action:'escalate',reason:`failed round ${indetRound}`});
        invoke(2,'unusable',soloPoster,soloPubArgs());
        assert.equal(read(data).posts,0); assert.equal(read(soloState).actions.length,0);
      }
      // (d) Indeterminate same-stage verdict.json with NO verification.review.json refuses.
      resetSoloCheck();
      rmSync(join(soloDir,'verification.review.json'));
      put(join(soloDir,'verdict.json'),{stage:'review',round:1,reviewed_head:soloHead,outcome:'indeterminate',action:'escalate',reason:'failed verification'});
      const sb1NoExit=join(tmp,'solo-b1-no-exit.md');
      writeFileSync(sb1NoExit,`Solo round 1\n\n\`\`\`json\n${JSON.stringify({
        run_id:soloRunId,stage:'review',round:1,reviewed_head:soloHead,
        passes:[read(join(soloDir,'passes',`review-r1-${soloFinder}.json`))],
        adjudication:read(join(soloDir,'adjudications/review-r1.json')),
      },null,2)}\n\`\`\`\n`);
      invoke(2,'unusable',soloPoster,soloPubArgs(sb1NoExit));
      assert.equal(read(data).posts,0); assert.equal(read(soloState).actions.length,0);
      // Restore intact state.
      writeFileSync(join(soloDir,'verdict.json'),savedSoloVerdict);
      writeFileSync(join(soloDir,'verification.review.json'),savedSoloVer);
      writeFileSync(soloRunFile,savedSoloRun);
      writeFileSync(soloState,savedSoloState);
    }

    // 2) Earlier round published while later round awaits adjudication (`verdict.json` has `outcome: 'verification'`),
    //    followed by 3) clean-round fixture (zero findings).
    const sp2=join(tmp,'solo-r2.pass.json'), sa2=join(tmp,'solo-r2.adj.json');
    put(sp2,{schema:2,role:'reviewer',status:'completed',head:soloHead,produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),
      producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:soloRunId,initiated_by:'human'},
      payload:{stage:'review',round:2,reviewed_head:soloHead,finder:soloFinder,slot:soloFinder,findings:[],counts:{P0:0,P1:0,P2:0,P3:0}}});
    put(sa2,{schema:2,run_id:soloRunId,stage:'review',round:2,reviewed_head:soloHead,adjudications:[]});
    const sr2Pre=spawnSync(evidenceShell,[soloRecorder,'--repo-root',soloRepo,'--slate',soloSlate,'--session','solo-session','--run-id',soloRunId,'--pass',sp2,'--head',soloHead,'--policy',join(soloRepo,'.devflow.toml')],{cwd:soloRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:soloToken},encoding:'utf8'});
    assert.equal(sr2Pre.status,23,sr2Pre.stdout+sr2Pre.stderr);
    assert.equal(read(join(soloDir,'verdict.json')).outcome,'verification');
    {
      const savedRunPre=readFileSync(soloRunFile);
      const savedStatePre=readFileSync(soloState);
      rmSync(join(soloDir,'evidence-issue-review-r1-s1.body.md'),{force:true});
      const rPre=read(soloRunFile); rPre.evidence_comments=[]; rPre.evidence_registrations=[]; put(soloRunFile,rPre);
      put(soloState,{version:1,cursor:null,actions:[]});
      put(data,{monitor:soloState,head:soloHead,posts:0,comments:[],nextId:206,endpoints:[],login:'writer'});
      invoke(0,'',soloPoster,soloPubArgs());
      assert.equal(read(data).posts,1);
      writeFileSync(soloRunFile,savedRunPre);
      writeFileSync(soloState,savedStatePre);
      rmSync(join(soloDir,'evidence-issue-review-r1-s1.body.md'),{force:true});
    }
    const sr2=spawnSync(evidenceShell,[soloRecorder,'--repo-root',soloRepo,'--slate',soloSlate,'--session','solo-session','--run-id',soloRunId,'--pass',sp2,'--head',soloHead,'--policy',join(soloRepo,'.devflow.toml'),'--adjudication',sa2],{cwd:soloRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:soloToken},encoding:'utf8'});
    assert.equal(sr2.status,20,sr2.stdout+sr2.stderr);
    const sm2=join(tmp,'solo-m2.json'), sb2=join(tmp,'solo-b2.md');
    put(sm2,{run_id:soloRunId,stage:'review',round:2,sequence:1,destination:'issue'});
    writeFileSync(sb2,`Solo clean round 2\n\n\`\`\`json\n${JSON.stringify({
      run_id:soloRunId,stage:'review',round:2,reviewed_head:soloHead,
      passes:[read(join(soloDir,'passes',`review-r2-${soloFinder}.json`))],
      adjudication:read(join(soloDir,'adjudications/review-r2.json')),
      exit:read(join(soloDir,'verdict.json')),
      findingAttributions:[],
    },null,2)}\n\`\`\`\n`);
    put(data,{monitor:soloState,head:soloHead,posts:0,comments:[],nextId:201,endpoints:[],login:'writer'});
    invoke(0,'',soloPoster,[
      '--repo','example/repo','--repo-root',soloRepo,'--run',soloRunFile,'--branch','feat-solo-single',
      '--generation',String(soloIdent.generation),'--active-state',soloIdent.active_state_path,'--head',soloHead,
      '--actor-id','12345','--role','reviewer','--finder',soloFinder,'--issue','1',
      '--marker-file',sm2,'--body-file',sb2,'--scratch-dir',tmp]);
    assert.equal(read(data).posts,1);
    console.log('PASS (AC 3 / Invariants 4 & 5): ordinary single-checkout publication unchanged (solo-run, clean-round, verification-only window, unusable verification refusal)');
  }

  // Recovery publication bound to post-evidence.sh (fence-alone enforcement, tamper/exit/pin-downgrade/redaction/indeterminate).
  const shiftRepo=join(tmp,'shift-pub-repo');
  mkdirSync(shiftRepo);
  const sg=(...a)=>command('git',['-C',shiftRepo,...a]);
  sg('init','-q','-b','main'); sg('config','user.name','Test'); sg('config','user.email','test@example.invalid'); sg('config','commit.gpgsign','false');
  put(join(shiftRepo,'agent-registry.json'),registry);
  const reviewOnlyToml=readFileSync(join(sourceRoot,'.devflow.toml'),'utf8').replace(/(\[rounds\.thorough\][^[]*?challenge\s*=\s*)\d+/,'$10');
  writeFileSync(join(shiftRepo,'.devflow.toml'),reviewOnlyToml);
  cpSync(join(sourceRoot,'.gitleaks.toml'),join(shiftRepo,'.gitleaks.toml'));
  sg('add','.'); sg('commit','-qm','base');
  const shiftBase=sg('rev-parse','HEAD');
  sg('remote','add','origin','https://github.com/example/repo');
  sg('update-ref','refs/remotes/origin/main',shiftBase);
  sg('symbolic-ref','refs/remotes/origin/HEAD','refs/remotes/origin/main');
  sg('switch','-qc','fix-shift-pub');

  const block=[
    'function shiftPub_ctx(ctx, key) {\n',
    '  const clean = String(key ?? "").trim();\n',
    '  if (!clean) return { ok: false };\n',
    '  const salt = ctx.offset ^ 0x13579bdf;\n',
    '  const hash = clean.length * 17 + salt;\n',
    '  const target = ctx.table.get(clean) ?? hash;\n',
    '  if (target < 0) return { ok: false };\n',
    '  return { ok: true, value: target };\n',
    '}\n',
  ];
  const mk=(p,n)=>Array.from({length:n},(_,i)=>`const ${p}_${i+1} = ${i+1};\n`);
  const pre1=mk('a',10), tail1=mk('z',6);
  writeFileSync(join(shiftRepo,'shifted.mjs'),[...pre1,...block,'const adj = "v1";\n',...tail1].join(''));
  sg('add','shifted.mjs'); sg('commit','-qm','H1');
  const sh1=sg('rev-parse','HEAD');

  const polRes=spawnSync('node',[join(sourceRoot,'ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs'),
    'resolve','--policy',join(shiftRepo,'.devflow.toml'),'--registry',join(shiftRepo,'agent-registry.json'),
    '--taskfile-dir',taskfileRoot,'--rigor','thorough','--json'],{env,cwd:shiftRepo,encoding:'utf8'});
  assert.ok([0,3].includes(polRes.status),polRes.stderr||polRes.stdout);
  const shiftPolFile=join(tmp,'shift-pol.json'); writeFileSync(shiftPolFile,polRes.stdout);
  const shiftFinder=JSON.parse(polRes.stdout).stages.review.finders[0];

  const shiftRunId='run-1-shift-pub', shiftSlate=`solo-${shiftRunId}`;
  const sw=(a,t)=>execFileSync('node',[shiftWriter,...a,'--session','shift-session',...(t?['--owner-token',t]:[])],{env,cwd:shiftRepo,encoding:'utf8'}).trim();
  const shiftToken=sw(['lock','acquire','--slate',shiftSlate,'--issues','1']);
  const shiftIdent=JSON.parse(sw(['solo-init','--run-id',shiftRunId,'--issue','1','--title','Shift pub',
    '--url','https://github.com/example/repo/issues/1','--branch','fix-shift-pub','--base',shiftBase,
    '--policy',shiftPolFile,'--actor-id','12345','--strategy-source','default_strategy'],shiftToken));
  const shiftDir=shiftIdent.record_directory, shiftRunFile=join(shiftDir,'run.json');
  const shiftState=command('bash',[monitor,'state-path','--run-id',shiftRunId,'--repo-root',shiftRepo]);
  sw(['transition','--slate',shiftSlate,'--run-id',shiftRunId,'--stage','claim'],shiftToken);
  for(const st of ['implement','verify','review']) sw(['transition','--slate',shiftSlate,'--run-id',shiftRunId,'--stage',st,'--exit','done'],shiftToken);

  const rec=(rNum,rHead,findings,disp)=>{
    const pf=disp===null?join(shiftDir,'passes',`review-r${rNum}-${shiftFinder}.json`):join(tmp,`sp-r${rNum}.pass.json`), af=join(tmp,`sp-r${rNum}.adj.json`);
    if(disp!==null) {
      put(pf,{schema:2,role:'reviewer',status:'completed',head:rHead,produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),
        producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:shiftRunId,initiated_by:'human'},
        payload:{stage:'review',round:rNum,reviewed_head:rHead,finder:shiftFinder,slot:shiftFinder,findings,
          counts:{P0:0,P1:findings.filter((f)=>f.priority==='P1').length,P2:findings.filter((f)=>f.priority==='P2').length,P3:0}}});
    }
    const a=['--repo-root',shiftRepo,'--slate',shiftSlate,'--session','shift-session','--run-id',shiftRunId,'--pass',pf,'--head',rHead,'--policy',join(shiftRepo,'.devflow.toml'),'--exit-engine',shiftExit];
    if(disp!==null) {
      put(af,{schema:2,run_id:shiftRunId,stage:'review',round:rNum,reviewed_head:rHead,
        adjudications:findings.map((f)=>({finding_id:f.id,reviewer_priority:f.priority,adjudicated_priority:f.priority,disposition:disp,reason:'fixture',evidence:'fixture',override:null}))});
      a.push('--adjudication',af);
    }
    const r=spawnSync(evidenceShell,[shiftRecorder,...a],{cwd:shiftRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:shiftToken},encoding:'utf8'});
    assert.ok([0,20].includes(r.status),r.stdout+r.stderr);
  };

  rec(1,sh1,[{id:`review-r1-${shiftFinder}-1`,path:'shifted.mjs',line:2,class:'correctness',provenance:'original',fingerprint:'new',priority:'P1',recommended_disposition:'fix',evidence:'r1'}],'fix');
  const pre2=[...pre1.slice(0,2),...mk('r1fix',6),...pre1.slice(2)];
  writeFileSync(join(shiftRepo,'shifted.mjs'),[...pre2,...block,'const adj = "v2-changed";\n',...tail1].join(''));
  sg('add','shifted.mjs'); sg('commit','-qm','fix: +6 above and adjacent line edit');
  const sh2=sg('rev-parse','HEAD');
  const inertMarker='INERT_PUBLIC_REDACTION_MARKER_2549';
  const sr2f={id:`review-r2-${shiftFinder}-1`,path:'shifted.mjs',line:22,class:'hardening',provenance:'original',fingerprint:'new',priority:'P1',recommended_disposition:'fix',evidence:`shifted original ${inertMarker}`};
  {
    const pf=join(tmp,'sp-r2-red.pass.json'), af=join(tmp,'sp-r2-red.adj.json');
    put(pf,{schema:2,role:'reviewer',status:'completed',head:sh2,produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),
      producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:shiftRunId,initiated_by:'human'},
      payload:{stage:'review',round:2,reviewed_head:sh2,finder:shiftFinder,slot:shiftFinder,findings:[sr2f],counts:{P0:0,P1:1,P2:0,P3:0}}});
    put(af,{schema:2,run_id:shiftRunId,stage:'review',round:2,reviewed_head:sh2,
      adjudications:[{finding_id:sr2f.id,reviewer_priority:'P1',adjudicated_priority:'P2',disposition:'defer',reason:`reason ${inertMarker}`,evidence:`evidence ${inertMarker}`,override:{reason:`override ${inertMarker}`}}]});
    const r=spawnSync(evidenceShell,[shiftRecorder,'--repo-root',shiftRepo,'--slate',shiftSlate,'--session','shift-session','--run-id',shiftRunId,'--pass',pf,'--head',sh2,'--policy',join(shiftRepo,'.devflow.toml'),'--exit-engine',shiftExit,'--adjudication',af],{cwd:shiftRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:shiftToken},encoding:'utf8'});
    assert.ok([0,20].includes(r.status),r.stdout+r.stderr);
  }
  rec(2,sh2,[sr2f],null);
  assert.equal(read(join(shiftDir,'verdict.json')).verified_findings.find((f)=>f.id===sr2f.id).provenance_status,'unverified');

  const retainedBefore={
    pass2:readFileSync(join(shiftDir,'passes',`review-r2-${shiftFinder}.json`)),
    adj2:readFileSync(join(shiftDir,'adjudications/review-r2.json')),
    verdict:readFileSync(join(shiftDir,'verdict.json')),
    verification:readFileSync(join(shiftDir,'verification.review.json')),
    receipts:JSON.stringify(read(shiftRunFile).receipts),
  };

  const proofRes=spawnSync('node',[shiftProver,'--repo-root',shiftRepo,'--tool-repo',pubToolRepo,'--run',shiftRunFile,'--stage','review','--round','2','--head',sh2],{cwd:shiftRepo,env,encoding:'utf8'});
  assert.equal(proofRes.status,0,proofRes.stderr);
  const shiftProof=JSON.parse(proofRes.stdout);
  assert.equal(shiftProof.projection.exit,undefined);
  assert.equal(shiftProof.projection.recovery.verifier_commit,pubToolV2);
  assert.match(shiftProof.projection.recovery.verifier_closure_sha256,/^sha256:[0-9a-f]{64}$/);

  const pinnedProofRes=spawnSync('node',[shiftProver,'--repo-root',shiftRepo,'--tool-repo',pubToolRepo,'--verifier-ref','v0.91.0','--run',shiftRunFile,'--stage','review','--round','2','--head',sh2],{cwd:shiftRepo,env,encoding:'utf8'});
  assert.equal(pinnedProofRes.status,0,pinnedProofRes.stderr);
  const pinnedProof=JSON.parse(pinnedProofRes.stdout);
  assert.equal(pinnedProof.projection.recovery.verifier_commit,pubToolV1);
  assert.notEqual(pinnedProof.projection.recovery.verifier_closure_sha256,shiftProof.projection.recovery.verifier_closure_sha256);

  const sMarker={run_id:shiftRunId,stage:'review',round:2,sequence:1,destination:'issue'};
  const sMarkerFile=join(tmp,'shift-marker.json'), sBodyFile=join(tmp,'shift-body.md');
  put(sMarkerFile,sMarker);
  // Invariant 11: recovery comment is the JSON fence alone.
  const writeProj=(p)=>writeFileSync(sBodyFile,`\`\`\`json\n${JSON.stringify(p,null,2)}\n\`\`\`\n`);
  const shiftBaseRun=read(shiftRunFile);
  const resetShift=(extra={})=>{
    rmSync(data+'.posts',{force:true}); rmSync(data+'.scans',{force:true});
    rmSync(join(shiftDir,'evidence-issue-review-r2-s1.body.md'),{force:true});
    put(shiftRunFile,shiftBaseRun); put(shiftState,{version:1,cursor:null,actions:[]});
    put(data,{monitor:shiftState,head:sh2,posts:0,comments:[],endpoints:[],login:'writer',...extra});
  };
  const pubArgs=(withBody=true,extra=[])=>[
    '--repo','example/repo','--repo-root',shiftRepo,'--tool-repo',pubToolRepo,'--run',shiftRunFile,'--branch','fix-shift-pub',
    '--generation',String(shiftIdent.generation),'--active-state',shiftIdent.active_state_path,'--head',sh2,
    '--actor-id','12345','--role','reviewer','--finder',shiftFinder,'--issue','1',
    '--marker-file',sMarkerFile,...(withBody?['--body-file',sBodyFile]:[]),'--scratch-dir',tmp,...extra];

  // Invariant 11: recovery comment carrying extra prose OR a rendered round-table MUST be refused before reserve or POST.
  for(const extraBody of [
    `Review round 2 evidence\n\n\`\`\`json\n${JSON.stringify(shiftProof.projection,null,2)}\n\`\`\`\n`,
    `\`\`\`json\n${JSON.stringify(shiftProof.projection,null,2)}\n\`\`\`\n\n### Round\n| Finding | Action |\n| --- | --- |\n`,
  ]) {
    resetShift(); writeFileSync(sBodyFile,extraBody);
    invoke(2,'JSON fence alone',shiftPoster,pubArgs());
    assert.equal(read(data).posts,0); assert.equal(read(shiftState).actions.length,0);
  }

  // Refused controls before reserve or POST: missing recovery, tampered digest, extra top-level field, forbidden exit, legacy_origin_proofs.
  for(const [mutator,needle] of [
    [(p)=>{delete p.recovery;},'recover retained round before publication'],
    [(p)=>{p.recovery.verifier_closure_sha256='sha256:'+'0'.repeat(64);},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.extra_unproven_field='unredacted-note';},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.adjudication=p.adjudication.adjudications;},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.exit=read(join(shiftDir,'verdict.json'));},'must not carry a historical exit decision'],
    [(p)=>{p.legacy_origin_proofs=[{}];},'legacy_origin_proofs is superseded'],
  ]) {
    resetShift(); const bad=JSON.parse(JSON.stringify(shiftProof.projection)); mutator(bad); writeProj(bad);
    invoke(2,needle,shiftPoster,pubArgs());
    assert.equal(read(data).posts,0); assert.equal(read(shiftState).actions.length,0);
  }
  // Untrusted body with pinned v0.91.0 MUST be refused when post-evidence.sh is NOT given --verifier-ref v0.91.0.
  resetShift(); writeProj(pinnedProof.projection);
  invoke(2,'recovery projection does not match freshly re-derived trusted-closure projection',shiftPoster,pubArgs());
  assert.equal(read(data).posts,0);
  // Explicit operator --verifier-ref v0.91.0 publishes cleanly.
  resetShift(); writeProj(pinnedProof.projection);
  invoke(0,'',shiftPoster,pubArgs(true,['--verifier-ref','v0.91.0']));
  assert.equal(read(data).posts,1);
  assert.ok(read(data).comments[0].body.includes(pubToolV1));

  // Invariant 5: target-round indeterminate verdict refuses; later-round indeterminate verdict publishes in recovery.
  const savedVerdict=readFileSync(join(shiftDir,'verdict.json'));
  resetShift(); writeProj(shiftProof.projection);
  put(join(shiftDir,'verdict.json'),{stage:'review',round:2,reviewed_head:sh2,outcome:'indeterminate',action:'escalate',reason:'target round failed'});
  invoke(2,'unusable',shiftPoster,pubArgs());
  assert.equal(read(data).posts,0); assert.equal(read(shiftState).actions.length,0);
  resetShift(); writeProj(shiftProof.projection);
  put(join(shiftDir,'verdict.json'),{stage:'review',round:3,reviewed_head:sh2,outcome:'indeterminate',action:'escalate',reason:'later failed pass'});
  invoke(0,'',shiftPoster,pubArgs());
  assert.equal(read(data).posts,1);
  writeFileSync(join(shiftDir,'verdict.json'),savedVerdict);

  resetShift(); writeProj(shiftProof.projection);
  const origShiftHist=readFileSync(join(shiftDir,'history.review.json'));
  put(join(shiftDir,'history.review.json'),[]);
  invoke(2,'conflicts with immutable Git diffs',shiftPoster,pubArgs());
  assert.equal(read(data).posts,0); assert.equal(read(shiftState).actions.length,0);
  writeFileSync(join(shiftDir,'history.review.json'),origShiftHist);
  resetShift(); writeProj(shiftProof.projection);
  const origShiftVer=readFileSync(join(shiftDir,'verification.review.json'));
  const staleVer=read(join(shiftDir,'verification.review.json'));
  staleVer.rounds.find((x)=>x.round===2).passes[0].envelope.payload.findings[0].line=21;
  put(join(shiftDir,'verification.review.json'),staleVer);
  invoke(2,'envelope conflicts with receipted pass',shiftPoster,pubArgs());
  assert.equal(read(data).posts,0); assert.equal(read(shiftState).actions.length,0);
  writeFileSync(join(shiftDir,'verification.review.json'),origShiftVer);

  // Mandatory public sanitization: Gitleaks + deterministic --redact-narrative.
  const redProofRes=spawnSync('node',[shiftProver,'--repo-root',shiftRepo,'--tool-repo',pubToolRepo,'--run',shiftRunFile,'--stage','review','--round','2','--head',sh2,'--redact-narrative'],{cwd:shiftRepo,env,encoding:'utf8'});
  assert.equal(redProofRes.status,0,redProofRes.stderr);
  const redShiftProof=JSON.parse(redProofRes.stdout);
  assert.equal(redShiftProof.projection.narrative_redaction,'narrative-placeholders');
  assert.ok(!redProofRes.stdout.includes(inertMarker));

  resetShift({rejectMarker:inertMarker}); writeProj(shiftProof.projection);
  invoke(2,'gitleaks secret scan refused',shiftPoster,pubArgs());
  assert.equal(read(data).posts,0);

  for(const [mutator,needle] of [
    [(p)=>{p.passes[0].payload.findings[0].evidence='[REDACTED]';},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.narrative_redaction='custom';},'unsupported narrative_redaction mode'],
  ]) {
    resetShift({rejectMarker:inertMarker}); const bad=JSON.parse(JSON.stringify(shiftProof.projection)); mutator(bad); writeProj(bad);
    invoke(2,needle,shiftPoster,pubArgs());
    assert.equal(read(data).posts,0);
  }
  for(const [mutator,needle] of [
    [(p)=>{p.passes[0].payload.findings[0].evidence='custom sanitized text';},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.adjudication.adjudications[0].reason='custom reason';},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.recovery.verifier_closure_sha256='sha256:'+'0'.repeat(64);},'recovery projection does not match freshly re-derived trusted-closure projection'],
    [(p)=>{p.extra_top_level='leaked';},'recovery projection does not match freshly re-derived trusted-closure projection'],
  ]) {
    resetShift({rejectMarker:inertMarker}); const bad=JSON.parse(JSON.stringify(redShiftProof.projection)); mutator(bad); writeProj(bad);
    invoke(2,needle,shiftPoster,pubArgs());
    assert.equal(read(data).posts,0);
  }

  resetShift({rejectMarker:inertMarker}); writeProj(redShiftProof.projection);
  invoke(0,'',shiftPoster,pubArgs());
  assert.equal(read(data).posts,1);
  assert.ok(!read(data).comments[0].body.includes(inertMarker));
  assert.equal(read(shiftRunFile).evidence_registrations.length,1);
  assert.deepEqual(readFileSync(join(shiftDir,'passes',`review-r2-${shiftFinder}.json`)),retainedBefore.pass2);
  assert.deepEqual(readFileSync(join(shiftDir,'adjudications/review-r2.json')),retainedBefore.adj2);
  assert.deepEqual(readFileSync(join(shiftDir,'verdict.json')),retainedBefore.verdict);
  assert.deepEqual(readFileSync(join(shiftDir,'verification.review.json')),retainedBefore.verification);
  assert.equal(JSON.stringify(read(shiftRunFile).receipts),retainedBefore.receipts);
  const redHarvest=spawnSync('node',[join(assets,'../../retro/assets/dev-flow-stats.mjs'),'--repo','example/repo',
    '--run',shiftRunId,'--record-dir',dirname(shiftDir),'--repo-root',shiftRepo,'--trusted-actor-id','12345','--json'],{env,encoding:'utf8'});
  assert.equal(redHarvest.status,0,redHarvest.stderr);
  assert.deepEqual(JSON.parse(redHarvest.stdout).tampered_comments,[]);

  // Non-recovery round refuses narrative_redaction.
  reset(); writeFileSync(bodyFile,`\`\`\`json\n${JSON.stringify({...projection,narrative_redaction:'narrative-placeholders'})}\n\`\`\`\n`);
  invoke(2,'narrative_redaction is only permitted with recovery');
  assert.equal(read(data).posts,0);

  // Recovery in `outcome: 'verification'` window (round 3 received awaiting adjudication), then round 3 itself: a repeat of a fixed finding that is not proven.
  const sr3f={id:`review-r3-${shiftFinder}-1`,path:'shifted.mjs',line:22,class:'hardening',provenance:'original',fingerprint:`repeat-of:review-r1-${shiftFinder}-1`,priority:'P2',recommended_disposition:'defer',evidence:'unproven repeat of fixed finding'};
  {
    const pf3Pre=join(tmp,'sp-r3-pre.pass.json');
    put(pf3Pre,{schema:2,role:'reviewer',status:'completed',head:sh2,produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),
      producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:shiftRunId,initiated_by:'human'},
      payload:{stage:'review',round:3,reviewed_head:sh2,finder:shiftFinder,slot:shiftFinder,findings:[sr3f],counts:{P0:0,P1:0,P2:1,P3:0}}});
    const r3Pre=spawnSync(evidenceShell,[shiftRecorder,'--repo-root',shiftRepo,'--slate',shiftSlate,'--session','shift-session','--run-id',shiftRunId,'--pass',pf3Pre,'--head',sh2,'--policy',join(shiftRepo,'.devflow.toml'),'--exit-engine',shiftExit],{cwd:shiftRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:shiftToken},encoding:'utf8'});
    assert.equal(r3Pre.status,23,r3Pre.stdout+r3Pre.stderr);
    assert.equal(read(join(shiftDir,'verdict.json')).outcome,'verification');
    const verWindowProof=spawnSync('node',[shiftProver,'--repo-root',shiftRepo,'--tool-repo',pubToolRepo,'--run',shiftRunFile,'--stage','review','--round','2','--head',sh2],{cwd:shiftRepo,env,encoding:'utf8'});
    assert.equal(verWindowProof.status,0,verWindowProof.stderr);
    rmSync(join(shiftDir,'evidence-issue-review-r2-s1.body.md'),{force:true});
    const rShiftPre=read(shiftRunFile); rShiftPre.evidence_comments=[]; rShiftPre.evidence_registrations=[]; put(shiftRunFile,rShiftPre);
    put(shiftState,{version:1,cursor:null,actions:[]});
    put(data,{monitor:shiftState,head:sh2,posts:0,comments:[],nextId:212,endpoints:[],login:'writer'});
    writeProj(JSON.parse(verWindowProof.stdout).projection);
    invoke(0,'',shiftPoster,pubArgs());
    assert.equal(read(data).posts,1);
    const af3=join(tmp,'sp-r3-pre.adj.json');
    put(af3,{schema:2,run_id:shiftRunId,stage:'review',round:3,reviewed_head:sh2,
      adjudications:[{finding_id:sr3f.id,reviewer_priority:sr3f.priority,adjudicated_priority:sr3f.priority,disposition:'defer',reason:'fixture',evidence:'fixture',override:null}]});
    const r3Fin=spawnSync(evidenceShell,[shiftRecorder,'--repo-root',shiftRepo,'--slate',shiftSlate,'--session','shift-session','--run-id',shiftRunId,'--pass',pf3Pre,'--head',sh2,'--policy',join(shiftRepo,'.devflow.toml'),'--exit-engine',shiftExit,'--adjudication',af3],{cwd:shiftRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:shiftToken},encoding:'utf8'});
    assert.ok([0,20].includes(r3Fin.status),r3Fin.stdout+r3Fin.stderr);
  }
  // The legacy verifier leaves the round open. A made-up attribution is refused,
  // and the round is recovered with the claim corrected (harmon-devkit#2520).
  const sr3Verdict=()=>read(join(shiftDir,'verdict.json')).verified_findings.find((f)=>f.id===sr3f.id);
  assert.ok([sr3Verdict().provenance_status,sr3Verdict().fingerprint_status].includes('unverified'));
  const m3={run_id:shiftRunId,stage:'review',round:3,sequence:1,destination:'issue'};
  put(sMarkerFile,m3);
  const round3={
    run_id:shiftRunId,stage:'review',round:3,reviewed_head:sh2,
    passes:[read(join(shiftDir,'passes',`review-r3-${shiftFinder}.json`))],
    adjudication:read(join(shiftDir,'adjudications/review-r3.json')),
    findingAttributions:[{id:sr3f.id,provenance:'original',provenance_status:'verified',fingerprint:'new',fingerprint_status:'corrected'}],
  };
  const savedShiftRun=readFileSync(shiftRunFile);
  const resetRound3=()=>{
    rmSync(join(shiftDir,'evidence-issue-review-r3-s1.body.md'),{force:true});
    writeFileSync(shiftRunFile,savedShiftRun); put(shiftState,{version:1,cursor:null,actions:[]});
    put(data,{monitor:shiftState,head:sh2,posts:0,comments:[],nextId:213,endpoints:[],login:'writer'});
  };
  resetRound3(); writeProj({...round3,recovery:shiftProof.projection.recovery});
  invoke(2,'recovery projection does not match freshly re-derived trusted-closure projection',shiftPoster,pubArgs());
  assert.equal(read(data).posts,0); assert.equal(read(shiftState).actions.length,0);

  const r3ProofRes=spawnSync('node',[shiftProver,'--repo-root',shiftRepo,'--tool-repo',pubToolRepo,'--run',shiftRunFile,'--stage','review','--round','3','--head',sh2],{cwd:shiftRepo,env,encoding:'utf8'});
  assert.equal(r3ProofRes.status,0,r3ProofRes.stderr);
  const r3Proof=JSON.parse(r3ProofRes.stdout);
  assert.deepEqual(r3Proof.projection.findingAttributions.map((f)=>[f.id,f.fingerprint,f.fingerprint_status]),[[sr3f.id,'new','corrected']]);
  assert.match(r3Proof.recovered_findings[0].fingerprint_correction_reason,/against round 1's own fix: line 22 at "shifted\.mjs" was written by no round's fix; corrected to "new"$/);
  resetRound3(); writeProj(r3Proof.projection);
  invoke(0,'',shiftPoster,pubArgs());
  assert.equal(read(data).posts,1);

  // Under the current verifier the same round publishes the ordinary way.
  writeFileSync(shiftRunFile,savedShiftRun);
  const r3Now=spawnSync(evidenceShell,[shiftRecorder,'--repo-root',shiftRepo,'--slate',shiftSlate,'--session','shift-session','--run-id',shiftRunId,'--pass',join(shiftDir,'passes',`review-r3-${shiftFinder}.json`),'--head',sh2,'--policy',join(shiftRepo,'.devflow.toml')],{cwd:shiftRepo,env:{...env,RUN_RECORD_OWNER_TOKEN:shiftToken},encoding:'utf8'});
  assert.ok([0,20].includes(r3Now.status),r3Now.stdout+r3Now.stderr);
  assert.deepEqual([sr3Verdict().provenance_status,sr3Verdict().fingerprint_status,sr3Verdict().verified_fingerprint],['verified','corrected','new']);
  round3.exit=read(join(shiftDir,'verdict.json'));
  resetRound3(); writeProj(round3);
  invoke(2,`projection finding ${sr3f.id} disagrees with governing verified provenance/fingerprint`,shiftPoster,pubArgs());
  assert.equal(read(data).posts,0);
  round3.passes[0].payload.findings[0].fingerprint='new';
  resetRound3(); writeProj(round3);
  invoke(0,'',shiftPoster,pubArgs());
  assert.equal(read(data).posts,1);
  console.log('PASS (Invariant 11 / recovery publication): post-evidence.sh enforces fence-alone recovery comments, binds trusted-closure recovery (default + pinned), preserves retained bytes, authenticates with harvester, and refuses tampered/forged/historical-exit projections');

  // AC 6: Fixture modelled on run-2024-record-unlisted-models challenge round 2 (5 unverified findings on advanced lane) publishes.
  {
    const r2024Repo=join(tmp,'run-2024-model-repo');
    mkdirSync(r2024Repo);
    const rg=(...a)=>command('git',['-C',r2024Repo,...a]);
    rg('init','-q','-b','main'); rg('config','user.name','Test'); rg('config','user.email','test@example.invalid'); rg('config','commit.gpgsign','false');
    put(join(r2024Repo,'agent-registry.json'),registry);
    writeFileSync(join(r2024Repo,'.devflow.toml'),readFileSync(join(sourceRoot,'.devflow.toml'),'utf8'));
    cpSync(join(sourceRoot,'.gitleaks.toml'),join(r2024Repo,'.gitleaks.toml'));
    rg('add','.'); rg('commit','-qm','base 2024');
    const r2024Base=rg('rev-parse','HEAD');
    rg('remote','add','origin','https://github.com/example/repo');
    rg('update-ref','refs/remotes/origin/main',r2024Base);
    rg('symbolic-ref','refs/remotes/origin/HEAD','refs/remotes/origin/main');
    rg('switch','-qc','fix-2024-model');

    const fileA1=['line 1\n','line 2\n','deferred anchor original text\n','line 4\n','line 5\n'];
    const fileB1=[...mk('bpre',10),'const b_orig_1 = 100;\n','const b_orig_2 = 200;\n','const b_orig_3 = 300;\n','const b_orig_4 = 400;\n',...mk('btail',6)];
    writeFileSync(join(r2024Repo,'fileA.md'),fileA1.join(''));
    writeFileSync(join(r2024Repo,'fileB.sh'),fileB1.join(''));
    rg('add','.'); rg('commit','-qm','feat: 2024 H1');
    const ch1=rg('rev-parse','HEAD');

    const p2024=spawnSync('node',[join(sourceRoot,'ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs'),
      'resolve','--policy',join(r2024Repo,'.devflow.toml'),'--registry',join(r2024Repo,'agent-registry.json'),
      '--taskfile-dir',taskfileRoot,'--rigor','thorough','--json'],{env,cwd:r2024Repo,encoding:'utf8'});
    assert.ok([0,3].includes(p2024.status),p2024.stderr);
    const p2024File=join(tmp,'pol-2024.json'); writeFileSync(p2024File,p2024.stdout);
    const p2024Doc=JSON.parse(p2024.stdout);
    const cFinder=p2024Doc.stages.challenge.finders[0];
    const rFinder=p2024Doc.stages.review.finders[0];

    const runId2024='run-2024-model', slate2024=`solo-${runId2024}`;
    const w2024=(a,t)=>execFileSync('node',[shiftWriter,...a,'--session','s2024',...(t?['--owner-token',t]:[])],{env,cwd:r2024Repo,encoding:'utf8'}).trim();
    const tok2024=w2024(['lock','acquire','--slate',slate2024,'--issues','2024']);
    const id2024=JSON.parse(w2024(['solo-init','--run-id',runId2024,'--issue','2024','--title','Model 2024',
      '--url','https://github.com/example/repo/issues/2024','--branch','fix-2024-model','--base',r2024Base,
      '--policy',p2024File,'--actor-id','12345','--strategy-source','default_strategy'],tok2024));
    const dir2024=id2024.record_directory, runFile2024=join(dir2024,'run.json');
    const state2024=command('bash',[monitor,'state-path','--run-id',runId2024,'--repo-root',r2024Repo]);
    w2024(['transition','--slate',slate2024,'--run-id',runId2024,'--stage','claim'],tok2024);
    for(const st of ['implement','verify','challenge']) w2024(['transition','--slate',slate2024,'--run-id',runId2024,'--stage',st,'--exit','done'],tok2024);

    const rec2024=(stageName,rNum,rHead,findings,dispFn,enginePath)=>{
      const isChal=stageName==='challenge';
      const finderName=isChal?cFinder:rFinder;
      const pf=join(tmp,`m2024-${stageName}-r${rNum}.pass.json`), af=join(tmp,`m2024-${stageName}-r${rNum}.adj.json`);
      put(pf,{schema:2,role:isChal?'challenger':'reviewer',status:'completed',head:rHead,produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),
        producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:runId2024,initiated_by:'human'},
        payload:{stage:stageName,round:rNum,reviewed_head:rHead,finder:finderName,slot:finderName,findings,
          counts:{P0:0,P1:findings.filter((f)=>f.priority==='P1').length,P2:findings.filter((f)=>f.priority==='P2').length,P3:0},
          ...(isChal?{attack_scenarios:[{id:`as-${rNum}`,description:'model scenario',outcome:'held',finding_id:null}]}:{})}});
      put(af,{schema:2,run_id:runId2024,stage:stageName,round:rNum,reviewed_head:rHead,
        adjudications:findings.map((f)=>({finding_id:f.id,reviewer_priority:f.priority,adjudicated_priority:f.priority,disposition:dispFn(f),reason:'fixture',evidence:'fixture',override:null}))});
      const r=spawnSync(evidenceShell,[shiftRecorder,'--repo-root',r2024Repo,'--slate',slate2024,'--session','s2024','--run-id',runId2024,'--pass',pf,'--head',rHead,'--policy',join(r2024Repo,'.devflow.toml'),'--exit-engine',enginePath,'--adjudication',af],{cwd:r2024Repo,env:{...env,RUN_RECORD_OWNER_TOKEN:tok2024},encoding:'utf8'});
      assert.ok([0,20].includes(r.status),`${stageName} r${rNum}: ${r.stdout}${r.stderr}`);
    };

    const r1f1={id:`challenge-r1-${cFinder}-1`,path:'fileA.md',line:3,class:'hardening',provenance:'original',fingerprint:'new',priority:'P2',recommended_disposition:'defer',evidence:'r1 deferred'};
    const r1f2={id:`challenge-r1-${cFinder}-2`,path:'fileB.sh',line:2,class:'correctness',provenance:'original',fingerprint:'new',priority:'P1',recommended_disposition:'fix',evidence:'r1 fix'};
    rec2024('challenge',1,ch1,[r1f1,r1f2],(f)=>f.id===r1f1.id?'defer':'fix',shiftExit);

    writeFileSync(join(r2024Repo,'fileA.md'),['line 1\n','line 2\n','rewritten line 3 text\n','line 4\n','line 5\n'].join(''));
    writeFileSync(join(r2024Repo,'fileB.sh'),[...mk('r1add',5),...fileB1].join(''));
    rg('add','.'); rg('commit','-qm','fix: 2024 r1 -> H2');
    const ch2=rg('rev-parse','HEAD');

    const r2Findings=[
      {id:`challenge-r2-${cFinder}-1`,path:'fileA.md',line:3,class:'hardening',provenance:'original',fingerprint:`repeat-of:${r1f1.id}`,priority:'P2',recommended_disposition:'defer',evidence:'repeat of deferred r1-1'},
      {id:`challenge-r2-${cFinder}-2`,path:'fileB.sh',line:16,class:'correctness',provenance:'original',fingerprint:'new',priority:'P1',recommended_disposition:'fix',evidence:'shifted 1'},
      {id:`challenge-r2-${cFinder}-3`,path:'fileB.sh',line:17,class:'hardening',provenance:'original',fingerprint:'new',priority:'P2',recommended_disposition:'defer',evidence:'shifted 2'},
      {id:`challenge-r2-${cFinder}-4`,path:'fileB.sh',line:18,class:'hardening',provenance:'original',fingerprint:'new',priority:'P2',recommended_disposition:'fix',evidence:'shifted 3'},
      {id:`challenge-r2-${cFinder}-5`,path:'fileB.sh',line:19,class:'hardening',provenance:'original',fingerprint:'new',priority:'P2',recommended_disposition:'decline',evidence:'shifted 4'},
    ];
    const r2Disps={1:'defer',2:'fix',3:'defer',4:'fix',5:'decline'};
    rec2024('challenge',2,ch2,r2Findings,(f)=>r2Disps[Number(f.id.split('-').at(-1))],shiftExit);
    const vch2=read(join(dir2024,'verification.challenge.json'));
    const r2Unv=vch2.verified_findings.filter((f)=>f.id.startsWith('challenge-r2-')&&(f.provenance_status==='unverified'||f.fingerprint_status==='unverified'));
    assert.equal(r2Unv.length,5,`expected all 5 challenge-r2 findings unverified under legacy verifier, got ${r2Unv.length}`);

    writeFileSync(join(r2024Repo,'fileB.sh'),[...mk('r1add',5),...fileB1,'# r2 fix\n'].join(''));
    rg('add','.'); rg('commit','-qm','fix: 2024 r2 -> H3');
    const ch3=rg('rev-parse','HEAD');
    rec2024('challenge',3,ch3,[],()=>'defer',shiftExit);
    const digBeforeRev=`sha256:${createHash('sha256').update(readFileSync(runFile2024)).digest('hex')}`;
    w2024(['transition','--slate',slate2024,'--run-id',runId2024,'--stage','review','--exit','converged','--from-stage','challenge','--record-digest',digBeforeRev,'--generation',String(id2024.generation)],tok2024);
    // Both review findings name a finding of the challenge stage (harmon-devkit#2579).
    const [cross1,cross2]=['repeat-of','supersedes'].map((kind,i)=>({id:`review-r${i+1}-${rFinder}-1`,path:'fileA.md',line:3,class:'hardening',provenance:'original',fingerprint:`${kind}:${r1f1.id}`,priority:'P2',recommended_disposition:'defer',evidence:'names a challenge finding'}));
    rec2024('review',1,ch3,[cross1],()=>'defer',shiftExit);
    rec2024('review',2,ch3,[cross2],()=>'defer',shiftExit);
    assert.equal(read(join(dir2024,'verdict.json')).stage,'review','verdict.json must now belong to review');

    const snap2024={
      pass2:readFileSync(join(dir2024,'passes',`challenge-r2-${cFinder}.json`)),
      adj2:readFileSync(join(dir2024,'adjudications/challenge-r2.json')),
      verdict:readFileSync(join(dir2024,'verdict.json')),
      verChal:readFileSync(join(dir2024,'verification.challenge.json')),
      receipts:JSON.stringify(read(runFile2024).receipts),
    };

    const rec2024Proof=spawnSync('node',[shiftProver,'--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--run',runFile2024,'--stage','challenge','--round','2','--head',ch2],{cwd:r2024Repo,env,encoding:'utf8'});
    assert.equal(rec2024Proof.status,0,rec2024Proof.stderr);
    const doc2024=JSON.parse(rec2024Proof.stdout);
    assert.equal(doc2024.recovered_findings.length,5);
    assert.equal(doc2024.projection.exit,undefined);
    const a1=doc2024.projection.findingAttributions.find((a)=>a.id===r2Findings[0].id);
    assert.equal(a1.fingerprint,'new'); assert.equal(a1.fingerprint_status,'corrected');
    for(const rf of r2Findings.slice(1)) {
      const a=doc2024.projection.findingAttributions.find((x)=>x.id===rf.id);
      assert.equal(a.provenance,'original'); assert.equal(a.provenance_status,'verified');
    }

    const m2024=join(tmp,'m2024-r2.json'), b2024=join(tmp,'b2024-r2.md');
    put(m2024,{run_id:runId2024,stage:'challenge',round:2,sequence:1,destination:'issue'});
    writeFileSync(b2024,`\`\`\`json\n${JSON.stringify(doc2024.projection,null,2)}\n\`\`\`\n`);
    put(state2024,{version:1,cursor:null,actions:[]});
    put(data,{monitor:state2024,head:ch2,posts:0,comments:[],endpoints:[],login:'writer'});
    invoke(0,'',shiftPoster,[
      '--repo','example/repo','--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--run',runFile2024,'--branch','fix-2024-model',
      '--generation',String(id2024.generation),'--active-state',id2024.active_state_path,'--head',ch2,
      '--actor-id','12345','--role','challenger','--finder',cFinder,'--issue','2024',
      '--marker-file',m2024,'--body-file',b2024,'--scratch-dir',tmp]);
    assert.equal(read(data).posts,1);
    assert.ok(read(data).comments[0].body.includes(pubToolV2));
    assert.ok(read(data).comments[0].body.includes(doc2024.verifier_closure_sha256));
    assert.equal(read(runFile2024).evidence_registrations.length,1);
    assert.deepEqual(readFileSync(join(dir2024,'passes',`challenge-r2-${cFinder}.json`)),snap2024.pass2);
    assert.deepEqual(readFileSync(join(dir2024,'adjudications/challenge-r2.json')),snap2024.adj2);
    assert.deepEqual(readFileSync(join(dir2024,'verdict.json')),snap2024.verdict);
    assert.deepEqual(readFileSync(join(dir2024,'verification.challenge.json')),snap2024.verChal);
    assert.equal(JSON.stringify(read(runFile2024).receipts),snap2024.receipts);
    const harv2024=spawnSync('node',[join(assets,'../../retro/assets/dev-flow-stats.mjs'),'--repo','example/repo',
      '--run',runId2024,'--record-dir',dirname(dir2024),'--repo-root',r2024Repo,'--trusted-actor-id','12345','--json'],{env,encoding:'utf8'});
    assert.equal(harv2024.status,0,harv2024.stderr);
    assert.deepEqual(JSON.parse(harv2024.stdout).tampered_comments,[]);
    console.log('PASS (AC 6): fixture modelled on run-2024-record-unlisted-models challenge round 2 recovers all 5 unverified findings on an advanced lane, publishes fence-alone, and authenticates cleanly');

    // The legacy verifier leaves a claim across the stages open and its round
    // blocked. Recovery settles it, and so does the current verifier in the run
    // itself, with the same answer; then the rounds publish (harmon-devkit#2579).
    {
      const judged=(f)=>{ const v=read(join(dir2024,'verdict.json')).verified_findings.find((x)=>x.id===f.id); return [v.provenance_status,v.fingerprint_status,v.verified_fingerprint]; };
      const savedCrossRun=readFileSync(runFile2024), savedCrossData=readFileSync(data);
      const restoreCross=()=>{ writeFileSync(runFile2024,savedCrossRun); writeFileSync(data,savedCrossData); };
      const publishCross=(round,projected,status,needle='')=>{
        const marker=join(tmp,'m2024-cross.json'), body=join(tmp,'b2024-cross.md');
        rmSync(join(dir2024,`evidence-issue-review-r${round}-s1.body.md`),{force:true});
        writeFileSync(runFile2024,savedCrossRun); put(state2024,{version:1,cursor:null,actions:[]});
        put(data,{...JSON.parse(savedCrossData),head:ch3,posts:0,nextId:320});
        put(marker,{run_id:runId2024,stage:'review',round,sequence:1,destination:'issue'});
        writeFileSync(body,`\`\`\`json\n${JSON.stringify(projected,null,2)}\n\`\`\`\n`);
        invoke(status,needle,shiftPoster,[
          '--repo','example/repo','--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--run',runFile2024,'--branch','fix-2024-model',
          '--generation',String(id2024.generation),'--active-state',id2024.active_state_path,'--head',ch3,
          '--actor-id','12345','--role','reviewer','--finder',rFinder,'--issue','2024',
          '--marker-file',marker,'--body-file',body,'--scratch-dir',tmp]);
        assert.equal(read(data).posts,status===0?1:0);
      };
      const settledAs=(f)=>[{id:f.id,provenance:'original',provenance_status:'verified',fingerprint:'new',fingerprint_status:'corrected'}];
      const ordinary=(round,f)=>{
        const pass=read(join(dir2024,'passes',`review-r${round}-${rFinder}.json`));
        pass.payload.findings[0].fingerprint='new';
        return {run_id:runId2024,stage:'review',round,reviewed_head:ch3,passes:[pass],
          adjudication:read(join(dir2024,`adjudications/review-r${round}.json`)),findingAttributions:settledAs(f)};
      };
      for(const [round,f] of [[1,cross1],[2,cross2]]) {
        assert.deepEqual(judged(f),['verified','unverified',f.fingerprint]);
        publishCross(round,ordinary(round,f),2,`unverified fingerprint for ${f.id}`);
      }

      const why=`cannot prove "${cross2.fingerprint}": it names a finding of challenge round 1, and a claim is judged only against the review stage's own rounds; corrected to "new"`;
      const crossProof=spawnSync('node',[shiftProver,'--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--run',runFile2024,'--stage','review','--round','2','--head',ch3],{cwd:r2024Repo,env,encoding:'utf8'});
      assert.equal(crossProof.status,0,crossProof.stderr);
      const recovered=JSON.parse(crossProof.stdout);
      assert.deepEqual(recovered.projection.findingAttributions,settledAs(cross2));
      assert.equal(recovered.recovered_findings[0].fingerprint_correction_reason,why);
      publishCross(2,recovered.projection,0);

      restoreCross();
      const live=spawnSync(evidenceShell,[shiftRecorder,'--repo-root',r2024Repo,'--slate',slate2024,'--session','s2024','--run-id',runId2024,'--pass',join(dir2024,'passes',`review-r2-${rFinder}.json`),'--head',ch3,'--policy',join(r2024Repo,'.devflow.toml')],{cwd:r2024Repo,env:{...env,RUN_RECORD_OWNER_TOKEN:tok2024},encoding:'utf8'});
      assert.ok([0,20].includes(live.status),live.stdout+live.stderr);
      const corrections=read(join(dir2024,'verdict.json')).corrections;
      assert.equal(corrections.find((c)=>c.finding_id===cross2.id).evidence,why,'the live run and the recovery give one reason');
      for(const [round,f] of [[1,cross1],[2,cross2]]) {
        assert.deepEqual(judged(f),['verified','corrected','new']);
        publishCross(round,ordinary(round,f),0);
        const harvested=spawnSync('node',[join(assets,'../../retro/assets/dev-flow-stats.mjs'),'--repo','example/repo',
          '--run',runId2024,'--record-dir',dirname(dir2024),'--repo-root',r2024Repo,'--trusted-actor-id','12345','--json'],{env,encoding:'utf8'});
        assert.equal(harvested.status,0,harvested.stderr);
        const row=JSON.parse(harvested.stdout).rounds.find((r)=>r.stage==='review'&&r.round===round);
        assert.deepEqual(row.finding_attributions,settledAs(f),'the statistics give the live answer');
      }
      restoreCross();
      console.log('PASS (harmon-devkit#2579): review rounds that name a challenge finding are settled, recovered and published, with one answer everywhere');
    }

    // Invariant 9: reserved recovery comment replays and adopts cleanly after origin's default branch advances.
    {
      rmSync(join(dir2024,'evidence-issue-challenge-r2-s1.body.md'),{force:true});
      const r2024BaseRun=read(runFile2024);
      r2024BaseRun.evidence_comments=[];
      r2024BaseRun.evidence_registrations=[];
      put(runFile2024,r2024BaseRun);
      put(state2024,{version:1,cursor:null,actions:[]});
      put(data,{monitor:state2024,head:ch2,posts:0,comments:[],nextId:310,endpoints:[],login:'writer',ambiguous:true});
      const replayArgs=(withBody)=>[
        '--repo','example/repo','--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--run',runFile2024,'--branch','fix-2024-model',
        '--generation',String(id2024.generation),'--active-state',id2024.active_state_path,'--head',ch2,
        '--actor-id','12345','--role','challenger','--finder',cFinder,'--issue','2024',
        '--marker-file',m2024,...(withBody?['--body-file',b2024]:[]),'--scratch-dir',tmp];
      invoke(2,'Command failed',shiftPoster,replayArgs(true));
      assert.equal(read(data).posts,1,'ambiguous POST should land once and leave reservation persisted');
      assert.equal(read(runFile2024).evidence_registrations.length,0);
      writeFileSync(ptPc,`${readFileSync(ptPc,'utf8')}\n`);
      ptg('add','.'); ptg('commit','-qm','v3 pub trusted closure');
      const pubToolV3=ptg('rev-parse','HEAD');
      assert.notEqual(pubToolV3,pubToolV2);
      ptg('push','-q','origin','main');
      const dReplay=read(data); dReplay.ambiguous=false; put(data,dReplay);
      invoke(0,'',shiftPoster,replayArgs(false));
      assert.equal(read(data).posts,1,'reserved replay after default-branch advance must adopt without reposting');
      assert.equal(read(runFile2024).evidence_registrations.length,1);
      assert.equal(read(runFile2024).evidence_comments[0].id,'310');
      assert.ok(read(data).comments[0].body.includes(pubToolV2));
      // Reserved replay under a tag pin still adopts at the recorded commit even if the tag is deleted on origin and caller repeats --verifier-ref.
      const pin2024ProofRes=spawnSync('node',[shiftProver,'--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--verifier-ref','v0.91.0','--run',runFile2024,'--stage','challenge','--round','2','--head',ch2],{cwd:r2024Repo,env,encoding:'utf8'});
      assert.equal(pin2024ProofRes.status,0,pin2024ProofRes.stderr);
      const b2024Pin=join(tmp,'b2024-r2-pin.md');
      writeFileSync(b2024Pin,`\`\`\`json\n${JSON.stringify(JSON.parse(pin2024ProofRes.stdout).projection,null,2)}\n\`\`\`\n`);
      rmSync(join(dir2024,'evidence-issue-challenge-r2-s1.body.md'),{force:true});
      const r2024PinRun=read(runFile2024);
      r2024PinRun.evidence_comments=[];
      r2024PinRun.evidence_registrations=[];
      put(runFile2024,r2024PinRun);
      put(state2024,{version:1,cursor:null,actions:[]});
      put(data,{monitor:state2024,head:ch2,posts:0,comments:[],nextId:311,endpoints:[],login:'writer',ambiguous:true});
      const tagReplayArgs=(withBody)=>[
        '--repo','example/repo','--repo-root',r2024Repo,'--tool-repo',pubToolRepo,'--verifier-ref','v0.91.0','--run',runFile2024,'--branch','fix-2024-model',
        '--generation',String(id2024.generation),'--active-state',id2024.active_state_path,'--head',ch2,
        '--actor-id','12345','--role','challenger','--finder',cFinder,'--issue','2024',
        '--marker-file',m2024,...(withBody?['--body-file',b2024Pin]:[]),'--scratch-dir',tmp];
      invoke(2,'Command failed',shiftPoster,tagReplayArgs(true));
      assert.equal(read(data).posts,1);
      assert.equal(read(runFile2024).evidence_registrations.length,0);
      ptg('push','-q','origin',':refs/tags/v0.91.0');
      const dTagReplay=read(data); dTagReplay.ambiguous=false; put(data,dTagReplay);
      invoke(0,'',shiftPoster,tagReplayArgs(false));
      assert.equal(read(data).posts,1,'reserved replay with deleted tag pin must adopt at recorded commit without reposting');
      assert.equal(read(runFile2024).evidence_registrations.length,1);
      assert.equal(read(runFile2024).evidence_comments[0].id,'311');
      assert.ok(read(data).comments[0].body.includes(pubToolV1));
      console.log('PASS (Invariant 9): reserved recovery comment replays and adopts cleanly after default branch advances or pinned tag is deleted');
    }
  }
}
JS
