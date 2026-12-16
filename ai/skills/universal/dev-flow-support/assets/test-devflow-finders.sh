#!/usr/bin/env bash
# Independent reviewer fixtures; no mutations to the blob-pinned conformance corpus.
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(git -C "$asset_dir" rev-parse --show-toplevel)"
reader="${1:-$asset_dir/devflow-policy.mjs}"
node --input-type=module - "$reader" "$repo/ai/schemas/fixtures/devflow-finders" "$repo" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { createHash } from 'node:crypto';
const { readBranchPolicy, resolvePolicy, resolveStagePolicy, requireStageResolution, PolicyError, validateResolvedPolicy, crossValidate, crossValidateV3Finders } =
  await import(pathToFileURL(process.argv[2]));
const fixture = process.argv[3];
const root = process.argv[4];
const { createSchemaValidator } = await import(pathToFileURL(`${root}/ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs`));
const { validateJsonSchema } = await import(pathToFileURL(`${root}/ai/skills/universal/breakdown/assets/validate-json-schema.mjs`));
const schema = JSON.parse(readFileSync(`${root}/agent-registry.schema.json`));
const catalog = JSON.parse(readFileSync(`${root}/agent-registry.json`));
const bySlug = new Map(catalog.finders.map((f) => [f.slug, f]));
const agent = {
  slug: 'agent-a', kind: 'agent', display_name: 'Agent A', stages: ['challenge'], role: 'challenger',
  trusted_actor_id: null, trusted_actor_login: null,
  result_schema: 'ai/schemas/result.challenger.schema.json', harness: 'codex-cli', family: 'gpt', prompt_file: 'prompts/a.md',
};
// The flat schema must stay readable by Breakdown's original subset validator.
const engine = createSchemaValidator(schema);
engine.assertSupportedSchema(schema);
for (const validate of [(value) => engine.validate(value, schema, '$registry'), (value) => validateJsonSchema(value, schema)]) {
  assert.deepEqual(validate(catalog), []);
  assert.deepEqual(validate({...catalog, finders: [...catalog.finders, agent]}), []);
  for (const kind of [undefined, null, 'other']) {
    const invalid = {...agent, kind};
    if (kind === undefined) delete invalid.kind;
    assert.ok(validate({...catalog, finders: [invalid]}).length, `invalid kind: ${kind}`);
  }
}
console.log('devflow-finders: both registry readers accept the flat schema and require a known kind');
const doc = readBranchPolicy(`${fixture}/policy.toml`);
const override = JSON.parse(readFileSync(`${fixture}/operator.json`, 'utf8'));
const repo = resolvePolicy(doc);
const targets = new Set(Object.values(repo.gates));
assert.deepEqual(crossValidate(repo, catalog, targets), []);
// Exercise each migrated command and collection profile in both list positions.
const migrated = [];
for (const tool of ['codex', 'coderabbit', 'copilot']) {
  for (const [suffix, stage] of [['adversarial', 'challenge'], ['verification', 'review']]) {
    const finder = bySlug.get(`${tool}-${suffix}`);
    assert.equal(finder.kind, 'cli');
    assert.equal(finder.trusted_actor_id, null);
    assert.equal(finder.trusted_actor_login, null);
    assert.equal(finder.invocation.target, `${stage}:${tool}`);
    assert.equal(finder.normalizer, 'role-agent');
    assert.equal(finder.raw_shape, 'labelled-text');
    migrated.push([finder, stage]);
  }
}
const reviewRequest = (login) => `@${login} review`;
for (const [slug, actor, trigger, verdict] of [
  ['codex-cloud', '199175422', reviewRequest('codex'), 'clean-sentence'],
  ['claude', '295644852', reviewRequest('claude'), 'clean-sentence'],
  ['greptile', '165735046', '@greptileai', 'inline-comment-count'],
  ['coderabbit-cloud', '136622811', '@coderabbitai full review', 'actionable-count'],
  ['copilot-cloud', '175728472', 'copilot-pull-request-reviewer[bot]', 'inline-comment-count'],
  ['gemini', '176961590', '/gemini review', 'inline-comment-count'],
]) {
  const finder = bySlug.get(slug);
  assert.equal(finder.kind, 'pr');
  assert.equal(finder.trusted_actor_id, actor);
  assert.equal(finder.collection.trigger.body ?? finder.collection.trigger.reviewer_login, trigger);
  assert.equal(finder.collection.terminal_signals.verdict_mode, verdict);
  migrated.push([finder, 'integration']);
}
for (const [finder, stage] of [...migrated, [agent, 'challenge']]) {
  for (const key of ['finders', 'finder_fallbacks']) {
    const input = structuredClone(repo);
    const registry = {...catalog, finders: [...catalog.finders, agent]};
    input.stages[stage][key] = [finder.slug];
    const prompts = new Set();
    assert.deepEqual(crossValidate(input, registry, targets, {governingInputs: prompts}), []);
    assert.deepEqual([...prompts], finder === agent ? [agent.prompt_file] : []);
    const wrong = stage === 'integration' ? 'challenge' : 'integration';
    // Make the old stages restriction permissive to isolate the kind check.
    const bad = {...finder, slug: 'bad', stages: [wrong]};
    registry.finders.push(bad);
    input.stages[wrong][key] = [bad.slug];
    assert.match(crossValidate(input, registry, targets).join(), /whose kind .*cannot run here/);
    const v3Stage = wrong === 'integration' ? 'lane_pr' : wrong;
    assert.match(crossValidateV3Finders({stage: {[v3Stage]: {[key]: [bad.slug]}}}, registry).join(), /whose kind .*cannot run here/);
  }
}
console.log('devflow-finders: all 12 legacy profiles and agent primary/fallback kind restrictions passed');
const entries = repo.stages.integration.finder;
assert.deepEqual(repo.stages.integration.finders, ['codex-cloud', 'claude', 'greptile', 'coderabbit-cloud', 'gemini']);
assert.equal(entries[0].gates, true);
assert.equal(entries[0].completion.actor_id, 199175422);
assert.equal(entries[1].budget, 2);
assert.equal(entries[1].rounds, 2);
assert.equal(entries[2].budget, 1);
assert.equal(entries[2].rounds, 1);
assert.equal(entries[3].budget, 3);
assert.deepEqual(entries[3].rounds, {full: [1], incremental: [2, 3]});
assert.equal(entries[3].trigger_incremental, 'coderabbit incremental');
assert.equal(entries[3].carry, 'identity-or-incremental');
assert.equal(Object.hasOwn(entries[4], 'budget'), false);
assert.equal(entries[4].completion.kind, 'workflow');
validateResolvedPolicy(repo);
const pr = resolvePolicy(doc, {runId: 'fixture-run', finderOverrides: override});
for (const [i, entry] of pr.stages.integration.finder.entries()) {
  assert.equal(entry.budget, override.finders[i].budget);
  assert.equal(entry.gates, !entries[i].gates);
  assert.equal(entry.trigger, entries[i].trigger);
  assert.deepEqual(entry.completion, entries[i].completion);
}
assert.deepEqual(pr.finder_overrides, {...override,
  instruction_sha256: createHash('sha256').update(override.instruction).digest('hex')});
assert.equal(pr.run_id, 'fixture-run');
assert.throws(() => resolvePolicy(doc, {runId: 'another-run', finderOverrides: override}), /run_id must match/);
assert.throws(() => resolvePolicy(doc, {finderOverrides: override}), /run_id must match/);
const stripped = structuredClone(pr);
delete stripped.finder_overrides;
assert.throws(() => validateResolvedPolicy(stripped), /must disclose every difference/);
const incomplete = structuredClone(pr);
incomplete.finder_overrides.finders.pop();
assert.throws(() => validateResolvedPolicy(incomplete), /must disclose every difference/);
const changedHash = structuredClone(pr);
changedHash.finder_overrides.instruction += ' edited';
assert.throws(() => validateResolvedPolicy(changedHash), /instruction_sha256/);
const wrongRun = structuredClone(pr);
wrongRun.run_id = 'another-run';
assert.throws(() => validateResolvedPolicy(wrongRun), /run_id must match/);
const noBaseline = structuredClone(pr);
delete noBaseline.finder_repository;
assert.throws(() => validateResolvedPolicy(noBaseline), /missing finder_repository/);
const fields = {trigger: 'operator full', trigger_incremental: 'operator incremental',
  rounds: {incremental: [4]}, completion: {kind: 'review', actor_id: 987}, carry: 'fresh'};
const changed = resolvePolicy(doc, {runId: 'fixture-run', finderOverrides: {...override, finders: [{id: 'coderabbit-cloud', ...fields}]}});
for (const [key, value] of Object.entries(fields)) assert.deepEqual(changed.stages.integration.finder[3][key], value);
validateResolvedPolicy(pr);
assert.equal(Object.hasOwn(doc.stage.integration.finder[4], 'budget'), false);
assert.equal(Object.hasOwn(repo.stages.integration.finder[4], 'budget'), false);
const legacy = structuredClone(doc);
delete legacy.stage.integration.finder;
legacy.stage.integration.finders = ['codex-cloud'];
assert.deepEqual(resolvePolicy(legacy).stages.integration, {
  finders: ['codex-cloud'], finder_fallbacks: [], pool: null, review_trigger: 'after-ci',
});
// A new branch cannot replace the governing merge-base reviewer settings.
const branch = structuredClone(doc);
branch.stage.integration.finder[1].budget = 99;
assert.equal(resolvePolicy(branch, {mergeBaseDoc: doc}).stages.integration.finder[1].budget, 2);
assert.equal(resolvePolicy(branch, {mergeBaseDoc: doc, runId: 'fixture-run', finderOverrides: override}).stages.integration.finder[1].budget, 3);
for (const patch of [
  {budget: -1}, {budget: 1.5}, {gates: 'false'}, {carry: 'maybe'}, {trigger: ''},
  {trigger_incremental: false}, {rounds: 0}, {rounds: {full: [1], incremental: [1]}},
  {rounds: {first: 2}}, {completion: {kind: 'review', actor_id: '123'}},
  {completion: {kind: 'unknown', actor_id: 1}}, {typo: true},
]) {
  const invalid = structuredClone(doc);
  Object.assign(invalid.stage.integration.finder[0], patch);
  assert.throws(() => resolvePolicy(invalid));
}
// Each kind rejects both missing required fields and fields from other kinds.
for (const [kind, required, foreign] of [
  ['review', {actor_id: 1}, {body: 'foreign'}],
  ['comment', {actor_id: 1, body: 'done'}, {reaction: '+1'}],
  ['reaction', {actor_id: 1, reaction: '+1'}, {workflow: 'foreign'}],
  ['workflow', {actor_id: 1, workflow: 'review', conclusion: 'success'}, {body: 'foreign'}],
]) {
  for (const missing of Object.keys(required)) {
    const invalid = structuredClone(doc);
    invalid.stage.integration.finder[0].completion = {kind, ...required};
    delete invalid.stage.integration.finder[0].completion[missing];
    assert.throws(() => resolvePolicy(invalid), new RegExp(`completion.${kind} requires ${missing}`));
  }
  const invalid = structuredClone(doc);
  invalid.stage.integration.finder[0].completion = {kind, ...required, ...foreign};
  assert.throws(() => resolvePolicy(invalid), /unsupported/);
}
for (const [patch, error] of [
  [{budget: 0, gates: true}, /gates=true contradicts budget=0/],
  [{rounds: {incremental: [1]}}, /requires trigger_incremental/],
  [{carry: 'identity-or-incremental'}, /requires trigger_incremental/],
  [{budget: 1, rounds: 2}, /budget is below the declared rounds/],
  [{budget: 1, rounds: {full: [1], incremental: [2]}, trigger_incremental: 'incremental'}, /budget is below the declared rounds/],
  [{rounds: {unexpected: [1]}}, /rounds has invalid keys/],
  [{rounds: {}}, /rounds must name/],
  [{completion: {kind: 'review', actor_id: 1, unexpected: 'value'}}, /completion.review has invalid keys/],
]) {
  const invalid = structuredClone(doc);
  Object.assign(invalid.stage.integration.finder[0], patch);
  assert.throws(() => resolvePolicy(invalid), error);
}
assert.throws(() => resolvePolicy(doc, {runId: 'fixture-run', finderOverrides: {...override, finders: []}}), /finders must be a nonempty array/);
const disabled = structuredClone(doc);
Object.assign(disabled.stage.integration.finder[0], {gates: false, budget: 0});
assert.equal(resolvePolicy(disabled).stages.integration.finder[0].budget, 0);
assert.throws(() => resolvePolicy(doc, {runId: 'fixture-run', finderOverrides: {...override,
  finders: [{id: 'claude', budget: 1}]}}), /budget is below the declared rounds/);
const duplicate = structuredClone(doc);
duplicate.stage.integration.finder.push(duplicate.stage.integration.finder[0]);
assert.throws(() => resolvePolicy(duplicate), /duplicate/);
for (const invalid of [
  {...override, instruction: ''}, {...override, run_id: ''}, {...override, source: 'label'},
  {...override, finders: [{id: 'unknown', budget: 1}]},
  {...override, finders: [{id: 'claude', budget: -1}]},
]) assert.throws(() => resolvePolicy(doc, {runId: 'fixture-run', finderOverrides: invalid}));
// Schema v3 breadth (#2264). Slugs deliberately give no clue to family.
const v3 = readBranchPolicy(`${fixture}/../devflow-conformance/v3/base.toml`);
const available = {outside: 'extra', a: 'gpt', b: 'gemini', c: 'gemini', d: 'claude', e: 'gpt', r: 'claude'};
const evidence = {implementer_family: 'gpt', available};
const policy = structuredClone(v3);
policy.stage.challenge.finders = ['missing', 'a', 'b', 'c', 'd', 'e'];
policy.stage.review.finders = ['r'];
const resolve = (input, finderEvidence) => resolvePolicy(input, {acceptSchemaV3: true, finderEvidence});
for (const [count, expected] of [
  [1, ['b']], [2, ['b', 'd']], [3, ['b', 'd', 'a']], [5, ['b', 'd', 'a', 'c', 'e']],
]) {
  const input = structuredClone(policy);
  input.breadth.standard.challenge_finders = count;
  const result = resolve(input, evidence);
  assert.deepEqual(result.run.breadth.challenge_selected, {value: expected, source: 'derived'});
  assert.deepEqual(result.run.breadth.review_selected.value, ['r']);
  assert.ok(!result.exceptions.some((e) => e.code === 'finder-shortfall'));
}
for (const mode of [undefined, 'disclose', 'refuse']) {
  const input = structuredClone(policy);
  if (mode === undefined) delete input.breadth.on_shortfall;
  else input.breadth.on_shortfall = mode;
  input.breadth.standard.review_finders = 2;
  if (mode === 'refuse') {
    assert.throws(() => resolve(input, evidence), /stage.review.*finder shortfall/);
  } else {
    const result = resolve(input, evidence);
    assert.equal(result.run.breadth.on_shortfall.value, 'disclose');
    assert.deepEqual(result.run.breadth.review_selected.value, ['r']);
    const short = result.exceptions.filter((e) => e.code === 'finder-shortfall');
    assert.equal(short.length, 1);
    assert.deepEqual([short[0].stage, short[0].requested, short[0].selected], ['review', 2, ['r']]);
  }
  const noReview = {...evidence, available: {a: 'gpt'}};
  assert.throws(() => resolve(input, noReview), /stage.review.*finder unavailable/);
  const partial = structuredClone(input);
  partial.breadth.standard.challenge_finders = 2;
  assert.throws(() => resolve(partial, noReview), /stage.review.*finder unavailable/);
  assert.throws(() => resolve(input, {...evidence, available: {}}), /stage.challenge.*finder unavailable/);
  input.rounds.standard.review = 0;
  const disabledStage = resolve(input, noReview);
  assert.equal(disabledStage.run.breadth.review_selected, undefined);
  assert.deepEqual(disabledStage.run.breadth.challenge_selected.value, ['a']);
}
const unknown = resolve(policy);
assert.equal(unknown.run.breadth.challenge_selected, undefined);
assert.equal(unknown.indeterminate.filter((e) => e.includes('finder availability unknown')).length, 2);
for (const bad of [null, {}, {...evidence, available: []}, {...evidence, available: {b: true}}, {...evidence, implementer_family: ''}]) {
  assert.throws(() => resolve(policy, bad), /finderEvidence/);
}
const repeated = structuredClone(policy);
repeated.stage.review.finders = ['r', 'r'];
assert.throws(() => resolve(repeated, evidence), /distinct nonempty finder names/);
// Fallbacks can replace a failed slot at runtime, never increase the number
// of available primaries or displace one on family preference.
const fallback = structuredClone(policy);
fallback.stage.review.finder_fallbacks = ['outside'];
fallback.breadth.standard.review_finders = 2;
const short = resolve(fallback, evidence);
assert.deepEqual(short.run.breadth.review_selected.value, ['r']);
assert.ok(short.exceptions.some((e) => e.code === 'finder-shortfall' && e.stage === 'review'));
for (const mode of ['disclose', 'refuse']) {
  fallback.breadth.on_shortfall = mode;
  assert.throws(() => resolve(fallback, {...evidence, available: {a: 'gpt', outside: 'extra'}}), /stage.review.*finder unavailable/);
}
assert.throws(() => resolve(fallback, evidence), /stage.review.*1 usable of 2 requested/);
// Positive evidence cannot rescue an ineligible finder, even if its family
// would otherwise put it first. Check the selected IDs as well as errors.
const mixed = structuredClone(v3);
mixed.stage.challenge.finders = ['agent-a', 'codex-adversarial'];
mixed.stage.review.finders = ['codex-verification'];
mixed.breadth.standard.challenge_finders = 2;
const finderEvidence = {implementer_family: 'gpt', available: {
  'agent-a': 'claude', 'codex-adversarial': 'gpt', 'codex-verification': 'gpt',
}};
for (const [mutation, diagnostic] of [
  [{kind: 'pr'}, /whose kind/], [{role: 'reviewer'}, /cannot run here/],
  [{stages: ['review']}, /permits only/], [{surface: 'pr-cloud'}, /surface is pr-cloud/],
]) {
  const registryDoc = {...catalog, finders: [...catalog.finders, {...agent, ...mutation}]};
  const result = resolvePolicy(mixed, {acceptSchemaV3: true, finderEvidence, registryDoc});
  assert.match(result.cross_validation.errors.join(), diagnostic);
  assert.deepEqual(result.run.breadth.challenge_selected.value, ['codex-adversarial']);
  assert.deepEqual(result.exceptions.find((e) => e.code === 'finder-shortfall').selected, ['codex-adversarial']);
  const hardError = (e) => e.constructor === PolicyError && e.message === result.cross_validation.errors.join('; ');
  assert.throws(() => resolveStagePolicy(mixed, {registryDoc}), hardError);
  assert.throws(() => requireStageResolution(result), hardError);
}
const malformed = resolvePolicy(mixed, {acceptSchemaV3: true, finderEvidence, registryDoc: {finders: {}}});
assert.equal(malformed.run.breadth.challenge_selected, undefined);
assert.match(malformed.cross_validation.indeterminate.join(), /finders is not an array/);
assert.throws(() => resolvePolicy(mixed, {acceptSchemaV3: true, finderEvidence: {}, registryDoc: null}), /finderEvidence/);
// A malformed registry leaves eligibility unknown, but cannot increase the
// number of available primaries. An unrelated invalid fallback cannot turn a
// hard shortage into PolicyIndeterminate at stage entry either.
const shortage = structuredClone(mixed);
shortage.breadth.on_shortfall = 'refuse';
shortage.stage.challenge.finder_fallbacks = ['unknown-fallback'];
for (const registryDoc of [{finders: {}}, {...catalog, finders: [...catalog.finders, agent]}]) {
  for (const [available, message] of [
    [{}, /stage.challenge.*finder unavailable/],
    [{'codex-adversarial': 'gpt', 'codex-verification': 'gpt'}, /stage.challenge.*finder shortfall: 1 usable of 2 requested/],
  ]) {
    const opts = {acceptSchemaV3: true, registryDoc, finderEvidence: {...finderEvidence, available}};
    for (const read of [resolvePolicy, resolveStagePolicy]) {
      assert.throws(() => read(shortage, opts), (e) => e.constructor === PolicyError && message.test(e.message));
    }
  }
}
console.log('devflow-finders: v3 family preference, availability, shortfalls and disabled stages passed');
// Exercise the actual CLI, including the trust boundary to an older closure.
const scratch = mkdtempSync(`${tmpdir()}/devflow-finders.`);
try {
  // Exercise the authoring validator with the complete registry so that each
  // mutation reaches the same per-kind checks as a real registration.
  const validateFinder = (finder, status) => {
    const file = `${scratch}/finder-registry.json`;
    const others = catalog.finders.filter((entry) => entry.slug !== finder.slug);
    writeFileSync(file, JSON.stringify({...catalog, finders: [...others, finder]}));
    const result = spawnSync(process.execPath, [`${root}/scripts/validate-agent-registry.mjs`, file,
      `${root}/agent-registry.schema.json`], {encoding: 'utf8'});
    assert.equal(result.status, status, result.stderr || JSON.stringify(finder));
    if (status === 0) {
      // Apply lane-watch.sh's registry gate to the exact file the validator accepted.
      const gate = spawnSync('jq', ['-e', `
        (.finders | type) == "array"
        and all(.finders[];
          type == "object"
          and has("trusted_actor_id")
          and (.trusted_actor_id == null
            or ((.trusted_actor_id | type) == "string"
              and (.trusted_actor_id | test("^[0-9]+$")))))
      `, file], {encoding: 'utf8'});
      assert.equal(gate.status, 0, gate.stderr || `lane-watch rejected ${finder.slug}`);
    }
    return result.stderr;
  };
  const cliFinder = bySlug.get('codex-adversarial');
  const cloud = bySlug.get('codex-cloud');
  for (const [finder, fields] of [
    [agent, ['harness', 'family', 'prompt_file']],
    [cliFinder, ['normalizer', 'invocation', 'raw_shape', 'severity_map']],
    [cloud, ['collection', 'raw_shape', 'severity_map']],
  ]) {
    validateFinder(finder, 0);
    for (const field of ['trusted_actor_id', 'trusted_actor_login']) {
      const invalid = {...finder};
      delete invalid[field];
      assert.ok(validateFinder(invalid, 1).includes(`missing required property ${field}`), field);
      if (finder.kind === 'pr') validateFinder({...finder, [field]: null}, 1);
    }
    for (const field of fields) {
      const invalid = {...finder};
      delete invalid[field];
      const message = `finder ${finder.slug} (kind ${finder.kind}): missing ${field}`;
      assert.ok(validateFinder(invalid, 1).includes(message), message);
      validateFinder({...finder, [field]: null}, 1);
    }
  }
  assert.ok(validateFinder({...agent, role: null}, 1).includes('finder agent-a (kind agent): missing role'));
  const integrationCli = {...cliFinder, role: 'integrator', stages: ['integration'],
    result_schema: 'ai/schemas/result.integrator.schema.json'};
  assert.ok(validateFinder(integrationCli, 1).includes('role must be challenger or reviewer'));
  validateFinder({...integrationCli, role: null, result_schema: null}, 1);
  validateFinder({...cliFinder, invocation: {type: 'other', target: 'check'}}, 1);
  validateFinder({...cliFinder, invocation: {type: 'taskfile-target'}}, 1);
  for (const field of ['trigger', 'terminal_signals']) {
    const collection = {...cloud.collection};
    delete collection[field];
    validateFinder({...cloud, collection}, 1);
  }
  assert.ok(validateFinder({...cloud, surface: 'local-cli'}, 1).includes('finder codex-cloud (kind pr):'));
  console.log('devflow-finders: registry validation enforces the fields required by each kind');
  const runCli = (status, policyPath, ...extra) => {
    const result = spawnSync(process.execPath, [process.argv[2], 'resolve', '--policy', policyPath,
      '--task-targets', `${fixture}/../devflow-conformance/task-targets.json`,
      '--json', ...extra], {encoding: 'utf8'});
    assert.equal(result.status, status, result.stderr || result.stdout);
    return JSON.parse(result.stdout);
  };
  const run = (status, policyPath, ...extra) =>
    runCli(status, policyPath, '--registry', `${scratch}/candidate.json`, ...extra);
  const writeCatalog = (file, finder) => writeFileSync(`${scratch}/${file}.json`,
    JSON.stringify({...catalog, finders: [...catalog.finders, finder]}));
  writeCatalog('base', agent);
  writeCatalog('candidate', {...agent, prompt_file: 'branch.md'});
  const v2Path = `${fixture}/policy.toml`;
  const baseArgs = (file) => ['--merge-base-policy', file, '--merge-base-registry', `${scratch}/base.json`];
  const addedAgent = run(0, v2Path, ...baseArgs(v2Path), '--add-finder', 'challenge:agent-a');
  assert.deepEqual(addedAgent.governing_inputs, [agent.prompt_file]);
  for (const spec of ['review:agent-a', 'integration:agent-a', 'challenge:codex-cloud', 'integration:codex-verification']) {
    assert.match(run(1, v2Path, '--add-finder', spec).cross_validation.errors.join(), /whose kind .*cannot run here/);
  }
  const v3Path = `${scratch}/v3.toml`;
  const v3Text = readFileSync(`${fixture}/../devflow-conformance/v3/base.toml`, 'utf8')
    .replace(/finders = \["codex-adversarial".*/, 'finders = ["agent-a"]')
    .replace(/finders = \["codex-verification".*/, 'finders = ["codex-verification"]');
  const evidencePath = `${scratch}/available.json`;
  writeFileSync(evidencePath, JSON.stringify({implementer_family: 'gpt',
    available: {'agent-a': 'gpt', 'codex-verification': 'gpt', 'codex-cloud': 'gpt'}}));
  const v3Args = ['--finder-evidence', evidencePath];
  writeFileSync(v3Path, v3Text);
  assert.deepEqual(runCli(3, v3Path, ...v3Args).cross_validation.errors, []);
  const trusted = run(3, v3Path, ...v3Args, ...baseArgs(v3Path));
  assert.deepEqual(trusted.governing_inputs, [agent.prompt_file]);
  assert.deepEqual(trusted.run.breadth.challenge_selected.value, ['agent-a']);
  assert.equal(run(3, v3Path, ...v3Args, '--merge-base-policy', v3Path).governing_inputs, undefined);
  const candidatePath = `${scratch}/candidate.toml`;
  writeFileSync(candidatePath, v3Text.replace(/min_agents\s*= 2/, 'min_agents = 99'));
  const strategyArgs = [...v3Args, '--strategy', 'orchestrate', ...baseArgs(v3Path)];
  const overBudget = run(3, candidatePath, ...strategyArgs);
  assert.deepEqual(overBudget.run, run(3, v3Path, ...strategyArgs).run);
  assert.equal(overBudget.source, 'merge-base');
  assert.deepEqual(overBudget.cross_validation.errors, []);
  assert.match(overBudget.branch_cross_validation.errors.join(), /min_agents=99.*max_agent_runs >= 98/);
  writeFileSync(candidatePath, v3Text.replace('["agent-a"]', '["codex-cloud"]'));
  const candidate = run(3, candidatePath, ...v3Args, ...baseArgs(v3Path));
  assert.deepEqual(candidate.run.breadth, trusted.run.breadth);
  assert.deepEqual(candidate.cross_validation.errors, []);
  assert.deepEqual(candidate.governing_inputs, [agent.prompt_file]);
  assert.match(candidate.branch_cross_validation.errors.join(), /whose kind .*cannot run here/);
  assert.ok(!candidate.branch_cross_validation.indeterminate.some((e) => e.includes('candidate finder references were not checked')));
  assert.ok(candidate.branch_cross_validation.warnings.some((w) => w.code === 'finder-list-short' && w.stage === 'challenge'));
  const textReport = spawnSync(process.execPath, [process.argv[2], 'resolve', '--policy', candidatePath,
    '--registry', `${scratch}/candidate.json`, ...v3Args, ...baseArgs(v3Path)], {encoding: 'utf8'});
  assert.equal(textReport.status, 3, textReport.stderr);
  assert.match(textReport.stdout, /branch warning: \[finder-list-short\]/);
  assert.match(textReport.stdout, /branch cross-validation errors/);
  const v2Base = run(0, candidatePath, ...baseArgs(v2Path));
  assert.deepEqual(v2Base.branch_cross_validation, candidate.branch_cross_validation);
  const rejected = run(1, candidatePath, ...v3Args);
  assert.equal(rejected.run.breadth.challenge_selected, undefined);
  assert.match(rejected.cross_validation.errors.join(), /finder unavailable/);
  // The same policy under two registries must only select from the base.
  writeCatalog('candidate', {...agent, stages: ['review']});
  const conflicting = run(3, v3Path, ...v3Args, ...baseArgs(v3Path));
  assert.deepEqual(conflicting.run.breadth.challenge_selected.value, ['agent-a']);
  assert.match(conflicting.branch_cross_validation.errors.join(), /permits only/);
  writeCatalog('candidate', agent);
  for (const text of [
    v3Text.replace('["agent-a"]', '["codex-cloud"]'),
    v3Text.replace('["agent-a"]', '["agent-a"]\nfinder_fallbacks = ["codex-cloud"]'),
    v3Text.replace('[stage.lane_pr]', '[stage.lane_pr]\nfinder = [{ id = "agent-a" }]'),
  ]) {
    writeFileSync(v3Path, text);
    assert.match(run(1, v3Path, ...v3Args).cross_validation.errors.join(), /whose kind .*cannot run here/);
  }
  for (const [key, entries, field] of [
    ['finders', '[{ id = "codex-cloud" }]', 'finders[0]'],
    ['finder_fallbacks', '["codex-cloud", "   "]', 'finder_fallbacks[1]'],
    ['finder', '[{ id = 1 }]', 'finder[0].id'],
  ]) {
    writeFileSync(v3Path, v3Text.replace('[stage.lane_pr]', `[stage.lane_pr]\n${key} = ${entries}`));
    for (const resolve of [run, runCli]) {
      const errors = resolve(1, v3Path, ...v3Args).cross_validation.errors;
      assert.ok(errors.includes(`[stage.lane_pr].${field} must be a non-empty string`), errors.join());
    }
  }
  writeFileSync(v3Path, v3Text);
  for (const prompt_file of [undefined, '', '../prompt.md', '/tmp/a.md', 'C:\\prompt.md']) {
    writeCatalog('candidate', {...agent, prompt_file});
    const invalid = run(1, v3Path, ...v3Args);
    assert.match(invalid.cross_validation.errors.join(), /repository-relative prompt_file/);
    assert.equal(invalid.governing_inputs, undefined);
  }
  const branchPath = `${scratch}/branch.toml`;
  writeFileSync(branchPath, readFileSync(v2Path, 'utf8').replace('["codex-adversarial"]', '["agent-a"]'));
  const badField = {toString: 'x'};
  for (const [field, value] of [['kind', badField], ['role', badField], ['stages', [badField]]]) {
    writeCatalog('candidate', {...agent, [field]: value});
    const result = run(0, branchPath, ...baseArgs(v2Path));
    assert.deepEqual(result.cross_validation.errors, []);
    assert.ok(result.branch_cross_validation.errors.some((error) => error.includes(JSON.stringify(badField))), field);
  }
  console.log('devflow-finders: positive availability cannot override kind, and governing prompts come from the trusted registry');
  const registry = JSON.parse(readFileSync(`${fixture}/../devflow-conformance/agent-registry.json`, 'utf8'));
  for (const id of ['claude', 'greptile', 'coderabbit-cloud', 'gemini']) registry.finders.push({slug: id, surface: 'pr-cloud', stages: ['integration']});
  writeFileSync(`${scratch}/registry.json`, JSON.stringify(registry));
  const args = [process.argv[2], 'resolve', '--policy', `${fixture}/policy.toml`,
    '--registry', `${scratch}/registry.json`, '--task-targets', `${fixture}/../devflow-conformance/task-targets.json`,
    '--finder-overrides', `${fixture}/operator.json`, '--run-id', 'fixture-run', '--json'];
  const cli = spawnSync(process.execPath, args, {encoding: 'utf8'});
  assert.equal(cli.status, 0, cli.stderr || cli.stdout);
  assert.deepEqual(JSON.parse(cli.stdout).stages.integration.finder, pr.stages.integration.finder);
  const text = spawnSync(process.execPath, args.filter((arg) => arg !== '--json'), {encoding: 'utf8'});
  assert.equal(text.status, 0, text.stderr || text.stdout);
  const disclosures = text.stdout.split('disclosures (for the PR body):\n')[1];
  assert.ok(disclosures, 'text mode must include PR-body disclosures for finder overrides');
  for (const entry of override.finders) {
    const line = disclosures.split('\n').find((line) => line.includes(`finder ${entry.id} per-PR override:`));
    assert.ok(line, `text disclosure must name finder ${entry.id}`);
    assert.ok(line.includes(`"budget":${entry.budget}`), 'text disclosure must include the changed budget');
    assert.ok(line.includes(`"gates":${entry.gates}`), 'text disclosure must include the changed gating field');
    assert.ok(line.includes(`instruction_sha256=${pr.finder_overrides.instruction_sha256}`), 'text disclosure must include the instruction digest');
  }
  // An operator can configure a reviewer added to this run before overrides.
  registry.finders.push({slug: 'extra-reviewer', surface: 'pr-cloud', stages: ['integration']});
  writeFileSync(`${scratch}/registry.json`, JSON.stringify(registry));
  writeFileSync(`${scratch}/extra.json`, JSON.stringify({...override,
    finders: [{id: 'extra-reviewer', budget: 1, gates: false}]}));
  const addedArgs = args.map((arg) => arg === `${fixture}/operator.json` ? `${scratch}/extra.json` : arg);
  const added = spawnSync(process.execPath, [...addedArgs, '--add-finder', 'integration:extra-reviewer'], {encoding: 'utf8'});
  assert.equal(added.status, 0, added.stderr || added.stdout);
  const addedPolicy = JSON.parse(added.stdout);
  assert.equal(addedPolicy.stages.integration.finder.find((entry) => entry.id === 'extra-reviewer').budget, 1);
  validateResolvedPolicy(addedPolicy);
  writeFileSync(`${scratch}/devflow-policy.mjs`, 'console.log("old reader should never run")');
  const old = spawnSync(process.execPath, [...args, '--closure', scratch], {encoding: 'utf8'});
  assert.notEqual(old.status, 0);
  assert.match(old.stderr, /predates --finder-overrides/);
  const malformed = spawnSync(process.execPath, [...args.slice(0, -1), '--finder-overrides'], {encoding: 'utf8'});
  assert.equal(malformed.status, 2);
} finally { rmSync(scratch, {recursive: true, force: true}); }
console.log('devflow-finders: repository, PR operator overrides, compatibility and refusals passed');
JS
