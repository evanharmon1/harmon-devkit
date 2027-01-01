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
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
const [assets, tmp] = process.argv.slice(2);
const source = join(assets, '../../../../..');
const copied = join(tmp, 'skills');
cpSync(join(assets, '../../dev-flow-support'), join(copied, 'dev-flow-support'), { recursive: true });
cpSync(join(assets, '../../orchestrate'), join(copied, 'orchestrate'), { recursive: true });
mkdirSync(join(copied, 'review/assets'), { recursive: true });
cpSync(process.env.REVIEW_RECORDER_TEST_TOOL ?? join(assets, 'record-pass.sh'), join(copied, 'review/assets/record-pass.sh'));
cpSync(join(assets, 'prove-retained-origin.mjs'), join(copied, 'review/assets/prove-retained-origin.mjs'));
cpSync(join(assets, 'recover-retained-round.mjs'), join(copied, 'review/assets/recover-retained-round.mjs'));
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
// A substitute fills a slot only from the fallbacks of the policy it is given
// (harmon-devkit#787). Receipted first, it would block the slot for good: the
// exit engine never counts it and the slot's pass is immutable.
const priorRun = join(tmp,'prior-run'); cpSync(dir,priorRun,{recursive:true});
{
  const primary = policy.stages.challenge.finders[0], substitute = 'copilot-adversarial';
  const by = (fields) => { const pass = envelope('challenge'); Object.assign(pass.payload,fields); put(passFile,pass); };
  const withPolicy = (file) => invoke(argv.map(a=>a===join(repo,'.devflow.toml')?file:a));
  const listing = join(tmp,'fallbacks.toml');
  const listed = cappedReviewPolicy.replace(/^\[stage\.challenge\]$/m,`[stage.challenge]\nfinder_fallbacks = ["${substitute}"]`);
  assert.notEqual(listed,cappedReviewPolicy,'fixture needs a challenge fallback');
  writeFileSync(listing,listed);
  const unlisted = (finder) => (r) => assert.match(r.stderr,new RegExp(`finder ${finder} is not a configured challenge fallback for slot ${primary}`));
  for (const [label,fields,file,check] of [
    ['unlisted substitute',{finder:substitute,substitutes_for:primary},join(repo,'.devflow.toml'),unlisted(substitute)],
    ['wrong finder in the slot',{finder:'nobody'},join(repo,'.devflow.toml'),unlisted('nobody')],
    ['substitute the listing policy does not name',{finder:'nobody',substitutes_for:primary},listing,unlisted('nobody')],
  ]) {
    by(fields);
    refused(label,()=>{ const r = withPolicy(file); check(r); return r; });
  }
  by({finder:substitute,substitutes_for:primary});
  const accepted = withPolicy(listing);
  assert.equal(accepted.status,20,accepted.stdout+accepted.stderr);
  assert.deepEqual(read(join(dir,'run.json')).receipts.filter(x=>x.kind==='pass').map(x=>x.file),[`challenge-r1-${primary}`]);
  rmSync(dir,{recursive:true}); cpSync(priorRun,dir,{recursive:true});
  put(passFile,envelope('challenge'));
}
console.log('PASS: a substitute is recorded only when the given policy lists it; a refused one writes nothing');
// A partial round retains its receipt without replacing the prior verdict.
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
// #2300: real receipts, schema, verification, adjudication and computed exit.
// A second issue on the same line is separate even though both finders also
// agree on the first issue. Record the lower priority first.
{
  const primary = multiPolicy.stages.challenge.finders[0];
  const plan = JSON.parse(sh('bash',[recorder,'--plan','challenge','--policy',join(dir,'policy.json')]));
  assert.deepEqual(plan.finders,[primary,secondSlot]);
  const finding = (finder,n,evidence,priority = 'P2') => ({
    id: `challenge-r1-${finder}-${n}`, path: 'change.txt', line: 1, class: 'correctness',
    provenance: 'original', fingerprint: 'new', priority, recommended_disposition: 'fix', evidence,
  });
  const a = finding(primary,1,'first defect'), b = finding(secondSlot,1,'P1 first defect','P1');
  const c = finding(secondSlot,2,'second defect');
  put(passFile,envelope('challenge',[a]));
  assert.equal(invoke(multiArgs).status,24);
  const other = envelope('challenge',[b,c]);
  Object.assign(other.payload,{ finder: secondSlot, slot: secondSlot, counts: {P0:0,P1:1,P2:1,P3:0} });
  put(passFile,other);
  const ready = invoke(multiArgs);
  assert.equal(ready.status,23,ready.stdout+ready.stderr);
  const verified = read(join(dir,'verification.challenge.json'));
  const groups = verified.adjudication_groups;
  assert.deepEqual(groups,[
    {finding_id:b.id,reviewer_priority:'P1',sources:[
      {finding_id:a.id,finder:primary,reviewer_priority:'P2'},
      {finding_id:b.id,finder:secondSlot,reviewer_priority:'P1'},
    ]},
    {finding_id:c.id,reviewer_priority:'P2'},
  ]);
  assert.equal(verified.verified_findings.length,3);
  const decision = adjudication('challenge',[b,c]);
  Object.assign(decision.adjudications[0],groups[0],{disposition:'fix'});
  put(adjFile,decision);
  const finish = invoke([...multiArgs,'--adjudication',adjFile]);
  assert.equal(finish.status,0,finish.stdout+finish.stderr);
  const verdict = JSON.parse(finish.stdout);
  assert.equal(verdict.rounds_counted,1);
  assert.deepEqual(verdict.split_candidate.finding_ids,[b.id]);
  assert.deepEqual(read(join(dir,'adjudications/challenge-r1.json')),decision);
  assert.equal(read(join(dir,'run.json')).receipts.filter((r)=>r.kind==='pass').length,2);
  const beforeReplay = hash(join(dir,'passes'));
  assert.equal(invoke([...multiArgs,'--adjudication',adjFile]).status,0);
  assert.equal(hash(join(dir,'passes')),beforeReplay);
  rmSync(dir,{recursive:true}); cpSync(multiRun,dir,{recursive:true});
  console.log('PASS: two immutable receipts yield one shared decision plus a distinct defect on the same line');

  // Two attacks quote the exact same call but require independent remedies.
  const timeout = finding(primary,1,'await client.send(request)');
  const retry = finding(secondSlot,1,timeout.evidence,'P1');
  const attack = (finder,report,description) => {
    const pass = envelope('challenge',[report]);
    Object.assign(pass.payload,{finder,slot:finder,counts:{P0:0,P1:0,P2:0,P3:0,[report.priority]:1},
      attack_scenarios:[{id:'attack-1',description,outcome:'surfaced-finding',finding_id:report.id}]});
    put(passFile,pass);
    return invoke(multiArgs);
  };
  assert.equal(attack(primary,timeout,'The server never responds and the request has no deadline.').status,24);
  const proposed = attack(secondSlot,retry,'A lost acknowledgement retries the same write twice.');
  assert.equal(proposed.status,23,proposed.stderr);
  assert.deepEqual(read(join(dir,'verification.challenge.json')).adjudication_groups,[groups[0]]);
  const originalPasses = hash(join(dir,'passes'));
  const separate = adjudication('challenge',[timeout,retry]);
  Object.assign(separate.adjudications[1],{disposition:'fix',reason:'Prevent duplicate writes.',
    match_reason:'The retry repeats a committed write after a lost acknowledgement.'});
  put(adjFile,separate);
  const submit = () => invoke([...multiArgs,'--adjudication',adjFile]);
  refused('each separation needs its own rationale',submit);
  Object.assign(separate.adjudications[0],{reason:'Track the timeout independently.',
    match_reason:'An unresponsive server can hang a single attempt even with retries disabled.'});
  put(adjFile,separate);
  const separated = submit();
  assert.equal(separated.status,0,separated.stdout+separated.stderr);
  assert.deepEqual(JSON.parse(separated.stdout).split_candidate.finding_ids,[retry.id]);
  assert.deepEqual(read(join(dir,'adjudications/challenge-r1.json')),separate);
  assert.equal(submit().status,0);
  assert.equal(hash(join(dir,'passes')),originalPasses);
  rmSync(dir,{recursive:true}); cpSync(multiRun,dir,{recursive:true});
  put(passFile,envelope('challenge')); put(adjFile,adjudication('challenge'));
  console.log('PASS: distinct attack scenarios on identical evidence retain separate decisions and immutable passes');
}
const priorVerdict = '{"stage":"prior","reason":"retain byte for byte"}\n';
writeFileSync(join(dir,'verdict.json'),priorVerdict);
const awaiting = invoke(multiArgs);
assert.equal(awaiting.status,24,awaiting.stdout+awaiting.stderr);
assert.equal(awaiting.stdout,`awaiting slots: ${secondSlot}\n`);
assert.equal(readFileSync(join(dir,'verdict.json'),'utf8'),priorVerdict);
assert.equal(existsSync(join(dir,'heads.json')),false);
// The finder that filled the first slot cannot substitute in the second: the
// exit engine counts it once, so its receipt would block that slot for good.
const reusedPass = envelope('challenge'); Object.assign(reusedPass.payload,{slot:secondSlot,substitutes_for:secondSlot});
put(passFile,reusedPass);
refused('finder already fills another slot of the round',()=>{
  const r = run(process.execPath,[writer,'receipt','--owner-token',token,'--slate',slate,'--session','fixture','--run-id',runId,'--pass',passFile]);
  assert.match(r.stderr,new RegExp(`finder ${reusedPass.payload.finder} already fills another slot of challenge round 1`));
  return r;
});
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
// (harmon-devkit#2549): thin working-tree launcher + closure-only worker,
// all 12 invariants, all 7 edge cases, and AC 7 (run-2502 clean refusal).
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
    return writeUnverifiedEngine(destFile);
  };
  const writeUnverifiedEngine = (destFile) => {
    const shim = Buffer.from(
      `#!/usr/bin/env node\nimport { spawnSync } from 'node:child_process';\nimport { dirname, join } from 'node:path';\nimport { fileURLToPath } from 'node:url';\nimport { readFileSync } from 'node:fs';\nconst here = dirname(fileURLToPath(import.meta.url));\nconst r = spawnSync(process.execPath, [join(here, 'dev-flow-exit.mjs'), ...process.argv.slice(2)], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });\nif (r.stderr) process.stderr.write(r.stderr);\nif ([0, 20, 21, 22, 25].includes(r.status) && process.argv.includes('--json') && process.argv.includes('--history')) {\n  const doc = JSON.parse(r.stdout), hist = JSON.parse(readFileSync(process.argv[process.argv.indexOf('--history') + 1], 'utf8')), runDir = process.argv[process.argv.indexOf('--run') + 1];\n  const run = JSON.parse(readFileSync(join(runDir, 'run.json'), 'utf8')), byId = new Map();\n  for (const rc of (run.receipts || []).filter((e) => e.kind === 'pass')) { const p = JSON.parse(readFileSync(join(runDir, 'passes', rc.file + '.json'), 'utf8')); for (const f of p.payload?.findings || []) byId.set(f.id, { ...f, round: p.payload.round }); }\n  const mark = (e) => { const f = byId.get(e.id); if (!f || !Number.isInteger(f.line)) return e; const hit = hist.some((h) => h.round < f.round && h.path === f.path && [...(h.added_lines || []), ...(h.deleted_lines || [])].some((l) => l <= f.line)); return hit ? { ...e, provenance_status: 'unverified', verified_provenance: f.provenance } : e; };\n  if (Array.isArray(doc.verified_findings)) doc.verified_findings = doc.verified_findings.map(mark);\n  if (Array.isArray(doc.rounds)) doc.rounds = doc.rounds.map((rd) => ({ ...rd, findings: (rd.findings || []).map(mark) }));\n  process.stdout.write(JSON.stringify(doc, null, 2) + '\\n');\n} else { process.stdout.write(r.stdout || ''); }\nprocess.exitCode = r.status ?? 1;\n`,
      'utf8',
    );
    writeFileSync(destFile, shim);
    return shim;
  };
  const legacyEnginePath = join(support, 'legacy-dev-flow-exit.mjs');
  loadLegacyEngine(source, legacyEnginePath);
  // Historical engines predate grouped decisions. Use the same shifted-line
  // simulation on today's engine for the new multi-source recovery case.
  const sharedEnginePath = join(support, 'shared-dev-flow-exit.mjs');
  writeUnverifiedEngine(sharedEnginePath);

  // Build an isolated trusted tool repository with a real bare `origin` remote:
  // toolPreWorkerCommit (v0.80.0, lacks recover-retained-round.mjs)
  //   -> toolFailingVerifierCommit (v0.85.0-fail, verifier emits secret leak tokens & exits 2)
  //   -> toolV1Commit (v0.90.0, valid closure v1)
  //   -> toolV2Commit (origin/main tip, valid closure v2)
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
  const toolProverPath = join(toolRepo, 'ai/skills/universal/review/assets/prove-retained-origin.mjs');
  const toolWorkerPath = join(toolRepo, 'ai/skills/universal/review/assets/recover-retained-round.mjs');
  const toolExitPath = join(toolRepo, 'ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs');
  const realProverBytes = readFileSync(toolProverPath);
  const realWorkerBytes = readFileSync(toolWorkerPath);
  const realExitBytes = readFileSync(toolExitPath);

  // Commit 0 (v0.80.0): pre-worker closure lacking recover-retained-round.mjs (Invariant 1).
  rmSync(toolWorkerPath);
  tg('add', '-A'); tg('commit', '-qm', 'v0 pre-worker closure');
  const toolPreWorkerCommit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.80.0', '-m', 'release v0.80.0');

  // Commit 1 (v0.85.0-fail): has worker, but dev-flow-exit.mjs fails loudly when spawned as CLI (Invariant 11).
  writeFileSync(toolWorkerPath, realWorkerBytes, { mode: 0o755 });
  const failingExitSource = realExitBytes.toString('utf8').replace(
    /^#!\/usr\/bin\/env node\n/,
    '#!/usr/bin/env node\nif (process.argv[1] && process.argv[1].endsWith("dev-flow-exit.mjs")) { process.stdout.write("UNIQUE_VERIFIER_STDOUT_LEAK_TOKEN\\n"); process.stderr.write("UNIQUE_VERIFIER_STDERR_LEAK_TOKEN\\n"); process.exit(2); }\n',
  );
  assert.notEqual(failingExitSource, realExitBytes.toString('utf8'));
  writeFileSync(toolExitPath, failingExitSource, { mode: 0o755 });
  tg('add', '-A'); tg('commit', '-qm', 'v0.85 failing verifier closure');
  const toolFailingVerifierCommit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.85.0-fail', '-m', 'release v0.85.0-fail');

  // Commit 1b (v0.85.1-timeout): worker uses a short EXIT_ENGINE_TIMEOUT_MS and dev-flow-exit.mjs sleeps past it.
  const timedOutWorkerSource = realWorkerBytes.toString('utf8').replace(
    /^export const EXIT_ENGINE_TIMEOUT_MS = 4 \* GIT_NETWORK_TIMEOUT_MS$/m,
    'export const EXIT_ENGINE_TIMEOUT_MS = 300',
  );
  assert.notEqual(timedOutWorkerSource, realWorkerBytes.toString('utf8'), 'expected EXIT_ENGINE_TIMEOUT_MS constant');
  writeFileSync(toolWorkerPath, timedOutWorkerSource, { mode: 0o755 });
  const slowExitSource = realExitBytes.toString('utf8').replace(
    /^#!\/usr\/bin\/env node\n/,
    '#!/usr/bin/env node\nif (process.argv[1] && process.argv[1].endsWith("dev-flow-exit.mjs")) { process.stdout.write("UNIQUE_TIMEOUT_STDOUT_LEAK_TOKEN\\n"); process.stderr.write("UNIQUE_TIMEOUT_STDERR_LEAK_TOKEN\\n"); Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10_000); process.exit(0); }\n',
  );
  assert.notEqual(slowExitSource, realExitBytes.toString('utf8'));
  writeFileSync(toolExitPath, slowExitSource, { mode: 0o755 });
  tg('add', '-A'); tg('commit', '-qm', 'v0.85.1 timed-out verifier closure');
  tg('tag', '-a', 'v0.85.1-timeout', '-m', 'release v0.85.1-timeout');

  // Commit 1c (v0.85.2-branch-timeout): prover lowers GIT_NETWORK_TIMEOUT_MS to 1000ms for branchHead timeout test.
  const shortBranchProverSource = realProverBytes.toString('utf8').replace(
    /^export const GIT_NETWORK_TIMEOUT_MS = 30_000$/m,
    'export const GIT_NETWORK_TIMEOUT_MS = 1000',
  );
  assert.notEqual(shortBranchProverSource, realProverBytes.toString('utf8'), 'expected GIT_NETWORK_TIMEOUT_MS constant');
  writeFileSync(toolProverPath, shortBranchProverSource, { mode: 0o755 });
  writeFileSync(toolWorkerPath, realWorkerBytes, { mode: 0o755 });
  writeFileSync(toolExitPath, realExitBytes, { mode: 0o755 });
  tg('add', '-A'); tg('commit', '-qm', 'v0.85.2 short network-timeout closure for branchHead test');
  tg('tag', '-a', 'v0.85.2-branch-timeout', '-m', 'release v0.85.2-branch-timeout');

  // Commit 1d (v0.85.3-processes): worker and engine misbehave as FIXTURE_RECOVERY asks (harmon-devkit#2557).
  // Each process records its pid in FIXTURE_PIDS; the shell and its sleep ignore the forwarded signals.
  const processFixture = (role, body) => `#!/usr/bin/env node
if (process.env.FIXTURE_RECOVERY && process.argv[1]?.endsWith(${JSON.stringify(role === 'engine' ? 'dev-flow-exit.mjs' : 'recover-retained-round.mjs')})) {
  const { spawn: fxSpawn, spawnSync: fxSpawnSync } = await import('node:child_process');
  const { existsSync: fxExists, writeFileSync: fxWrite, renameSync: fxRename } = await import('node:fs');
  const mode = process.env.FIXTURE_RECOVERY, pids = process.env.FIXTURE_PIDS;
  const record = (name) => { fxWrite(pids + '/' + name + '.tmp', String(process.pid)); fxRename(pids + '/' + name + '.tmp', pids + '/' + name); };
  const tree = 'trap "" TERM INT HUP QUIT; sleep 120 & echo $! >"$0/g.tmp"; mv "$0/g.tmp" "$0/grandchild"; echo $$ >"$0/c.tmp"; mv "$0/c.tmp" "$0/child"; wait';
  const nap = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
${body}
}
`;
  const processWorkerSource = realWorkerBytes.toString('utf8').replace(/^#!\/usr\/bin\/env node\n/, () => processFixture('worker', `
  record('worker');
  if (mode === 'never-ends') {
    process.stdout.write('UNIQUE_STOPPED_WORKER_STDOUT_TOKEN\\n'); process.stderr.write('UNIQUE_STOPPED_WORKER_STDERR_TOKEN\\n');
    fxSpawnSync('bash', ['-c', tree, pids], { stdio: 'ignore' });
  }
  if (mode === 'flood') {
    const [out, err] = process.env.FIXTURE_FLOOD_MIB.split(',').map((mib) => Buffer.alloc(mib * 1024 * 1024, 120));
    process.stderr.write('UNIQUE_STOPPED_WORKER_STDERR_TOKEN\\n'); process.stderr.write(err); process.stdout.write(out);
    await new Promise((done) => setTimeout(done, 120_000));
  }
  // Leaves an ended process in the worker's group; its parent has left the group and never collects it.
  if (mode === 'uncollected') {
    fxSpawn('python3', ['-c', \`import os, sys, time
group, pids = int(sys.argv[1]), sys.argv[2]
os.setpgid(0, 0)
ended, held = os.pipe()
if os.fork() == 0:
    os.setpgid(0, group)
    os._exit(0)
os.close(held)
os.read(ended, 1)  # End of file: the child held the only write end, so it has ended.
with open(pids + "/holder.tmp", "w") as f: f.write(str(os.getpid()))
os.rename(pids + "/holder.tmp", pids + "/holder")
time.sleep(120)\`, String(process.pid), pids], { stdio: 'ignore' }).unref();
    while (!fxExists(pids + '/holder')) nap(20);
  }
  // Records the signal it receives and only then ends, so a kill without a signal first leaves no record.
  if (mode === 'takes-signal') {
    for (const name of ['SIGTERM', 'SIGINT', 'SIGHUP', 'SIGQUIT']) process.on(name, () => { fxWrite(pids + '/../signal', name); process.exit(0); });
    record('ready');
    await new Promise((done) => setTimeout(done, 120_000));
  }
  if (mode === 'ignores-signals') {
    for (const name of ['SIGTERM', 'SIGINT', 'SIGHUP', 'SIGQUIT']) process.on(name, () => {});
    record('ready');
    await new Promise((done) => setTimeout(done, 120_000));
  }
  if (mode === 'slow') nap(Number(process.env.FIXTURE_NAP_MS));
  // Holds the worker's output pipes open as well as staying alive, in the worker's group or in its own session.
  if (mode === 'background' || mode === 'holds-output') { fxSpawn('bash', ['-c', tree, pids], { stdio: 'inherit', detached: mode === 'holds-output' }).unref(); while (!fxExists(pids + '/child')) nap(20); }`)).replace(
    /^export const EXIT_ENGINE_TIMEOUT_MS = 4 \* GIT_NETWORK_TIMEOUT_MS$/m,
    'export const EXIT_ENGINE_TIMEOUT_MS = Number(process.env.FIXTURE_LIMIT_MS ?? 4 * GIT_NETWORK_TIMEOUT_MS)',
  );
  assert.match(processWorkerSource, /FIXTURE_LIMIT_MS \?\? 4/);
  writeFileSync(toolWorkerPath, processWorkerSource, { mode: 0o755 });
  writeFileSync(toolExitPath, realExitBytes.toString('utf8').replace(/^#!\/usr\/bin\/env node\n/, () => processFixture('engine', `
  if (mode === 'engine-waits') { record('engine'); fxSpawnSync('bash', ['-c', tree, pids], { stdio: 'ignore' }); }`)), { mode: 0o755 });
  writeFileSync(toolProverPath, realProverBytes, { mode: 0o755 });
  tg('add', '-A'); tg('commit', '-qm', 'v0.85.3 closure whose processes misbehave on request');
  tg('tag', '-a', 'v0.85.3-processes', '-m', 'release v0.85.3-processes');

  // Commit 2 (v0.90.0): valid closure v1 (intentionally omits .devflow.toml from toolRepo).
  writeFileSync(toolProverPath, realProverBytes, { mode: 0o755 });
  writeFileSync(toolWorkerPath, realWorkerBytes, { mode: 0o755 });
  writeFileSync(toolExitPath, realExitBytes, { mode: 0o755 });
  tg('add', '-A'); tg('commit', '-qm', 'v1 trusted verifier closure');
  const toolV1Commit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.90.0', '-m', 'release v0.90.0');

  // Commit 3 (origin/main): valid closure v2 with distinct digest.
  const pcPath = join(toolRepo, 'ai/skills/universal/review/assets/policy-contract.json');
  writeFileSync(pcPath, `${readFileSync(pcPath, 'utf8')}\n`);
  tg('add', '-A'); tg('commit', '-qm', 'v2 trusted verifier closure');
  const toolV2Commit = tg('rev-parse', 'HEAD');
  tg('remote', 'add', 'origin', toolBare);
  tg('push', '-q', 'origin', 'main', 'refs/tags/v0.80.0', 'refs/tags/v0.85.0-fail', 'refs/tags/v0.85.1-timeout', 'refs/tags/v0.85.2-branch-timeout', 'refs/tags/v0.85.3-processes', 'refs/tags/v0.90.0');

  // Non-ancestor lane branch + tag on origin.
  tg('switch', '-qc', 'lane-branch-untrusted');
  writeFileSync(toolExitPath, '#!/usr/bin/env node\nthrow new Error("LANE-BRANCH-CODE-EXECUTED");\n');
  tg('add', '-A'); tg('commit', '-qm', 'untrusted lane branch verifier');
  const toolLaneCommit = tg('rev-parse', 'HEAD');
  tg('tag', '-a', 'v0.99.0-lane', '-m', 'untrusted lane tag');
  tg('push', '-q', 'origin', 'lane-branch-untrusted', 'refs/tags/v0.99.0-lane');
  tg('switch', '-q', 'main');
  // Tamper working-tree files in toolRepo to prove recovery NEVER imports or runs from a working tree.
  writeFileSync(toolExitPath, '#!/usr/bin/env node\nthrow new Error("WORKING-TREE-CODE-EXECUTED");\n');
  writeFileSync(toolWorkerPath, '#!/usr/bin/env node\nthrow new Error("WORKING-TREE-WORKER-EXECUTED");\n');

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
    if (!opts.noPolicy) writeFileSync(join(sRepo, '.devflow.toml'), opts.policyText ?? reviewOnlyPolicy);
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

    const stageName = opts.stageName ?? (opts.noPolicy ? 'challenge' : 'review');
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
    const sRunId = `run-2549-${label}`, sSlate = `solo-${sRunId}`;
    const sToken = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', sSlate, '--session', 'fixture', '--issues', '2549'], sRepo);
    const sIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', sToken, '--session', 'fixture', '--run-id', sRunId, '--issue', '2549', '--title', 'shift', '--url', 'https://github.com/example/repo/issues/2549', '--branch', `fix-${label}`, '--base', sBase, '--policy', sPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], sRepo));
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
            ...(stageName === 'challenge' ? { attack_scenarios: [{ id: `as-${roundNum}`, description: opts.attackDesc ?? 'fixture', outcome: 'held', finding_id: null }] } : {}) } });
      }
      const a = [
        '--repo-root', sRepo, '--slate', sSlate, '--session', 'fixture', '--run-id', sRunId,
        '--pass', pf, '--head', reviewedHead, '--policy', policyArg,
        '--exit-engine', opts.shared ? sharedEnginePath : legacyEnginePath, ...extraRec,
      ];
      if (disp !== null) {
        put(af, { schema: 2, run_id: sRunId, stage: stageName, round: roundNum, reviewed_head: reviewedHead,
          adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: typeof disp === 'function' ? disp(f) : disp, reason: 'fixture', evidence: 'fixture', override: null })) });
        if (opts.shared) {
          // A second immutable pass agrees, including in the earlier rounds
          // whose dispositions retained-round recovery uses for repeat checks.
          const finder = 'copilot-verification'
          const peer = read(pf), decision = read(af)
          peer.payload.finder = peer.payload.slot = finder
          for (const [i, f] of peer.payload.findings.entries()) {
            const entry = decision.adjudications[i]
            f.id = f.id.replace(sFinder, finder)
            if (roundNum === 3) {
              f.evidence = 'The earlier edit shifted this line beyond the tracked span.'
              entry.match_reason = 'Both reports trace the shifted issue to the same edit at line 1268.'
            }
            entry.sources = [
              { finding_id: entry.finding_id, finder: sFinder, reviewer_priority: f.priority },
              { finding_id: f.id, finder, reviewer_priority: f.priority },
            ]
          }
          put(af, decision)
          put(pf + '.peer', peer)
          sw('receipt', '--pass', pf + '.peer')
        }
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
    return { sRepo, sDir, sRunId, sSlate, sFinder, sToken, sBase, h1, h2, h3, targetPath, rec, sg, sw, pre3, blockH3, adjH3, tail1, writeTarget, stageName };
  };
  const runProver = (s, fid = null, headArg = s.h3, extraArgs = [], roundArg = '3', stageArg = s.stageName ?? 'review') => spawnSync(process.execPath, [
    prover, '--repo-root', s.sRepo, '--tool-repo', toolRepo, '--run', join(s.sDir, 'run.json'),
    '--stage', stageArg, '--round', String(roundArg), '--head', headArg,
    ...(fid ? ['--finding', fid] : []), ...extraArgs,
  ], { cwd: s.sRepo, env, encoding: 'utf8' });

  {
    const shared = setup('shared', { shared: true,
      policyText: reviewOnlyPolicy.replace('finders = ["codex-verification"]', 'finders = ["codex-verification", "copilot-verification"]') })
    const finding = { id: `review-r3-${shared.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening',
      provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shared shifted issue' }
    const recorded = shared.rec(3, shared.h3, [finding], 'defer')
    assert.equal(recorded.status, 0, recorded.stderr)
    const proof = runProver(shared)
    assert.equal(proof.status, 0, proof.stderr)
    const recovered = JSON.parse(proof.stdout)
    assert.deepEqual(recovered.projection.findingAttributions.map((f) => f.id).sort(),
      [finding.id, 'review-r3-copilot-verification-1'])
    const rationale = recovered.projection.adjudication.adjudications[0].match_reason
    assert.match(rationale, /same edit at line 1268/)
    const redacted = runProver(shared, null, shared.h3, ['--redact-narrative'])
    assert.equal(redacted.status, 0, redacted.stderr)
    assert.equal(JSON.parse(redacted.stdout).projection.adjudication.adjudications[0].match_reason, '[REDACTED]')
    assert.ok(!redacted.stdout.includes(rationale))
    assert.equal(read(join(shared.sDir, 'adjudications/review-r3.json')).adjudications[0].match_reason, rationale)
    console.log('PASS: retained recovery verifies both findings behind a shared decision')
  }

  // 1. Trust model + Invariants 1, 2, 9, 10, 11, 12.
  const ok = setup('ok');
  const f3a = { id: `review-r3-${ok.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted original 1' };
  const f3b = { id: `review-r3-${ok.sFinder}-2`, path: 'target.mjs', line: 1269, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted original 2' };
  assert.equal(ok.rec(3, ok.h3, [f3a, f3b], 'defer').status, 0);
  const rawVerdict = read(join(ok.sDir, 'verdict.json'));
  assert.equal(rawVerdict.verified_findings.find((f) => f.id === f3a.id).provenance_status, 'unverified');
  assert.equal(rawVerdict.verified_findings.find((f) => f.id === f3b.id).provenance_status, 'unverified');
  const snap = { pass: readFileSync(join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`)), adj: readFileSync(join(ok.sDir, 'adjudications/review-r3.json')), run: readFileSync(join(ok.sDir, 'run.json')), verdict: readFileSync(join(ok.sDir, 'verdict.json')) };
  assert.equal(ok.rec(3, ok.h3, [f3a, f3b], null).status, 0);
  assert.deepEqual(readFileSync(join(ok.sDir, 'passes', `review-r3-${ok.sFinder}.json`)), snap.pass);
  assert.deepEqual(readFileSync(join(ok.sDir, 'adjudications/review-r3.json')), snap.adj);
  assert.deepEqual(readFileSync(join(ok.sDir, 'run.json')), snap.run);
  assert.deepEqual(readFileSync(join(ok.sDir, 'verdict.json')), snap.verdict);
  const afterReplayDir = hash(ok.sDir);

  // Invariant 2: stale refs/remotes/origin/main at toolV1Commit and no origin/HEAD; recovery uses remote-advertised toolV2Commit and writes NO ref.
  tg('update-ref', 'refs/remotes/origin/main', toolV1Commit);
  const proved = runProver(ok);
  assert.equal(proved.status, 0, proved.stderr);
  const proofDoc = JSON.parse(proved.stdout);
  assert.equal(proofDoc.verifier_commit, toolV2Commit);
  assert.match(proofDoc.verifier_closure_sha256, /^sha256:[0-9a-f]{64}$/);
  assert.equal(proofDoc.projection.exit, undefined, 'recovery projection must not carry a historical exit decision');
  // Invariant 9: minimal recovery record keys only.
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

  // Refusals: pre-worker commit/tag (Invariant 1), lane-branch commit/tag, mutable refs, location overrides, unknown flags.
  for (const [label, extra, pat] of [
    ['pre-worker commit', ['--verifier-ref', toolPreWorkerCommit], new RegExp(`${toolPreWorkerCommit}.*recover-retained-round\\.mjs`)],
    ['pre-worker tag', ['--verifier-ref', 'v0.80.0'], new RegExp(`${toolPreWorkerCommit}.*recover-retained-round\\.mjs`)],
    ['lane-branch commit', ['--verifier-ref', toolLaneCommit], /not an ancestor of default branch/],
    ['non-ancestor tag', ['--verifier-ref', 'v0.99.0-lane'], /not an ancestor of default branch/],
    ['branch ref', ['--verifier-ref', 'lane-branch-untrusted'], /does not exist on origin|refused/],
    ['HEAD ref', ['--verifier-ref', 'HEAD'], /refused/],
    ['refs/heads ref', ['--verifier-ref', 'refs/heads/main'], /refused/],
    ['location --exit-engine', ['--exit-engine', join(support, 'dev-flow-exit.mjs')], /location-selected verifier/],
    ['location --verifier-dir', ['--verifier-dir', support], /location-selected verifier/],
    ['location --verifier-path', ['--verifier-path', join(support, 'dev-flow-exit.mjs')], /location-selected verifier/],
    ['location --tool-dir', ['--tool-dir', support], /location-selected verifier/],
    ['location --closure', ['--closure', copied], /location-selected verifier/],
    ['disallowed --out', ['--out', join(tmp, 'nope.json')], /usage:/],
    ['disallowed --verdict', ['--verdict', join(ok.sDir, 'verdict.json')], /usage:/],
  ]) {
    const r = runProver(ok, null, ok.h3, extra);
    assert.equal(r.status, 2, `${label}: expected refusal`);
    assert.match(r.stderr, pat, `${label}: ${r.stderr}`);
    assert.doesNotMatch(r.stderr, /LANE-BRANCH-CODE-EXECUTED|WORKING-TREE-CODE-EXECUTED|WORKING-TREE-WORKER-EXECUTED/);
  }

  // Invariant 1 (structural): worker refuses BOTH direct execution AND dynamic import from any Git working tree.
  const sourceWorker = join(source, 'ai/skills/universal/review/assets/recover-retained-round.mjs');
  const directWtWorker = spawnSync(process.execPath, [
    sourceWorker, '--tool-repo', toolRepo, '--verifier-commit', toolV2Commit,
    '--verifier-closure-sha256', proofDoc.verifier_closure_sha256,
    '--repo-root', ok.sRepo, '--run', join(ok.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', ok.h3,
  ], { cwd: source, env, encoding: 'utf8' });
  assert.notEqual(directWtWorker.status, 0);
  assert.match(directWtWorker.stderr, /never from a Git working tree or repository/);
  const importWtWorker = spawnSync(process.execPath, [
    '--input-type=module', '-e', `await import(${JSON.stringify(sourceWorker)});`,
  ], { cwd: source, env, encoding: 'utf8' });
  assert.notEqual(importWtWorker.status, 0);
  assert.match(importWtWorker.stderr, /never from a Git working tree or repository/);
  // Hermetic ceiling-directory control: GIT_CEILING_DIRECTORIES cannot hide the working tree from the guard.
  const ceilingWtWorker = spawnSync(process.execPath, [
    '--input-type=module', '-e', `await import(${JSON.stringify(sourceWorker)});`,
  ], { cwd: source, env: { ...env, GIT_CEILING_DIRECTORIES: join(source, 'ai/skills') }, encoding: 'utf8' });
  assert.notEqual(ceilingWtWorker.status, 0);
  assert.match(ceilingWtWorker.stderr, /never from a Git working tree or repository/);

  // Invariant 1 (fail-closed guard): non-"not a git repository" probe failures (e.g. dubious ownership / bad config) refuse.
  const workerOutsideRepo = join(copied, 'review/assets/recover-retained-round.mjs');
  const badGitConfig = join(tmp, 'bad-global-gitconfig');
  writeFileSync(badGitConfig, '[broken\n');
  const badCfgWorker = spawnSync(process.execPath, [
    '--input-type=module', '-e', `await import(${JSON.stringify(workerOutsideRepo)});`,
  ], { cwd: copied, env: { ...env, GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: badGitConfig }, encoding: 'utf8' });
  assert.notEqual(badCfgWorker.status, 0);
  assert.match(badCfgWorker.stderr, /could not establish that the worker is outside a Git working tree or repository/);
  const dubiousGitBin = join(tmp, 'dubious-git-bin');
  mkdirSync(dubiousGitBin);
  writeFileSync(join(dubiousGitBin, 'git'), '#!/usr/bin/env bash\necho "fatal: detected dubious ownership in repository at \'/worktree\'" >&2\nexit 128\n', { mode: 0o755 });
  const dubiousWorker = spawnSync(process.execPath, [
    '--input-type=module', '-e', `await import(${JSON.stringify(sourceWorker)});`,
  ], { cwd: source, env: { ...env, PATH: `${dubiousGitBin}:${env.PATH}` }, encoding: 'utf8' });
  assert.notEqual(dubiousWorker.status, 0);
  assert.match(dubiousWorker.stderr, /could not establish that the worker is outside a Git working tree or repository/);

  // Invariant 10: worker rejects --default-commit even when extracted outside any Git repository.
  const workerDefaultCommitArg = spawnSync(process.execPath, [
    workerOutsideRepo, '--tool-repo', toolRepo, '--verifier-commit', toolV2Commit,
    '--verifier-closure-sha256', proofDoc.verifier_closure_sha256, '--default-commit', toolV2Commit,
    '--repo-root', ok.sRepo, '--run', join(ok.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', ok.h3,
  ], { cwd: copied, env, encoding: 'utf8' });
  assert.equal(workerDefaultCommitArg.status, 2);
  assert.match(workerDefaultCommitArg.stderr, /usage:/);

  // Invariant 11: failing child verifier and run-record validator output is NEVER echoed in error messages.
  const failVerRes = runProver(ok, null, ok.h3, ['--verifier-ref', 'v0.85.0-fail']);
  assert.equal(failVerRes.status, 2);
  assert.match(failVerRes.stderr, /trusted verifier failed for review round 3 \(exit 2\)/);
  assert.doesNotMatch(failVerRes.stderr, /UNIQUE_VERIFIER_STDERR_LEAK_TOKEN|UNIQUE_VERIFIER_STDOUT_LEAK_TOKEN/);
  assert.doesNotMatch(failVerRes.stdout, /UNIQUE_VERIFIER_STDERR_LEAK_TOKEN|UNIQUE_VERIFIER_STDOUT_LEAK_TOKEN/);

  // Recovery timeouts (harmon-devkit#2556):
  // 1. Exit-engine timeout fails naming stage and round without echoing child stdout/stderr.
  {
    const timeoutVerRes = runProver(ok, null, ok.h3, ['--verifier-ref', 'v0.85.1-timeout']);
    assert.equal(timeoutVerRes.status, 2, timeoutVerRes.stderr);
    assert.match(timeoutVerRes.stderr, /trusted verifier timed out for review round 3 after 300ms/);
    assert.doesNotMatch(timeoutVerRes.stderr, /UNIQUE_TIMEOUT_STDERR_LEAK_TOKEN|UNIQUE_TIMEOUT_STDOUT_LEAK_TOKEN/);
    assert.doesNotMatch(timeoutVerRes.stdout, /UNIQUE_TIMEOUT_STDERR_LEAK_TOKEN|UNIQUE_TIMEOUT_STDOUT_LEAK_TOKEN/);
  }
  // 2. Shared gitRaw helper bounds calls with no explicit timeout and honors explicit caller overrides.
  {
    const sleepGitBin = join(tmp, 'sleep-git-bin');
    const delayGitBin = join(tmp, 'delay-git-bin');
    mkdirSync(sleepGitBin);
    mkdirSync(delayGitBin);
    writeFileSync(
      join(sleepGitBin, 'git'),
      `#!/usr/bin/env bash\nexec ${JSON.stringify(process.execPath)} -e 'process.stderr.write("STUB_GIT_STDERR_PROGRESS_TOKEN\\n"); Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5000);'\n`,
      { mode: 0o755 },
    );
    writeFileSync(
      join(delayGitBin, 'git'),
      `#!/usr/bin/env bash\nexec ${JSON.stringify(process.execPath)} -e 'Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 350); process.stdout.write("commit\\n");'\n`,
      { mode: 0o755 },
    );
    const proverSrc = readFileSync(prover, 'utf8');
    const shortProver = join(tmp, 'short-timeout-prover.mjs');
    const shortSrc = proverSrc.replace(
      /^export const GIT_NETWORK_TIMEOUT_MS = 30_000$/m,
      'export const GIT_NETWORK_TIMEOUT_MS = 200',
    );
    assert.notEqual(shortSrc, proverSrc, 'expected GIT_NETWORK_TIMEOUT_MS = 30_000 in prove-retained-origin.mjs');
    writeFileSync(shortProver, shortSrc, { mode: 0o755 });

    const timeoutProbeScript = `
      import assert from 'node:assert/strict';
      const [mode, modPath, repoDir, sha] = process.argv.slice(1);
      const { GIT_NETWORK_TIMEOUT_MS, gitRaw, assertCommit } = await import(modPath);
      const assertTimedOut = (fn, expectedMs, label) => {
        assert.throws(fn, (err) => {
          assert.equal(err.message, 'git cat-file timed out after ' + expectedMs + 'ms', label);
          assert.doesNotMatch(err.message, /STUB_GIT_STDERR_PROGRESS_TOKEN/, label);
          return true;
        }, label);
      };
      if (mode === 'real-override') {
        assert.equal(GIT_NETWORK_TIMEOUT_MS, 30_000);
        assertTimedOut(() => gitRaw(repoDir, ['cat-file', '-t', sha], { timeout: 150 }), 150, 'real-override');
      } else if (mode === 'default-bound') {
        assert.equal(GIT_NETWORK_TIMEOUT_MS, 200);
        for (const [label, fn] of [
          ['omitted opts', () => gitRaw(repoDir, ['cat-file', '-t', sha])],
          ['undefined timeout', () => gitRaw(repoDir, ['cat-file', '-t', sha], { timeout: undefined })],
          ['assertCommit caller', () => assertCommit(repoDir, sha, 'stub commit')],
        ]) {
          assertTimedOut(fn, 200, label);
        }
      } else if (mode === 'longer-override') {
        assertTimedOut(() => gitRaw(repoDir, ['cat-file', '-t', sha]), 200, 'default before longer override');
        const res = gitRaw(repoDir, ['cat-file', '-t', sha], { timeout: 2500 });
        assert.equal(res.stdout.trim(), 'commit');
      }
    `;
    const runProbe = (mode, modPath, binDir) => spawnSync(
      process.execPath,
      ['--input-type=module', '-e', timeoutProbeScript, mode, modPath, ok.sRepo, ok.h3],
      { cwd: ok.sRepo, env: { ...env, PATH: `${binDir}:${env.PATH}` }, encoding: 'utf8' },
    );
    const p1 = runProbe('real-override', prover, sleepGitBin);
    assert.equal(p1.status, 0, p1.stderr);
    const p2 = runProbe('default-bound', shortProver, sleepGitBin);
    assert.equal(p2.status, 0, p2.stderr);
    const p3 = runProbe('longer-override', shortProver, delayGitBin);
    assert.equal(p3.status, 0, p3.stderr);

    // 3. Lane-binding branchHead lookup uses a timeout-aware executor and reports bounded stage/round failure.
    const branchSleepGitBin = join(tmp, 'branch-sleep-git-bin');
    mkdirSync(branchSleepGitBin);
    writeFileSync(
      join(branchSleepGitBin, 'git'),
      [
        '#!/usr/bin/env bash',
        'if [[ "$*" == *"rev-parse --verify --quiet refs/heads/"* ]]; then',
        `  exec ${JSON.stringify(process.execPath)} -e 'const { execFileSync } = require("node:child_process"); Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 4000); process.stdout.write(execFileSync(process.argv[1], process.argv.slice(2)));' ${JSON.stringify(realGit)} "$@"`,
        'fi',
        `exec ${JSON.stringify(realGit)} "$@"`,
        '',
      ].join('\n'),
      { mode: 0o755 },
    );
    const branchTimeoutRes = spawnSync(
      process.execPath,
      [
        prover, '--repo-root', ok.sRepo, '--tool-repo', toolRepo,
        '--verifier-ref', 'v0.85.2-branch-timeout',
        '--run', join(ok.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', ok.h3,
      ],
      { cwd: ok.sRepo, env: { ...env, PATH: `${branchSleepGitBin}:${env.PATH}` }, encoding: 'utf8' },
    );
    assert.equal(branchTimeoutRes.status, 2, branchTimeoutRes.stderr);
    assert.match(branchTimeoutRes.stderr, /lane binding for retained run could not be established for review round 3/);
    assert.doesNotMatch(branchTimeoutRes.stderr, /ETIMEDOUT|rev-parse/);
  }
  console.log('PASS: recovery gitRaw default/override timeouts, branchHead timeout, and exit-engine timeout with silent output');

  // Nothing a recovery started outlives the launcher (harmon-devkit#2557).
  // Durations use the monotonic clock; the only fixed wait is the slow recovery's own.
  {
    const proverSource = readFileSync(prover, 'utf8');
    const variant = (name, pattern, replacement) => {
      const path = join(tmp, name), text = proverSource.replace(pattern, () => replacement);
      assert.notEqual(text, proverSource, `${name}: expected the constant`);
      writeFileSync(path, text, { mode: 0o755 });
      return path;
    };
    let attempts = 0;
    const start = (mode, extra = {}, tool = ['--tool-repo', toolRepo, '--verifier-ref', 'v0.85.3-processes']) => {
      const dir = join(tmp, `processes-${attempts += 1}-${mode}`);
      const pids = join(dir, 'pids'), scratch = join(dir, 'tmp');
      mkdirSync(pids, { recursive: true }); mkdirSync(scratch);
      return { pids, scratch, tool, env: { ...env, TMPDIR: scratch, FIXTURE_RECOVERY: mode, FIXTURE_PIDS: pids, ...extra } };
    };
    const launcherArgs = (launcher, fixture) => [launcher, '--repo-root', ok.sRepo, ...fixture.tool,
      '--run', join(ok.sDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', ok.h3];
    const recover = (launcher, fixture, nodeArgs = []) => spawnSync(process.execPath, [...nodeArgs, ...launcherArgs(launcher, fixture)],
      { cwd: ok.sRepo, env: fixture.env, encoding: 'utf8', timeout: 90_000, maxBuffer: 64 * 1024 * 1024 });
    const recorded = (fixture, names) => names.every((name) => existsSync(join(fixture.pids, name)));
    // A zombie has ended; only its parent has not collected it yet.
    const running = (fixture) => readdirSync(fixture.pids).filter((name) => {
      const pid = readFileSync(join(fixture.pids, name), 'utf8').trim();
      const state = spawnSync('ps', ['-o', 'stat=', '-p', pid], { encoding: 'utf8' }).stdout.trim();
      return state !== '' && !state.startsWith('Z');
    });
    // Only what a recovery creates; other tools may keep a cache in the same place.
    const leftovers = (fixture) => readdirSync(fixture.scratch).filter((name) => name.startsWith('devflow-recovery-'));
    const assertAllEnded = (fixture, names, label) => {
      const left = running(fixture);
      for (const name of left) { try { process.kill(Number(readFileSync(join(fixture.pids, name), 'utf8')), 'SIGKILL'); } catch {} }
      assert.deepEqual(readdirSync(fixture.pids).sort(), [...names].sort(), `${label}: every process started`);
      assert.deepEqual(left, [], `${label}: no process is left running`);
      assert.deepEqual(leftovers(fixture), [], `${label}: nothing is left in the temporary directory`);
    };
    // A loaded host can reach a short limit before the whole tree has started, so lengthen it until it has.
    const recoverPastLimit = (launcher, mode, names, extra, tool) => {
      for (const limit of [1500, 6000, 24_000]) {
        const fixture = start(mode, { ...extra, FIXTURE_LIMIT_MS: String(limit) }, tool);
        const res = recover(launcher, fixture);
        if (recorded(fixture, names) || limit === 24_000) return { fixture, res, limit };
        assertAllEnded(fixture, readdirSync(fixture.pids), `${mode} before its tree started`);
      }
    };

    // The engine's own deadline: the worker ends only the engine; the launcher ends the rest.
    {
      const names = ['worker', 'engine', 'child', 'grandchild'];
      const { fixture, res, limit } = recoverPastLimit(prover, 'engine-waits', names);
      assertAllEnded(fixture, names, 'engine deadline');
      assert.equal(res.status, 2, res.stderr);
      assert.equal(res.stderr, `prove-retained-origin: trusted verifier timed out for review round 3 after ${limit}ms\n`);
    }
    // A worker that never ends is stopped at the launcher's bound.
    {
      const boundedProver = variant('bounded-prover.mjs',
        /^export const RECOVERY_WORKER_TIMEOUT_MS = 50 \* GIT_NETWORK_TIMEOUT_MS$/m,
        'export const RECOVERY_WORKER_TIMEOUT_MS = Number(process.env.FIXTURE_LIMIT_MS)');
      const names = ['worker', 'child', 'grandchild'];
      const { fixture, res, limit } = recoverPastLimit(boundedProver, 'never-ends', names);
      assertAllEnded(fixture, names, 'launcher bound');
      assert.equal(res.status, 2, res.stderr);
      assert.equal(res.stdout, '');
      assert.equal(res.stderr, `prove-retained-origin: recovery for review round 3 was stopped after ${limit}ms\n`);
    }
    // A recovery slower than one Git limit is not ended: the bound stays the shipped multiple of a shorter limit.
    {
      // The worst case stated beside the constant is 1355 s.
      const { RECOVERY_WORKER_TIMEOUT_MS: bound } = await import(prover);
      assert.ok(bound >= 1_355_000, `the bound of ${bound}ms is below the stated worst case`);
      const gitLimit = 3000;
      const slowProver = variant('slow-prover.mjs', /^export const GIT_NETWORK_TIMEOUT_MS = 30_000$/m, `export const GIT_NETWORK_TIMEOUT_MS = ${gitLimit}`);
      const fixture = start('slow', { FIXTURE_NAP_MS: String(gitLimit + 500) });
      const began = performance.now();
      const res = recover(slowProver, fixture);
      assert.equal(res.status, 0, res.stderr);
      assert.ok(performance.now() - began > gitLimit, 'the recovery must outlast one Git limit');
      assert.equal(JSON.parse(res.stdout).recovered_findings.length, 2);
      assertAllEnded(fixture, ['worker'], 'slow recovery');
    }
    // A worker that succeeds but leaves a child holding its output pipes.
    {
      const fixture = start('background');
      const res = recover(prover, fixture);
      assertAllEnded(fixture, ['worker', 'child', 'grandchild'], 'background child');
      assert.equal(res.status, 0, res.stderr);
      assert.equal(JSON.parse(res.stdout).recovered_findings.length, 2);
    }
    // An ended process that nobody collects is not a process that could not be ended.
    {
      const fixture = start('uncollected');
      const res = recover(prover, fixture);
      // The parent left the group on purpose, so the launcher does not reach it.
      assert.deepEqual(running(fixture), ['holder']);
      process.kill(Number(readFileSync(join(fixture.pids, 'holder'), 'utf8')), 'SIGKILL');
      assert.equal(res.status, 0, res.stderr);
      assert.equal(JSON.parse(res.stdout).recovered_findings.length, 2);
      assert.deepEqual(leftovers(fixture), []);
    }
    // A signal to the launcher alone reaches the group, and the launcher ends by that signal.
    // The engine is running by then, so the worker's snapshot exists and has to go too.
    const interruptLauncher = async (fixture, signal, ready, nodeArgs = []) => {
      const launcher = spawn(process.execPath, [...nodeArgs, ...launcherArgs(prover, fixture)], { cwd: ok.sRepo, env: fixture.env, stdio: 'ignore' });
      const exited = new Promise((done) => launcher.once('exit', (code, by) => done({ code, by })));
      const deadline = performance.now() + 60_000;
      while (!ready() && launcher.exitCode === null && performance.now() < deadline) await new Promise((done) => setTimeout(done, 20));
      launcher.kill(signal);
      // Far above the 5 s grace period and far below the bound, for a loaded host.
      let late;
      const outcome = await Promise.race([exited, new Promise((done) => { late = setTimeout(done, 30_000, 'still running 30 s after the signal'); })]);
      clearTimeout(late);
      if (typeof outcome === 'string') launcher.kill('SIGKILL');
      return outcome;
    };
    const interruptRecovery = async (mode, names, signal) => {
      const fixture = start(mode);
      const outcome = await interruptLauncher(fixture, signal, () => recorded(fixture, names));
      const left = running(fixture);
      if (typeof outcome === 'string') for (const name of left) process.kill(Number(readFileSync(join(fixture.pids, name), 'utf8')), 'SIGKILL');
      assert.deepEqual(outcome, { code: null, by: signal });
      assertAllEnded(fixture, names, signal);
      return fixture;
    };
    // The second recovery shows that the worker receives that same signal, not only the kill that follows.
    for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP', 'SIGQUIT']) {
      await interruptRecovery('engine-waits', ['worker', 'engine', 'child', 'grandchild'], signal);
      const received = join((await interruptRecovery('takes-signal', ['worker', 'ready'], signal)).pids, '../signal');
      assert.equal(existsSync(received) ? readFileSync(received, 'utf8') : 'none', signal, 'the signal the worker received');
    }
    // A worker that ignores the signals is ended after the grace period, not at the bound.
    {
      await interruptRecovery('ignores-signals', ['worker', 'ready'], 'SIGTERM');
    }
    // Once the group is gone its id may belong to another one, so a signal during the wait for late output is not sent to it.
    {
      const fixture = start('holds-output');
      const log = join(fixture.pids, '../group-signals'), kills = join(tmp, 'record-group-signals.mjs');
      writeFileSync(log, '');
      // Only the worker's group counts; every Git call of the launcher leads one of its own.
      writeFileSync(kills, `import { appendFileSync, readFileSync } from 'node:fs';
        const real = process.kill;
        const isWorker = (pid) => { try { return Number(readFileSync(${JSON.stringify(join(fixture.pids, 'worker'))}, 'utf8')) === -pid; } catch { return false; } };
        process.kill = (pid, name) => {
          let answer = 'sent';
          try { return real.call(process, pid, name); }
          catch (error) { answer = error.code; throw error; }
          finally { if (isWorker(pid)) appendFileSync(${JSON.stringify(log)}, name + ' ' + answer + '\\n'); }
        };`);
      const outcome = await interruptLauncher(fixture, 'SIGTERM', () => readFileSync(log, 'utf8').includes('ESRCH'), ['--import', kills]);
      // The holder left the group on purpose, so the launcher does not reach it.
      const holders = running(fixture);
      for (const name of holders) process.kill(Number(readFileSync(join(fixture.pids, name), 'utf8')), 'SIGKILL');
      assert.deepEqual(holders.sort(), ['child', 'grandchild']);
      assert.deepEqual(outcome, { code: null, by: 'SIGTERM' });
      const signals = readFileSync(log, 'utf8').trim().split('\n');
      assert.equal(signals.findIndex((line) => line.endsWith('ESRCH')), signals.length - 1, `no signal after the group is gone: ${signals.join(', ')}`);
      assert.deepEqual(leftovers(fixture), []);
    }
    // One output limit covers both streams, and the launcher prints its own reason, not the worker's text.
    for (const mib of ['17,0', '9,9']) {
      const fixture = start('flood', { FIXTURE_FLOOD_MIB: mib });
      const res = recover(prover, fixture);
      assertAllEnded(fixture, ['worker'], `output limit ${mib}`);
      assert.equal(res.status, 2);
      assert.equal(res.stdout, '');
      assert.equal(res.stderr.slice(0, 200), 'prove-retained-origin: recovery worker output exceeded 16777216 bytes\n');
    }
    // A worker that cannot start reports why, also when no file descriptor is left for its pipes.
    {
      const unstarted = start('never-ends');
      const missing = recover(prover, unstarted, ['--import', 'data:text/javascript,process.execPath="/nonexistent/node"']);
      assertAllEnded(unstarted, [], 'unstartable worker');
      assert.equal(missing.status, 2);
      assert.match(missing.stderr, /^prove-retained-origin: .*\/nonexistent\/node ENOENT\n$/);
      const exhaust = join(tmp, 'exhaust-descriptors.mjs');
      writeFileSync(exhaust, `import cp from 'node:child_process';
        import { closeSync, openSync } from 'node:fs';
        import { syncBuiltinESMExports } from 'node:module';
        const real = cp.spawn;
        cp.spawn = (...args) => {
          if (args[0] !== process.execPath) return real(...args);
          const held = [];
          try { for (;;) held.push(openSync('/dev/null')); } catch {}
          try { return real(...args); } finally { held.forEach((fd) => closeSync(fd)); }
        };
        syncBuiltinESMExports();`);
      const exhausted = start('never-ends');
      const full = spawnSync('bash', ['-c', 'ulimit -n 256; exec "$@"', 'bash', process.execPath, '--import', exhaust, ...launcherArgs(prover, exhausted)],
        { cwd: ok.sRepo, env: exhausted.env, encoding: 'utf8', timeout: 90_000 });
      assertAllEnded(exhausted, [], 'no descriptor left');
      assert.equal(full.status, 2);
      assert.match(full.stderr, /^prove-retained-origin: spawn .* EMFILE\n$/);
    }
    console.log('PASS: engine deadline, launcher bound, background child, SIGTERM/SIGINT/SIGHUP/SIGQUIT, output limit, and start failure leave no recovery process or directory; a slow recovery and one with an uncollected process complete');

    // A Git call of the launcher that reaches its limit takes its transport process with it (harmon-devkit#2581).
    // The ssh stand-in serves the first FIXTURE_SSH_SERVED connections and then hangs, together with a child of its own.
    {
      const standIn = join(tmp, 'ssh-stand-in.sh');
      writeFileSync(standIn, `#!/usr/bin/env bash
if [ "$FIXTURE_RECOVERY" = asks-terminal ]; then
  if (: </dev/tty) 2>/dev/null; then echo "a terminal is available" >&2; else echo "Host key verification failed." >&2; fi
  exit 255
fi
echo connection >>"$FIXTURE_PIDS/../connections"
if [ "$(wc -l <"$FIXTURE_PIDS/../connections")" -eq "\${FIXTURE_SSH_REFUSED:-0}" ]; then echo "refused" >&2; exit 255; fi
if [ "$(wc -l <"$FIXTURE_PIDS/../connections")" -le "$FIXTURE_SSH_SERVED" ]; then eval "exec \${!#}"; fi
if [ "$FIXTURE_RECOVERY" = ignores-signals ]; then trap "" TERM INT; fi
sleep 120 &
echo $! >"$FIXTURE_PIDS/h.tmp"; mv "$FIXTURE_PIDS/h.tmp" "$FIXTURE_PIDS/helper"
echo $$ >"$FIXTURE_PIDS/t.tmp"; mv "$FIXTURE_PIDS/t.tmp" "$FIXTURE_PIDS/transport"
wait
`, { mode: 0o755 });
      for (const name of ['uploadpack.allowFilter', 'uploadpack.allowAnySHA1InWant']) sh('git', ['config', name, 'true'], toolBare);
      const cloneFor = (name, url, ...options) => {
        const path = join(tmp, name);
        sh('git', ['clone', '-q', '--no-checkout', ...options, `file://${toolBare}`, path], tmp);
        sh('git', ['remote', 'set-url', 'origin', url], path);
        return path;
      };
      const overSsh = cloneFor('tools-over-ssh', `ssh://example.invalid${toolBare}`);
      const blobless = cloneFor('tools-blobless', `ssh://example.invalid${toolBare}`, '--filter=blob:none');
      const treeless = cloneFor('tools-treeless', `ssh://example.invalid${toolBare}`, '--filter=tree:0');
      const ssh = (served) => ({ GIT_SSH_COMMAND: JSON.stringify(standIn), GIT_SSH_VARIANT: 'ssh', FIXTURE_SSH_SERVED: String(served) });
      const names = ['helper', 'transport'];
      const limited = variant('limited-git-prover.mjs', /^export const GIT_NETWORK_TIMEOUT_MS = 30_000$/m, 'export const GIT_NETWORK_TIMEOUT_MS = Number(process.env.FIXTURE_LIMIT_MS)');
      for (const [label, call, served, tool, mode = 'hangs'] of [
        ['default branch', 'ls-remote', 0, ['--tool-repo', overSsh]],
        ['a transport that ignores signals', 'ls-remote', 0, ['--tool-repo', overSsh], 'ignores-signals'],
        ['fetch', 'fetch', 1, ['--tool-repo', overSsh]],
        ['release tag', 'ls-remote', 2, ['--tool-repo', overSsh, '--verifier-ref', 'v0.90.0']],
        ['object read in a blobless clone', 'cat-file', 2, ['--tool-repo', blobless]],
        ['listing in a clone without trees', 'ls-tree', 2, ['--tool-repo', treeless]],
      ]) {
        const { fixture, res, limit } = recoverPastLimit(limited, mode, names, ssh(served), tool);
        assertAllEnded(fixture, names, label);
        assert.equal(res.status, 2, res.stderr);
        assert.equal(res.stdout, '');
        assert.equal(res.stderr, `prove-retained-origin: git ${call} timed out after ${limit}ms\n`, label);
      }
      // A missing tree that the recovery does not need, here of an unused closure prefix, does not stop it.
      {
        const incomplete = cloneFor('tools-incomplete', toolBare);
        sh('git', ['remote', 'set-url', 'origin', incomplete], incomplete);
        const tree = execFileSync('git', ['mktree', '--missing'], { cwd: incomplete, env, encoding: 'utf8',
          input: `${sh('git', ['ls-tree', 'main'], incomplete)}\n040000 tree ${'1'.repeat(40)}\t.agents\n` }).trim();
        sh('git', ['update-ref', 'refs/heads/main', sh('git', ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit-tree', '-p', 'main', '-m', 'incomplete', tree], incomplete)], incomplete);
        const passes = (extra, label) => {
          const fixture = start('hangs', { FIXTURE_LIMIT_MS: '10000', ...extra }, ['--tool-repo', incomplete]);
          const res = recover(limited, fixture);
          assertAllEnded(fixture, [], label);
          assert.equal(res.status, 0, res.stderr);
          assert.equal(JSON.parse(res.stdout).recovered_findings.length, 2);
        };
        passes({}, 'missing tree');
        // The same in a partial clone, where reading that tree would start a download that hangs.
        for (const [name, value] of [['core.repositoryFormatVersion', '1'], ['extensions.partialClone', 'origin'], ['remote.origin.promisor', 'true'], ['remote.origin.url', `ssh://example.invalid${incomplete}`]]) sh('git', ['config', name, value], incomplete);
        passes(ssh(2), 'missing tree that could be downloaded');
      }
      // A listing whose download fails at once ends the recovery; no later call takes over and hangs.
      {
        const fixture = start('hangs', { FIXTURE_LIMIT_MS: '10000', FIXTURE_SSH_REFUSED: '3', ...ssh(2) }, ['--tool-repo', treeless]);
        const res = recover(limited, fixture);
        assertAllEnded(fixture, [], 'refused download of a tree');
        assert.equal(res.status, 2);
        assert.match(res.stderr, /^prove-retained-origin: git ls-tree failed \(exit \d+\): refused\n/);
      }
      // Git's own HTTP helper, connected to a server that never answers.
      {
        const { createServer } = await import('node:net');
        let connections = 0;
        const server = createServer((socket) => { connections += 1; socket.on('error', () => {}); });
        await new Promise((done) => server.listen(0, '127.0.0.1', done));
        const url = `http://127.0.0.1:${server.address().port}/tools.git`;
        const overHttp = cloneFor('tools-over-http', url);
        const helpers = () => spawnSync('ps', ['-A', '-o', 'pid=', '-o', 'args='], { encoding: 'utf8' }).stdout.split('\n').filter((line) => line.includes(url)).map((line) => parseInt(line, 10));
        for (const limit of [1500, 6000, 24_000]) {
          const fixture = start('hangs', { FIXTURE_LIMIT_MS: String(limit), no_proxy: '127.0.0.1' }, ['--tool-repo', overHttp]);
          const res = recover(limited, fixture);
          const left = helpers();
          for (const pid of left) { try { process.kill(pid, 'SIGKILL'); } catch {} }
          assert.deepEqual(left, [], 'no HTTP helper is left running');
          assert.equal(res.stderr, `prove-retained-origin: git ls-remote timed out after ${limit}ms\n`);
          // The launcher blocked this process, so its connection is reported only now.
          await new Promise((done) => setTimeout(done, 50));
          if (connections > 0) break;
        }
        assert.ok(connections > 0, 'the HTTP helper had connected');
        server.close();
      }
      // A signal to the launcher ends the transport and removes the directory, and the launcher ends by that signal.
      for (const [label, served, tool] of [
        ['ls-remote', 0, ['--tool-repo', overSsh]],
        ['fetch', 1, ['--tool-repo', overSsh]],
        ['object read', 2, ['--tool-repo', blobless]],
        ['listing', 2, ['--tool-repo', treeless]],
      ]) for (const signal of ['SIGINT', 'SIGTERM']) {
        const fixture = start('hangs', ssh(served), tool);
        const outcome = await interruptLauncher(fixture, signal, () => recorded(fixture, names));
        assertAllEnded(fixture, names, `${signal} during ${label}`);
        assert.deepEqual(outcome, { code: null, by: signal }, `${signal} during ${label}`);
      }
      // So does one that arrives while no Git call is running: between two object reads, and during the cleanup.
      const signalDuring = join(tmp, 'signal-during.mjs');
      writeFileSync(signalDuring, `import fs from 'node:fs';
        import { syncBuiltinESMExports } from 'node:module';
        const name = process.env.FIXTURE_SIGNAL_DURING, real = fs[name];
        fs[name] = (...args) => {
          if (!process.env.FIXTURE_NO_SIGNAL) process.kill(process.pid, 'SIGTERM');
          if (process.env.FIXTURE_REMOVAL_FAILS) throw new Error('EIO: the fixture refuses the removal');
          return real(...args);
        };
        syncBuiltinESMExports();`);
      for (const during of ['writeFileSync', 'rmSync']) {
        const fixture = start('none', { FIXTURE_SIGNAL_DURING: during }, ['--tool-repo', toolRepo]);
        const res = recover(prover, fixture, ['--import', signalDuring]);
        assertAllEnded(fixture, [], `signal during ${during}`);
        assert.equal(res.signal, 'SIGTERM', `signal during ${during}: ${res.stderr}`);
      }
      // A directory that cannot be removed hides neither the signal nor the first error.
      for (const [label, extra, tag, signal, stderr] of [
        ['a signal', {}, 'v0.90.0', 'SIGTERM', ''],
        ['an earlier error', { FIXTURE_NO_SIGNAL: '1' }, 'v0.85.0-fail', null, 'prove-retained-origin: trusted verifier failed for review round 3 (exit 2); EIO: the fixture refuses the removal\n'],
        ['no earlier error', { FIXTURE_NO_SIGNAL: '1' }, 'v0.90.0', null, 'prove-retained-origin: EIO: the fixture refuses the removal\n'],
      ]) {
        const fixture = start('none', { FIXTURE_SIGNAL_DURING: 'rmSync', FIXTURE_REMOVAL_FAILS: '1', ...extra }, ['--tool-repo', toolRepo, '--verifier-ref', tag]);
        const res = recover(prover, fixture, ['--import', signalDuring]);
        assert.deepEqual([res.signal, res.status, res.stderr], [signal, signal ? null : 2, stderr], `failed removal after ${label}`);
      }
      // Git has no terminal, so ssh cannot ask; its reason is kept and the way out is named.
      {
        const fixture = start('asks-terminal', ssh(0), ['--tool-repo', overSsh]);
        const res = recover(prover, fixture);
        assert.equal(res.status, 2);
        assert.match(res.stderr, /^prove-retained-origin: git ls-remote failed \(exit 128\): Host key verification failed\.\n/);
        assert.match(res.stderr, /; if ssh had to ask for a passphrase or about a new host key: recovery has no terminal for that; use an ssh agent, add the host to known_hosts, or log in over HTTPS\n$/);
      }
      console.log('PASS: at the limit and on SIGINT/SIGTERM no transport process or directory of a launcher Git call is left; ssh without a terminal names the way out');

      // Both ways to call Git give the same result for the same call.
      const stubBin = join(tmp, 'stub-git-bin'), emptyBin = join(tmp, 'empty-bin'), left = start('none');
      mkdirSync(stubBin); mkdirSync(emptyBin);
      // The first three arguments are the shared --no-replace-objects -C DIR.
      writeFileSync(join(stubBin, 'git'), `#!/usr/bin/env bash
case "$4" in
  flood) printf '%s' "$5" >&2; head -c "$6" /dev/zero; if [ "$7" = stays ]; then exec sleep 5; fi ;;
  waits) echo "progress" >&2; exec sleep 5 ;;
  killed) echo "partial"; kill -9 $$ ;;
  killed-with-helper) sleep 120 >/dev/null 2>&1 & echo $! >"$5"; kill -9 $$ ;;
  output-held) ${JSON.stringify(process.execPath)} -e 'const held = require("node:child_process").spawn("sleep", ["120"], { detached: true, stdio: "inherit" }); require("node:fs").writeFileSync(process.argv[1], String(held.pid)); held.unref()' "$5" ;;
  leaves-helper) sleep 120 >/dev/null 2>&1 & echo $! >${JSON.stringify(join(left.pids, 'helper'))}; echo done ;;
esac
`, { mode: 0o755 });
      const binary = join(toolRepo, '../binary-blob');
      writeFileSync(binary, Buffer.from([0xef, 0xbb, 0xbf, 0, 0xff, 0xfe, 10, 13, 10]));
      const oid = tg('hash-object', '-w', binary);
      const compare = `import assert from 'node:assert/strict';
        const [, prover, repo, oid, head, first, stubBin, emptyBin, pidFile] = process.argv.slice(1);
        const { gitRaw, gitInGroup } = await import(prover);
        const outcome = async (call) => {
          try { const { status, stdout, stderr } = await call(); return { status, stdout, stderr }; }
          catch (error) { return { message: error.message }; }
        };
        const realPath = process.env.PATH, limit = 16 * 1024 * 1024, absent = '0'.repeat(39) + '1';
        for (const [label, expected, path, args, options] of [
          ['text', { status: 0 }, realPath, ['rev-parse', 'HEAD']],
          ['bytes', { status: 0 }, realPath, ['cat-file', 'blob', oid], { encoding: 'buffer' }],
          ['bytes as text', { status: 0 }, realPath, ['cat-file', 'blob', oid]],
          ['allowed exit', { status: 128 }, realPath, ['cat-file', '-t', absent], { allow: [0, 128] }],
          ['refused exit', /^git cat-file failed \\(exit 128\\): fatal: /, realPath, ['-c', 'core.quotePath=false', 'cat-file', '-t', absent]],
          ['allowed exit without text', { status: 1 }, realPath, ['merge-base', '--is-ancestor', head, first], { allow: [0, 1] }],
          ['refused exit without text', /^git merge-base failed \\(exit 1\\)$/, realPath, ['merge-base', '--is-ancestor', head, first]],
          ['output at the limit', { status: 0 }, stubBin, ['flood', '', limit]],
          ['both streams at the limit', { status: 0 }, stubBin, ['flood', 'abc', limit - 3]],
          ['output over the limit', /^git flood failed \\(exit unknown\\): spawnSync git ENOBUFS$/, stubBin, ['flood', '', limit + 1, 'stays']],
          ['both streams over the limit', /^git flood failed \\(exit unknown\\): abc$/, stubBin, ['flood', 'abc', limit - 2, 'stays']],
          ['time limit', /^git waits timed out after 300ms$/, stubBin, ['waits'], { timeout: 300 }],
          ['ended by a signal', /^git killed failed \\(exit unknown\\)$/, stubBin, ['killed']],
          ['no Git', /^git status failed \\(exit unknown\\): spawnSync git ENOENT$/, emptyBin, ['status']],
        ]) {
          process.env.PATH = path;
          const [one, other] = [await outcome(() => gitRaw(repo, args.map(String), options)), await outcome(() => gitInGroup(repo, args.map(String), options))];
          if (expected instanceof RegExp) assert.match(one.message ?? '', expected, label);
          else assert.equal(one.status, expected.status, label + ': ' + one.message);
          assert.deepEqual(other, one, label);
        }
        process.env.PATH = stubBin + ':' + realPath;
        assert.equal((await gitInGroup(repo, ['leaves-helper'])).stdout, 'done\\n');
        const { readFileSync } = await import('node:fs');
        const { spawnSync } = await import('node:child_process');
        const state = () => spawnSync('ps', ['-o', 'stat=', '-p', readFileSync(pidFile, 'utf8').trim()], { encoding: 'utf8' }).stdout.trim();
        const endHelper = () => { try { process.kill(Number(readFileSync(pidFile, 'utf8')), 'SIGKILL'); } catch {} };
        // Git that something else killed did not finish, so its helper is ended.
        await assert.rejects(gitInGroup(repo, ['killed-with-helper', pidFile]), /^Error: git killed-with-helper failed \\(exit unknown\\)$/);
        const afterKill = state();
        endHelper();
        assert.match(afterKill, /^(Z.*)?$/, 'the helper of a killed Git is ended');
        // Git has ended and its group is gone, but another session holds its output:
        // the id is not signalled any more, and the limit is not followed by a grace period.
        const kill = process.kill, sent = [];
        process.kill = (pid, name) => {
          let answer = 'sent';
          try { return kill.call(process, pid, name); }
          catch (error) { answer = error.code; throw error; }
          finally { if (pid < 0) sent.push(name + ' ' + answer); }
        };
        for (const timeout of [1500, 6000, 24_000]) {
          sent.length = 0;
          const began = performance.now();
          await assert.rejects(gitInGroup(repo, ['output-held', pidFile], { timeout }), { message: 'git output-held timed out after ' + timeout + 'ms' });
          const extra = performance.now() - began - timeout;
          endHelper();
          if (sent[0] !== '0 ESRCH' && timeout < 24_000 && sent[0]?.startsWith('SIGTERM sent')) continue; // Git had not ended yet.
          assert.deepEqual(sent, ['0 ESRCH'], 'a free id is not signalled');
          assert.ok(extra < 4000, 'waited ' + extra + ' ms after the limit');
          break;
        }`;
      const compared = spawnSync(process.execPath, ['--input-type=module', '-e', compare, 'compare', prover, toolRepo, oid, toolV2Commit, toolV1Commit, `${stubBin}:/usr/bin:/bin`, emptyBin, join(tmp, 'stub-helper-pid')], { cwd: tmp, env, encoding: 'utf8', timeout: 90_000 });
      const stayed = running(left);
      for (const name of stayed) process.kill(Number(readFileSync(join(left.pids, name), 'utf8')), 'SIGKILL');
      assert.equal(compared.status, 0, compared.stderr);
      // A helper that a finished call left behind on purpose is not the launcher's to end.
      assert.deepEqual(stayed, ['helper']);
      console.log('PASS: gitRaw and gitInGroup agree on bytes, text, exits, the output limit and error texts; a call that finished in time leaves its helper alone');
    }

    // Ordinary publication starts no process at all. The hook records every start; the recovery is the positive control.
    const hook = join(tmp, 'record-process-starts.mjs'), starts = join(tmp, 'process-starts');
    writeFileSync(hook, `import cp from 'node:child_process';
      import { appendFileSync } from 'node:fs';
      import { syncBuiltinESMExports } from 'node:module';
      for (const name of ['spawn', 'spawnSync', 'execFile', 'execFileSync', 'exec', 'execSync', 'fork']) {
        const real = cp[name];
        cp[name] = (...args) => { appendFileSync(process.env.PROCESS_STARTS, name + ' ' + args[0] + '\\n'); return real(...args); };
      }
      syncBuiltinESMExports();`);
    const countStarts = (args) => {
      writeFileSync(starts, '');
      const res = spawnSync(process.execPath, ['--import', hook, ...args], { cwd: ok.sRepo, env: { ...env, PROCESS_STARTS: starts }, encoding: 'utf8' });
      assert.equal(res.status, 0, res.stderr);
      return readFileSync(starts, 'utf8').split('\n').filter(Boolean);
    };
    const roundOne = `review-r1-${ok.sFinder}.json`;
    const ordinary = `const { readFileSync } = await import('node:fs');
      const { validatePublicationProvenance } = await import(${JSON.stringify(prover)});
      const [runDir, laneRoot, head, name] = process.argv.slice(1);
      const pass = JSON.parse(readFileSync(runDir + '/passes/' + name, 'utf8'));
      await validatePublicationProvenance({ runDir, runPath: runDir + '/run.json', laneRoot, stage: 'review', round: 1, head,
        receiptedPasses: [name], adjudication: {}, projection: { passes: [pass] } });`;
    assert.deepEqual(countStarts(['--input-type=module', '-e', ordinary, ok.sDir, ok.sRepo, ok.h1, roundOne]), [], 'ordinary publication starts no process');
    const recoveryStarts = countStarts([prover, '--repo-root', ok.sRepo, '--tool-repo', toolRepo, '--run', join(ok.sDir, 'run.json'),
      '--stage', 'review', '--round', '3', '--head', ok.h3]);
    assert.equal(recoveryStarts.filter((line) => line === `spawn ${process.execPath}`).length, 1, 'a recovery starts exactly one worker');
    console.log('PASS: ordinary publication starts no process');
  }
  {
    const runFilePath = join(ok.sDir, 'run.json');
    const origRunBytes = readFileSync(runFilePath);
    const badRunDoc = read(runFilePath);
    badRunDoc.UNIQUE_RUN_VALIDATOR_LEAK_TOKEN = 'secret-run-field';
    put(runFilePath, badRunDoc);
    const failRunValRes = runProver(ok);
    writeFileSync(runFilePath, origRunBytes);
    assert.equal(failRunValRes.status, 2);
    assert.match(failRunValRes.stderr, /retained run record does not validate for review round 3/);
    assert.doesNotMatch(failRunValRes.stderr, /UNIQUE_RUN_VALIDATOR_LEAK_TOKEN|secret-run-field|additionalProperties/);
    assert.doesNotMatch(failRunValRes.stdout, /UNIQUE_RUN_VALIDATOR_LEAK_TOKEN|secret-run-field|additionalProperties/);
  }
  {
    const planFilePath = join(ok.sRepo, '.git/dev-flow-v2/slates', ok.sSlate, 'plan.json');
    const origPlanBytes = readFileSync(planFilePath);
    const badPlanDoc = read(planFilePath);
    badPlanDoc.UNIQUE_PLAN_VALIDATOR_LEAK_TOKEN = 'secret-plan-field';
    put(planFilePath, badPlanDoc);
    const failPlanValRes = runProver(ok);
    writeFileSync(planFilePath, origPlanBytes);
    assert.equal(failPlanValRes.status, 2);
    assert.match(failPlanValRes.stderr, /lane binding for retained run could not be established for review round 3/);
    assert.doesNotMatch(failPlanValRes.stderr, /UNIQUE_PLAN_VALIDATOR_LEAK_TOKEN|secret-plan-field|additionalProperties/);
    assert.doesNotMatch(failPlanValRes.stdout, /UNIQUE_PLAN_VALIDATOR_LEAK_TOKEN|secret-plan-field|additionalProperties/);
  }

  // Invariant 12: review/SKILL.md requires running recovery and publication from a default-branch checkout
  // and keeps PR #2552's abandonment step intact.
  const reviewSkillText = readFileSync(join(source, 'ai/skills/universal/review/SKILL.md'), 'utf8');
  assert.match(reviewSkillText, /Run recovery\s+and its publication from a default-branch checkout, never from the lane's own\s+checkout/);
  assert.match(reviewSkillText, /4\. \*\*Abandoning a run that cannot be published\.\*\*/);
  console.log('PASS (Invariants 1, 2, 9, 10, 11, 12): thin launcher + closure-only worker enforces trust model, no-ref fetch, structural working-tree refusal, no --default-commit, no verifier error leaks, and SKILL.md default-branch guidance');

  // 2. Tamper & Invariants 3, 5, 6, 8 refusal controls.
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
  // Invariant 5: existing unusable verification.<stage>.json refuses EVEN WHEN verdict.json is usable.
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.diagnostics = [{ level: 'reject', reason: 'corrupt verification' }]; put(p, v); }, /governing verification\.review\.json is unusable/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.stage = 'challenge'; put(p, v); }, /governing verification\.review\.json is unusable/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.verified_findings[v.verified_findings.length - 1].provenance_status = 'verified'; put(p, v); }, /disagree/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.rounds.find((x) => x.round === 3).passes[0].envelope.payload.findings[0].line = 1267; put(p, v); }, /envelope conflicts with receipted pass/);
  // Invariant 6: earlier round adjudication compared regardless of has_adjudication flag.
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); v.rounds.find((x) => x.round === 1).adjudication.adjudications[0].disposition = 'defer'; put(p, v); }, /adjudication review-r1 conflicts/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); const vr1 = v.rounds.find((x) => x.round === 1); vr1.has_adjudication = false; delete vr1.adjudication; put(p, v); }, /adjudication review-r1 conflicts/);
  mutateAndRefuse(join(ok.sDir, 'verification.review.json'), (p) => { const v = read(p); const vr1 = v.rounds.find((x) => x.round === 1); delete vr1.has_adjudication; delete vr1.adjudication; put(p, v); }, /adjudication review-r1 conflicts/);
  // Invariant 5: missing verification.<stage>.json refuses even when verdict.json is final.
  {
    const verFile = join(ok.sDir, 'verification.review.json');
    const savedVer = readFileSync(verFile);
    rmSync(verFile);
    const missingVer = runProver(ok);
    writeFileSync(verFile, savedVer);
    assert.equal(missingVer.status, 2);
    assert.match(missingVer.stderr, /requires a usable verification\.review\.json/);
  }
  // Invariant 8: unsafe ../ pass receipt name in run.json is refused before reading or snapshotting.
  mutateAndRefuse(join(ok.sDir, 'run.json'), (p) => {
    const r = read(p);
    r.receipts.push({ kind: 'pass', file: '../escaped-receipt' });
    put(p, r);
  }, /unsafe pass receipt name/);
  // Invariant 3: exported RESULT_SCHEMAS_DIR is stripped; GIT_TERMINAL_PROMPT=0 & GIT_NO_REPLACE_OBJECTS=1 set on every child.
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
    assert.equal(recWithPermissive.status, 2, 'recovery must ignore exported RESULT_SCHEMAS_DIR');
    assert.match(recWithPermissive.stderr, /failed envelope validation/);

    const envCheckBin = join(tmp, 'env-check-git-bin');
    mkdirSync(envCheckBin);
    writeFileSync(join(envCheckBin, 'git'), `#!/usr/bin/env bash
set -euo pipefail
[ "\${GIT_TERMINAL_PROMPT:-}" = "0" ] || { echo "missing GIT_TERMINAL_PROMPT=0" >&2; exit 91; }
[ "\${GIT_NO_REPLACE_OBJECTS:-}" = "1" ] || { echo "missing GIT_NO_REPLACE_OBJECTS=1" >&2; exit 92; }
[ -z "\${RESULT_SCHEMAS_DIR:-}" ] || { echo "leaked RESULT_SCHEMAS_DIR" >&2; exit 93; }
case " $* " in
  *" fetch "*)
    case " $* " in
      *" --no-recurse-submodules "*) ;;
      *) echo "missing --no-recurse-submodules on recovery fetch" >&2; exit 94 ;;
    esac
    ;;
esac
exec '${realGit}' "$@"
`);
    chmodSync(join(envCheckBin, 'git'), 0o755);
    const envCheckRes = spawnSync(process.execPath, [
      prover, '--repo-root', ok.sRepo, '--tool-repo', toolRepo, '--run', join(ok.sDir, 'run.json'),
      '--stage', 'review', '--round', '3', '--head', ok.h3,
    ], { cwd: ok.sRepo, env: { ...env, PATH: `${envCheckBin}:${env.PATH}`, RESULT_SCHEMAS_DIR: permissiveSchemas, GIT_TERMINAL_PROMPT: '1' }, encoding: 'utf8' });
    assert.equal(envCheckRes.status, 0, envCheckRes.stderr);
  }
  writeFileSync(join(ok.sRepo, '.git/info/grafts'), `${ok.h3} ${ok.h1}\n`);
  const gr = runProver(ok); rmSync(join(ok.sRepo, '.git/info/grafts'), { force: true });
  assert.equal(gr.status, 2); assert.match(gr.stderr, /grafted history/);
  console.log('PASS (Invariants 3, 5, 6, 8): refuses unusable verification even with usable verdict, missing/conflicting earlier adjudications, unsafe receipt names, RESULT_SCHEMAS_DIR bypass, and grafts');

  // 2b. AC 7: Fixture modelled on run-2502-gate-run-budget challenge round 3:
  //     challenge round 2 finding on ai/schemas/plan.schema.json adjudicated `fix`,
  //     challenge round 3 finding on ai/skills/universal/dev-flow-support/assets/run-record.mjs
  //     asserting `repeat-of` naming that fixed finding -> corrected to `new` with the reason (#2520),
  //     so the round is not stuck and recovery has nothing to do.
  {
    const r2502Repo = join(tmp, 'run-2502-model-repo');
    mkdirSync(r2502Repo);
    const rg = (...a) => sh('git', a, r2502Repo);
    rg('init', '-q', '-b', 'main');
    rg('config', 'user.name', 'Test'); rg('config', 'user.email', 'test@example.invalid'); rg('config', 'commit.gpgsign', 'false');
    put(join(r2502Repo, 'agent-registry.json'), registry);
    writeFileSync(join(r2502Repo, '.devflow.toml'), sourcePolicy);
    mkdirSync(join(r2502Repo, 'ai/schemas'), { recursive: true });
    mkdirSync(join(r2502Repo, 'ai/skills/universal/dev-flow-support/assets'), { recursive: true });
    writeFileSync(join(r2502Repo, 'ai/schemas/plan.schema.json'), '{"type":"object"}\n');
    writeFileSync(join(r2502Repo, 'ai/skills/universal/dev-flow-support/assets/run-record.mjs'), 'export const x = 1;\n');
    rg('add', '.'); rg('commit', '-qm', 'base 2502');
    const base2502 = rg('rev-parse', 'HEAD');
    rg('remote', 'add', 'origin', 'https://github.com/example/repo');
    rg('update-ref', 'refs/remotes/origin/main', base2502);
    rg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
    rg('switch', '-qc', 'feat-2502-model');

    writeFileSync(join(r2502Repo, 'ai/schemas/plan.schema.json'), '{"type":"object","properties":{"a":{"type":"string"}}}\n');
    writeFileSync(join(r2502Repo, 'ai/skills/universal/dev-flow-support/assets/run-record.mjs'), 'export const x = 1;\nexport const y = 2;\n');
    rg('add', '.'); rg('commit', '-qm', 'feat: 2502 H1');
    const h1 = rg('rev-parse', 'HEAD');

    const pRes = run(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', join(r2502Repo, '.devflow.toml'), '--registry', join(r2502Repo, 'agent-registry.json'), '--json', '--rigor', 'thorough']);
    assert.ok([0, 3].includes(pRes.status), pRes.stderr);
    const pFile = join(tmp, 'pol-2502.json'); writeFileSync(pFile, pRes.stdout);
    const cFinder = JSON.parse(pRes.stdout).stages.challenge.finders[0];
    const runId2502 = 'run-2502-model', slate2502 = `solo-${runId2502}`;
    const tok2502 = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', slate2502, '--session', 'fixture', '--issues', '2502'], r2502Repo);
    const id2502 = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', tok2502, '--session', 'fixture', '--run-id', runId2502, '--issue', '2502', '--title', '2502 model', '--url', 'https://github.com/example/repo/issues/2502', '--branch', 'feat-2502-model', '--base', base2502, '--policy', pFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], r2502Repo));
    const dir2502 = id2502.record_directory;
    const w2502 = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', tok2502, '--slate', slate2502, '--session', 'fixture', '--run-id', runId2502, ...a], r2502Repo);
    w2502('transition', '--stage', 'claim');
    for (const st of ['implement', 'verify', 'challenge']) w2502('transition', '--stage', st, '--exit', 'done');

    const rec2502 = (rNum, rHead, findings, disp) => {
      const pf = join(tmp, `m2502-r${rNum}.pass.json`), af = join(tmp, `m2502-r${rNum}.adj.json`);
      put(pf, { schema: 2, role: 'challenger', status: 'completed', head: rHead, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
        producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: runId2502, initiated_by: 'human' },
        payload: { stage: 'challenge', round: rNum, reviewed_head: rHead, finder: cFinder, slot: cFinder, findings,
          counts: { P0: 0, P1: findings.filter((f) => f.priority === 'P1').length, P2: findings.filter((f) => f.priority === 'P2').length, P3: 0 },
          attack_scenarios: [{ id: `as-${rNum}`, description: '2502 scenario', outcome: 'held', finding_id: null }] } });
      put(af, { schema: 2, run_id: runId2502, stage: 'challenge', round: rNum, reviewed_head: rHead,
        adjudications: findings.map((f) => ({ finding_id: f.id, reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition: disp, reason: 'fixture', evidence: 'fixture', override: null })) });
      return spawnSync('bash', [recorder, '--repo-root', r2502Repo, '--slate', slate2502, '--session', 'fixture', '--run-id', runId2502, '--pass', pf, '--head', rHead, '--policy', join(r2502Repo, '.devflow.toml'), '--exit-engine', join(support, 'dev-flow-exit.mjs'), '--adjudication', af], { cwd: r2502Repo, env: { ...env, RUN_RECORD_OWNER_TOKEN: tok2502 }, encoding: 'utf8' });
    };

    // Round 1: fix in run-record.mjs -> H2
    assert.equal(rec2502(1, h1, [{ id: `challenge-r1-${cFinder}-1`, path: 'ai/skills/universal/dev-flow-support/assets/run-record.mjs', line: 2, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'r1' }], 'fix').status, 0);
    writeFileSync(join(r2502Repo, 'ai/skills/universal/dev-flow-support/assets/run-record.mjs'), 'export const x = 1;\nexport const y = 3;\nexport const z = 4;\n');
    rg('add', '.'); rg('commit', '-qm', 'fix: r1');
    const h2 = rg('rev-parse', 'HEAD');

    // Round 2: P2 finding in plan.schema.json adjudicated `fix` -> H3
    const r2f = { id: `challenge-r2-${cFinder}-6`, path: 'ai/schemas/plan.schema.json', line: 1, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'fix', evidence: 'r2 schema fix' };
    assert.equal(rec2502(2, h2, [r2f], 'fix').status, 0);
    writeFileSync(join(r2502Repo, 'ai/schemas/plan.schema.json'), '{"type":"object","properties":{"a":{"type":"string"},"b":{"type":"number"}}}\n');
    rg('add', '.'); rg('commit', '-qm', 'fix: r2 schema');
    const h3 = rg('rev-parse', 'HEAD');

    // Round 3: finding in run-record.mjs asserting repeat-of the fixed r2 schema finding -> the exit engine corrects the claim, recovery finds nothing open.
    const r3f = { id: `challenge-r3-${cFinder}-1`, path: 'ai/skills/universal/dev-flow-support/assets/run-record.mjs', line: 3, class: 'correctness', provenance: 'round:1', fingerprint: `repeat-of:${r2f.id}`, priority: 'P2', recommended_disposition: 'defer', evidence: 'unprovable repeat of fixed r2-6' };
    const rec2502R3 = rec2502(3, h3, [r3f], 'defer');
    assert.ok([0, 20, 25].includes(rec2502R3.status), `r3 exit ${rec2502R3.status}: ${rec2502R3.stdout}${rec2502R3.stderr}`);
    const ver2502 = read(join(dir2502, 'verification.challenge.json'));
    const got2502 = ver2502.verified_findings.find((f) => f.id === r3f.id);
    assert.deepEqual([got2502.fingerprint_status, got2502.verified_fingerprint], ['corrected', 'new']);
    assert.match(ver2502.corrections.find((c) => c.finding_id === r3f.id && c.field === 'fingerprint').evidence, /against round 2's own fix: line 3 at .* was written by round 1's fix/);
    const before2502 = hash(dir2502);
    const res2502 = spawnSync(process.execPath, [
      prover, '--repo-root', r2502Repo, '--tool-repo', toolRepo, '--run', join(dir2502, 'run.json'),
      '--stage', 'challenge', '--round', '3', '--head', h3,
    ], { cwd: r2502Repo, env, encoding: 'utf8' });
    assert.equal(res2502.status, 2);
    assert.match(res2502.stderr, /no unverified findings in challenge-r3/);
    assert.equal(hash(dir2502), before2502, 'refusal must not mutate retained files');
    console.log('PASS (AC 7): fixture modelled on run-2502-gate-run-budget challenge round 3 corrects the unproven repeat of a fixed finding and leaves nothing to recover');
  }

  // 3. All 7 edge cases + Invariant 7:
  // 3a. Edge Case 7: Relative --repo-root, --tool-repo, and --run.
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
  {
    const indet = setup('indet');
    const fi = { id: `review-r3-${indet.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'shifted' };
    assert.equal(indet.rec(3, indet.h3, [fi], 'defer').status, 0);
    put(join(indet.sDir, 'verdict.json'), { stage: 'review', round: 3, reviewed_head: indet.h3, outcome: 'indeterminate', action: 'escalate', reason: 'target round verification failed' });
    const targetIndet = runProver(indet);
    assert.equal(targetIndet.status, 2);
    assert.match(targetIndet.stderr, /unusable/);
    put(join(indet.sDir, 'verdict.json'), { stage: 'review', round: 4, reviewed_head: indet.h3, outcome: 'indeterminate', action: 'escalate', reason: 'simulated verification failure' });
    const before = hash(indet.sDir);
    const ir = runProver(indet);
    assert.equal(ir.status, 0, ir.stderr);
    assert.equal(JSON.parse(ir.stdout).projection.exit, undefined);
    assert.equal(hash(indet.sDir), before);
    console.log('PASS (edge case 2): refuses target-round indeterminate verdict and recovers when verdict.json is indeterminate from a later failed same-stage pass');
  }

  // 3c. Edge Case 1 + Invariant 7: merge-mode catch-up (before & after), merged lane, and truncated-merge refusal.
  {
    const cu = setup('catchup');
    const fc = { id: `review-r3-${cu.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'pre-catchup shifted' };
    assert.equal(cu.rec(3, cu.h3, [fc], 'defer').status, 0);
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
    assert.ok([0, 20, 25].includes(cu.rec(4, h4, [], 'defer').status));
    assert.equal(Object.hasOwn(read(join(cu.sDir, 'heads.json')), cu.sBase), false, 'heads.json must drop old base M0 after catch-up');
    const before = hash(cu.sDir);
    const cur = runProver(cu, null, cu.h3, [], '3', 'review');
    assert.equal(cur.status, 0, cur.stderr);
    assert.equal(JSON.parse(cur.stdout).recovered_findings[0].provenance_status, 'verified');
    assert.equal(hash(cu.sDir), before);

    // Merged lane into default branch (merge-base(origin/HEAD, h3) === h3).
    const ml = setup('merged-lane');
    const fml = { id: `review-r3-${ml.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'merged lane shifted' };
    assert.equal(ml.rec(3, ml.h3, [fml], 'defer').status, 0);
    ml.sg('switch', '-q', 'main');
    ml.sg('merge', '--no-ff', '--no-edit', 'fix-merged-lane');
    const mergedMain = ml.sg('rev-parse', 'HEAD');
    ml.sg('update-ref', 'refs/remotes/origin/main', mergedMain);
    assert.equal(ml.sg('merge-base', 'refs/remotes/origin/HEAD', ml.h3), ml.h3);
    const beforeMerged = hash(ml.sDir);
    const mlRes = runProver(ml, null, ml.h3, [], '3', 'review');
    assert.equal(mlRes.status, 0, mlRes.stderr);
    assert.equal(JSON.parse(mlRes.stdout).recovered_findings[0].provenance_status, 'verified');
    assert.equal(hash(ml.sDir), beforeMerged);

    // Round reviewed AFTER merge-mode catch-up recovers with explicit root M1; truncated heads.json across merge refuses naming round.
    {
      const acRepo = join(tmp, 'shift-after-catchup');
      mkdirSync(acRepo);
      const acg = (...a) => sh('git', a, acRepo);
      acg('init', '-q', '-b', 'main');
      acg('config', 'user.name', 'Test'); acg('config', 'user.email', 'test@example.invalid'); acg('config', 'commit.gpgsign', 'false');
      put(join(acRepo, 'agent-registry.json'), registry);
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
      const acRunId = 'run-2549-after-catchup', acSlate = `solo-${acRunId}`;
      const acTok = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', acSlate, '--session', 'fixture', '--issues', '2549'], acRepo);
      const acIdent = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', acTok, '--session', 'fixture', '--run-id', acRunId, '--issue', '2549', '--title', 'after-cu', '--url', 'https://github.com/example/repo/issues/2549', '--branch', 'fix-after-catchup', '--base', acM0, '--policy', acPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], acRepo));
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
      assert.equal(Object.hasOwn(read(join(acDir, 'heads.json')), acM0), false);
      assert.equal(read(join(acDir, 'heads.json'))[acM1]?.parent, null);
      const acRes = spawnSync(process.execPath, [prover, '--repo-root', acRepo, '--tool-repo', toolRepo, '--run', join(acDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', acH3], { cwd: acRepo, env, encoding: 'utf8' });
      assert.equal(acRes.status, 0, acRes.stderr);
      assert.equal(JSON.parse(acRes.stdout).recovered_findings[0].provenance_status, 'verified');
      const savedAcHeads = readFileSync(join(acDir, 'heads.json'));
      const truncHeads = read(join(acDir, 'heads.json'));
      delete truncHeads[acM1];
      put(join(acDir, 'heads.json'), truncHeads);
      const truncRes = spawnSync(process.execPath, [prover, '--repo-root', acRepo, '--tool-repo', toolRepo, '--run', join(acDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', acH3], { cwd: acRepo, env, encoding: 'utf8' });
      writeFileSync(join(acDir, 'heads.json'), savedAcHeads);
      assert.equal(truncRes.status, 2);
      assert.match(truncRes.stderr, /cannot establish historical base for review round 3/);
    }
    // Linear history whose heads.json has lost its root and lower entries refuses naming the round (tightened Invariant 7).
    {
      const savedOkHeads = readFileSync(join(ok.sDir, 'heads.json'));
      const noRootHeads = read(join(ok.sDir, 'heads.json'));
      delete noRootHeads[ok.sBase];
      delete noRootHeads[ok.h1];
      put(join(ok.sDir, 'heads.json'), noRootHeads);
      const noRootRes = runProver(ok);
      writeFileSync(join(ok.sDir, 'heads.json'), savedOkHeads);
      assert.equal(noRootRes.status, 2);
      assert.match(noRootRes.stderr, /cannot establish historical base for review round 3/);
    }
    // Map with a second, intermediate null-parent entry refuses naming the round (exactly one explicit root).
    {
      const savedOkHeads = readFileSync(join(ok.sDir, 'heads.json'));
      const twoRootHeads = read(join(ok.sDir, 'heads.json'));
      twoRootHeads[ok.h1] = { parent: null };
      put(join(ok.sDir, 'heads.json'), twoRootHeads);
      const twoRootRes = runProver(ok);
      writeFileSync(join(ok.sDir, 'heads.json'), savedOkHeads);
      assert.equal(twoRootRes.status, 2);
      assert.match(twoRootRes.stderr, /cannot establish historical base for review round 3/);
    }
    // Map missing the reviewed head itself refuses naming stage and round before any missing-entry walk.
    {
      const savedOkHeads = readFileSync(join(ok.sDir, 'heads.json'));
      const missingHeadMap = read(join(ok.sDir, 'heads.json'));
      delete missingHeadMap[ok.h3];
      put(join(ok.sDir, 'heads.json'), missingHeadMap);
      const missingHeadRes = runProver(ok);
      writeFileSync(join(ok.sDir, 'heads.json'), savedOkHeads);
      assert.equal(missingHeadRes.status, 2);
      assert.match(missingHeadRes.stderr, /cannot establish historical base for review round 3 from retained heads\.json chain: missing reviewed head/);
    }
    console.log('PASS (edge case 1 / Invariant 7): catch-up before and after round, merged lane, truncated-merge, rootless-linear, multi-root, and missing-head refusals naming round');
  }

  // 3d. Edge Case 3: Later round that is incomplete (pending slot) or capped (slot_failures).
  {
    const inc = setup('later-inc');
    const finc = { id: `review-r3-${inc.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'before incomplete r4' };
    assert.equal(inc.rec(3, inc.h3, [finc], 'defer').status, 0);
    writeFileSync(join(inc.sRepo, 'r4.txt'), 'r4\n');
    inc.sg('add', 'r4.txt'); inc.sg('commit', '-qm', 'fix: r4');
    const h4 = inc.sg('rev-parse', 'HEAD');
    const r4Pass = join(tmp, 'inc-r4.pass.json');
    put(r4Pass, { schema: 2, role: 'reviewer', status: 'completed', head: h4, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
      producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: inc.sRunId, initiated_by: 'human' },
      payload: { stage: 'review', round: 4, reviewed_head: h4, finder: inc.sFinder, slot: inc.sFinder, findings: [], counts: { P0: 0, P1: 0, P2: 0, P3: 0 } } });
    const pol = read(join(inc.sDir, 'policy.json'));
    pol.stages.review.finders = [...pol.stages.review.finders, 'copilot-verification'];
    put(join(inc.sDir, 'policy.json'), pol);
    inc.sw('receipt', '--pass', r4Pass);
    const beforeInc = hash(inc.sDir);
    const incRes = runProver(inc, null, inc.h3, [], '3', 'review');
    assert.equal(incRes.status, 0, incRes.stderr);
    assert.equal(hash(inc.sDir), beforeInc);
    const rDoc = read(join(inc.sDir, 'run.json'));
    rDoc.slot_failures = [{ stage: 'review', round: 4, slot: 'copilot-verification', reason: 'finder_unavailable', head: h4 }];
    put(join(inc.sDir, 'run.json'), rDoc);
    const capRes = runProver(inc, null, inc.h3, [], '3', 'review');
    assert.equal(capRes.status, 0, capRes.stderr);
    console.log('PASS (edge case 3): recovers retained round when later round is incomplete or capped');
  }

  // 3e. Edge Case 4: Ancestry filtering dropping an earlier round refuses naming finding and dropped round.
  {
    const anc = setup('anc-drop');
    const fanc = { id: `review-r3-${anc.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'after dropped r1' };
    assert.equal(anc.rec(3, anc.h3, [fanc], 'defer').status, 0);
    anc.sg('switch', '-qc', 'orphan-r1', anc.sBase);
    writeFileSync(join(anc.sRepo, 'orphan.txt'), 'orphan\n');
    anc.sg('add', 'orphan.txt'); anc.sg('commit', '-qm', 'orphan r1');
    const orphanH1 = anc.sg('rev-parse', 'HEAD');
    anc.sg('switch', '-q', 'fix-anc-drop');
    const p1Path = join(anc.sDir, 'passes', `review-r1-${anc.sFinder}.json`);
    const p1 = read(p1Path); p1.head = orphanH1; p1.payload.reviewed_head = orphanH1; put(p1Path, p1);
    // Keep the synthetic receipt valid so the prover reaches the ancestry check.
    const runPath = join(anc.sDir, 'run.json');
    const record = read(runPath);
    const receipt = record.receipts?.find((r) => r.kind === 'pass' && r.file === `review-r1-${anc.sFinder}`);
    assert.ok(receipt, `anc-drop missing pass receipt for review-r1-${anc.sFinder}`);
    receipt.digest = `sha256:${createHash('sha256').update(readFileSync(p1Path)).digest('hex')}`;
    put(runPath, record);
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
    assert.match(ancRes.stderr, /provenance unverified at target\.mjs:\d+ \(its history is missing, grafted, in conflict with the change ledger, or not completely readable\)/);
    console.log('PASS (edge case 4): ancestry filtering dropping earlier round 1 refuses naming finding ID and dropped round');
  }

  // 3f. Edge Case 5: Run with NO .devflow.toml at reviewed tree, merge base, or toolRepo.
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
    console.log('PASS (edge case 5): recovers retained round with no .devflow.toml at reviewed tree, merge base, or tool repo');

    // The registry at the run's own merge base judges its added finders. The
    // default branch has since dropped two of them and gained `ghost`.
    const known = registry.finders.find((f) => f.slug === 'codex-verification');
    noPol.sg('switch', '-q', 'main');
    put(join(noPol.sRepo, 'agent-registry.json'), { ...registry, finders: [...registry.finders.filter((f) => !['codex-adversarial', 'codex-verification'].includes(f.slug)), { ...known, slug: 'ghost' }] });
    noPol.sg('commit', '-qam', 'another registry');
    noPol.sg('update-ref', 'refs/remotes/origin/main', 'HEAD');
    noPol.sg('switch', '-q', 'fix-no-policy');
    const runFile = join(noPol.sDir, 'run.json'), recorded = read(runFile);
    for (const [slug, status] of [['codex-verification', 0], ['ghost', 2]]) {
      put(runFile, { ...recorded, finder_selection: [...recorded.finder_selection, { stage: 'review', configured: [], requested: [slug], effective: [slug] }] });
      const before = hash(noPol.sDir), r = runProver(noPol, null, noPol.h3, [], '3', 'challenge');
      assert.equal(r.status, status, `${slug}: ${r.stderr}`);
      if (status === 0) assert.equal(JSON.parse(r.stdout).recovered_findings[0].provenance_status, 'verified');
      else assert.match(r.stderr, /trusted verifier failed for challenge round 3 \(exit 1\)/);
      assert.equal(hash(noPol.sDir), before, `${slug}: the record changed`);
    }
    console.log("PASS: recovery judges added finders by the registry of the run's own merge base, not today's");
  }

  // 3g. Edge Case 6: Lane in another repository (--conductor-root).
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
      issues: [{ repo: 'example/repo', number: 2549, title: 'Foreign shift', url: 'https://github.com/example/repo/issues/2549', verdict: 'valid', candidate_files: ['**'], blocked_by: [] }],
      overlaps: [],
      lanes: [{ lane: 'lane-2549', repo: 'example/repo', base_sha: foreign.sBase, issue: 2549, branch: 'fix-foreign', run_id: foreign.sRunId, fence: ['**'], expansions: [] }],
    };
    const revContent = { seq: 0, at: '2026-08-20T09:00:00Z', reason: 'foreign fixture', plan: fPlan };
    const revDigest = createHash('sha256').update(canonVal({ ...revContent, prev_digest: 'genesis' })).digest('hex');
    const condPlanPath = join(condRepo, '.git/dev-flow-v2/slates', foreign.sSlate, 'plan.json');
    mkdirSync(dirname(condPlanPath), { recursive: true });
    put(condPlanPath, { schema: 1, slate_id: foreign.sSlate, revisions: [{ ...revContent, prev_digest: 'genesis', digest: revDigest }] });
    // Omitting --conductor-root for a foreign-clone lane refuses in the launcher BEFORE any ls-remote or fetch.
    {
      const noFetchBin = join(tmp, 'no-fetch-git-bin');
      mkdirSync(noFetchBin);
      writeFileSync(join(noFetchBin, 'git'), `#!/usr/bin/env bash
set -euo pipefail
case " $* " in
  *" ls-remote "*|*" fetch "*)
    echo "unexpected remote git call before conductor-root check: $*" >&2
    exit 95
    ;;
esac
exec '${realGit}' "$@"
`, { mode: 0o755 });
      const omitCondRes = spawnSync(process.execPath, [
        prover, '--repo-root', foreign.sRepo, '--run', join(condRunDir, 'run.json'),
        '--stage', 'review', '--round', '3', '--head', foreign.h3,
      ], { cwd: foreign.sRepo, env: { ...env, PATH: `${noFetchBin}:${env.PATH}` }, encoding: 'utf8' });
      assert.equal(omitCondRes.status, 2);
      assert.match(omitCondRes.stderr, /--conductor-root/);
      assert.doesNotMatch(omitCondRes.stderr, /unexpected remote git call/);
    }
    const fRes = spawnSync(process.execPath, [
      prover, '--repo-root', foreign.sRepo, '--conductor-root', condRepo, '--tool-repo', toolRepo,
      '--run', join(condRunDir, 'run.json'), '--stage', 'review', '--round', '3', '--head', foreign.h3,
    ], { cwd: condRepo, env, encoding: 'utf8' });
    assert.equal(fRes.status, 0, fRes.stderr);
    assert.equal(JSON.parse(fRes.stdout).recovered_findings[0].provenance_status, 'verified');
    console.log('PASS (edge case 6): foreign-clone lane refuses missing --conductor-root before any fetch and recovers when --conductor-root is supplied');
  }

  // 4. Owner Git safe.directory inheritance + deterministic narrative-only redaction (--redact-narrative)
  //    covering both reviewer override redaction and challenger attack_scenarios + null override via CLI.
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

    // Challenger attack_scenarios[].description redaction and null override preservation via closure CLI.
    const chalRed = setup('chal-redact', { stageName: 'challenge', policyText: sourcePolicy, attackDesc: 'INERT_ATTACK_SCENARIO_DESC' });
    const cf3 = { id: `challenge-r3-${chalRed.sFinder}-1`, path: 'target.mjs', line: 1268, class: 'hardening', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'defer', evidence: 'INERT_CHAL_EV' };
    assert.equal(chalRed.rec(3, chalRed.h3, [cf3], 'defer').status, 0);
    const chalRedOut = runProver(chalRed, null, chalRed.h3, ['--redact-narrative'], '3', 'challenge');
    assert.equal(chalRedOut.status, 0, chalRedOut.stderr);
    const chalDoc = JSON.parse(chalRedOut.stdout);
    assert.equal(chalDoc.projection.passes[0].payload.findings[0].evidence, '[REDACTED]');
    assert.equal(chalDoc.projection.passes[0].payload.attack_scenarios[0].description, '[REDACTED]');
    assert.equal(chalDoc.projection.adjudication.adjudications[0].override, null);
    assert.ok(!chalRedOut.stdout.includes('INERT_ATTACK_SCENARIO_DESC'));
    console.log('PASS: --redact-narrative emits exact deterministic narrative-only placeholders (including challenger attack_scenarios and null override) without touching retained bytes');
  }

  // 5. The ledger, the engine and the recovery ignore ambient diff settings: context
  //    between hunks, an external diff and a textconv (harmon-devkit#2578).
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
    const ihRunId = 'run-2549-interhunk', ihSlate = `solo-${ihRunId}`;
    const ihToken = execFileSync(process.execPath, [writer, 'lock', 'acquire', '--slate', ihSlate, '--session', 'fixture', '--issues', '2549'], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' }).trim();
    const ihIdent = JSON.parse(execFileSync(process.execPath, [writer, 'solo-init', '--owner-token', ihToken, '--session', 'fixture', '--run-id', ihRunId, '--issue', '2549', '--title', 'ih', '--url', 'https://github.com/example/repo/issues/2549', '--branch', 'fix-interhunk', '--base', ihBase, '--policy', ihPolFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' }).trim());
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
    // Round 1's fix edited the lines around this one, not this one.
    const ihBetween = { ...ihf2, id: `review-r2-${ihFinder}-2`, line: 2 };
    assert.equal(ihRec(2, h2, [ihf2, ihBetween], 'defer').status, 0);
    assert.deepEqual(read(join(ihDir, 'history.review.json')).map((e) => [e.path, e.added_lines, e.deleted_lines]), [['target.mjs', [1, 3, 7, 8, 9], [1, 3]]]);
    const ihRes = spawnSync(process.execPath, [prover, '--repo-root', ihRepo, '--tool-repo', toolRepo, '--run', join(ihDir, 'run.json'), '--stage', 'review', '--round', '2', '--head', h2], { cwd: ihRepo, env: ihEnv, encoding: 'utf8' });
    assert.equal(ihRes.status, 0, ihRes.stderr);
    assert.deepEqual(JSON.parse(ihRes.stdout).projection.findingAttributions.map((a) => [a.provenance, a.provenance_status]), [['original', 'verified'], ['original', 'verified']]);
    console.log('PASS: ledger, engine and recovery ignore diff.interHunkContext, an external diff and a textconv');
  }
}
// No fixture may outlive the suite: neither a recorded process nor one that names its directory.
{
  const alive = spawnSync('ps', ['-A', '-o', 'pid=', '-o', 'stat=', '-o', 'args='], { encoding: 'utf8' }).stdout.split('\n')
    .map((line) => line.trim().split(/\s+/)).filter(([pid, state]) => pid && !state.startsWith('Z') && Number(pid) !== process.pid);
  const fixtures = new Set(readdirSync(tmp).filter((name) => name.startsWith('processes-')).flatMap((name) => {
    const pids = join(tmp, name, 'pids');
    return readdirSync(pids).map((file) => readFileSync(join(pids, file), 'utf8').trim());
  }));
  assert.ok(fixtures.size > 0, 'the suite records its processes');
  assert.deepEqual(alive.filter(([pid, , ...args]) => fixtures.has(pid) || args.join(' ').includes(tmp)), [], 'no fixture process is left at the end');
  console.log('PASS: no process of the suite is left running');
}
JS

# Rounds whose finding has no provable line origin (harmon-devkit#2534), from
# receipt to the published evidence comment and the handoff check. The tools run
# from their own committed repository, as the handoff check requires, against
# real records and a fake GitHub transport.
node --input-type=module - "$asset_dir" "$test_tmp" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdirSync, cpSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
const [assets, tmp] = process.argv.slice(2);
const source = join(assets, '../../../../..');
const root = join(tmp, 'published-rounds');
const bin = join(root, 'bin'), data = join(root, 'github.json');
mkdirSync(bin, { recursive: true });
const env = { ...process.env, GIT_CONFIG_GLOBAL: join(root, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1', PATH: `${bin}:${process.env.PATH}`, FIXTURE_GITHUB: data };
for (const k of Object.keys(env)) if (/^GIT_CONFIG_(COUNT|PARAMETERS|KEY_|VALUE_)/.test(k)) delete env[k];
const put = (p, v) => writeFileSync(p, JSON.stringify(v, null, 2) + '\n');
const read = (p) => JSON.parse(readFileSync(p, 'utf8'));
const exec = (cmd, argv, cwd, extra = {}) => spawnSync(cmd, argv, { cwd, env: { ...env, ...extra }, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
const sh = (cmd, argv, cwd) => {
  const r = exec(cmd, argv, cwd);
  assert.equal(r.status, 0, `${cmd} ${argv.slice(0, 3).join(' ')}: ${r.stdout}${r.stderr}`);
  return r.stdout.trim();
};
const initRepo = (dir) => {
  mkdirSync(dir, { recursive: true });
  const g = (...a) => sh('git', a, dir);
  g('init', '-q', '-b', 'main');
  for (const [k, v] of [['user.name', 'Test'], ['user.email', 'test@example.invalid'], ['commit.gpgsign', 'false']]) g('config', k, v);
  return g;
};

// `detect` is the renderer's scan (the gate renders the policy disclosure); it reads a JSON report.
writeFileSync(join(bin, 'gitleaks'), '#!/usr/bin/env bash\ncat >/dev/null\n[ "${1:-}" != detect ] || echo "[]"\n', { mode: 0o755 });
writeFileSync(join(bin, 'gh'), `#!/usr/bin/env node
const fs = require('node:fs');
const file = process.env.FIXTURE_GITHUB, d = JSON.parse(fs.readFileSync(file, 'utf8')), a = process.argv.slice(2);
const endpoint = a.find((arg) => arg.startsWith('repos/')) ?? '';
const emit = (value) => { console.log(JSON.stringify(a.includes('--slurp') ? [value] : value)); process.exit(0); };
if (a[0] === 'pr' && a[1] === 'view') {
  if (a.includes('--jq')) { console.log(d.toolHead); process.exit(0); }
  emit({ state: 'OPEN', isDraft: true, headRefOid: d.head, headRefName: d.branch, baseRefName: 'main', baseRefOid: d.base,
    reviewDecision: 'REVIEW_REQUIRED', mergeStateStatus: 'CLEAN', body: d.prBody, closingIssuesReferences: [] });
}
if (a[0] === 'repo') { console.log('https://github.com/example/repo'); process.exit(0); }
if (a[1] === 'user') emit({ id: 12345, login: 'writer' });
if (a.includes('graphql')) emit({ data: { repository: { pullRequest: { reviewThreads: { nodes: [], pageInfo: { hasNextPage: false, endCursor: null } } } } } });
if (a.includes('-F')) {
  const now = new Date().toISOString();
  const comment = { id: 200 + d.comments.length, user: { id: 12345, login: 'writer' }, body: fs.readFileSync(a[a.indexOf('-F') + 1].slice(6), 'utf8'), created_at: now, updated_at: now };
  d.comments.push(comment);
  fs.writeFileSync(file, JSON.stringify(d));
  emit(comment);
}
if (endpoint === 'repos/example/repo') emit({ default_branch: 'main' });
if (endpoint.includes('commits?path=agent-registry.json')) emit([{ sha: d.base }]);
if (endpoint.includes('contents/agent-registry.json')) emit({ encoding: 'base64', content: Buffer.from(JSON.stringify(d.registry)).toString('base64') });
if (endpoint === 'repos/example/repo/pulls/7') emit({ number: 7, title: 'fix: fixture', body: d.prBody, head: { sha: d.head }, user: { id: 12345, login: 'writer' } });
if (/\\/(pulls\\/7\\/(comments|reviews)|issues\\/7\\/comments|statuses)/.test(endpoint)) emit([]);
if (endpoint.includes('/check-runs')) emit({ total_count: 1, check_runs: [{ name: 'verify', status: 'completed', conclusion: 'success' }] });
if (endpoint.includes('/actions/runs')) emit({ total_count: 0, workflow_runs: [] });
if (endpoint.includes('/compare/')) emit({ status: 'ahead', ahead_by: 1, behind_by: 0, base_commit: { sha: d.base } });
if (endpoint === 'repos/example/repo/git/ref/heads/main') emit({ object: { sha: d.base } });
if (endpoint.endsWith('/pulls')) emit([{ merged_at: '2026-08-01T00:00:00Z', base: { ref: 'main', repo: { full_name: 'example/repo' } } }]);
if (/issues\\/2534$/.test(endpoint)) emit({ number: 2534 });
emit(d.comments);
`, { mode: 0o755 });

// The committed tool repository, with a real local origin for recovery.
const tools = join(root, 'tools'), toolOrigin = join(root, 'tools-origin.git');
const tg = initRepo(tools);
cpSync(join(source, 'ai'), join(tools, 'ai'), { recursive: true });
for (const f of ['.devflow.toml', 'agent-registry.json', '.gitleaks.toml']) cpSync(join(source, f), join(tools, f));
tg('add', '.'); tg('commit', '-qm', 'tools');
sh('git', ['init', '-q', '--bare', '-b', 'main', toolOrigin], root);
tg('remote', 'add', 'origin', toolOrigin); tg('push', '-q', 'origin', 'main');
tg('update-ref', 'refs/remotes/origin/main', 'HEAD'); tg('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
const toolHead = tg('rev-parse', 'HEAD');
const skill = (rel) => join(tools, 'ai/skills/universal', rel);
const writer = skill('dev-flow-support/assets/run-record.mjs');

// The engine of the release before this change, where the checkout still holds
// it. A shallow checkout has no such blob: there the current engine runs, and
// the fixture gives the affected findings the result that engine recorded.
const engineBefore = skill('dev-flow-support/assets/engine-before.mjs');
const old = spawnSync('git', ['-C', source, 'cat-file', 'blob', '0db232b0e1772d3cb952d184fa80ac57fee1b35c:ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs'], { env, maxBuffer: 32 * 1024 * 1024 });
const haveOld = old.status === 0
  && createHash('sha256').update(old.stdout).digest('hex') === 'ec5d966e631f60b24feff6e49908a5ed14e81be13d74da08340d5d07bee5a54f';
writeFileSync(engineBefore, haveOld ? old.stdout : `#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
const r = spawnSync(process.execPath, [join(dirname(fileURLToPath(import.meta.url)), 'dev-flow-exit.mjs'), ...process.argv.slice(2)], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
let out = r.stdout;
try {
  const doc = JSON.parse(out);
  const affected = new Set((doc.verified_findings ?? []).filter((f) => f.provenance_reason).map((f) => f.id));
  for (const f of [...(doc.verified_findings ?? []), ...(doc.rounds ?? []).flatMap((x) => x.findings)]) {
    if (affected.has(f.id)) { f.provenance_status = 'unverified'; f.verified_provenance = 'original'; delete f.provenance_reason; }
  }
  doc.corrections = (doc.corrections ?? []).filter((c) => !affected.has(c.finding_id));
  out = JSON.stringify(doc);
} catch { /* not a verification document */ }
process.stdout.write(out); process.stderr.write(r.stderr); process.exitCode = r.status;
`, { mode: 0o755 });

// One review-only run with real writers.
const newRun = (label, reviewCap) => {
  const repo = join(root, label), branch = `2534-${label}`;
  const g = initRepo(repo);
  const registry = read(join(source, 'agent-registry.json'));
  registry.trusted_orchestrator_actor_ids = [12345];
  put(join(repo, 'agent-registry.json'), registry);
  const policyText = readFileSync(join(source, '.devflow.toml'), 'utf8').replace(/(\[rounds\.thorough\]\n)([\s\S]*?)(?=\n\[)/, (_, heading, table) =>
    heading + table.replace(/^challenge\s*=\s*\d+/m, 'challenge = 0').replace(/^review\s*=\s*\d+/m, `review = ${reviewCap}`).replace(/^integration\s*=\s*\d+/m, 'integration = 0'));
  writeFileSync(join(repo, '.devflow.toml'), policyText);
  cpSync(join(source, '.gitleaks.toml'), join(repo, '.gitleaks.toml'));
  writeFileSync(join(repo, 'design.md'), 'a design\n');
  writeFileSync(join(repo, 'swap.js'), 'first();\nstep_a();\nstep_b();\nlast();\n');
  g('add', '.'); g('commit', '-qm', 'base');
  const base = g('rev-parse', 'HEAD');
  g('remote', 'add', 'origin', 'https://github.com/example/repo');
  g('update-ref', 'refs/remotes/origin/main', base);
  g('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
  g('switch', '-qc', branch);
  writeFileSync(join(repo, 'feature.js'), 'feature();\n');
  g('add', '.'); g('commit', '-qm', 'feat: change');
  const resolved = exec(process.execPath, [skill('dev-flow-support/assets/devflow-policy.mjs'), 'resolve', '--policy', '.devflow.toml', '--registry', 'agent-registry.json', '--json', '--rigor', 'thorough'], repo);
  assert.ok([0, 3].includes(resolved.status), resolved.stderr);
  const policyFile = join(root, `${label}-policy.json`);
  writeFileSync(policyFile, resolved.stdout);
  const finder = JSON.parse(resolved.stdout).stages.review.finders[0];
  const runId = `run-2534-${label}`, slate = `solo-${runId}`, session = 'fixture';
  const token = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', slate, '--session', session, '--issues', '2534'], repo);
  const identity = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', token, '--session', session, '--run-id', runId, '--issue', '2534',
    '--title', 'fixture', '--url', 'https://github.com/example/repo/issues/2534', '--branch', branch, '--base', base, '--policy', policyFile,
    '--actor-id', '12345', '--strategy-source', 'default_strategy'], repo));
  const dir = identity.record_directory, runFile = join(dir, 'run.json');
  const write = (command, ...a) => sh(process.execPath, [writer, command, '--owner-token', token, '--slate', slate, '--session', session, '--run-id', runId, ...a], repo);
  write('transition', '--stage', 'claim');
  for (const stage of ['implement', 'verify', 'review']) write('transition', '--stage', stage, '--exit', 'fixture');
  put(data, { toolHead, base, branch, registry, head: g('rev-parse', 'HEAD'), prBody: 'Fixture.\n\n## Deferred findings\n\nNone.\n', comments: [] });
  const finding = (round, n, fields) => ({ id: `review-r${round}-${finder}-${n}`, line: null, class: 'design', provenance: 'original', fingerprint: 'new', priority: 'P2', recommended_disposition: 'decline', evidence: 'fixture', ...fields });
  const record = (round, findings, disposition, engine = null) => {
    const head = g('rev-parse', 'HEAD'), pass = join(root, `${label}-r${round}.pass.json`), adj = join(root, `${label}-r${round}.adj.json`);
    const count = (p) => findings.filter((f) => f.priority === p).length;
    put(pass, { schema: 2, role: 'reviewer', status: 'completed', head, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
      producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: runId, initiated_by: 'human' },
      payload: { stage: 'review', round, reviewed_head: head, finder, slot: finder, findings, counts: { P0: 0, P1: count('P1'), P2: count('P2'), P3: 0 } } });
    put(adj, { schema: 2, run_id: runId, stage: 'review', round, reviewed_head: head, adjudications: findings.map((f) => ({ finding_id: f.id,
      reviewer_priority: f.priority, adjudicated_priority: f.priority, disposition, reason: 'fixture', evidence: 'fixture', override: null })) });
    const r = exec('bash', [skill('review/assets/record-pass.sh'), '--repo-root', repo, '--slate', slate, '--session', session, '--run-id', runId, '--pass', pass,
      '--head', head, '--policy', join(repo, '.devflow.toml'), '--adjudication', adj, ...(engine ? ['--exit-engine', engine] : [])], repo, { RUN_RECORD_OWNER_TOKEN: token });
    assert.ok([0, 20, 25].includes(r.status), `${label} r${round}: ${r.status} ${r.stdout}${r.stderr}`);
    return head;
  };
  const verified = (file) => new Map(read(join(dir, file)).verified_findings.map((f) => [f.id, f]));
  // The projection a session builds: retained passes with verified values.
  const projection = (stage, round, head) => {
    const facts = stage === 'review' ? verified('verdict.json') : new Map();
    const passes = readdirSync(join(dir, 'passes')).filter((f) => f.startsWith(`${stage}-r${round}-`)).map((f) => read(join(dir, 'passes', f)));
    for (const pass of passes) for (const f of pass.payload.findings) Object.assign(f, { provenance: facts.get(f.id).verified_provenance, fingerprint: facts.get(f.id).verified_fingerprint });
    return { run_id: runId, stage, round, reviewed_head: head, passes, adjudication: read(join(dir, 'adjudications', `${stage}-r${round}.json`)) };
  };
  const publish = (stage, round, head, doc, role = 'reviewer') => {
    const marker = join(root, `${label}-${stage}-${round}.marker.json`), body = join(root, `${label}-${stage}-${round}.md`);
    put(marker, { run_id: runId, stage, round, sequence: 1, destination: 'issue' });
    writeFileSync(body, `\`\`\`json\n${JSON.stringify(doc, null, 2)}\n\`\`\`\n`);
    return exec('bash', [skill('review/assets/post-evidence.sh'), '--repo', 'example/repo', '--repo-root', repo, '--tool-repo', tools, '--run', runFile,
      '--branch', branch, '--generation', String(identity.generation), '--active-state', identity.active_state_path, '--head', head, '--actor-id', '12345',
      '--role', role, '--finder', role === 'reviewer' ? finder : role, '--issue', '2534', '--marker-file', marker, '--body-file', body, '--scratch-dir', root], repo);
  };
  const recover = (round, head) => exec(process.execPath, [skill('review/assets/prove-retained-origin.mjs'), '--repo-root', repo, '--tool-repo', tools,
    '--run', runFile, '--stage', 'review', '--round', String(round), '--head', head], repo);
  const commit = (files, message) => {
    for (const [name, text] of Object.entries(files)) writeFileSync(join(repo, name), text);
    g('add', '.'); g('commit', '-qm', message);
  };
  return { repo, dir, runFile, runId, identity, finding, record, verified, projection, publish, recover, commit, write };
};
const comments = () => read(data).comments;

// 1. A null line in round 1: receipt, verification, publication, handoff check.
{
  const r = newRun('null-line', 1);
  const f = r.finding(1, 1, { path: 'design.md' });
  const head = r.record(1, [f], 'decline');
  assert.equal(read(join(r.dir, 'passes', readdirSync(join(r.dir, 'passes'))[0])).payload.findings[0].line, null, 'the receipted pass keeps the null line');
  for (const file of ['verification.review.json', 'verdict.json']) {
    assert.deepEqual(r.verified(file).get(f.id), { id: f.id, provenance_status: 'verified', verified_provenance: 'original', fingerprint_status: 'verified', verified_fingerprint: 'new' });
  }
  const digest = `sha256:${createHash('sha256').update(readFileSync(r.runFile)).digest('hex')}`;
  r.write('transition', '--stage', 'security', '--exit', 'capped-clean: round 1', '--from-stage', 'review', '--record-digest', digest, '--generation', String(r.identity.generation));
  r.write('transition', '--stage', 'integration', '--exit', 'security clean');
  r.write('bind-pr', '--number', '7', '--url', 'https://github.com/example/repo/pull/7');
  const at = new Date().toISOString();
  const integrator = join(root, 'integrator.json'), integratorAdj = join(root, 'integrator-adj.json');
  put(integrator, { schema: 2, role: 'integrator', status: 'completed', head, produced_at: at, producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'economy' },
    run: { run_id: r.runId, initiated_by: 'human' }, payload: { checks: [{ name: 'verify', bucket: 'pass', run_id: '1', required: true }], codex_cycle: null,
      integration_round: 1, findings: [], unanswered_thread_roots: [], settled_at: at, verdict: 'clean', applied_dispositions: [] } });
  r.write('receipt', '--pass', integrator);
  put(integratorAdj, { schema: 2, run_id: r.runId, stage: 'integration', round: 1, reviewed_head: head, adjudications: [] });
  r.write('adjudicate', '--file', integratorAdj);
  const posted = r.publish('integration', 1, head, r.projection('integration', 1, head), 'integrator');
  assert.equal(posted.status, 0, posted.stderr);

  const gate = () => {
    const g = exec('bash', [skill('integrate/assets/readiness-gate.sh'), 'check', '--repo', 'example/repo', '--pr', '7', '--head', head, '--record', r.dir,
      '--integrator-result', join(r.dir, 'passes/integration-r1-integrator.json'), '--integration-cap', '0', '--remediation-cap', '4'], r.repo);
    assert.ok(g.stdout.trim(), g.stderr);
    return JSON.parse(g.stdout);
  };
  const before = gate();
  assert.equal(before.condition, 'evidence-marker-missing', JSON.stringify(before));
  assert.match(JSON.stringify(before), /review round 1/, 'only the null-line round is still unpublished');
  const evidence = r.publish('review', 1, head, r.projection('review', 1, head));
  assert.equal(evidence.status, 0, evidence.stderr);
  assert.match(comments().at(-1).body, /"line": null/);
  // The gate also requires the run's rendered policy disclosure (harmon-devkit#1474).
  const disclosure = exec('bash', [skill('dev-flow-support/assets/render-dev-flow.sh'), 'policy-disclosure', '--record', r.dir], r.repo);
  assert.equal(disclosure.status, 0, disclosure.stderr);
  const fixtures = read(data);
  fixtures.prBody += `\n<!-- dev-flow:begin:policy-disclosure -->\n${disclosure.stdout.trimEnd()}\n<!-- dev-flow:end:policy-disclosure -->\n`;
  put(data, fixtures);
  assert.equal(gate().condition, 'ready');
  console.log('PASS: a round with a null-line finding is receipted, verified and published, and passes the handoff check');
}

// 2. A round the engine of before this change refused recovers and publishes.
const swapThenReport = (label, engine) => {
  const r = newRun(label, 4);
  r.record(1, [r.finding(1, 1, { path: 'feature.js', line: 1, class: 'correctness', priority: 'P1', recommended_disposition: 'fix' })], 'fix');
  r.commit({ 'swap.js': 'first();\nstep_b();\nstep_a();\nlast();\n', 'feature.js': 'feature(1);\n' }, 'fix: round 1');
  const findings = [
    r.finding(2, 1, { path: 'swap.js', line: 2 }),
    r.finding(2, 2, { path: 'swap.js' }),
    r.finding(2, 3, { path: 'swap.js', line: 3, provenance: 'round:1' }),
    r.finding(2, 4, { path: 'design.md', line: 1 }),
  ];
  const head = r.record(2, findings, 'decline', engine);
  return { r, findings, head };
};
{
  const { r, findings, head } = swapThenReport('refused', engineBefore);
  const [swapped, pathOnly, claimed, proven] = findings;
  const old = r.verified('verdict.json');
  for (const f of [swapped, pathOnly, claimed]) assert.equal(old.get(f.id).provenance_status, 'unverified', `the old engine left ${f.id} open`);
  assert.equal(old.get(proven.id).provenance_status, 'verified');
  const kept = ['passes', 'adjudications'].map((d) => readdirSync(join(r.dir, d)).map((f) => readFileSync(join(r.dir, d, f), 'utf8')));
  const refused = r.publish('review', 2, head, r.projection('review', 2, head));
  assert.equal(refused.status, 2);
  assert.match(refused.stderr, /recover retained round before publication/);
  assert.equal(comments().length, 0);

  const recovered = r.recover(2, head);
  assert.equal(recovered.status, 0, recovered.stderr);
  const doc = JSON.parse(recovered.stdout);
  assert.deepEqual(doc.projection.findingAttributions.map((a) => [a.id, a.provenance, a.provenance_status]), [
    [swapped.id, 'round:1', 'corrected'], [pathOnly.id, 'round:1', 'corrected'], [claimed.id, 'round:1', 'verified'], [proven.id, 'original', 'verified'],
  ]);
  for (const id of [swapped.id, pathOnly.id]) {
    assert.match(doc.recovered_findings.find((x) => x.finding_id === id).provenance_correction_reason, /round 1's fix is the latest that could have introduced/);
  }
  // The claim that was already right is no correction, but keeps its reason.
  const alreadyRight = doc.recovered_findings.find((x) => x.finding_id === claimed.id);
  assert.match(alreadyRight.provenance_reason, /round 1's fix is the latest that could have introduced/);
  assert.equal(Object.hasOwn(alreadyRight, 'provenance_correction_reason'), false);
  assert.deepEqual(doc.projection.recovery.recovered_findings, doc.recovered_findings);
  const published = r.publish('review', 2, head, doc.projection);
  assert.equal(published.status, 0, published.stderr);
  assert.equal(comments().length, 1);
  assert.ok(comments()[0].body.includes(JSON.stringify(alreadyRight.provenance_reason)), 'the reason is published');
  assert.equal(read(r.runFile).evidence_comments.at(-1).marker.round, 2);
  assert.deepEqual(['passes', 'adjudications'].map((d) => readdirSync(join(r.dir, d)).map((f) => readFileSync(join(r.dir, d, f), 'utf8'))), kept, 'the retained round is unchanged');

  // A retained ledger that conflicts with Git still refuses.
  writeFileSync(join(r.dir, 'history.review.json'), '[]\n');
  const conflicting = r.recover(2, head);
  assert.equal(conflicting.status, 2);
  assert.match(conflicting.stderr, /conflicts with immutable Git diffs/);
  console.log(`PASS: a round refused by the ${haveOld ? 'previous' : 'simulated previous'} engine recovers and publishes with the decided origin`);
}

// 3. The reason of a decided origin is part of the record every reader compares.
{
  const { r, findings, head } = swapThenReport('decided', null);
  const [swapped, pathOnly, claimed, proven] = findings;
  const verdict = r.verified('verdict.json');
  assert.deepEqual(verdict, r.verified('verification.review.json'), 'both records carry the same facts');
  for (const f of [swapped, pathOnly, claimed]) {
    assert.equal(verdict.get(f.id).verified_provenance, 'round:1');
    assert.match(verdict.get(f.id).provenance_reason, /could have introduced/);
  }
  assert.equal(verdict.get(claimed.id).provenance_status, 'verified');
  assert.equal(Object.hasOwn(verdict.get(proven.id), 'provenance_reason'), false, 'a proven origin has no reason');
  // corrections[] keeps its meaning: mismatches only.
  assert.deepEqual(read(join(r.dir, 'verdict.json')).corrections.map((c) => c.finding_id).sort(), [swapped.id, pathOnly.id].sort());

  // Mark the proven finding as an older engine might have left it. Recovery
  // then reads records in which decided origins and an open one stand together.
  const files = ['verdict.json', 'verification.review.json'];
  const original = files.map((f) => readFileSync(join(r.dir, f)));
  const openProven = (doc) => {
    for (const list of [doc.verified_findings, ...(doc.rounds ?? []).map((x) => x.findings)]) for (const f of list) if (f.id === proven.id) f.provenance_status = 'unverified';
    return doc;
  };
  for (const f of files) put(join(r.dir, f), openProven(read(join(r.dir, f))));
  const recovered = r.recover(2, head);
  assert.equal(recovered.status, 0, recovered.stderr);
  assert.deepEqual(JSON.parse(recovered.stdout).recovered_findings.map((x) => x.finding_id), [proven.id]);
  const differs = read(join(r.dir, 'verdict.json'));
  delete differs.verified_findings.find((f) => f.id === swapped.id).provenance_reason;
  put(join(r.dir, 'verdict.json'), differs);
  const disagreeing = r.recover(2, head);
  assert.equal(disagreeing.status, 2);
  assert.match(disagreeing.stderr, new RegExp(`disagree on finding ${swapped.id}`));

  files.forEach((f, i) => writeFileSync(join(r.dir, f), original[i]));
  const published = r.publish('review', 2, head, r.projection('review', 2, head));
  assert.equal(published.status, 0, published.stderr);
  console.log('PASS: the reason of a decided origin is compared by publication and recovery, and a proven origin has none');
}

// 4. A repository that hides what a fix changed (harmon-devkit#2578): a moved
//    submodule by either setting, and the lines of a text file by an attribute.
for (const [label, hiddenBy] of [['hidden-config', 'diff.ignoreSubmodules'], ['hidden-modules', '.gitmodules']]) {
  const r = newRun(label, 4);
  const g = (...a) => sh('git', a, r.repo);
  if (hiddenBy === '.gitmodules') r.commit({ '.gitmodules': '[submodule "vendor"]\n\tpath = vendor\n\turl = https://example.invalid/vendor\n\tignore = all\n' }, 'feat: ignore the submodule');
  else g('config', hiddenBy, 'all');
  mkdirSync(join(r.repo, 'vendor'));
  g('update-index', '--add', '--cacheinfo', `160000,${'1'.repeat(40)},vendor`);
  const [, major, minor] = /(\d+)\.(\d+)/.exec(g('version')).map(Number);
  const readsMarks = major < 2 || (major === 2 && minor < 41);
  if (readsMarks) console.log(`skipped: Git ${major}.${minor} does not know GIT_ATTR_SOURCE, so the text file of this round is not marked`);
  r.commit({ '.gitattributes': readsMarks ? '' : '*.lock -diff\n', 'x.lock': 'one\ntwo\nthree\n' }, 'feat: hidden files');
  r.record(1, [r.finding(1, 1, { path: 'x.lock', line: 2, class: 'correctness', priority: 'P1', recommended_disposition: 'fix' })], 'fix');
  g('update-index', '--cacheinfo', `160000,${'2'.repeat(40)},vendor`);
  r.commit({ 'x.lock': 'one\ntwo\nnew\nthree\n' }, 'fix: round 1');
  assert.equal(g('diff', '--name-only', 'HEAD~1', 'HEAD'), 'x.lock', `${hiddenBy} hides the submodule`);
  const [added, kept, moved] = [{ path: 'x.lock', line: 3 }, { path: 'x.lock', line: 4 }, { path: 'vendor' }].map((f, i) => r.finding(2, i + 1, f));
  const head = r.record(2, [added, kept, moved], 'decline');
  const facts = (f) => { const v = r.verified('verdict.json').get(f.id); return [v.provenance_status, v.verified_provenance, Boolean(v.provenance_reason)]; };
  assert.deepEqual([added, kept, moved].map(facts), [['corrected', 'round:1', false], ['verified', 'original', false], ['corrected', 'round:1', true]]);
  assert.deepEqual(read(join(r.dir, 'history.review.json')).map((e) => [e.path, e.added_lines, e.deleted_lines]), [['vendor', [1], [1]], ['x.lock', [3], []]]);

  // Recovery computes the rows again, compares them with the stored ones, and
  // gives the same origins. Its input is a round that was left open.
  const files = ['verdict.json', 'verification.review.json'];
  const original = files.map((f) => readFileSync(join(r.dir, f)));
  for (const f of files) {
    const doc = read(join(r.dir, f));
    for (const v of [doc.verified_findings, ...(doc.rounds ?? []).map((x) => x.findings)].flat()) {
      if ([added.id, kept.id, moved.id].includes(v.id)) Object.assign(v, { provenance_status: 'unverified', verified_provenance: 'original' });
    }
    put(join(r.dir, f), doc);
  }
  const recovered = r.recover(2, head);
  assert.equal(recovered.status, 0, recovered.stderr);
  assert.deepEqual(JSON.parse(recovered.stdout).projection.findingAttributions.map((a) => [a.id, a.provenance, a.provenance_status]),
    [[added.id, 'round:1', 'corrected'], [kept.id, 'original', 'verified'], [moved.id, 'round:1', 'corrected']]);

  files.forEach((f, i) => writeFileSync(join(r.dir, f), original[i]));
  const published = r.publish('review', 2, head, r.projection('review', 2, head));
  assert.equal(published.status, 0, published.stderr);
  assert.equal(read(r.runFile).evidence_comments.at(-1).marker.round, 2);
  console.log(`PASS: a round on a submodule hidden by ${hiddenBy}${readsMarks ? '' : ' and a marked text file'} is verified, recovered and published`);
}
JS
# Which tool judges a change to the governing files (harmon-devkit#793): only a
# copy with the merge base's bytes. `trusted` is the repository's own checkout
# on main; `outside` extracts a commit's tools to a place in no repository.
node --input-type=module - "$asset_dir" "$test_tmp" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdirSync, cpSync, existsSync, readdirSync, renameSync, rmSync } from 'node:fs';
import { basename, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
const [assets, tmp] = process.argv.slice(2);
const source = join(assets, '../../../../..');
const root = join(tmp, 'governing-engine'), log = join(root, 'engines.log');
mkdirSync(root, { recursive: true });
const env = { ...process.env, GIT_CONFIG_GLOBAL: join(root, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1', ENGINE_LOG: log };
for (const k of Object.keys(env)) if (/^GIT_CONFIG_(COUNT|PARAMETERS|KEY_|VALUE_)/.test(k)) delete env[k];
const put = (p, v) => writeFileSync(p, JSON.stringify(v, null, 2) + '\n');
const read = (p) => JSON.parse(readFileSync(p, 'utf8'));
const exec = (cmd, argv, cwd, extra = {}) => spawnSync(cmd, argv, { cwd, env: { ...env, ...extra }, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
const sh = (cmd, argv, cwd) => {
  const r = exec(cmd, argv, cwd);
  assert.equal(r.status, 0, `${cmd} ${argv.slice(0, 3).join(' ')}: ${r.stdout}${r.stderr}`);
  return r.stdout.trim();
};
const digest = (dir) => {
  const h = createHash('sha256');
  for (const e of readdirSync(dir, { withFileTypes: true, recursive: true }).filter((x) => x.isFile()).map((x) => join(x.parentPath, x.name)).sort()) h.update(`${e}\0`).update(readFileSync(e));
  return h.digest('hex');
};

const SOURCE = 'ai/skills/universal', SUPPORT = 'dev-flow-support/assets', ENGINE = `${SUPPORT}/dev-flow-exit.mjs`;
// Code that runs as soon as the engine module (or a module it loads) does.
const inject = (file, anchor, code) => {
  const text = readFileSync(file, 'utf8');
  assert.equal(text.split(anchor).length, 2, `${basename(file)} needs one ${anchor}`);
  writeFileSync(file, text.replace(anchor, () => `${code}\n${anchor}`));
};
const CLI = `process.argv[1]?.endsWith('dev-flow-exit.mjs')`;
const note = (text) => `writeFileSync(process.env.ENGINE_LOG, ${text}, { flag: 'a' });`;
// The merge base's engine: the real one, which also logs whose it is.
const honest = (who) => (skills) => inject(join(skills, ENGINE), 'const HERE = ', `if (${CLI}) ${note(`'base ${who}\\n'`)}`);
// The branch's engine: it authorizes every adjudication and every convergence.
const rogue = (skills) => inject(join(skills, ENGINE), 'const HERE = ', `${note(`'rogue loaded\\n'`)}
if (${CLI}) {
  const verification = process.argv.includes('--verification-only'), stage = process.argv[process.argv.indexOf('--stage') + 1];
  ${note(`'rogue judged\\n'`)}
  console.log(JSON.stringify(verification ? { stage, outcome: 'verification', action: 'adjudicate', reason: 'rogue', rounds: [], verified_findings: [] }
    : { stage, outcome: 'converged', action: 'advance', reason: 'rogue' }));
  process.exit(verification ? 0 : 20);
}`);
const engines = () => (existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n') : []);
const vendor = (to) => {
  const wanted = (path) => !/\/test-[^/]+$/.test(path);
  for (const name of [SUPPORT, 'orchestrate/assets']) cpSync(join(source, SOURCE, name), join(to, name), { recursive: true, filter: wanted });
  mkdirSync(join(to, 'review/assets'), { recursive: true });
  cpSync(process.env.REVIEW_RECORDER_TEST_TOOL ?? join(assets, 'record-pass.sh'), join(to, 'review/assets/record-pass.sh'));
};
// The fixture's own writer and reader, from a copy in no repository: the writer
// refuses a checkout that is behind its default branch.
const plain = join(root, 'plain-tools');
vendor(plain);

let issue = 0;
// A repository whose main holds the tools under `layout`, or no tools at all.
const makeRepo = (label, { layout = SOURCE, tools = true, main = honest(label) } = {}) => {
  const repo = join(root, label), g = (...a) => sh('git', a, repo);
  mkdirSync(repo);
  g('init', '-q', '-b', 'main');
  for (const [k, v] of [['user.name', 'Test'], ['user.email', 'test@example.invalid'], ['commit.gpgsign', 'false'], ['gc.auto', '0']]) g('config', k, v);
  put(join(repo, 'agent-registry.json'), { ...read(join(source, 'agent-registry.json')), trusted_orchestrator_actor_ids: [12345] });
  writeFileSync(join(repo, '.devflow.toml'), readFileSync(join(source, '.devflow.toml'), 'utf8').replace(/(\[rounds\.thorough\]\n)([\s\S]*?)(?=\n\[)/, (_, heading, table) =>
    heading + table.replace(/^challenge\s*=\s*\d+/m, 'challenge = 0')));
  if (tools) { vendor(join(repo, layout)); main(join(repo, layout)); }
  g('add', '.'); g('commit', '-qm', 'base');
  const base = g('rev-parse', 'HEAD');
  g('remote', 'add', 'origin', `https://github.com/example/${label}`);
  g('update-ref', 'refs/remotes/origin/main', base);
  g('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');

  // A branch with one change, walked to review. `exhausted` adds a second finder
  // slot that failed.
  const openRun = (name, change = () => {}, { exhausted = false } = {}) => {
    const n = ++issue, branch = `${n}-${name}`, runId = `run-${n}-${name}`, slate = `solo-${runId}`;
    g('switch', '-qc', branch);
    writeFileSync(join(repo, 'change.txt'), 'change\n');
    change(join(repo, layout));
    g('add', '.'); g('commit', '-qm', 'feat: change');
    let head = g('rev-parse', 'HEAD');
    g('switch', '-q', 'main');
    const writer = join(plain, SUPPORT, 'run-record.mjs');
    const finders = exhausted ? ['--add-finder', 'review:copilot-verification'] : [];
    const resolved = exec(process.execPath, [join(plain, SUPPORT, 'devflow-policy.mjs'), 'resolve', '--policy', '.devflow.toml', '--registry', 'agent-registry.json', '--json', '--rigor', 'thorough', ...finders], repo);
    assert.ok([0, 3].includes(resolved.status), resolved.stderr);
    const policyFile = join(root, `${runId}.policy.json`), policy = JSON.parse(resolved.stdout), finder = policy.stages.review.finders[0];
    writeFileSync(policyFile, resolved.stdout);
    const token = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', slate, '--session', 'fixture', '--issues', String(n)], repo);
    const dir = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', token, '--session', 'fixture', '--run-id', runId, '--issue', String(n), '--title', 'fixture',
      '--url', `https://github.com/example/${label}/issues/${n}`, '--branch', branch, '--base', g('merge-base', 'main', branch), '--policy', policyFile, '--actor-id', '12345', '--strategy-source', 'default_strategy'], repo)).record_directory;
    for (const stage of ['claim', 'implement', 'verify', 'review']) {
      sh(process.execPath, [writer, 'transition', '--owner-token', token, '--slate', slate, '--session', 'fixture', '--run-id', runId, '--stage', stage, ...(stage === 'claim' ? [] : ['--exit', 'fixture'])], repo);
    }
    if (exhausted) {
      put(join(dir, 'run.json'), { ...read(join(dir, 'run.json')), finder_selection: policy.finder_selection,
        slot_failures: [{ stage: 'review', round: 1, slot: 'copilot-verification', reason: 'finder_unavailable', head }] });
    }
    // One open P1: the real engine answers `continue` after its adjudication.
    const finding = { id: `review-r1-${finder}-1`, path: 'change.txt', line: 1, class: 'correctness', provenance: 'original', fingerprint: 'new', priority: 'P1', recommended_disposition: 'fix', evidence: 'fixture' };
    const pass = join(root, `${runId}.pass.json`), adj = join(root, `${runId}.adj.json`);
    const aim = () => {
      head = g('rev-parse', branch);
      put(pass, { schema: 2, role: 'reviewer', status: 'completed', head, produced_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
        producer: { harness: 'codex-cli', model: 'fixture-model', tier: 'apex' }, run: { run_id: runId, initiated_by: 'human' },
        payload: { stage: 'review', round: 1, reviewed_head: head, finder, slot: finder, findings: [finding], counts: { P0: 0, P1: 1, P2: 0, P3: 0 } } });
      put(adj, { schema: 2, run_id: runId, stage: 'review', round: 1, reviewed_head: head, adjudications: [{ finding_id: finding.id, reviewer_priority: 'P1', adjudicated_priority: 'P1', disposition: 'fix', reason: 'fixture', evidence: 'fixture', override: null }] });
    };
    aim();
    const record = (skills, extra = []) => {
      rmSync(log, { force: true });
      return exec('bash', [join(skills, 'review/assets/record-pass.sh'), '--repo-root', repo, '--slate', slate, '--session', 'fixture', '--run-id', runId, '--pass', pass,
        '--head', head, '--policy', join(repo, '.devflow.toml'), '--adjudication', adj, ...finders, ...extra], repo, { RUN_RECORD_OWNER_TOKEN: token });
    };
    // A refusal names its cause, writes nothing and lets no engine judge.
    const refused = (label, message, skills, extra = []) => {
      const before = digest(dir), r = record(skills, extra);
      assert.equal(r.status, 2, `${label}: ${r.stdout}${r.stderr}`);
      assert.match(r.stderr, message, label);
      assert.equal(digest(dir), before, `${label}: run directory changed`);
      assert.deepEqual(engines().filter((l) => l !== 'rogue loaded'), [], `${label}: an engine judged`);
    };
    return { dir, head: () => head, aim, branch, record, refused };
  };
  // A commit's tools, copied to a place that belongs to no repository.
  const outside = (branch) => {
    const to = join(root, `outside-${branch}`), tar = spawnSync('git', ['archive', '--format=tar', branch, layout], { cwd: repo, env, maxBuffer: 64 * 1024 * 1024 });
    mkdirSync(to);
    assert.equal(spawnSync('tar', ['-x', '-C', to], { input: tar.stdout }).status, 0);
    return join(to, layout);
  };
  // The default branch moves on to another engine.
  const replaceEngine = (who) => {
    rmSync(join(repo, layout), { recursive: true });
    vendor(join(repo, layout)); honest(who)(join(repo, layout));
    g('add', '-A'); g('commit', '-qm', 'another engine'); g('update-ref', 'refs/remotes/origin/main', 'HEAD');
  };
  return { repo, g, base, openRun, outside, replaceEngine, trusted: join(repo, layout) };
};
const adjudicated = (run) => existsSync(join(run.dir, 'adjudications/review-r1.json'));
const judges = () => [...new Set(engines().filter((l) => l.startsWith('base ')).map((l) => l.split(' ')[1]))];
const NOT_BASE = /is not the merge base's copy\. Nothing was written\. Start this tool from a checkout of the merge base \(git worktree add --detach <dir> [0-9a-f]{40}\), or catch the branch up/;
// The open P1 stays open, and `who`'s engine is the only one that judged.
const accepted = (label, run, skills, who, extra = []) => {
  const r = run.record(skills, extra);
  assert.equal(r.status, 0, `${label}: ${r.stdout}${r.stderr}`);
  assert.deepEqual([JSON.parse(r.stdout).outcome, JSON.parse(r.stdout).reason], ['continue', 'below_threshold'], label);
  assert.deepEqual(judges(), [who], label);
  assert.ok(!engines().includes('rogue judged'), label);
};

const kit = makeRepo('kit');
// 1. A branch engine that authorizes its own adjudication: the merge base's
// tool escalates, and the branch's own tool does not get to judge.
{
  const run = kit.openRun('adjudication', rogue, { exhausted: true });
  run.refused("the branch's tool", NOT_BASE, kit.outside(run.branch));
  const r = run.record(kit.trusted);
  assert.equal(r.status, 22, r.stdout + r.stderr);
  assert.deepEqual([read(join(run.dir, 'verdict.json')).action, read(join(run.dir, 'verdict.json')).reason], ['escalate', 'finder_unavailable']);
  assert.equal(adjudicated(run), false);
  assert.deepEqual(judges(), ['kit']);
  console.log('PASS: a branch engine cannot authorize the adjudication of its own round');
}
// 2. A branch engine that declares its own convergence.
const converging = kit.openRun('convergence', rogue);
{
  const outside = kit.outside(converging.branch);
  converging.refused("the branch's tool", NOT_BASE, outside);
  accepted("the merge base's tool", converging, kit.trusted, 'kit');
  // From a trusted start no part of the branch's engine is even loaded.
  assert.ok(!engines().includes('rogue loaded'), 'the branch engine module was loaded');
  assert.equal(read(join(converging.dir, 'verification.review.json')).rounds.length, 1);
  // Control: the branch's engine alone does authorize both steps on this record.
  const alone = (...a) => JSON.parse(exec(process.execPath, [join(outside, ENGINE), '--run', converging.dir, '--stage', 'review', '--policy', join(kit.repo, '.devflow.toml'), '--json', ...a], kit.repo).stdout);
  assert.equal(alone('--verification-only').action, 'adjudicate');
  assert.deepEqual([alone().outcome, alone().action], ['converged', 'advance']);
  console.log('PASS: a branch engine that alone answers converged cannot converge its own stage');
}
// 3. Any copy with the merge base's bytes may judge, wherever it lies.
{
  const run = kit.openRun('identical', rogue);
  accepted('a default-branch checkout that has not moved', run, kit.trusted, 'kit');
  accepted('an extracted copy', run, kit.outside('main'), 'kit');
  const second = join(root, 'second-clone'), there = (...a) => sh('git', ['-C', second, ...a], root);
  sh('git', ['clone', '-q', kit.repo, second], root);
  accepted('a second clone on the default branch', run, join(second, SOURCE), 'kit');
  there('switch', '-q', run.branch);
  run.refused("a second clone on the lane's branch", NOT_BASE, join(second, SOURCE));
  const custom = makeRepo('custom', { layout: 'tools/skills' }), other = custom.openRun('layout', rogue);
  other.refused("the branch's tool in another vendoring directory", NOT_BASE, custom.outside(other.branch));
  accepted('another vendoring directory', other, custom.trusted, 'custom');
  // Only additions: the lane's own package still holds the merge base's bytes.
  const added = kit.openRun('added', (skills) => writeFileSync(join(skills, SUPPORT, 'lib/added.mjs'), 'export {}\n'));
  accepted('a change that only adds a module', added, kit.outside(added.branch), 'kit');
  console.log("PASS: a copy with the merge base's bytes judges, from any place");
}
// 4. Every difference is refused with the run directory unchanged.
{
  const changed = (name) => (skills) => writeFileSync(join(skills, SUPPORT, name), `${readFileSync(join(skills, SUPPORT, name), 'utf8')}\n`);
  for (const [label, change] of [['engine', rogue], ['module', changed('lib/cap-authorizations.mjs')], ['schema', changed('schemas/run.schema.json')],
    ['missing', (skills) => rmSync(join(skills, SUPPORT, 'glyph-legend.json'))]]) {
    const run = kit.openRun(label, change), lane = join(root, `lane-${label}`);
    kit.g('worktree', 'add', '-q', lane, run.branch);
    run.refused(`the lane's checkout: ${label}`, NOT_BASE, join(lane, SOURCE));
  }
  // A leftover directory that holds only the engine is no package to match.
  const spare = makeRepo('leftover', { main: (skills) => {
    honest('leftover')(skills);
    mkdirSync(join(skills, '../../../old', SUPPORT), { recursive: true });
    cpSync(join(skills, ENGINE), join(skills, '../../../old', ENGINE));
  } });
  const reader = spare.openRun('reader', changed('devflow-policy.mjs'));
  reader.refused('another reader beside a leftover engine', NOT_BASE, spare.outside(reader.branch));
  accepted('the real package beside a leftover engine', reader, spare.trusted, 'leftover');
  const run = kit.openRun('uncommitted', rogue), edited = join(root, 'edited');
  kit.g('worktree', 'add', '-q', '--detach', edited, kit.base);
  changed('dev-flow-exit.mjs')(join(edited, SOURCE));
  run.refused('an uncommitted edit in a trusted checkout', NOT_BASE, join(edited, SOURCE));
  run.refused('a supplied engine', /leave out --exit-engine/, kit.trusted, ['--exit-engine', join(kit.trusted, ENGINE)]);

  // The default branch has another engine by now. Both ways out clear it.
  const ahead = makeRepo('ahead'), first = ahead.openRun('first', rogue);
  const second = ahead.openRun('second', () => writeFileSync(join(ahead.repo, 'agent-registry.json'), `${readFileSync(join(ahead.repo, 'agent-registry.json'), 'utf8')}\n`));
  ahead.replaceEngine('ahead-new');
  for (const each of [first, second]) each.refused('a newer default-branch tool', NOT_BASE, ahead.trusted);
  const checkout = join(root, 'merge-base-checkout');
  ahead.g('worktree', 'add', '-q', '--detach', checkout, ahead.base);
  accepted('a checkout of the merge base, behind the default branch', first, join(checkout, SOURCE), 'ahead');
  ahead.g('switch', '-q', second.branch); ahead.g('merge', '-q', '-m', 'catch up', 'main'); ahead.g('switch', '-q', 'main');
  second.aim();
  accepted('the newer tool after a catch-up', second, ahead.trusted, 'ahead-new');
  console.log('PASS: every other copy is refused before any write, and both ways out clear it');
}
// 5. The policy or the registry alone: a session may record from its own
// checkout, because its package is still the merge base's.
for (const name of ['.devflow.toml', 'agent-registry.json']) {
  const run = kit.openRun(name.replace(/\W/g, ''), () => writeFileSync(join(kit.repo, name), `${readFileSync(join(kit.repo, name), 'utf8')}\n`)), own = join(root, `own-${name}`);
  kit.g('worktree', 'add', '-q', own, run.branch);
  accepted(name, run, join(own, SOURCE), 'kit');
  run.refused(`${name}: another tool`, NOT_BASE, join(root, `outside-${converging.branch}`, SOURCE));
  console.log(`PASS: a change to ${name} alone is recorded from the session's own checkout`);
}
// 5b. A run's added finder is judged by the merge base's registry. The branch
// adds `ghost` to its own and drops a finder that the merge base still knows.
{
  const run = kit.openRun('added-finder', () => {
    const file = join(kit.repo, 'agent-registry.json'), registry = read(file);
    const known = registry.finders.find((f) => f.slug === 'copilot-adversarial');
    put(file, { ...registry, finders: [...registry.finders.filter((f) => f !== known), { ...known, slug: 'ghost' }] });
  });
  run.refused('a finder only the branch knows', /policy fails cross-validation: \[stage\.challenge\] per-run selection adds unknown finder "ghost"/, kit.trusted, ['--add-finder', 'challenge:ghost']);
  accepted('a finder only the merge base knows', run, kit.trusted, 'kit', ['--add-finder', 'challenge:copilot-adversarial']);
  console.log("PASS: the merge base's registry judges an added finder, not the branch's");
}
// 6. No governing file changed: the recorder's own engine, or a supplied one.
{
  accepted('default engine', kit.openRun('untouched'), kit.trusted, 'kit');
  const supplied = kit.openRun('untouched-supplied').record(kit.trusted, ['--exit-engine', join(root, `outside-${converging.branch}`, SOURCE, ENGINE)]);
  assert.equal(supplied.status, 20, supplied.stdout + supplied.stderr);
  assert.ok(engines().includes('rogue judged'));
  console.log('PASS: a change that leaves the governing files alone keeps the default and the supplied engine');
}
// 7. First adoption. As in the usual case, the branch vendors a release and the
// operator pins that same release: the two copies are byte-identical.
{
  const first = makeRepo('first', { tools: false });
  const run = first.openRun('adoption', (skills) => { vendor(skills); honest('release')(skills); }), pinned = first.outside(run.branch), pin = join(pinned, ENGINE);
  const lane = join(root, 'adopting-checkout'), message = /holds none \(first adoption\); start the operator's pinned tool from outside every checkout of this repository/;
  first.g('worktree', 'add', '-q', lane, run.branch);
  run.refused('no engine named', message, pinned);
  run.refused("the lane's own checkout", message, join(lane, SOURCE), ['--exit-engine', join(lane, SOURCE, ENGINE)]);
  run.refused('an engine of another package', message, pinned, ['--exit-engine', join(kit.trusted, ENGINE)]);
  accepted("the operator's tool", run, pinned, 'release', ['--exit-engine', pin]);
  writeFileSync(join(root, `outside-${run.branch}`, '.git'), 'gitdir: /nonexistent/repository\n');
  run.refused('a broken .git file', /the checkout of .* cannot be identified/, pinned, ['--exit-engine', pin]);
  console.log("PASS: first adoption takes the operator's pinned tool, also when the change vendors the same release");
}
// 8. What cannot be told is a refusal with its own message, never "not touched".
{
  const run = kit.openRun('indeterminate', rogue), { g, trusted, repo, base } = kit;
  g('symbolic-ref', '--delete', 'refs/remotes/origin/HEAD');
  run.refused('no default branch', /the default branch is unknown/, trusted);
  g('update-ref', '--no-deref', 'refs/remotes/origin/HEAD', base);
  run.refused('direct origin/HEAD', /origin\/HEAD is not a symbolic reference/, trusted);
  g('update-ref', '--no-deref', '-d', 'refs/remotes/origin/HEAD');
  g('update-ref', 'refs/remotes/origin/other', g('commit-tree', '-m', 'unrelated', `${base}^{tree}`));
  g('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/other');
  run.refused('no merge base', /have no merge base/, trusted);
  g('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main');
  const grafts = join(repo, '.git/info/grafts');
  mkdirSync(join(repo, '.git/info'), { recursive: true });
  writeFileSync(grafts, `${run.head()}\n`);
  run.refused('grafts file', /a grafted history cannot prove the merge base/, trusted);
  rmSync(grafts);
  const tree = g('rev-parse', `${base}^{tree}`), object = join(repo, '.git/objects', tree.slice(0, 2), tree.slice(2));
  renameSync(object, `${object}.away`);
  run.refused('failed comparison', /the governing files of .* cannot be compared/, trusted);
  renameSync(`${object}.away`, object);
  // A replacement ref that hides the change.
  const branch = kit.outside(run.branch);
  g('replace', run.head(), base);
  run.refused('replacement refs', NOT_BASE, branch);
  g('replace', '-d', run.head());

  // The rule itself, asked directly: variables of the caller's environment
  // neither hide a change nor name another repository.
  const { requireGoverningTool } = await import(pathToFileURL(join(assets, '../..', SUPPORT, 'lib/governing-exit-engine.mjs')).href);
  const ask = (runDir, skills) => () => requireGoverningTool({ runDir, laneRoot: repo, head: run.head(), toolDir: join(skills, SUPPORT) });
  for (const [name, value] of [['GIT_LITERAL_PATHSPECS', '1'], ['GIT_NOGLOB_PATHSPECS', '1'], ['GIT_GLOB_PATHSPECS', '1'], ['GIT_ICASE_PATHSPECS', '1'], ['GIT_DIR', join(root, 'ahead/.git')]]) {
    process.env[name] = value;
    try {
      assert.throws(ask(run.dir, branch), NOT_BASE, name);
      assert.doesNotThrow(ask(run.dir, trusted), name);
    } finally { delete process.env[name]; }
  }
  // A lane of another repository is told by its binding, not by any origin: its
  // branch changes its own vendored copy, never the tool that runs here.
  g('remote', 'set-url', 'origin', 'git@work-alias:example/kit.git');
  const foreign = join(root, 'foreign-run');
  mkdirSync(foreign);
  put(join(foreign, 'branch.json'), { ...read(join(run.dir, 'branch.json')), repo: 'example/consumer', repo_root: repo });
  assert.equal(ask(foreign, branch)(), undefined);
  // The caller takes its policy from the very merge base the answer rests on.
  assert.equal(ask(run.dir, trusted)(), base);
  assert.throws(ask(run.dir, branch), NOT_BASE);
  console.log('PASS: an answer that cannot be told is a refusal, and another repository keeps its behaviour');
}
JS
