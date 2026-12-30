#!/usr/bin/env bash
# Record a role-produced local finder envelope; never parse CLI prose.
# --plan STAGE --policy <resolved.json> lists the slots without writing or
# authorizing dispatch. The governing stage preflight is still required.
# Forwards engine statuses 0, 20, 21, 22 (capped escalation), and 25 (capped
# advance). Returns 2 on usage, validation, or indeterminate failure, 23 when
# awaiting adjudication, and 24 when awaiting finder slots.
# Trusted copy: never start this from the lane's checkout. For a change to the
# policy, the registry or the dev-flow-support package it runs only as the merge
# base's own copy (dev-flow-support/assets/lib/governing-exit-engine.mjs).
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
node --input-type=module - "$asset_dir" "$@" <<'JS'
import { readFileSync, readdirSync, existsSync, realpathSync, writeFileSync, renameSync, rmSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';
import { join, resolve, dirname } from 'node:path';
import { spawnSync } from 'node:child_process';
const [assets, ...args] = process.argv.slice(2);
// Imported CLI guards need a real argv[1], rather than stdin's '-'.
process.argv[1] = assets;
const usage = 'usage: record-pass.sh --repo-root DIR --slate ID --session ID --run-id ID --pass FILE --head SHA --policy FILE [--adjudication FILE] [--owner-token TOKEN] [--rigor LEVEL] [--exit-engine FILE] [--merge-base-policy FILE|--merge-base-policy-absent] [--add-finder STAGE:SLUG] [--select-finder STAGE:SLUG]';
const fail = (message) => { throw new Error(message); };
let scratch;
try {
  const support = realpathSync(join(assets, '../../dev-flow-support/assets'));
  const { adjudicationSources, confidenceFinderPlan } = await import(pathToFileURL(join(support, 'dev-flow-exit.mjs')).href);
  const read = (p) => JSON.parse(readFileSync(p, 'utf8'));
  if (args[0] === '--plan') {
    const stage = args[1];
    if (args.length !== 4 || args[2] !== '--policy' || !['challenge', 'review'].includes(stage)) fail('usage: record-pass.sh --plan challenge|review --policy <resolved.json>');
    const projection = read(args[3]);
    const { stageRounds } = await import(pathToFileURL(join(support, 'devflow-policy.mjs')).href);
    const cap = stageRounds(projection)[stage];
    if (!Number.isSafeInteger(cap) || cap < 0) fail('missing or invalid stage cap');
    const plan = cap === 0 ? { finders: [] } : confidenceFinderPlan(projection, stage);
    if (cap && !plan?.finders?.length) fail('finder_unavailable: no usable finder');
    process.stdout.write(JSON.stringify({ stage, cap, ...plan }) + '\n');
    process.exit(0);
  }
  const o = {}, extra = [];
  const names = ['repo-root', 'slate', 'session', 'run-id', 'pass', 'head', 'policy', 'adjudication', 'owner-token', 'rigor', 'exit-engine', 'merge-base-policy'];
  for (let i = 0; i < args.length; i++) {
    const name = args[i].replace(/^--/, '');
    if (args[i] === '--merge-base-policy-absent' && !o[name]) { o[name] = true; continue; }
    if (['add-finder', 'select-finder'].includes(name) && args[i + 1]) { extra.push(args[i], args[++i]); continue; }
    if (!args[i].startsWith('--') || !names.includes(name) || !args[i + 1] || o[name] !== undefined) fail(usage);
    o[name] = args[++i];
  }
  if (['repo-root', 'slate', 'session', 'run-id', 'pass', 'head', 'policy'].some((n) => !o[n])) fail(usage);
  if (!/^[0-9a-f]{40}$/.test(o.head) || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(o['run-id'])) fail('invalid head or run id');
  if (o['merge-base-policy'] && o['merge-base-policy-absent']) fail('conflicting merge-base policy arguments');
  const token = o['owner-token'] ?? process.env.RUN_RECORD_OWNER_TOKEN;
  if (!token) fail('owner token required; acquire the slate lock first');
  const root = realpathSync(o['repo-root']);
  const execute = (command, argv, accepted = [0], env = process.env) => {
    const r = spawnSync(command, argv, { cwd: root, env, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
    if (r.error || !accepted.includes(r.status)) {
      // Never include argv in diagnostics: writer calls carry owner authority.
      if (r.stderr) process.stderr.write(r.stderr);
      fail(`${command === process.execPath ? 'validator/writer/exit command' : command} failed (exit ${r.status ?? 'unknown'})`);
    }
    return r;
  };
  const git = (...a) => execute('git', a).stdout.trim();
  const common = git('rev-parse', '--path-format=absolute', '--git-common-dir');
  const directory = join(common, 'dev-flow-v2/runs', o['run-id']);
  const runPath = join(directory, 'run.json');
  const record = read(runPath);
  scratch = mkdtempSync(join(tmpdir(), 'record-pass-'));
  const envelopePath = join(scratch, 'pass.json');
  writeFileSync(envelopePath, readFileSync(realpathSync(resolve(root, o.pass))));
  const envelope = read(envelopePath);
  const { stage, round, reviewed_head: head } = envelope.payload ?? {};
  if (!['challenge', 'review'].includes(stage) || envelope.role !== (stage === 'challenge' ? 'challenger' : 'reviewer') || envelope.status !== 'completed') fail('only completed local challenger/reviewer passes are supported');
  if (envelope.run?.run_id !== o['run-id'] || record.run_id !== o['run-id'] || envelope.head !== o.head || head !== o.head) fail('pass scope does not match requested run/head');
  const { branchHead } = await import(pathToFileURL(join(support, 'run-record.mjs')).href);
  const lane = branchHead(directory, root);
  if (lane.head !== o.head) fail('requested head is not the run branch head');
  if (record.stage_transitions.at(-1)?.stage !== stage) fail('pass stage is not active');
  const validator = join(support, 'validate-result-schemas.mjs');
  const validate = (...a) => execute(process.execPath, [validator, ...a]);
  const context = ['--run-id', record.run_id, '--initiated-by', record.initiated_by];
  const adjudicationsDir = join(directory, 'adjudications');
  const existingAdjudications = existsSync(adjudicationsDir) ? readdirSync(adjudicationsDir).filter((n) => n.endsWith('.json')).map((n) => join(adjudicationsDir, n)) : [];
  validate('run', runPath, '--receipts', runPath, ...(existingAdjudications.length ? existingAdjudications.flatMap((p) => ['--adjudication', p]) : ['--no-adjudications']));
  const slot = envelope.payload.slot ?? envelope.payload.finder;
  const name = `${stage}-r${round}-${slot}`;
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) fail('unsafe pass name');
  const canonical = join(directory, 'passes', `${name}.json`);
  if (existsSync(canonical) && !readFileSync(canonical).equals(readFileSync(envelopePath))) fail('immutable pass already exists with different bytes');
  const knownIds = (record.receipts ?? []).filter((r) => r.kind === 'pass' && r.file !== name)
    .flatMap((r) => read(join(directory, 'passes', `${r.file}.json`)).payload.findings.map((f) => f.id));
  const knownFile = join(scratch, 'known-ids.json');
  writeFileSync(knownFile, JSON.stringify(knownIds));
  validate('envelope', envelopePath, ...context, '--receipt', '--known-ids', knownFile);
  const knownAdjudicated = existingAdjudications.filter((p) => p !== join(adjudicationsDir, `${stage}-r${round}.json`))
    .flatMap((p) => read(p).adjudications.flatMap(adjudicationSources).map((a) => a.finding_id));
  const adjudicatedFile = join(scratch, 'known-adjudicated.json');
  writeFileSync(adjudicatedFile, JSON.stringify(knownAdjudicated));
  const roundPasses = (record.receipts ?? []).filter((r) => r.kind === 'pass' && r.file.startsWith(`${stage}-r${round}-`) && r.file !== name).map((r) => join(directory, 'passes', `${r.file}.json`));
  let adjudicationPath;
  if (o.adjudication) {
    adjudicationPath = join(scratch, 'adjudication.json');
    writeFileSync(adjudicationPath, readFileSync(realpathSync(resolve(root, o.adjudication))));
    const a = read(adjudicationPath);
    if (a.run_id !== record.run_id || a.stage !== stage || a.round !== round || a.reviewed_head !== head) fail('adjudication scope does not match pass');
    const target = join(adjudicationsDir, `${stage}-r${round}.json`);
    const retained = existsSync(target);
    if (retained && !readFileSync(target).equals(readFileSync(adjudicationPath))) fail('immutable adjudication already exists with different bytes');
    // Always bind every pass. Only new receipts require grouping when a
    // retained document predates multi-source adjudication.
    validate('adjudication', adjudicationPath, ...[...roundPasses, envelopePath].flatMap((p) => ['--pass', p]),
      ...context, '--known-adjudicated', adjudicatedFile, ...(retained ? [] : ['--receipt']));
    // The writer's P2-filing rule, refused here before any receipt is written;
    // a byte-identical replay of a published round is retained, not new.
    if (!retained) {
      const { unreferencedP2Filing } = await import(pathToFileURL(join(support, 'run-record.mjs')).href);
      const unreferenced = unreferencedP2Filing(a);
      if (unreferenced !== null) fail(unreferenced);
    }
  }
  // Preflight policy/engine inputs with that engine's own sibling reader,
  // before any receipt. A supplied governing closure governs this read too.
  const { laneMergeBase, requireGoverningTool } = await import(pathToFileURL(join(support, 'lib/governing-exit-engine.mjs')).href);
  requireGoverningTool({ runDir: directory, laneRoot: lane.repoRoot, head, toolDir: support, supplied: o['exit-engine'] && resolve(root, o['exit-engine']) });
  const engine = o['exit-engine'] ? realpathSync(resolve(root, o['exit-engine'])) : join(support, 'dev-flow-exit.mjs');
  const reader = await import(pathToFileURL(join(dirname(engine), 'devflow-policy.mjs')).href);
  const rigor = o.rigor ?? read(join(directory, 'policy.json')).rigor.level;
  const policyDoc = reader.readBranchPolicy(resolve(root, o.policy));
  const mergeBaseDoc = o['merge-base-policy'] ? reader.readBranchPolicy(realpathSync(resolve(root, o['merge-base-policy']))) : undefined;
  // The stage entry point (harmon-devkit#2268) accepts a v3 policy and stops
  // it as indeterminate (exit 2). A governing engine's reader that predates it
  // has only resolvePolicy, which refuses v3 itself.
  const resolveStage = reader.resolveStagePolicy ?? reader.resolvePolicy;
  const resolution = resolveStage(policyDoc, { rigor, mergeBaseDoc, mergeBasePolicyAbsent: Boolean(o['merge-base-policy-absent']) });
  const errors = reader.crossValidate(resolution, null, null).filter((e) => !e.startsWith('indeterminate:'));
  if (errors.length) fail(`policy fails cross-validation: ${errors[0]}`);
  const requests = (flag) => extra.filter((_, i) => i % 2 === 1 && extra[i - 1] === flag);
  const configured = structuredClone(resolution);
  const selection = reader.applyFinderSelection(resolution, requests('--add-finder'), requests('--select-finder'));
  if (selection.error) fail(`invalid finder selection: ${selection.error}`);
  // The run's added finders, against the registry at the lane's merge base. A
  // supplied engine is not asked: this settles the question before it runs.
  const registry = join(scratch, 'agent-registry.json');
  if (extra.length || record.finder_selection?.length) {
    const { selectionErrors, registryAt } = await import(pathToFileURL(join(support, 'dev-flow-exit.mjs')).href);
    const { validateSelectedFinders } = await import(pathToFileURL(join(support, 'devflow-policy.mjs')).href);
    const [problem] = selectionErrors(validateSelectedFinders, configured, record, selection.disclosures, () => {
      const base = laneMergeBase(lane.repoRoot, head);
      if (!registryAt(lane.repoRoot, base, registry)) return undefined;
      try { return read(registry); } catch (error) { return fail(`agent-registry.json at the merge base ${base} is not JSON: ${error.message}`); }
    });
    if (problem) fail(existsSync(registry) ? `policy fails cross-validation: ${problem}` : "the run's added finders could not be checked: the merge base has no agent-registry.json");
  }
  // The exit engine counts a substitute only from this policy's own fallback
  // chain. A receipted pass it does not count would block the slot for good.
  const recordedPolicy = read(join(directory, 'policy.json'));
  const { finders: configuredSlots } = confidenceFinderPlan(recordedPolicy, stage);
  const { finder } = envelope.payload, fallbacks = confidenceFinderPlan(resolution, stage)?.finder_fallbacks ?? [];
  if (finder !== slot && !fallbacks.includes(finder)) fail(`finder ${finder} is not a configured ${stage} fallback for slot ${slot} (${fallbacks.join(', ') || 'none'})`);
  // All input refusals above precede the first writer invocation. Receipt and
  // adjudication publication, including replay, belong to the shared writer.
  const writer = (command, ...a) => execute(process.execPath, [join(support, 'run-record.mjs'), command, '--slate', o.slate, '--session', o.session, '--run-id', record.run_id, ...a], [0], { ...process.env, RUN_RECORD_OWNER_TOKEN: token });
  writer('receipt', '--pass', envelopePath);
  const currentRecord = read(runPath);
  const receipts = currentRecord.receipts ?? [];
  const missingSlots = configuredSlots.filter((configured) => !receipts.some((receipt) =>
    receipt.kind === 'pass' && receipt.file === `${stage}-r${round}-${configured}`)
    && !(currentRecord.slot_failures ?? []).some((failure) =>
      failure.stage === stage && failure.round === round && failure.slot === configured));
  if (missingSlots.length) {
    process.stdout.write(`awaiting slots: ${missingSlots.join(', ')}\n`);
    process.exitCode = 24;
  } else {
    writer('ledger', '--stage', stage);
    const exitArgs = ['--run', directory, '--stage', stage, '--policy', resolve(root, o.policy), '--rigor', rigor, '--current-head', head, '--repo-root', lane.repoRoot, '--history', join(directory, `history.${stage}.json`), '--heads', join(directory, 'heads.json'), '--json', ...extra];
    if (o['merge-base-policy']) exitArgs.push('--merge-base-policy', resolve(root, o['merge-base-policy']));
    if (o['merge-base-policy-absent']) exitArgs.push('--merge-base-policy-absent');
    if (existsSync(registry)) exitArgs.push('--registry', registry, '--merge-base-registry', registry);
    const compute = (verification) => {
      const r = execute(process.execPath, [engine, ...exitArgs, ...(verification ? ['--verification-only'] : [])], [0, 20, 21, 22, 25]);
      const projection = JSON.parse(r.stdout);
      if (projection.stage !== stage || typeof projection.reason !== 'string' || !['adjudicate', 'dispatch', 'escalate', 'advance', 'fix-delete-restructure-or-split'].includes(projection.action)) fail('invalid exit projection');
      const rejected = (projection.diagnostics ?? []).filter((d) => d.level === 'reject');
      if (rejected.length) fail(`exit verification rejected retained evidence: ${rejected.map((d) => d.reason).join('; ')}`);
      return { r, projection };
    };
    const persist = (name, bytes) => {
      const path = join(directory, name), temporary = `${path}.tmp.${process.pid}`;
      try { writeFileSync(temporary, bytes, { flag: 'wx' }); renameSync(temporary, path); }
      finally { rmSync(temporary, { force: true }); }
    };
    let verified;
    try { verified = compute(true); }
    catch (error) {
      persist('verdict.json', `${JSON.stringify({ stage, round, reviewed_head: head, outcome: 'indeterminate', action: 'escalate', reason: error.message })}\n`);
      throw error;
    }
    persist(`verification.${stage}.json`, verified.r.stdout);
    persist('verdict.json', verified.r.stdout);
    // A replay of an already adjudicated round needs no new authorization to
    // write adjudication: skip that write and finish its computed-exit read.
    const replay = existsSync(join(adjudicationsDir, `${stage}-r${round}.json`))
      && verified.projection.rounds?.some((r) => r.round === round && r.has_adjudication && r.reviewed_head === head);
    if (verified.projection.action !== 'adjudicate' && !replay) {
      process.stdout.write(verified.r.stdout);
      process.exitCode = verified.r.status;
    } else {
      if (!replay) {
        if (!adjudicationPath) {
          process.stdout.write(`${JSON.stringify({ action: 'adjudicate', projection_path: join(directory, 'verdict.json') })}\n`);
          process.exitCode = 23;
        } else writer('adjudicate', '--file', adjudicationPath);
      }
      if (replay || adjudicationPath) {
        const verdict = compute(false);
        persist('verdict.json', verdict.r.stdout);
        process.stdout.write(verdict.r.stdout);
        process.exitCode = verdict.r.status;
      }
    }
  }
} catch (error) {
  process.stderr.write(`record-pass: ${error.message}\n`);
  process.exitCode = 2;
} finally {
  if (scratch) rmSync(scratch, { recursive: true, force: true });
}
JS
