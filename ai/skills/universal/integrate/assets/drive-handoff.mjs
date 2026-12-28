#!/usr/bin/env node
// drive-handoff.mjs — the body of drive-handoff.sh (harmon-devkit#1919). The
// wrapper's header is the documented contract: usage, the ordered steps, the
// exit list the stage-outcome table maps, and the resume rules.
import { readFileSync, writeFileSync, existsSync, lstatSync, readdirSync, realpathSync, mkdtempSync, rmSync, renameSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { createHash, randomBytes } from 'node:crypto'
import { basename, join, resolve, dirname } from 'node:path'
import { fork, spawn } from 'node:child_process'
import { isMainThread, MessageChannel, parentPort, receiveMessageOnPort, Worker, workerData } from 'node:worker_threads'
import { fileURLToPath, pathToFileURL } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const support = join(here, '../../dev-flow-support/assets')
const tool = 'drive-handoff.sh'
const usage = `usage: ${tool} --repo OWNER/REPO --pr N --slate ID --session ID --run-id ID [--result FILE --actor-id ID] [--adjudication FILE] [--codex-state FILE --codex-repo-dir DIR] [--sections LIST] [--repo-root DIR] [--owner-token TOKEN] [--command-timeout-ms N] [--promote] [--retry-catchup] [--allow-edited-root ID]... [--wait-seconds N] [--interval-seconds N]`
const EXIT = { rendered: 0, blocked: 2, judgment: 10, waiting: 11, retry: 12, notHandoff: 13, stale: 14, promoted: 20 }
const COMMAND_TIMEOUT_MS = 180_000
const COMMAND_GRACE_MS = 1000
const INTERRUPTS = ['SIGINT', 'SIGTERM', 'SIGHUP']

export const commandRunOptions = (root, defaultTimeout, options = {}) => ({
  cwd: root, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024, timeout: defaultTimeout, ...options,
})

// The child leads its group. A timeout kills the group even if its leader
// has exited, and a separate deadline closes pipes held open outside it.
export function superviseCommand(command, argv, { timeout, maxBuffer, encoding, input, ...options }, reply) {
  const deadline = performance.now() + timeout
  const child = spawn(command, argv, { ...options, detached: true })
  let group = child.pid
  let status = null
  let signal = null
  let error
  let closed = false
  let finished = false
  let size = 0
  let timeoutTimer, escalationTimer, drainTimer

  const signalGroup = (name, bestEffort = false) => {
    if (group === undefined) return false
    try {
      return process.kill(-group, name)
    } catch (failure) {
      // Darwin can deny a signal-0 probe for a group with only zombies.
      if (failure.code === 'ESRCH' || (name === 0 && failure.code === 'EPERM')) {
        group = undefined
        return false
      }
      if (!bestEffort) error = { code: failure.code, message: failure.message }
      return true
    }
  }
  const killGroup = (bestEffort) => {
    signalGroup('SIGKILL', bestEffort)
    group = undefined
  }
  const finish = () => {
    if (finished) return
    finished = true
    clearTimeout(timeoutTimer)
    clearTimeout(escalationTimer)
    clearTimeout(drainTimer)
    // Retire any remaining members before returning the result. The watchdog
    // must never keep a command's numeric group ID for a later request.
    killGroup(true)
    if (!closed) {
      for (const stream of child.stdio) stream?.destroy()
      child.unref()
    }
    reply({ status, signal, stdout: stdout(), stderr: stderr(), ...(error && { error }) })
  }
  const stopGroup = (name, code, stopAt = performance.now()) => {
    if (error) return
    clearTimeout(timeoutTimer)
    const message = { EINTR: `command interrupted by ${name}`, ETIMEDOUT: 'command timed out', ENOBUFS: 'command output exceeded maxBuffer' }
    error = { code, message: message[code] }
    if (name === 'SIGKILL') killGroup()
    else if (signalGroup(name)) {
      // Leave time within the same grace period to observe the final exit.
      const killAt = Math.min(deadline, stopAt + COMMAND_GRACE_MS / 2)
      escalationTimer = setTimeout(() => {
        escalationTimer = undefined
        killGroup()
        if (closed) finish()
      }, Math.max(0, killAt - performance.now()))
    }
    drainTimer = setTimeout(finish, Math.max(0, stopAt + COMMAND_GRACE_MS - performance.now()))
  }
  const capture = (stream) => {
    if (!stream) return () => null
    const chunks = []
    stream.on('data', (chunk) => {
      if (size > maxBuffer) return
      size += chunk.length
      chunks.push(chunk)
      if (size > maxBuffer) stopGroup('SIGKILL', 'ENOBUFS')
    })
    return () => Buffer.concat(chunks).toString(encoding)
  }
  const stdout = capture(child.stdout)
  const stderr = capture(child.stderr)
  child.on('error', (failure) => { error ??= { code: failure.code, message: failure.message } })
  child.on('exit', (code, name) => {
    status = code
    signal = name
    // Retire an empty group while an escaped pipe holder can still delay close.
    signalGroup(0)
  })
  child.on('close', () => {
    closed = true
    // The leader can close its pipes while a descendant ignores an interrupt.
    if (!escalationTimer || !signalGroup(0)) finish()
  })
  child.stdin?.on('error', () => {}) // Commands may exit without consuming input.
  child.stdin?.end(input)
  const arm = () => {
    const remaining = deadline - performance.now()
    if (remaining <= 0) stopGroup('SIGKILL', 'ETIMEDOUT', deadline)
    else timeoutTimer = setTimeout(arm, Math.min(Math.ceil(remaining), 2_147_483_647))
  }
  arm()
  return {
    pgid: group,
    interrupt: (name) => stopGroup(name, 'EINTR'),
    driverGone: () => {
      // EOF must override a forwarded signal and its pending escalation.
      killGroup()
      clearTimeout(timeoutTimer)
      clearTimeout(escalationTimer)
      clearTimeout(drainTimer)
      if (closed) finish()
      else drainTimer = setTimeout(finish, COMMAND_GRACE_MS)
    },
  }
}

// The handoff worker keeps run-record's synchronous execute contract. Only
// it waits on the rendezvous; the supervisor and the public PID stay live.
function runCommand(command, argv, options) {
  const ready = new Int32Array(new SharedArrayBuffer(4))
  workerData.port.postMessage({ command, argv, options, ready })
  Atomics.wait(ready, 0, 0)
  return receiveMessageOnPort(workerData.port).message
}

function watchCommands() {
  let active
  let closed = false
  const stop = () => {
    if (closed) return
    closed = true
    active?.driverGone()
    process.stdin.destroy()
    if (process.connected) process.disconnect()
  }
  const send = (message) => {
    if (process.connected) process.send(message, (error) => { if (error) stop() })
  }
  process.stdin.once('end', stop).once('error', stop).resume()
  process.on('message', ({ command, argv, options, interrupt }) => {
    if (closed) return
    if (interrupt) {
      active?.interrupt(interrupt)
      return
    }
    const reply = (result) => {
      active = undefined
      send(result)
    }
    try {
      active = superviseCommand(command, argv, options, reply)
      if (active.pgid !== undefined) send({ pgid: active.pgid })
    } catch (error) {
      reply({ status: null, signal: null, error: { code: error.code, message: error.message } })
    }
  })
}

class Stop extends Error {
  constructor(code, message, fields = {}) { super(message); this.code = code; this.fields = fields }
}
const stop = (code, message, fields) => { throw new Stop(code, message, fields) }
let scratch

function parse(argv) {
  const values = ['repo', 'pr', 'slate', 'session', 'run-id', 'result', 'actor-id', 'adjudication', 'codex-state', 'codex-repo-dir', 'sections', 'repo-root', 'owner-token', 'command-timeout-ms', 'wait-seconds', 'interval-seconds']
  const o = { promote: false, retryCatchup: false, allowEditedRoots: [] }
  for (let i = 0; i < argv.length; i++) {
    const raw = argv[i]
    if (!raw.startsWith('--')) stop(EXIT.blocked, usage)
    const name = raw.slice(2)
    if (name === 'promote') {
      if (o.promote) stop(EXIT.blocked, usage)
      o.promote = true
      continue
    }
    if (name === 'retry-catchup') {
      if (o.retryCatchup) stop(EXIT.blocked, usage)
      o.retryCatchup = true
      continue
    }
    if (name === 'allow-edited-root') {
      if (argv[i + 1] === undefined) stop(EXIT.blocked, usage)
      const val = argv[++i]
      if (!val || /\s/.test(val)) stop(EXIT.blocked, 'invalid --allow-edited-root')
      o.allowEditedRoots.push(val)
      continue
    }
    if (!values.includes(name) || argv[i + 1] === undefined || o[name] !== undefined) stop(EXIT.blocked, usage)
    o[name] = argv[++i]
  }
  if (['repo', 'pr', 'slate', 'session', 'run-id'].some((n) => !o[n])) stop(EXIT.blocked, usage)
  if (!o.promote && (!o.result || !o['actor-id'])) stop(EXIT.blocked, usage)
  if (o.adjudication && !o.result) stop(EXIT.blocked, '--adjudication requires --result')
  if (o.retryCatchup && !o.promote) stop(EXIT.blocked, '--retry-catchup requires --promote')
  if (o.result && !o['actor-id']) stop(EXIT.blocked, usage)
  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(o.repo) || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(o['run-id']) ||
      !/^[1-9][0-9]*$/.test(o.pr) || (o['actor-id'] !== undefined && !/^[1-9][0-9]*$/.test(o['actor-id']))) {
    stop(EXIT.blocked, 'invalid --repo, --run-id, --pr or --actor-id')
  }
  if (Boolean(o['codex-state']) !== Boolean(o['codex-repo-dir'])) stop(EXIT.blocked, '--codex-state and --codex-repo-dir go together')
  o.sections = (o.sections ?? 'policy-disclosure,deferred-findings').split(',')
  if (!o.sections.every((section) => /^[a-z][a-z-]*$/.test(section))) stop(EXIT.blocked, 'invalid --sections')
  o.token = o['owner-token'] ?? process.env.RUN_RECORD_OWNER_TOKEN
  if (!o.token) stop(EXIT.blocked, 'owner token required; acquire the slate lock first')
  const timeout = o['command-timeout-ms']
  if (timeout !== undefined && (!/^[1-9][0-9]*$/.test(timeout) || !Number.isSafeInteger(Number(timeout)))) {
    stop(EXIT.blocked, '--command-timeout-ms must be a positive safe integer')
  }
  const bound = (raw, label, fallback) => {
    if (raw === undefined) return fallback
    if (!/^[1-9][0-9]*$/.test(raw) || Number(raw) > 86_400) stop(EXIT.blocked, `${label} must be an integer from 1 to 86400`)
    return Number(raw)
  }
  o.waitSeconds = bound(o['wait-seconds'], '--wait-seconds', 3600)
  o.intervalSeconds = bound(o['interval-seconds'], '--interval-seconds', 30)
  return o
}

async function main(o, bind, note) {
  const root = realpathSync(o['repo-root'] ?? process.cwd())
  const timeout = Number(o['command-timeout-ms'] ?? COMMAND_TIMEOUT_MS)
  const run = (command, argv, options = {}) => runCommand(command, argv, commandRunOptions(root, timeout, options))
  const checkTimeout = (what, result, locks = [], publishLock, effectiveTimeout = timeout) => {
    if (result.error?.code === 'EINTR') throw result.error
    if (result.error?.code !== 'ETIMEDOUT') return
    const stale = publishLock ? [publishLock] : locks.filter(existsSync)
    const recovery = stale.length === 0 ? '' : `. After confirming no owner is running, remove any stale lock at ${stale.join(', ')} and re-run`
    throw Object.assign(new Error(`${what} timed out after ${effectiveTimeout} ms${recovery}`), { code: 'ETIMEDOUT' })
  }
  // Match the run-record helpers' synchronous execution contract.
  const execute = (command, argv, options) => {
    const result = run(command, argv, options)
    const operation = argv[0] === '--no-replace-objects' ? argv.slice(1) : argv
    checkTimeout([basename(command), ...operation.slice(0, 2).map((arg) => basename(arg))].join(' '), result)
    if (result.error) throw result.error
    if (result.status !== 0) throw Object.assign(new Error(`Command failed: ${command} ${argv.join(' ')}${result.stderr ? `\n${result.stderr}` : ''}`), result)
    return result.stdout
  }
  const must = (what, r, locks = []) => {
    checkTimeout(what, r, locks)
    if (r.stderr) process.stderr.write(r.stderr)
    // The failed step's own last line is the reason: its refusals are prose.
    const said = (r.stderr ?? '').trim().split('\n').at(-1)
    if (r.error || r.status !== 0) stop(EXIT.blocked, `${what} failed (exit ${r.status ?? r.signal ?? 'unknown'})${said ? `: ${said}` : ''}`)
    return r
  }
  const read = (p) => JSON.parse(readFileSync(p, 'utf8'))
  const sha = (bytes) => createHash('sha256').update(bytes).digest('hex')
  const { branchHead, assertRunOwner, checkSlateLock, stateRoot, resolveEvidenceDestination } = await import(pathToFileURL(join(support, 'run-record.mjs')).href)
  const { codexRequired, classifyIntegrationFinders } = await import(pathToFileURL(join(support, 'lib/integration-finder-requirements.mjs')).href)
  const { retainedAuthorities } = await import(pathToFileURL(join(support, 'lib/integrator-review-authority.mjs')).href)
  const validator = join(support, 'validate-result-schemas.mjs')
  const render = join(support, 'render-dev-flow.sh')

  // 1. The run identity every outcome is bound to, then owner authority.
  const common = must('git rev-parse', run('git', ['rev-parse', '--path-format=absolute', '--git-common-dir'])).stdout.trim()
  const gitDir = must('git rev-parse --git-dir', run('git', ['rev-parse', '--path-format=absolute', '--git-dir'])).stdout.trim()
  const directory = join(common, 'dev-flow-v2/runs', o['run-id'])
  const lane = branchHead(directory, root, execute)
  const pointerPath = join(common, 'dev-flow-v2/active', `${sha(Buffer.from(lane.branch, 'utf8'))}.json`)
  const pointer = existsSync(pointerPath) ? read(pointerPath) : null
  const runPath = join(directory, 'run.json')
  const recordLocks = [`${runPath}.wlock`, `${runPath}.wlock.break`]
  const registry = join(common, 'dev-flow-v2/locks/registry')
  const writerLocks = [...recordLocks, `${registry}.wlock`, `${registry}.wlock.break`]
  const record = () => read(runPath)
  const entry = record()
  const alreadyPromoted = o.promote && entry.outcome === 'ready-for-review' && entry.promotion?.head === lane.head
  const pointerValid = pointer?.run_id === o['run-id'] && Number.isInteger(pointer?.generation) && pointer.generation >= 1
  if (!alreadyPromoted && !pointerValid) stop(EXIT.blocked, `run ${o['run-id']} is not the active run of branch ${lane.branch}`)
  if (alreadyPromoted && pointer && !pointerValid) stop(EXIT.blocked, `run ${o['run-id']} is not the active run of branch ${lane.branch}`)
  const generation = pointerValid ? pointer.generation : 1
  const contextRef = (headValue) => ({ run: { run_id: o['run-id'], generation }, head: headValue })
  bind(contextRef(lane.head))
  if (!alreadyPromoted && entry.outcome !== null) stop(EXIT.blocked, `run already ended with outcome ${entry.outcome}`)
  const { root: state } = stateRoot(root, execute)
  assertRunOwner(state, o.slate, o['run-id'])
  checkSlateLock({ root: state, slate: o.slate, session: o.session, ownerToken: o.token }, execute)
  if (entry.stage_transitions.at(-1).stage !== 'integration') stop(EXIT.blocked, `the run's active stage is ${entry.stage_transitions.at(-1).stage}, not integration`)
  if (entry.pr?.number !== Number(o.pr)) stop(EXIT.blocked, `the run is bound to PR ${entry.pr ? `#${entry.pr.number}` : 'nothing'}, not #${o.pr}`)
  const writer = (command, ...a) => must(`run-record ${command}`, run(process.execPath, [join(support, 'run-record.mjs'), command, '--slate', o.slate, '--session', o.session, '--run-id', o['run-id'], ...a], { env: { ...process.env, RUN_RECORD_OWNER_TOKEN: o.token } }), writerLocks)
  const destination = resolveEvidenceDestination({
    runDir: directory,
    conductorRoot: root,
    runId: o['run-id'],
    branch: lane.branch,
    repo: o.repo,
    slate: o.slate,
    execute,
  })
  const issue = String(destination.issue)
  const statePath = join(directory, 'drive-handoff.json')
  const readState = () => (existsSync(statePath) ? read(statePath) : null)
  const writeState = (nextState) => {
    const candidate = `${statePath}.tmp.${process.pid}`
    writeFileSync(candidate, `${JSON.stringify(nextState, null, 2)}\n`)
    renameSync(candidate, statePath)
  }
  const policy = o.promote ? read(join(directory, 'policy.json')) : null
  // Caps reach the gates through the reader in the names they expect: a v3
  // projection's fix-push cap is --remediation-cap (harmon-devkit#2268). A v3
  // projection is accepted but stops here as indeterminate until its finders
  // resolve; reading its absent stages.integration would drop the Codex gate.
  let policyCaps = {}
  if (policy) {
    const { stageRounds, requireStageResolution } = await import(pathToFileURL(join(support, 'devflow-policy.mjs')).href)
    try { requireStageResolution(policy) } catch (error) { stop(EXIT.blocked, `policy.json: ${error.message}`) }
    policyCaps = stageRounds(policy)
  }
  const resultFile = o.result ? resolve(root, o.result) : null
  const passesDir = join(directory, 'passes')
  const hasIntegratorPass = existsSync(passesDir) && readdirSync(passesDir).some((file) => /^integration-r[1-9][0-9]*-integrator\.json$/.test(file))
  const codexStatePath = o['codex-state'] ? resolve(root, o['codex-state']) : undefined
  const codexRepoDir = o['codex-repo-dir'] ? resolve(root, o['codex-repo-dir']) : undefined
  let currentHead = lane.head
  let renderedHead

  if (!alreadyPromoted && !resultFile) {
    const integrationCap = policyCaps.integration
    const needCodex = codexRequired(entry, policy, integrationCap)
    const hasSettledAuthority = (entry.interventions ?? []).some((item) => item?.kind === 'other' && typeof item?.note === 'string' && item.note.startsWith('integration-review-authority v1 settle '))
    const checkerOnlyFastPath = !hasIntegratorPass && !hasSettledAuthority && needCodex && Number.isInteger(integrationCap) && integrationCap > 0 && Boolean(codexStatePath && codexRepoDir)
    if (!checkerOnlyFastPath) {
      stop(EXIT.blocked, 'omitting --result requires a genuine checker-only run (no integrator passes in passes/, no settled review history, codex-cloud required, positive integration cap, and --codex-state/--codex-repo-dir)')
    }
  }

  if (!alreadyPromoted && resultFile) {
  // 2. The bounded integrator result, validated and consumed as is.
  let bytes
  try { bytes = readFileSync(resultFile) } catch { stop(EXIT.blocked, `result not found: ${o.result}`) }
  must('result validation', run(process.execPath, [validator, 'envelope', resultFile, '--run-id', o['run-id'], '--initiated-by', entry.initiated_by]))
  const result = JSON.parse(bytes.toString('utf8'))
  if (result.role !== 'integrator') stop(EXIT.blocked, `the result is a ${result.role} result, not an integrator result`)
  // One commit on an open draft: the result's head, the branch head and the
  // PR head (unless --promote is resuming a landed catch-up after Steps 4-7 already completed).
  const prView = (allowPromotedResume = false, expectedHead = result.head) => {
    const pr = JSON.parse(must('gh pr view', run('gh', ['pr', 'view', o.pr, '--repo', o.repo, '--json', 'state,isDraft,headRefOid'])).stdout)
    if (!/^[0-9a-f]{40}$/.test(pr?.headRefOid ?? '')) stop(EXIT.blocked, `the read of PR #${o.pr} returned no head`)
    if (pr.headRefOid !== expectedHead) stop(EXIT.stale, `the PR head is ${pr.headRefOid}, not the result's head ${expectedHead}; a result is receipted before its head moves`)
    if (pr.state !== 'OPEN' || (!allowPromotedResume && pr.isDraft !== true)) stop(EXIT.blocked, `PR #${o.pr} is not an open draft (state ${pr.state}, isDraft ${pr.isDraft})`)
    return pr
  }
  const payload = result.payload
  const round = payload.integration_round
  const name = `integration-r${round}-integrator`
  const passPath = join(directory, 'passes', `${name}.json`)
  const adjudicationPath = join(directory, 'adjudications', `integration-r${round}.json`)
  const retained = () => record().receipts.some((receipt) => receipt.kind === 'pass' && receipt.file === name) && existsSync(passPath) && readFileSync(passPath).equals(bytes)
  const digest = sha(bytes)
  const recorded = () => {
    const stored = readState()
    return stored?.result === digest ? stored : {}
  }
  const confirm = (fields) => {
    const existing = readState()
    const base = existing?.result === digest ? existing : (existing?.catchup !== undefined ? { catchup: existing.catchup } : {})
    writeState({ ...base, result: digest, ...fields })
  }
  const alreadyRendered = () => recorded().receipt !== undefined && retained() && recorded().body !== undefined &&
    (payload.findings.length === 0 || (recorded().adjudication !== undefined && recorded().evidence !== undefined))
  const priorForResult = readState()?.catchup
  const resumingLandedCatchup = Boolean(o.promote && priorForResult?.status === 'landed' &&
    priorForResult.requested_head === result.head && /^[0-9a-f]{40}$/.test(priorForResult.result_head ?? '') &&
    priorForResult.result_head !== priorForResult.requested_head &&
    (lane.head === priorForResult.requested_head || lane.head === priorForResult.result_head) && alreadyRendered())
  if (!resumingLandedCatchup && result.head !== lane.head) stop(EXIT.stale, `the result reviewed ${result.head}, but ${lane.branch} is at ${lane.head}`)
  // Integrator passes and review cycles are counted by their own fields only.
  note({ kind: 'record', ref: `integrator-pass ${round}` })
  for (const cycle of [payload.codex_cycle && { finder: 'codex-cloud', ...payload.codex_cycle }, ...(payload.finder_cycles ?? [])].filter(Boolean)) {
    note({ kind: 'review', ref: `${cycle.finder} cycle ${cycle.cycle}${cycle.carried ? ' (carried)' : ''}` })
  }
  // Every outcome for a result with findings carries the finding set.
  for (const finding of payload.findings) note({ kind: 'review', ref: finding.id })
  const initialPr = prView(Boolean(o.promote && alreadyRendered()), resumingLandedCatchup ? priorForResult.result_head : result.head)
  if (!resumingLandedCatchup && !(o.promote && !initialPr.isDraft && alreadyRendered())) {
  const collection = payload.collection
  if (!collection) stop(EXIT.notHandoff, 'the result carries no payload.collection record, so it is not the bounded integrator result (harmon-devkit#1897)')
  const next = collection.next_action
  const open = collection.incomplete.join(', ')
  const named = (...predicates) => predicates.some((predicate) => collection.incomplete.includes(predicate))
  // The receipt admits no pending observation.
  const pending = named('ci-pending', 'review-pending', 'read-failed')
  // What an incomplete collection owes once no judgment is owed: the rule
  // ai/agents/integrator.md applies when it stamps a result with no findings.
  const owes = () => {
    if (!pending && named('head-moved')) return { kind: 'stop', reason: `Collection stopped: ${open}` }
    if (pending || !named('activity-moved')) return { kind: 'wait', event: open, responsible: 'orchestrator', overdue_after_seconds: 900 }
    if (collection.trigger === 'collection-retry') return { kind: 'stop', reason: `Collection retry spent: ${open}` }
    return { kind: 'retry', retry_key: 'integrator-collection', attempt: 1, max_attempts: 2 }
  }
  // One invariant: a judgment is requested in exactly one place, step 5, for
  // a retained result whose findings have no recorded adjudication, whatever
  // its next_action says. Every other stop that answers with the result's
  // next_action therefore never asks for a decision it could not record (a
  // result the receipt cannot admit) or one the record already holds: a
  // judgment request there becomes what the collection still owes.
  const exits = { wait: EXIT.waiting, retry: EXIT.retry, stop: EXIT.notHandoff }
  const respond = (message) => {
    const action = next.kind === 'request-judgment' ? owes() : next
    stop(exits[action.kind] ?? EXIT.notHandoff, message, exits[action.kind] ? { next_action: action } : {})
  }
  // Only a result the receipt can admit goes on: `continue`, or a judgment
  // request with nothing pending. Any other result is answered here, and
  // nothing is retained.
  if (result.status === 'blocked') stop(EXIT.notHandoff, `the result is blocked${open ? ` (incomplete: ${open})` : ''}`, next.kind === 'stop' ? { next_action: next } : {})
  if (pending || (next.kind !== 'continue' && next.kind !== 'request-judgment')) {
    respond(`the result's next action is ${next.kind}${open ? ` and its collection is incomplete (${open})` : ''}; nothing is retained`)
  }

  // 3. Review activity is the readiness gate's five-surface fingerprint,
  // computed here from one read with the gate's own projections, so the value
  // this command's body edit must leave can be derived instead of read back.
  const gh = (...argv) => must(`gh ${argv[0]} ${argv.at(-1).slice(0, 60)}`, run('gh', argv)).stdout
  // The gate's load_status_rules and its comment filter (harmon-devkit#1787).
  const activityFilter = join(here, 'comment-activity.jq')
  let statusRules
  const loadStatusRules = (base) => {
    if (!/^[0-9a-fA-F]{40}$/.test(base ?? '')) return '[]'
    const unused = (why) => { process.stderr.write(`${tool}: ${why} at ${base}; every comment counts in full\n`); return '[]' }
    // The gate's own decoder, so both refuse the same broken content.
    let step = run('gh', ['api', `repos/${o.repo}/contents/agent-registry.json?ref=${base}`, '--jq', '.content'])
    checkTimeout('gh api agent-registry.json', step)
    // A repository without the file declares nothing: nothing to report.
    if (step.status !== 0 && run('jq', ['-e', '-s', '.[0].status == "404"'], { input: step.stdout ?? '' }).status === 0) return '[]'
    if (step.status === 0) step = run('base64', ['-d'], { input: step.stdout })
    if (step.status === 0) step = run('jq', ['-s', '-c', '--arg', 'job', 'rules', '--argjson', 'rules', '[]', '-f', activityFilter], { input: step.stdout })
    if (step.status !== 0) return unused('cannot read agent-registry.json')
    if (step.stdout.trim() === 'null') return unused('status_comments in agent-registry.json is malformed')
    return step.stdout.trim()
  }
  const surfaces = () => {
    const [owner, repository] = o.repo.split('/')
    const list = (path) => gh('api', '--paginate', '--slurp', `repos/${o.repo}/${path}`)
    const pr = JSON.parse(gh('api', `repos/${o.repo}/pulls/${o.pr}`))
    if (typeof pr.title !== 'string' || (pr.body !== null && typeof pr.body !== 'string') || typeof pr.head?.sha !== 'string') stop(EXIT.blocked, 'the PR object carries no usable title, body and head')
    // Every read of the surfaces is a read of the head too: a push that lands
    // after the last head check, the publish's own included, stops here.
    if (pr.head.sha !== result.head) stop(EXIT.stale, `the PR head is ${pr.head.sha}, not the result's head ${result.head}; collect again on the new head`)
    const comments = 'add // [] | map({id, u:.user.login, b:.body, t:.updated_at}) | sort_by(.id)'
    statusRules ??= loadStatusRules(pr.base?.sha)
    // The four fingerprint lines that are not the title and body.
    return { title: pr.title, body: pr.body ?? '', lines: [
      project('-c', 'add // [] | map({id, u:.user.login, s:.state, b:.body, t:.submitted_at}) | sort_by(.id)', list(`pulls/${o.pr}/reviews`)),
      must('jq', run('jq', ['-c', '--arg', 'job', 'activity', '--argjson', 'rules', statusRules, '-f', activityFilter], { input: list(`issues/${o.pr}/comments`) })).stdout.trimEnd(),
      project('-c', comments, list(`pulls/${o.pr}/comments`)),
      project('-c', '[.[].data.repository.pullRequest.reviewThreads.nodes[]] | map({id, r:.isResolved}) | sort_by(.id)',
        gh('api', 'graphql', '--paginate', '--slurp', '-F', `owner=${owner}`, '-F', `name=${repository}`, '-F', `pr=${o.pr}`, '-f',
          'query=query($owner:String!,$name:String!,$pr:Int!,$endCursor:String){repository(owner:$owner,name:$name){pullRequest(number:$pr){reviewThreads(first:100,after:$endCursor){pageInfo{hasNextPage endCursor} nodes{id isResolved comments(first:1){nodes{databaseId}}}}}}}')),
    ] }
  }
  const project = (flags, filter, input) => must('jq', run('jq', [flags, filter], { input })).stdout.trimEnd()
  const text = (value) => sha(Buffer.from(value, 'utf8'))
  const activityOf = (seen, body = seen.body) => text([project('-cS', '.', JSON.stringify({ title: seen.title, body })), ...seen.lines].map((line) => `${line}\n`).join(''))
  // One invariant for every external effect of this result: this command
  // records the effect in drive-handoff.json the moment it is confirmed, and
  // before any further read: the retained receipt, the recorded adjudication,
  // the evidence comment, the published body. A restart adopts an effect
  // exactly when the live state matches that record or the renderer's
  // reservation or completion for this publish, and otherwise takes the stop.
  const lost = (what) => stop(EXIT.blocked, `this command recorded ${what} for this result, but the run record no longer shows it`)
  // The PR body outside the managed sections this command publishes.
  const outside = (body) => o.sections.reduce((text, section) => text.replace(new RegExp(`<!-- dev-flow:begin:${section} -->[\\s\\S]*?<!-- dev-flow:end:${section} -->`, 'g'), ''), body)
  // What a read shows apart from the managed sections of the body: the title,
  // the four non-body fingerprint lines, and the body text outside them.
  const around = (seen) => ({ title: seen.title, lines: text(seen.lines.join('\n')), outside: text(outside(seen.body).trimEnd()) })
  const samePublish = (proof) =>
    proof?.repo === o.repo && proof.pr === Number(o.pr) && proof.head === result.head &&
    JSON.stringify(proof.sections) === JSON.stringify(o.sections)
  const intended = (own) => {
    const file = join(directory, '.publish-state.json')
    const held = existsSync(file) ? read(file) : null
    const legacy = held?.run_id === undefined && held?.reservation_id === undefined
    const bound = own.publish_id !== undefined && held?.run_id === o['run-id'] && held.reservation_id === own.publish_id
    return samePublish(held) && (legacy || bound) ? held.intended_fingerprint : undefined
  }
  const completed = (own) => {
    if (!own.publish_id) return undefined
    let proof
    try {
      proof = read(join(directory, '.publish-completion.json'))
    } catch {
      return undefined
    }
    if (samePublish(proof) && proof.run_id === o['run-id'] && proof.reservation_id === own.publish_id) {
      return proof.body_fingerprint
    }
  }
  // The PR body can take this result's handoff when review activity is what
  // the result last saw, or when the only difference is this command's own
  // publish: nothing outside the managed sections moved since the read it
  // recorded before the edit, and the live body is exactly the body a
  // confirmed publish reported or the one the renderer reserved or completed.
  // Both must hold: the digest alone would adopt a body
  // the renderer merged over someone else's edit outside the sections. Any
  // other live body is the moved-activity stop: never adopted, never rendered
  // over. No section it publishes may also be written by hand outside the
  // managed markers.
  const publishable = () => {
    prView()
    const seen = surfaces()
    const live = activityOf(seen)
    const own = recorded()
    const mine = own.publishing !== undefined && JSON.stringify(own.publishing) === JSON.stringify(around(seen)) &&
      [own.body, intended(own), completed(own)].includes(text(seen.body))
    if (live !== collection.snapshot.activity && !mine) {
      stop(EXIT.stale, `review activity is ${live}, not the result's final snapshot ${collection.snapshot.activity}; collect again before the handoff continues`)
    }
    const lines = outside(seen.body).split(/\r?\n/)
    for (const section of o.sections) {
      const heading = must(`render ${section}`, run('bash', [render, section, '--record', directory])).stdout.split('\n').find((line) => line.startsWith('## '))
      if (heading && lines.includes(heading)) {
        stop(EXIT.blocked, `the PR body has a hand-written "${heading}" section outside the managed markers; publishing would leave two. Move its entries into the run record and remove it, then collect again`)
      }
    }
    return seen
  }
  // A result not yet retained is checked first, so a stale one never is.
  if (!retained()) publishable()

  // 4. Retain the result. The writer validates the whole run record on every
  // call, so an invalid record (a hand-written settlement, for one) stops here
  // and is never published from. An identical replay is a no-op; a duplicate
  // wakeup answers exit 0 and retains nothing, which is not a pass to hand off.
  if (recorded().receipt !== undefined) {
    if (!retained()) lost('a receipt')
  } else {
    writer('receipt', '--pass', resultFile, ...(o['codex-state'] ? ['--codex-state', resolve(root, o['codex-state']), '--codex-repo-dir', resolve(root, o['codex-repo-dir'])] : []))
    if (!retained()) stop(EXIT.notHandoff, 'the receipt retained no pass for this result (a duplicate wakeup over unchanged state): nothing new to hand off')
    confirm({ receipt: name })
  }
  note({ kind: 'receipt', ref: name })

  // 5. Adjudication is the owner's: record a supplied document, never write
  // one. A supplied file goes to the writer, which refuses a different one for
  // an adjudicated round, unless it is byte for byte the one already recorded.
  const adjudicated = () => existsSync(adjudicationPath) ? sha(readFileSync(adjudicationPath)) : undefined
  const supplied = o.adjudication ? resolve(root, o.adjudication) : undefined
  if (recorded().adjudication !== undefined && adjudicated() !== recorded().adjudication) lost('an adjudication')
  if (supplied && !(existsSync(supplied) && sha(readFileSync(supplied)) === recorded().adjudication)) writer('adjudicate', '--file', supplied)
  if (adjudicated() !== undefined && recorded().adjudication === undefined) confirm({ adjudication: adjudicated() })
  if (adjudicated() === undefined && payload.findings.length > 0) {
    // Findings owe an adjudication whatever the verdict: a clean result can
    // carry findings whose dispositions were already applied.
    stop(EXIT.judgment, `${payload.findings.length} finding(s) of ${name} have no adjudication; re-run with --adjudication FILE`, next.kind === 'request-judgment' ? { next_action: next } : {})
  }

  // 6. The adjudicated round's evidence, published once.
  const marker = { run_id: o['run-id'], stage: 'integration', round, sequence: 1, destination: 'issue' }
  const evidenced = () => record().evidence_comments.find((comment) => ['run_id', 'stage', 'round', 'destination'].every((key) => comment.marker?.[key] === marker[key]))?.id
  if (recorded().evidence !== undefined && evidenced() !== recorded().evidence) lost('an evidence comment')
  if (adjudicated() !== undefined && recorded().evidence === undefined && evidenced() !== undefined) confirm({ evidence: evidenced() })
  if (adjudicated() !== undefined && recorded().evidence === undefined) {
    scratch = mkdtempSync(join(tmpdir(), 'drive-handoff-'))
    const table = must('render round-table', run('bash', [render, 'round-table', '--record', directory, '--stage', 'integration', '--round', String(round)])).stdout.trimEnd()
    const projection = { run_id: o['run-id'], stage: 'integration', round, reviewed_head: result.head, passes: [read(passPath)], adjudication: read(adjudicationPath).adjudications }
    writeFileSync(join(scratch, 'marker.json'), JSON.stringify(marker))
    // Scan and redact the complete comment, the JSON with the table, before
    // it is posted: each span the scanner detects becomes the placeholder
    // render-dev-flow.mjs uses for its own projections. post-evidence.sh scans
    // the same bytes with the same rules and refuses whatever is left.
    const rules = join(root, '.gitleaks.toml')
    const redact = (value) => JSON.parse(must('gitleaks detect', run('gitleaks', ['detect', '--pipe', '--no-banner', '--exit-code', '0', '--report-format', 'json', '--report-path', '-',
      ...(existsSync(rules) ? ['--config', rules] : [])], { input: value })).stdout).reduce((clean, found) => clean.split(found.Secret).join(`[REDACTED:${found.RuleID}]`), value)
    writeFileSync(join(scratch, 'round.md'), redact(`**Dev flow v2 — integration round ${round}** · run \`${o['run-id']}\`\n\n${table}\n\n\`\`\`json\n${JSON.stringify(projection, null, 2)}\n\`\`\`\n`))
    must('post-evidence', run('bash', [join(here, '../../review/assets/post-evidence.sh'), '--repo', destination.repo, '--repo-root', root, '--run', runPath, '--branch', destination.branch,
      '--generation', String(pointer.generation), '--active-state', pointerPath, '--head', result.head, '--actor-id', o['actor-id'], '--role', 'integrator', '--finder', 'integrator',
      '--issue', issue, '--marker-file', join(scratch, 'marker.json'), '--body-file', join(scratch, 'round.md'), '--scratch-dir', scratch]), recordLocks)
    if (evidenced() === undefined) stop(EXIT.blocked, `post-evidence returned without registering the integration round ${round} marker`)
    confirm({ evidence: evidenced() })
  }

  // An incomplete collection is never a completed handoff. Its judgment, where
  // one was owed, is recorded by now, so the answer is what it still owes.
  if (!collection.complete) {
    respond(`${name} is ${adjudicated() !== undefined ? 'adjudicated and evidenced' : 'retained'}, and its collection still owes: ${open}. Collect again once that is settled`)
  }

  // 7. The PR body, once it can still take this result.
  const before = publishable()
  // Keep the reservation identity on retry so a no-op can finish the same
  // reservation. Bind it before calling the renderer, alongside the activity
  // from before the edit.
  const publishing = around(before)
  const own = recorded()
  const publishId = (JSON.stringify(own.publishing) === JSON.stringify(publishing) && own.publish_id) || randomBytes(16).toString('hex')
  confirm({ publishing, publish_id: publishId })
  const published = run('bash', [render, 'publish', '--record', directory, '--repo', o.repo, '--pr', o.pr, '--head', result.head,
    '--sections', o.sections.join(','), '--reservation-id', publishId])
  checkTimeout('render publish', published, [], join(directory, '.publish-lock'))
  if (published.stderr) process.stderr.write(published.stderr)
  let answer
  try { answer = JSON.parse(published.stdout) } catch { stop(EXIT.blocked, `render-dev-flow publish printed no result (exit ${published.status ?? published.signal})`) }
  if (published.status !== 0 || answer.status !== 'published') {
    stop(['head-mismatch', 'head-changed-during-publish'].includes(answer.reason) ? EXIT.stale : EXIT.blocked, `render-dev-flow publish blocked: ${answer.reason}: ${answer.detail}`)
  }
  // The published body, recorded as the publish reports it and before any
  // further read: a death or a failed read below leaves it to adopt.
  confirm({ body: answer.fingerprint, publish_id: undefined })
  // Never adopt a read taken after the publish as this command's own activity,
  // whether or not the publish changed the body. What the publish must leave
  // is derived: the pre-publish read, with the body the publish verified,
  // changed only inside the managed sections. A later read that differs holds
  // someone else's activity, and the published body is no longer this
  // command's to adopt.
  const after = surfaces()
  const refuse = (message) => { confirm({ body: undefined }); stop(EXIT.stale, message) }
  if (text(after.body) !== answer.fingerprint || outside(after.body).trimEnd() !== outside(before.body).trimEnd()) {
    refuse('the PR body is not the pre-publish body with only this command\'s managed sections changed; collect again before the handoff continues')
  }
  if (activityOf(after) !== activityOf(before, after.body)) refuse('review activity moved while the PR body was published; collect again before the handoff continues')
  if (!o.promote) return { detail: `Handoff rendered for ${name}${adjudicated() !== undefined ? ', adjudicated and evidenced' : ' (no findings, no adjudication)'}. Run the integration exit (dev-flow-exit.sh --stage integration), then the handoff check.${answer.changed ? ' The PR body edit re-triggers the guard checks: read CI on this head again first.' : ''}` }
  } else if (o.adjudication) {
    const supplied = resolve(root, o.adjudication)
    if (!existsSync(supplied) || !existsSync(adjudicationPath) || sha(readFileSync(supplied)) !== sha(readFileSync(adjudicationPath))) {
      stop(EXIT.blocked, `--adjudication ${o.adjudication} cannot be ignored when result handoff steps are skipped`)
    }
  }
  renderedHead = result.head
  currentHead = resumingLandedCatchup ? priorForResult.result_head : result.head
  }

  // 8. Resumable readiness gate, base catch-up, carried review, and promotion.
  const { mapStageExit } = await import(pathToFileURL(join(support, 'lib/stage-outcome.mjs')).href)
  const recordCatchup = (catchup) => {
    const existing = readState() ?? {}
    writeState({ ...existing, catchup })
  }
  const waitTimeout = o['command-timeout-ms'] ? timeout : Math.max(timeout, (o.waitSeconds + 60) * 1000)
  const promoteTimeout = o['command-timeout-ms'] ? timeout : Math.max(timeout, policy.stages?.integration?.expected_activity ? 1_080_000 : 720_000)
  const integrationCap = policyCaps.integration
  const remediationCap = policyCaps.remediation
  const integrationExemptCap = policyCaps.integration_exempt
  if (!alreadyPromoted && (!Number.isInteger(integrationCap) || integrationCap < 0 || !Number.isInteger(remediationCap) || remediationCap < 0)) {
    stop(EXIT.blocked, 'policy.json does not carry valid non-negative integer integration/remediation caps')
  }
  const needCodex = codexRequired(entry, policy, integrationCap)

  const readPrState = () => {
    const pr = JSON.parse(must('gh pr view', run('gh', ['pr', 'view', o.pr, '--repo', o.repo, '--json', 'state,isDraft,headRefOid,baseRefName,headRefName'])).stdout)
    if (!/^[0-9a-f]{40}$/.test(pr?.headRefOid ?? '')) stop(EXIT.blocked, `the read of PR #${o.pr} returned no head`)
    if (pr.state !== 'OPEN') stop(EXIT.notHandoff, `PR #${o.pr} is not open (state ${pr.state})`)
    return pr
  }

  const assertLaneBranchCheckedOut = () => {
    const sym = run('git', ['symbolic-ref', '-q', 'HEAD'])
    checkTimeout('git symbolic-ref', sym)
    const headRef = sym.status === 0 ? sym.stdout.trim() : ''
    if (headRef !== `refs/heads/${lane.branch}`) {
      stop(EXIT.blocked, `repo root ${root} is checked out at ${headRef || 'detached HEAD'}, not lane branch refs/heads/${lane.branch}`)
    }
  }

  const readPrRestMeta = (expectedHead) => {
    const prRestMeta = JSON.parse(must('gh api pull', run('gh', ['api', `repos/${o.repo}/pulls/${o.pr}`])).stdout)
    if (prRestMeta.state !== 'open' || prRestMeta.head?.sha !== expectedHead) {
      stop(EXIT.stale, `PR #${o.pr} moved while syncing head ${expectedHead} (head ${prRestMeta.head?.sha})`)
    }
    return { fetchUrl: prRestMeta.head?.repo?.clone_url || 'origin', headRef: prRestMeta.head?.ref || prBefore.headRefName }
  }

  const syncCheckouts = (targetHead, resolveMeta) => {
    const needLaneSync = lane.head !== targetHead
    const separateCodex = Boolean(codexRepoDir && realpathSync(codexRepoDir) !== root)
    const hasCommit = (dir) => run('git', [...(dir ? ['-C', dir] : []), 'cat-file', '-e', `${targetHead}^{commit}`]).status === 0
    const needLaneFetch = needLaneSync && !hasCommit(null)
    const needCodexFetch = separateCodex && !hasCommit(codexRepoDir)
    let meta
    const getMeta = () => {
      if (!meta) meta = resolveMeta()
      const rawRef = meta.headRef || prBefore.headRefName
      if (!rawRef) stop(EXIT.blocked, `PR #${o.pr} carries no headRefName`)
      const refSpec = rawRef.startsWith('refs/heads/') ? rawRef : `refs/heads/${rawRef}`
      return { fetchUrl: meta.fetchUrl || 'origin', refSpec }
    }
    if (needLaneSync) {
      assertLaneBranchCheckedOut()
      if (needLaneFetch) {
        const { fetchUrl, refSpec } = getMeta()
        must('git fetch', run('git', ['fetch', fetchUrl, refSpec]))
      }
      must('git merge --ff-only', run('git', ['merge', '--ff-only', targetHead]))
      const localHead = must('git rev-parse HEAD', run('git', ['rev-parse', 'HEAD'])).stdout.trim()
      if (localHead !== targetHead) stop(EXIT.blocked, `local HEAD after fast-forward is ${localHead}, expected ${targetHead}`)
      lane.head = targetHead
      bind(contextRef(targetHead))
    }
    if (needCodexFetch) {
      const { fetchUrl, refSpec } = getMeta()
      must('git fetch codex-repo-dir', run('git', ['-C', codexRepoDir, 'fetch', fetchUrl, refSpec]))
    }
  }

  const ensureCarryAuthority = (targetHead) => {
    if (!needCodex || !codexStatePath || !existsSync(codexStatePath)) return
    const cs = read(codexStatePath)
    if (cs?.carry?.attests_head !== targetHead) return
    if (!codexRepoDir) stop(EXIT.blocked, `codex-cloud state attests carried head ${targetHead}; pass --codex-state and --codex-repo-dir`)
    const retainsCarry = () => {
      let entries
      try { entries = retainedAuthorities(record(), { common, runId: o['run-id'] }) } catch (err) {
        stop(EXIT.blocked, err.message)
      }
      return entries.some((item) => item.kind === 'carry' && item.authority?.snapshot?.carry?.attests_head === targetHead)
    }
    if (retainsCarry()) return
    syncCheckouts(targetHead, () => readPrRestMeta(targetHead))
    writer('integration-review-capture', '--state', codexStatePath, '--authority-kind', 'carry', '--repo-dir', codexRepoDir)
    note({ kind: 'review', ref: `codex-cloud carried to ${targetHead}` })
    if (!retainsCarry()) {
      stop(EXIT.blocked, `codex-cloud state attests carried head ${targetHead}, but run.json lacks retained carry authority`)
    }
  }

  const runCodexCheck = (targetHead) => {
    const res = run('bash', [
      join(here, 'check-codex-cloud-review.sh'), 'check',
      '--state', codexStatePath, '--run-id', o['run-id'],
      '--repo-dir', codexRepoDir, '--actor-id', '199175422',
    ])
    checkTimeout('check-codex-cloud-review check', res)
    if (res.stderr) process.stderr.write(res.stderr)
    let parsed
    try { parsed = JSON.parse(res.stdout) } catch { parsed = null }
    const attested = parsed?.head === targetHead || parsed?.carried?.attests_head === targetHead
    if (res.status === 0 && parsed?.status === 'clean' && attested) return
    const answer = parsed?.status
      ? `${parsed.status}${parsed.detail ? `: ${parsed.detail}` : ''}`
      : ((res.stderr ?? '').trim().split('\n').at(-1) || `exit ${res.status ?? res.signal}`)
    stop(res.status === 14 ? EXIT.stale : EXIT.blocked, `check-codex-cloud-review check failed on ${targetHead} (${answer})`)
  }

  const settleAndCarry = (targetHead) => {
    // 8c. Wait for CI settlement; exit 1 continues so readiness-gate classifies required vs optional checks.
    const settleRes = run('bash', [
      join(support, 'settle-wait.sh'), 'checks',
      '--repo', o.repo, '--pr', o.pr, '--head', targetHead,
      '--timeout-seconds', String(o.waitSeconds), '--interval-seconds', String(o.intervalSeconds),
    ], { timeout: waitTimeout })
    checkTimeout('settle-wait checks', settleRes, [], undefined, waitTimeout)
    if (settleRes.stderr) process.stderr.write(settleRes.stderr)
    if (settleRes.status === 4) {
      stop(EXIT.waiting, `CI checks on catch-up head ${targetHead} did not finish within ${o.waitSeconds}s`, {
        next_action: { kind: 'wait', event: `CI checks on ${targetHead}`, responsible: 'orchestrator', overdue_after_seconds: o.waitSeconds },
      })
    }
    if (settleRes.status === 5) stop(EXIT.notHandoff, `PR #${o.pr} is no longer open while waiting for CI on ${targetHead}`)
    if (settleRes.status === 1) {
      note({ kind: 'check', ref: `settle-wait:${targetHead}:failed-runs` })
    } else if (settleRes.status !== 0) {
      stop(EXIT.blocked, `CI checks on catch-up head ${targetHead} indeterminate (exit ${settleRes.status ?? settleRes.signal})`)
    }

    if (!needCodex) return null
    if (!codexStatePath || !codexRepoDir) stop(EXIT.blocked, 'codex-cloud is required on catch-up head; pass --codex-state and --codex-repo-dir')
    const cs = existsSync(codexStatePath) ? read(codexStatePath) : null
    if (cs?.carry?.attests_head !== targetHead && cs?.head !== targetHead) {
      const codexEntries = (policy.stages?.integration?.finder ?? []).filter((f) => f.id === 'codex-cloud')
      if (codexEntries.length > 1) stop(EXIT.blocked, 'duplicate codex-cloud finder policy in policy.json')
      const carryPolicy = codexEntries[0]?.carry ?? 'identity'
      if (carryPolicy === 'fresh') {
        return {
          _code: EXIT.rendered,
          detail: `Catch-up landed at ${targetHead} and CI settled, but codex-cloud carry policy is fresh so a new review cycle is owed before promotion.`,
          next_action: { kind: 'continue', stage: 'integration' },
        }
      }
      const carryRes = run('bash', [
        join(here, 'check-codex-cloud-review.sh'), 'carry',
        '--state', codexStatePath, '--head', targetHead,
        '--run-id', o['run-id'], '--record', directory, '--repo-dir', codexRepoDir,
      ])
      checkTimeout('check-codex-cloud-review carry', carryRes)
      if (carryRes.stderr) process.stderr.write(carryRes.stderr)
      if (carryRes.status === 17) {
        return {
          _code: EXIT.rendered,
          detail: `Catch-up landed at ${targetHead} and CI settled, but the prior codex-cloud verdict did not carry (exit 17); a new review cycle is owed before promotion.`,
          next_action: { kind: 'continue', stage: 'integration' },
        }
      }
      if (carryRes.status !== 0) {
        const said = (carryRes.stderr ?? '').trim().split('\n').at(-1)
        stop(carryRes.status === 14 ? EXIT.stale : EXIT.blocked, `check-codex-cloud-review carry failed (exit ${carryRes.status ?? carryRes.signal})${said ? `: ${said}` : ''}`)
      }
    }
    ensureCarryAuthority(targetHead)
    runCodexCheck(targetHead)
    return null
  }

  const runGate = (targetHead) => {
    const argv = [
      join(here, 'readiness-gate.sh'), 'check',
      '--repo', o.repo, '--pr', o.pr, '--head', targetHead, '--record', directory,
      '--integration-cap', String(integrationCap), '--remediation-cap', String(remediationCap),
      ...(integrationExemptCap != null ? ['--integration-exempt-cap', String(integrationExemptCap)] : []),
      ...(resultFile ? ['--integrator-result', resultFile] : []),
      ...(codexStatePath ? ['--codex-recheck', codexStatePath, '--codex-repo-dir', codexRepoDir] : []),
      ...o.allowEditedRoots.flatMap((id) => ['--allow-edited-root', id]),
    ]
    const res = run('bash', argv)
    checkTimeout('readiness-gate check', res)
    if (res.stderr) process.stderr.write(res.stderr)
    let parsed
    try { parsed = JSON.parse(res.stdout) } catch {
      stop(EXIT.blocked, `readiness-gate check returned no JSON result (exit ${res.status ?? res.signal ?? 'unknown'})`)
    }
    // AC 1: never act on a gate verdict emitted for another head.
    if (parsed.head !== targetHead) {
      stop(EXIT.stale, `readiness-gate check reported head ${parsed.head ?? 'none'}, not expected head ${targetHead}`)
    }
    return { res, parsed }
  }

  const runPromote = (targetHead) => {
    if (!alreadyPromoted) ensureCarryAuthority(targetHead)
    const argv = [
      join(here, 'promote.sh'),
      '--repo', o.repo, '--pr', o.pr, '--head', targetHead, '--record', directory,
      '--slate', o.slate, '--session', o.session, '--owner-token', o.token, '--run-id', o['run-id'],
      '--integration-cap', String(integrationCap), '--remediation-cap', String(remediationCap),
      ...(integrationExemptCap != null ? ['--integration-exempt-cap', String(integrationExemptCap)] : []),
      ...(resultFile ? ['--integrator-result', resultFile] : []),
      ...(codexStatePath ? ['--codex-recheck', codexStatePath, '--codex-repo-dir', codexRepoDir] : []),
      ...o.allowEditedRoots.flatMap((id) => ['--allow-edited-root', id]),
      '--branch', lane.branch,
      ...(issue ? ['--issue', issue] : []),
    ]
    const res = run('bash', argv, { timeout: promoteTimeout })
    if (res.error?.code === 'EINTR') throw res.error
    if (res.stderr) process.stderr.write(res.stderr)
    // Invariant 5: promote.sh timed out or killed by a signal leaves remote state unknown -> map via promote exit 14, never retryable.
    if (res.error?.code === 'ETIMEDOUT' || res.status == null) {
      note({ kind: 'exit-code', ref: 'promote.sh:14' })
      const mapped14 = mapStageExit('promote.sh', 14, { ...contextRef(targetHead), attempt: 1 })
      const stale = writerLocks.filter(existsSync)
      const lockHint = stale.length === 0 ? '' : `. After confirming no owner is running, remove any stale lock at ${stale.join(', ')}`
      const detail = res.error?.code === 'ETIMEDOUT'
        ? `promote.sh timed out after ${promoteTimeout} ms; remote PR state unknown (re-run or reconcile manually)${lockHint}`
        : `promote.sh exited abnormally (${res.signal ?? 'unknown'}); remote PR state unknown${lockHint}`
      stop(EXIT.stale, detail, { next_action: mapped14.next_action, detail })
    }
    const rc = res.status
    note({ kind: 'exit-code', ref: `promote.sh:${rc}` })
    const mapped = mapStageExit('promote.sh', rc, { ...contextRef(targetHead), attempt: 1 })
    if (rc === 0) {
      return { _code: EXIT.promoted, detail: mapped.detail ?? `PR #${o.pr} promoted and recorded at ${targetHead}.` }
    }
    const said = (res.stderr ?? '').trim().split('\n').at(-1)
    if (rc === 12) {
      return { _code: EXIT.rendered, detail: mapped.detail ?? said, next_action: mapped.next_action }
    }
    const promoteExitMap = {
      10: EXIT.notHandoff, 11: EXIT.blocked, 13: EXIT.stale,
      14: EXIT.stale, 15: EXIT.stale, 16: EXIT.notHandoff, 17: EXIT.notHandoff,
    }
    const code = promoteExitMap[rc] ?? EXIT.blocked
    const reason = said || mapped.next_action?.reason || `promote.sh failed (exit ${rc})`
    stop(code, reason, { ...(mapped.next_action && { next_action: mapped.next_action }), detail: reason })
  }

  const collectFinderStates = () => {
    const isConfiguredFinder = (slug) => {
      try {
        classifyIntegrationFinders(entry, policy, [slug], integrationCap)
        return true
      } catch (err) {
        if (err.message.startsWith('unknown integration finder:')) return false
        stop(EXIT.blocked, err.message)
      }
    }
    let requiredFromPolicy = []
    try {
      requiredFromPolicy = classifyIntegrationFinders(entry, policy, [], integrationCap).required
    } catch (err) {
      stop(EXIT.blocked, err.message)
    }
    const finderIds = new Set([
      ...requiredFromPolicy,
      ...(policy.stages?.integration?.finder ?? []).map((f) => f.id),
      ...(policy.stages?.integration?.finders ?? []),
    ].filter(Boolean))
    if (needCodex) finderIds.add('codex-cloud')
    for (const file of existsSync(directory) ? readdirSync(directory) : []) {
      const m = /^([a-z0-9]+(?:-[a-z0-9]+)*)-review\.json$/.exec(file)
      if (m && isConfiguredFinder(m[1])) finderIds.add(m[1])
    }
    for (const dir of [common, gitDir]) {
      for (const entryName of existsSync(dir) ? readdirSync(dir) : []) {
        if (!entryName.startsWith('integrate-')) continue
        const slug = entryName === 'integrate-codex' ? 'codex-cloud' : entryName.slice('integrate-'.length)
        if (isConfiguredFinder(slug)) finderIds.add(slug)
      }
    }
    const seenReal = new Set()
    const paths = []
    const checkCandidate = (candidate) => {
      try { lstatSync(candidate) } catch (err) {
        if (err.code === 'ENOENT') return
        stop(EXIT.blocked, `finder state ${candidate} is unreadable: ${err.message}`)
      }
      let parsed
      let real
      try {
        real = realpathSync(candidate)
        parsed = JSON.parse(readFileSync(candidate, 'utf8'))
      } catch (err) {
        stop(EXIT.blocked, `finder state ${candidate} is unreadable or invalid JSON: ${err.message}`)
      }
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        stop(EXIT.blocked, `finder state ${candidate} must be a JSON object`)
      }
      if (parsed.run_id !== o['run-id']) {
        stop(EXIT.blocked, `finder state ${candidate} belongs to run ${parsed.run_id ?? 'unknown'}, not ${o['run-id']}`)
      }
      if (!seenReal.has(real)) {
        seenReal.add(real)
        paths.push(candidate)
      }
    }
    for (const slug of finderIds) {
      const subdirs = slug === 'codex-cloud' ? ['integrate-codex', 'integrate-codex-cloud'] : [`integrate-${slug}`]
      const candidates = [
        ...(slug === 'codex-cloud' && codexStatePath ? [codexStatePath] : []),
        join(directory, `${slug}-review.json`),
        ...[common, gitDir].flatMap((dir) => subdirs.map((sub) => join(dir, sub, o.repo, `${o.pr}.json`))),
      ]
      for (const candidate of candidates) checkCandidate(candidate)
    }
    return paths
  }

  let prBefore = readPrState()
  if (alreadyPromoted) {
    if (o.adjudication && resultFile) {
      const supplied = resolve(root, o.adjudication)
      const round = read(resultFile).payload.integration_round
      const adjFile = join(directory, 'adjudications', `integration-r${round}.json`)
      if (!existsSync(supplied) || !existsSync(adjFile) || sha(readFileSync(supplied)) !== sha(readFileSync(adjFile))) {
        stop(EXIT.blocked, `--adjudication ${o.adjudication} cannot be applied after promotion`)
      }
    }
    if (prBefore.headRefOid !== lane.head) stop(EXIT.stale, `the PR head is ${prBefore.headRefOid}, not promoted head ${lane.head}`)
    return runPromote(lane.head)
  }

  // Unresolved catch-up requests only gate the head they requested unless --retry-catchup is passed.
  const priorCatchup = readState()?.catchup
  const unresolvedCatchup = priorCatchup && priorCatchup.status !== 'landed' && priorCatchup.status !== 'refused-writeless' && priorCatchup.result_head === undefined
  const hadPriorUnresolved = Boolean(unresolvedCatchup && prBefore.headRefOid === priorCatchup.requested_head)
  if (hadPriorUnresolved && !o.retryCatchup) {
    stop(EXIT.blocked, `a catch-up request was already recorded for ${priorCatchup.requested_head} with no result, and the PR head has not moved; inspect GitHub, then re-run with --retry-catchup`)
  }

  // Resume an already-landed catch-up through checkout sync, CI wait, carry, capture, gate, and promote.
  const resumingCatchup = Boolean(priorCatchup?.status === 'landed' && /^[0-9a-f]{40}$/.test(priorCatchup.result_head ?? '') &&
    priorCatchup.result_head !== priorCatchup.requested_head &&
    prBefore.headRefOid === priorCatchup.result_head &&
    (lane.head === priorCatchup.requested_head || lane.head === priorCatchup.result_head))
  if (resumingCatchup) {
    currentHead = priorCatchup.result_head
    bind(contextRef(currentHead))
    syncCheckouts(currentHead, () => readPrRestMeta(currentHead))
    if (!prBefore.isDraft) return runPromote(currentHead)
    const resumePending = settleAndCarry(currentHead)
    if (resumePending) return resumePending
    prBefore = readPrState()
    if (prBefore.headRefOid !== currentHead) stop(EXIT.stale, `the PR head is ${prBefore.headRefOid}, not ${currentHead}; collect again on the new head`)
    if (!prBefore.isDraft) return runPromote(currentHead)
  } else {
    if (prBefore.headRefOid !== currentHead) {
      stop(EXIT.stale, `the PR head is ${prBefore.headRefOid}, not ${currentHead}; collect again on the new head`)
    }
    if (needCodex && codexRepoDir) syncCheckouts(currentHead, () => readPrRestMeta(currentHead))
    if (!prBefore.isDraft) return runPromote(currentHead)
  }

  const staleConditions = new Set(['head-moved', 'content-moved', 'base-retargeted', 'codex-stale'])
  const stopForGate = ({ parsed, res }, targetHead) => {
    if (parsed.condition === 'checks-pending') {
      stop(EXIT.waiting, parsed.detail || `CI checks are still pending on ${targetHead}`, {
        next_action: {
          kind: 'wait',
          event: `CI checks on ${targetHead}`,
          responsible: 'orchestrator',
          overdue_after_seconds: o.waitSeconds,
        },
      })
    }
    const code = staleConditions.has(parsed.condition) ? EXIT.stale : EXIT.blocked
    stop(code, parsed.detail || `readiness-gate check failed with ${parsed.condition} (exit ${res.status ?? res.signal})`)
  }

  const gatedBase = prBefore.baseRefName
  if (!gatedBase) stop(EXIT.blocked, `PR #${o.pr} carries no baseRefName`)
  const initialGate = runGate(currentHead)
  if (initialGate.res.status === 0 && initialGate.parsed.status === 'pass') {
    return runPromote(currentHead)
  }
  if (initialGate.parsed.condition !== 'behind-base') {
    if (renderedHead && renderedHead !== currentHead && initialGate.parsed.condition === 'codex-indeterminate') {
      return {
        _code: EXIT.rendered,
        detail: initialGate.parsed.detail || `Catch-up landed at ${currentHead}; collect a fresh integrator pass on ${currentHead} before promotion.`,
        next_action: { kind: 'continue', stage: 'integration' },
      }
    }
    stopForGate(initialGate, currentHead)
  }

  // Behind base: verify live PR head/base, confirm codex check passes before sending catch-up, then record & send.
  const prRest = JSON.parse(must('gh api pull', run('gh', ['api', `repos/${o.repo}/pulls/${o.pr}`])).stdout)
  if (prRest.state !== 'open' || prRest.draft !== true || prRest.head?.sha !== currentHead) {
    stop(EXIT.stale, `PR #${o.pr} state moved before catch-up (state ${prRest.state}, draft ${prRest.draft}, head ${prRest.head?.sha})`)
  }
  // Invariant 3: the base passed to update-branch.sh must match the base the gate read.
  if (prRest.base?.ref !== gatedBase) {
    stop(EXIT.stale, `PR #${o.pr} base changed from ${gatedBase} to ${prRest.base?.ref ?? 'unknown'} after the readiness gate; re-run against the new base`)
  }
  const headRef = prRest.head?.ref
  if (!headRef) stop(EXIT.blocked, `PR #${o.pr} metadata carries no head ref`)
  // Invariant 4: verify repo root is checked out on the lane branch before recording or sending a catch-up.
  assertLaneBranchCheckedOut()
  const evidenceComments = record().evidence_comments ?? []
  for (const pass of record().receipts.filter((receipt) => receipt.kind === 'pass')) {
    const m = /^integration-r([1-9][0-9]*)-integrator$/.exec(pass.file ?? '')
    if (!m) continue
    const r = Number(m[1])
    const adjExists = existsSync(join(directory, 'adjudications', `integration-r${r}.json`))
    const hasEvidence = evidenceComments.some((comment) =>
      comment.marker?.run_id === o['run-id'] && comment.marker?.stage === 'integration' &&
      comment.marker?.round === r && comment.marker?.destination === 'issue')
    if (!adjExists || !hasEvidence) {
      stop(EXIT.judgment, `integration round ${r} of ${pass.file} has no recorded adjudication and posted issue evidence; re-run with --adjudication FILE`)
    }
  }
  if (needCodex) {
    if (!codexStatePath || !codexRepoDir) stop(EXIT.blocked, 'codex-cloud is required before catch-up; pass --codex-state and --codex-repo-dir')
    syncCheckouts(currentHead, () => ({ fetchUrl: prRest.head?.repo?.clone_url || 'origin', headRef }))
    runCodexCheck(currentHead)
  }
  const finderStates = collectFinderStates()
  const requestedAt = new Date().toISOString()
  recordCatchup({ requested_head: currentHead, base: gatedBase, requested_at: requestedAt })

  const updateRes = run('bash', [
    join(here, 'update-branch.sh'),
    '--repo', o.repo, '--pr', o.pr, '--head', currentHead, '--base', gatedBase,
    '--record', directory,
    ...finderStates.flatMap((file) => ['--state', file]),
    ...(issue ? ['--issue', issue] : []),
    '--wait', String(o.waitSeconds), '--interval', String(o.intervalSeconds),
  ], { timeout: waitTimeout })
  checkTimeout('update-branch.sh', updateRes, [], undefined, waitTimeout)
  if (updateRes.stderr) process.stderr.write(updateRes.stderr)
  if (updateRes.status !== 0) {
    // Invariant 2: update-branch.sh exits {2, 10, 11, 16, 17} guarantee no GitHub merge write occurred.
    const writelessExits = new Set([2, 10, 11, 16, 17])
    if (writelessExits.has(updateRes.status) && !hadPriorUnresolved) {
      recordCatchup({ requested_head: currentHead, base: gatedBase, requested_at: requestedAt, status: 'refused-writeless', exit_code: updateRes.status })
    }
    const said = (updateRes.stderr ?? '').trim().split('\n').at(-1)
    stop(updateRes.status === 14 ? EXIT.stale : EXIT.blocked, `update-branch.sh failed (exit ${updateRes.status ?? updateRes.signal})${said ? `: ${said}` : ''}`)
  }
  const newHead = updateRes.stdout.trim()
  if (!/^[0-9a-f]{40}$/.test(newHead)) stop(EXIT.blocked, `update-branch.sh returned invalid catch-up OID: ${newHead}`)
  if (newHead === currentHead) {
    if (!hadPriorUnresolved) {
      recordCatchup({ requested_head: currentHead, base: gatedBase, requested_at: requestedAt, status: 'refused-writeless', detail: 'no-new-commits' })
    }
    stop(EXIT.stale, `update-branch.sh returned unchanged head ${newHead} (no new commits landed); re-read PR state and collect again`)
  }
  recordCatchup({ requested_head: currentHead, base: gatedBase, requested_at: requestedAt, result_head: newHead, status: 'landed' })

  syncCheckouts(newHead, () => ({ fetchUrl: prRest.head?.repo?.clone_url || 'origin', headRef }))
  const carryPending = settleAndCarry(newHead)
  if (carryPending) return carryPending

  const postGate = runGate(newHead)
  if (postGate.res.status === 0 && postGate.parsed.status === 'pass') {
    return runPromote(newHead)
  }
  if (renderedHead && renderedHead !== newHead && postGate.parsed.condition === 'codex-indeterminate') {
    return {
      _code: EXIT.rendered,
      detail: postGate.parsed.detail || `Catch-up landed at ${newHead}; collect a fresh integrator pass on ${newHead} before promotion.`,
      next_action: { kind: 'continue', stage: 'integration' },
    }
  }
  stopForGate(postGate, newHead)
}

async function handoff({ args, port, interrupted }) {
  let context
  let code = EXIT.rendered
  let fields = {}
  const evidence = []
  try {
    const answer = await main(parse(args), (value) => { context = value },
      (item) => { if (!evidence.some((seen) => seen.kind === item.kind && seen.ref === item.ref)) evidence.push(item) })
    if (answer && Number.isInteger(answer._code)) {
      code = answer._code
      const { _code: _, ...rest } = answer
      fields = rest
    } else {
      fields = answer ?? {}
    }
  } catch (error) {
    if (Atomics.load(interrupted, 0)) return
    // Anything unanticipated (an unreadable record, unparsable tool output) is
    // indeterminate, and an indeterminate step never advances the handoff.
    process.stderr.write(`${tool}: ${error.message}\n`)
    const timedOut = error.code === 'ETIMEDOUT'
    code = timedOut ? EXIT.retry : error instanceof Stop ? error.code : EXIT.blocked
    // A waiting, retry or stop result keeps its own next_action; every other
    // stop names its reason, and a judgment stop says what the owner owes.
    fields = error instanceof Stop ? error.fields : {}
    if (timedOut || code === EXIT.judgment) fields = { ...fields, detail: error.message }
    else if (code !== EXIT.retry && !fields.next_action) fields = { next_action: { kind: 'stop', reason: error.message || `${tool} stopped` } }
  } finally {
    if (scratch) rmSync(scratch, { recursive: true, force: true })
    port.close()
  }
  if (context) {
    const { mapStageExit } = await import(pathToFileURL(join(support, 'lib/stage-outcome.mjs')).href)
    if (Atomics.load(interrupted, 0)) return
    const outcome = mapStageExit(tool, code, { ...context, attempt: 1 })
    parentPort.postMessage({ ...outcome, ...fields, evidence: [...outcome.evidence, ...evidence] })
  }
  process.exitCode = code
}

async function drive(args) {
  const interrupted = new Int32Array(new SharedArrayBuffer(4))
  const { port1, port2 } = new MessageChannel()
  // Separate the lifeline from command traffic. Only this process owns its
  // write end. The watchdog reads it on stdin and gives commands fresh stdio.
  const watchdog = fork(fileURLToPath(import.meta.url), ['--watchdog'], {
    detached: true, stdio: ['pipe', 'ignore', 'ignore', 'ipc'], serialization: 'advanced',
  })
  watchdog.stdin.on('error', () => {})
  const stopWatchdog = () => watchdog.stdin.end()
  watchdog.on('disconnect', stopWatchdog)
  const send = (message) => watchdog.send(message, (error) => { if (error) stopWatchdog() })
  let pending
  let activeGroup
  let closing = false
  port1.on('message', ({ command, argv, options, ready }) => {
    const reply = (result) => {
      port1.postMessage(result)
      Atomics.store(ready, 0, 1)
      Atomics.notify(ready, 0)
    }
    if (Atomics.load(interrupted, 0)) {
      reply({ status: null, signal: null, error: { code: 'EINTR', message: 'handoff interrupted' } })
      return
    }
    pending = reply
    send({ command, argv, options })
  })
  watchdog.on('message', (result) => {
    if (result.pgid !== undefined) {
      activeGroup = result.pgid
      return
    }
    activeGroup = undefined
    const reply = pending
    pending = undefined
    reply?.(result)
  })
  port1.on('close', () => {
    closing = true
    stopWatchdog()
  })
  const forward = (signal) => {
    if (Atomics.compareExchange(interrupted, 0, 0, INTERRUPTS.indexOf(signal) + 1) === 0 && !closing) send({ interrupt: signal })
  }
  for (const signal of INTERRUPTS) process.on(signal, forward)
  const driver = new Worker(new URL(import.meta.url), { workerData: { port: port2, args, interrupted }, transferList: [port2] })
  let outcome
  driver.once('message', (value) => { outcome = value })
  const exited = (thread) => new Promise((resolve, reject) => {
    thread.once('error', reject)
    thread.once('exit', resolve)
  })
  const watchdogExit = new Promise((resolve, reject) => {
    watchdog.once('error', reject)
    // Wait for the IPC channel to close so queued PGIDs or results arrive
    // before deciding which group still needs cleanup.
    watchdog.once('close', (code, signal) => {
      if (closing && code === 0) { resolve(); return }
      let cleanupFailure = ''
      if (activeGroup !== undefined) {
        try { process.kill(-activeGroup, 'SIGKILL') } catch (error) {
          if (error.code !== 'ESRCH') cleanupFailure = `. Group cleanup failed: ${error.message}`
        }
      }
      reject(new Error(`command watchdog exited unexpectedly (${signal ?? code})${cleanupFailure}`))
    })
  })
  try {
    const [code] = await Promise.all([exited(driver), watchdogExit])
    process.exitCode = code
  } catch (error) {
    stopWatchdog()
    await driver.terminate()
    await watchdogExit.catch(() => {})
    process.stderr.write(`${tool}: ${error.message}\n`)
    process.exitCode = EXIT.blocked
  } finally {
    for (const signal of INTERRUPTS) process.off(signal, forward)
  }
  const signal = INTERRUPTS[Atomics.load(interrupted, 0) - 1]
  if (signal) process.kill(process.pid, signal)
  else if (outcome) process.stdout.write(`${JSON.stringify(outcome)}\n`)
}

if (!isMainThread && workerData?.port) await handoff(workerData)
else if (isMainThread && process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv[2] === '--watchdog' && process.connected) watchCommands()
  else await drive(process.argv.slice(2))
}
