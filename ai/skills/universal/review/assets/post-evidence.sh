#!/usr/bin/env bash
# Post one sanitized, verification-bound round projection and register it.
# Node handles byte-exact JSON/digests; sibling assets remain portable when vendored.
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# Use the POSIX advisory lock from Python's standard library on Linux/macOS.
# The inherited descriptor stays open for the WHOLE Node transaction and the
# kernel releases it on exit/crash; there is no stale PID lock to reclaim.
# No-argument usage still comes from the Node argument validator below.
run_file=""
arguments=("$@")
for ((i = 0; i + 1 < ${#arguments[@]}; i++)); do
    if [ "${arguments[$i]}" = "--run" ]; then
        run_file="${arguments[$((i + 1))]}"
        break
    fi
done
# Evaluate the embedded module with a real asset path as argv[1], so sibling
# modules can distinguish imports from direct CLI execution.
IFS= read -r -d '' js_source <<'JS' || :
import { readFileSync, writeFileSync, renameSync, rmSync, mkdtempSync, realpathSync, existsSync, readdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join, dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const [assetDir, ...args] = process.argv.slice(1);
const fail = (message) => { throw new Error(message); };
const options = {};
const names = ['repo', 'repo-root', 'run', 'branch', 'generation', 'active-state', 'head', 'actor-id', 'role', 'finder', 'issue', 'marker-file', 'body-file', 'scratch-dir', 'tool-repo', 'verifier-ref', 'replace-comment', 'slate', 'session'];
const replacementNames = ['replace-comment', 'slate', 'session'];
const optionalNames = new Set(['body-file', 'tool-repo', 'verifier-ref', ...replacementNames]);
try {
  for (let i = 0; i < args.length; i += 2) {
    const name = args[i].replace(/^--/, '');
    if (!args[i].startsWith('--') || !names.includes(name) || !args[i + 1] || options[name]) fail('invalid or duplicate argument');
    options[name] = args[i + 1];
  }
  if (names.filter((name) => !optionalNames.has(name)).some((name) => !options[name])) fail('usage: post-evidence.sh --repo OWNER/REPO --repo-root DIR --run FILE --branch NAME --generation N --active-state FILE --head SHA --actor-id ID --role ROLE --finder FINDER --issue N --marker-file FILE [--body-file FILE] [--tool-repo DIR] [--verifier-ref SHA|TAG] --scratch-dir DIR [--replace-comment ID --slate ID --session NAME]');
  const o = options;
  const replacing = o['replace-comment'];
  if (replacementNames.some((name) => options[name]) && !replacementNames.every((name) => options[name])) fail('--replace-comment, --slate and --session are supplied together');
  if (replacing !== undefined && (!/^[1-9][0-9]*$/.test(replacing) || !Number.isSafeInteger(Number(replacing)))) fail('--replace-comment must be a comment ID');
  const sha = (text) => createHash('sha256').update(text, 'utf8').digest('hex');
  const canon = (v) => v === null || typeof v !== 'object' ? JSON.stringify(v)
    : Array.isArray(v) ? `[${v.map(canon).join(',')}]`
      : `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(',')}}`;
  const read = (file) => JSON.parse(readFileSync(file, 'utf8'));
  // The monitor proves re-arm authority through the same open description.
  // The POST transport retains it too: if Node crashes while HTTP is still
  // in flight, that mutator must finish before another caller can publish.
  const sh = (cmd, argv) => execFileSync(cmd, argv, { cwd: o['repo-root'], encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    stdio: (cmd === 'bash' && argv[0] === monitor) || (cmd === 'gh' && argv.includes('-F'))
      ? ['pipe', 'pipe', 'pipe', 'ignore', 'ignore', 'ignore', 'ignore', 'ignore', 'ignore', 9]
      : ['pipe', 'pipe', 'pipe'] }).trim();
  const monitor = join(assetDir, '../../orchestrate/assets/dev-flow-monitor.sh');
  const { withMutex, validateFile, writeValidated, resolveEvidenceDestination, stateRoot, assertRunOwner, checkSlateLock, resolveAt } = await import(pathToFileURL(join(assetDir, '../../dev-flow-support/assets/run-record.mjs')).href);
  const { directiveState, directiveLabel } = await import(pathToFileURL(join(assetDir, '../../dev-flow-support/assets/lib/directives.mjs')).href);
  const { validatePublicationProvenance } = await import(pathToFileURL(join(assetDir, 'prove-retained-origin.mjs')).href);
  // GitHub can store a comment with a backslash-u escape rewritten, which
  // breaks the byte-exact readback (harmon-devkit#2531). One rule keeps every
  // such sequence out of a new body: the only escape of that form left in the
  // fenced JSON is the one for the backslash itself, and prose names the code
  // point instead. Strings without an unsafe escape keep their exact bytes.
  const fencePattern = /```json\r?\n([\s\S]*?)\r?\n```/g;
  const safeBackslash = `\\${'u005c'}`;
  const spellsEscape = /^u[0-9a-fA-F]{4}/;
  const shortEscapes = new Map([['"', '\\"'], ['\b', '\\b'], ['\t', '\\t'], ['\n', '\\n'], ['\f', '\\f'], ['\r', '\\r']]);
  const hasUnsafeEscape = (token) => [...token.matchAll(/\\(?:u([0-9a-fA-F]{4})|(.))/g)].some((m) => m[1] !== undefined
    ? m[1] !== '005c' : m[2] === '\\' && spellsEscape.test(token.slice(m.index + 2)));
  const encodeToken = (token) => {
    const value = JSON.parse(token);
    return `"${[...value].map((c, i, all) => c === '\\'
      ? (spellsEscape.test(all.slice(i + 1, i + 6).join('')) ? safeBackslash : '\\\\')
      : shortEscapes.get(c) ?? c).join('')}"`;
  };
  // JSON can spell a control character without a short escape, or half of a
  // surrogate pair, only in the unsafe form. Report the first one and where.
  const uncarriable = (value, path = '', finding = null) => {
    if (typeof value === 'string') {
      const c = [...value].find((char) => (char < ' ' && !shortEscapes.has(char)) || /^[\p{Cs}]$/u.test(char));
      return c === undefined ? null : { path, finding, name: `U+${c.codePointAt(0).toString(16).toUpperCase().padStart(4, '0')}` };
    }
    if (value === null || typeof value !== 'object') return null;
    const owner = [value.finding_id, value.id].find((id) => typeof id === 'string') ?? finding;
    for (const [key, child] of Object.entries(value)) {
      const at = Array.isArray(value) ? `${path}[${key}]` : `${path}${path && '.'}${key}`;
      const found = uncarriable(key, `the name of a field in ${path || 'the projection'}`, owner) ?? uncarriable(child, at, owner);
      if (found) return found;
    }
    return null;
  };
  // Known once the reservation is read, before any body is encoded.
  let reservedDigest;
  const untouched = () => reservedDigest === undefined ? 'nothing was reserved' : 'the existing reservation is unchanged';
  const makeSafe = (summary) => {
    const fences = [...summary.matchAll(fencePattern)];
    let original;
    // A body the checks below refuse anyway is left for them to report.
    if (fences.length !== 1) return summary;
    try { original = JSON.parse(fences[0][1]); } catch { return summary; }
    const blocked = uncarriable(original);
    if (blocked) fail(`character ${blocked.name} in ${blocked.finding ? `finding ${blocked.finding}` : 'the projection'} (${blocked.path}) can be written in JSON only as an escape GitHub may alter; ${untouched()}. ${original.recovery === undefined
      ? `Supply the body with that character written as ${blocked.name} in that text`
      : 'If that field is narrative text, prepare this recovery round again with --redact-narrative; a field redaction keeps, such as a file path, blocks the round and goes to the orchestrator'}`);
    const payload = fences[0][1].replace(/"[^"\\]*(?:\\.[^"\\]*)*"/g, (token) => hasUnsafeEscape(token) ? encodeToken(token) : token);
    if (canon(JSON.parse(payload)) !== canon(original)) fail(`encoded projection differs from the supplied projection; ${untouched()}`);
    const prose = (text) => text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => `U+${hex.toUpperCase()}`);
    const start = fences[0].index;
    const fence = fences[0][0];
    const payloadAt = fence.indexOf('\n') + 1;
    return prose(summary.slice(0, start)) + fence.slice(0, payloadAt) + payload
      + fence.slice(payloadAt + fences[0][1].length) + prose(summary.slice(start + fence.length));
  };
  const marker = read(o['marker-file']);
  const stages = ['kickoff', 'claim', 'explore', 'plan', 'implement', 'verify', 'challenge', 'review', 'security', 'integration'];
  if (!marker || typeof marker !== 'object' || Array.isArray(marker)
      || canon(Object.keys(marker).sort()) !== canon(['destination', 'round', 'run_id', 'sequence', 'stage'])
      || typeof marker.run_id !== 'string' || !/^[A-Za-z0-9._-]+$/.test(marker.run_id)
      || ['.', '..'].includes(marker.run_id) || !stages.includes(marker.stage)
      || marker.destination !== 'issue' || !Number.isSafeInteger(marker.round) || marker.round < 1
      || marker.sequence !== 1) fail('marker grammar: expected one issue round, positive round, sequence 1 and exactly five fields');
  // This helper publishes a single round comment. Oversized/split projections
  // remain a caller-side projection operation, never a partial registration.
  const markerLine = `<!-- dev-flow-v2-evidence: ${JSON.stringify({ run_id: marker.run_id, stage: marker.stage, round: marker.round, sequence: marker.sequence, destination: marker.destination })} -->`;
  if (!/^[^/\s]+\/[^/\s]+$/.test(o.repo) || !/^[0-9a-f]{40}$/.test(o.head)
      || !/^[1-9][0-9]*$/.test(o['actor-id']) || !Number.isSafeInteger(Number(o['actor-id']))
      || !/^[1-9][0-9]*$/.test(o.issue) || !Number.isSafeInteger(Number(o.issue))) fail('invalid repository, head, actor or issue');
  const runPath = realpathSync(o.run);
  const state = sh('bash', [monitor, 'state-path', '--repo-root', o['repo-root'], '--run-id', marker.run_id]);
  if (runPath !== join(dirname(state), 'run.json')) fail('run path is not canonical for the monitor');
  validateFile('run', runPath, 'existing run record');
  let run = read(runPath);
  const destination = resolveEvidenceDestination({
    runDir: dirname(runPath),
    conductorRoot: o['repo-root'],
    runId: marker.run_id,
    branch: o.branch,
    repo: o.repo,
    issue: o.issue,
  });
  const roundName = `${marker.stage}-r${marker.round}`;
  const adjudicationPath = join(dirname(runPath), 'adjudications', `${roundName}.json`);
  if (!existsSync(adjudicationPath)) fail(`round ${roundName} has no retained adjudication`);
  // The shared writer's strict run validation validates this adjudication.
  const adjudication = read(adjudicationPath);
  const passesDir = join(dirname(runPath), 'passes');
  const passes = existsSync(passesDir) ? readdirSync(passesDir, { withFileTypes: true }).filter((entry) => entry.isFile()).map((entry) => entry.name) : [];
  const receiptedPasses = (run.receipts ?? []).filter((receipt) => receipt.kind === 'pass' && receipt.file.startsWith(`${roundName}-`))
    .map((receipt) => `${receipt.file}.json`);
  if (!receiptedPasses.some((name) => passes.includes(name))) fail(`round ${roundName} has no retained pass with a run receipt`);
  const event = `evidence-${marker.destination}-${marker.stage}-r${marker.round}-s${marker.sequence}`;
  const persistedFile = join(dirname(state), `${event}.body.md`);
  let persistedBody;
  let reservation;
  try { reservation = read(state).actions.find((action) => action.event === event); }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  const reserved = reservation !== undefined;
  reservedDigest = reservation?.comment_auth?.payload_digest;
  // An orphan body has no reservation authority, including a torn write.
  if (reserved) {
    try { persistedBody = readFileSync(persistedFile, 'utf8'); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
  } else {
    rmSync(persistedFile, { force: true });
  }
  const bodyHead = `${markerLine}\n\n`;
  const suppliedSummary = o['body-file'] ? readFileSync(o['body-file'], 'utf8') : undefined;
  let body;
  if (replacing !== undefined) {
    if (!reserved) fail(`no reservation ${event} to replace`);
    if (persistedBody !== undefined && !persistedBody.startsWith(bodyHead)) fail('persisted body does not bind the canonical marker');
    const replacement = suppliedSummary ?? persistedBody?.slice(bodyHead.length);
    body = replacement === undefined ? undefined : bodyHead + makeSafe(replacement);
  } else if (persistedBody !== undefined) {
    // Reserved bytes are final, including those an older poster reserved
    // before it encoded anything.
    if (suppliedSummary !== undefined && persistedBody !== bodyHead + suppliedSummary && persistedBody !== bodyHead + makeSafe(suppliedSummary)) fail('caller body differs from persisted reserved body');
    body = persistedBody;
  } else if (suppliedSummary !== undefined) {
    // An older poster can stop after it reserved raw bytes and before it
    // copied them; those exact bytes still are the reserved body.
    const raw = bodyHead + suppliedSummary;
    body = reserved && sha(raw) === reservedDigest ? raw : bodyHead + makeSafe(suppliedSummary);
  }
  if (body === undefined) fail('body-file is required for a new publication');
  if (!body.startsWith(bodyHead)) fail('persisted body does not bind the canonical marker');
  const summary = body.slice(bodyHead.length);
  const fences = [...summary.matchAll(fencePattern)];
  if (fences.length !== 1 || /^\s*<!-- dev-flow-v2-evidence:/m.test(summary)) fail('body must contain exactly one fenced JSON projection and no evidence marker');
  const payload = fences[0][1];
  const projection = JSON.parse(payload);
  // Invariant 11: a recovery comment carries the JSON fence alone — no prose
  // and no table rendered from the live record.
  if ((projection.recovery !== undefined || projection.legacy_origin_proofs !== undefined) && summary.trim() !== fences[0][0]) {
    fail('recovery comment must contain the JSON fence alone without extra prose or rendered tables');
  }
  // One invariant binds the published round to all retained review evidence.
  const bindings = [
    { source: 'projection', run_id: projection.run_id, stage: projection.stage, round: projection.round, head: projection.reviewed_head },
    { source: 'adjudication', run_id: adjudication.run_id, stage: adjudication.stage, round: adjudication.round, head: adjudication.reviewed_head },
    ...receiptedPasses.map((name) => {
      const pass = passes.includes(name) ? read(join(passesDir, name)) : {};
      return { source: name, run_id: pass.run?.run_id,
        stage: pass.role === 'integrator' ? 'integration' : pass.payload?.stage,
        round: pass.role === 'integrator' ? pass.payload?.integration_round : pass.payload?.round, head: pass.head };
    }),
  ];
  const mismatch = bindings.find((binding) => binding.run_id !== marker.run_id || binding.stage !== marker.stage || binding.round !== marker.round || binding.head !== o.head);
  if (run.run_id !== marker.run_id || !run.stage_transitions.some((t) => t.stage === marker.stage) || mismatch) fail(`round evidence binding mismatch: ${mismatch?.source ?? 'run'} head ${mismatch?.head ?? 'missing'}; expected --head ${o.head} for ${marker.run_id}/${roundName}`);
  // Caller contract; the harvester authenticates the whole body and reads
  // retained local evidence rather than parsing this current-grammar fence.
  if (!Array.isArray(projection.passes) || !projection.passes.every((pass) => Array.isArray(pass?.payload?.findings))) fail('projection requires passes with payload.findings arrays');
  await validatePublicationProvenance({
    runDir: dirname(runPath),
    runPath,
    laneRoot: destination.laneRoot,
    conductorRoot: o['repo-root'],
    toolRepo: o['tool-repo'] ?? o['repo-root'],
    verifierRef: o['verifier-ref'] ?? null,
    // Only bytes this event already holds replay under their recorded
    // verifier; a newly supplied body is validated as a new publication.
    reservedReplay: reserved && (suppliedSummary === undefined || body === persistedBody || sha(body) === reservedDigest),
    stage: marker.stage,
    round: marker.round,
    head: o.head,
    receiptedPasses,
    adjudication,
    projection,
  });
  if (Buffer.byteLength(body, 'utf8') > 60000) fail('comment exceeds the 60,000-byte single-comment budget; split it by hand per review/SKILL.md (the helper posts single comments only)');
  // Scan the exact bytes that will be reserved and posted, marker included.
  const scanArgs = ['stdin', '--no-banner', '--redact'];
  const scanConfig = join(o['repo-root'], '.gitleaks.toml');
  if (existsSync(scanConfig)) scanArgs.push('--config', scanConfig);
  try {
    execFileSync('gitleaks', scanArgs, { cwd: o['repo-root'], input: body, encoding: 'utf8', stdio: ['pipe', 'ignore', 'ignore'] });
  } catch (error) {
    if (error.code === 'ENOENT') fail('gitleaks is required on PATH to scan evidence before reservation');
    fail(`gitleaks secret scan refused comment (detection or scanner failure, exit ${error.status ?? 'unknown'}); no reservation or POST`);
  }
  const laneRoot = destination.laneRoot;
  const origin = sh('git', ['-C', laneRoot, 'remote', 'get-url', 'origin']);
  const repoURL = sh('gh', ['repo', 'view', origin, '--json', 'url', '-q', '.url']);
  if (repoURL.toLowerCase() !== `https://github.com/${destination.repo}`.toLowerCase()) fail('repository does not match origin');
  const actor = JSON.parse(sh('gh', ['api', 'user']));
  if (actor.id !== Number(o['actor-id'])) fail('authenticated actor does not match requested actor');
  const common = ['--active-state', o['active-state'], '--run-id', marker.run_id, '--branch', destination.branch, '--generation', o.generation, '--repo-root', o['repo-root']];
  const digest = sha(body);
  const reserve = (payloadDigest, ...extra) => sh('bash', [monitor, 'reserve', '--state', state, '--event', event, '--action', 'comment', '--expected-head', o.head, '--writer', 'feature-owner', ...common, '--trusted-actor-id', o['actor-id'], '--evidence-role', o.role, '--evidence-finder', o.finder, '--marker', markerLine, '--payload-digest', payloadDigest,
    '--comment-lock-fd', '9', ...extra]);
  const persist = () => {
    const candidate = `${persistedFile}.candidate-${process.pid}`;
    try {
      writeFileSync(candidate, body, { flag: 'wx', mode: 0o600 });
      renameSync(candidate, persistedFile);
    } finally { rmSync(candidate, { force: true }); }
  };
  const ownAction = () => read(state).actions.find((a) => a.event === event);
  const registered = (record) => record.evidence_comments.some((c) => c.id === replacing || canon(c.marker) === canon(marker));
  // After a cancelled workflow only a note and the abandoning close remain.
  const refuseCancelled = (record) => {
    const { cancelled } = directiveState(record);
    if (cancelled) fail(`the workflow was cancelled by ${directiveLabel(cancelled)}; its evidence cannot be replaced`);
  };
  // A replacement is refused before any write unless the run is open, this
  // session owns its slate, and nobody has adopted or registered the comment.
  // Repeating a finished one finds its own digest adopted and changes nothing.
  let replacementPending = false;
  if (replacing !== undefined) {
    if (run.outcome !== null) fail(`run already ended with outcome ${run.outcome}; its evidence cannot be replaced`);
    refuseCancelled(run);
    const { root } = stateRoot(o['repo-root']);
    if (assertRunOwner(root, o.slate, marker.run_id) !== o.slate) fail(`run ${marker.run_id} is not owned by slate ${o.slate}`);
    checkSlateLock({ root, slate: o.slate, session: o.session });
    const action = ownAction();
    replacementPending = action.state === 'reserved' && !registered(run);
    if (!replacementPending && (action.comment_auth.payload_digest !== digest || action.postcondition?.comment_id !== replacing)) {
      fail(`comment ${replacing} cannot be replaced: evidence for ${event} is already adopted or registered`);
    }
  }
  if (!replacementPending) {
    reserve(digest);
    // Only a successful reservation makes these bytes authoritative. Publish
    // the complete copy atomically before any external POST can begin.
    if (persistedBody === undefined) persist();
  }
  const scratch = mkdtempSync(join(realpathSync(o['scratch-dir']), 'post-evidence-'));
  try {
    const bodyFile = join(scratch, 'body.md');
    const observed = join(scratch, 'observed.json');
    writeFileSync(bodyFile, body);
    const endpoint = `repos/${destination.repo}/issues/${destination.issue}/comments`;
    const fetchCandidates = () => {
      // Bound the complete destination read to 1000 comments. A full tenth
      // page is indeterminate, never permission to post from a partial set.
      const comments = [];
      for (let page = 1; page <= 10; page++) {
        const batch = JSON.parse(sh('gh', ['api', `${endpoint}?per_page=100&page=${page}`]));
        if (!Array.isArray(batch)) fail('comment fetch did not return an array');
        comments.push(...batch);
        if (batch.length < 100) return comments;
      }
      fail('candidate set exceeds bounded destination read');
    };
    const reconcile = (comments) => {
      const candidates = comments.filter((c) => Number.isSafeInteger(c.user?.id) && c.user.id > 0 && typeof c.body === 'string' && c.body.split(/\r?\n/, 1)[0] === markerLine)
        .map((c) => ({ comment_id: c.id, actor_id: c.user?.id ?? null, run_id: marker.run_id, head: o.head, role: o.role, finder: o.finder, marker: markerLine, payload_digest: sha(c.body), body: c.body }));
      const matched = candidates.some((c) => c.actor_id === actor.id);
      if (candidates.some((c) => c.actor_id !== actor.id)) process.stderr.write('post-evidence: untrusted matching marker ignored\n');
      writeFileSync(observed, JSON.stringify({ status: matched ? 'landed' : 'absent', event, action: 'comment', head: o.head, comments: candidates }));
      try {
        return sh('bash', [monitor, 'reconcile', '--state', state, '--event', event, '--observed', observed, ...common]);
      } catch (error) {
        const altered = candidates.filter((c) => c.actor_id === actor.id && c.payload_digest !== digest).sort((a, b) => a.comment_id - b.comment_id)[0];
        if (!altered || ownAction().state !== 'reserved' || registered(run)) throw error;
        fail(`${error.message.trim()}\n${recoveryAdvice(altered.comment_id)}`);
      }
    };
    // The command must still work after a caller removed its scratch files, so
    // it names a marker copy beside the persisted body and a fresh scratch root.
    const recoveryAdvice = (id) => {
      const markerCopy = join(dirname(state), `${event}.marker.json`);
      writeFileSync(markerCopy, `${JSON.stringify(marker)}\n`, { mode: 0o600 });
      const { root } = stateRoot(o['repo-root']);
      const known = (file, pick) => { try { return pick(readFileSync(file, 'utf8')); } catch { return undefined; } };
      const slate = known(join(root, 'runs', marker.run_id, 'owner-slate'), (text) => text.trim());
      if (!slate) return `The stored body of comment ${id} differs from the reserved body. No slate owns run ${marker.run_id}, so no owner can replace the comment; the orchestrator has to decide.`;
      const session = known(join(root, 'locks', `${slate}.json`), (text) => JSON.parse(text).session) ?? 'SESSION';
      const values = { ...o, 'repo-root': resolve(o['repo-root']), run: runPath, 'marker-file': markerCopy, 'scratch-dir': tmpdir(),
        'replace-comment': String(id), slate, session, ...(o['tool-repo'] && { 'tool-repo': resolve(o['tool-repo']) }) };
      const quote = (word) => /^[A-Za-z0-9_@%+=:,./-]+$/.test(word) ? word : `'${word.replaceAll("'", "'\\''")}'`;
      const words = names.filter((name) => name !== 'body-file' && values[name] !== undefined).flatMap((name) => [`--${name}`, values[name]]);
      return `The stored body of comment ${id} differs from the reserved body. To replace it, the slate owner runs this with RUN_RECORD_OWNER_TOKEN set${replacing === undefined ? '' : ', adding --body-file with the altered passage written another way'}:\n  ${[join(assetDir, 'post-evidence.sh'), ...words].map(quote).join(' ')}`;
    };
    let comments = fetchCandidates();
    if (replacementPending) {
      const target = comments.find((c) => String(c.id) === replacing);
      if (!target || target.user?.id !== actor.id || typeof target.body !== 'string' || target.body.split(/\r?\n/, 1)[0] !== markerLine) fail(`comment ${replacing} is not this actor's evidence comment for ${event}`);
      // The exact re-arm proves the actor, the bindings and the publication
      // lock, also for an edit that already landed. Every later step repeats
      // safely, and the run holds the record before anything has changed.
      reserve(reservedDigest);
      const storedDigest = sha(target.body);
      if (storedDigest === reservedDigest && digest !== reservedDigest) fail(`comment ${replacing} is intact: it still matches its reservation, so the ordinary command without --replace-comment adopts it`);
      const edit = target.body !== body;
      if (edit || reservedDigest !== digest) {
        const note = `evidence comment replacement: event ${event}, comment ${replacing}, stored body sha256 ${storedDigest} is to be replaced by sha256 ${digest}`;
        withMutex(runPath, () => {
          validateFile('run', runPath, 'existing run record');
          const record = read(runPath);
          if (record.outcome !== null || registered(record)) fail('run ended or registered this evidence before its replacement');
          refuseCancelled(record);
          if (record.interventions.some((entry) => entry.note === note)) return;
          record.interventions.push({ kind: 'other', at: resolveAt(undefined), note });
          writeValidated('run', runPath, record);
        });
        // The copy goes first, so a reworded body is on disk before the
        // reservation names it.
        persist();
        reserve(digest, '--replaces-digest', reservedDigest);
        if (edit) sh('gh', ['api', '-X', 'PATCH', `repos/${destination.repo}/issues/comments/${replacing}`, '-F', `body=@${bodyFile}`]);
        comments = fetchCandidates();
      }
    }
    let decision = reconcile(comments);
    if (decision === `retry ${event}` && replacing === undefined) {
      // On an ambiguous POST failure, stop; a re-arm fetches and adopts it.
      sh('gh', ['api', endpoint, '-F', `body=@${bodyFile}`]);
      comments = fetchCandidates();
      decision = reconcile(comments);
    }
    if (decision !== `adopt ${event}`) fail(`comment not adopted: ${decision}`);
    const action = read(state).actions.find((a) => a.event === event);
    const id = action?.postcondition?.comment_id;
    const comment = comments.find((c) => String(c.id) === id);
    if (!comment || comment.user?.id !== actor.id || comment.body !== body) fail('adopted comment readback conflicts with reservation');
    // Current-grammar evidence authentication covers the exact posted body,
    // including its marker, prose and fenced JSON.
    const payloadDigest = `sha256:${sha(comment.body)}`;
    withMutex(runPath, () => {
      validateFile('run', runPath, 'existing run record');
      run = read(runPath);
      const existing = run.evidence_comments.filter((c) => c.id === id || canon(c.marker) === canon(marker));
      if (existing.length) {
        if (existing.length !== 1 || existing[0].id !== id || existing[0].author_actor_id !== actor.id || existing[0].digest !== payloadDigest || canon(existing[0].marker) !== canon(marker)) fail('registration identity conflicts with adopted comment');
        // Login is display metadata: do not mutate the immutable chain on rename.
      } else {
        const prev = run.evidence_registrations.at(-1)?.digest ?? 'genesis';
        const content = { id, author_actor_id: actor.id, login: comment.user.login, payload_digest: payloadDigest, marker, registered_at: new Date().toISOString() };
        run.evidence_registrations.push({ seq: run.evidence_registrations.length, prev_digest: prev, digest: sha(canon({ ...content, prev_digest: prev })), ...content });
        run.evidence_comments.push({ id, author_actor_id: actor.id, login: content.login, digest: payloadDigest, marker });
        writeValidated('run', runPath, run);
      }
    });
    process.stdout.write(`${id}\n`);
  } finally { rmSync(scratch, { recursive: true, force: true }); }
} catch (error) {
  process.stderr.write(`post-evidence: ${error.message}\n`);
  process.exitCode = 2;
}
JS
runner=(node --input-type=module --eval "$js_source" "$asset_dir" "$@")
if [ -n "$run_file" ]; then
    command -v python3 >/dev/null 2>&1 || {
        echo 'post-evidence: python3 is required for the publication lock' >&2
        exit 2
    }
    # How long a second publisher waits for the first to finish its whole
    # transaction. A caller on a loaded host (or a test) may raise it. Only an
    # unset value takes the default; an empty one is refused like any other
    # invalid bound, and so is anything above a day, before the lock is opened.
    lock_wait="${POST_EVIDENCE_LOCK_WAIT_SECONDS-30}"
    case "$lock_wait" in
    '' | *[!0-9]* | 0* | ??????*) lock_wait=invalid ;;
    esac
    if [ "$lock_wait" = invalid ] || [ "$lock_wait" -gt 86400 ]; then
        echo 'post-evidence: POST_EVIDENCE_LOCK_WAIT_SECONDS must be a positive integer no greater than 86400' >&2
        exit 2
    fi
    runner=(python3 -B -c '
import fcntl, os, sys, time
wait = int(sys.argv.pop(1))
run = os.path.realpath(sys.argv[1])
if not os.path.isfile(run):
    sys.exit("post-evidence: run file does not exist")
fd = os.open(os.path.join(os.path.dirname(run), "post-evidence.lock"), os.O_CREAT | os.O_RDWR, 0o600)
if fd != 9:
    os.dup2(fd, 9)
    os.close(fd)
os.set_inheritable(9, True)
deadline = time.monotonic() + wait
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        time.sleep(0.1)
    # Checked before every retry: a contender that wakes past its deadline
    # gives up even if the lock has since been released.
    if time.monotonic() >= deadline:
        sys.stderr.write("post-evidence: publication lock unavailable after %d seconds\n" % wait)
        sys.exit(2)
os.execvp(sys.argv[2], sys.argv[2:])
' "$lock_wait" "$run_file" "${runner[@]}")
fi
exec "${runner[@]}"
