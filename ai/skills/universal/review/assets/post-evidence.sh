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
import { join, dirname } from 'node:path';
import { pathToFileURL } from 'node:url';
const [assetDir, ...args] = process.argv.slice(1);
const fail = (message) => { throw new Error(message); };
const options = {};
const names = ['repo', 'repo-root', 'run', 'branch', 'generation', 'active-state', 'head', 'actor-id', 'role', 'finder', 'issue', 'marker-file', 'body-file', 'scratch-dir', 'tool-repo', 'verifier-ref'];
const optionalNames = new Set(['body-file', 'tool-repo', 'verifier-ref']);
try {
  for (let i = 0; i < args.length; i += 2) {
    const name = args[i].replace(/^--/, '');
    if (!args[i].startsWith('--') || !names.includes(name) || !args[i + 1] || options[name]) fail('invalid or duplicate argument');
    options[name] = args[i + 1];
  }
  if (names.filter((name) => !optionalNames.has(name)).some((name) => !options[name])) fail('usage: post-evidence.sh --repo OWNER/REPO --repo-root DIR --run FILE --branch NAME --generation N --active-state FILE --head SHA --actor-id ID --role ROLE --finder FINDER --issue N --marker-file FILE [--body-file FILE] [--tool-repo DIR] [--verifier-ref SHA|TAG] --scratch-dir DIR');
  const o = options;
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
  const { withMutex, validateFile, writeValidated, resolveEvidenceDestination } = await import(pathToFileURL(join(assetDir, '../../dev-flow-support/assets/run-record.mjs')).href);
  const { validatePublicationProvenance } = await import(pathToFileURL(join(assetDir, 'prove-retained-origin.mjs')).href);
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
  let reserved = false;
  try { reserved = read(state).actions.some((action) => action.event === event); }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  // An orphan body has no reservation authority, including a torn write.
  if (reserved) {
    try { persistedBody = readFileSync(persistedFile, 'utf8'); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
  } else {
    rmSync(persistedFile, { force: true });
  }
  const suppliedBody = o['body-file'] ? `${markerLine}\n\n${readFileSync(o['body-file'], 'utf8')}` : undefined;
  if (persistedBody !== undefined && suppliedBody !== undefined && persistedBody !== suppliedBody) fail('caller body differs from persisted reserved body');
  const body = persistedBody ?? suppliedBody;
  if (body === undefined) fail('body-file is required for a new publication');
  if (!body.startsWith(`${markerLine}\n\n`)) fail('persisted body does not bind the canonical marker');
  const summary = body.slice(markerLine.length + 2);
  const fences = [...summary.matchAll(/```json\r?\n([\s\S]*?)\r?\n```/g)];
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
    reservedReplay: reserved,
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
  sh('bash', [monitor, 'reserve', '--state', state, '--event', event, '--action', 'comment', '--expected-head', o.head, '--writer', 'feature-owner', ...common, '--trusted-actor-id', o['actor-id'], '--evidence-role', o.role, '--evidence-finder', o.finder, '--marker', markerLine, '--payload-digest', digest,
    '--comment-lock-fd', '9']);
  // Only a successful reservation makes these bytes authoritative. Publish
  // the complete copy atomically before any external POST can begin.
  if (persistedBody === undefined) {
    const candidate = `${persistedFile}.candidate-${process.pid}`;
    try {
      writeFileSync(candidate, body, { flag: 'wx', mode: 0o600 });
      renameSync(candidate, persistedFile);
    } finally { rmSync(candidate, { force: true }); }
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
      return sh('bash', [monitor, 'reconcile', '--state', state, '--event', event, '--observed', observed, ...common]);
    };
    let comments = fetchCandidates();
    let decision = reconcile(comments);
    if (decision === `retry ${event}`) {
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
