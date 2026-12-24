#!/usr/bin/env bash
# test-devflow-finder-models.sh — per-finder model and effort resolution in
# devflow-policy.mjs (harmon-devkit#942): the [finder.<slug>] block and the
# rigor level's `effort`, the resolution order, the family cross-check, the
# off-profile and effort-ignored disclosures, the finder_models projection the
# runners read, its replay, and merge-base governance.
# Run via `task test:devflow-finder-models`.
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(git -C "$asset_dir" rev-parse --show-toplevel)"
reader="${1:-$asset_dir/devflow-policy.mjs}"
node --input-type=module - "$reader" "$repo" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
const [readerPath, root] = process.argv.slice(2);
const { resolvePolicy, resolveFinderModels, validateResolvedPolicy, PolicyError } = await import(pathToFileURL(readerPath));
const { parseToml } = await import(pathToFileURL(join(readerPath, '..', 'lib', 'toml-lite.mjs')));
const policyText = readFileSync(join(root, '.devflow.toml'), 'utf8');
const registry = JSON.parse(readFileSync(join(root, 'agent-registry.json'), 'utf8'));
const scratch = mkdtempSync(join(tmpdir(), 'finder-models-'));
const withText = (extra) => parseToml(`${policyText}\n${extra}\n`);
const resolve = (extra = '', opts = {}, reg = registry) => {
  const resolved = resolvePolicy(withText(extra), opts);
  return { resolved, ...resolveFinderModels(resolved, reg) };
};
const entry = (result, stage, finder) => result.finder_models[stage].find((e) => e.finder === finder);
try {
  // ── resolution order: role tier via rigor, rigor effort ─────────────────
  let r = resolve();
  assert.deepEqual(r.errors, []);
  assert.deepEqual(r.disclosures, []);
  assert.deepEqual(entry(r, 'challenge', 'codex-adversarial'), {
    finder: 'codex-adversarial', kind: 'cli', slot: 'primary', family: 'gpt', harness: 'codex-cli',
    model: 'sol', cli_model: 'gpt-6.2-sol', tier: 'frontier', role_tier: 'frontier',
    model_source: 'role-tier', effort: 'high', requested_effort: 'high', effort_source: 'rigor',
  });
  assert.equal(entry(r, 'review', 'codex-verification').cli_model, 'gpt-6.1-terra');
  for (const [rigor, model, effort] of [['deep', 'gpt-6.3-astra', 'high'], ['forensic', 'gpt-6.3-astra', 'xhigh'], ['cursory', 'gpt-6.1-terra', 'medium']]) {
    const e = entry(resolve('', { rigor }), 'challenge', 'codex-adversarial');
    assert.equal(e.cli_model, model, rigor);
    assert.equal(e.effort, effort, rigor);
  }
  // A rigor level with no effort leaves effort unset: the runner's default.
  const noEffort = parseToml(policyText.replace(/^effort\s*=.*$/gm, ''));
  const unset = resolveFinderModels(resolvePolicy(noEffort), registry);
  assert.deepEqual([entry(unset, 'challenge', 'codex-adversarial').effort, entry(unset, 'challenge', 'codex-adversarial').effort_source], [null, 'unset']);
  console.log('finder-models: role tier via rigor and the rigor effort resolve each finder');

  // ── per-finder override, and off-profile disclosure ──────────────────────
  r = resolve('[finder.codex-adversarial]\nmodel = "astra"\neffort = "xhigh"');
  assert.deepEqual(r.errors, []);
  const astra = entry(r, 'challenge', 'codex-adversarial');
  assert.deepEqual([astra.cli_model, astra.model_source, astra.effort, astra.effort_source],
    ['gpt-6.3-astra', 'finder-override', 'xhigh', 'finder-override']);
  assert.deepEqual(r.disclosures, [{ code: 'off-profile-finder-model', role: 'challenger', stage: 'challenge',
    finder: 'codex-adversarial', model: 'astra', tier: 'apex', role_tier: 'frontier', source: 'finder-override' }]);
  // The same model under a rigor whose challenger tier matches is on-profile.
  assert.deepEqual(resolve('[finder.codex-adversarial]\nmodel = "astra"', { rigor: 'deep' }).disclosures, []);
  // An override for one finder leaves the other on its role tier.
  assert.equal(entry(r, 'review', 'codex-verification').model_source, 'role-tier');
  // A finder in the fallback chain is resolved too, as a fallback slot.
  const fb = resolvePolicy(parseToml(policyText.replace('finders = ["codex-adversarial"]\n# finder_fallbacks = []',
    'finders = ["codex-adversarial"]\nfinder_fallbacks = ["copilot-adversarial"]')));
  const fbModels = resolveFinderModels(fb, registry);
  assert.equal(entry(fbModels, 'challenge', 'copilot-adversarial').slot, 'fallback');
  console.log('finder-models: a [finder.<slug>] override wins and an off-tier model is disclosed off-profile');

  // ── family cross-check and refusals ──────────────────────────────────────
  assert.match(resolve('[finder.codex-adversarial]\nmodel = "carbon"').errors.join(), /not a model of finder "codex-adversarial"'s family "gpt"/);
  assert.match(resolve('[finder.codex-adversarial]\nmodel = "opus"').errors.join(), /family "gpt"/);
  assert.match(resolve('[finder.codex-cloud]\neffort = "high"').errors.join(), /PR-side finder/);
  assert.match(resolve('[finder.nonesuch]\neffort = "high"').errors.join(), /names no registered finder/);
  // A finder with no registry family cannot have its model checked: refused.
  const copilot = resolvePolicy(withText('[finder.copilot-adversarial]\nmodel = "sonnet"'));
  copilot.stages.challenge.finders.push('copilot-adversarial');
  assert.match(resolveFinderModels(copilot, registry).errors.join(), /declares no registry family/);
  // ...and without an override it keeps its harness default, with its effort disclosed unapplied.
  const plain = resolvePolicy(withText(''));
  plain.stages.challenge.finders.push('copilot-adversarial');
  const plainModels = resolveFinderModels(plain, registry);
  const cp = entry(plainModels, 'challenge', 'copilot-adversarial');
  assert.deepEqual([cp.model, cp.model_source, cp.effort, cp.requested_effort], [null, 'harness-default', null, 'high']);
  assert.ok(plainModels.disclosures.some((d) => d.code === 'finder-effort-ignored' && d.finder === 'copilot-adversarial'));
  // An effort the harness has no level for is ignored with a disclosure, never an error.
  const narrow = structuredClone(registry);
  narrow.harnesses.find((h) => h.slug === 'codex-cli').efforts = ['low', 'medium', 'high'];
  r = resolve('[finder.codex-adversarial]\neffort = "xhigh"', {}, narrow);
  assert.deepEqual(r.errors, []);
  assert.equal(entry(r, 'challenge', 'codex-adversarial').effort, null);
  assert.deepEqual(r.disclosures.map((d) => [d.code, d.effort, d.reason]),
    [['finder-effort-ignored', 'xhigh', 'harness codex-cli has no xhigh effort level']]);
  // A family with no single model at the resolved tier: unresolved, warned.
  const gap = structuredClone(registry);
  gap.families.find((f) => f.slug === 'gpt').models = gap.families.find((f) => f.slug === 'gpt').models.filter((m) => m.tier !== 'frontier');
  r = resolve('', {}, gap);
  assert.deepEqual([entry(r, 'challenge', 'codex-adversarial').model, entry(r, 'challenge', 'codex-adversarial').model_source], [null, 'unresolved']);
  assert.ok(r.warnings.some((w) => w.code === 'finder-model-unresolved'));
  // A model the harness has no CLI id for cannot be selected by its runner:
  // an explicit pin stays fail-closed...
  const noId = structuredClone(registry);
  delete noId.families.find((f) => f.slug === 'gpt').models.find((m) => m.slug === 'luna').cli_ids;
  assert.match(resolve('[finder.codex-adversarial]\nmodel = "luna"', {}, noId).errors.join(), /no codex-cli CLI id/);
  // ...while a derived (role-tier) one is projected as what actually runs —
  // the runner's default — naming the model it could not select (#942 r1-2).
  const noSolId = structuredClone(registry);
  delete noSolId.families.find((f) => f.slug === 'gpt').models.find((m) => m.slug === 'sol').cli_ids;
  r = resolve('', {}, noSolId);
  assert.deepEqual(r.errors, []);
  const fallback = entry(r, 'challenge', 'codex-adversarial');
  assert.deepEqual([fallback.model, fallback.cli_model, fallback.tier, fallback.model_source, fallback.unselectable_model],
    [null, null, null, 'no-cli-id', 'sol']);
  assert.ok(r.warnings.some((w) => w.code === 'finder-model-no-cli-id' && w.finder === 'codex-adversarial'));
  assert.ok(!r.disclosures.some((d) => d.code === 'off-profile-finder-model'));
  // A non-array (or entry-less) family model list is no tier evidence, never
  // a crash: derived models are unresolved and pins are refused (#942 r1-1).
  for (const broken of ['broken', { sol: {} }, null, [null, 'x']]) {
    const malformed = structuredClone(registry);
    malformed.families.find((f) => f.slug === 'gpt').models = broken;
    r = resolve('', {}, malformed);
    assert.deepEqual([entry(r, 'challenge', 'codex-adversarial').model, entry(r, 'challenge', 'codex-adversarial').model_source],
      [null, 'unresolved'], JSON.stringify(broken));
    assert.match(resolve('[finder.codex-adversarial]\nmodel = "sol"', {}, malformed).errors.join(), /not a model of .*\(models: none\)/);
  }
  // An unlisted override is a warning, not an error (a per-run --add-finder can list it).
  assert.ok(resolve('[finder.copilot-verification]\neffort = "low"').warnings.some((w) => w.code === 'finder-override-unused'));
  console.log('finder-models: the family cross-check refuses, effort without an axis is disclosed, gaps are warned');

  // ── a registry-pinned agent finder ───────────────────────────────────────
  const agentRegistry = structuredClone(registry);
  agentRegistry.finders.push({ slug: 'agent-a', kind: 'agent', display_name: 'Agent A', stages: ['challenge'], role: 'challenger',
    trusted_actor_id: null, trusted_actor_login: null, result_schema: 'ai/schemas/result.challenger.schema.json',
    harness: 'codex-cli', family: 'gpt', prompt_file: 'prompts/a.md', model: 'luna', effort: 'low' });
  const agentPolicy = resolvePolicy(withText(''));
  agentPolicy.stages.challenge.finders.push('agent-a');
  r = resolveFinderModels(agentPolicy, agentRegistry);
  const agent = entry(r, 'challenge', 'agent-a');
  assert.deepEqual([agent.cli_model, agent.model_source, agent.effort, agent.effort_source], ['gpt-6-luna', 'registry', 'low', 'registry']);
  // The kind is projected: only an agent finder's own tier can be the receipt's floor (#2298).
  assert.equal(agent.kind, 'agent');
  // Without a selectable model an agent finder does not run; a cli finder keeps its default (#2298).
  for (const [kind, noModel, noId] of [
    ['agent', 'the finder is unavailable until the registry has one default model at its tier, or a `model` on the finder', 'the finder is unavailable until the registry names a model id for its harness'],
    ['cli', 'its runner keeps its default model', 'it keeps its default model'],
  ]) {
    const derived = structuredClone(agentRegistry);
    const finder = derived.finders.find((f) => f.slug === 'agent-a');
    finder.kind = kind;
    delete finder.model;
    const message = (code) => resolveFinderModels(agentPolicy, derived).warnings.find((w) => w.code === code && w.finder === 'agent-a').message;
    const gpt = derived.families.find((f) => f.slug === 'gpt');
    delete gpt.models.find((m) => m.slug === 'sol').cli_ids;
    assert.equal(message('finder-model-no-cli-id'),
      `finder "agent-a" (challenge): model "sol" has no codex-cli CLI id in the registry, so its runner cannot select it; ${noId}`);
    gpt.models = gpt.models.filter((m) => m.tier !== 'frontier');
    assert.equal(message('finder-model-unresolved'), `finder "agent-a" (challenge): family "gpt" has no single model at tier frontier; ${noModel}`);
  }
  delete agentRegistry.finders.find((f) => f.slug === 'agent-a').kind;
  assert.equal(entry(resolveFinderModels(agentPolicy, agentRegistry), 'challenge', 'agent-a').kind, null);
  assert.ok(r.disclosures.some((d) => d.code === 'off-profile-finder-model' && d.finder === 'agent-a' && d.source === 'registry'));
  // The policy's override outranks the registry's pin.
  const overAgent = resolvePolicy(withText('[finder.agent-a]\nmodel = "sol"'));
  overAgent.stages.challenge.finders.push('agent-a');
  assert.equal(entry(resolveFinderModels(overAgent, agentRegistry), 'challenge', 'agent-a').model_source, 'finder-override');
  console.log('finder-models: a registry-pinned agent finder resolves below the policy override');

  // ── shape refusals, every resolution ─────────────────────────────────────
  for (const [extra, pattern] of [
    ['[finder.codex-adversarial]\neffort = "max"', /effort must be one of/],
    ['[finder.codex-adversarial]\ntier = "apex"', /unsupported: tier/],
    ['[finder.Codex]\neffort = "low"', /registry finder slug/],
    ['[finder.codex-adversarial]\nmodel = "GPT 6"', /registry model slug/],
  ]) {
    assert.throws(() => resolvePolicy(withText(extra)), (e) => e instanceof PolicyError && pattern.test(e.message), extra);
  }
  assert.throws(() => resolvePolicy(parseToml(`${policyText}\n[finder.codex-adversarial]\n`)), /must set model, effort, or both/);
  assert.throws(() => resolvePolicy(parseToml(policyText.replace('effort            = "high"', 'effort            = "ultra"'))), /\[rigor\.\w+\]\.effort must be one of/);
  console.log('finder-models: malformed [finder.*] blocks and rigor efforts are refused');

  // ── replay: a retained projection's finder_policy must re-resolve ────────
  // Like every replayed field it is rebuilt from its own values, so what the
  // replay proves is that they are complete, well-formed and canonical.
  const replayed = resolvePolicy(withText('[finder.codex-adversarial]\nmodel = "astra"'), { rigor: 'deep' });
  validateResolvedPolicy(replayed);
  for (const tamper of [
    (p) => { p.finder_policy.rigor_effort = 'ultra'; },
    (p) => { p.finder_policy.overrides['codex-adversarial'].model = 'GPT 6'; },
    (p) => { p.finder_policy.overrides['codex-adversarial'].tier = 'apex'; },
    (p) => { p.finder_policy.overrides = []; },
    (p) => { delete p.finder_policy.rigor_effort; },
    (p) => { p.finder_policy.extra = true; },
  ]) {
    const copy = structuredClone(replayed);
    tamper(copy);
    assert.throws(() => validateResolvedPolicy(copy), PolicyError, tamper.toString());
  }
  const legacy = structuredClone(replayed);
  delete legacy.finder_policy;
  validateResolvedPolicy(legacy); // projections from older readers stay valid
  console.log('finder-models: finder_policy replays, and a tampered one is refused');

  // ── the CLI projection the runners read ──────────────────────────────────
  const write = (name, text) => { const file = join(scratch, name); writeFileSync(file, text); return file; };
  const regFile = write('registry.json', JSON.stringify(registry));
  const cli = (...args) => spawnSync(process.execPath, [readerPath, 'resolve', ...args], { encoding: 'utf8' });
  const branch = write('branch.toml', `${policyText}\n[finder.codex-adversarial]\nmodel = "luna"\neffort = "low"\n`);
  let out = cli('--policy', branch, '--registry', regFile, '--json');
  assert.equal(out.status, 3, out.stderr);
  let json = JSON.parse(out.stdout);
  assert.equal(json.finder_models.challenge[0].cli_model, 'gpt-6-luna');
  assert.ok(json.disclosures.some((d) => d.code === 'off-profile-finder-model'));
  // Text mode prints the triple and the disclosure for the PR body.
  out = cli('--policy', branch, '--registry', regFile);
  assert.match(out.stdout, /finder\[challenge\] codex-adversarial \[primary\]: model gpt-6-luna \(luna, economy; finder-override\) · effort low \(finder-override\)/);
  assert.match(out.stdout, /challenge finder codex-adversarial model luna \(economy\) is off-profile \(challenger tier frontier; source finder-override\)/);
  // Without a model, an agent finder is reported as unavailable and a cli finder on its default (#2298).
  const noAgentModel = structuredClone(agentRegistry);
  Object.assign(noAgentModel.finders.find((f) => f.slug === 'agent-a'), { kind: 'agent', harness: 'antigravity', family: 'gemini', model: undefined });
  noAgentModel.families.find((f) => f.slug === 'gemini').models.forEach((m) => { delete m.cli_ids; });
  out = cli('--policy', branch, '--registry', write('no-agent-model.json', JSON.stringify(noAgentModel)),
    '--add-finder', 'challenge:agent-a', '--add-finder', 'challenge:copilot-adversarial');
  assert.match(out.stdout, /finder\[challenge\] agent-a \[primary\]: model none, the finder is unavailable until the registry names a model id for its harness \(no-cli-id: neon not selectable\) · /);
  assert.match(out.stdout, /finder\[challenge\] copilot-adversarial \[primary\]: model harness default \(harness-default\) · /);
  // A model outside the family fails resolve (exit 1) with the cross-check error.
  out = cli('--policy', write('wrong.toml', `${policyText}\n[finder.codex-adversarial]\nmodel = "opus"\n`), '--registry', regFile, '--json');
  assert.equal(out.status, 1);
  assert.match(JSON.parse(out.stdout).cross_validation.errors.join(), /family "gpt"/);
  // Without a registry there is nothing to resolve against: no finder_models,
  // and a [finder.*] block is indeterminate rather than silently unchecked.
  json = JSON.parse(cli('--policy', branch, '--json').stdout);
  assert.equal(json.finder_models, undefined);
  assert.ok(json.cross_validation.indeterminate.some((e) => e.includes('[finder.*] model and effort settings could not be checked')));
  // --add-finder resolves the added finder like a configured one.
  json = JSON.parse(cli('--policy', branch, '--registry', regFile, '--json', '--add-finder', 'challenge:copilot-adversarial').stdout);
  assert.equal(json.finder_models.challenge.find((e) => e.finder === 'copilot-adversarial').model_source, 'harness-default');
  // Merge-base rule: the branch's [finder.*] block does not govern its own review.
  const base = write('base.toml', policyText);
  json = JSON.parse(cli('--policy', branch, '--merge-base-policy', base, '--registry', regFile, '--merge-base-registry', regFile, '--json').stdout);
  assert.equal(json.source, 'merge-base');
  assert.equal(json.finder_models.challenge[0].cli_model, 'gpt-6.2-sol');
  assert.deepEqual(json.finder_policy.overrides, {});
  assert.ok(!json.disclosures.some((d) => d.code === 'off-profile-finder-model'));
  // A branch whose own [finder.*] block is invalid learns it from the branch
  // diagnostics alone: the governing projection, its errors, disclosures,
  // governing inputs and exit status are the base's (#942 r1-3).
  const badBranch = write('bad-branch.toml', `${policyText}\n[finder.codex-adversarial]\nmodel = "opus"\n`);
  const mergeBaseArgs = ['--merge-base-policy', base, '--registry', regFile, '--merge-base-registry', regFile, '--json'];
  out = cli('--policy', badBranch, ...mergeBaseArgs);
  assert.notEqual(out.status, 1, out.stdout);
  json = JSON.parse(out.stdout);
  const governing = JSON.parse(cli('--policy', base, ...mergeBaseArgs).stdout);
  assert.deepEqual(json.cross_validation.errors, []);
  assert.match(json.branch_cross_validation.errors.join(), /\[finder\.codex-adversarial\]\.model names model "opus".*family "gpt"/);
  assert.deepEqual(json.finder_models, governing.finder_models);
  assert.deepEqual(json.disclosures, governing.disclosures);
  assert.deepEqual(json.governing_inputs, governing.governing_inputs);
  assert.deepEqual(governing.branch_cross_validation.errors, []);
  console.log('finder-models: the CLI projection, its refusals and the merge-base rule hold');
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
JS
echo "devflow finder models OK"
