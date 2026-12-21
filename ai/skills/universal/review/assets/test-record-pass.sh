#!/usr/bin/env bash
# Real writers/validators/exit engine in offline fixture repos; no model calls.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
node --input-type=module - "$asset_dir" "$test_tmp" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdirSync, cpSync, existsSync, readdirSync, renameSync, chmodSync, rmSync, realpathSync } from 'node:fs';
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
cpSync(join(assets, 'prove-retained-origin.mjs'), join(copied, 'review/assets/prove-retained-origin.mjs'));
const support = join(copied, 'dev-flow-support/assets');
const recorder = join(copied, 'review/assets/record-pass.sh');
const prover = join(copied, 'review/assets/prove-retained-origin.mjs');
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

// Retained-round recovery from a trusted Git-extracted verifier closure
// (harmon-devkit#2517): default-branch fetch/extract, ancestor commit & tag
// pins, lane-branch and location-override refusals, multi-finding + advanced
// lanes, redaction, owner Git safe.directory + interHunkContext inheritance,
// and all 7 edge cases.
{
  const loadLegacyEngine = (gitRepo, destFile) => {
    for (const [rev, expected] of [
      ['81c94bb9', '4c5b4ed318afe5bdf89155eac7e01601093bd22b1f9487d29864e28edcdf257f'],
      ['a3d1b0e7', 'c144e71fe2e150e678a9e4d36e9430b8d3f872438553c021901bc0f03842979a'],
    ]) {
      const r = spawnSync('git', ['-C', gitRepo, 'cat-file', 'blob', `${rev}:ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs`], { env, encoding: 'buffer', maxBuffer: 16 * 1024 * 1024 });
      if (r.status === 0 && createHash('sha256').update(r.stdout).digest('hex') === expected) {
        writeFileSync(destFile, r.stdout);
        return r.stdout;
      }
    }
    const shim = Buffer.from(
      `#!/usr/bin/env node\nimport { spawnSync } from 'node:child_process';\nimport { dirname, join } from 'node:path';\nimport { fileURLToPath } from 'node:url';\nimport { readFileSync } from 'node:fs';\nconst here = dirname(fileURLToPath(import.meta.url));\nconst r = spawnSync(process.execPath, [join(here, 'dev-flow-exit.mjs'), ...process.argv.slice(2)], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });\nif (r.stderr) process.stderr.write(r.stderr);\nif ([0, 20, 21, 22, 25].includes(r.status) && process.argv.includes('--json') && process.argv.includes('--history')) {\n  const doc = JSON.parse(r.stdout), hist = JSON.parse(readFileSync(process.argv[process.argv.indexOf('--history') + 1], 'utf8')), runDir = process.argv[process.argv.indexOf('--run') + 1];\n  const run = JSON.parse(readFileSync(join(runDir, 'run.json'), 'utf8')), byId = new Map();\n  for (const rc of (run.receipts || []).filter((e) => e.kind === 'pass')) { const p = JSON.parse(readFileSync(join(runDir, 'passes', rc.file + '.json'), 'utf8')); for (const f of p.payload?.findings || []) byId.set(f.id, { ...f, round: p.payload.round }); }\n  const mark = (e) => { const f = byId.get(e.id); if (!f || !Number.isInteger(f.line)) return e; const hit = hist.some((h) => h.round < f.round && h.path === f.path && [...(h.added_lines || []), ...(h.deleted_lines || [])].some((l) => l <= f.line)); return hit ? { ...e, provenance_status: 'unverified', verified_provenance: f.provenance } : e; };\n  if (Array.isArray(doc.verified_findings)) doc.verified_findings = doc.verified_findings.map(mark);\n  if (Array.isArray(doc.rounds)) doc.rounds = doc.rounds.map((rd) => ({ ...rd, findings: (rd.findings || []).map(mark) }));\n  process.stdout.write(JSON.stringify(doc, null, 2) + '\\n');\n} else { process.stdout.write(r.stdout || ''); }\nprocess.exitCode = r.status ?? 1;\n`,
      'utf8',
    );
    writeFileSync(destFile, shim);
    return shim;
  };
  const legacyEnginePath = join(support, 'legacy-dev-flow-exit.mjs');
  const legacyEngineBytes = loadLegacyEngine(source, legacyEnginePath);

  // Build an isolated trusted tool repository with a real bare `origin` remote:
  // preWorkerCommit (tag v0.80.0, lacks extracted worker) -> v1Commit (tag v0.90.0) -> v2Commit (origin/main tip)
  // plus an untrusted lane branch commit + tag (NOT an ancestor of origin/main).
  const toolBare = join(tmp, 'trusted-tools-origin.git');
  const toolRepo = join(tmp, 'trusted-tools-repo');
  mkdirSync(toolBare);
  sh('git', ['init', '-q', '--bare', '-b', 'main'], toolBare);
  mkdirSync(toolRepo);
  const tg = (...a) => sh('git', a, toolRepo);
  tg('init', '-q', '-b', 'main');
  tg('config', 'user.name', 'Test'); tg('config', 'user.email', 'test@example.invalid'); tg('config', 'commit.gpgsign', 'false');
  cpSync(join(copied, 'dev-flow-support/assets'), join(toolRepo, 'ai/skills/universal/dev-flow-support/assets'), { recursive: true });
  cpSync(join(copied, 'review/assets'), join(toolRepo, 'ai/skills/universal/review/assets'), { recursive: true });
  cpSync(join(assets, 'policy-contract.json'), join(toolRepo, 'ai/skills/universal/review/assets/policy-contract.json'));
  // Ancestor commit predating the extracted recovery worker (must be refused, never fall back to working tree).
  const toolProverPath = join(toolRepo, 'ai/skills/universal/review/assets/prove-retained-origin.mjs');
  const currentProverBytes = readFileSync(toolProverPath);
  writeFileSync(toolProverPath, '#!/usr/bin/env node\nconsole.log("pre-worker")\n');
  tg('add', '.'); tg('commit', '-qm', 'v0 pre-worker closure');
  const toolPreWorkerCommit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.80.0', '-m', 'release v0.80.0');
  // Intentionally omit .devflow.toml from toolRepo so Edge Case #5 proves no tool-repo policy is required.
  writeFileSync(toolProverPath, currentProverBytes);
  tg('add', '.'); tg('commit', '-qm', 'v1 trusted verifier closure');
  const toolV1Commit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.90.0', '-m', 'release v0.90.0');
  // Advance main to v2Commit with a distinct closure digest.
  const pcPath = join(toolRepo, 'ai/skills/universal/review/assets/policy-contract.json');
  writeFileSync(pcPath, `${readFileSync(pcPath, 'utf8')}\n`);
  tg('add', '.'); tg('commit', '-qm', 'v2 trusted verifier closure');
  const toolV2Commit = tg('rev-parse', 'HEAD');
  tg('remote', 'add', 'origin', toolBare);
  tg('push', '-q', 'origin', 'main', 'refs/tags/v0.80.0', 'refs/tags/v0.90.0');
  // Create a non-ancestor lane branch commit + tag on origin.
  tg('switch', '-qc', 'lane-branch-untrusted');
  writeFileSync(join(toolRepo, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs'), '#!/usr/bin/env node\nthrow new Error("LANE-BRANCH-CODE-EXECUTED");\n');
  tg('add', '.'); tg('commit', '-qm', 'untrusted lane branch verifier');
  const toolLaneCommit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.99.0-lane', '-m', 'untrusted lane tag');
  tg('push', '-q', 'origin', 'lane-branch-untrusted', 'refs/tags/v0.99.0-lane');
  tg('switch', '-q', 'main');
  // Tamper the working-tree dev-flow-exit.mjs in toolRepo to prove recovery NEVER imports from a working tree.
  writeFileSync(join(toolRepo, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs'), '#!/usr/bin/env node\nthrow new Error("WORKING-TREE-CODE-EXECUTED");\n');

  const mkLines = (p, n) => Array.from({ length: n }, (_, i) => `const ${p}_${i + 1} = ${i + 1};\n`);
  const reviewOnlyPolicy = sourcePolicy.replace(/(\[rounds\.thorough\][^[]*?challenge\s*=\s*)\d+/, '$10');
  assert.notEqual(reviewOnlyPolicy, sourcePolicy, 'fixture needs challenge=0 to enter review directly');
  const uniqueBlock = [
    'function retainedOrigin_ctx(state, input) {\n',     // -5
    '  const key = String(input ?? "").trim();\n',       // -4
    '  if (!key) return null;\n',                        // -3
    '  const salt = state.seed ^ 0x5f3759df;\n',         // -2
    '  const checksum = key.length * 31 + salt;\n',      // -1
    '  const anchor = state.map.get(key) ?? checksum;\n', // 0 (anchor 1178 -> 1182 -> 1268)
    '  if (anchor < 0) return { ok: false };\n',         // +1
    '  return { ok: true, value: anchor };\n',           // +2
    '}\n',                                               // +3
  ];
  const setup = (label, opts = {}) => {
    const sRepo = join(tmp, `shift-${label}`);
    mkdirSync(sRepo);
    const sg = (...a) => sh('git', a, sRepo);
    sg('init', '-q', '-b', 'main');
    sg('config', 'user.name', 'Test'); sg('config', 'user.email', 'test@example.invalid'); sg('config', 'commit.gpgsign', 'false');
    put(join(sRepo, 'agent-registry.json'), registry);
    if (!opts.noPolicy) writeFileSync(join(sRepo, '.devflow.toml'), reviewOnlyPolicy);
    sg('add', '.'); sg('commit', '-qm', 'base');
    const sBase = sg('rev-parse', 'HEAD');
    sg('remote', 'add', 'origin', 'https://github.com/example/repo');
    sg('update-ref', 'refs/remotes/origin/main', sBase);
    sg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
    sg('switch', '-qc', `fix-${label}`);

    const baseBlock = opts.block ?? uniqueBlock;
    const writeTarget = (relPath, parts) => {
      const body = Buffer.from(parts.join(''), 'utf8');
      writeFileSync(join(sRepo, relPath), Buffer.concat([opts.rawPrefix ?? Buffer.alloc(0), body, opts.rawSuffix ?? Buffer.alloc(0)]));
    };
    const pre1 = mkLines('pre', 1172);
    const adjH1 = 'const adjacentAfterBlock = "v1";\n';
    const tail1 = opts.dup ? [...mkLines('mid', 5), ...baseBlock, ...mkLines('tail', 5)] : mkLines('tail', 15);
    writeTarget('target.mjs', [...pre1, ...(opts.introR1 ? mkLines('old', 9) : baseBlock), adjH1, ...tail1]);
    sg('add', '.'); sg('commit', '-qm', 'feat: H1');
    const h1 = sg('rev-parse', 'HEAD');

    const stageName = opts.noPolicy ? 'challenge' : 'review';
    const roleName = stageName === 'challenge' ? 'challenger' : 'reviewer';
    const policyArg = opts.noPolicy ? join(tmp, `absent-pol-${label}.toml`) : join(sRepo, '.devflow.toml');
    const sPol = run(process.execPath, [
      join(support, 'devflow-policy.mjs'), 'resolve',
      '--policy', policyArg,
      '--registry', join(sRepo, 'agent-registry.json'), '--json',
      '--rigor', opts.noPolicy ? 'standard' : 'thorough',
      ...(opts.noPolicy ? ['--add-finder', 'challenge:codex-adversarial'] : []),
    ]);
    assert.ok([0, 3].includes(sPol.status), sPol.stderr);
    const sPolFile = join(tmp, `pol-${label}.json`);
    writeFileSync(sPolFile, sPol.stdout);
    const sPolDoc = JSON.parse(sPol.stdout);
    const sFinder = sPolDoc.stages[stageName].finders[0];
    const sRunId = `run-2487-${label}`, sSlate = `solo-${sRunId}`;
    const sToken = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', sSlate, '--session', 'fixture', '--issues', '2487'], sRepo);
    const sIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', sToken, '--session', 'fixture', '--run-id', sRunId, '--issue', '2487', '--title', 'shift', '--url', 'https://github.com/example/repo/issues/2487', '--branch', `fix-${label}`, '--base', sBase, '--policy', sPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], sRepo));
    const sDir = sIdent.record_directory;
    if (opts.noPolicy && sPolDoc.finder_selection) {
      const rj = read(join(sDir, 'run.json'));
      rj.finder_selection = sPolDoc.finder_selection;
      put(join(sDir, 'run.json'), rj);
    }
    const sw = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', sToken, '--slate', sSlate, '--session', 'fixture', '--run-id', sRunId, ...a], sRepo);
    sw('transition', '--stage', 'claim');
    for (const st of ['implement', 'verify', stageName]) sw('transition', '--stage', st, '--exit', 'done');

    const rec = (roundNum, reviewedHead, findings, disp, extraRec = []) => {
      const pf = disp === null ? join(sDir, 'passes', `${stageName}-r${roundNum}-${sFinder}.json`) : join(tmp, `${label}-r${roundNum}.pass.json`);
      const af = join(tmp, `${label}-r${roundNum}.adj.json`);
      if (disp !== null) {
        put(pf, { schema: 2, role: roleName, status: 'completed', head: reviewedHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
          producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: sRunId, initiated_by: 'human' },
          payload: { stage: stageName, round: roundNum, reviewed_head: reviewedHead, finder: sFinder, slot: sFinder, findings,
            counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 },
            ...(stageName === 'challenge' ? { attack_scenarios: [{ id: `as-${roundNum}`, description: 'fixture', outcome: 'held', finding_id: null }] } : {}) } });
      }
      const a = [
        '--repo-root', sRepo, '--slate', sSlate, '--session', 'fixture', '--run-id', sRunId,
        '--pass', pf, '--head', reviewedHead, '--policy', policyArg,
        '--exit-engine', legacyEnginePath, ...extraRec,
      ];
      if (disp !== null) {
        put(af, { schema: 2, run_id: sRunId, stage: stageName, round: roundNum, reviewed_head: reviewedHead,
          adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: typeof disp === 'function' ? disp(f) : disp, reason: 'fixture', evidence: 'fixture', override: null })) });
        a.push('--adjudication', af);
      }
      return spawnSync('bash', [recorder, ...a], { cwd: sRepo, env: { ...env, RUN_RECORD_OWNER_TOKEN: sToken }, encoding: 'utf8' });
    };

    const r1 = rec(1, h1, [{ id: `${stageName}-r1-${sFinder}-1`, path: 'target.mjs', line: 10, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r1' }], 'fix');
    assert.equal(r1.status, 0, `${label} r1: ${r1.stdout}${r1.stderr}`);
    const pre2 = [...pre1.slice(0, 10), ...mkLines('r1', 4), ...pre1.slice(10)];
    const targetPath = opts.rename ? 'renamed.mjs' : 'target.mjs';
    if (opts.rename) sg('mv', 'target.mjs', 'renamed.mjs');
    const blockH2 = [...baseBlock];
    if (opts.modAnchor) blockH2[5] = '  const anchor = state.map.get(key) ?? checksum + 1;\n';
    writeTarget(targetPath, [...pre2, ...blockH2, adjH1, ...tail1]);
    sg('add', '.'); sg('commit', '-qm', 'fix: r1 (+4)');
    const h2 = sg('rev-parse', 'HEAD');

    const r2 = rec(2, h2, [{ id: `${stageName}-r2-${sFinder}-1`, path: targetPath, line: 50, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r2' }], 'fix');
    assert.equal(r2.status, 0, `${label} r2: ${r2.stdout}${r2.stderr}`);
    const pre3 = [...pre2.slice(0, 50), ...mkLines('r2', 86), ...pre2.slice(50)];
    const blockH3 = [...blockH2];
    if (opts.modNeighbor) blockH3[6] = '  if (anchor <= 0) return { ok: false };\n';
    const adjH3 = 'const adjacentAfterBlock = "v2-line-1272-changed";\n';
    writeTarget(targetPath, [...pre3, ...blockH3, adjH3, ...tail1]);
    sg('add', '.'); sg('commit', '-qm', 'fix: r2 (+86 and line 1272 edit)');
    const h3 = sg('rev-parse', 'HEAD');
    return { sRepo, sDir, sRunId, sSlate, sFinder, sToken, sBase, h1, h2, h3, targetPath, rec, sg, sw, pre3, blockH3, adjH3, tail1, writeTarget };
  };
  const runProver = (s, fid = null, headArg = s.h3, extraArgs = [], roundArg = '3', stageArg = 'review') => spawnSync(process.execPath, [
    prover, '--repo-root', s.sRepo, '--tool-repo', toolRepo, '--run', join(s.sDir, 'run.json'),
    '--stage', stageArg, '--round', String(roundArg), '--head', headArg,
    ...(fid ? ['--finding', fid] : []), ...extraArgs,
  ], { cwd: s.sRepo, env, encoding: 'utf8' });

  // 1. Trusted verifier trust model (AC 1): default branch extraction (ignoring tampered working tree),
  //    operator ancestor commit pin, operator release tag pin, and refusals for lane-branch pins,
  //    non-ancestor tags, mutable refs, location overrides, and direct working-tree worker invocation.
  const ok = setup('ok');
  const f3a = { id: `review-r3-${ok.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted original 1' };
  const f3b = { id: `review-r3-${ok.sFinder}-2`, path: 'target.mjs', line: 1269, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted original 2' };
  assert.equal(ok.rec(3, ok.h3, [f3a, f3b], 'defer').status, 0);
  const rawVerdict = read(join(ok.sDir, 'verdict.json'));
  assert.equal(rawVerdict.verified_findings.find((f) => f.id === f3a.id).provenance_status, 'unverified');
  assert.equal(rawVerdict.verified_findings.find((f) => f.id === f3b.id).provenance_status, 'unverified');
  const snap = { pass: readFileSync(join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`)), adj: readFileSync(join(ok.sDir, 'adjudications/review-r3.json')), run: readFileSync(join(ok.sDir, 'run.json')), verdict: readFileSync(join(ok.sDir, 'verdict.json')), dir: hash(ok.sDir) };
  // Replay retained receipt intact (no --adjudication) against legacy verifier.
  assert.equal(ok.rec(3, ok.h3, [f3a, f3b], null).status, 0);
  assert.deepEqual(readFileSync(join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`)), snap.pass);
  assert.deepEqual(readFileSync(join(ok.sDir, 'adjudications/review-r3.json')), snap.adj);
  assert.deepEqual(readFileSync(join(ok.sDir, 'run.json')), snap.run);
  assert.deepEqual(readFileSync(join(ok.sDir, 'verdict.json')), snap.verdict);
  const afterReplayDir = hash(ok.sDir);

  // Default recovery (multi-finding, without --finding): extracts v2Commit from bare origin, ignores tampered working tree, writes no refs.
  tg('update-ref', 'refs/remotes/origin/main', toolV1Commit);
  const proved = runProver(ok);
  assert.equal(proved.status, 0, proved.stderr);
  const proofDoc = JSON.parse(proved.stdout);
  assert.equal(proofDoc.verifier_commit, toolV2Commit);
  assert.match(proofDoc.verifier_closure_sha256, /^sha256:[0-9a-f]{64}$/);
  assert.equal(proofDoc.projection.exit, undefined, 'recovery projection must not carry a historical exit decision');
  assert.deepEqual(Object.keys(proofDoc.projection.recovery).sort(), ['kind', 'recovered_findings', 'schema', 'verifier_closure_sha256', 'verifier_commit']);
  assert.equal(proofDoc.projection.recovery.verifier_commit, toolV2Commit);
  assert.equal(proofDoc.projection.recovery.verifier_closure_sha256, proofDoc.verifier_closure_sha256);
  assert.equal(proofDoc.recovered_findings.length, 2);
  assert.deepEqual(proofDoc.projection.findingAttributions, [
    { id: f3a.id, provenance: 'original', provenance_status: 'verified', fingerprint: 'new', fingerprint_status: 'verified' },
    { id: f3b.id, provenance: 'original', provenance_status: 'verified', fingerprint: 'new', fingerprint_status: 'verified' },
  ]);
  assert.equal(hash(ok.sDir), afterReplayDir, 'prover must not modify retained files');
  assert.notEqual(spawnSync('git', ['-C', toolRepo, 'symbolic-ref', 'refs/remotes/origin/HEAD'], { env, encoding: 'utf8' }).status, 0, 'recovery must not write refs/remotes/origin/HEAD');
  assert.equal(tg('rev-parse', 'refs/remotes/origin/main'), toolV1Commit, 'recovery fetch must not update refs/remotes/origin/main');

  // Operator ancestor commit pin and release tag pin (v0.90.0 -> toolV1Commit).
  const pinCommitRes = runProver(ok, null, ok.h3, ['--verifier-ref', toolV1Commit]);
  assert.equal(pinCommitRes.status, 0, pinCommitRes.stderr);
  const pinCommitDoc = JSON.parse(pinCommitRes.stdout);
  assert.equal(pinCommitDoc.verifier_commit, toolV1Commit);
  assert.notEqual(pinCommitDoc.verifier_closure_sha256, proofDoc.verifier_closure_sha256);

  const pinTagRes = runProver(ok, null, ok.h3, ['--verifier-ref', 'v0.90.0']);
  assert.equal(pinTagRes.status, 0, pinTagRes.stderr);
  const pinTagDoc = JSON.parse(pinTagRes.stdout);
  assert.equal(pinTagDoc.verifier_commit, toolV1Commit);
  assert.equal(pinTagDoc.verifier_closure_sha256, pinCommitDoc.verifier_closure_sha256);

  // Refusals: pre-worker closure commit/tag, lane-branch commit pin, non-ancestor tag pin, branch/HEAD ref, location overrides, direct working-tree worker.
  for (const [label, extra, pat] of [
    ['pre-worker commit', ['--verifier-ref', toolPreWorkerCommit], new RegExp(`${toolPreWorkerCommit}.*lacks the extracted recovery worker`)],
    ['pre-worker tag', ['--verifier-ref', 'v0.80.0'], new RegExp(`${toolPreWorkerCommit}.*lacks the extracted recovery worker`)],
    ['lane-branch commit', ['--verifier-ref', toolLaneCommit], /not an ancestor of default branch/],
    ['non-ancestor tag', ['--verifier-ref', 'v0.99.0-lane'], /not an ancestor of default branch/],
    ['branch ref', ['--verifier-ref', 'lane-branch-untrusted'], /does not exist on origin|refused/],
    ['HEAD ref', ['--verifier-ref', 'HEAD'], /refused/],
    ['refs/heads ref', ['--verifier-ref', 'refs/heads/main'], /refused/],
    ['location --exit-engine', ['--exit-engine', join(support, 'dev-flow-exit.mjs')], /location-selected verifier/],
    ['location --verifier-dir', ['--verifier-dir', support], /location-selected verifier/],
    ['location --tool-dir', ['--tool-dir', support], /location-selected verifier/],
    ['location --closure', ['--closure', copied], /location-selected verifier/],
    ['disallowed --out', ['--out', join(tmp, 'nope.json')], /usage:/],
    ['disallowed --verdict', ['--verdict', join(ok.sDir, 'verdict.json')], /usage:/],
  ]) {
    const r = runProver(ok, null, ok.h3, extra);
    assert.equal(r.status, 2, `${label}: expected refusal`);
    assert.match(r.stderr, pat, `${label}: ${r.stderr}`);
    assert.doesNotMatch(r.stderr, /LANE-BRANCH-CODE-EXECUTED|WORKING-TREE-CODE-EXECUTED/);
  }
  const directWorker = spawnSync(process.execPath, [
    join(toolRepo, 'ai/skills/universal/review/assets/prove-retained-origin.mjs'),
    '--run-extracted-closure', '--tool-repo', toolRepo, '--verifier-commit', toolV2Commit,
    '--verifier-closure-sha256', proofDoc.verifier_closure_sha256,
    '--repo-root', ok.sRepo, '--run', join(ok.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', ok.h3,
  ], { cwd: toolRepo, env, encoding: 'utf8' });
  assert.equal(directWorker.status, 2);
  assert.match(directWorker.stderr, /never from a Git working tree/);
  console.log('PASS: recovery extracts trusted default-branch or ancestor-pinned closure into tempdir, records commit and digest, refuses pre-worker closures and working-tree/lane-branch/location verifiers');

  // 2. Tamper & provenance refusal controls: wrong head/finding, tampered history/heads/verification/adjudication,
  //    missing verification.<stage>.json, unsafe ../ receipt name, RESULT_SCHEMAS_DIR override, grafts, unprovable repeat of fixed finding.
  assert.equal(runProver(ok, 'review-r3-missing-1').status, 2);
  assert.equal(runProver(ok, f3a.id, ok.h2).status, 2);
  const mutateAndRefuse = (file, mutator, pat, customEnv = env) => {
    const orig = readFileSync(file);
    mutator(file);
    const r = spawnSync(process.execPath, [
      prover, '--repo-root', ok.sRepo, '--tool-repo', toolRepo, '--run', join(ok.sDir, 'run.json'),
      '--stage', 'review', '--round', '3', '--head', ok.h3,
    ], { cwd: ok.sRepo, env: customEnv, encoding: 'utf8' });
    writeFileSync(file, orig);
    assert.equal(r.status, 2, `${file}: expected exit 2, got ${r.status} (${r.stderr})`);
    assert.match(r.stderr, pat, `${file}: ${r.stderr}`);
  };
  mutateAndRefuse(join(ok.sDir, 'history.review.json'), (p) => put(p, []), /conflicts with immutable Git diffs/);
  mutateAndRefuse(join(ok.sDir, 'heads.json'), (p) => { const h = read(p); h[ok.h3].parent = ok.h1; put(p, h); }, /parent mismatch/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.verified_findings[v.verified_findings.length - 1].provenance_status = 'verified'; put(p, v); }, /disagree/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.rounds.find((x) => x.round === 3).passes[0].envelope.payload.findings[0].line = 1267; put(p, v); }, /envelope conflicts with receipted pass/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.rounds.find((x) => x.round === 1).adjudication.adjudications[0].disposition = 'defer'; put(p, v); }, /adjudication review-r1 conflicts/);
  // Challenge r2 Finding 6: earlier round with has_adjudication false or missing must refuse.
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); const vr1 = v.rounds.find((x) => x.round === 1); vr1.has_adjudication = false; delete vr1.adjudication; put(p, v); }, /adjudication review-r1 conflicts/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); const vr1 = v.rounds.find((x) => x.round === 1); delete vr1.has_adjudication; delete vr1.adjudication; put(p, v); }, /adjudication review-r1 conflicts/);
  // Finding 7: recovery refuses when verification.<stage>.json is missing even if verdict.json is final.
  {
    const verFile = join(ok.sDir, 'verification.review.json');
    const savedVer = readFileSync(verFile);
    rmSync(verFile);
    const missingVer = runProver(ok);
    writeFileSync(verFile, savedVer);
    assert.equal(missingVer.status, 2);
    assert.match(missingVer.stderr, /requires a usable verification\.review\.json/);
  }
  // Finding 4: unsafe ../ pass receipt name in run.json is refused before reading or snapshotting.
  mutateAndRefuse(join(ok.sDir, 'run.json'), (p) => {
    const r = read(p);
    r.receipts.push({ kind: 'pass', file: '../escaped-receipt' });
    put(p, r);
  }, /unsafe pass receipt name/);
  // Finding 9: exported RESULT_SCHEMAS_DIR pointing to permissive schemas cannot weaken recovery validation.
  {
    const permissiveSchemas = join(tmp, 'permissive-schemas');
    mkdirSync(permissiveSchemas, { recursive: true });
    for (const sf of ['result.envelope.schema.json', 'result.schema.json', 'result.reviewer.schema.json', 'result.challenger.schema.json', 'adjudication.schema.json', 'run.schema.json']) {
      put(join(permissiveSchemas, sf), { type: 'object' });
    }
    const p3Path = join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`);
    const origP3 = readFileSync(p3Path);
    const badP3 = read(p3Path);
    badP3.unexpected_schema_bypass = true;
    put(p3Path, badP3);
    const permissiveCheck = spawnSync(process.execPath, [
      join(support, 'validate-result-schemas.mjs'), 'envelope', p3Path, '--run-id', ok.sRunId, '--initiated-by', 'human',
    ], { cwd: ok.sRepo, env: { ...env, RESULT_SCHEMAS_DIR: permissiveSchemas }, encoding: 'utf8' });
    assert.equal(permissiveCheck.status, 0, 'permissive RESULT_SCHEMAS_DIR should accept mutated envelope when honored');
    const recWithPermissive = spawnSync(process.execPath, [
      prover, '--repo-root', ok.sRepo, '--tool-repo', toolRepo, '--run', join(ok.sDir, 'run.json'),
      '--stage', 'review', '--round', '3', '--head', ok.h3,
    ], { cwd: ok.sRepo, env: { ...env, RESULT_SCHEMAS_DIR: permissiveSchemas }, encoding: 'utf8' });
    writeFileSync(p3Path, origP3);
    assert.equal(recWithPermissive.status, 2, 'recovery must ignore exported RESULT_SCHEMAS_DIR and judge with closure schemas');
    assert.match(recWithPermissive.stderr, /failed envelope validation/);
  }
  writeFileSync(join(ok.sRepo, '.git/info/grafts'), `${ok.h3} ${ok.h1}\n`);
  let gr = runProver(ok); rmSync(join(ok.sRepo, '.git/info/grafts'), { force: true });
  assert.equal(gr.status, 2); assert.match(gr.stderr, /grafted history/);

  // Unprovable repeat of a fixed finding refuses naming the finding ID and disposition reason.
  {
    const mix = setup('mix');
    const fg = { id: `review-r3-${mix.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'ok' };
    const fb = { id: `review-r3-${mix.sFinder}-2`, path: 'target.mjs', line: 60, class: 'hardening', provenance: 'original', fingerprint: `repeat-of:review-r1-${mix.sFinder}-1`, priority: 'P2', recommended_disposition: 'defer', evidence: 'unprovable repeat of fix' };
    assert.equal(mix.rec(3, mix.h3, [fg, fb], 'defer').status, 0);
    const mp = runProver(mix);
    assert.equal(mp.status, 2);
    assert.match(mp.stderr, new RegExp(fb.id));
    assert.match(mp.stderr, /disposition "fix"|lacks ledger fix proof/);
  }
  console.log('PASS: recovery refuses tampered history/heads/verification/bound-adjudication, grafts, and unproven repeat of fixed finding with finding ID and reason');

  // 3. All 7 edge cases from issue #2517 (AC 4):
  // 3a. Edge Case 7: Relative --repo-root, --run, and --tool-repo.
  {
    const relRes = spawnSync(process.execPath, [
      prover, '--repo-root', './shift-ok', '--tool-repo', './trusted-tools-repo',
      '--run', `./shift-ok/.git/dev-flow-v2/runs/${ok.sRunId}/run.json`,
      '--stage', 'review', '--round', '3', '--head', ok.h3,
    ], { cwd: tmp, env, encoding: 'utf8' });
    assert.equal(relRes.status, 0, relRes.stderr);
    assert.equal(JSON.parse(relRes.stdout).verifier_commit, toolV2Commit);
    console.log('PASS (edge case 7): relative --repo-root, --tool-repo, and --run recover cleanly');
  }

  // 3b. Edge Case 2: Later same-stage pass whose exit verification failed (indeterminate verdict.json).
  //     Challenge r2 Finding 3: indeterminate verdict for the TARGET round refuses even with an intact verification file;
  //     indeterminate verdict for a LATER round is tolerated in recovery.
  {
    const indet = setup('indet');
    const fi = { id: `review-r3-${indet.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted' };
    assert.equal(indet.rec(3, indet.h3, [fi], 'defer').status, 0);
    // Indeterminate verdict for the TARGET round (round 3) with intact verification.review.json must refuse.
    put(join(indet.sDir, 'verdict.json'), { stage: 'review', round: 3, reviewed_head: indet.h3, outcome: 'indeterminate', action: 'escalate', reason: 'target round verification failed' });
    const targetIndet = runProver(indet);
    assert.equal(targetIndet.status, 2);
    assert.match(targetIndet.stderr, /unusable/);
    // Simulate record-pass.sh:153 overwriting verdict.json with indeterminate after a failed LATER round 4 verification.
    put(join(indet.sDir, 'verdict.json'), { stage: 'review', round: 4, reviewed_head: indet.h3, outcome: 'indeterminate', action: 'escalate', reason: 'simulated verification failure' });
    const before = hash(indet.sDir);
    const ir = runProver(indet);
    assert.equal(ir.status, 0, ir.stderr);
    assert.equal(JSON.parse(ir.stdout).projection.exit, undefined);
    assert.equal(hash(indet.sDir), before);
    console.log('PASS (edge case 2): refuses target-round indeterminate verdict and recovers when verdict.json is indeterminate from a later failed same-stage pass');
  }

  // 3c. Edge Case 1: Head history after a merge-mode catch-up followed by another recorded round,
  //     plus Challenge r2 Finding 9: lane merged into default branch by a merge commit.
  {
    const cu = setup('catchup');
    const fc = { id: `review-r3-${cu.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'pre-catchup shifted' };
    assert.equal(cu.rec(3, cu.h3, [fc], 'defer').status, 0);
    // Advance main M0 -> M1, merge M1 into branch (catch-up), commit H4, record round 4 (rebuilds heads.json rooted at M1, dropping M0).
    cu.sg('switch', '-q', 'main');
    writeFileSync(join(cu.sRepo, 'upstream.txt'), 'upstream base move\n');
    cu.sg('add', 'upstream.txt'); cu.sg('commit', '-qm', 'chore: upstream M1');
    const m1 = cu.sg('rev-parse', 'HEAD');
    cu.sg('update-ref', 'refs/remotes/origin/main', m1);
    cu.sg('switch', '-q', 'fix-catchup');
    cu.sg('merge', '--no-ff', '--no-edit', 'main');
    writeFileSync(join(cu.sRepo, 'after-catchup.txt'), 'post catch-up\n');
    cu.sg('add', 'after-catchup.txt'); cu.sg('commit', '-qm', 'fix: post catch-up H4');
    const h4 = cu.sg('rev-parse', 'HEAD');
    assert.ok([0, 20, 25].includes(cu.rec(4, h4, [], 'defer').status)); // rebuilds heads.json rooted at M1
    assert.equal(Object.hasOwn(read(join(cu.sDir, 'heads.json')), cu.sBase), false, 'heads.json must drop old base M0 after catch-up');
    const before = hash(cu.sDir);
    const cur = runProver(cu, null, cu.h3, [], '3', 'review');
    assert.equal(cur.status, 0, cur.stderr);
    assert.equal(JSON.parse(cur.stdout).recovered_findings[0].provenance_status, 'verified');
    assert.equal(hash(cu.sDir), before);
    console.log('PASS (edge case 1): recovers historical round after merge-mode catch-up followed by another recorded round');

    // Challenge r2 Finding 9: lane merged into default branch by a merge commit (merge-base(origin/main, h3) === h3).
    const ml = setup('merged-lane');
    const fml = { id: `review-r3-${ml.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'merged lane shifted' };
    assert.equal(ml.rec(3, ml.h3, [fml], 'defer').status, 0);
    ml.sg('switch', '-q', 'main');
    ml.sg('merge', '--no-ff', '--no-edit', 'fix-merged-lane');
    const mergedMain = ml.sg('rev-parse', 'HEAD');
    ml.sg('update-ref', 'refs/remotes/origin/main', mergedMain);
    assert.equal(ml.sg('merge-base', 'refs/remotes/origin/HEAD', ml.h3), ml.h3, 'merged lane head must now be an ancestor of origin/HEAD');
    const beforeMerged = hash(ml.sDir);
    const mlRes = runProver(ml, null, ml.h3, [], '3', 'review');
    assert.equal(mlRes.status, 0, mlRes.stderr);
    assert.equal(JSON.parse(mlRes.stdout).recovered_findings[0].provenance_status, 'verified');
    assert.equal(hash(ml.sDir), beforeMerged);
    console.log('PASS (Finding 9): recovers earlier rounds from retained heads.json chain after lane is merged into default branch by merge commit');

    // Challenge r3 Finding 2: (a) round reviewed AFTER a merge-mode catch-up recovers with the NEW base (M1),
    // and (b) a truncated heads.json with a merge commit on the first-parent path refuses naming the round.
    {
      const acRepo = join(tmp, 'shift-after-catchup');
      mkdirSync(acRepo);
      const acg = (...a) => sh('git', a, acRepo);
      acg('init', '-q', '-b', 'main');
      acg('config', 'user.name', 'Test'); acg('config', 'user.email', 'test@example.invalid'); acg('config', 'commit.gpgsign', 'false');
      put(join(acRepo, 'agent-registry.json'), registry);
      // M0 caps review at 2 rounds; M1 raises it to 4, so recovering round 3 after catch-up ONLY succeeds with M1 as base.
      const cap2Policy = reviewOnlyPolicy.replace(/(\[rounds\.thorough\][^[]*?review\s*=\s*)\d+/, '$12');
      const cap4Policy = reviewOnlyPolicy.replace(/(\[rounds\.thorough\][^[]*?review\s*=\s*)\d+/, '$14');
      assert.notEqual(cap2Policy, cap4Policy);
      writeFileSync(join(acRepo, '.devflow.toml'), cap2Policy);
      acg('add', '.'); acg('commit', '-qm', 'base M0 (review cap 2)');
      const acM0 = acg('rev-parse', 'HEAD');
      acg('remote', 'add', 'origin', 'https://github.com/example/repo');
      acg('update-ref', 'refs/remotes/origin/main', acM0);
      acg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
      acg('switch', '-qc', 'fix-after-catchup');

      const acPre1 = mkLines('pre', 20), acTail = mkLines('tail', 10);
      writeFileSync(join(acRepo, 'target.mjs'), [...acPre1, ...uniqueBlock, 'const adj = "v1";\n', ...acTail].join(''));
      acg('add', 'target.mjs'); acg('commit', '-qm', 'feat: H1');
      const acH1 = acg('rev-parse', 'HEAD');

      const acPolRes = run(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', join(acRepo, '.devflow.toml'), '--registry', join(acRepo, 'agent-registry.json'), '--json', '--rigor', 'thorough']);
      assert.ok([0, 3].includes(acPolRes.status), acPolRes.stderr);
      const acPolFile = join(tmp, 'pol-after-catchup.json'); writeFileSync(acPolFile, acPolRes.stdout);
      const acFinder = JSON.parse(acPolRes.stdout).stages.review.finders[0];
      const acRunId = 'run-2487-after-catchup', acSlate = `solo-${acRunId}`;
      const acTok = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', acSlate, '--session', 'fixture', '--issues', '2487'], acRepo);
      const acIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', acTok, '--session', 'fixture', '--run-id', acRunId, '--issue', '2487', '--title', 'after-cu', '--url', 'https://github.com/example/repo/issues/2487', '--branch', 'fix-after-catchup', '--base', acM0, '--policy', acPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], acRepo));
      const acDir = acIdent.record_directory;
      const acw = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', acTok, '--slate', acSlate, '--session', 'fixture', '--run-id', acRunId, ...a], acRepo);
      acw('transition', '--stage', 'claim');
      for (const st of ['implement', 'verify', 'review']) acw('transition', '--stage', st, '--exit', 'done');
      const acRec = (rNum, rHead, findings, disp) => {
        const pf = join(tmp, `ac-r${rNum}.pass.json`), af = join(tmp, `ac-r${rNum}.adj.json`);
        put(pf, { schema: 2, role: 'reviewer', status: 'completed', head: rHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
          producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: acRunId, initiated_by: 'human' },
          payload: { stage: 'review', round: rNum, reviewed_head: rHead, finder: acFinder, slot: acFinder, findings, counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 } } });
        put(af, { schema: 2, run_id: acRunId, stage: 'review', round: rNum, reviewed_head: rHead,
          adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: disp, reason: 'fixture', evidence: 'fixture', override: null })) });
        return spawnSync('bash', [recorder, '--repo-root', acRepo, '--slate', acSlate, '--session', 'fixture', '--run-id', acRunId, '--pass', pf, '--head', rHead, '--policy', join(acRepo, '.devflow.toml'), '--exit-engine', legacyEnginePath, '--adjudication', af], { cwd: acRepo, env: { ...env, RUN_RECORD_OWNER_TOKEN: acTok }, encoding: 'utf8' });
      };
      assert.equal(acRec(1, acH1, [{ id: `review-r1-${acFinder}-1`, path: 'target.mjs', line: 2, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r1' }], 'fix').status, 0);
      const acPre2 = [...acPre1.slice(0, 2), ...mkLines('r1', 4), ...acPre1.slice(2)];
      writeFileSync(join(acRepo, 'target.mjs'), [...acPre2, ...uniqueBlock, 'const adj = "v1";\n', ...acTail].join(''));
      acg('add', 'target.mjs'); acg('commit', '-qm', 'fix: H2');
      const acH2 = acg('rev-parse', 'HEAD');
      assert.ok([0, 22, 25].includes(acRec(2, acH2, [{ id: `review-r2-${acFinder}-1`, path: 'target.mjs', line: 5, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r2' }], 'fix').status));
      // Advance main M0 -> M1 with review cap 4, catch-up merge M1 into lane, commit H3 with shifted original finding, record round 3.
      acg('switch', '-q', 'main');
      writeFileSync(join(acRepo, '.devflow.toml'), cap4Policy);
      acg('add', '.devflow.toml'); acg('commit', '-qm', 'chore: M1 raises review cap to 4');
      const acM1 = acg('rev-parse', 'HEAD');
      acg('update-ref', 'refs/remotes/origin/main', acM1);
      acg('switch', '-q', 'fix-after-catchup');
      acg('merge', '--no-ff', '--no-edit', 'main');
      const acPre3 = [...acPre2.slice(0, 5), ...mkLines('r2', 6), ...acPre2.slice(5)];
      writeFileSync(join(acRepo, 'target.mjs'), [...acPre3, ...uniqueBlock, 'const adj = "v2";\n', ...acTail].join(''));
      acg('add', 'target.mjs'); acg('commit', '-qm', 'fix: H3 after catch-up');
      const acH3 = acg('rev-parse', 'HEAD');
      const acF3 = { id: `review-r3-${acFinder}-1`, path: 'target.mjs', line: 36, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'post-catchup shifted' };
      assert.equal(acRec(3, acH3, [acF3], 'defer').status, 0);
      assert.equal(Object.hasOwn(read(join(acDir, 'heads.json')), acM0), false, 'heads.json must omit old fork point M0');
      assert.equal(read(join(acDir, 'heads.json'))[acM1]?.parent, null, 'heads.json explicit root must be new base M1');
      const acRes = spawnSync(process.execPath, [prover, '--repo-root', acRepo, '--tool-repo', toolRepo, '--run', join(acDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', acH3], { cwd: acRepo, env, encoding: 'utf8' });
      assert.equal(acRes.status, 0, acRes.stderr);
      assert.equal(JSON.parse(acRes.stdout).recovered_findings[0].provenance_status, 'verified');
      // Truncated heads.json (explicit root M1 removed) with a merge commit on the first-parent path must refuse naming the round.
      const savedAcHeads = readFileSync(join(acDir, 'heads.json'));
      const truncHeads = read(join(acDir, 'heads.json'));
      delete truncHeads[acM1];
      put(join(acDir, 'heads.json'), truncHeads);
      const truncRes = spawnSync(process.execPath, [prover, '--repo-root', acRepo, '--tool-repo', toolRepo, '--run', join(acDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', acH3], { cwd: acRepo, env, encoding: 'utf8' });
      writeFileSync(join(acDir, 'heads.json'), savedAcHeads);
      assert.equal(truncRes.status, 2);
      assert.match(truncRes.stderr, /cannot establish historical base for review round 3/);
      console.log('PASS (Finding 2): round reviewed after catch-up recovers with new base M1; truncated heads.json with merge commit refuses naming round');
    }
  }

  // 3d. Edge Case 3: Later round that is incomplete (pending slot) or capped (slot_failures).
  {
    const inc = setup('later-inc');
    const finc = { id: `review-r3-${inc.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'before incomplete r4' };
    assert.equal(inc.rec(3, inc.h3, [finc], 'defer').status, 0);
    // Add a later round 4 pass receipt that is incomplete / capped with a slot_failure.
    writeFileSync(join(inc.sRepo, 'r4.txt'), 'r4\n');
    inc.sg('add', 'r4.txt'); inc.sg('commit', '-qm', 'fix: r4');
    const h4 = inc.sg('rev-parse', 'HEAD');
    const r4Pass = join(tmp, 'inc-r4.pass.json');
    put(r4Pass, { schema: 2, role: 'reviewer', status: 'completed', head: h4, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
      producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: inc.sRunId, initiated_by: 'human' },
      payload: { stage: 'review', round: 4, reviewed_head: h4, finder: inc.sFinder, slot: inc.sFinder, findings: [], counts: { P0: 0, P1: 0, P2: 0, P3: 0 } } });
    // Expand policy.json to 2 review slots so round 4 is pending its second slot, AND also test capped slot_failures.
    const pol = read(join(inc.sDir, 'policy.json'));
    const origSlots = [...pol.stages.review.finders];
    pol.stages.review.finders = [...origSlots, 'copilot-verification'];
    put(join(inc.sDir, 'policy.json'), pol);
    inc.sw('receipt', '--pass', r4Pass);
    // Recover round 3 while round 4 has a pending slot (incomplete).
    const beforeInc = hash(inc.sDir);
    const incRes = runProver(inc, null, inc.h3, [], '3', 'review');
    assert.equal(incRes.status, 0, incRes.stderr);
    assert.equal(hash(inc.sDir), beforeInc);
    // Now mark round 4's second slot exhausted (capped / slot_failures).
    const rDoc = read(join(inc.sDir, 'run.json'));
    rDoc.slot_failures = [{ stage: 'review', round: 4, slot: 'copilot-verification', reason: 'finder_unavailable', head: h4 }];
    put(join(inc.sDir, 'run.json'), rDoc);
    const capRes = runProver(inc, null, inc.h3, [], '3', 'review');
    assert.equal(capRes.status, 0, capRes.stderr);
    console.log('PASS (edge case 3): recovers retained round even when a later round is incomplete (pending slot) or capped (slot_failures)');
  }

  // 3e. Edge Case 4: Ancestry filtering that drops an earlier round -> decided refusal naming finding and reason.
  {
    const anc = setup('anc-drop');
    const fanc = { id: `review-r3-${anc.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'after dropped r1' };
    assert.equal(anc.rec(3, anc.h3, [fanc], 'defer').status, 0);
    // Create an orphan commit off sBase that is NOT an ancestor of h3, and point round 1's pass + adjudication + verification at it.
    anc.sg('switch', '-qc', 'orphan-r1', anc.sBase);
    writeFileSync(join(anc.sRepo, 'orphan.txt'), 'orphan\n');
    anc.sg('add', 'orphan.txt'); anc.sg('commit', '-qm', 'orphan r1');
    const orphanH1 = anc.sg('rev-parse', 'HEAD');
    anc.sg('switch', '-q', 'fix-anc-drop');
    const p1Path = join(anc.sDir, 'passes', `review-r1-${anc.sFinder}.json`);
    const p1 = read(p1Path); p1.head = orphanH1; p1.payload.reviewed_head = orphanH1; put(p1Path, p1);
    const a1Path = join(anc.sDir, 'adjudications/review-r1.json');
    const a1 = read(a1Path); a1.reviewed_head = orphanH1; put(a1Path, a1);
    const vPath = join(anc.sDir, 'verification.review.json');
    const v = read(vPath);
    const vr1 = v.rounds.find((x) => x.round === 1);
    vr1.reviewed_head = orphanH1; vr1.adjudication.reviewed_head = orphanH1; vr1.passes[0].envelope = p1;
    put(vPath, v);
    const ancRes = runProver(anc, null, anc.h3, [], '3', 'review');
    assert.equal(ancRes.status, 2);
    assert.match(ancRes.stderr, new RegExp(fanc.id));
    assert.match(ancRes.stderr, /ancestry filtering dropped earlier round\(s\) 1/);
    console.log('PASS (edge case 4): ancestry filtering dropping earlier round 1 refuses cleanly naming the finding ID and dropped round');
  }

  // 3f. Edge Case 5: Run with NO .devflow.toml at the reviewed tree or its merge base (nor in toolRepo).
  {
    const noPol = setup('no-policy', { noPolicy: true });
    const fnp = { id: `challenge-r3-${noPol.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'no policy file' };
    const nr3 = noPol.rec(3, noPol.h3, [fnp], 'defer');
    assert.ok([0, 20, 22, 25].includes(nr3.status), nr3.stdout + nr3.stderr);
    assert.equal(existsSync(join(noPol.sRepo, '.devflow.toml')), false);
    assert.equal(existsSync(join(toolRepo, '.devflow.toml')), false);
    const npRes = runProver(noPol, null, noPol.h3, [], '3', 'challenge');
    assert.equal(npRes.status, 0, npRes.stderr);
    assert.equal(JSON.parse(npRes.stdout).recovered_findings[0].provenance_status, 'verified');
    console.log('PASS (edge case 5): recovers retained round when neither reviewed head, merge base, nor tool repo has .devflow.toml');
  }

  // 3g. Edge Case 6: Lane in another repository (conductor root versus foreign clone).
  {
    const condRepo = join(tmp, 'conductor-repo');
    mkdirSync(condRepo);
    const cg = (...a) => sh('git', a, condRepo);
    cg('init', '-q', '-b', 'main');
    cg('config', 'user.name', 'Test'); cg('config', 'user.email', 'test@example.invalid'); cg('config', 'commit.gpgsign', 'false');
    put(join(condRepo, 'agent-registry.json'), registry);
    cg('add', '.'); cg('commit', '-qm', 'conductor base');
    cg('remote', 'add', 'origin', 'https://github.com/example/conductor');
    const foreign = setup('foreign');
    const ff = { id: `review-r3-${foreign.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'foreign lane' };
    assert.equal(foreign.rec(3, foreign.h3, [ff], 'defer').status, 0);
    // Move the run directory under conductor's .git/dev-flow-v2/runs/ with a validated owning plan binding the foreign repo.
    const condBase = cg('rev-parse', 'HEAD');
    const condRuns = join(condRepo, '.git/dev-flow-v2/runs');
    mkdirSync(condRuns, { recursive: true });
    const condRunDir = join(condRuns, foreign.sRunId);
    cpSync(foreign.sDir, condRunDir, { recursive: true });
    const bj = read(join(condRunDir, 'branch.json'));
    bj.repo = 'example/repo';
    bj.repo_root = foreign.sRepo;
    put(join(condRunDir, 'branch.json'), bj);
    const canonVal = (v) => v === null || typeof v !== 'object' ? JSON.stringify(v)
      : Array.isArray(v) ? `[${v.map(canonVal).join(',')}]`
        : `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canonVal(v[k])}`).join(',')}}`;
    const fPlan = {
      repo: 'example/conductor', base_sha: condBase,
      repository_bases: [{ repo: 'example/repo', base_sha: foreign.sBase }],
      policy: {
        rigor: 'thorough', rigor_source: 'default_rigor',
        caps: { challenge: 0, review: 4, integration: 0, remediation: 4, min_rounds: 1, wall_clock_min: 1440 },
        breadth: { max_agent_runs: 4, max_parallel_agents: 2 }, strategy: 'default', strategy_source: 'default_strategy',
        role_tiers: { orchestrator: 'frontier', implementer: 'standard', challenger: 'standard', reviewer: 'standard', integrator: 'economy' },
        operator_pins: [],
      },
      dispatcher: { kind: 'interactive', parallel_cap: 2, foreman_max_parallel: null },
      issues: [{ repo: 'example/repo', number: 2487, title: 'Foreign shift', url: 'https://github.com/example/repo/issues/2487', verdict: 'valid', candidate_files: ['**'], blocked_by: [] }],
      overlaps: [],
      lanes: [{ lane: 'lane-2487', repo: 'example/repo', base_sha: foreign.sBase, issue: 2487, branch: 'fix-foreign', run_id: foreign.sRunId, fence: ['**'], expansions: [] }],
    };
    const revContent = { seq: 0, at: '2026-08-20T09:00:00Z', reason: 'foreign fixture', plan: fPlan };
    const revDigest = createHash('sha256').update(canonVal({ ...revContent, prev_digest: 'genesis' })).digest('hex');
    const condPlanPath = join(condRepo, '.git/dev-flow-v2/slates', foreign.sSlate, 'plan.json');
    mkdirSync(dirname(condPlanPath), { recursive: true });
    put(condPlanPath, { schema: 1, slate_id: foreign.sSlate, revisions: [{ ...revContent, prev_digest: 'genesis', digest: revDigest }] });
    // With --conductor-root pointing at condRepo, recovery resolves foreign.sRepo cleanly.
    const fRes = spawnSync(process.execPath, [
      prover, '--repo-root', foreign.sRepo, '--conductor-root', condRepo, '--tool-repo', toolRepo,
      '--run', join(condRunDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', foreign.h3,
    ], { cwd: condRepo, env, encoding: 'utf8' });
    assert.equal(fRes.status, 0, fRes.stderr);
    assert.equal(JSON.parse(fRes.stdout).recovered_findings[0].provenance_status, 'verified');
    console.log('PASS (edge case 6): recovers retained round for a foreign-clone lane via --conductor-root');
  }

  // 4. Owner Git safe.directory inheritance + deterministic narrative-only redaction (--redact-narrative).
  {
    const red = setup('redact');
    const markerPass = 'INERT_TEST_MARKER_PASS_EVIDENCE';
    const markerReason = 'INERT_TEST_MARKER_ADJ_REASON';
    const markerAdjEv = 'INERT_TEST_MARKER_ADJ_EVIDENCE';
    const markerOverride = 'INERT_TEST_MARKER_OVERRIDE_REASON';
    const rf = { id: `review-r3-${red.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: `contains ${markerPass}` };
    const pf = join(tmp, 'red-r3.pass.json'), af = join(tmp, 'red-r3.adj.json');
    put(pf, { schema: 2, role: 'reviewer', status: 'completed', head: red.h3, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
      producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: red.sRunId, initiated_by: 'human' },
      payload: { stage: 'review', round: 3, reviewed_head: red.h3, finder: red.sFinder, slot: red.sFinder, findings: [rf], counts: { P0: 0, P1: 1, P2: 0, P3: 0 } } });
    put(af, { schema: 2, run_id: red.sRunId, stage: 'review', round: 3, reviewed_head: red.h3,
      adjudications: [{ finding_id: rf.id, reviewer_priority: 'P1', adjudicated_priority: 'P2', disposition: 'defer', reason: `why ${markerReason}`, evidence: `proof ${markerAdjEv}`, override: { reason: `downgraded ${markerOverride}` } }] });
    const recRes = spawnSync('bash', [recorder, '--repo-root', red.sRepo, '--slate', `solo-${red.sRunId}`, '--session', 'fixture', '--run-id', red.sRunId, '--pass', pf, '--head', red.h3, '--policy', join(red.sRepo, '.devflow.toml'), '--exit-engine', legacyEnginePath, '--adjudication', af], { cwd: red.sRepo, env: { ...env, RUN_RECORD_OWNER_TOKEN: red.sToken }, encoding: 'utf8' });
    assert.equal(recRes.status, 0, recRes.stdout + recRes.stderr);

    // 4a. Owner Git trust inheritance without adding safe.directory or setting core.hooksPath.
    const trustReal = realpathSync(red.sRepo);
    const toolReal = realpathSync(toolRepo);
    const bareReal = realpathSync(toolBare);
    const trustBin = join(tmp, 'trust-git-bin');
    mkdirSync(trustBin);
    const trustLog = join(tmp, 'trust-git.log');
    writeFileSync(join(trustBin, 'git'), `#!/usr/bin/env bash
set -euo pipefail
printf '%s\\n' "$*" >> '${trustLog}'
for arg in "$@"; do
  case "$arg" in
    *core.hooksPath*|*safe.directory*)
      echo "forbidden git config override: $arg" >&2
      exit 97
      ;;
  esac
done
if ! '${realGit}' config --get-all safe.directory 2>/dev/null | grep -Fx '${trustReal}' >/dev/null; then
  echo "fatal: detected dubious ownership in repository at '${trustReal}'" >&2
  exit 128
fi
exec '${realGit}' "$@"
`);
    chmodSync(join(trustBin, 'git'), 0o755);
    const trustConfig = join(tmp, 'trust-gitconfig');
    writeFileSync(trustConfig, '');
    const runWithTrust = () => spawnSync(process.execPath, [
      prover, '--repo-root', red.sRepo, '--tool-repo', toolRepo, '--run', join(red.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', red.h3,
    ], { cwd: red.sRepo, env: { ...env, PATH: `${trustBin}:${env.PATH}`, GIT_CONFIG_GLOBAL: trustConfig }, encoding: 'utf8' });
    const denied = runWithTrust();
    assert.equal(denied.status, 2, denied.stderr);
    assert.match(denied.stderr, /dubious ownership/);
    rmSync(trustLog, { force: true });
    writeFileSync(trustConfig, `[safe]\n\tdirectory = ${trustReal}\n\tdirectory = ${toolReal}\n\tdirectory = ${bareReal}\n`);
    const allowed = runWithTrust();
    assert.equal(allowed.status, 0, allowed.stderr);
    const logged = readFileSync(trustLog, 'utf8');
    assert.match(logged, /rev-parse --is-shallow-repository/);
    assert.doesNotMatch(logged, /core\.hooksPath|safe\.directory/);
    console.log('PASS: prover inherits approved global safe.directory without adding trust or setting core.hooksPath');

    // 4b. Deterministic narrative-only redaction mode (--redact-narrative).
    const beforeDir = hash(red.sDir);
    const rawOut = runProver(red);
    assert.equal(rawOut.status, 0, rawOut.stderr);
    const redOut = runProver(red, null, red.h3, ['--redact-narrative']);
    assert.equal(redOut.status, 0, redOut.stderr);
    assert.equal(runProver(red, null, red.h3, ['--redact-narrative', '--redact-narrative']).status, 2);
    const rawDoc = JSON.parse(rawOut.stdout), redDoc = JSON.parse(redOut.stdout);
    assert.equal(rawDoc.projection.narrative_redaction, undefined);
    assert.equal(redDoc.projection.narrative_redaction, 'narrative-placeholders');
    assert.equal(redDoc.projection.passes[0].payload.findings[0].evidence, '[REDACTED]');
    assert.equal(redDoc.projection.adjudication.adjudications[0].reason, '[REDACTED]');
    assert.equal(redDoc.projection.adjudication.adjudications[0].evidence, '[REDACTED]');
    assert.equal(redDoc.projection.adjudication.adjudications[0].override.reason, '[REDACTED]');
    for (const marker of [markerPass, markerReason, markerAdjEv, markerOverride]) {
      assert.ok(!redOut.stdout.includes(marker), `redacted output leaked ${marker}`);
    }
    assert.equal(redDoc.projection.exit, undefined);
    assert.deepEqual(redDoc.projection.findingAttributions, rawDoc.projection.findingAttributions);
    assert.deepEqual(redDoc.projection.recovery, rawDoc.projection.recovery);
    assert.equal(hash(red.sDir), beforeDir, 'redaction mode must never touch retained bytes');
    // Unit-check challenger attack_scenarios[].description redaction and null override preservation.
    const { redactPassesNarrative, redactAdjudicationEntries } = await import(prover);
    const chalRed = redactPassesNarrative([{ role: 'challenger', payload: { findings: [{ id: 'challenge-r2-codex-1', evidence: 'INERT_CHAL_EV' }], attack_scenarios: [{ id: 'as-1', description: 'INERT_ATTACK_DESC', outcome: 'held', finding_id: null }] } }]);
    assert.equal(chalRed[0].payload.findings[0].evidence, '[REDACTED]');
    assert.equal(chalRed[0].payload.attack_scenarios[0].description, '[REDACTED]');
    assert.equal(chalRed[0].payload.attack_scenarios[0].id, 'as-1');
    const nullOv = redactAdjudicationEntries([{ finding_id: 'challenge-r2-codex-1', reason: 'INERT_R', evidence: 'INERT_E', override: null }]);
    assert.equal(nullOv[0].override, null);
    assert.equal(nullOv[0].reason, '[REDACTED]');
    assert.equal(nullOv[0].evidence, '[REDACTED]');
    console.log('PASS: --redact-narrative emits exact deterministic narrative-only placeholders without touching retained bytes');
  }

  // 5. Ambient global diff.interHunkContext=2 and --no-ext-diff/--no-textconv compatibility.
  {
    const ihConfig = join(tmp, 'interhunk-gitconfig');
    writeFileSync(ihConfig, [
      '[diff]',
      '\tinterHunkContext = 2',
      '\texternal = /nonexistent-ext-diff-driver',
      '[diff "broken"]',
      '\ttextconv = /nonexistent-textconv-driver',
      '',
    ].join('\n'));
    const ihEnv = { ...env, GIT_CONFIG_GLOBAL: ihConfig };
    const ihRepo = join(tmp, 'shift-interhunk');
    mkdirSync(ihRepo);
    const ihg = (...a) => execFileSync('git', a, { cwd: ihRepo, env: ihEnv, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
    ihg('init', '-q', '-b', 'main');
    ihg('config', 'user.name', 'Test'); ihg('config', 'user.email', 'test@example.invalid'); ihg('config', 'commit.gpgsign', 'false');
    put(join(ihRepo, 'agent-registry.json'), registry);
    writeFileSync(join(ihRepo, '.devflow.toml'), reviewOnlyPolicy);
    writeFileSync(join(ihRepo, '.gitattributes'), '*.mjs diff=broken\n');
    ihg('add', '.'); ihg('commit', '-qm', 'base');
    const ihBase = ihg('rev-parse', 'HEAD');
    ihg('remote', 'add', 'origin', 'https://github.com/example/repo');
    ihg('update-ref', 'refs/remotes/origin/main', ihBase);
    ihg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
    ihg('switch', '-qc', 'fix-interhunk');

    const pre1 = mkLines('pre', 20);
    const tail1 = mkLines('tail', 10);
    writeFileSync(join(ihRepo, 'target.mjs'), [...pre1, ...uniqueBlock, 'const adj = "v1";\n', ...tail1].join(''));
    ihg('add', 'target.mjs'); ihg('commit', '-qm', 'feat: H1');
    const h1 = ihg('rev-parse', 'HEAD');

    const ihPol = spawnSync(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', join(ihRepo, '.devflow.toml'), '--registry', join(ihRepo, 'agent-registry.json'), '--json', '--rigor', 'thorough'], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' });
    assert.ok([0, 3].includes(ihPol.status), ihPol.stderr);
    const ihPolFile = join(tmp, 'pol-interhunk.json'); writeFileSync(ihPolFile, ihPol.stdout);
    const ihFinder = JSON.parse(ihPol.stdout).stages.review.finders[0];
    const ihRunId = 'run-2487-interhunk', ihSlate = `solo-${ihRunId}`;
    const ihToken = execFileSync(process.execPath, [writer, 'lock', 'acquire', '--slate', ihSlate, '--session', 'fixture', '--issues', '2487'], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' }).trim();
    const ihIdent = JSON.parse(execFileSync(process.execPath, [writer, 'solo-init', '--owner-token', ihToken, '--session', 'fixture', '--run-id', ihRunId, '--issue', '2487', '--title', 'ih', '--url', 'https://github.com/example/repo/issues/2487', '--branch', 'fix-interhunk', '--base', ihBase, '--policy', ihPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' }).trim());
    const ihDir = ihIdent.record_directory;
    const ihw = (cmd, ...a) => execFileSync(process.execPath, [writer, cmd, '--owner-token', ihToken, '--slate', ihSlate, '--session', 'fixture', '--run-id', ihRunId, ...a], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' }).trim();
    ihw('transition', '--stage', 'claim');
    for (const st of ['implement', 'verify', 'review']) ihw('transition', '--stage', st, '--exit', 'done');
    const ihRec = (rNum, rHead, findings, disp) => {
      const pf = join(tmp, `ih-r${rNum}.pass.json`), af = join(tmp, `ih-r${rNum}.adj.json`);
      put(pf, { schema: 2, role: 'reviewer', status: 'completed', head: rHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
        producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: ihRunId, initiated_by: 'human' },
        payload: { stage: 'review', round: rNum, reviewed_head: rHead, finder: ihFinder, slot: ihFinder, findings,
          counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 } } });
      put(af, { schema: 2, run_id: ihRunId, stage: 'review', round: rNum, reviewed_head: rHead,
        adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: disp, reason: 'fixture', evidence: 'fixture', override: null })) });
      return spawnSync('bash', [recorder, '--repo-root', ihRepo, '--slate', ihSlate, '--session', 'fixture', '--run-id', ihRunId, '--pass', pf, '--head', rHead, '--policy', join(ihRepo, '.devflow.toml'), '--exit-engine', legacyEnginePath, '--adjudication', af], { cwd: ihRepo, env: { ...ihEnv, RUN_RECORD_OWNER_TOKEN: ihToken }, encoding: 'utf8' });
    };

    assert.equal(ihRec(1, h1, [{ id: `review-r1-${ihFinder}-1`, path: 'target.mjs', line: 1, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r1' }], 'fix').status, 0);
    const preMid = [...pre1];
    preMid[0] = 'const pre_1 = 101;\n';
    preMid[2] = 'const pre_3 = 103;\n';
    const pre2 = [...preMid.slice(0, 6), ...mkLines('r1', 3), ...preMid.slice(6)];
    writeFileSync(join(ihRepo, 'target.mjs'), [...pre2, ...uniqueBlock, 'const adj = "v1";\n', ...tail1].join(''));
    ihg('add', 'target.mjs'); ihg('commit', '-qm', 'fix: r1');
    const h2 = ihg('rev-parse', 'HEAD');

    const ihf2 = { id: `review-r2-${ihFinder}-1`, path: 'target.mjs', line: 29, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted under interHunkContext' };
    assert.equal(ihRec(2, h2, [ihf2], 'defer').status, 0);
    const ihRes = spawnSync(process.execPath, [prover, '--repo-root', ihRepo, '--tool-repo', toolRepo, '--run', join(ihDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', h2], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' });
    assert.equal(ihRes.status, 0, ihRes.stderr);
    console.log('PASS: prover matches ambient run-record ledger diff.interHunkContext=2 and preserves --no-ext-diff/--no-textconv');
  }
}
JS
