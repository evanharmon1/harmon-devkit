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

// Legacy shifted-line retained-origin proof and replay (harmon-devkit#2487).
// Reproduces #2477: 9-line block 1173..1181 (anchor 1178) @ H1 -> 1177..1185
// (1182) @ H2 -> 1263..1271 (1268, 5 preceding + 3 following) @ H3 with
// adjacent line 1272 modified in round 2. Decoupled from current dev-flow-exit.mjs
// via historic immutable Git blob (with a disposable test-only shim fallback).
{
  const loadLegacyEngine = (gitRepo, destFile, proverCopy) => {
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
    const shimSha = `sha256:${createHash('sha256').update(shim).digest('hex')}`;
    writeFileSync(proverCopy, readFileSync(proverCopy, 'utf8').replace('KNOWN_LEGACY_VERIFIER_SHA256 = new Set([', `KNOWN_LEGACY_VERIFIER_SHA256 = new Set([\n  '${shimSha}',`));
    return shim;
  };
  const legacyEnginePath = join(support, 'legacy-dev-flow-exit.mjs');
  const legacyEngineBytes = loadLegacyEngine(source, legacyEnginePath, prover);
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
    writeFileSync(join(sRepo, '.devflow.toml'), reviewOnlyPolicy);
    if (!opts.missingVerifier) {
      const verifierDest = join(sRepo, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs');
      mkdirSync(dirname(verifierDest), { recursive: true });
      writeFileSync(verifierDest, opts.changedVerifier ? Buffer.concat([legacyEngineBytes, Buffer.from('\n// newer engine\n')]) : legacyEngineBytes);
    }
    sg('add', '.'); sg('commit', '-qm', 'base');
    const sBase = sg('rev-parse', 'HEAD');
    sg('remote', 'add', 'origin', 'https://github.com/example/repo');
    sg('update-ref', 'refs/remotes/origin/main', sBase);
    sg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
    sg('switch', '-qc', `fix-${label}`);

    // H1: 1172 preceding lines -> block at 1173..1181, anchor at 1178, adjacent line at 1182.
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

    const sPol = run(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', join(sRepo, '.devflow.toml'), '--registry', join(sRepo, 'agent-registry.json'), '--json', '--rigor', 'thorough']);
    assert.ok([0, 3].includes(sPol.status), sPol.stderr);
    const sPolFile = join(tmp, `pol-${label}.json`);
    writeFileSync(sPolFile, sPol.stdout);
    const sFinder = JSON.parse(sPol.stdout).stages.review.finders[0];
    const sRunId = `run-2487-${label}`, sSlate = `solo-${sRunId}`;
    const sToken = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', sSlate, '--session', 'fixture', '--issues', '2487'], sRepo);
    const sIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', sToken, '--session', 'fixture', '--run-id', sRunId, '--issue', '2487', '--title', 'shift', '--url', 'https://github.com/example/repo/issues/2487', '--branch', `fix-${label}`, '--base', sBase, '--policy', sPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], sRepo));
    const sDir = sIdent.record_directory;
    const sw = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', sToken, '--slate', sSlate, '--session', 'fixture', '--run-id', sRunId, ...a], sRepo);
    sw('transition', '--stage', 'claim');
    for (const st of ['implement', 'verify', 'review']) sw('transition', '--stage', st, '--exit', 'done');

    const rec = (roundNum, reviewedHead, findings, disp) => {
      const pf = disp === null ? join(sDir, 'passes', `review-r${roundNum}-${sFinder}.json`) : join(tmp, `${label}-r${roundNum}.pass.json`);
      const af = join(tmp, `${label}-r${roundNum}.adj.json`);
      if (disp !== null) {
        put(pf, { schema: 2, role: 'reviewer', status: 'completed', head: reviewedHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
          producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: sRunId, initiated_by: 'human' },
          payload: { stage: 'review', round: roundNum, reviewed_head: reviewedHead, finder: sFinder, slot: sFinder, findings,
            counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 } } });
      }
      const a = ['--repo-root', sRepo, '--slate', sSlate, '--session', 'fixture', '--run-id', sRunId, '--pass', pf, '--head', reviewedHead, '--policy', join(sRepo, '.devflow.toml'), '--exit-engine', legacyEnginePath];
      if (disp !== null) {
        put(af, { schema: 2, run_id: sRunId, stage: 'review', round: roundNum, reviewed_head: reviewedHead,
          adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: disp, reason: 'fixture', evidence: 'fixture', override: null })) });
        a.push('--adjudication', af);
      }
      return spawnSync('bash', [recorder, ...a], { cwd: sRepo, env: { ...env, RUN_RECORD_OWNER_TOKEN: sToken }, encoding: 'utf8' });
    };

    // Round 1 @ H1 -> fix adds 4 lines above -> block moves 1173..1181 -> 1177..1185 (anchor 1182).
    assert.equal(rec(1, h1, [{ id: `review-r1-${sFinder}-1`, path: 'target.mjs', line: 10, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r1' }], 'fix').status, 0);
    const pre2 = [...pre1.slice(0, 10), ...mkLines('r1', 4), ...pre1.slice(10)];
    const targetPath = opts.rename ? 'renamed.mjs' : 'target.mjs';
    if (opts.rename) sg('mv', 'target.mjs', 'renamed.mjs');
    const blockH2 = [...baseBlock];
    if (opts.modAnchor) blockH2[5] = '  const anchor = state.map.get(key) ?? checksum + 1;\n';
    writeTarget(targetPath, [...pre2, ...blockH2, adjH1, ...tail1]);
    sg('add', '.'); sg('commit', '-qm', 'fix: r1 (+4)');
    const h2 = sg('rev-parse', 'HEAD');

    // Round 2 @ H2 -> fix adds 86 lines above AND changes adjacent line 1272 -> block moves to 1263..1271 (anchor 1268).
    assert.equal(rec(2, h2, [{ id: `review-r2-${sFinder}-1`, path: targetPath, line: 50, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r2' }], 'fix').status, 0);
    const pre3 = [...pre2.slice(0, 50), ...mkLines('r2', 86), ...pre2.slice(50)];
    const blockH3 = [...blockH2];
    if (opts.modNeighbor) blockH3[6] = '  if (anchor <= 0) return { ok: false };\n';
    const adjH3 = 'const adjacentAfterBlock = "v2-line-1272-changed";\n';
    writeTarget(targetPath, [...pre3, ...blockH3, adjH3, ...tail1]);
    sg('add', '.'); sg('commit', '-qm', 'fix: r2 (+86 and line 1272 edit)');
    const h3 = sg('rev-parse', 'HEAD');
    return { sRepo, sDir, sRunId, sFinder, sToken, h1, h2, h3, targetPath, rec, sg };
  };
  const runProver = (s, fid, headArg = s.h3, extraArgs = []) => spawnSync(process.execPath, [
    prover, '--repo-root', s.sRepo, '--run', join(s.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', headArg, '--finding', fid, ...extraArgs,
  ], { cwd: s.sRepo, env, encoding: 'utf8' });

  // 1. Verified #2477 shift (1178 -> 1182 -> 1268, 5 preceding + 3 following, line 1272 changed).
  const ok = setup('ok');
  const f3 = { id: `review-r3-${ok.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted original' };
  assert.equal(ok.rec(3, ok.h3, [f3], 'defer').status, 0);
  const rawVerdict = read(join(ok.sDir, 'verdict.json'));
  assert.deepEqual(rawVerdict.verified_findings.find((f) => f.id === f3.id), { id: f3.id, provenance_status: 'unverified', verified_provenance: 'original', fingerprint_status: 'verified', verified_fingerprint: 'new' });
  const snap = { pass: readFileSync(join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`)), adj: readFileSync(join(ok.sDir, 'adjudications/review-r3.json')), run: readFileSync(join(ok.sDir, 'run.json')), verdict: readFileSync(join(ok.sDir, 'verdict.json')), dir: hash(ok.sDir) };
  // Replay retained receipt intact (no --adjudication) against legacy verifier.
  assert.equal(ok.rec(3, ok.h3, [f3], null).status, 0);
  assert.deepEqual(readFileSync(join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`)), snap.pass);
  assert.deepEqual(readFileSync(join(ok.sDir, 'adjudications/review-r3.json')), snap.adj);
  assert.deepEqual(readFileSync(join(ok.sDir, 'run.json')), snap.run);
  assert.deepEqual(readFileSync(join(ok.sDir, 'verdict.json')), snap.verdict);
  const afterReplayDir = hash(ok.sDir);
  // Prove via stdout-only CLI; run directory stays byte-identical.
  const proved = runProver(ok, f3.id);
  assert.equal(proved.status, 0, proved.stderr);
  const proofDoc = JSON.parse(proved.stdout);
  assert.equal(proofDoc.proven_findings[0].preceding_lines, 5);
  assert.equal(proofDoc.proven_findings[0].following_lines, 3);
  assert.equal(proofDoc.proven_findings[0].block_line_count, 9);
  assert.equal(proofDoc.proven_findings[0].anchor_offset, 5);
  assert.deepEqual(proofDoc.proven_findings[0].revision_trace, [
    { round: 1, head: ok.h1, line: 1178, block_start: 1173, block_end: 1181 },
    { round: 2, head: ok.h2, line: 1182, block_start: 1177, block_end: 1185 },
    { round: 3, head: ok.h3, line: 1268, block_start: 1263, block_end: 1271 },
  ]);
  assert.deepEqual(proofDoc.projection.exit, rawVerdict);
  assert.deepEqual(proofDoc.projection.findingAttributions, [{ id: f3.id, provenance: 'original', provenance_status: 'verified', fingerprint: 'new', fingerprint_status: 'verified' }]);
  assert.equal(hash(ok.sDir), afterReplayDir, 'prover must not modify retained files');
  console.log('PASS: legacy replay preserves retained bytes/counters/verdict and proves shifted 9-line origin 1263..1271 (anchor 1268, 5+3) despite adjacent line 1272 edit');

  // 2. Refused controls: disallowed flags, wrong head/finding, tampered/stale history/heads/verification, grafts.
  assert.equal(runProver(ok, f3.id, ok.h3, ['--out', join(tmp, 'nope.json')]).status, 2);
  assert.equal(runProver(ok, f3.id, ok.h3, ['--verdict', join(ok.sDir, 'verdict.json')]).status, 2);
  assert.equal(runProver(ok, 'review-r3-missing-1').status, 2);
  assert.equal(runProver(ok, f3.id, ok.h2).status, 2);
  const mutateAndRefuse = (file, mutator, pat) => {
    const orig = readFileSync(file);
    mutator(file);
    const r = runProver(ok, f3.id);
    writeFileSync(file, orig);
    assert.equal(r.status, 2); assert.match(r.stderr, pat);
  };
  mutateAndRefuse(join(ok.sDir, 'history.review.json'), (p) => put(p, []), /conflicts with immutable Git diffs/);
  mutateAndRefuse(join(ok.sDir, 'heads.json'), (p) => { const h = read(p); h[ok.h3].parent = ok.h1; put(p, h); }, /parent mismatch/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.verified_findings[v.verified_findings.length - 1].provenance_status = 'verified'; put(p, v); }, /disagree/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.rounds.find((x) => x.round === 3).passes[0].envelope.payload.findings[0].line = 1267; put(p, v); }, /envelope conflicts with receipted pass/);
  writeFileSync(join(ok.sRepo, '.git/info/grafts'), `${ok.h3} ${ok.h1}\n`);
  let gr = runProver(ok, f3.id); rmSync(join(ok.sRepo, '.git/info/grafts'), { force: true });
  assert.equal(gr.status, 2); assert.match(gr.stderr, /grafted history/);
  writeFileSync(join(ok.sRepo, 'move.txt'), 'x\n'); ok.sg('add', 'move.txt'); ok.sg('commit', '-qm', 'move branch');
  gr = runProver(ok, f3.id); assert.equal(gr.status, 2); assert.match(gr.stderr, /heads\.json is stale/);

  // 3. Git-history refusal controls: duplicates, changed anchor, changed immediate neighbor, rename, round-1 intro, non-original, unverified fingerprint, unproven sibling.
  for (const [label, opts, ov, pat] of [
    ['dup', { dup: true }, {}, /unique mapping required/],
    ['anchor', { modAnchor: true }, {}, /touches anchor line/],
    ['neighbor', { modNeighbor: true }, {}, /insufficient unchanged context/],
    ['rename', { rename: true }, {}, /rename|non-modification status/],
    ['intro-r1', { introR1: true }, {}, /touches anchor line|match\(es\)/],
    ['non-orig', {}, { provenance: 'round:1' }, /not "original"/],
    ['bad-fp', {}, { fingerprint: 'repeat-of:review-r1-missing-9' }, /unverified fingerprint/],
    ['changed-verifier', { changedVerifier: true }, {}, /not a known legacy verifier/],
    ['missing-verifier', { missingVerifier: true }, {}, /lacks a governing dev-flow-exit\.mjs/],
    ['bad-utf8', { rawSuffix: Buffer.from([0x2f, 0x2f, 0x20, 0x80, 0xc3, 0x28, 0xff, 0x0a]) }, {}, /not valid UTF-8/],
  ]) {
    const c = setup(label, opts);
    const cf = { id: `review-r3-${c.sFinder}-1`, path: c.targetPath, line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: label, ...ov };
    assert.equal(c.rec(3, c.h3, [cf], 'defer').status, 0);
    const before = hash(c.sDir), cp = runProver(c, cf.id);
    assert.equal(cp.status, 2, `${label}: expected refusal`); assert.match(cp.stderr, pat, `${label}: ${cp.stderr}`);
    assert.equal(hash(c.sDir), before);
  }
  const mix = setup('mix');
  const fg = { id: `review-r3-${mix.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'ok' };
  const fb = { id: `review-r3-${mix.sFinder}-2`, path: 'target.mjs', line: 60, class: 'hardening', provenance: 'original', fingerprint: 'repeat-of:review-r1-missing-9', priority: 'P2', recommended_disposition: 'defer', evidence: 'bad' };
  assert.equal(mix.rec(3, mix.h3, [fg, fb], 'defer').status, 0);
  const mp = runProver(mix, fg.id); assert.equal(mp.status, 2); assert.match(mp.stderr, /unverified fingerprint/);
  console.log('PASS: legacy origin prover refuses disallowed flags, duplicates, changed anchor/neighbor, renames, round-introduced lines, non-original assertions, unverified fingerprints, stale/conflicting history/heads/verification, grafts, and unproven siblings');

  // 3b. Valid UTF-8 with BOM, multi-byte non-ASCII, and literal U+FFFD preserves exact bytes in proof.
  {
    const utf8Block = uniqueBlock.map((line, i) => (
      i === 5 ? '  const anchor = state.map.get(key) ?? `${checksum}-café-日本語-🚀-\uFFFD`;\n' : line
    ));
    const utf8Case = setup('utf8', { rawPrefix: Buffer.from([0xef, 0xbb, 0xbf]), block: utf8Block });
    const uf = { id: `review-r3-${utf8Case.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'utf8' };
    assert.equal(utf8Case.rec(3, utf8Case.h3, [uf], 'defer').status, 0);
    const before = hash(utf8Case.sDir);
    const up = runProver(utf8Case, uf.id);
    assert.equal(up.status, 0, up.stderr);
    const uDoc = JSON.parse(up.stdout);
    assert.equal(uDoc.proven_findings[0].block_sha256, `sha256:${createHash('sha256').update(Buffer.from(utf8Block.join(''), 'utf8')).digest('hex')}`);
    assert.equal(hash(utf8Case.sDir), before);
    console.log('PASS: prover preserves BOM, valid U+FFFD, and exact valid non-ASCII UTF-8 bytes while rejecting NUL-free malformed UTF-8');
  }

  // 4. Owner Git trust inheritance (approved exact safe.directory in global config,
  //    never adding trust or disabling hooks via core.hooksPath) + deterministic
  //    narrative-only redaction mode (--redact-narrative).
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

    // 4a. Owner Git trust inheritance without adding trust or setting core.hooksPath.
    const trustReal = realpathSync(red.sRepo);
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
      prover, '--repo-root', red.sRepo, '--run', join(red.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', red.h3, '--finding', rf.id,
    ], { cwd: red.sRepo, env: { ...env, PATH: `${trustBin}:${env.PATH}`, GIT_CONFIG_GLOBAL: trustConfig }, encoding: 'utf8' });
    // Without approved safe.directory, prover fails closed (never adds trust).
    const denied = runWithTrust();
    assert.equal(denied.status, 2, denied.stderr);
    assert.match(denied.stderr, /dubious ownership|could not resolve the Git common directory/);
    // Also verify prove-retained-origin's own gitRaw fails directly with dubious ownership when branch.json is absent.
    const branchFile = join(red.sDir, 'branch.json'), savedBranch = readFileSync(branchFile);
    rmSync(branchFile);
    const directDenied = runWithTrust();
    writeFileSync(branchFile, savedBranch);
    assert.equal(directDenied.status, 2, directDenied.stderr);
    assert.match(directDenied.stderr, /dubious ownership/);
    // With approved exact safe.directory in owner global config, prover succeeds without core.hooksPath override.
    rmSync(trustLog, { force: true });
    writeFileSync(trustConfig, `[safe]\n\tdirectory = ${trustReal}\n`);
    const allowed = runWithTrust();
    assert.equal(allowed.status, 0, allowed.stderr);
    const logged = readFileSync(trustLog, 'utf8');
    assert.match(logged, /rev-parse --is-shallow-repository/);
    assert.match(logged, /--inter-hunk-context=0/);
    assert.doesNotMatch(logged, /core\.hooksPath|safe\.directory/);
    console.log('PASS: prover inherits approved global safe.directory without adding trust or setting core.hooksPath');

    // 4b. Deterministic narrative-only redaction mode (--redact-narrative).
    const beforeDir = hash(red.sDir);
    const rawOut = runProver(red, rf.id);
    assert.equal(rawOut.status, 0, rawOut.stderr);
    const redOut = runProver(red, rf.id, red.h3, ['--redact-narrative']);
    assert.equal(redOut.status, 0, redOut.stderr);
    assert.equal(runProver(red, rf.id, red.h3, ['--redact-narrative', '--redact-narrative']).status, 2);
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
    assert.deepEqual(redDoc.projection.exit, rawDoc.projection.exit);
    assert.deepEqual(redDoc.projection.findingAttributions, rawDoc.projection.findingAttributions);
    assert.deepEqual(redDoc.projection.legacy_origin_proofs, rawDoc.projection.legacy_origin_proofs);
    assert.equal(redDoc.projection.passes[0].payload.findings[0].id, rf.id);
    assert.equal(redDoc.projection.passes[0].payload.findings[0].line, 1268);
    assert.equal(redDoc.projection.adjudication.adjudications[0].disposition, 'defer');
    assert.equal(redDoc.projection.adjudication.adjudications[0].adjudicated_priority, 'P2');
    assert.equal(hash(red.sDir), beforeDir, 'redaction mode must never touch retained bytes');
    // Unit-check challenger attack_scenarios[].description redaction and null override preservation.
    const { redactPassesNarrative, redactAdjudicationEntries } = await import(prover);
    const chalRed = redactPassesNarrative([{ role: 'challenger', payload: { findings: [{ id: 'challenge-r2-codex-1', evidence: 'INERT_CHAL_EV' }], attack_scenarios: [{ id: 'as-1', description: 'INERT_ATTACK_DESC', outcome: 'held', finding_id: null }] } }]);
    assert.equal(chalRed[0].payload.findings[0].evidence, '[REDACTED]');
    assert.equal(chalRed[0].payload.attack_scenarios[0].description, '[REDACTED]');
    assert.equal(chalRed[0].payload.attack_scenarios[0].id, 'as-1');
    assert.equal(chalRed[0].payload.attack_scenarios[0].outcome, 'held');
    assert.equal(chalRed[0].payload.attack_scenarios[0].finding_id, null);
    const nullOv = redactAdjudicationEntries([{ finding_id: 'challenge-r2-codex-1', reason: 'INERT_R', evidence: 'INERT_E', override: null }]);
    assert.equal(nullOv[0].override, null);
    assert.equal(nullOv[0].reason, '[REDACTED]');
    assert.equal(nullOv[0].evidence, '[REDACTED]');
    console.log('PASS: --redact-narrative emits exact deterministic narrative-only placeholders without touching retained bytes');
  }

  // 5. Ambient global diff.interHunkContext=2 joins edits on lines 1 and 3 in
  //    run-record.mjs ledgerEntries; prover ledger recomputation matches it while
  //    preserving --no-ext-diff and --no-textconv and isolating anchor tracing
  //    separately with explicit --inter-hunk-context=0.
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
    const vDest = join(ihRepo, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs');
    mkdirSync(dirname(vDest), { recursive: true });
    writeFileSync(vDest, legacyEngineBytes);
    ihg('add', '.'); ihg('commit', '-qm', 'base');
    const ihBase = ihg('rev-parse', 'HEAD');
    ihg('remote', 'add', 'origin', 'https://github.com/example/repo');
    ihg('update-ref', 'refs/remotes/origin/main', ihBase);
    ihg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
    ihg('switch', '-qc', 'fix-interhunk');

    const pre1 = mkLines('pre', 20);
    const tail1 = mkLines('tail', 10);
    // H1: block at 21..29 (anchor 26), adjacent line at 30.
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
    // Intermediate commit modifies lines 1 & 3 (joined by interHunkContext=2), inserts 3 lines above,
    // AND modifies both the line right before the block and the line right after the block.
    const preMid = [...pre1];
    preMid[0] = 'const pre_1 = 101;\n';
    preMid[2] = 'const pre_3 = 103;\n';
    preMid[19] = 'const pre_20 = 200;\n';
    const pre2 = [...preMid.slice(0, 6), ...mkLines('r1', 3), ...preMid.slice(6)];
    writeFileSync(join(ihRepo, 'target.mjs'), [...pre2, ...uniqueBlock, 'const adj = "v2-mid";\n', ...tail1].join(''));
    ihg('add', 'target.mjs'); ihg('commit', '-qm', 'fix: mid edits lines 1 & 3 and brackets block');
    // Final round-2 commit reverts the post-block edit so H1..H2 ledger does not bridge across anchor even at interHunkContext=10,
    // while H1..H_mid STILL brackets the 9-line block on both sides to prove traceAnchorStep enforces --inter-hunk-context=0.
    writeFileSync(join(ihRepo, 'target.mjs'), [...pre2, ...uniqueBlock, 'const adj = "v1";\n', ...tail1].join(''));
    ihg('add', 'target.mjs'); ihg('commit', '-qm', 'fix: r1 final');
    const h2 = ihg('rev-parse', 'HEAD');

    const ihf2 = { id: `review-r2-${ihFinder}-1`, path: 'target.mjs', line: 29, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted under interHunkContext' };
    assert.equal(ihRec(2, h2, [ihf2], 'defer').status, 0);
    const ihHist = read(join(ihDir, 'history.review.json'));
    const ihEntry = ihHist.find((e) => e.round === 1 && e.path === 'target.mjs');
    assert.ok(ihEntry && [1, 2, 3].every((l) => ihEntry.added_lines.includes(l) && ihEntry.deleted_lines.includes(l)), `expected diff.interHunkContext=2 to join lines 1 and 3 in ledger, got ${JSON.stringify(ihEntry)}`);
    const ihRes = spawnSync(process.execPath, [prover, '--repo-root', ihRepo, '--run', join(ihDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', h2, '--finding', ihf2.id], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' });
    assert.equal(ihRes.status, 0, ihRes.stderr);
    // Raise interHunkContext to 10 (wider than the 9-line block) and re-run ledger + prover:
    // H1..H_mid brackets the block on lines immediately before and after it; without --inter-hunk-context=0
    // tracing would merge them across anchor line 29 and fail.
    writeFileSync(ihConfig, [
      '[diff]',
      '\tinterHunkContext = 10',
      '\texternal = /nonexistent-ext-diff-driver',
      '[diff "broken"]',
      '\ttextconv = /nonexistent-textconv-driver',
      '',
    ].join('\n'));
    ihw('ledger', '--stage', 'review');
    const ihRes10 = spawnSync(process.execPath, [prover, '--repo-root', ihRepo, '--run', join(ihDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', h2, '--finding', ihf2.id], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' });
    assert.equal(ihRes10.status, 0, ihRes10.stderr);
    console.log('PASS: prover matches ambient run-record ledger diff.interHunkContext=2 (lines 1 and 3 joined), preserves --no-ext-diff/--no-textconv, and isolates tracing with --inter-hunk-context=0');
  }

  // 4. Retained legacy repeat-of recovery (#2508): run-2024-record-unlisted-models
  //    challenge r2 cites ai/skills/universal/integrate/SKILL.md:3216 repeating r1 defer;
  //    r1 fix adds 4 lines BELOW 3216.
  {
    const { pathToFileURL } = await import('node:url');
    const { validatePublicationProvenance } = await import(pathToFileURL(prover).href);
    const repShimPath = join(support, 'legacy-repeat-dev-flow-exit.mjs');
    const repShim = Buffer.from(
      `#!/usr/bin/env node\nimport { spawnSync } from 'node:child_process';\nimport { dirname, join } from 'node:path';\nimport { fileURLToPath } from 'node:url';\nimport { readFileSync } from 'node:fs';\nconst here = dirname(fileURLToPath(import.meta.url));\nconst r = spawnSync(process.execPath, [join(here, 'dev-flow-exit.mjs'), ...process.argv.slice(2)], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });\nif (r.stderr) process.stderr.write(r.stderr);\nif ([0, 20, 21, 22, 25].includes(r.status) && process.argv.includes('--json') && process.argv.includes('--history')) {\n  const doc = JSON.parse(r.stdout), runDir = process.argv[process.argv.indexOf('--run') + 1];\n  const run = JSON.parse(readFileSync(join(runDir, 'run.json'), 'utf8')), byId = new Map();\n  for (const rc of (run.receipts || []).filter((e) => e.kind === 'pass')) { const p = JSON.parse(readFileSync(join(runDir, 'passes', rc.file + '.json'), 'utf8')); for (const f of p.payload?.findings || []) byId.set(f.id, f); }\n  const mark = (e) => { const f = byId.get(e.id); if (!f || !String(f.fingerprint || '').startsWith('repeat-of:')) return e; return { ...e, fingerprint_status: 'unverified', verified_fingerprint: f.fingerprint }; };\n  if (Array.isArray(doc.verified_findings)) doc.verified_findings = doc.verified_findings.map(mark);\n  if (Array.isArray(doc.rounds)) doc.rounds = doc.rounds.map((rd) => ({ ...rd, findings: (rd.findings || []).map(mark) }));\n  process.stdout.write(JSON.stringify(doc, null, 2) + '\\n');\n} else { process.stdout.write(r.stdout || ''); }\nprocess.exitCode = r.status ?? 1;\n`,
      'utf8',
    );
    writeFileSync(repShimPath, repShim);
    const repShimSha = `sha256:${createHash('sha256').update(repShim).digest('hex')}`;
    writeFileSync(prover, readFileSync(prover, 'utf8').replace('KNOWN_LEGACY_VERIFIER_SHA256 = new Set([', `KNOWN_LEGACY_VERIFIER_SHA256 = new Set([\n  '${repShimSha}',`));
    const { validatePublicationProvenance: validateRep } = await import(`${pathToFileURL(prover).href}?rep=${Date.now()}`);

    const skillRel = 'ai/skills/universal/integrate/SKILL.md';
    const baseSkill = Array.from({ length: 3230 }, (_, i) => `skill_line_${i + 1}\n`);
    const setupRepeat = (label, { disp = 'defer', editAnchor = false, targetIdOverride = null } = {}) => {
      const rr = join(tmp, `rep-${label}`);
      mkdirSync(rr);
      const rg = (...a) => sh('git', a, rr);
      rg('init', '-q', '-b', 'main');
      rg('config', 'user.name', 'Test'); rg('config', 'user.email', 'test@example.invalid'); rg('config', 'commit.gpgsign', 'false');
      put(join(rr, 'agent-registry.json'), registry);
      writeFileSync(join(rr, '.devflow.toml'), reviewOnlyPolicy);
      const vd = join(rr, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs');
      mkdirSync(dirname(vd), { recursive: true });
      writeFileSync(vd, repShim);
      rg('add', '.'); rg('commit', '-qm', 'base');
      const rb = rg('rev-parse', 'HEAD');
      rg('remote', 'add', 'origin', 'https://github.com/example/repo');
      rg('update-ref', 'refs/remotes/origin/main', rb);
      rg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
      rg('switch', '-qc', `fix-rep-${label}`);

      const sf = join(rr, skillRel);
      mkdirSync(dirname(sf), { recursive: true });
      writeFileSync(sf, baseSkill.join(''));
      rg('add', skillRel); rg('commit', '-qm', 'feat: H1');
      const rh1 = rg('rev-parse', 'HEAD');

      const rPol = run(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', join(rr, '.devflow.toml'), '--registry', join(rr, 'agent-registry.json'), '--json', '--rigor', 'thorough']);
      assert.ok([0, 3].includes(rPol.status), rPol.stderr);
      const rPolFile = join(tmp, `pol-rep-${label}.json`); writeFileSync(rPolFile, rPol.stdout);
      const rFinder = JSON.parse(rPol.stdout).stages.review.finders[0];
      const rRunId = `run-2508-${label}`, rSlate = `solo-${rRunId}`;
      const rToken = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', rSlate, '--session', 'fixture', '--issues', '2508'], rr);
      const rIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', rToken, '--session', 'fixture', '--run-id', rRunId, '--issue', '2508', '--title', 'rep', '--url', 'https://github.com/example/repo/issues/2508', '--branch', `fix-rep-${label}`, '--base', rb, '--policy', rPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], rr));
      const rDir = rIdent.record_directory;
      const rw = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', rToken, '--slate', rSlate, '--session', 'fixture', '--run-id', rRunId, ...a], rr);
      rw('transition', '--stage', 'claim');
      for (const st of ['implement', 'verify', 'review']) rw('transition', '--stage', st, '--exit', 'done');
      const rRec = (rNum, rHead, findings, fDisp) => {
        const pf = fDisp === null ? join(rDir, 'passes', `review-r${rNum}-${rFinder}.json`) : join(tmp, `rep-${label}-r${rNum}.pass.json`);
        const af = join(tmp, `rep-${label}-r${rNum}.adj.json`);
        if (fDisp !== null) {
          put(pf, { schema: 2, role: 'reviewer', status: 'completed', head: rHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
            producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: rRunId, initiated_by: 'human' },
            payload: { stage: 'review', round: rNum, reviewed_head: rHead, finder: rFinder, slot: rFinder, findings,
              counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 } } });
        }
        const args = ['--repo-root', rr, '--slate', rSlate, '--session', 'fixture', '--run-id', rRunId, '--pass', pf, '--head', rHead, '--policy', join(rr, '.devflow.toml'), '--exit-engine', repShimPath];
        if (fDisp !== null) {
          put(af, { schema: 2, run_id: rRunId, stage: 'review', round: rNum, reviewed_head: rHead,
            adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: fDisp, reason: 'fixture', evidence: 'fixture', override: null })) });
          args.push('--adjudication', af);
        }
        return spawnSync('bash', [recorder, ...args], { cwd: rr, env: { ...env, RUN_RECORD_OWNER_TOKEN: rToken }, encoding: 'utf8' });
      };

      const rf1 = { id: `review-r1-${rFinder}-1`, path: skillRel, line: 3216, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: disp, evidence: 'r1 defer' };
      const r1Res = rRec(1, rh1, [rf1], disp);
      assert.equal(r1Res.status, 0, `${label} r1: ${r1Res.stdout}${r1Res.stderr}`);
      const nextSkill = [...baseSkill];
      if (editAnchor) nextSkill[3215] = 'skill_line_3216_edited\n';
      else nextSkill.splice(3218, 0, 'added_1\n', 'added_2\n', 'added_3\n', 'added_4\n');
      writeFileSync(sf, nextSkill.join(''));
      rg('add', skillRel); rg('commit', '-qm', 'fix: r1');
      const rh2 = rg('rev-parse', 'HEAD');
      const rf2 = { id: `review-r2-${rFinder}-1`, path: skillRel, line: 3216, class: 'hardening', provenance: 'original', fingerprint: `repeat-of:${targetIdOverride ?? rf1.id}`, priority: 'P2', recommended_disposition: 'defer', evidence: 'r2 repeat' };
      const r2Res = rRec(2, rh2, [rf2], 'defer');
      assert.equal(r2Res.status, 20, `${label} r2: ${r2Res.stdout}${r2Res.stderr}`);
      return { rr, rDir, rRunId, rFinder, rh2, rf1, rf2, rRec };
    };

    // Case 4a: exact run-2024 shape -> verifies unchanged anchor despite 4 lines added below.
    const rOk = setupRepeat('ok');
    const rRaw = read(join(rOk.rDir, 'verdict.json'));
    assert.equal(rRaw.verified_findings.find((f) => f.id === rOk.rf2.id).fingerprint_status, 'unverified');
    const rSnap = { pass: readFileSync(join(rOk.rDir, 'passes', `review-r2-${rOk.rFinder}.json`)), adj: readFileSync(join(rOk.rDir, 'adjudications/review-r2.json')), run: readFileSync(join(rOk.rDir, 'run.json')), verdict: readFileSync(join(rOk.rDir, 'verdict.json')), dir: hash(rOk.rDir) };
    const rReplay = rOk.rRec(2, rOk.rh2, [rOk.rf2], null);
    assert.equal(rReplay.status, 20, `${rReplay.stdout}${rReplay.stderr}`);
    assert.deepEqual(readFileSync(join(rOk.rDir, 'passes', `review-r2-${rOk.rFinder}.json`)), rSnap.pass);
    assert.deepEqual(readFileSync(join(rOk.rDir, 'adjudications/review-r2.json')), rSnap.adj);
    assert.deepEqual(readFileSync(join(rOk.rDir, 'run.json')), rSnap.run);
    assert.deepEqual(readFileSync(join(rOk.rDir, 'verdict.json')), rSnap.verdict);
    const afterReplayDir = hash(rOk.rDir);
    const rpRes = spawnSync(process.execPath, [prover, '--repo-root', rOk.rr, '--run', join(rOk.rDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', rOk.rh2, '--finding', rOk.rf2.id], { cwd: rOk.rr, env, encoding: 'utf8' });
    assert.equal(rpRes.status, 0, rpRes.stderr);
    const rpDoc = JSON.parse(rpRes.stdout);
    assert.equal(rpDoc.kind, 'legacy-retained-repeat-proof');
    assert.equal(rpDoc.proven_findings[0].fingerprint_status, 'verified');
    assert.equal(rpDoc.proven_findings[0].verified_fingerprint, `repeat-of:${rOk.rf1.id}`);
    assert.deepEqual(rpDoc.projection.exit, rRaw);
    assert.equal(hash(rOk.rDir), afterReplayDir, 'repeat prover must not modify retained files');
    await validateRep({ runDir: rOk.rDir, runPath: join(rOk.rDir, 'run.json'), laneRoot: rOk.rr, stage: 'review', round: 2, head: rOk.rh2, receiptedPasses: [`review-r2-${rOk.rFinder}.json`], adjudication: read(join(rOk.rDir, 'adjudications/review-r2.json')), projection: rpDoc.projection });
    await assert.rejects(() => validateRep({ runDir: rOk.rDir, runPath: join(rOk.rDir, 'run.json'), laneRoot: rOk.rr, stage: 'review', round: 2, head: rOk.rh2, receiptedPasses: [`review-r2-${rOk.rFinder}.json`], adjudication: read(join(rOk.rDir, 'adjudications/review-r2.json')), projection: { ...rpDoc.projection, legacy_origin_proofs: [{ ...rpDoc.proven_findings[0], target_line: 1 }] } }), /does not match freshly recomputed/);
    await assert.rejects(() => validatePublicationProvenance({ runDir: rOk.rDir, runPath: join(rOk.rDir, 'run.json'), laneRoot: rOk.rr, stage: 'review', round: 2, head: rOk.rh2, receiptedPasses: [`review-r2-${rOk.rFinder}.json`], adjudication: read(join(rOk.rDir, 'adjudications/review-r2.json')), projection: { ...rpDoc.projection, legacy_origin_proofs: undefined } }), /unverified fingerprint/);

    // Case 4b: modified anchor on deferred target -> corrected to "new" with reason recorded.
    const rCorr = setupRepeat('corr', { editAnchor: true });
    const rcRes = spawnSync(process.execPath, [prover, '--repo-root', rCorr.rr, '--run', join(rCorr.rDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', rCorr.rh2, '--finding', rCorr.rf2.id], { cwd: rCorr.rr, env, encoding: 'utf8' });
    assert.equal(rcRes.status, 0, rcRes.stderr);
    const rcDoc = JSON.parse(rcRes.stdout);
    assert.equal(rcDoc.proven_findings[0].fingerprint_status, 'corrected');
    assert.equal(rcDoc.proven_findings[0].verified_fingerprint, 'new');
    assert.ok(rcDoc.proven_findings[0].correction_reason.length > 0);
    await validateRep({ runDir: rCorr.rDir, runPath: join(rCorr.rDir, 'run.json'), laneRoot: rCorr.rr, stage: 'review', round: 2, head: rCorr.rh2, receiptedPasses: [`review-r2-${rCorr.rFinder}.json`], adjudication: read(join(rCorr.rDir, 'adjudications/review-r2.json')), projection: rcDoc.projection });

    // Case 4c: fixed target and missing target stay refused with /unverified fingerprint/.
    for (const [label, opts] of [['fixed', { disp: 'fix' }], ['missing', { targetIdOverride: 'review-r1-missing-9' }]]) {
      const rBad = setupRepeat(label, opts);
      const rbRes = spawnSync(process.execPath, [prover, '--repo-root', rBad.rr, '--run', join(rBad.rDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', rBad.rh2, '--finding', rBad.rf2.id], { cwd: rBad.rr, env, encoding: 'utf8' });
      assert.equal(rbRes.status, 2, `${label}: expected refusal`);
      assert.match(rbRes.stderr, /unverified fingerprint/);
    }
    console.log('PASS: legacy repeat-of recovery verifies unchanged below-anchor edit (integrate/SKILL.md:3216), corrects modified anchor to new, validates publication projection, and refuses fixed/missing targets');

    // Case 4d: multi-finding round modeled on run-2024-record-unlisted-models
    // challenge r2 — 1 unverified repeat-of beside 4 legacy-unverified shifted-line
    // original findings. Also verify a single unprovable finding fails and names it.
    const comboShimPath = join(support, 'legacy-combo-dev-flow-exit.mjs');
    const comboShim = Buffer.from(
      `#!/usr/bin/env node\nimport { spawnSync } from 'node:child_process';\nimport { dirname, join } from 'node:path';\nimport { fileURLToPath } from 'node:url';\nimport { readFileSync } from 'node:fs';\nconst here = dirname(fileURLToPath(import.meta.url));\nconst r = spawnSync(process.execPath, [join(here, 'dev-flow-exit.mjs'), ...process.argv.slice(2)], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });\nif (r.stderr) process.stderr.write(r.stderr);\nif ([0, 20, 21, 22, 25].includes(r.status) && process.argv.includes('--json') && process.argv.includes('--history')) {\n  const doc = JSON.parse(r.stdout), hist = JSON.parse(readFileSync(process.argv[process.argv.indexOf('--history') + 1], 'utf8')), runDir = process.argv[process.argv.indexOf('--run') + 1];\n  const run = JSON.parse(readFileSync(join(runDir, 'run.json'), 'utf8')), byId = new Map();\n  for (const rc of (run.receipts || []).filter((e) => e.kind === 'pass')) { const p = JSON.parse(readFileSync(join(runDir, 'passes', rc.file + '.json'), 'utf8')); for (const f of p.payload?.findings || []) byId.set(f.id, { ...f, round: p.payload.round }); }\n  const mark = (e) => { const f = byId.get(e.id); if (!f) return e; let out = e; if (String(f.fingerprint || '').startsWith('repeat-of:')) out = { ...out, fingerprint_status: 'unverified', verified_fingerprint: f.fingerprint }; if (Number.isInteger(f.line) && hist.some((h) => h.round < f.round && h.path === f.path && [...(h.added_lines || []), ...(h.deleted_lines || [])].some((l) => l <= f.line))) out = { ...out, provenance_status: 'unverified', verified_provenance: f.provenance }; return out; };\n  if (Array.isArray(doc.verified_findings)) doc.verified_findings = doc.verified_findings.map(mark);\n  if (Array.isArray(doc.rounds)) doc.rounds = doc.rounds.map((rd) => ({ ...rd, findings: (rd.findings || []).map(mark) }));\n  process.stdout.write(JSON.stringify(doc, null, 2) + '\\n');\n} else { process.stdout.write(r.stdout || ''); }\nprocess.exitCode = r.status ?? 1;\n`,
      'utf8',
    );
    writeFileSync(comboShimPath, comboShim);
    const comboShimSha = `sha256:${createHash('sha256').update(comboShim).digest('hex')}`;
    writeFileSync(prover, readFileSync(prover, 'utf8').replace('KNOWN_LEGACY_VERIFIER_SHA256 = new Set([', `KNOWN_LEGACY_VERIFIER_SHA256 = new Set([\n  '${comboShimSha}',`));
    const { validatePublicationProvenance: validateCombo } = await import(`${pathToFileURL(prover).href}?combo=${Date.now()}`);

    const makeBlock = (tag) => [
      `function ${tag}_ctx(state, input) {\n`,
      `  const key_${tag} = String(input ?? '').trim();\n`,
      `  if (!key_${tag}) return null;\n`,
      `  const salt_${tag} = state.seed ^ 0x5f3759df;\n`,
      `  const checksum_${tag} = key_${tag}.length * 31 + salt_${tag};\n`,
      `  const anchor_${tag} = state.map.get(key_${tag}) ?? checksum_${tag};\n`,
      `  if (anchor_${tag} < 0) return { ok: false };\n`,
      `  return { ok: true, value: anchor_${tag} };\n`,
      '}\n',
    ];
    const setupCombo = (label, { modFourthNeighbor = false, advanceLane = false } = {}) => {
      const cr = join(tmp, `combo-${label}`);
      mkdirSync(cr);
      const cg = (...a) => sh('git', a, cr);
      cg('init', '-q', '-b', 'main');
      cg('config', 'user.name', 'Test'); cg('config', 'user.email', 'test@example.invalid'); cg('config', 'commit.gpgsign', 'false');
      put(join(cr, 'agent-registry.json'), registry);
      writeFileSync(join(cr, '.devflow.toml'), sourcePolicy);
      const vd = join(cr, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs');
      mkdirSync(dirname(vd), { recursive: true });
      writeFileSync(vd, comboShim);
      cg('add', '.'); cg('commit', '-qm', 'base');
      const cb = cg('rev-parse', 'HEAD');
      cg('remote', 'add', 'origin', 'https://github.com/example/repo');
      cg('update-ref', 'refs/remotes/origin/main', cb);
      cg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
      cg('switch', '-qc', `fix-combo-${label}`);

      const sf = join(cr, skillRel);
      mkdirSync(dirname(sf), { recursive: true });
      writeFileSync(sf, baseSkill.join(''));
      const modRel = 'ai/skills/universal/implement/assets/record-implementer.sh';
      const mf = join(cr, modRel);
      mkdirSync(dirname(mf), { recursive: true });
      const blocks = ['b2', 'b3', 'b4', 'b5'].flatMap((t) => [...makeBlock(t), `const sep_${t} = 0;\n`]);
      const baseMod = [...mkLines('hdr', 10), ...blocks, ...mkLines('ftr', 5)];
      writeFileSync(mf, baseMod.join(''));
      cg('add', '.'); cg('commit', '-qm', 'feat: H1');
      const ch1 = cg('rev-parse', 'HEAD');

      const cPol = run(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', join(cr, '.devflow.toml'), '--registry', join(cr, 'agent-registry.json'), '--json', '--rigor', 'thorough']);
      assert.ok([0, 3].includes(cPol.status), cPol.stderr);
      const cPolFile = join(tmp, `pol-combo-${label}.json`); writeFileSync(cPolFile, cPol.stdout);
      const cFinder = JSON.parse(cPol.stdout).stages.challenge.finders[0];
      const rFinder = JSON.parse(cPol.stdout).stages.review.finders[0];
      const cRunId = `run-2508-combo-${label}`, cSlate = `solo-${cRunId}`;
      const cToken = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', cSlate, '--session', 'fixture', '--issues', '2508'], cr);
      const cIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', cToken, '--session', 'fixture', '--run-id', cRunId, '--issue', '2508', '--title', 'combo', '--url', 'https://github.com/example/repo/issues/2508', '--branch', `fix-combo-${label}`, '--base', cb, '--policy', cPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], cr));
      const cDir = cIdent.record_directory;
      const cw = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', cToken, '--slate', cSlate, '--session', 'fixture', '--run-id', cRunId, ...a], cr);
      const cBound = (from) => ['--from-stage', from, '--record-digest', `sha256:${createHash('sha256').update(readFileSync(join(cDir, 'run.json'))).digest('hex')}`, '--generation', String(cIdent.generation)];
      cw('transition', '--stage', 'claim');
      for (const st of ['implement', 'verify', 'challenge']) cw('transition', '--stage', st, '--exit', 'done');
      const cRec = (stage, rNum, rHead, findings, fDisp) => {
        const finder = stage === 'challenge' ? cFinder : rFinder;
        const pf = join(tmp, `combo-${label}-${stage}-r${rNum}.pass.json`);
        const af = join(tmp, `combo-${label}-${stage}-r${rNum}.adj.json`);
        put(pf, { schema: 2, role: stage === 'challenge' ? 'challenger' : 'reviewer', status: 'completed', head: rHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
          producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: cRunId, initiated_by: 'human' },
          payload: { stage, round: rNum, reviewed_head: rHead, finder, slot: finder, findings,
            counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 },
            ...(stage === 'challenge' ? { attack_scenarios: [{ id: 'as-1', description: 'combo check', outcome: findings.length ? 'surfaced-finding' : 'held', finding_id: findings[0]?.id ?? null }] } : {}) } });
        const args = ['--repo-root', cr, '--slate', cSlate, '--session', 'fixture', '--run-id', cRunId, '--pass', pf, '--head', rHead, '--policy', join(cr, '.devflow.toml'), '--exit-engine', comboShimPath];
        if (fDisp !== null) {
          put(af, { schema: 2, run_id: cRunId, stage, round: rNum, reviewed_head: rHead,
            adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: fDisp, reason: 'fixture', evidence: 'fixture', override: null })) });
          args.push('--adjudication', af);
        }
        return spawnSync('bash', [recorder, ...args], { cwd: cr, env: { ...env, RUN_RECORD_OWNER_TOKEN: cToken }, encoding: 'utf8' });
      };

      const cf1 = { id: `challenge-r1-${cFinder}-1`, path: skillRel, line: 3216, class: 'design', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'r1 defer' };
      const cr1Res = cRec('challenge', 1, ch1, [cf1], 'defer');
      assert.equal(cr1Res.status, 0, `${label} ch r1: ${cr1Res.stdout}${cr1Res.stderr}`);

      // Round 1 fix adds 4 lines BELOW 3216 in SKILL.md and inserts 2 lines at top of record-implementer.sh
      // (shifting all 4 blocks b2..b5 by +2). Optionally edit b4's immediate preceding neighbor.
      const nextSkill = [...baseSkill];
      nextSkill.splice(3218, 0, 'added_1\n', 'added_2\n', 'added_3\n', 'added_4\n');
      writeFileSync(sf, nextSkill.join(''));
      const nextMod = ['const shift_a = 1;\n', 'const shift_b = 2;\n', ...baseMod];
      if (modFourthNeighbor) {
        // b2 starts at index 12 (10 hdr + 2 shift), each block is 10 lines -> b4 starts at index 32, anchor line 38 (index 37), prev neighbor index 36.
        nextMod[36] = '  const checksum_b4 = 999999;\n';
      }
      writeFileSync(mf, nextMod.join(''));
      cg('add', '.'); cg('commit', '-qm', 'fix: ch r1');
      const ch2 = cg('rev-parse', 'HEAD');

      // Anchors in baseMod: 10 hdr + 5 (index 5 of block) = 16, 26, 36, 46 -> +2 shift = 18, 28, 38, 48.
      const cf2List = [
        { id: `challenge-r2-${cFinder}-1`, path: skillRel, line: 3216, class: 'design', provenance: 'original', fingerprint: `repeat-of:${cf1.id}`, priority: 'P2', recommended_disposition: 'defer', evidence: 'r2 repeat' },
        { id: `challenge-r2-${cFinder}-2`, path: modRel, line: 18, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'r2 shifted b2' },
        { id: `challenge-r2-${cFinder}-3`, path: modRel, line: 28, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'r2 shifted b3' },
        { id: `challenge-r2-${cFinder}-4`, path: modRel, line: 38, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'r2 shifted b4' },
        { id: `challenge-r2-${cFinder}-5`, path: modRel, line: 48, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'r2 shifted b5' },
      ];
      const cr2Res = cRec('challenge', 2, ch2, cf2List, 'defer');
      assert.equal(cr2Res.status, 20, `${label} ch r2: ${cr2Res.stdout}${cr2Res.stderr}`);

      let ch3 = null;
      if (advanceLane) {
        // Advance through challenge r3 (clean/empty) and into review r1 (converged),
        // then add one more branch commit so branch tip is ahead of challenge r2
        // AND verdict.json belongs to review AND active stage is review.
        cw('transition', '--stage', 'implement', '--exit', 'done');
        cw('transition', '--stage', 'verify', '--exit', 'done');
        cw('transition', '--stage', 'challenge', '--exit', 'done');
        writeFileSync(join(cr, 'later.txt'), 'ch3\n');
        cg('add', 'later.txt'); cg('commit', '-qm', 'fix: ch r2');
        ch3 = cg('rev-parse', 'HEAD');
        const cr3Res = cRec('challenge', 3, ch3, [], 'defer');
        assert.ok([0, 20, 25].includes(cr3Res.status), `${label} ch r3: ${cr3Res.stdout}${cr3Res.stderr}`);
        cw('transition', '--stage', 'review', '--exit', 'done', ...cBound('challenge'));
        const rr1Res = cRec('review', 1, ch3, [], 'defer');
        assert.equal(rr1Res.status, 20, `${label} rev r1: ${rr1Res.stdout}${rr1Res.stderr}`);
        writeFileSync(join(cr, 'post-stage.txt'), 'moved\n');
        cg('add', 'post-stage.txt'); cg('commit', '-qm', 'chore: post review move');
      }
      return { cr, cDir, cRunId, cFinder, ch2, ch3, cf1, cf2List };
    };

    const comboOk = setupCombo('multi');
    const comboRawVerdict = read(join(comboOk.cDir, 'verdict.json'));
    assert.equal(comboRawVerdict.verified_findings.find((f) => f.id === comboOk.cf2List[0].id).fingerprint_status, 'unverified');
    for (const f of comboOk.cf2List.slice(1)) {
      assert.equal(comboRawVerdict.verified_findings.find((v) => v.id === f.id).provenance_status, 'unverified');
    }
    const comboBefore = hash(comboOk.cDir);
    const comboRes = spawnSync(process.execPath, [prover, '--repo-root', comboOk.cr, '--run', join(comboOk.cDir, 'run.json'), '--stage', 'challenge', '--round', '2', '--head', comboOk.ch2], { cwd: comboOk.cr, env, encoding: 'utf8' });
    assert.equal(comboRes.status, 0, comboRes.stderr);
    const comboDoc = JSON.parse(comboRes.stdout);
    assert.equal(comboDoc.kind, 'legacy-retained-round-proof');
    assert.equal(comboDoc.proven_findings.length, 5);
    assert.equal(comboDoc.proven_findings.filter((p) => p.kind === 'legacy-retained-repeat-proof').length, 1);
    assert.equal(comboDoc.proven_findings.filter((p) => p.kind === undefined).length, 4);
    assert.ok(comboDoc.projection.findingAttributions.every((a) => a.provenance_status === 'verified' && a.fingerprint_status === 'verified'));
    assert.equal(hash(comboOk.cDir), comboBefore, 'multi-finding prover must not modify retained files');
    await validateCombo({ runDir: comboOk.cDir, runPath: join(comboOk.cDir, 'run.json'), laneRoot: comboOk.cr, stage: 'challenge', round: 2, head: comboOk.ch2, receiptedPasses: [`challenge-r2-${comboOk.cFinder}.json`], adjudication: read(join(comboOk.cDir, 'adjudications/challenge-r2.json')), projection: comboDoc.projection });

    // Partial failure names the specific unprovable finding (narrow context-window invariant unchanged).
    const comboBad = setupCombo('partial-fail', { modFourthNeighbor: true });
    const comboBadRes = spawnSync(process.execPath, [prover, '--repo-root', comboBad.cr, '--run', join(comboBad.cDir, 'run.json'), '--stage', 'challenge', '--round', '2', '--head', comboBad.ch2], { cwd: comboBad.cr, env, encoding: 'utf8' });
    assert.equal(comboBadRes.status, 2);
    assert.match(comboBadRes.stderr, new RegExp(comboBad.cf2List[3].id));
    assert.match(comboBadRes.stderr, /insufficient unchanged context/);

    // Case 4g: --trusted-engine delegates to the trusted default-branch/conductor
    // dev-flow-exit.mjs copy, so comboBad publishes even though the narrow
    // context-window proof refuses finding 4 (before=0), while forged proofs and
    // self-execution from a lane worktree (even without --trusted-engine) are
    // refused BEFORE importing dev-flow-exit.mjs.
    const comboBadSnap = hash(comboBad.cDir);
    const trustedRes = spawnSync(process.execPath, [prover, '--repo-root', comboBad.cr, '--run', join(comboBad.cDir, 'run.json'), '--stage', 'challenge', '--round', '2', '--head', comboBad.ch2, '--trusted-engine'], { cwd: comboBad.cr, env, encoding: 'utf8' });
    assert.equal(trustedRes.status, 0, trustedRes.stderr);
    const trustedDoc = JSON.parse(trustedRes.stdout);
    assert.equal(trustedDoc.kind, 'legacy-trusted-exit-engine-proof');
    assert.equal(trustedDoc.proven_findings.length, 5);
    assert.ok(trustedDoc.proven_findings.every((p) => p.kind === 'legacy-trusted-exit-engine-proof' && /^sha256:[0-9a-f]{64}$/.test(p.trusted_engine_sha256)));
    assert.ok(trustedDoc.projection.findingAttributions.every((a) => a.provenance_status === 'verified' && a.fingerprint_status === 'verified'));
    assert.equal(hash(comboBad.cDir), comboBadSnap, 'trusted-engine recovery must remain strictly read-only');
    await validateCombo({ runDir: comboBad.cDir, runPath: join(comboBad.cDir, 'run.json'), laneRoot: comboBad.cr, stage: 'challenge', round: 2, head: comboBad.ch2, receiptedPasses: [`challenge-r2-${comboBad.cFinder}.json`], adjudication: read(join(comboBad.cDir, 'adjudications/challenge-r2.json')), projection: trustedDoc.projection });
    await assert.rejects(() => validateCombo({ runDir: comboBad.cDir, runPath: join(comboBad.cDir, 'run.json'), laneRoot: comboBad.cr, stage: 'challenge', round: 2, head: comboBad.ch2, receiptedPasses: [`challenge-r2-${comboBad.cFinder}.json`], adjudication: read(join(comboBad.cDir, 'adjudications/challenge-r2.json')), projection: { ...trustedDoc.projection, legacy_origin_proofs: [{ ...trustedDoc.proven_findings[0], trusted_engine_sha256: `sha256:${'0'.repeat(64)}` }, ...trustedDoc.proven_findings.slice(1)] } }), /does not match freshly recomputed/);
    // Self-execution guard (before lazy engine import): launch from both the lane checkout
    // and a linked worktree with a top-level import sentinel in dev-flow-exit.mjs.
    const selfWt = join(tmp, 'combo-self-wt');
    sh('git', ['worktree', 'add', '-q', '-b', 'wt-sentinel', selfWt, 'HEAD'], comboBad.cr);
    const sentinel = join(tmp, 'engine-imported.sentinel');
    for (const targetRoot of [comboBad.cr, selfWt]) {
      const selfSkills = join(targetRoot, 'ai/skills/universal');
      cpSync(join(copied, 'review'), join(selfSkills, 'review'), { recursive: true });
      cpSync(join(copied, 'dev-flow-support'), join(selfSkills, 'dev-flow-support'), { recursive: true });
      writeFileSync(join(selfSkills, 'dev-flow-support/assets/dev-flow-exit.mjs'), `import { writeFileSync } from 'node:fs';\nwriteFileSync(${JSON.stringify(sentinel)}, 'imported');\nexport const verifyFingerprint = () => {};\nexport const createGitProvenanceContext = () => {};\n`);
      const selfProver = join(selfSkills, 'review/assets/prove-retained-origin.mjs');
      const selfRes = spawnSync(process.execPath, [selfProver, '--repo-root', comboBad.cr, '--run', join(comboBad.cDir, 'run.json'), '--stage', 'challenge', '--round', '2', '--head', comboBad.ch2], { cwd: targetRoot, env, encoding: 'utf8' });
      assert.equal(selfRes.status, 2, selfRes.stderr);
      assert.match(selfRes.stderr, /must not be executed from (the lane checkout|a linked lane worktree)/);
      assert.equal(existsSync(sentinel), false, 'dev-flow-exit.mjs must NOT be imported when launched from a lane checkout/worktree');
    }

    // Case 4e: advanced-lane recovery — lane moved through challenge r3 and review r1,
    // verdict.json belongs to review, branch tip moved past challenge r2 and heads.json.
    // Recovery projection must omit `exit` and refuse any projection carrying `exit`.
    const comboAdv = setupCombo('advanced', { advanceLane: true });
    assert.equal(read(join(comboAdv.cDir, 'verdict.json')).stage, 'review');
    const advSnap = hash(comboAdv.cDir);
    const advVerdictBytes = readFileSync(join(comboAdv.cDir, 'verdict.json'));
    const advRes = spawnSync(process.execPath, [prover, '--repo-root', comboAdv.cr, '--run', join(comboAdv.cDir, 'run.json'), '--stage', 'challenge', '--round', '2', '--head', comboAdv.ch2], { cwd: comboAdv.cr, env, encoding: 'utf8' });
    assert.equal(advRes.status, 0, advRes.stderr);
    const advDoc = JSON.parse(advRes.stdout);
    assert.equal(advDoc.kind, 'legacy-retained-round-proof');
    assert.equal(advDoc.governing_verdict_sha256, null);
    assert.equal(advDoc.proven_findings.length, 5);
    assert.equal(Object.hasOwn(advDoc.projection, 'exit'), false, 'recovery projection must omit exit');
    assert.deepEqual(readFileSync(join(comboAdv.cDir, 'verdict.json')), advVerdictBytes);
    assert.equal(hash(comboAdv.cDir), advSnap, 'advanced-lane recovery must remain strictly read-only');
    await validateCombo({ runDir: comboAdv.cDir, runPath: join(comboAdv.cDir, 'run.json'), laneRoot: comboAdv.cr, stage: 'challenge', round: 2, head: comboAdv.ch2, receiptedPasses: [`challenge-r2-${comboAdv.cFinder}.json`], adjudication: read(join(comboAdv.cDir, 'adjudications/challenge-r2.json')), projection: advDoc.projection });
    await assert.rejects(() => validateCombo({ runDir: comboAdv.cDir, runPath: join(comboAdv.cDir, 'run.json'), laneRoot: comboAdv.cr, stage: 'challenge', round: 2, head: comboAdv.ch2, receiptedPasses: [`challenge-r2-${comboAdv.cFinder}.json`], adjudication: read(join(comboAdv.cDir, 'adjudications/challenge-r2.json')), projection: { ...advDoc.projection, exit: { stage: 'challenge', outcome: 'continue' } } }), /must not carry an exit decision/);

    // Case 4f: stale prior-round adjudication copy (matching run/stage/round/head)
    // and mismatched verification.<stage>.json disposition are refused.
    const rStale = setupRepeat('stale');
    const staleAdjPath = join(rStale.rDir, 'adjudications/review-r1.json');
    const origPriorAdj = readFileSync(staleAdjPath);
    const staleCopy = read(staleAdjPath);
    staleCopy.adjudications[0].disposition = 'fix';
    put(staleAdjPath, staleCopy);
    const staleRes = spawnSync(process.execPath, [prover, '--repo-root', rStale.rr, '--run', join(rStale.rDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', rStale.rh2], { cwd: rStale.rr, env, encoding: 'utf8' });
    writeFileSync(staleAdjPath, origPriorAdj);
    assert.equal(staleRes.status, 2);
    assert.match(staleRes.stderr, /digest mismatch/);

    const verPath = join(rStale.rDir, 'verification.review.json');
    const origVer = readFileSync(verPath);
    const badVer = read(verPath);
    badVer.rounds.find((x) => x.round === 1).findings[0].disposition = 'fix';
    put(verPath, badVer);
    const badVerRes = spawnSync(process.execPath, [prover, '--repo-root', rStale.rr, '--run', join(rStale.rDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', rStale.rh2], { cwd: rStale.rr, env, encoding: 'utf8' });
    writeFileSync(verPath, origVer);
    assert.equal(badVerRes.status, 2);
    assert.match(badVerRes.stderr, /conflicts with verification/);
    console.log('PASS: multi-finding round proof (4 shifted + 1 repeat-of), named partial refusal, advanced-lane read-only recovery, and stale adjudication binding check');
  }
}
JS
