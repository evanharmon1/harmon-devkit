#!/usr/bin/env bash
# Real writers/validators/exit engine in offline fixture repos; no model calls.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
node --input-type=module - "$asset_dir" "$test_tmp" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdirSync, cpSync, existsSync, readdirSync, renameSync, chmodSync, rmSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
const [assets, tmp] = process.argv.slice(2);
const source = join(assets, '../../../../..');
const copied = join(tmp, 'skills');
cpSync(join(assets, '../../dev-flow-support'), join(copied, 'dev-flow-support'), { recursive: true });
cpSync(join(assets, '../../orchestrate'), join(copied, 'orchestrate'), { recursive: true });
mkdirSync(join(copied, 'review/assets'), { recursive: true });
cpSync(process.env.REVIEW_RECORDER_TEST_TOOL ?? join(assets, 'record-pass.sh'), join(copied, 'review/assets/record-pass.sh'));
const support = join(copied, 'dev-flow-support/assets');
const recorder = join(copied, 'review/assets/record-pass.sh');
const writer = join(support, 'run-record.mjs');
const env = { ...process.env, GIT_CONFIG_GLOBAL: join(tmp, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1' };
for (const k of Object.keys(env)) if (/^GIT_(CONFIG|DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX)/.test(k) && !['GIT_CONFIG_GLOBAL','GIT_CONFIG_NOSYSTEM'].includes(k)) delete env[k];
const repo = join(tmp, 'repo');
mkdirSync(repo);
const sh = (cmd, argv, cwd = repo) => execFileSync(cmd, argv, { cwd, env, encoding: 'utf8', stdio: ['ignore','pipe','pipe'] }).trim();
const run = (cmd, argv, extra = {}) => spawnSync(cmd, argv, { cwd: repo, env: { ...env, ...extra }, encoding: 'utf8' });
const put = (p, v) => writeFileSync(p, JSON.stringify(v, null, 2) + '\n');
const read = (p) => JSON.parse(readFileSync(p, 'utf8'));
const hash = (dir) => {
  const entries = [];
  const walk = (path, prefix = '') => {
    for (const e of readdirSync(path, { withFileTypes: true }).sort((a,b) => a.name.localeCompare(b.name))) {
      const name = `${prefix}${e.name}`;
      if (e.isDirectory()) walk(join(path, e.name), `${name}/`);
      else entries.push([name, readFileSync(join(path, e.name)).toString('base64')]);
    }
  };
  walk(dir);
  return createHash('sha256').update(JSON.stringify(entries)).digest('hex');
};
sh('git', ['init','-q','-b','main']);
sh('git', ['config','user.name','Test']);
sh('git', ['config','user.email','test@example.invalid']);
sh('git', ['config','commit.gpgsign','false']);
const registry = read(join(source, 'agent-registry.json'));
registry.trusted_orchestrator_actor_ids = [12345];
put(join(repo,'agent-registry.json'), registry);
const sourcePolicy = readFileSync(join(source,'.devflow.toml'),'utf8');
const cappedReviewPolicy = sourcePolicy.replace(/(\[rounds\.thorough\][^[]*?review\s*=\s*)4/, '$11');
assert.notEqual(cappedReviewPolicy, sourcePolicy, 'fixture needs a one-round review cap');
writeFileSync(join(repo,'.devflow.toml'), cappedReviewPolicy);
sh('git',['add','.']); sh('git',['commit','-qm','initial']);
const base = sh('git',['rev-parse','HEAD']);
sh('git',['remote','add','origin','https://github.com/example/repo']);
sh('git',['update-ref','refs/remotes/origin/main',base]);
sh('git',['symbolic-ref','refs/remotes/origin/HEAD','refs/remotes/origin/main']);
sh('git',['switch','-qc','1-pass']);
writeFileSync(join(repo,'change.txt'),'change\n');
sh('git',['add','.']); sh('git',['commit','-qm','feat: fixture']);
const head = sh('git',['rev-parse','HEAD']);
const resolved = run(process.execPath,[join(support,'devflow-policy.mjs'),'resolve','--policy','.devflow.toml','--registry','agent-registry.json','--json',
  '--rigor','thorough','--tier-overrides','implementer=frontier','--tier-labels','reviewer=economy']);
assert.ok([0,3].includes(resolved.status) && resolved.stdout.trim(), resolved.stderr);
const policyFile = join(tmp,'policy.json');
writeFileSync(policyFile,resolved.stdout);
const policy = read(policyFile);
assert.ok(policy.disclosures.some(d => d.code === 'off-profile-tier'), 'reader fixture must include off-profile-tier');
assert.ok(policy.disclosures.some(d => d.code === 'role-tier-floor'), 'reader fixture must include role-tier-floor');
const runId = 'run-1-pass', slate = `solo-${runId}`;
const token = sh(process.execPath,[writer,'lock','acquire','--slate',slate,'--session','fixture','--issues','1']);
const identity = JSON.parse(sh(process.execPath,[writer,'solo-init','--owner-token',token,'--session','fixture','--run-id',runId,'--issue','1','--title','fixture','--url','https://github.com/example/repo/issues/1','--branch','1-pass','--base',base,'--policy',policyFile,'--actor-id','12345','--strategy-source','default_strategy']));
const dir = identity.record_directory;
assert.deepEqual(read(join(dir,'policy.json')).disclosures,policy.disclosures,'solo-init changed the reader disclosure projection');
const write = (command,...a) => sh(process.execPath,[writer,command,'--owner-token',token,'--slate',slate,'--session','fixture','--run-id',runId,...a]);
// The stage-advance binding out of an open confidence stage (harmon-devkit#958).
const bound = (from) => ['--from-stage',from,'--record-digest',`sha256:${createHash('sha256').update(readFileSync(join(dir,'run.json'))).digest('hex')}`,'--generation',String(identity.generation)];
write('transition','--stage','claim');
for (const stage of ['implement','verify','challenge']) write('transition','--stage',stage,'--exit','fixture done');
const envelope = (stage, findings = []) => ({schema:2,role:stage === 'challenge' ? 'challenger':'reviewer',status:'completed',head,
  produced_at:new Date().toISOString().replace(/\.\d{3}Z$/,'Z'),producer:{harness:'codex-cli',model:'fixture-model',tier:'apex'},run:{run_id:runId,initiated_by:'human'},
  payload:{stage,round:1,reviewed_head:head,finder:policy.stages[stage].finders[0],slot:policy.stages[stage].finders[0],findings,
    counts:{P0:0,P1:0,P2:findings.length,P3:0},...(stage === 'challenge' ? {attack_scenarios:[{id:'attack-1',description:'tried to break fixture',outcome:'held',finding_id:null}]}:{})}});
const adjudication = (stage, findings = []) => ({schema:2,run_id:runId,stage,round:1,reviewed_head:head,adjudications:findings.map(f => ({finding_id:f.id,reviewer_priority:f.priority,adjudicated_priority:f.priority,disposition:'defer',reason:'follow-up hardening',evidence:'fixture proof',override:null}))});
const passFile = join(tmp,'pass.json'), adjFile = join(tmp,'adj.json');
put(passFile,envelope('challenge')); put(adjFile,adjudication('challenge'));
const argv = ['--repo-root',repo,'--slate',slate,'--session','fixture','--run-id',runId,'--pass',passFile,'--head',head,'--policy',join(repo,'.devflow.toml'),'--adjudication',adjFile];
const invoke = (a = argv, extra = {}) => run('bash',[recorder,...a],{RUN_RECORD_OWNER_TOKEN:token,...extra});
const refused = (label, fn) => {
  const before = hash(dir), r = fn();
  assert.notEqual(r.status,0,label);
  assert.equal(hash(dir),before,`${label}: run directory changed`);
};
refused('missing token',()=>invoke(argv,{RUN_RECORD_OWNER_TOKEN:''}));
put(passFile,{...envelope('challenge'),schema:99});
refused('invalid envelope',()=>invoke());
put(passFile,envelope('challenge'));
put(adjFile,{...adjudication('challenge'),reviewed_head:base});
refused('wrong adjudication head',()=>invoke());
put(adjFile,adjudication('challenge'));
refused('wrong captured head',()=>invoke(argv.map(a=>a===head?base:a)));
put(passFile,{...envelope('challenge'),role:'integrator'});
refused('integrator out of scope',()=>invoke());
put(passFile,envelope('challenge'));
refused('invalid finder flag',()=>invoke([...argv,'--add-finder','bad-shape']));
refused('invalid rigor',()=>invoke([...argv,'--rigor','nonexistent-profile']));
refused('missing exit engine',()=>invoke([...argv,'--exit-engine',join(tmp,'missing.mjs')]));
const badPolicy = join(tmp,'bad.toml');
writeFileSync(badPolicy,'this is not TOML');
refused('invalid policy',()=>invoke(argv.map(a=>a===join(repo,'.devflow.toml')?badPolicy:a)));
console.log('PASS: input refusals leave the entire run directory byte-identical');
// A partial round retains its receipt without replacing the prior verdict.
const priorRun = join(tmp,'prior-run'); cpSync(dir,priorRun,{recursive:true});
const secondSlot = 'copilot-adversarial';
const addFinder = ['--add-finder',`challenge:${secondSlot}`];
const multiResolution = run(process.execPath,[join(support,'devflow-policy.mjs'),'resolve','--policy','.devflow.toml','--registry','agent-registry.json','--json',...addFinder]);
assert.ok([0,3].includes(multiResolution.status),multiResolution.stderr);
const multiPolicy = JSON.parse(multiResolution.stdout);
assert.deepEqual(multiPolicy.stages.challenge.finders,[policy.stages.challenge.finders[0],secondSlot]);
writeFileSync(join(dir,'policy.json'),multiResolution.stdout);
const multiRecord = read(join(dir,'run.json'));
multiRecord.finder_selection = multiPolicy.finder_selection;
put(join(dir,'run.json'),multiRecord);
const multiRun = join(tmp,'multi-run'); cpSync(dir,multiRun,{recursive:true});
const multiArgs = [...argv.filter((a,i)=>a !== '--adjudication' && argv[i-1] !== '--adjudication'),...addFinder];
const priorVerdict = '{"stage":"prior","reason":"retain byte for byte"}\n';
writeFileSync(join(dir,'verdict.json'),priorVerdict);
const awaiting = invoke(multiArgs);
assert.equal(awaiting.status,24,awaiting.stdout+awaiting.stderr);
assert.equal(awaiting.stdout,`awaiting slots: ${secondSlot}\n`);
assert.equal(readFileSync(join(dir,'verdict.json'),'utf8'),priorVerdict);
assert.equal(existsSync(join(dir,'heads.json')),false);
const secondPass = envelope('challenge'); secondPass.payload.finder = secondSlot; secondPass.payload.slot = secondSlot;
put(passFile,secondPass);
const complete = invoke(multiArgs);
assert.equal(complete.status,23,complete.stdout+complete.stderr);
assert.equal(read(join(dir,'verdict.json')).action,'adjudicate');
// Close round 1 through the real writer before beginning round 2.
const adjudicatedMulti = invoke([...multiArgs,'--adjudication',adjFile]);
assert.equal(adjudicatedMulti.status,20,adjudicatedMulti.stdout+adjudicatedMulti.stderr);
// Earlier-round receipts cannot settle the missing second slot in round 2.
const nextPass = envelope('challenge'); nextPass.payload.round = 2;
put(passFile,nextPass);
const beforeNext = readFileSync(join(dir,'verdict.json'));
const nextAwaiting = invoke(multiArgs);
assert.equal(nextAwaiting.status,24,nextAwaiting.stdout+nextAwaiting.stderr);
assert.equal(nextAwaiting.stdout,`awaiting slots: ${secondSlot}\n`);
assert.deepEqual(readFileSync(join(dir,'verdict.json')),beforeNext);
// Failures from another round or stage cannot settle the current slot.
for (const [failureStage,failureRound] of [['challenge',2],['review',1]]) {
  rmSync(dir,{recursive:true}); cpSync(multiRun,dir,{recursive:true});
  if (failureStage === 'review') {
    // A failure may name only a stage this run has actually visited.
    for (const stage of ['review','implement','verify','challenge']) write('transition','--stage',stage,'--exit','fixture loop',...(stage === 'review' ? bound('challenge') : []));
  }
  const unrelated = read(join(dir,'run.json'));
  unrelated.slot_failures = [{stage:failureStage,round:failureRound,slot:secondSlot,reason:'finder_unavailable',head}];
  put(join(dir,'run.json'),unrelated);
  writeFileSync(join(dir,'verdict.json'),priorVerdict);
  put(passFile,envelope('challenge'));
  const pending = invoke(multiArgs);
  assert.equal(pending.status,24,`${failureStage}/r${failureRound}: ${pending.stdout}${pending.stderr}`);
  assert.equal(pending.stdout,`awaiting slots: ${secondSlot}\n`);
  assert.equal(readFileSync(join(dir,'verdict.json'),'utf8'),priorVerdict);
}
console.log('PASS: unrelated round/stage slot failures do not settle the current slot');
// An explicitly exhausted slot settles completeness and reaches the real
// engine's terminal escalation rather than waiting forever for a receipt.
rmSync(dir,{recursive:true}); cpSync(multiRun,dir,{recursive:true});
const failedRecord = read(join(dir,'run.json'));
failedRecord.slot_failures = [{stage:'challenge',round:1,slot:secondSlot,reason:'finder_unavailable',head}];
put(join(dir,'run.json'),failedRecord);
put(passFile,envelope('challenge'));
const unavailable = invoke(multiArgs);
assert.equal(unavailable.status,22,unavailable.stdout+unavailable.stderr);
assert.equal(read(join(dir,'verdict.json')).action,'escalate');
assert.equal(read(join(dir,'verdict.json')).reason,'finder_unavailable');
rmSync(dir,{recursive:true}); cpSync(priorRun,dir,{recursive:true});
put(passFile,envelope('challenge'));
console.log('PASS: real two-finder engine, round-bound receipts, and unavailable-slot escalation');
// Swap the validator in the vendored fixture. The production command has no
// validator-disable switch. Fail only after ledger creation, proving that a
// later validation failure stops adjudication, including in an outer pipeline.
const validator = join(support,'validate-result-schemas.mjs');
renameSync(validator,join(support,'real-validator.mjs'));
const failure = join(tmp,'validator-failure');
writeFileSync(validator,`import {existsSync} from 'node:fs';
if(existsSync(${JSON.stringify(failure)}) && existsSync(${JSON.stringify(join(dir,'heads.json'))})) { console.error('fixture validator failed'); process.exit(45); }
await import('./real-validator.mjs');\n`);
writeFileSync(failure,'fail');
let r = run('bash',['-c','set -o pipefail; bash "$@" | tail -n 1','pipeline',recorder,...argv],{RUN_RECORD_OWNER_TOKEN:token});
assert.notEqual(r.status,0,r.stdout+r.stderr);
assert.match(r.stderr,/fixture validator failed/);
assert.ok(existsSync(join(dir,'passes',`challenge-r1-${policy.stages.challenge.finders[0]}.json`)));
assert.ok(existsSync(join(dir,'heads.json')));
assert.equal(existsSync(join(dir,'adjudications/challenge-r1.json')),false);
assert.equal(read(join(dir,'verdict.json')).outcome,'indeterminate');
assert.equal(read(join(dir,'verdict.json')).stage,'challenge');
assert.equal(read(join(dir,'verdict.json')).round,1);
console.log('PASS: validator failure inside a pipeline stops every later recording step');
// Removing only the injected failure permits a resume from the real receipt.
const { unlinkSync } = await import('node:fs');
unlinkSync(failure);
const firstPhase = invoke(argv.filter((a, i) => a !== '--adjudication' && argv[i - 1] !== '--adjudication'));
assert.equal(firstPhase.status,23,firstPhase.stdout+firstPhase.stderr);
assert.deepEqual(JSON.parse(firstPhase.stdout),{action:'adjudicate',projection_path:join(dir,'verdict.json')});
assert.equal(read(join(dir,'verdict.json')).action,'adjudicate');
assert.equal(existsSync(join(dir,'adjudications/challenge-r1.json')),false);
r = invoke();
assert.equal(r.status,20,r.stdout+r.stderr);
assert.equal(JSON.parse(r.stdout).reason,'empty_round');
assert.equal(read(join(dir,'verification.challenge.json')).action,'adjudicate');
assert.equal(read(join(dir,'run.json')).receipts.filter(r=>r.kind==='pass').length,1);
const passBytes = readFileSync(join(dir,'passes',`challenge-r1-${policy.stages.challenge.finders[0]}.json`));
const adjudBytes = readFileSync(join(dir,'adjudications/challenge-r1.json'));
r = invoke();
assert.equal(r.status,20,r.stdout+r.stderr);
assert.deepEqual(readFileSync(join(dir,'passes',`challenge-r1-${policy.stages.challenge.finders[0]}.json`)),passBytes);
assert.deepEqual(readFileSync(join(dir,'adjudications/challenge-r1.json')),adjudBytes);
console.log('PASS: resume and replay keep immutable receipts and adjudication and compute the empty-round exit');
write('transition','--stage','review','--exit','empty_round',...bound('challenge'));
const finder = policy.stages.review.finders[0];
const finding = {id:`review-r1-${finder}-1`,path:'change.txt',line:1,class:'hardening',provenance:'original',fingerprint:'new',priority:'P2',recommended_disposition:'defer',evidence:'fixture finding'};
put(passFile,envelope('review',[finding])); put(adjFile,adjudication('review',[finding]));
// harmon-devkit#2432: a new P2 `file` without its follow-up issue is refused
// in the preflight, before the fresh pass is receipted.
const unreferencedFiling = adjudication('review',[finding]);
unreferencedFiling.adjudications[0].disposition = 'file';
put(adjFile,unreferencedFiling);
let filing;
refused('unreferenced P2 file',()=>(filing = invoke()));
assert.match(filing.stderr,/must name its follow-up issue/);
assert.equal(existsSync(join(dir,'passes')) && readdirSync(join(dir,'passes')).some(n => n.startsWith('review-r1-')),false);
assert.equal(existsSync(join(dir,'adjudications/review-r1.json')),false);
put(adjFile,adjudication('review',[finding]));
console.log('PASS: an unreferenced P2 file adjudication is refused before any receipt');
// Verification dispatch/escalate must never consume the supplied adjudication.
const engine = join(support,'exit-fixture.mjs');
const engineCount = join(tmp,'exit-count');
writeFileSync(engine, "console.log(JSON.stringify({stage:'review',round:1,outcome:'indeterminate',action:'escalate',reason:'fixture indeterminate'}));process.exitCode=2;\n");
r = invoke([...argv,'--exit-engine',engine]);
assert.equal(r.status,2,r.stderr);
assert.equal(read(join(dir,'verdict.json')).outcome,'indeterminate');
assert.equal(read(join(dir,'verdict.json')).stage,'review');
assert.equal(read(join(dir,'verdict.json')).round,1);
assert.equal(existsSync(join(dir,'adjudications/review-r1.json')),false);
console.log('PASS: indeterminate verification replaces the previous stage verdict before exiting');
for (const [action,status] of [['dispatch',0],['escalate',22]]) {
  writeFileSync(engine, `import {appendFileSync} from 'node:fs';
if(!process.argv.includes('--verification-only')) process.exit(99);
appendFileSync(${JSON.stringify(engineCount)},'verification\\n');
console.log(JSON.stringify({stage:'review',round:1,action:${JSON.stringify(action)},reason:'fixture blocker'}));
process.exitCode=${status};\n`);
  r = invoke([...argv,'--exit-engine',engine]);
  assert.equal(r.status,status,r.stderr);
  assert.equal(JSON.parse(r.stdout).action,action);
  assert.deepEqual(read(join(dir,'verdict.json')),JSON.parse(r.stdout));
  assert.equal(read(join(dir,'verdict.json')).round,1);
  assert.equal(existsSync(join(dir,'adjudications/review-r1.json')),false);
}
assert.equal(readFileSync(engineCount,'utf8').trim().split('\n').length,2);
console.log('PASS: dispatch and escalation projections stop before adjudication or final computation');
// A final exit failure after adjudication is resumable as well as the earlier
// pre-adjudication failure: do not rewrite the accepted adjudication on retry.
writeFileSync(engine, `import {spawnSync} from 'node:child_process';
if(!process.argv.includes('--verification-only')) {console.error('fixture final-exit failure');process.exit(46);}
const r=spawnSync(process.execPath,[${JSON.stringify(join(support,'dev-flow-exit.mjs'))},...process.argv.slice(2)],{stdio:'inherit'});process.exitCode=r.status;\n`);
r = invoke([...argv,'--exit-engine',engine]);
assert.equal(r.status,2,r.stderr);
assert.match(r.stderr,/fixture final-exit failure/);
assert.equal(read(join(dir,'verdict.json')).stage,'review');
assert.equal(read(join(dir,'verdict.json')).action,'adjudicate');
assert.ok(existsSync(join(dir,'adjudications/review-r1.json')));
assert.equal(read(join(dir,'verification.review.json')).action,'adjudicate');
r = invoke();
assert.equal(r.status,25,r.stdout+r.stderr);
const cappedVerdict = JSON.parse(r.stdout);
assert.deepEqual([cappedVerdict.outcome,cappedVerdict.reason,cappedVerdict.action], ['capped','clean','advance']);
assert.equal(read(join(dir,'adjudications/review-r1.json')).adjudications[0].finding_id,finding.id);
assert.equal(read(join(dir,'verification.review.json')).rounds[0].has_adjudication,true);
assert.deepEqual(read(join(dir,'verdict.json')),JSON.parse(r.stdout));
assert.ok(!JSON.stringify(readdirSync(dir)).includes(token));
for (const p of ['run.json','verdict.json','verification.review.json']) assert.ok(!readFileSync(join(dir,p),'utf8').includes(token));
console.log('PASS: a round with findings retains role evidence and orchestrator adjudication and computes its exit without storing the owner token');

// The checkout command uses a real local origin and real hooks. Main and
// candidate carry different finders/libraries in refusal cases.
const remote = join(tmp,'remote');
mkdirSync(remote);
const rg = (...a) => sh('git',a,remote);
rg('init','-q','-b','main'); rg('config','user.name','Test'); rg('config','user.email','test@example.invalid'); rg('config','commit.gpgsign','false');
mkdirSync(join(remote,'scripts/lib'),{recursive:true});
writeFileSync(join(remote,'.gitignore'),'.worktrees/\n');
writeFileSync(join(remote,'scripts/lib/helper.sh'),': # trusted library\n');
writeFileSync(join(remote,'scripts/codex-review.sh'),`#!/usr/bin/env bash
# Usage: codex-review.sh <review|challenge> [--repo-root <path>]
set -euo pipefail
mode="$1"
shift
repo_root="$(cd "$(dirname "$0")/.." && pwd -P)"
if [ "\${1:-}" = --repo-root ]; then
  repo_root="$2"
  shift 2
fi
cd "$repo_root"
. "$(dirname "$0")/lib/helper.sh"
[ "$(git rev-parse HEAD)" = "$EXPECTED_REVIEW_HEAD" ]
git status --porcelain >/dev/null
[ "$(git symbolic-ref -q HEAD || true)" = "" ]
if [ -n "\${FINDER_NESTED_CHECKOUT:-}" ]; then
  git worktree add --detach "$FINDER_NESTED_CHECKOUT" HEAD
  git -C "$FINDER_NESTED_CHECKOUT" status --porcelain
  git worktree remove "$FINDER_NESTED_CHECKOUT"
fi
if [ -n "\${FINDER_DIRT:-}" ]; then echo dirty > finder-dirt.txt; fi
printf 'DEFAULT-FINDER:%s:%s\\n' "$(git rev-parse HEAD)" "$mode"
git diff --name-only "$(git rev-list --max-parents=0 HEAD)"..HEAD
exit "\${FINDER_FIXTURE_STATUS:-0}"
`);
rg('add','.'); rg('commit','-qm','trusted finder');
const defaultHead = rg('rev-parse','HEAD');
const consumer = join(tmp,'consumer');
sh('git',['clone','-q',remote,consumer]);
const cg = (...a) => sh('git',a,consumer);
cg('config','user.name','Test'); cg('config','user.email','test@example.invalid'); cg('config','commit.gpgsign','false'); cg('switch','-qc','feature');
writeFileSync(join(consumer,'feature.txt'),'head change\n'); cg('add','.'); cg('commit','-qm','feature');
const reviewHead = cg('rev-parse','HEAD');
const checkoutTool = process.env.REVIEW_CHECKOUT_TEST_TOOL ?? join(assets,'prepare-review-checkout.sh');
const check = (h=reviewHead, extra={}, launcherArgs=[]) => run('bash',[checkoutTool,'--repo-root',consumer,'--head',h,...launcherArgs,'--','review'],{EXPECTED_REVIEW_HEAD:h,...extra});
const noCheckout = () => {
  assert.equal(cg('worktree','list','--porcelain').split('\n').filter(l=>l.startsWith('worktree ')).length,1);
  if(existsSync(join(consumer,'.worktrees'))) assert.deepEqual(readdirSync(join(consumer,'.worktrees')),[]);
};
r = check(); assert.equal(r.status,0,r.stderr); assert.match(r.stdout,new RegExp(`DEFAULT-FINDER:${reviewHead}:review`)); noCheckout();
r = check(reviewHead,{FINDER_FIXTURE_STATUS:'9'}); assert.equal(r.status,9,r.stderr); noCheckout();
r = check('f'.repeat(40)); assert.notEqual(r.status,0); noCheckout();
writeFileSync(join(consumer,'scripts/codex-review.sh'),'echo HEAD-FINDER\n'); cg('add','.'); cg('commit','-qm','changed finder');
const changedFinderHead = cg('rev-parse','HEAD');
r = check(changedFinderHead); assert.equal(r.status,0,r.stderr); assert.match(r.stdout,new RegExp(`DEFAULT-FINDER:${changedFinderHead}:review`));
assert.match(r.stdout,/scripts\/codex-review.sh/); assert.doesNotMatch(r.stdout,/HEAD-FINDER/); noCheckout();
cg('replace',defaultHead,changedFinderHead);
r = check(changedFinderHead); assert.equal(r.status,0,r.stderr); assert.match(r.stdout,/scripts\/codex-review.sh/);
assert.doesNotMatch(r.stdout,/HEAD-FINDER/); noCheckout();
cg('replace','-d',defaultHead);
// Preserve caller-provided transport aliases when appending safety settings.
cg('remote','set-url','origin','fixture-alias:origin');
r = check(reviewHead,{GIT_CONFIG_COUNT:'1',GIT_CONFIG_KEY_0:`url.${remote}.insteadOf`,GIT_CONFIG_VALUE_0:'fixture-alias:origin'});
assert.equal(r.status,0,r.stderr); noCheckout();
cg('remote','set-url','origin',remote);
console.log('PASS: replacement refs cannot alter the proof and caller transport config survives');
cg('restore','--source',defaultHead,'scripts/codex-review.sh');
writeFileSync(join(consumer,'scripts/lib/helper.sh'),'echo HEAD-LIBRARY\nexit 92\n'); cg('add','.'); cg('commit','-qm','changed library');
r = check(cg('rev-parse','HEAD')); assert.equal(r.status,0,r.stderr); assert.match(r.stdout,/scripts\/lib\/helper.sh/);
assert.doesNotMatch(r.stdout,/HEAD-LIBRARY/); noCheckout();
// Relative hooks must remain disabled in tool status, finder status, and
// the finder's nested worktree add (including its post-checkout hook).
cg('restore','--source',defaultHead,'scripts/lib/helper.sh');
const sentinel = join(tmp,'hook-sentinel');
mkdirSync(join(consumer,'.githooks'));
for (const hook of ['post-checkout','post-index-change']) {
  writeFileSync(join(consumer,'.githooks',hook),`#!/bin/sh\necho "$0" >> '${sentinel}'\n`);
  chmodSync(join(consumer,'.githooks',hook),0o755);
}
mkdirSync(join(consumer,'tools'));
writeFileSync(join(consumer,'tools/fsmon'),`#!/bin/sh\necho fsmonitor >> '${sentinel}'\nexit 1\n`);
chmodSync(join(consumer,'tools/fsmon'),0o755);
cg('add','.'); cg('commit','-qm','head-relative hooks');
cg('config','core.hooksPath','.githooks');
cg('config','core.fsmonitor','tools/fsmon');
r = check(cg('rev-parse','HEAD'),{
  FINDER_NESTED_CHECKOUT:join(tmp,'nested-checkout'),
  GIT_CONFIG_PARAMETERS: "'core.hooksPath'='.githooks' 'core.fsmonitor'='tools/fsmon'",
});
assert.equal(r.status,0,r.stderr);
assert.equal(existsSync(sentinel),false); noCheckout();
cg('config','--unset','core.hooksPath');
cg('config','--unset','core.fsmonitor');
console.log('PASS: hooks stay disabled for tool status, finder status, and nested worktree creation');
// Simulate materialization corruption while status hides dirt: the physical
// proof must still reject changed, extra, missing, and index-hidden files.
const shim = join(tmp,'git-shim'); mkdirSync(shim);
const realGit = sh('bash',['-c','command -v git']);
// Real git status must reject dirt before and after finder execution.
writeFileSync(join(shim,'git'),`#!/bin/sh\nif [ "$1" = worktree ] && [ "$2" = add ]; then\n  '${realGit}' "$@" || exit $?\n  echo dirty > "$4/before-finder-dirt.txt"\n  exit 0\nfi\nexec '${realGit}' "$@"\n`);
chmodSync(join(shim,'git'),0o755);
r = check(reviewHead,{PATH:`${shim}:${env.PATH}`});
assert.equal(r.status,2,r.stderr); assert.match(r.stderr,/review checkout is dirty/);
assert.doesNotMatch(r.stdout,/DEFAULT-FINDER/); noCheckout();
r = check(reviewHead,{FINDER_DIRT:'1'});
assert.equal(r.status,2,r.stderr); assert.match(r.stderr,/review checkout is dirty/);
assert.match(r.stdout,/DEFAULT-FINDER/); noCheckout();
console.log('PASS: real status refuses dirty checkout before and after finder execution');
for (const [mutation,diagnostic] of [
  ["printf '# hidden bytes\\n' > scripts/lib/helper.sh", /finder bytes differ/],
  ["printf '# extra\\n' > scripts/lib/extra.sh", /finder bytes differ/],
  ['rm scripts/lib/helper.sh', /finder bytes differ/],
  ['git update-index --skip-worktree scripts/lib/helper.sh', /skip-worktree or assume-unchanged/],
  ['git update-index --assume-unchanged scripts/lib/helper.sh', /skip-worktree or assume-unchanged/],
]) {
  writeFileSync(join(shim,'git'),`#!/bin/sh\nif [ "$1" = status ]; then exit 0; fi\nif [ "$1" = worktree ] && [ "$2" = add ]; then\n  '${realGit}' "$@" || exit $?\n  cd "$4" || exit 1\n  ${mutation}\n  exit $?\nfi\nexec '${realGit}' "$@"\n`);
  chmodSync(join(shim,'git'),0o755);
  r = check(reviewHead,{PATH:`${shim}:${env.PATH}`});
  assert.equal(r.status,2,r.stderr); assert.match(r.stderr,diagnostic); noCheckout();
}
// A changed default remains the trusted source even when the candidate still
// carries the previously identical runner and library.
writeFileSync(join(remote,'scripts/lib/helper.sh'),'# new trusted library\n'); rg('add','.'); rg('commit','-qm','updated trusted finder');
r = check(); assert.equal(r.status,0,r.stderr); assert.match(r.stdout,/DEFAULT-FINDER/); noCheckout();

// First adoption: a default runner without the external-root interface must
// fail closed unless the caller supplies an operator-pinned repository and
// exact commit whose runner does support it.
const pinned = join(tmp,'pinned-finder');
sh('git',['clone','-q',remote,pinned],tmp);
const pg = (...a) => sh('git',a,pinned);
pg('checkout','-q','--detach',defaultHead);
writeFileSync(join(remote,'scripts/codex-review.sh'),'#!/usr/bin/env bash\necho LEGACY-FINDER\n');
rg('add','.'); rg('commit','-qm','legacy default finder');
r = check(changedFinderHead); assert.equal(r.status,2); assert.match(r.stderr,/does not support --repo-root/);
assert.doesNotMatch(r.stdout,/HEAD-FINDER|LEGACY-FINDER/); noCheckout();
r = check(changedFinderHead,{},['--trusted-finder-root',pinned,'--trusted-finder-head',defaultHead]);
assert.equal(r.status,0,r.stderr); assert.match(r.stdout,new RegExp(`DEFAULT-FINDER:${changedFinderHead}:review`));
assert.match(r.stdout,/scripts\/codex-review.sh/); assert.doesNotMatch(r.stdout,/HEAD-FINDER|LEGACY-FINDER/); noCheckout();
r = check(changedFinderHead,{},['--trusted-finder-root',pinned]);
assert.equal(r.status,2); assert.match(r.stderr,/usage:/); noCheckout();

rg('rm','scripts/codex-review.sh'); rg('commit','-qm','remove finder');
r = check(); assert.notEqual(r.status,0); assert.match(r.stderr,/ships no scripts\/codex-review.sh/); noCheckout();
console.log('PASS: detached exact-head trusted finder execution, default and pinned trust sources, missing head/finder, candidate finder and library isolation, disabled hooks, physical bytes, finder status, and cleanup');

// Retained-receipt verification & publication inputs across shifted lines (#2477):
// round 1 inserts lines above an unchanged original line (and applies offsetting
// edits above another original line), round 2 reports those unchanged lines,
// round 2 inserts lines above a round-1 fix line, and round 3 reports the shifted
// fix line. Re-evaluation reuses retained receipts without rewriting them,
// repeating the finder, or resetting counters; insufficient evidence stays unverified.
{
  const shiftRepo = join(tmp, 'shifted-repo');
  mkdirSync(shiftRepo);
  const sg = (...a) => sh('git', a, shiftRepo);
  const srun = (cmd, argv, extra = {}) => spawnSync(cmd, argv, { cwd: shiftRepo, env: { ...env, ...extra }, encoding: 'utf8' });
  sg('init', '-q', '--object-format=sha1', '-b', 'main');
  sg('config', 'user.name', 'Test');
  sg('config', 'user.email', 'test@example.invalid');
  sg('config', 'commit.gpgsign', 'false');
  put(join(shiftRepo, 'agent-registry.json'), registry);
  writeFileSync(join(shiftRepo, '.devflow.toml'), sourcePolicy);
  sg('add', '.');
  sg('commit', '-qm', 'initial');
  const shiftBase = sg('rev-parse', 'HEAD');
  sg('remote', 'add', 'origin', 'https://github.com/example/repo');
  sg('update-ref', 'refs/remotes/origin/main', shiftBase);
  sg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
  sg('switch', '-qc', '2477-shift');

  const origLines = Array.from({ length: 12 }, (_, i) => `orig_line_${i + 1}();`);
  writeFileSync(join(shiftRepo, 'target.js'), `${origLines.join('\n')}\n`);
  writeFileSync(join(shiftRepo, 'offset.js'), `${origLines.join('\n')}\n`);
  sg('add', '.');
  sg('commit', '-qm', 'feat: original implementation');
  const h1 = sg('rev-parse', 'HEAD');

  const shiftResolved = srun(process.execPath, [
    join(support, 'devflow-policy.mjs'), 'resolve', '--policy', '.devflow.toml', '--registry', 'agent-registry.json',
    '--json', '--rigor', 'thorough', '--tier-overrides', 'implementer=frontier',
  ]);
  assert.ok([0, 3].includes(shiftResolved.status) && shiftResolved.stdout.trim(), shiftResolved.stderr);
  const shiftPolicyFile = join(tmp, 'shift-policy.json');
  writeFileSync(shiftPolicyFile, shiftResolved.stdout);
  const shiftPolicy = read(shiftPolicyFile);
  const shiftFinder = shiftPolicy.stages.challenge.finders[0];

  const shiftRunId = 'run-2477-shift';
  const shiftSlate = `solo-${shiftRunId}`;
  const shiftToken = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', shiftSlate, '--session', 'shift-fixture', '--issues', '2477'], shiftRepo);
  const shiftId = JSON.parse(sh(process.execPath, [
    writer, 'solo-init', '--owner-token', shiftToken, '--session', 'shift-fixture', '--run-id', shiftRunId,
    '--issue', '2477', '--title', 'shift fixture', '--url', 'https://github.com/example/repo/issues/2477',
    '--branch', '2477-shift', '--base', shiftBase, '--policy', shiftPolicyFile, '--actor-id', '12345',
    '--strategy-source', 'default_strategy',
  ], shiftRepo));
  const shiftDir = shiftId.record_directory;
  const swrite = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', shiftToken, '--slate', shiftSlate, '--session', 'shift-fixture', '--run-id', shiftRunId, ...a], shiftRepo);
  swrite('transition', '--stage', 'claim');
  for (const stage of ['implement', 'verify', 'challenge']) swrite('transition', '--stage', stage, '--exit', 'fixture');

  const makePass = (round, headSha, findings) => ({
    schema: 2,
    role: 'challenger',
    status: 'completed',
    head: headSha,
    produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
    producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' },
    run: { run_id: shiftRunId, initiated_by: 'human' },
    payload: {
      stage: 'challenge',
      round,
      reviewed_head: headSha,
      finder: shiftFinder,
      slot: shiftFinder,
      findings,
      counts: {
        P0: findings.filter((f) => f.priority === 'P0').length,
        P1: findings.filter((f) => f.priority === 'P1').length,
        P2: findings.filter((f) => f.priority === 'P2').length,
        P3: findings.filter((f) => f.priority === 'P3').length,
      },
      attack_scenarios: [{ id: `attack-${round}`, description: 'shift fixture attack', outcome: findings.length ? 'surfaced-finding' : 'held', finding_id: findings[0]?.id ?? null }],
    },
  });
  const makeAdj = (round, headSha, entries) => ({
    schema: 2,
    run_id: shiftRunId,
    stage: 'challenge',
    round,
    reviewed_head: headSha,
    adjudications: entries,
  });
  const sPass = join(tmp, 'shift-pass.json');
  const sAdj = join(tmp, 'shift-adj.json');
  const sRecord = (headSha, withAdj = true) => srun('bash', [
    recorder, '--repo-root', shiftRepo, '--slate', shiftSlate, '--session', 'shift-fixture',
    '--run-id', shiftRunId, '--pass', sPass, '--head', headSha, '--policy', join(shiftRepo, '.devflow.toml'),
    ...(withAdj ? ['--adjudication', sAdj] : []),
  ], { RUN_RECORD_OWNER_TOKEN: shiftToken });

  // Round 1: P1 finding at target.js:2, fixed by inserting 3 lines above orig_line_10
  // (orig_line_10 moves from line 10 -> line 13) and offsetting edits above offset.js:10.
  const r1Finding = { id: `challenge-r1-${shiftFinder}-1`, path: 'target.js', line: 2, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r1 defect' };
  put(sPass, makePass(1, h1, [r1Finding]));
  put(sAdj, makeAdj(1, h1, [{ finding_id: r1Finding.id, reviewer_priority: 'P1', adjudicated_priority: 'P1', disposition: 'fix', reason: 'confirmed', evidence: 'r1 proof', override: null }]));
  let sr = sRecord(h1, true);
  assert.equal(sr.status, 0, sr.stdout + sr.stderr);

  writeFileSync(join(shiftRepo, 'target.js'), `${['r1_guard();', 'r1_fix_introduced();', 'r1_note();', ...origLines].join('\n')}\n`);
  writeFileSync(join(shiftRepo, 'offset.js'), `${[origLines[0], 'offset_add_1();', 'offset_add_2();', origLines[1], origLines[2], origLines[3], ...origLines.slice(6)].join('\n')}\n`);
  sg('add', '.');
  sg('commit', '-qm', 'fix: round 1 edits shifting lines');
  const h2 = sg('rev-parse', 'HEAD');

  // Round 2: reports the unchanged original line now at target.js:13 AND the unchanged
  // original line still at offset.js:10 after offsetting edits above it.
  const r2Shifted = { id: `challenge-r2-${shiftFinder}-1`, path: 'target.js', line: 13, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'unchanged original line shifted from 10 to 13' };
  const r2Offset = { id: `challenge-r2-${shiftFinder}-2`, path: 'offset.js', line: 10, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'unchanged original line still at 10 after offsetting edits' };
  put(sPass, makePass(2, h2, [r2Shifted, r2Offset]));
  sr = sRecord(h2, false);
  assert.equal(sr.status, 23, sr.stdout + sr.stderr);
  const r2Verification = read(join(shiftDir, 'verification.challenge.json'));
  assert.equal(r2Verification.action, 'adjudicate');
  const byId2 = new Map(r2Verification.verified_findings.map((f) => [f.id, f]));
  assert.deepEqual(byId2.get(r2Shifted.id), { id: r2Shifted.id, provenance_status: 'verified', verified_provenance: 'original', fingerprint_status: 'verified', verified_fingerprint: 'new' });
  assert.deepEqual(byId2.get(r2Offset.id), { id: r2Offset.id, provenance_status: 'verified', verified_provenance: 'original', fingerprint_status: 'verified', verified_fingerprint: 'new' });

  // Retain exact receipt bytes before adjudication and replay.
  const r1PassPath = join(shiftDir, 'passes', `challenge-r1-${shiftFinder}.json`);
  const r2PassPath = join(shiftDir, 'passes', `challenge-r2-${shiftFinder}.json`);
  const r1PassBytes = readFileSync(r1PassPath);
  const r2PassBytes = readFileSync(r2PassPath);
  const passReceiptsBefore = read(join(shiftDir, 'run.json')).receipts.filter((x) => x.kind === 'pass').length;

  put(sAdj, makeAdj(2, h2, [
    { finding_id: r2Shifted.id, reviewer_priority: 'P1', adjudicated_priority: 'P1', disposition: 'fix', reason: 'confirmed', evidence: 'verified original shifted line', override: null },
    { finding_id: r2Offset.id, reviewer_priority: 'P2', adjudicated_priority: 'P2', disposition: 'defer', reason: 'non-gating', evidence: 'verified original offset line', override: null },
  ]));
  sr = sRecord(h2, true);
  assert.equal(sr.status, 0, sr.stdout + sr.stderr);
  const r2Verdict = JSON.parse(sr.stdout);
  assert.equal(r2Verdict.rounds_counted, 2);
  assert.deepEqual(readFileSync(r1PassPath), r1PassBytes, 'round 1 receipt must stay byte-identical');
  assert.deepEqual(readFileSync(r2PassPath), r2PassBytes, 'round 2 receipt must stay byte-identical');
  assert.equal(read(join(shiftDir, 'run.json')).receipts.filter((x) => x.kind === 'pass').length, passReceiptsBefore, 'pass receipt count must not reset or duplicate');

  // Re-evaluate directly against retained receipts without rewriting receipts or repeating finder.
  const reeval = srun(process.execPath, [
    join(support, 'dev-flow-exit.mjs'), '--run', shiftDir, '--stage', 'challenge',
    '--policy', join(shiftRepo, '.devflow.toml'), '--rigor', 'thorough', '--current-head', h2,
    '--repo-root', shiftRepo, '--history', join(shiftDir, 'history.challenge.json'),
    '--heads', join(shiftDir, 'heads.json'), '--verification-only', '--json',
  ]);
  assert.equal(reeval.status, 0, reeval.stdout + reeval.stderr);
  const reevalJson = JSON.parse(reeval.stdout);
  assert.equal(reevalJson.rounds_counted, 2);
  assert.equal(reevalJson.verified_findings.find((f) => f.id === r2Shifted.id).provenance_status, 'verified');
  assert.equal(reevalJson.verified_findings.find((f) => f.id === r2Offset.id).provenance_status, 'verified');

  // Control: insufficient evidence (omitting --repo-root) on the same retained receipts stays unverified.
  const noRepoControl = srun(process.execPath, [
    join(support, 'dev-flow-exit.mjs'), '--run', shiftDir, '--stage', 'challenge',
    '--policy', join(shiftRepo, '.devflow.toml'), '--rigor', 'thorough', '--current-head', h2,
    '--history', join(shiftDir, 'history.challenge.json'), '--heads', join(shiftDir, 'heads.json'),
    '--verification-only', '--json',
  ]);
  assert.equal(noRepoControl.status, 0, noRepoControl.stdout + noRepoControl.stderr);
  const noRepoJson = JSON.parse(noRepoControl.stdout);
  assert.equal(noRepoJson.verified_findings.find((f) => f.id === r2Shifted.id).provenance_status, 'unverified');

  // Round 2 fix inserts lines above r1_fix_introduced() (shifts 2 -> 4).
  // Round 3 reports target.js:4 wrongly claiming "original" -> corrected to "round:1".
  writeFileSync(join(shiftRepo, 'target.js'), `${['r2_prefix_1();', 'r2_prefix_2();', 'r1_guard();', 'r1_fix_introduced();', 'r1_note();', ...origLines].join('\n')}\n`);
  sg('add', '.');
  sg('commit', '-qm', 'fix: round 2 edits above round 1 fix');
  const h3 = sg('rev-parse', 'HEAD');
  const r3FixShifted = { id: `challenge-r3-${shiftFinder}-1`, path: 'target.js', line: 4, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'line introduced in round 1 then shifted in round 2' };
  put(sPass, makePass(3, h3, [r3FixShifted]));
  sr = sRecord(h3, false);
  assert.equal(sr.status, 23, sr.stdout + sr.stderr);
  const r3Verification = read(join(shiftDir, 'verification.challenge.json'));
  const r3Verified = r3Verification.verified_findings.find((f) => f.id === r3FixShifted.id);
  assert.deepEqual(r3Verified, { id: r3FixShifted.id, provenance_status: 'corrected', verified_provenance: 'round:1', fingerprint_status: 'verified', verified_fingerprint: 'new' });
  console.log('PASS: shifted-line provenance verification, retained-receipt re-evaluation, and insufficient-evidence control');
}
JS
