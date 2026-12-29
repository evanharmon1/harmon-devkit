#!/usr/bin/env bash
# Behavioral test for integrate/assets/drive-handoff.sh (harmon-devkit#1919):
# the real run-record writer, validators, renderer, evidence publisher and
# readiness gate in offline fixture repositories, with `gh` and `gitleaks`
# replaced by stubs on PATH. No network, no model calls.
#
# An interruption is modelled as the step failing at that point: the driver
# keeps no state in memory, so what a restart finds on disk and on the fake
# GitHub is the same whether the process died or the step returned non-zero.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
# Run each part in a new process group and private TMPDIR. Only the parent
# prints output. The child merges stderr before it runs any of the cases.
launch=(node)
if [ "$#" -eq 0 ]; then launch=(exec node); fi
"${launch[@]}" --input-type=module - "$0" "$@" <<'SUPERVISOR'
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { availableParallelism, tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import { setTimeout as delay } from 'node:timers/promises'

const jobs = process.env.HANDOFF_TEST_JOBS ?? String(Math.min(4, availableParallelism()))
if (!/^[1-4]$/.test(jobs)) {
  console.error('HANDOFF_TEST_JOBS must be 1, 2, 3 or 4')
  process.exit(2)
}

// IDs are the first six words of the original PASS lines. Insertion order
// is serial order. Keep the interleaved disclosure cases with the f chain.
const parts = {
  cycle: ['a result with a real recorded'],
  status: ['a declared status rewrite holds through'],
  notices: ['promotion accepts only new exact bot'],
  watch: ['checker-only promotion survives two later plain'],
  runs: ['promotion waits for every declared workflow'],
  f: ['command timeouts retry without recording progress;', 'timeout kills a sleep grandchild and',
    'interrupts sent to the driver PID', 'the watchdog kills gated writers after', 'the driver stops the reported group',
    'a successful command retires a gated', 'an interrupted bound command exits by', 'an escaped stdout holder cannot extend',
    'untimed results match spawnSync for stdio,', 'EPERM from a group probe or',
    'a pending, retry, stop, blocked, collection-less', 'a stale head (under a pending', 'a clean result is receipted and',
    'a clean result whose findings carry', 'the readiness gate passes a clean', 'the driver publishes the policy disclosure',
    'a duplicate wakeup hands off nothing;'],
  g: ['an interruption before or after the', 'a recorded receipt, adjudication or evidence'],
  restart: ['a failed read or a death', 'kill-during-render restart adopts only the matching',
    'a legacy reservation survives a failed', 'a restart never adopts a body'],
  evidence: ['a credential-shaped string in a finding', 'a restart adopts only the exact',
    'an incomplete collection never reaches progress,', 'a review, a foreign body edit',
    'a hand-written section and an invalid', 'usage errors exit 2 without an'],
  promotion: ['original reviewed head promotes via promote.sh', 'behind queue head with byte-identical diff',
    'the checker-only path holds a body', 'non-identical catch-up (carry 17) and carry=fresh'],
  guard: ['Ruling 2 catch-up request guard never'],
  exits: ['interruptions before/after ready and every promote.sh'],
  rb: ['Finding 1 per-command timeouts override default', 'Finding 5 wrong checked-out branch refuses',
    'Finding 2 base retarget between gate'],
  resume: ['Finding 3 landed catch-up resumes across'],
  repair: ['Finding 4 writeless update-branch refusals allow', 'Finding 6 failed carry authority capture',
    'Finding 7 non-required CI failure on'],
  timeout: ['Finding 8 promote.sh timeout maps to', 'Finding 9 finder_selection cycle states are'],
  carry: ['R2 Finding 1 external carry captures', 'R2 Finding 2 --retry-catchup retries unresolved', 'R2 Finding 3 final checker check'],
  sync: ['R2 Findings 4 and 5 sync', 'R2 Finding 6 checks-pending reports waiting'],
  final: ['R3 Finding 1 requires adjudication and', 'R3 Finding 3 never records or',
    'R3 Finding 6 preserves unresolved catch-up', '#1405 noncanonical owned current and retained'],
}
const inventory = Object.values(parts).flat()
assert.equal(inventory.length, 58)
assert.equal(new Set(inventory).size, inventory.length)
const check = (expected, actual) => assert.deepEqual(actual, expected)
const [a, b] = inventory
for (const wrong of [[a], [a, a, b], [b, a]]) assert.throws(() => check([a, b], wrong))

const names = Object.keys(parts)
if (process.argv.length > 3) {
  if (process.argv.length === 5 && process.argv[3] === '--worker' && names.includes(process.argv[4])) process.exit(0)
  console.error('Expected --worker and a known handoff part')
  process.exit(2)
}
const first = ['f', 'status', 'resume', 'exits']
const active = new Set()
// An interruption stops scheduling, fails the run and stops worker groups within
// seconds. We remove their folders once writers stop. Detached probes run to
// their own limits and can still write after the group is gone.
let stopping
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => {
  process.exitCode = 1
  stopping ??= Promise.all([...active].map(async pid => {
    try {
      for (let i = 0; i < 5; i++) {
        process.kill(-pid, signal)
        await delay(1000)
        process.kill(-pid, 0)
      }
      process.kill(-pid, 'SIGKILL')
    } catch (err) { if (err.code !== 'ESRCH') console.error(err) }
  }))
})

const seconds = start => ((performance.now() - start) / 1000).toFixed(3) + 's'
async function supervise(requested, runPart) {
  const limit = process.env.DEVFLOW_GATE_WORKERS
  const count = /^0*[1-9]\d*$/.test(limit) ? Math.min(requested, Number(limit)) : requested
  const queue = count === 1 ? [...names] : [...first, ...names.filter(name => !first.includes(name))]
  await Promise.all(Array.from({ length: count }, async () => {
    while (!stopping && queue.length) await runPart(queue.shift())
  }))
}

const originalLimit = process.env.DEVFLOW_GATE_WORKERS
function setProbeLimit(limit) {
  if (limit === undefined) delete process.env.DEVFLOW_GATE_WORKERS
  else process.env.DEVFLOW_GATE_WORKERS = limit
}
// Each part yields once so every worker starts before the first part finishes.
for (const [requested, limit, expected] of [[4, '2', 2], [4, '1', 1], [4, undefined, 4], [1, '2', 1], [3, '2x', 3]]) {
  setProbeLimit(limit)
  const launched = []
  let open = 0, peak = 0
  await supervise(requested, async part => {
    launched.push(part)
    open++
    peak = Math.max(peak, open)
    await Promise.resolve()
    open--
  })
  assert.equal(peak, expected)
  if (expected === 1) assert.deepEqual(launched, names)
  assert.deepEqual(launched.sort(), [...names].sort())
}
setProbeLimit(originalLimit)

const completed = []
await supervise(Number(jobs),
  async part => {
    const started = performance.now(), seen = [], output = []
    let root, since = started
    try {
      root = mkdtempSync(join(tmpdir(), 'handoff-' + part + '-'))
      const child = spawn('bash', [process.argv[2], '--worker', part], {
        detached: true, env: { ...process.env, TMPDIR: root, HANDOFF_SUPERVISED: '1' }, stdio: ['ignore', 'pipe', 'inherit'],
      })
      if (child.pid) active.add(child.pid)
      const closed = new Promise(resolve => {
        child.on('error', err => resolve('with error: ' + err.message))
        child.on('close', () => active.delete(child.pid))
        child.on('close', (code, signal) => resolve(signal ?? code))
      })
      for await (const line of createInterface({ input: child.stdout })) {
        if (line.startsWith('PASS: ')) {
          seen.push(line.slice(6).split(' ').slice(0, 6).join(' '))
          output.push('TIME ' + seconds(since) + ' ' + line.slice(6))
          since = performance.now()
        }
        output.push(line)
      }
      const status = await closed
      if (status !== 0) throw Error('worker exited ' + status)
      check(parts[part], seen)
      completed.push(...seen)
    } catch (err) {
      const id = parts[part].find((id, i) => seen[i] !== id) ?? seen[parts[part].length] ?? part
      output.push('FAIL: ' + id + ' (' + seconds(since) + ') ' + err.message)
      process.exitCode = 1
    } finally {
      console.log(['PART ' + part + ' ' + seconds(started), ...output].join('\n'))
      if (stopping) await stopping
      try {
        if (root) rmSync(root, { recursive: true, force: true, maxRetries: 3 })
      } catch (err) {
        console.error('Failed to remove ' + root + ': ' + err.message)
        process.exitCode = 1
      }
    }
  })
if (!process.exitCode) check(inventory.sort(), completed.sort())
SUPERVISOR
exec 2>&1
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
test_tmp="$(mktemp -d "${TMPDIR:-/tmp}/integrate-handoff-test.XXXXXX")"
test_tmp="$(cd "$test_tmp" && pwd -P)"
[[ ${HANDOFF_SUPERVISED:-} == 1 ]] || trap 'rm -rf "$test_tmp"' EXIT
# Wait for the foreground Node process to unwind before running EXIT.
trap 'exit 1' INT TERM HUP
mkdir -p "$test_tmp/bin"

# A fake GitHub over one JSON file. STUB_GH_FAIL=before:<op> fails a write
# before it lands; after:<op> lands it and then fails (op: comment or edit).
# STUB_GH_INTERLEAVE lands someone else's activity with the body edit: a PR
# comment, or a change to the body outside the managed section. Its `view`
# value lands a PR comment when render publish reads the body, for a publish
# that changes nothing. `push-after-write` and `push-after-read` move the PR
# head right after render publish's last read of it: its re-read after an
# edit, or its only read when it changes nothing. STUB_GH_FAIL=after-publish:fail
# fails the first read after render publish returns, and after-publish:kill
# holds that read so the fixture can kill the driver itself.
cat >"$test_tmp/bin/gh" <<'STUB'
#!/usr/bin/env node
const fs = require('node:fs')
const file = process.env.HANDOFF_GH_DB
const d = JSON.parse(fs.readFileSync(file, 'utf8'))
const a = process.argv.slice(2)
if (process.env.STUB_GH_REGISTRY_HANG && a.join(' ').includes('contents/agent-registry.json')) {
  process.on('SIGTERM', () => {})
  setInterval(() => {}, 1000)
  return
}
if (process.env.STUB_GH_HANG && a[0] === 'pr' && a[1] === 'view') {
  const probe = process.env.HANDOFF_PROBE_FILE
  if (probe) {
    fs.writeSync(2, 'diagnostic from the interrupted gh read\n')
    fs.writeFileSync(`${probe}.tmp`, JSON.stringify({ pid: process.pid }))
    fs.renameSync(`${probe}.tmp`, probe)
    setTimeout(() => process.exit(91), Number(process.env.HANDOFF_PROBE_MS))
  } else {
    process.on('SIGTERM', () => {})
    setInterval(() => {}, 1000)
  }
  return
}
fs.appendFileSync(`${file}.log`, `${a.join(' ')}\n`)
const save = () => fs.writeFileSync(file, JSON.stringify(d))
const out = (value) => {
  const raw = typeof value === 'string' ? value : JSON.stringify(value)
  const filter = a.includes('--jq') ? a[a.indexOf('--jq') + 1] : a.includes('-q') ? a[a.indexOf('-q') + 1] : null
  // gh applies --jq itself and prints strings raw; route it through the real jq.
  if (filter === null || typeof value === 'string') process.stdout.write(`${raw}\n`)
  else process.stdout.write(require('node:child_process').execFileSync('jq', ['-r', filter], { input: raw, encoding: 'utf8' }))
  process.exit(0)
}
const die = (code, message) => { process.stderr.write(`fake gh: ${message}\n`); process.exit(code) }
const write = (op, apply) => {
  if (process.env.STUB_GH_FAIL === `before:${op}`) die(1, `${op} failed before the write`)
  const value = apply()
  save()
  fs.appendFileSync(`${file}.writes`, `${op}\n`)
  if (process.env.STUB_GH_FAIL === `after:${op}`) die(1, `${op} failed after the write`)
  return value
}
if (a[0] === 'repo' && a[1] === 'view') out('https://github.com/example/repo')
if (a[0] === 'label' && a[1] === 'list') {
  out(['claim:gemini', 'stage:integration', 'parked', 'merge-ready'].map((name) => ({ name })))
}
if (a[0] === 'issue' && a[1] === 'view') {
  const fields = a.includes('--json') ? a[a.indexOf('--json') + 1] : ''
  const payload = {
    number: Number(a[2]),
    state: 'OPEN',
    assignees: d.issue_assignees || [],
    labels: (d.issue_labels || []).map((name) => ({ name })),
  }
  if (fields === 'labels') out({ labels: payload.labels })
  out(payload)
}
if ((a[0] === 'issue' || a[0] === 'pr') && a[1] === 'edit') {
  const hasAdd = a.includes('--add-label')
  const hasRemove = a.includes('--remove-label')
  if (hasAdd || hasRemove) {
    out(write(`${a[0]}-label`, () => {
      const targetKey = a[0] === 'issue' ? 'issue_labels' : 'pr_labels'
      const cur = new Set(a[0] === 'issue' ? (d.issue_labels || []) : (d.pr.labels || []).map((l) => l.name || l))
      for (let i = 0; i < a.length; i++) {
        if (a[i] === '--add-label') for (const x of a[i + 1].split(',').filter(Boolean)) cur.add(x)
        if (a[i] === '--remove-label') for (const x of a[i + 1].split(',').filter(Boolean)) cur.delete(x)
      }
      if (a[0] === 'issue') d.issue_labels = [...cur]
      else d.pr.labels = [...cur].map((name) => ({ name }))
      if (a[0] === 'pr' && hasAdd && cur.has('merge-ready') && d.activity?.afterLabel) {
        d.comments[d.pr.number].push(...d.activity.afterLabel)
      }
      return ''
    }))
  }
}
if (a[0] === 'pr' && a[1] === 'list') {
  const headFilter = a.includes('--head') ? a[a.indexOf('--head') + 1] : null
  const match = (!headFilter || headFilter === d.pr.headRefName)
    ? [{ number: d.pr.number, url: d.pr.url, labels: (d.pr.labels || []).map((l) => typeof l === 'string' ? { name: l } : l) }]
    : []
  out(match)
}
if (a[0] === 'pr' && a[1] === 'ready') {
  const isUndo = a.includes('--undo')
  const op = isUndo ? 'ready-undo' : 'ready'
  out(write(op, () => {
    d.pr.isDraft = isUndo
    if (!isUndo && d.activity) {
      const { comments, reviews, inline } = d.activity
      if (comments) d.comments[d.pr.number] = comments
      d.reviews = reviews || []
      d.inline = inline || []
    }
    if (!isUndo && process.env.STUB_GH_READY_MISMATCH) d.pr.headRefOid = process.env.STUB_GH_READY_MISMATCH
    if (!isUndo && process.env.STUB_GH_READY_COMMENT) {
      // A bot that rewrites its rolling comment on the ready event.
      const body = fs.readFileSync(process.env.STUB_GH_READY_COMMENT, 'utf8')
      for (const comment of d.comments[d.pr.number] || []) if (comment.user.id === 136622811) Object.assign(comment, { body, updated_at: '2026-01-02T00:00:00Z' })
    }
    return ''
  }))
}
if (a[0] === 'pr' && a[1] === 'view') {
  if (a.includes('baseRefOid') && a.includes('--jq')) out(d.asset_base)
  const pr = JSON.stringify({ ...d.pr, labels: (d.pr.labels || []).map((l) => typeof l === 'string' ? { name: l } : l) })
  const fields = a[a.indexOf('--json') + 1]
  if (!d.pr.isDraft && d.activity?.late && fields === 'state,isDraft,headRefOid') {
    if (d.afterReadyRead) d.comments[d.pr.number].push(...d.activity.late)
    d.afterReadyRead = true
    save()
  }
  const landing = process.env.STUB_GH_INTERLEAVE
  if ((process.env.STUB_GH_FAIL || '').startsWith('after-publish:') && fields.includes('body')) { d.published = true; save() }
  if (landing === 'view' && fields === 'number,url,headRefOid,isDraft,body,state') {
    ;(d.comments[d.pr.number] = d.comments[d.pr.number] || []).push({ id: d.next_id++, user: { id: 9, login: 'reviewer' }, body: 'landed during the publish', created_at: d.now, updated_at: d.now })
    save()
  }
  if ((landing === 'push-after-write' && fields === 'headRefOid,isDraft,body,state') || (landing === 'push-after-read' && fields === 'number,url,headRefOid,isDraft,body,state')) {
    d.pr.headRefOid = d.pr.baseRefOid
    save()
  }
  out(pr)
}
if (a[0] === 'pr' && a[1] === 'edit') {
  const edit = () => out(write('edit', () => {
    d.pr.body = fs.readFileSync(0, 'utf8')
    if (process.env.STUB_GH_INTERLEAVE === 'comment') (d.comments[d.pr.number] = d.comments[d.pr.number] || []).push({ id: d.next_id++, user: { id: 9, login: 'reviewer' }, body: 'landed during the publish', created_at: d.now, updated_at: d.now })
    if (process.env.STUB_GH_INTERLEAVE === 'body') d.pr.body = `Someone else wrote this.\n\n${d.pr.body}`
    return ''
  }))
  if (process.env.STUB_EDIT_RELEASE) {
    const probe = process.env.HANDOFF_PROBE_FILE
    fs.writeFileSync(`${probe}.tmp`, JSON.stringify({ pid: process.pid }))
    fs.renameSync(`${probe}.tmp`, probe)
    const timer = setInterval(() => {
      if (!fs.existsSync(process.env.STUB_EDIT_RELEASE)) return
      clearInterval(timer)
      edit()
    }, 25)
  } else if (process.env.STUB_DELAYED_EDIT) {
    const probe = process.env.STUB_DELAYED_EDIT
    const due = Date.now() + Number(process.env.HANDOFF_PROBE_MS)
    setTimeout(edit, Number(process.env.HANDOFF_PROBE_MS))
    fs.writeFileSync(`${probe}.tmp`, JSON.stringify({ pid: process.pid, due }))
    fs.renameSync(`${probe}.tmp`, probe)
  } else edit()
  return
}
if (a[0] !== 'api') die(90, `unsupported ${a.join(' ')}`)
const slurp = a.includes('--slurp')
const page = (value) => out(slurp ? [value] : value)
if (a[1] === 'user') out({ id: d.actor, login: d.login })
if (a[1].startsWith('users/')) out((d.users || {})[a[1].slice('users/'.length)] || die(1, 'HTTP 404'))
if (a[1] === 'graphql') out([{ data: { repository: { pullRequest: { reviewThreads: { pageInfo: { hasNextPage: false, endCursor: null }, nodes: [] } } } } }])
const endpoint = a.find((arg) => arg.startsWith('repos/')) || ''
const path = endpoint.split('?')[0].replace(/^repos\/example\/repo\/?/, '')
let m
if (/^pulls\/[0-9]+\/reviews$/.test(path)) {
  // The third run list starts the pre-ready snapshot after both reads by check.
  if (d.activity?.between && d.pr.isDraft && d.baseline === 3) page([d.activity.between])
  if (!d.pr.isDraft && d.activity?.onRead) {
    // After ready, the comparison reads once, each live check twice, and a refresh once.
    d.read = (d.read || 0) + 1
    d.comments[d.pr.number].push(...(d.activity.onRead[d.read] || []))
    save()
  }
  page(d.reviews || [])
}
if (/^pulls\/[0-9]+\/comments$/.test(path)) page(d.inline || [])
if (['contents/.github/workflows/ready.yml', 'contents/.github/workflows/other.yml'].includes(path)) {
  if (!d.pr.isDraft || !endpoint.endsWith('?ref=' + d.pr.baseRefOid)) die(1, 'workflow read too late or off base')
  if (d.activity.missing === path) die(1, 'HTTP 404')
  out({ content: Buffer.from(d.activity.workflow ?? '  pull_request:\n    types: [opened, ready_for_review]').toString('base64') })
}
if ((m = /^issues\/comments\/([0-9]+)\/reactions$/.exec(path))) page((d.reactions || {})[m[1]] || [])
if ((m = /^issues\/comments\/([0-9]+)$/.exec(path))) out(Object.values(d.comments).flat().find((comment) => String(comment.id) === m[1]) || die(1, 'HTTP 404'))
if ((m = /^commits\/([0-9a-f]{40})$/.exec(path))) {
  const c = (d.commits || {})[m[1]]
  out(c || { sha: m[1], commit: { author: { date: d.now }, committer: { date: d.now } } })
}
if (/^commits\/[0-9a-f]{40}\/check-suites$/.test(path)) page({ total_count: 0, check_suites: [] })
if ((m = /^issues\/([0-9]+)\/comments$/.exec(path))) {
  if (a.includes('-F')) {
    out(write('comment', () => {
      const body = fs.readFileSync(a[a.indexOf('-F') + 1].slice('body=@'.length), 'utf8')
      const comment = { id: d.next_id++, user: { id: d.actor, login: d.login }, body, created_at: d.now, updated_at: d.now }
      ;(d.comments[m[1]] = d.comments[m[1]] || []).push(comment)
      return comment
    }))
  }
  const number = Number(new URLSearchParams(endpoint.split('?')[1] || '').get('page') || '1')
  page(number === 1 ? (d.comments[m[1]] || []) : [])
}
if ((m = /^issues\/([0-9]+)$/.exec(path))) out(Number(m[1]) === d.pr.number ? { number: d.pr.number, pull_request: {} } : { number: Number(m[1]) })
if (/^pulls\/[0-9]+$/.test(path) && d.published && (process.env.STUB_GH_FAIL || '').startsWith('after-publish:')) {
  delete d.published
  save()
  if (process.env.STUB_GH_FAIL === 'after-publish:kill') {
    const probe = process.env.HANDOFF_PROBE_FILE
    fs.writeFileSync(`${probe}.tmp`, JSON.stringify({ pid: process.pid }))
    fs.renameSync(`${probe}.tmp`, probe)
    setTimeout(() => die(1, 'the post-publish kill barrier was not reached'), Number(process.env.HANDOFF_PROBE_MS))
    return
  }
  die(1, 'the read after the publish failed')
}
if ((m = /^pulls\/([0-9]+)\/update-branch$/.exec(path)) && a.includes('PUT')) {
  const ubMode = process.env.STUB_UB_MODE || 'ok'
  out(write('update-branch', () => {
    if (ubMode === 'conflict') die(1, 'HTTP 422: Merge conflict')
    if (ubMode === 'ruleset') die(1, 'HTTP 422: rule violation')
    if (ubMode === 'stale') die(1, 'HTTP 422: expected_head_sha mismatch')
    if (ubMode === 'fail') die(1, 'HTTP 500: internal error')
    if (ubMode === 'no-new-commits') die(1, 'HTTP 422: No new commits between base and head')
    const expected = (a.find((arg) => arg.startsWith('expected_head_sha=')) || '').slice('expected_head_sha='.length)
    if (expected && expected !== d.pr.headRefOid) die(1, `HTTP 422: expected_head_sha ${expected} != ${d.pr.headRefOid}`)
    const nextSha = d.next_catchup_sha
    if (nextSha) {
      d.pr.headRefOid = nextSha
      d.pr.baseRefOid = d.base_tip || d.pr.baseRefOid
      d.behind_by = 0
    }
    return { sha: d.pr.headRefOid }
  }))
}
if (/^pulls\/[0-9]+$/.test(path)) out({ number: d.pr.number, title: d.pr.title, body: d.pr.body, state: 'open', draft: d.pr.isDraft, head: { sha: d.pr.headRefOid, ref: d.pr.headRefName }, base: { sha: d.upper_base ? d.pr.baseRefOid.toUpperCase() : d.pr.baseRefOid, ref: d.pr.baseRefName }, user: { id: d.actor, login: d.login } })
if (/^rules\/branches\//.test(path)) page([{ type: 'required_status_checks', parameters: { required_status_checks: [{ context: 'build', integration_id: null }] } }])
if (/^branches\/.*\/protection\/required_status_checks$/.test(path)) out({ contexts: [], checks: [] })
if ((m = /^commits\/([0-9a-f]+)\/check-runs$/.exec(path))) {
  if (d.activity?.redAfterReady && !d.pr.isDraft) {
    page({ total_count: 1, check_runs: [{ name: 'build', status: 'completed', conclusion: 'failure' }] })
  }
  const runs = (d.check_runs_by_head && d.check_runs_by_head[m[1]]) || [{ name: 'build', status: 'completed', conclusion: 'success' }]
  page({ total_count: runs.length, check_runs: runs })
}
if ((m = /^actions\/runs\/([0-9]+)$/.exec(path))) {
  const all = Object.values(d.workflow_runs_by_head || {}).flat()
  const run = all.find((r) => String(r.id) === m[1])
  out(run || die(1, 'HTTP 404'))
}
if (/^actions\/runs$/.test(path)) {
  const headSha = new URLSearchParams(endpoint.split('?')[1] || '').get('head_sha') || d.pr.headRefOid
  if (d.activity) {
    if (!slurp || !a.includes('--paginate') || headSha !== (d.activity.move || d.pr.headRefOid)) die(1, 'incomplete run request')
    const { samples = [[]], before = [] } = d.activity
    const ticks = Number(fs.readFileSync(file + '.clock', 'utf8'))
    const runs = ticks === 0 ? before : samples[Math.min(ticks / 10 - 1, samples.length - 1)]
    if (d.activity.failBaseline && d.pr.isDraft && d.baseline === 2) die(1, 'lost baseline')
    if (d.activity.overdue && ticks === 30) fs.writeFileSync(file + '.clock', '301')
    if (d.activity.move && ticks === 20) { d.pr.headRefOid = d.pr.baseRefOid; save() }
    if (d.activity.baseMove && ticks === 20) { d.behind_by = 1; save() }
    if (d.activity.titleMove && ticks === 20) { d.pr.title += ' changed'; save() }
    if (!runs) die(1, 'cannot list workflow runs')
    if (d.pr.isDraft) {
      d.baseline = (d.baseline || 0) + 1
      save()
    }
    const row = workflow_runs => ({ total_count: ticks ? d.activity.count ?? runs.length : runs.length, workflow_runs })
    out(runs.length > 100 ? [row(runs.slice(0, 100)), row(runs.slice(100))] : [row(runs)])
  }
  const runs = (d.workflow_runs_by_head && d.workflow_runs_by_head[headSha]) || []
  page({ total_count: runs.length, workflow_runs: runs })
}
if (/^git\/ref\/heads\//.test(path)) out({ object: { sha: d.base_tip || d.pr.baseRefOid } })
if (/^compare\//.test(path)) {
  const baseTip = d.base_tip || d.pr.baseRefOid
  const behind = d.behind_by ?? 0
  out({ behind_by: behind, ahead_by: 1, status: behind > 0 ? 'behind' : 'ahead', base_commit: { sha: baseTip } })
}
if (path === '') out({ default_branch: 'main' })
if (path === 'commits' && endpoint.includes('path=agent-registry.json')) page([{ sha: d.pr.baseRefOid }])
if (/^commits\/[0-9a-f]+\/pulls$/.test(path)) page([{ number: 1000, merged_at: '2026-01-01T00:00:00Z', base: { ref: 'main', repo: { full_name: 'example/repo' } } }])
if (path === 'contents/agent-registry.json' && process.env.STUB_GH_REGISTRY_GONE_AFTER_READY && !d.pr.isDraft) die(1, 'HTTP 500: registry unavailable')
if (path === 'contents/agent-registry.json' && d.registry_failure) {
  // As gh does: the error body on standard output, its own line on the other.
  fs.writeSync(1, JSON.stringify({ message: 'failed', status: d.registry_failure }))
  die(1, `gh: failed (HTTP ${d.registry_failure})`)
}
if (path === 'contents/agent-registry.json' && d.registry_hint) fs.writeSync(2, `${d.registry_hint}\n`)
if (path === 'contents/agent-registry.json') out({ type: 'file', encoding: 'base64', sha: 'a'.repeat(40), content: d.registry })
page([])
STUB
# A scanner stub that knows one fixture credential, FIXTURE_SECRET: `detect`
# reports it as a finding, and `stdin` refuses input that contains it.
# post-evidence scans with `gitleaks stdin`; the renderer with `detect
# --report-format json`, which answers an empty finding list.
cat >"$test_tmp/bin/gitleaks" <<'STUB'
#!/usr/bin/env bash
input="$(cat)"
found=no
case "$input" in *"${FIXTURE_SECRET:?}"*) found=yes ;; esac
if [ "$1" = detect ]; then
    if [ "$found" = yes ]; then
        printf '[{"Secret":"%s","RuleID":"fixture-token"}]\n' "$FIXTURE_SECRET"
    else
        echo '[]'
    fi
    exit 0
fi
[ "$found" = no ]
STUB
chmod +x "$test_tmp/bin/gh" "$test_tmp/bin/gitleaks"

# Stub only `originRepository()`'s exact lookup so `remote.origin.url` reports
# the canonical GitHub HTTPS identity while `url.file://….insteadOf` still
# keeps all offline Git transport routed to each fixture's bare local mirror.
real_git="$(command -v git)"
{
    echo '#!/usr/bin/env bash'
    echo 'set -euo pipefail'
    printf 'real_git=%q\n' "$real_git"
    cat <<'GITSHIM'
if [ "$#" -eq 4 ] && [ "$1" = "--no-replace-objects" ] && [ "$2" = "remote" ] && [ "$3" = "get-url" ] && [ "$4" = "origin" ]; then
    exec "$real_git" config --get remote.origin.url
fi
exec "$real_git" "$@"
GITSHIM
} >"$test_tmp/bin/git"
chmod +x "$test_tmp/bin/git"

# The writer's command line, wrapped so a test can fail one command before or
# after its write (STUB_WRITER_FAIL=before:receipt, after:adjudicate, ...).
cat >"$test_tmp/run-record-shim.mjs" <<'SHIM'
import { spawnSync } from 'node:child_process'
import { existsSync, realpathSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
export * from './run-record.real.mjs'
const self = fileURLToPath(import.meta.url)
if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === realpathSync(self)) {
  const [command, ...rest] = process.argv.slice(2)
  if (process.env.STUB_WRITER_HANG === command) await new Promise(() => setInterval(() => {}, 1000))
  const fail = process.env.STUB_WRITER_FAIL ?? ''
  if (fail === `before:${command}`) process.exit(1)
  const r = spawnSync(process.execPath, [fileURLToPath(new URL('./run-record.real.mjs', import.meta.url)), command, ...rest], { stdio: 'inherit' })
  process.exit(fail === `after:${command}` ? 1 : r.status ?? 1)
}
SHIM

node --input-type=module - "$repo_root" "$test_tmp" "$2" <<'JS'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync, mkdirSync, cpSync, renameSync, existsSync, readdirSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { setTimeout as delay } from 'node:timers/promises'
import { pathToFileURL } from 'node:url'
const [source, tmp] = process.argv.slice(2)
const part = process.argv[4]
const read = (p) => JSON.parse(readFileSync(p, 'utf8'))
const put = (p, v) => writeFileSync(p, `${JSON.stringify(v, null, 2)}\n`)
const ACTOR = 12345
// Credential-shaped, and assembled here so the literal never appears in a file.
const SECRET = `${'gh'}p_${'Fx7'.repeat(12)}`
const baseEnv = { ...process.env, PATH: `${join(tmp, 'bin')}:${process.env.PATH}`, GIT_CONFIG_GLOBAL: join(tmp, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1', TMPDIR: tmp, FIXTURE_SECRET: SECRET }
for (const k of Object.keys(baseEnv)) if (/^(STUB_|HANDOFF_|RUN_RECORD_OWNER_TOKEN$)/.test(k)) delete baseEnv[k]
const git = (cwd, ...argv) => execFileSync('git', argv, { cwd, env: baseEnv, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
const identify = (cwd) => { for (const [k, v] of [['user.name', 'Test'], ['user.email', 'test@example.invalid'], ['commit.gpgsign', 'false']]) git(cwd, 'config', k, v) }

// The tools under test: a committed copy of the skills tree, so the readiness
// gate's own freshness check has a checkout to read. Integration cap 0: an
// integrator result then carries no Codex cycle, and a receipt needs no live
// checker state.
const tool = join(tmp, 'tool')
mkdirSync(join(tool, 'ai/skills'), { recursive: true })
cpSync(join(source, 'ai/skills/universal'), join(tool, 'ai/skills/universal'), { recursive: true })
const toml = readFileSync(join(source, '.devflow.toml'), 'utf8')
  .replace(/(\[rounds\.thorough\][^[]*?integration\s*=\s*)5/, '$10')
assert.match(toml, /\[rounds\.thorough\][^[]*?integration\s*=\s*0/, 'fixture policy disables the Codex cycle')
const registry = read(join(source, 'agent-registry.json'))
registry.trusted_orchestrator_actor_ids = [ACTOR]
writeFileSync(join(tool, '.devflow.toml'), toml)
put(join(tool, 'agent-registry.json'), registry)
const support = join(tool, 'ai/skills/universal/dev-flow-support/assets')
const integrate = join(tool, 'ai/skills/universal/integrate/assets')
// Label projection is an independent best-effort observer with its own tests.
writeFileSync(join(support, 'stage-labels.mjs'), 'export function projectRecordBestEffort() { return null }\n')
renameSync(join(support, 'run-record.mjs'), join(support, 'run-record.real.mjs'))
cpSync(join(tmp, 'run-record-shim.mjs'), join(support, 'run-record.mjs'))
git(tool, 'init', '-q', '-b', 'main'); identify(tool)
git(tool, 'add', '.'); git(tool, 'commit', '-qm', 'tools under test')
const toolHead = git(tool, 'rev-parse', 'HEAD')
git(tool, 'update-ref', 'refs/remotes/origin/main', toolHead)
git(tool, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
const command = join(integrate, 'drive-handoff.sh')
const writer = join(support, 'run-record.mjs')
const validator = join(support, 'validate-result-schemas.mjs')
const valid = join(source, 'ai/schemas/fixtures/result.integrator.schema/valid')
const monitorSh = join(tool, 'ai/skills/universal/orchestrate/assets/dev-flow-monitor.sh')
const { chainDigest, planPolicy } = await import(pathToFileURL(join(support, 'run-record.mjs')).href)

let counter = 0
function fixture({ policy = toml, noncanonical = null } = {}) {
  const n = ++counter, issueNum = noncanonical ? noncanonical.issueNum : n
  const repo = join(tmp, `repo${n}`), remote = join(tmp, `remote${n}.git`), branch = noncanonical ? `noncanon-${issueNum}-${n}` : `${n}-handoff`, PR = (noncanonical ? 800 : 700) + n, db = join(tmp, `github${n}.json`)
  mkdirSync(repo)
  const env = { ...baseEnv, HANDOFF_GH_DB: db }
  const sh = (cmd, argv, extra = {}) => execFileSync(cmd, argv, { cwd: repo, env: { ...env, ...extra }, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  git(repo, 'init', '-q', '-b', 'main'); identify(repo)
  put(join(repo, 'agent-registry.json'), registry)
  writeFileSync(join(repo, '.devflow.toml'), policy)
  git(repo, 'add', '.'); git(repo, 'commit', '-qm', 'initial')
  const base = git(repo, 'rev-parse', 'HEAD')
  git(repo, 'init', '--bare', '-q', remote)
  git(repo, 'config', `url.file://${remote}.insteadOf`, 'https://github.com/example/repo')
  git(repo, 'remote', 'add', 'origin', 'https://github.com/example/repo')
  git(repo, 'push', '-q', 'origin', 'main')
  git(repo, 'update-ref', 'refs/remotes/origin/main', base)
  git(repo, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/main')
  git(repo, 'switch', '-qc', branch)
  writeFileSync(join(repo, 'change.txt'), 'change\n')
  git(repo, 'add', '.'); git(repo, 'commit', '-qm', 'feat: fixture')
  git(repo, 'push', '-q', 'origin', branch)
  const head = git(repo, 'rev-parse', 'HEAD')
  const policyFile = join(tmp, `policy${n}.json`)
  const resolved = spawnSync(process.execPath, [join(support, 'devflow-policy.mjs'), 'resolve', '--policy', '.devflow.toml', '--registry', 'agent-registry.json', '--json', '--rigor', 'thorough'], { cwd: repo, env, encoding: 'utf8' })
  assert.ok([0, 3].includes(resolved.status) && resolved.stdout.trim(), resolved.stderr)
  writeFileSync(policyFile, resolved.stdout)
  const runId = noncanonical ? noncanonical.runId : `run-${n}-handoff`
  const slate = noncanonical ? noncanonical.slateId : `solo-${runId}`
  const otherIssue = issueNum + 1
  const lockIssues = noncanonical?.staleOnly ? `${issueNum},${otherIssue}` : String(issueNum)
  const token = sh(process.execPath, [writer, 'lock', 'acquire', '--slate', slate, '--session', 'fixture', '--issues', lockIssues])
  let dir, planFile, plannedPolicy, makePlanDoc, rev0
  if (!noncanonical) {
    const identity = JSON.parse(sh(process.execPath, [writer, 'solo-init', '--owner-token', token, '--session', 'fixture', '--run-id', runId, '--issue', String(n), '--title', 'fixture', '--url', `https://github.com/example/repo/issues/${n}`, '--branch', branch, '--base', base, '--policy', policyFile, '--actor-id', String(ACTOR), '--strategy-source', 'default_strategy']))
    dir = identity.record_directory
  } else {
    const resolvedPolicy = JSON.parse(resolved.stdout)
    plannedPolicy = planPolicy(resolvedPolicy, { strategySource: 'default_strategy', operatorPins: [] })
    const devflowRoot = join(git(repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'dev-flow-v2')
    makePlanDoc = (revs) => {
      let prev = 'genesis'
      return {
        schema: 1, slate_id: slate,
        revisions: revs.map((plan, seq) => {
          const content = { seq, at: `2026-01-01T00:0${seq}:00Z`, reason: `fixture rev ${seq}`, plan }
          const digest = chainDigest(content, prev)
          const rev = { ...content, prev_digest: prev, digest }
          prev = digest
          return rev
        }),
      }
    }
    const baseLane = { lane: `lane-${issueNum}`, issue: issueNum, branch, run_id: runId, fence: ['a.txt'], expansions: [] }
    rev0 = noncanonical.retained
      ? {
          repo: 'example/repo', base_sha: base, policy: plannedPolicy,
          dispatcher: { kind: 'interactive', parallel_cap: plannedPolicy.breadth.max_parallel_agents, foreman_max_parallel: null },
          issues: [{ number: issueNum, title: `Synthetic ${issueNum}`, url: `https://github.com/example/repo/issues/${issueNum}`, verdict: 'handed-off', pr: PR, candidate_files: ['a.txt'], blocked_by: [] }],
          merge_queue: [{ issue: issueNum, pr: PR }],
          overlaps: [], lanes: [],
          retained_lanes: [{ lane: baseLane, policy: plannedPolicy, state: 'working' }],
        }
      : {
          repo: 'example/repo', base_sha: base, policy: plannedPolicy,
          dispatcher: { kind: 'interactive', parallel_cap: plannedPolicy.breadth.max_parallel_agents, foreman_max_parallel: null },
          issues: [
            { number: issueNum, title: `Synthetic ${issueNum}`, url: `https://github.com/example/repo/issues/${issueNum}`, verdict: 'valid', candidate_files: ['a.txt'], blocked_by: [] },
            ...(noncanonical.staleOnly ? [{ number: otherIssue, title: `Synthetic ${otherIssue}`, url: `https://github.com/example/repo/issues/${otherIssue}`, verdict: 'valid', candidate_files: ['b.txt'], blocked_by: [] }] : []),
          ],
          overlaps: [], lanes: [baseLane],
        }
    planFile = join(devflowRoot, 'slates', slate, 'plan.json')
    mkdirSync(join(planFile, '..'), { recursive: true })
    put(planFile, makePlanDoc([rev0]))
    dir = join(devflowRoot, 'runs', runId)
    mkdirSync(dir, { recursive: true })
    writeFileSync(join(dir, 'owner-slate'), `${slate}\n`)
    put(join(dir, 'policy.json'), { ...resolvedPolicy, rigor: { ...resolvedPolicy.rigor, source: resolvedPolicy.rigor.source ?? plannedPolicy.rigor_source } })
    const at = '2026-01-01T00:00:00Z'
    put(join(dir, 'run.json'), {
      schema: 2, run_id: runId, initiated_by: 'human', started_at: at,
      dispatch_admission: { slate, working: 1, in_flight: 1, at },
      stage_transitions: [{ stage: 'kickoff', entered_at: at, exit: 'fixture kickoff' }],
      receipts: [], interventions: [], outcome: null, pr: null,
      evidence_comments: [], evidence_registrations: [], pr_bindings: [],
      outcome_transitions: [], settlements: [], promotion: null,
    })
    const active = sh('bash', [monitorSh, 'active-path', '--branch', branch, '--repo-root', repo])
    sh('bash', [monitorSh, 'activate', '--active-state', active, '--run-id', runId, '--branch', branch,
      '--expected-predecessor', 'absent', '--expected-generation', '0', '--registry-revision', base,
      '--writer', 'feature-owner', '--repo-root', repo])
  }
  const write = (cmd, ...a) => sh(process.execPath, [writer, cmd, '--owner-token', token, '--slate', slate, '--session', 'fixture', '--run-id', runId, ...a])
  write('transition', '--stage', 'claim')
  for (const stage of ['implement', 'verify', 'security', 'integration']) write('transition', '--stage', stage, '--exit', 'fixture done')
  write('bind-pr', '--number', String(PR), '--url', `https://github.com/example/repo/pull/${PR}`)
  if (noncanonical?.staleOnly) {
    put(planFile, makePlanDoc([rev0, {
      repo: 'example/repo', base_sha: base, policy: plannedPolicy,
      dispatcher: { kind: 'interactive', parallel_cap: plannedPolicy.breadth.max_parallel_agents, foreman_max_parallel: null },
      issues: [
        { number: issueNum, title: `Synthetic ${issueNum}`, url: `https://github.com/example/repo/issues/${issueNum}`, verdict: 'done', candidate_files: [], blocked_by: [] },
        { number: otherIssue, title: `Synthetic ${otherIssue}`, url: `https://github.com/example/repo/issues/${otherIssue}`, verdict: 'valid', candidate_files: ['b.txt'], blocked_by: [] },
      ],
      overlaps: [],
      lanes: [{ lane: `lane-${otherIssue}`, issue: otherIssue, branch: `other-${otherIssue}`, run_id: `fx-${otherIssue}-r1`, fence: ['b.txt'], expansions: [] }],
    }]))
  }
  put(db, { actor: ACTOR, login: 'solo-writer', next_id: 100, now: '2026-01-01T00:00:00Z', comments: {}, asset_base: toolHead, registry: Buffer.from(JSON.stringify(registry)).toString('base64'),
    pr: { number: PR, url: `https://github.com/example/repo/pull/${PR}`, title: 'feat: fixture', state: 'OPEN', isDraft: true, isCrossRepository: false, headRefOid: head, body: `Refs #${issueNum}\n`,
      reviewDecision: 'REVIEW_REQUIRED', mergeStateStatus: 'BLOCKED', headRefName: branch, baseRefName: 'main', baseRefOid: base, closingIssuesReferences: [] } })
  const github = () => read(db)
  const edit = (fn) => { const d = github(); fn(d); writeFileSync(db, JSON.stringify(d)) }
  const calls = () => existsSync(`${db}.log`) ? readFileSync(`${db}.log`, 'utf8').split('\n').filter(Boolean) : []
  const activity = () => JSON.parse(sh('bash', [join(integrate, 'readiness-gate.sh'), 'fingerprint', '--repo', 'example/repo', '--pr', String(PR)]).split('\n').at(-1)).fingerprint
  // A result derived from a checked-in valid fixture: this run, this head, now.
  const result = (name, { round = 1, cycles = false, snapshot = {}, patch = (r) => r } = {}) => {
    const original = read(join(valid, `${name}.json`))
    const r = JSON.parse(JSON.stringify(original).replaceAll(original.head, head))
    const now = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')
    Object.assign(r, { produced_at: now, run: { run_id: runId, initiated_by: 'human' } })
    Object.assign(r.payload, { settled_at: now, integration_round: round })
    if (!cycles) { r.payload.codex_cycle = null; delete r.payload.finder_cycles }
    for (const finding of r.payload.findings) finding.id = finding.id.replace(/^integration-r\d+-/, `integration-r${round}-`)
    if (r.payload.collection.snapshot.activity) r.payload.collection.snapshot.activity = activity()
    Object.assign(r.payload.collection.snapshot, snapshot)
    const file = join(tmp, `result-${n}-${++counter}.json`)
    put(file, patch(r))
    return file
  }
  const adjudication = (round, findingIds) => {
    const file = join(tmp, `adjudication-${n}-${round}.json`)
    put(file, { schema: 2, run_id: runId, stage: 'integration', round, reviewed_head: head, adjudications: findingIds.map((finding_id) => ({ finding_id, reviewer_priority: null, adjudicated_priority: 'P2', disposition: 'decline', reason: 'fixture decline', evidence: 'change.txt:1 is a fixture', override: null })) })
    return file
  }
  const driverArgs = (resultFile, extra = [], stubs = {}, { as = slate, ownerToken = token, repoArg = 'example/repo', timeout } = {}) => [
    'bash', [command, '--repo', repoArg, '--pr', String(PR), '--slate', as, '--session', 'fixture', '--run-id', runId, ...(resultFile ? ['--result', resultFile, '--actor-id', String(ACTOR)] : []), ...extra],
    { cwd: repo, env: { ...env, RUN_RECORD_OWNER_TOKEN: ownerToken, ...stubs }, encoding: 'utf8', timeout, killSignal: 'SIGKILL' },
  ]
  const drive = (resultFile, extra, stubs, options) => {
    const r = spawnSync(...driverArgs(resultFile, extra, stubs, options))
    const captured = git(repo, 'rev-parse', branch)
    if (r.stdout.trim()) {
      const outcome = JSON.parse(r.stdout)
      assert.deepEqual([outcome.run, outcome.head], [{ run_id: runId, generation: 1 }, captured], 'outcome binds the run, generation and captured head')
      const file = join(tmp, `outcome-${n}.json`)
      writeFileSync(file, r.stdout)
      const checked = spawnSync(process.execPath, [validator, 'stage-outcome', file], { encoding: 'utf8' })
      assert.equal(checked.status, 0, `stage outcome invalid: ${checked.stderr}`)
      r.outcome = outcome
    }
    return r
  }
  const record = () => read(join(dir, 'run.json'))
  const writeCount = (op) => existsSync(`${db}.writes`) ? readFileSync(`${db}.writes`, 'utf8').split('\n').filter((item) => item === op).length : 0
  // What a restart must never duplicate or lose.
  const effects = () => ({
    receipts: record().receipts.filter((receipt) => receipt.kind === 'pass').length,
    adjudications: existsSync(join(dir, 'adjudications')) ? readdirSync(join(dir, 'adjudications')).length : 0,
    comments: (github().comments[issueNum] ?? []).length,
    markers: record().evidence_comments.length,
    edits: writeCount('edit'),
  })
  return { n, issueNum, repo, remote, branch, dir, head, base, PR, runId, slate, token, env, sh, write, github, edit, calls, activity, result, adjudication, driverArgs, drive, record, effects, writeCount }
}
const expect = (r, code, outcome, label) => {
  assert.equal(r.status, code, `${label}: ${r.stdout}${r.stderr}`)
  assert.equal(r.outcome?.outcome, outcome, `${label}: outcome`)
  return r
}
const refs = (r, kind) => r.outcome.evidence.filter((item) => item.kind === kind).map((item) => item.ref)
const NONE = { receipts: 0, adjudications: 0, comments: 0, markers: 0, edits: 0 }

const checker = join(integrate, 'check-codex-cloud-review.sh')
// Give ordinary subprocesses room on loaded runners. The finite stubs outlast
// the driver's bound, but still exit on their own if a test removes the bound.
const hangTimeoutMs = 10_000
const stubExitMs = 2 * hangTimeoutMs
// Keep the test processes finite even if the driver's cleanup regresses.
// Readiness markers prove the subprocesses were running before an interrupt.
const treeBin = join(tmp, 'tree-bin')
mkdirSync(treeBin)
writeFileSync(join(treeBin, 'git'), `#!/usr/bin/env bash
exec node "$HANDOFF_TREE" "$HANDOFF_PROBE_KIND" "$HANDOFF_PROBE_FILE" "$HANDOFF_PROBE_MS"
`, { mode: 0o755 })
const tree = join(tmp, 'command-tree.cjs')
writeFileSync(tree, `
const fs = require('node:fs')
const { spawn } = require('node:child_process')
const [kind, file, lifetime] = process.argv.slice(2)
const due = Date.now() + Number(lifetime)
const mark = (path, data) => {
  fs.writeFileSync(path + '.tmp', JSON.stringify(data))
  fs.renameSync(path + '.tmp', path)
}
if (kind === 'interrupt' || kind === 'leaf') {
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => {
      fs.appendFileSync(file + '.signals', kind + ' ' + signal + '\\n')
      if (kind !== 'leaf' || process.env.HANDOFF_IGNORE !== signal) process.exit(0)
    })
  }
}
if (kind === 'leaf') {
  if (process.env.HANDOFF_WAIT_RELEASE) {
    const timer = setInterval(() => {
      if (!fs.existsSync(file + '.release')) return
      mark(file + '.late', {})
      process.exit(0)
    }, 25)
    setTimeout(() => clearInterval(timer), Number(lifetime))
  } else setTimeout(() => mark(file + '.late', {}), Number(lifetime))
  mark(file + '.leaf', { pid: process.pid })
} else if (kind === 'completed') {
  mark(file, { pid: process.pid })
  setTimeout(() => process.exit(91), Number(lifetime))
} else {
  const gated = kind === 'interrupt' || kind === 'retire'
  const child = gated
    ? spawn(process.execPath, [__filename, 'leaf', file, lifetime], { stdio: 'ignore' })
    : spawn('sleep', [String(Number(lifetime) / 1000)], {
      detached: kind === 'escape', stdio: ['ignore', kind === 'escape' ? 'inherit' : 'ignore', 'ignore'],
    })
  const arm = () => {
    if (gated && !fs.existsSync(file + '.leaf')) setTimeout(arm, 25)
    else {
      mark(file, { pid: process.pid, child: child.pid, watchdog: process.ppid, due })
      if (kind === 'retire') process.exit(0)
    }
  }
  arm()
  if (kind === 'sleep') child.on('exit', (code) => { if (code === 0) mark(file + '.late', {}) })
  else setTimeout(() => {}, Number(lifetime))
}
`)
const running = (pid) => {
  const result = spawnSync('ps', ['-o', 'state=', '-p', String(pid)], { encoding: 'utf8' })
  assert.ifError(result.error)
  assert.equal(result.stderr, '')
  const state = result.stdout.trim()
  return Boolean(state && !state.startsWith('Z'))
}
const cleanup = (pid) => {
  if (!pid || !running(pid)) return
  try { process.kill(pid, 'SIGKILL') } catch (error) { if (error.code !== 'ESRCH') throw error }
}
const cleanupLimitMs = 15_000
const waitFor = async (test, reason, deadline = performance.now() + 60_000) => {
  while (performance.now() < deadline) {
    if (test()) {
      assert.ok(performance.now() <= deadline, reason)
      return
    }
    await delay(25)
  }
  assert.fail(reason)
}
async function probeDriver(target, result, file, stubs, verify, { extra = [], commandTimeout = hangTimeoutMs } = {}) {
  const [program, args, options] = target.driverArgs(result, [...extra, '--command-timeout-ms', String(commandTimeout)], stubs, { timeout: 60_000 })
  const driver = spawn(program, args, { ...options, detached: true })
  // Detached drivers don't receive the worker group's signal.
  const forward = signal => driver.kill(signal)
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, forward)
  let stdout = '', stderr = ''
  driver.stdout.setEncoding('utf8').on('data', (chunk) => { stdout += chunk })
  driver.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk })
  driver.stdin.end()
  const exitedAt = new Promise((resolve) => driver.once('exit', () => resolve(performance.now())))
  const exited = new Promise((resolve) => driver.on('close', (status, signal) => resolve({ status, signal, stdout, stderr })))
  let ready
  try {
    const limit = Date.now() + 30_000
    while (!existsSync(file) && driver.exitCode === null && driver.signalCode === null && Date.now() < limit) await delay(25)
    assert.ok(existsSync(file), `probe did not arm: ${file}\n${stderr}`)
    ready = read(file)
    return await verify({ ready, driver, exited, exitedAt })
  } finally {
    cleanup(ready?.child)
    cleanup(ready?.pid)
    if (driver.exitCode === null && driver.signalCode === null) cleanup(driver.pid)
    await exited
    for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.off(signal, forward)
  }
}

function killAtPublishedRead(target, result, extra, stubs = {}) {
  const file = join(tmp, `post-publish-${target.n}`)
  return probeDriver(target, result, file, {
    ...stubs, STUB_GH_FAIL: 'after-publish:kill', HANDOFF_PROBE_FILE: file, HANDOFF_PROBE_MS: '60000',
  }, async ({ ready, driver, exited }) => {
    process.kill(driver.pid, 'SIGKILL')
    const reply = await exited
    await waitFor(() => !running(ready.pid), 'the post-publish read stopped')
    return reply
  }, { extra, commandTimeout: 60_000 })
}
const handAdded = '- [ ] added by hand after the interrupted publish'
const realBash = execFileSync('sh', ['-c', 'command -v bash'], { env: baseEnv, encoding: 'utf8' }).trim()

if (part === 'cycle') {
// 0. A result that carries a real recorded Codex cycle: the shipped policy
// (integration cap above 0), the real checker's reservation, the owner's
// reserve and attach captures, then the handoff with --codex-state.
const y = fixture({ policy: readFileSync(join(source, '.devflow.toml'), 'utf8') })
const codexState = join(git(y.repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'integrate-codex/example/repo', `${y.PR}.json`)
mkdirSync(join(codexState, '..'), { recursive: true })
const stamp = () => new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')
const codex = { id: 199175422, login: 'chatgpt-codex-connector[bot]', type: 'Bot' }
y.edit((d) => { d.users = { [codex.login]: codex } })
y.sh('bash', [checker, 'reserve', '--state', codexState, '--repo', 'example/repo', '--pr', String(y.PR), '--head', y.head, '--attempt', '1', '--run-id', y.runId, '--timeout-min', '10', '--finder', 'codex-cloud'])
y.write('integration-review-capture', '--state', codexState, '--authority-kind', 'reserve')
y.edit((d) => { d.comments[y.PR] = [{ id: 200, body: '@codex review', issue_url: `https://api.github.com/repos/example/repo/issues/${y.PR}`, created_at: stamp(), updated_at: stamp(), user: { id: ACTOR, login: 'solo-writer', type: 'User' } }] })
y.sh('bash', [checker, 'attach', '--state', codexState, '--trigger-id', '200'])
y.edit((d) => { d.reactions = { 200: [{ id: 901, content: '+1', created_at: stamp(), user: codex }] } })
y.write('integration-review-capture', '--state', codexState, '--authority-kind', 'attach')
const cycled = y.result('collection-clean-stable-head', { cycles: true, patch: (r) => {
  r.payload.codex_cycle = { head: y.head, cycle: 1, attempt: 1, trigger_comment_id: '200', exit_code: 0, accepted: { surface: 'reaction', id: '901', reviewed_commit: y.head } }
  return r
} })
const unauthenticated = expect(y.drive(cycled), 2, 'terminal-blocker', 'a Codex cycle with no --codex-state')
assert.match(unauthenticated.outcome.next_action.reason, /--codex-state and --codex-repo-dir/, 'the receipt refuses a cycle it cannot authenticate')
assert.deepEqual(y.effects(), NONE)
const receiptedCycle = expect(y.drive(cycled, ['--codex-state', codexState, '--codex-repo-dir', y.repo]), 0, 'progress', 'a result with a real recorded Codex cycle')
assert.deepEqual([refs(receiptedCycle, 'record'), refs(receiptedCycle, 'review'), refs(receiptedCycle, 'receipt')], [['integrator-pass 1'], ['codex-cloud cycle 1'], ['integration-r1-integrator']])
assert.deepEqual(y.effects(), { ...NONE, receipts: 1, edits: 1 })
// A required completion actor cannot be exempted by the resolved table.
const resolvedFile = join(y.dir, 'policy.json')
const resolved = read(resolvedFile)
resolved.stages.integration.expected_activity = { workflows: [], notices: [{ actor_id: codex.id, surface: 'review', body: 'Trial ended.' }] }
put(resolvedFile, resolved)
const refused = spawnSync('bash', [join(integrate, 'promote.sh'), '--repo', 'example/repo', '--pr', String(y.PR),
  '--head', y.head, '--record', y.dir, '--slate', y.slate, '--session', 'fixture', '--owner-token', y.token,
  '--run-id', y.runId, '--integration-cap', String(resolved.rounds.integration), '--remediation-cap', String(resolved.rounds.remediation),
  '--integrator-result', cycled, '--codex-recheck', codexState, '--codex-repo-dir', y.repo, '--branch', y.branch, '--issue', String(y.issueNum)],
{ cwd: y.repo, env: y.env, encoding: 'utf8' })
assert.equal(refused.status, 16, refused.stdout + refused.stderr)
assert.match(refused.stderr, /required finder codex-cloud.*listed notice actor.*completion\.actor_id in the finder list under \[stage\.integration\]/)
assert.equal(y.writeCount('ready'), 0)
console.log('PASS: a result with a real recorded Codex cycle is receipted through --codex-state and reaches progress')
}

function promotionClock(fx) {
  const bin = join(tmp, 'clock')
  mkdirSync(bin)
  writeFileSync(join(bin, 'date'), `#!/bin/sh
if [ -n "$STUB_AFTER_POLL" ] && [ "$2" = +%Y-%m-%dT%H:%M:%SZ ] && [ "$(cat "$HANDOFF_GH_DB.clock")" -ge 30 ]; then
    echo "$STUB_AFTER_POLL"
    exit 0
fi
if [ "$1" = +%s ]; then cat "$HANDOFF_GH_DB.clock"; else exec date-real "$@"; fi
`.replace('date-real', fx.sh('sh', ['-c', 'command -v date'])), { mode: 0o755 })
  writeFileSync(join(bin, 'sleep'), `#!/bin/sh
[ "$1" = 10 ] || exit 1
echo "$(( $(cat "$HANDOFF_GH_DB.clock") + $1 ))" >"$HANDOFF_GH_DB.clock"
`, { mode: 0o755 })
  writeFileSync(join(bin, 'timeout'), `#!/bin/sh
if [ -n "$HANG_LAST_SAMPLE" ] && [ "$(cat "$HANDOFF_GH_DB.clock")" = 290 ]; then
    case "$*" in
    *actions/runs?*)
        echo "$3" >"$HANDOFF_GH_DB.limit"
        echo 300 >"$HANDOFF_GH_DB.clock"
        exit 124
        ;;
    esac
fi
exec timeout-real "$@"
`.replace('timeout-real', fx.sh('sh', ['-c', 'command -v timeout || command -v gtimeout'])), { mode: 0o755 })
  return bin
}

if (part === 'notices' || part === 'runs') {
  const fx = fixture()
  const result = fx.result('collection-clean-stable-head')
  expect(fx.drive(result), 0, 'progress', 'prepare the real gate and recorded pass')
  const policyFile = join(fx.dir, 'policy.json')
  const policy = read(policyFile)
  const workflow = '.github/workflows/ready.yml'
  const body = 'Trial ended.'
  const bot = { id: 165735046, login: 'greptile[bot]', type: 'Bot' }
  const review = { id: 55, body, user: bot, state: 'COMMENTED', submitted_at: fx.github().now }
  const comment = { id: 65, body, user: bot, created_at: fx.github().now, updated_at: fx.github().now }
  const notices = ['review', 'comment'].map(surface => ({ actor_id: bot.id, surface, body }))
  const table = { workflows: [workflow], notices }
  const clock = fx.env.HANDOFF_GH_DB + '.clock'
  const bin = promotionClock(fx)
  const original = fx.github()
  const state = join(fx.repo, '.git/dev-flow-v2')
  const saved = join(tmp, 'before-promotion')
  cpSync(state, saved, { recursive: true })
  function promote(name, activity, expected, expected_activity = table, env = {}) {
    rmSync(state, { recursive: true })
    cpSync(saved, state, { recursive: true })
    put(policyFile, expected_activity ? { ...policy, stages: { ...policy.stages, integration: { ...policy.stages.integration, expected_activity } } } : policy)
    put(fx.env.HANDOFF_GH_DB, { ...original, activity })
    writeFileSync(clock, '0')
    const ready = fx.writeCount('ready'), undo = fx.writeCount('ready-undo'), start = fx.calls().length
    const r = spawnSync('bash', [join(integrate, 'promote.sh'), '--repo', 'example/repo', '--pr', String(fx.PR),
      '--head', fx.head, '--record', fx.dir, '--slate', fx.slate, '--session', 'fixture', '--owner-token', fx.token,
      '--run-id', fx.runId, '--integration-cap', '0', '--remediation-cap', String(policy.rounds.remediation),
      '--integrator-result', result, '--branch', fx.branch, '--issue', String(fx.issueNum)],
    { cwd: fx.repo, env: { ...fx.env, PATH: bin + ':' + fx.env.PATH, ...env }, encoding: 'utf8' })
    assert.equal(r.status, expected, name + '\n' + r.stdout + r.stderr)
    assert.equal(fx.writeCount('ready') - ready, expected === 16 ? 0 : 1, name)
    assert.equal(fx.writeCount('ready-undo') - undo, [13, 15].includes(expected) ? 1 : 0, name)
    assert.equal(fx.github().pr.isDraft, [13, 15, 16].includes(expected), name)
    if (expected === 11) assert.match(r.stderr, activity.redAfterReady ? /checks-failing.*readiness withdrawn/ : /content-moved.*readiness withdrawn/)
    const calls = fx.calls().slice(start)
    assert.equal(calls.filter(c => c.startsWith('pr ready --undo')).length, [13, 14, 15].includes(expected) ? 1 : 0, name)
    assert.equal(r.stderr.includes('Expected activity:'), expected === 0 && !!expected_activity, name)
    return { calls, seconds: Number(readFileSync(clock, 'utf8')), stderr: r.stderr }
  }
  if (part === 'notices') {
    const human = { ...comment, user: { ...bot, type: 'User' } }
    promote('added text', { reviews: [{ ...review, body: body + ' Stop!' }] }, 13)
    promote('old review edited into the notice', { between: { ...review, body: 'Earlier' }, reviews: [review] }, 13)
    const person = { ...human, id: 66, body: 'Stop!' }
    promote('person after comparison', { comments: [comment], late: [person] }, 11)
    for (const when of ['late', 'afterLabel']) {
      const listed = promote('notice ' + when, { comments: [], [when]: [comment] }, 0)
      assert.equal(listed.calls.filter(c => c.endsWith('/reviews')).length, 11, 'one extra fingerprint and one live check')
      assert.match(listed.stderr, /Expected activity: notices \[comment 65\]/)
      promote('person beside notice ' + when, { comments: [], [when]: [comment, person] }, 11)
    }
    const next = { ...comment, id: 67 }
    // Read 3 closes the first live check. Read 4 refreshes the comparison.
    for (const [name, onRead] of [
      ['inside a check', { 3: [comment] }],
      ['around a check', { 2: [comment], 4: [next] }],
    ]) {
      const listed = promote(name, { comments: [], onRead }, 0)
      assert.equal(listed.calls.filter(c => c.endsWith('/reviews')).length, 11, name)
      assert.ok(listed.stderr.includes(onRead[4] ? 'comment 65, comment 67' : 'comment 65'), name)
      const last = onRead[4] ? 4 : 3
      promote('person ' + name, { comments: [], onRead: { ...onRead, [last]: [...onRead[last], person] } }, 11)
    }
    // Read 6 closes the repeated check. No third check is permitted.
    const twice = promote('content moved twice', { comments: [], onRead: { 3: [comment], 6: [next] } }, 11)
    assert.equal(twice.calls.filter(c => c.endsWith('/reviews')).length, 9)
    promote('person with listed review id and text', { reviews: [{ ...review, user: human.user }] }, 13)
    promote('title changed during wait', { titleMove: true }, 13)
    promote('person at comparison', { reviews: [review], comments: [human] }, 13)
    promote('other bot', { comments: [{ ...comment, user: { ...bot, id: 99 } }] }, 13)
    for (const state of ['APPROVED', 'CHANGES_REQUESTED']) promote(state, { reviews: [{ ...review, state }] }, 13)
    // The review is excused, but the inline surface is always hashed in full.
    promote('inline comment', { reviews: [review], inline: [{ ...comment, pull_request_review_id: 55 }] }, 13)
    promote('edited comment', { comments: [{ ...comment, updated_at: '2026-01-02T00:00:00Z' }] }, 13)
    promote('wrong surface', { comments: [comment] }, 13, { workflows: [], notices: [notices[0]] })
    promote('head moved', {}, 13, table, { STUB_GH_READY_MISMATCH: fx.base })
    const moved = promote('head moved during wait', { move: fx.head }, 13)
    assert.equal(moved.seconds, 30)
    const behind = promote('base moved during wait', { baseMove: true }, 13)
    assert.equal(behind.seconds, 30)
    assert.match(behind.stderr, /base moved.*confirmed draft/)
    const lost = promote('failed ready after mutation', {}, 15, table, { STUB_GH_FAIL: 'after:ready' })
    assert.equal(lost.seconds, 0)
    assert.equal(lost.calls.filter(c => c.includes('actions/runs?')).length, 3)
    promote('failed undo', { comments: [human] }, 14, table, { STUB_GH_FAIL: 'before:ready-undo' })
    const plain = promote('no table', {}, 0, null)
    assert.equal(plain.seconds, 0)
    assert.deepEqual(['actions/runs?', '/reviews', '/issues/' + fx.PR + '/comments'].map(key =>
      plain.calls.filter(call => call.includes(key)).length), [6, 7, 7], plain.calls.join('\n'))
    const red = promote('required build fails after promotion', { redAfterReady: true }, 11)
    const afterReady = red.calls.slice(red.calls.findIndex(c => c.startsWith('pr ready ')))
    assert.equal(afterReady.filter(c => c.includes('/check-runs?')).length, 1, 'do not retry a red check')
    const afterPoll = new Date(Date.now() + 30_000).toISOString().replace(/\.\d{3}Z$/, 'Z')
    const accepted = promote('new notices', { reviews: [review], comments: [comment] }, 0, { notices, workflows: [] }, { STUB_AFTER_POLL: afterPoll })
    assert.equal(fx.record().promotion.promoted_at, afterPoll)
    assert.equal(accepted.seconds, 30)
    assert.match(accepted.stderr, /Expected activity: notices \[review 55, comment 65\], runs \[\]/)
    console.log('PASS: promotion accepts only new exact bot notices and watches the full digest')
  } else {
    const run = { id: 1, run_attempt: 1, head_sha: fx.head, path: workflow, event: 'pull_request', status: 'completed', conclusion: 'success' }
    const pending = { ...run, status: 'in_progress', conclusion: null }
    const unexpected = { ...run, id: 101, path: '.github/workflows/other.yml' }
    const first = Array.from({ length: 100 }, (_, i) => ({ ...run, id: i + 1, event: 'push' }))
    const missing = promote('unused second path missing', { missing: 'contents/' + unexpected.path }, 16,
      { workflows: [workflow, unexpected.path], notices: [] })
    assert.ok(missing.stderr.includes('BLOCKER: cannot read workflow at base for ' + unexpected.path))
    const wrong = promote('comment is no declaration', { workflow: '# types: [ready_for_review]\ntypes: [opened] # ready_for_review\nname: ready_for_review' }, 16)
    assert.ok(wrong.stderr.includes('BLOCKER: ready_for_review not declared at base in a form that is understood for ' + workflow))
    const retry = promote('failed sample between pending and green', { samples: [[pending], null, null, [run]] }, 0)
    assert.equal(retry.seconds, 40)
    assert.match(retry.stderr, /Expected activity: notices \[\], runs \[\.github\/workflows\/ready.yml 1\]/)
    const unlisted = promote('unlisted on page two', { samples: [[...first, unexpected]] }, 13)
    assert.ok(unlisted.stderr.includes('unlisted workflow ' + unexpected.path))
    promote('unlisted on notice-only policy', { samples: [[run]] }, 13, { workflows: [], notices })
    assert.match(promote('rerun', { before: [run], samples: [[{ ...run, run_attempt: 2 }]] }, 13).stderr, /vanished or restarted/)
    assert.match(promote('vanished pending run', { samples: [[pending], null, []] }, 13).stderr, /vanished or restarted/)
    assert.match(promote('list failed', { samples: [[run], [run], null] }, 13).stderr, /no complete run list before deadline/)
    assert.match(promote('baseline read failed', { failBaseline: true }, 16).stderr, /BLOCKER: cannot read workflow run baseline/)
    assert.match(promote('new run on attempt two', { samples: [[{ ...run, run_attempt: 2 }]] }, 13).stderr, /vanished or restarted/)
    for (const [name, sample] of [
      ['total count mismatch', { samples: [[run]], count: 2 }],
      ['duplicate id', { samples: [[run, run]] }],
      ['other head', { samples: [[{ ...run, head_sha: fx.base }]] }],
    ]) assert.match(promote(name, sample, 13).stderr, /no complete run list before deadline/)
    const hung = promote('last read hangs', { samples: [null] }, 13, table, { HANG_LAST_SAMPLE: '1' })
    assert.equal(hung.seconds, 300)
    assert.equal(readFileSync(fx.env.HANDOFF_GH_DB + '.limit', 'utf8').trim(), '10')
    promote('overdue read', { samples: [[run]], overdue: true }, 13)
    promote('unrelated block list', { workflow: 'types:\n  - opened\n  # - ready_for_review\npaths:\n  - ready_for_review' }, 16)
    promote('quoted inline list', { workflow: 'types: [opened, "ready_for_review"] # note' }, 0)
    promote('quoted block list', { workflow: "types:\n  - opened\n  - 'ready_for_review' # note" }, 0)
    for (const conclusion of ['failure', 'cancelled', 'neutral']) {
      const failed = promote(conclusion, { samples: [[{ ...run, conclusion }, { ...run, id: 2 }]] }, 13)
      assert.ok(failed.stderr.includes(workflow + ' ended with ' + conclusion))
    }
    const timeout = promote('timeout', { samples: [[pending]] }, 13)
    assert.equal(timeout.seconds, 290)
    assert.match(timeout.stderr, /runs still going at deadline/)
    const skipped = { ...run, event: 'pull_request_target', conclusion: 'skipped' }
    promote('skipped on page two', { workflow: 'types:\n  - ready_for_review', samples: [[...first, { ...skipped, id: 101 }]] }, 0)
    const accepted = promote('pending then green', { samples: [[pending], [pending], [pending], [run]] }, 0, { notices: [], workflows: [workflow] })
    assert.equal(accepted.seconds, 40)
    assert.equal(accepted.calls.filter(c => c.includes('contents/' + workflow)).length, 1)
    assert.equal(accepted.calls.filter(c => c.endsWith('/reviews')).length, 7, 'no notice baseline without notices')
    console.log('PASS: promotion waits for every declared workflow and checks every page')
  }
}

if (part === 'status') {
// 0b. harmon-devkit#1787: declared bot status spans. Real versions of the
// comment on harmon-devkit#2621; v8 -> v9 is the rewrite `gh pr ready` caused.
{
  const fixtures = join(source, 'scripts/fixtures/comment-activity')
  const { status_comments } = read(join(fixtures, 'registry-status-comments.json'))
  const rolling = read(join(fixtures, 'pr-2621.json')).versions
  const botComment = (version, body = rolling[version].body) =>
    ({ id: 90, user: { id: 136622811, login: 'coderabbitai[bot]' }, body, created_at: rolling.v2.edited_at, updated_at: rolling[version].edited_at })
  // Without the key: the repository's own registry carries it once the list ships.
  const { status_comments: shipped, ...without } = registry
  const declaring = JSON.stringify({ ...without, status_comments })
  const encoded = (text) => Buffer.from(text).toString('base64')
  const withComment = (declared = true) => {
    const fx = fixture()
    fx.edit((d) => {
      d.registry = encoded(declared ? declaring : JSON.stringify(without))
      d.comments[fx.PR] = [botComment('v8')]
    })
    return fx
  }
  const readyRewrite = join(tmp, 'ready-rewrite.md')
  writeFileSync(readyRewrite, rolling.v9.body)

  const kept = withComment()
  const keptResult = kept.result('collection-clean-stable-head')
  const held = kept.activity()
  kept.edit((d) => { d.comments[kept.PR] = [botComment('v9')] })
  assert.equal(kept.activity(), held, 'the gate holds its value over the status rewrite')
  expect(kept.drive(keptResult), 0, 'progress', 'a declared status rewrite between the snapshot and the handoff')

  const found = withComment()
  const foundResult = found.result('collection-clean-stable-head')
  found.edit((d) => { d.comments[found.PR] = [botComment('v9', `${rolling.v9.body}\nThe rollback loses data.\n`)] })
  const stale = expect(found.drive(foundResult), 14, 'terminal-blocker', 'review content added to the declared comment')
  assert.ok(JSON.stringify(stale.outcome).includes(`review activity is ${found.activity()}, not`), 'the driver and the gate derive the same value')

  const ready = withComment()
  const readyResult = ready.result('collection-clean-stable-head')
  // The list reads before the ready mutation and not after it: the second
  // fingerprint takes the check's list, so it stays promoted.
  expect(ready.drive(readyResult, ['--promote'], { STUB_GH_READY_COMMENT: readyRewrite, STUB_GH_REGISTRY_GONE_AFTER_READY: '1' }), 20, 'handoff-complete', 'the rewrite gh pr ready causes does not undo the promotion')
  assert.equal(ready.github().comments[ready.PR].find((comment) => comment.id === 90).body, rolling.v9.body, 'the rewrite landed')
  assert.equal(ready.writeCount('ready-undo'), 0)

  const plain = withComment(false)
  const plainResult = plain.result('collection-clean-stable-head')
  const undone = plain.drive(plainResult, ['--promote'], { STUB_GH_READY_COMMENT: readyRewrite })
  assert.notEqual(undone.status, 20, `${undone.stdout}${undone.stderr}`)
  assert.equal(plain.writeCount('ready-undo'), 1, 'without the declaration the same rewrite still undoes the promotion')

  // The gate takes the snapshot, the driver derives its own value: progress
  // means both read the same list.
  for (const [label, setup, said] of [
    ['broken base64', (d) => { d.registry = `${encoded(declaring)}!!` }, 1],
    ['two JSON documents', (d) => { d.registry = encoded(`${declaring}\n${declaring}`) }, 1],
    ['a base commit in capitals', (d) => { d.upper_base = true }, 0],
    ['a repository without the file', (d) => { d.registry_failure = '404' }, 0],
    ['a failing read', (d) => { d.registry_failure = '500' }, 1],
    ['a line on standard error beside a good read', (d) => { d.registry_hint = 'A new release of gh is available' }, 0],
  ]) {
    const fx = withComment()
    fx.edit(setup)
    const r = expect(fx.drive(fx.result('collection-clean-stable-head')), 0, 'progress', `the gate and the driver answer the same for ${label}`)
    assert.equal(r.stderr.split('every comment counts in full').length - 1, said, `${label}: said`)
  }
}
console.log('PASS: a declared status rewrite holds through gate, driver and promotion; review content still counts; undeclared is unchanged')
}

if (part === 'f') {
// 1. Stops that write nothing. Each row is one result or one live condition.
const f = fixture()
const stalled = f.result('collection-clean-stable-head')
const hungGitBin = join(tmp, 'hung-git')
mkdirSync(hungGitBin)
writeFileSync(join(hungGitBin, 'git'), `#!/usr/bin/env bash
if [[ "$*" == "$HANDOFF_HUNG_GIT_ARGS"* ]]; then
  count=0
  if [[ -f "$HANDOFF_GIT_COUNT" ]]; then read -r count < "$HANDOFF_GIT_COUNT"; fi
  count=$((count + 1))
  printf '%s\\n' "$count" > "$HANDOFF_GIT_COUNT"
  if [[ "$count" == "$HANDOFF_GIT_HANG_AT" ]]; then
    if [[ -n "\${HANDOFF_PROBE_FILE:-}" ]]; then
      exec node "$HANDOFF_TREE" interrupt "$HANDOFF_PROBE_FILE" "$HANDOFF_PROBE_MS"
    fi
    exec node -e 'setTimeout(() => process.exit(91), ${stubExitMs})'
  fi
fi
PATH="$HANDOFF_REAL_PATH" exec git "$@"
`, { mode: 0o755 })
const hangGit = (args, nth = 1) => ({
  PATH: `${hungGitBin}:${f.env.PATH}`, HANDOFF_REAL_PATH: f.env.PATH, HANDOFF_HUNG_GIT_ARGS: args,
  HANDOFF_GIT_HANG_AT: String(nth), HANDOFF_GIT_COUNT: join(hungGitBin, `count-${nth}-${args.split(' ')[0]}`),
})

const preload = join(tmp, 'timeout-fixture.cjs')
writeFileSync(preload, `
const fs = require('node:fs')
const [script, operation] = process.argv.slice(1)
const hang = () => {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ${stubExitMs})
  process.exit(91)
}
if (script?.endsWith('/validate-result-schemas.mjs') && operation === 'plan' && process.env.STUB_PLAN_HANG_AT) {
  const file = process.env.STUB_PLAN_COUNT
  const count = 1 + (fs.existsSync(file) ? Number(fs.readFileSync(file, 'utf8')) : 0)
  fs.writeFileSync(file, String(count))
  if (count === Number(process.env.STUB_PLAN_HANG_AT)) hang()
}
if (script?.endsWith('/render-dev-flow.mjs') && operation === 'publish' && process.env.STUB_PUBLISH_HANG) {
  const write = fs.writeFileSync
  fs.writeFileSync = (file, ...args) => {
    write(file, ...args)
    if (file === require('node:path').join(require('node:path').dirname(process.env.STUB_PUBLISH_HANG), '.publish-lock')) {
      const run = process.env.STUB_PUBLISH_HANG
      fs.copyFileSync(run, run + '.before-timeout')
      hang()
    }
  }
}
`)
const preloadTimeout = { NODE_OPTIONS: `--require=${JSON.stringify(preload)}` }
const hangPlan = (nth) => ({
  ...preloadTimeout, STUB_PLAN_HANG_AT: String(nth), STUB_PLAN_COUNT: join(tmp, `plan-count-${nth}`),
})
const publish = fixture()
const publishRun = join(publish.dir, 'run.json')
for (const [label, stubs, expected, bound = true, target = f] of [
  ['initial Git lookup', hangGit('rev-parse --path-format=absolute --git-common-dir'), /git rev-parse timed out/, false],
  ['bound branch lookup', hangGit('--no-replace-objects rev-parse --verify --quiet refs/heads/'), /git rev-parse --verify timed out/, false],
  ['second Git common-directory lookup', hangGit('rev-parse --path-format=absolute --git-common-dir', 2), /git rev-parse .* timed out/, false],
  ['repository plan validator', hangPlan(1), /validate-result-schemas\.mjs plan timed out/, false],
  ['lock plan validator', hangPlan(2), /validate-result-schemas\.mjs plan timed out/],
  ['later Git common-directory lookup', hangGit('rev-parse --path-format=absolute --git-common-dir', 3), /git rev-parse .* timed out/],
  ['GitHub read', { STUB_GH_HANG: '1' }, /gh pr view timed out/],
  ['status list read', { STUB_GH_REGISTRY_HANG: '1' }, /gh api agent-registry\.json timed out/],
  ['receipt write', { STUB_WRITER_HANG: 'receipt' }, /run-record receipt timed out/],
  ['publish holding a lock', { ...preloadTimeout, STUB_PUBLISH_HANG: publishRun }, /render publish timed out/, true, publish],
]) {
  const recordPath = join(target.dir, 'run.json')
  const before = readFileSync(recordPath, 'utf8')
  const result = target === f ? stalled : target.result('collection-clean-stable-head')
  const r = target.drive(result, ['--command-timeout-ms', String(hangTimeoutMs)], stubs, { timeout: 60_000 })
  if (bound) {
    expect(r, 12, 'retryable', label)
    assert.match(r.outcome.detail, expected)
    assert.equal(r.outcome.next_action.kind, 'retry')
  } else {
    assert.equal(r.status, 12, r.stderr)
    assert.equal(r.stdout, '', `${label}: the run and head are not yet known`)
    assert.match(r.stderr, expected)
  }
  if (target === publish) {
    const lock = join(target.dir, '.publish-lock')
    assert.ok(existsSync(lock), 'publish reached the lock before timing out')
    assert.ok(r.outcome.detail.includes(lock))
    assert.match(r.outcome.detail, /confirming no owner is running.*remove.*re-run/)
    assert.equal(target.effects().edits, 0, 'the stalled edit never landed')
  }
  const expectedRecord = target === publish ? readFileSync(`${recordPath}.before-timeout`, 'utf8') : before
  assert.equal(readFileSync(recordPath, 'utf8'), expectedRecord, label)
}
console.log('PASS: command timeouts retry without recording progress; a stalled publish names the stale lock')

const probeStubs = (kind, file, extra = {}) => ({
  PATH: `${treeBin}:${f.env.PATH}`, HANDOFF_TREE: tree, HANDOFF_PROBE_KIND: kind, HANDOFF_PROBE_FILE: file,
  HANDOFF_PROBE_MS: String(stubExitMs), ...extra,
})
const pausedWatchdog = join(tmp, 'pause-watchdog-timers.mjs')
writeFileSync(pausedWatchdog, `import { mock } from 'node:test'
import { writeFileSync } from 'node:fs'
if (process.argv[2] === '--watchdog') {
  mock.timers.enable({ apis: ['setTimeout'] })
  const report = process.env.HANDOFF_GROUP_REPORT
  if (report) {
    const send = process.send.bind(process)
    process.send = (message, callback) => send(message, (error) => {
      if (!error && message.pgid !== undefined) writeFileSync(report, String(message.pgid))
      callback(error)
    })
  }
}
`)
const pauseWatchdogTimers = `--import=${pathToFileURL(pausedWatchdog).href}`


const delayedPublish = fixture()
const lateResult = delayedPublish.result('collection-clean-stable-head')
const sleepProbe = join(tmp, 'sleep-probe')
const editProbe = join(tmp, 'edit-probe')
const processRows = [
  ['timeout kills a sleep grandchild and a delayed edit under publish', async () => {
    const dueDates = await Promise.all([
      probeDriver(f, stalled, sleepProbe, probeStubs('sleep', sleepProbe), async ({ ready, exited }) => {
        const r = await exited
        assert.deepEqual([r.status, r.stdout], [12, ''])
        assert.match(r.stderr, /git rev-parse timed out/)
        assert.ok(!running(ready.pid) && !running(ready.child), 'the timed-out Git tree cannot still run')
        return ready.due
      }),
      probeDriver(delayedPublish, lateResult, editProbe, { STUB_DELAYED_EDIT: editProbe, HANDOFF_PROBE_MS: String(stubExitMs) }, async ({ ready, exited }) => {
        const r = await exited
        assert.equal(r.status, 12, r.stderr)
        const outcome = JSON.parse(r.stdout)
        assert.equal(outcome.next_action.retry_key, 'drive-handoff.sh:12')
        assert.ok(outcome.detail.includes(join(delayedPublish.dir, '.publish-lock')))
        assert.ok(!running(ready.pid), 'the delayed fake gh edit cannot still run')
        return ready.due
      }),
    ])
    await delay(Math.max(0, Math.max(...dueDates) - Date.now()) + 250)
    assert.ok(!existsSync(`${sleepProbe}.late`))
    assert.equal(delayedPublish.effects().edits, 0, 'no PR-body edit survives the timeout')
  }],
  ['interrupts sent to the driver PID or group reach its command tree', async () => {
    const cases = [['SIGINT', 'pid'], ['SIGINT', 'group'], ['SIGTERM', 'pid'], ['SIGTERM', 'group'], ['SIGHUP', 'pid']]
    for (const [signal, destination] of cases) {
      const file = join(tmp, `interrupt-${signal}-${destination}`)
      const stubs = probeStubs('interrupt', file, { HANDOFF_IGNORE: signal === 'SIGTERM' ? signal : '' })
      await probeDriver(f, stalled, file, stubs, async ({ ready, driver, exited }) => {
        process.kill(destination === 'group' ? -driver.pid : driver.pid, signal)
        const r = await exited
        assert.deepEqual([r.status, r.signal, r.stdout], [null, signal, ''], `${signal} via ${destination}: ${r.stderr}`)
        assert.deepEqual(readFileSync(`${file}.signals`, 'utf8').trim().split('\n').sort(), [`interrupt ${signal}`, `leaf ${signal}`])
        assert.ok(!running(ready.pid) && !running(ready.child), 'the interrupted tree cannot still run')
        assert.ok(!existsSync(`${file}.late`), 'no interrupted writer landed')
      })
    }
  }],
  ['the watchdog kills gated writers after fatal driver signals', async () => {
    const cases = [
      ['kill-pid', 'SIGKILL', false],
      ['kill-group', 'SIGKILL', true],
      ['quit', 'SIGQUIT', false],
      ['term-then-kill', 'SIGKILL', false],
    ]
    for (const [label, signal, group] of cases) {
      const file = join(tmp, `fatal-${label}`)
      const termFirst = label === 'term-then-kill'
      const stubs = probeStubs('interrupt', file, {
        HANDOFF_WAIT_RELEASE: '1', HANDOFF_PROBE_MS: '180000', HANDOFF_IGNORE: 'SIGTERM',
        // The watchdog handles TERM and sees the stubborn child, but only EOF
        // can force-kill it. Mock time only in this watchdog process.
        ...(termFirst && { NODE_OPTIONS: `${f.env.NODE_OPTIONS ?? ''} ${pauseWatchdogTimers}`.trim() }),
      })
      await probeDriver(f, stalled, file, stubs, async ({ ready, driver, exited, exitedAt }) => {
        if (termFirst) {
          process.kill(driver.pid, 'SIGTERM')
          const signals = `${file}.signals`
          await waitFor(() => existsSync(signals) && readFileSync(signals, 'utf8').includes('leaf SIGTERM\n'), 'the writer received and ignored forwarded SIGTERM')
        }
        process.kill(group ? -driver.pid : driver.pid, signal)
        const r = await exited
        assert.deepEqual([r.status, r.signal, r.stdout], [null, signal, ''], `${label}: ${r.stderr}`)
        await waitFor(() => [ready.pid, ready.child, ready.watchdog].every((pid) => !running(pid)),
          `${label}: the command, writer and watchdog must stop within 15 seconds of driver exit`, (await exitedAt) + cleanupLimitMs)
        writeFileSync(`${file}.release`, '')
        assert.ok(!running(ready.child) && !existsSync(`${file}.late`), `${label}: releasing the write gate left zero writes`)
      }, { commandTimeout: 120_000 })
    }
  }],
  ['the driver stops the reported group if its watchdog dies', async () => {
    const file = join(tmp, 'fatal-watchdog')
    const report = `${file}.group`
    const stubs = probeStubs('interrupt', file, {
      HANDOFF_WAIT_RELEASE: '1', HANDOFF_PROBE_MS: '180000', HANDOFF_GROUP_REPORT: report,
      NODE_OPTIONS: `${f.env.NODE_OPTIONS ?? ''} ${pauseWatchdogTimers}`.trim(),
    })
    await probeDriver(f, stalled, file, stubs, async ({ ready, driver, exited }) => {
      await waitFor(() => existsSync(report) && readFileSync(report, 'utf8') === String(ready.pid), 'the watchdog sent the command leader’s PGID')
      const deadline = performance.now() + cleanupLimitMs
      process.kill(ready.watchdog, 'SIGKILL')
      await waitFor(() => (driver.exitCode !== null || driver.signalCode !== null) && !running(ready.pid) && !running(ready.child),
        'the driver, command and writer must stop within 15 seconds of killing the watchdog', deadline)
      const r = await exited
      assert.deepEqual([r.status, r.signal, r.stdout], [2, null, ''], r.stderr)
      assert.match(r.stderr, /command watchdog exited unexpectedly \(SIGKILL\)/)
      writeFileSync(`${file}.release`, '')
      assert.ok(!existsSync(`${file}.late`), 'the writer could not run after release')
    }, { commandTimeout: 120_000 })
  }],
  ['a successful command retires a gated background job in its group', async () => {
    const { superviseCommand } = await import(pathToFileURL(join(integrate, 'drive-handoff.mjs')).href)
    const file = join(tmp, 'retired-background-job')
    const args = [tree, 'retire', file, '180000']
    const options = { cwd: f.repo, env: { ...f.env, HANDOFF_WAIT_RELEASE: '1' }, encoding: 'utf8', timeout: 120_000, maxBuffer: 1024 * 1024 }
    const exited = new Promise((resolve) => superviseCommand(process.execPath, args, options, resolve))
    let ready
    try {
      await waitFor(() => existsSync(file), 'the command armed its writer before exiting')
      ready = read(file)
      assert.deepEqual(await exited, { status: 0, signal: null, stdout: '', stderr: '' })
      await waitFor(() => !running(ready.child), 'retirement stopped the background writer')
      writeFileSync(`${file}.release`, '')
      assert.ok(!existsSync(`${file}.late`), 'the retired writer could not write after release')
    } finally {
      cleanup(ready?.child)
    }
  }],
  ['an interrupted bound command exits by signal without writing an outcome or diagnostic', async () => {
    const cases = [
      // The third common-directory lookup runs in stateRoot after binding and
      // rewraps the command error before it reaches the driver's catch.
      ['state-root', (file) => probeStubs('interrupt', file, {
        ...hangGit('rev-parse --path-format=absolute --git-common-dir', 3), HANDOFF_GIT_COUNT: `${file}.count`,
      })],
      // A direct bound read has captured stderr that the driver discards on EINTR.
      ['pr-view', (file) => ({ STUB_GH_HANG: '1', HANDOFF_PROBE_FILE: file, HANDOFF_PROBE_MS: String(stubExitMs) })],
    ]
    for (const [label, stubs] of cases) {
      const file = join(tmp, `bound-interrupt-${label}`)
      await probeDriver(f, stalled, file, stubs(file), async ({ driver, exited }) => {
        process.kill(driver.pid, 'SIGINT')
        const result = await exited
        assert.deepEqual(result, { status: null, signal: 'SIGINT', stdout: '', stderr: '' }, label)
      })
    }
  }],
  ['an escaped stdout holder cannot extend the command deadline', async () => {
    const file = join(tmp, 'escaped-stdout')
    await probeDriver(f, stalled, file, probeStubs('escape', file), async ({ ready, exited }) => {
      const r = await exited
      assert.equal(r.status, 12, r.stderr)
      assert.match(r.stderr, /git rev-parse timed out/)
      const elapsed = Date.now() - (ready.due - stubExitMs)
      const grace = 1000, runnerTolerance = 5000
      assert.ok(elapsed <= hangTimeoutMs + grace + runnerTolerance, `return took ${elapsed} ms`)
      assert.ok(running(ready.child), 'the escaped sleep is still holding stdout when the driver returns')
    })
  }],
  ['untimed results match spawnSync for stdio, status, signals, env and cwd', async () => {
    const { superviseCommand } = await import(pathToFileURL(join(integrate, 'drive-handoff.mjs')).href)
    const program = `const fs = require('node:fs');
      fs.writeSync(1, fs.readFileSync(0).toString('hex') + '\\n' + process.cwd() + '\\n' + process.env.PARITY);
      fs.writeSync(2, 'fixture stderr\\n');
      if (process.argv[1] === 'signal') process.kill(process.pid, 'SIGTERM');
      else process.exitCode = 23;`
    for (const [label, input] of [['status', Buffer.from([0, 65, 255])], ['signal', undefined]]) {
      const args = ['-e', program, label]
      const options = { cwd: f.repo, env: { PATH: baseEnv.PATH, PARITY: 'custom value' }, encoding: 'utf8', input, timeout: hangTimeoutMs, maxBuffer: 1024 * 1024 }
      const plain = spawnSync(process.execPath, args, options)
      assert.ifError(plain.error)
      const expected = { status: plain.status, signal: plain.signal, stdout: plain.stdout, stderr: plain.stderr }
      const supervised = await new Promise((resolve) => superviseCommand(process.execPath, args, options, resolve))
      assert.deepEqual(supervised, expected, label)
    }
  }],
  ['EPERM from a group probe or retirement kill preserves spawnSync results', async () => {
    const { superviseCommand } = await import(pathToFileURL(join(integrate, 'drive-handoff.mjs')).href)
    const args = ['-e', "process.stdout.write('stdout'); process.stderr.write('stderr')"]
    const options = { cwd: f.repo, encoding: 'utf8', timeout: hangTimeoutMs, maxBuffer: 1024 * 1024 }
    const plain = spawnSync(process.execPath, args, options)
    assert.ifError(plain.error)
    assert.equal(plain.status, 0)
    const kill = process.kill
    for (const denied of [0, 'SIGKILL']) {
      const signals = []
      process.kill = (pid, signal) => {
        if (pid >= 0) return kill(pid, signal)
        signals.push(signal)
        if (signal === denied) throw Object.assign(new Error('group signal denied'), { code: 'EPERM' })
        // Model a descendant still alive at the exit-time probe before
        // Darwin denies the retirement kill as the group becomes zombies.
        return true
      }
      try {
        const supervised = await new Promise((resolve) => superviseCommand(process.execPath, args, options, resolve))
        assert.deepEqual(signals, denied === 0 ? [0] : [0, 'SIGKILL'])
        assert.deepEqual(supervised, { status: plain.status, signal: plain.signal, stdout: plain.stdout, stderr: plain.stderr })
      } finally {
        process.kill = kill
      }
    }
  }],
]
// Let direct superviseCommand probes retire their detached children, too.
let interrupted
const stop = signal => { interrupted = signal }
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, stop)
for (const [label, verify] of processRows) {
  await verify()
  if (interrupted) throw Error(interrupted)
  console.log(`PASS: ${label}`)
}
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.off(signal, stop)

const entryCalls = f.calls().length
const pending = (predicate, change) => (r) => {
  change(r)
  Object.assign(r.payload.collection, { complete: false, incomplete: [predicate], next_action: { kind: 'wait', event: predicate, responsible: 'orchestrator', overdue_after_seconds: 900 } })
  return r
}
for (const [label, make, code, outcome, check = () => {}] of [
  ['incomplete, ci-pending', () => f.result('collection-read-failed', { snapshot: { activity: f.activity() }, patch: pending('ci-pending', (r) => { r.payload.checks[0].bucket = 'pending' }) }), 11, 'waiting'],
  ['incomplete, review-pending', () => f.result('collection-read-failed', { cycles: true, snapshot: { activity: f.activity() }, patch: pending('review-pending', (r) => { r.payload.codex_cycle.exit_code = 11 }) }), 11, 'waiting'],
  ['incomplete, read-failed', () => f.result('collection-read-failed', { cycles: true }), 11, 'waiting'],
  ['incomplete, activity-moved', () => f.result('collection-activity-moved', { cycles: true }), 12, 'retryable'],
  ['incomplete, head-moved', () => f.result('collection-head-moved', { cycles: true }), 13, 'terminal-blocker',
    (r) => assert.equal(r.outcome.next_action.reason, 'Collection stopped: head-moved')],
  // The receipt cannot admit these, so no judgment is requested for them: a
  // supplied adjudication could never be recorded. They answer what they owe.
  ['findings beside ci-pending', () => f.result('collection-late-finding', { patch: (r) => {
    r.payload.checks[0].bucket = 'pending'
    r.payload.collection.incomplete = ['ci-pending', 'replies-owed']
    return r
  } }), 11, 'waiting', (r, file) => {
    assert.deepEqual(r.outcome.next_action, { kind: 'wait', event: 'ci-pending, replies-owed', responsible: 'orchestrator', overdue_after_seconds: 900 })
    assert.equal(refs(r, 'review').length, 1, 'the outcome still carries the finding')
    const ids = read(file).payload.findings.map((finding) => finding.id)
    const again = expect(f.drive(file, ['--adjudication', f.adjudication(1, ids)]), 11, 'waiting', 'a supplied adjudication for a result that cannot be receipted')
    assert.deepEqual(again.outcome.next_action, r.outcome.next_action, 'the re-run asks for no judgment either')
  }],
  ['findings beside review-pending', () => f.result('collection-late-finding', { cycles: true, patch: (r) => {
    r.payload.codex_cycle.exit_code = 11
    delete r.payload.codex_cycle.accepted
    r.payload.collection.incomplete = ['review-pending', 'replies-owed']
    return r
  } }), 11, 'waiting', (r) => assert.deepEqual(r.outcome.next_action, { kind: 'wait', event: 'review-pending, replies-owed', responsible: 'orchestrator', overdue_after_seconds: 900 })],
  ['the result is blocked', () => f.result('collection-blocked-findings', { cycles: true }), 13, 'terminal-blocker'],
  ['the result records no collection', () => f.result('collection-clean-stable-head', { patch: (r) => { delete r.payload.collection; return r } }), 13, 'terminal-blocker'],
  ['the result is not schema-valid', () => f.result('collection-clean-stable-head', { patch: (r) => { r.payload.collection.complete = false; return r } }), 2, 'terminal-blocker'],
  ['a carried cycle beside a later integrator pass', () => f.result('collection-carried-catch-up', { cycles: true, round: 3, patch: (r) => {
    Object.assign(r.payload, { verdict: 'pending' })
    Object.assign(r.payload.collection, { complete: false, incomplete: ['activity-moved'], next_action: { kind: 'retry', retry_key: 'integrator-collection', attempt: 1, max_attempts: 2 } })
    return r
  } }), 12, 'retryable',
    (r) => { assert.deepEqual(refs(r, 'record'), ['integrator-pass 3']); assert.deepEqual(refs(r, 'review'), ['codex-cloud cycle 1 (carried)']) }],
]) {
  const before = readFileSync(join(f.dir, 'run.json'), 'utf8')
  const file = make()
  const r = expect(f.drive(file), code, outcome, label)
  check(r, file)
  // The result's own next action is the answer, unchanged. The one exception
  // is a judgment request the driver cannot receipt, checked by its own row.
  const own = read(file).payload.collection?.next_action
  if (own && code !== 2 && own.kind !== 'request-judgment') assert.deepEqual(r.outcome.next_action, own, `${label}: the result's own next_action is passed through`)
  assert.notEqual(r.outcome.outcome, 'judgment-needed', `${label}: no judgment is requested for a result that is not retained`)
  assert.equal(readFileSync(join(f.dir, 'run.json'), 'utf8'), before, `${label}: run.json changed`)
  assert.deepEqual(f.effects(), NONE, `${label}: an effect was written`)
}
// Criterion 5: no evidence is collected again. The only reads so far are the
// fixtures' own fingerprint reads; no check, review or thread endpoint beyond them.
assert.ok(f.calls().slice(entryCalls).every((line) => !/check-runs|statuses|actions\/runs/.test(line)), 'a pre-receipt stop reads no CI evidence')
console.log('PASS: a pending, retry, stop, blocked, collection-less or invalid result stops before any write with its own next action; findings beside a pending predicate wait and are never asked for a judgment')

const clean = f.result('collection-clean-stable-head')
const waiting = f.result('collection-read-failed', { cycles: true })
for (const [label, setup, teardown, code, file = clean] of [
  ['a pending result on a moved PR head', () => f.edit((d) => { d.pr.headRefOid = f.base }), () => f.edit((d) => { d.pr.headRefOid = f.head }), 14, waiting],
  ['a pending result on a moved branch head', () => { writeFileSync(join(f.repo, 'later.txt'), 'later\n'); git(f.repo, 'add', '.'); git(f.repo, 'commit', '-qm', 'fix: later') }, () => git(f.repo, 'reset', '-q', '--hard', f.head), 14, waiting],
  ['the PR head moved', () => f.edit((d) => { d.pr.headRefOid = f.base }), () => f.edit((d) => { d.pr.headRefOid = f.head }), 14],
  ['the branch head moved', () => { writeFileSync(join(f.repo, 'later.txt'), 'later\n'); git(f.repo, 'add', '.'); git(f.repo, 'commit', '-qm', 'fix: later') }, () => git(f.repo, 'reset', '-q', '--hard', f.head), 14],
  ['the PR is no longer a draft', () => f.edit((d) => { d.pr.isDraft = false }), () => f.edit((d) => { d.pr.isDraft = true }), 2],
  ['the PR head read fails', () => f.edit((d) => { d.saved = d.pr; d.pr = 'not a PR' }), () => f.edit((d) => { d.pr = d.saved; delete d.saved }), 2],
]) {
  setup()
  const r = f.drive(file)
  teardown()
  assert.equal(r.status, code, `${label}: ${r.stdout}${r.stderr}`)
  if (r.outcome) assert.equal(r.outcome.outcome, 'terminal-blocker', `${label}: outcome`)
  assert.deepEqual(f.effects(), NONE, `${label}: an effect was written`)
}
expect(f.drive(clean, [], { RUN_RECORD_OWNER_TOKEN: 'not-the-owner-token' }), 2, 'terminal-blocker', 'invalid owner token')
assert.deepEqual(f.effects(), NONE)
console.log('PASS: a stale head (under a pending result too), a non-draft PR, a failed read or an unproven owner stops before the receipt')

// 2. A clean result: receipt, no adjudication, no evidence, body published.
const done = expect(f.drive(clean), 0, 'progress', 'clean handoff')
assert.equal(done.outcome.next_action.stage, 'integration')
assert.deepEqual(f.effects(), { receipts: 1, adjudications: 0, comments: 0, markers: 0, edits: 1 })
assert.deepEqual(refs(done, 'receipt'), ['integration-r1-integrator'])
assert.deepEqual([refs(done, 'record'), refs(done, 'review')], [['integrator-pass 1'], []], 'a pass with no review cycle reports none')
assert.match(f.github().pr.body, /<!-- dev-flow:begin:deferred-findings -->/)
assert.match(done.outcome.detail, /re-triggers the guard checks/)
const rerun = expect(f.drive(clean), 0, 'progress', 'rerun after a completed handoff')
assert.deepEqual(f.effects(), { receipts: 1, adjudications: 0, comments: 0, markers: 0, edits: 1 }, 'a rerun repeats no write')
assert.doesNotMatch(rerun.outcome.detail, /re-triggers/)
console.log('PASS: a clean result is receipted and rendered once, with no adjudication written; a rerun repeats nothing')

// A clean, complete result can carry findings whose dispositions were already
// applied. They still owe an adjudication: judgment, then the handoff.
const c = fixture()
const applied = c.result('collection-clean-stable-head', { patch: (r) => {
  r.payload.findings = [{ id: 'integration-r1-human-1', body: 'declined in an earlier pass', source_id: '1' }]
  r.payload.applied_dispositions = [{ finding_id: 'integration-r1-human-1', disposition: 'decline' }]
  return r
} })
const owedJudgment = expect(c.drive(applied), 10, 'judgment-needed', 'a clean result with findings and no adjudication')
assert.equal(owedJudgment.outcome.next_action.kind, 'request-judgment')
assert.deepEqual(refs(owedJudgment, 'review'), ['integration-r1-human-1'])
assert.deepEqual(c.effects(), { ...NONE, receipts: 1 })
expect(c.drive(applied, ['--adjudication', c.adjudication(1, ['integration-r1-human-1'])]), 0, 'progress', 'a clean result with findings, adjudicated')
assert.deepEqual(c.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 })
console.log('PASS: a clean result whose findings carry applied dispositions asks for judgment, then completes')

// The readiness gate over that record: one clean, un-adjudicated integration
// round with no evidence marker passes, so the driver owes neither.
const gate = spawnSync('bash', [join(integrate, 'readiness-gate.sh'), 'check', '--repo', 'example/repo', '--pr', String(f.PR), '--head', f.head, '--record', f.dir,
  '--integration-cap', '0', '--remediation-cap', '5', '--integrator-result', join(f.dir, 'passes/integration-r1-integrator.json')], { cwd: f.repo, env: f.env, encoding: 'utf8' })
assert.equal(gate.status, 0, `readiness gate over a clean un-adjudicated round: ${gate.stdout}${gate.stderr}`)
assert.equal(JSON.parse(gate.stdout.trim().split('\n').at(-1)).status, 'pass')
console.log('PASS: the readiness gate passes a clean integration round that has no adjudication and no evidence marker')

// harmon-devkit#1474: the gate requires the run's rendered policy disclosure.
// The driver publishes it from a body that had none, the gate accepts exactly
// those bytes, and on a draft the remedy its hold names does clear it.
{
  const w = fixture()
  assert.doesNotMatch(w.github().pr.body, /dev-flow:begin:policy-disclosure/)
  expect(w.drive(w.result('collection-clean-stable-head')), 0, 'progress', 'a handoff from a body without the policy disclosure')
  assert.match(w.github().pr.body, /<!-- dev-flow:begin:policy-disclosure -->[\s\S]*?<!-- dev-flow:end:policy-disclosure -->/)
  const check = () => {
    const r = spawnSync('bash', [join(integrate, 'readiness-gate.sh'), 'check', '--repo', 'example/repo', '--pr', String(w.PR), '--head', w.head, '--record', w.dir,
      '--integration-cap', '0', '--remediation-cap', '5', '--integrator-result', join(w.dir, 'passes/integration-r1-integrator.json')], { cwd: w.repo, env: w.env, encoding: 'utf8' })
    return { rc: r.status, ...JSON.parse(r.stdout.trim().split('\n').at(-1)) }
  }
  const passes = (label) => { const c = check(); assert.deepEqual([c.rc, c.condition], [0, 'ready'], `${label}: ${c.detail}`) }
  const held = (label) => { const c = check(); assert.deepEqual([c.rc, c.condition], [2, 'policy-disclosure-unproven'], `${label}: ${c.detail}`); return c.detail }
  // Run the publish command the message names, exactly as written.
  const publishAsNamed = (detail) => w.sh('bash', detail.split('run ').at(-1).split(' '))
  passes('the published section')

  w.edit((d) => { d.pr.body = d.pr.body.replace(/<!-- dev-flow:begin:policy-disclosure -->[\s\S]*?<!-- dev-flow:end:policy-disclosure -->/, '## Policy disclosure\n\nby hand') })
  publishAsNamed(held('a hand-written section'))
  passes('after the named publish')

  const sectionPattern = /<!-- dev-flow:begin:policy-disclosure -->[\s\S]*?<!-- dev-flow:end:policy-disclosure -->/g
  w.edit((d) => { d.pr.body += `\n${d.pr.body.match(sectionPattern)[0]}\n` })
  const repeated = held('a repeated section')
  assert.match(repeated, /remove every such marker and the text of each old section; then run /)
  w.edit((d) => { d.pr.body = d.pr.body.replace(sectionPattern, '') })
  publishAsNamed(repeated)
  passes('after the old sections were removed and the named publish run')
  assert.equal(w.github().pr.body.match(/^rigor: /gm).length, 1, 'one rigor line is left')

  // A begin marker without its end: nothing stands "between" markers, and the
  // old section's text still has to go.
  const oldText = w.github().pr.body.match(/<!-- dev-flow:begin:policy-disclosure -->\n([\s\S]*?)\n<!-- dev-flow:end:policy-disclosure -->/)[1]
  w.edit((d) => { d.pr.body = d.pr.body.replace('\n<!-- dev-flow:end:policy-disclosure -->', '') })
  const lone = held('a begin marker without its end')
  assert.match(lone, /remove every such marker and the text of each old section; then run /)
  w.edit((d) => { d.pr.body = d.pr.body.replace(`<!-- dev-flow:begin:policy-disclosure -->\n${oldText}`, '') })
  publishAsNamed(lone)
  passes('after the lone marker and its old section were removed')
  assert.equal(w.github().pr.body.match(/^rigor: /gm).length, 1, 'one rigor line is left after a lone marker')
  console.log('PASS: the driver publishes the policy disclosure the gate requires, and the remedies the hold names clear it')
}

// The writer admits a later pass only once the earlier round has its
// adjudication document, so a second pass over an un-adjudicated clean round
// is refused; the owner's (empty) adjudication is recorded and evidenced.
const later = f.result('collection-clean-stable-head', { round: 2 })
const refused = expect(f.drive(later), 2, 'terminal-blocker', 'a later pass before the earlier round is adjudicated')
assert.match(refused.outcome.next_action.reason, /the next unadjudicated integration round is 1/, 'the stop names the writer\'s own refusal')
expect(f.drive(clean, ['--adjudication', f.adjudication(1, [])]), 0, 'progress', 'an owner-supplied empty adjudication')
assert.deepEqual(f.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 }, 'the supplied adjudication is recorded and evidenced once')
// Review activity that moved after the snapshot: the later result is not
// retained, nothing is published, and the outcome is never progress.
f.edit((d) => { d.comments[f.PR] = [{ id: 900, user: { id: 9, login: 'reviewer' }, body: 'late review', created_at: d.now, updated_at: d.now }] })
const moved = expect(f.drive(later), 14, 'terminal-blocker', 'review activity moved since the snapshot')
assert.match(moved.outcome.next_action.reason, /review activity is [0-9a-f]{64}, not the result's final snapshot/)
assert.deepEqual(f.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 }, 'a stale result is not retained and nothing is published')
assert.deepEqual([refs(moved, 'record'), refs(moved, 'receipt')], [['integrator-pass 2'], []])
// A result collected after that activity is current again: it is the handoff.
expect(f.drive(f.result('collection-clean-stable-head', { round: 2 })), 0, 'progress', 'a result collected after the late review')
assert.deepEqual(f.effects(), { receipts: 2, adjudications: 1, comments: 1, markers: 1, edits: 1 })
// The same observation submitted again (another wakeup) is a duplicate: nothing retained.
const replay = f.result('collection-clean-stable-head', { round: 2, patch: (r) => { r.payload.collection.trigger = 'pending-result'; return r } })
expect(f.drive(replay), 13, 'terminal-blocker', 'duplicate wakeup')
assert.equal(f.effects().receipts, 2, 'a duplicate wakeup adds no pass')
console.log('PASS: a duplicate wakeup hands off nothing; a later pass waits for the earlier adjudication; changed review activity is a blocker, never progress')
}

if (part === 'g') {
// 3. Findings, with an interruption before and after each write. Every row
// stops; the next row is the restart and must adopt what already landed.
const g = fixture()
const findings = g.result('collection-late-finding', { patch: (r) => {
  r.payload.unanswered_thread_roots = []
  Object.assign(r.payload.collection, { complete: true, incomplete: [] })
  return r
} })
const ids = read(findings).payload.findings.map((finding) => finding.id)
const adjudicated = ['--adjudication', g.adjudication(1, ids)]
let seen = { ...NONE }
for (const [label, extra, stubs, code, outcome, grows] of [
  ['interrupted before the receipt', [], { STUB_WRITER_FAIL: 'before:receipt' }, 2, 'terminal-blocker', {}],
  ['interrupted after the receipt', [], { STUB_WRITER_FAIL: 'after:receipt' }, 2, 'terminal-blocker', { receipts: 1 }],
  ['restart adopts the receipt and asks for judgment', [], {}, 10, 'judgment-needed', {}],
  ['interrupted before the adjudication', adjudicated, { STUB_WRITER_FAIL: 'before:adjudicate' }, 2, 'terminal-blocker', {}],
  ['interrupted after the adjudication', adjudicated, { STUB_WRITER_FAIL: 'after:adjudicate' }, 2, 'terminal-blocker', { adjudications: 1 }],
  ['interrupted before the evidence comment', adjudicated, { STUB_GH_FAIL: 'before:comment' }, 2, 'terminal-blocker', {}],
  ['interrupted after the evidence comment', adjudicated, { STUB_GH_FAIL: 'after:comment' }, 2, 'terminal-blocker', { comments: 1 }],
  ['interrupted before the body edit', adjudicated, { STUB_GH_FAIL: 'before:edit' }, 2, 'terminal-blocker', { markers: 1 }],
  ['interrupted after the body edit', adjudicated, { STUB_GH_FAIL: 'after:edit' }, 2, 'terminal-blocker', { edits: 1 }],
  ['restart adopts its own body edit and completes', adjudicated, {}, 0, 'progress', {}],
  ['rerun without the adjudication file', [], {}, 0, 'progress', {}],
]) {
  const r = expect(g.drive(findings, extra, stubs), code, outcome, label)
  seen = { ...seen, ...Object.fromEntries(Object.entries(grows).map(([key, by]) => [key, seen[key] + by])) }
  assert.deepEqual(g.effects(), seen, `${label}: effects`)
  if (code === 10) {
    assert.deepEqual(refs(r, 'review'), ids, 'the judgment stop carries the finding set')
    assert.deepEqual(refs(r, 'receipt'), ['integration-r1-integrator'])
    assert.equal(r.outcome.next_action.kind, 'request-judgment')
  }
}
assert.equal(g.github().comments[g.n].length, 1, 'one evidence comment')
assert.ok(g.github().comments[g.n][0].body.startsWith(`<!-- dev-flow-v2-evidence: {"run_id":"${g.runId}","stage":"integration","round":1,`))
assert.ok(g.github().comments[g.n][0].body.includes(ids[0]), 'the evidence projection carries the finding')
assert.equal(g.github().pr.body.split('<!-- dev-flow:begin:deferred-findings -->').length, 2, 'one managed section')
expect(g.drive(findings, ['--adjudication', g.adjudication(1, [])]), 2, 'terminal-blocker', 'a different adjudication for an adjudicated round')
console.log('PASS: an interruption before or after the receipt, the adjudication, the evidence comment and the body edit is adopted on restart, reaching progress with one evidence comment and one body edit')

// The other half of adoption: an effect this command recorded that the live
// state no longer shows is a stop, never silently redone.
const settledRecord = readFileSync(join(g.dir, 'run.json'), 'utf8')
const settledPass = join(g.dir, 'passes/integration-r1-integrator.json')
const settledAdjudication = join(g.dir, 'adjudications/integration-r1.json')
for (const [what, remove, restore] of [
  ['a receipt', () => renameSync(settledPass, `${settledPass}.gone`), () => renameSync(`${settledPass}.gone`, settledPass)],
  ['an adjudication', () => renameSync(settledAdjudication, `${settledAdjudication}.gone`), () => renameSync(`${settledAdjudication}.gone`, settledAdjudication)],
  ['an evidence comment', () => put(join(g.dir, 'run.json'), { ...JSON.parse(settledRecord), evidence_comments: [] }), () => writeFileSync(join(g.dir, 'run.json'), settledRecord)],
]) {
  remove()
  const gone = expect(g.drive(findings), 2, 'terminal-blocker', `${what} this command recorded is gone`)
  restore()
  assert.match(gone.outcome.next_action.reason, new RegExp(`recorded ${what} for this result, but the run record no longer shows it`))
  assert.deepEqual(g.effects(), seen, `${what} gone: nothing is redone`)
}
expect(g.drive(findings), 0, 'progress', 'the record restored')
console.log('PASS: a recorded receipt, adjudication or evidence comment that the live state no longer shows stops the handoff and redoes nothing')
}

if (part === 'restart') {
// The published body is recorded the moment render publish reports it, before
// any further read. A failed read right after the publish, or the driver dying
// there, leaves an effect the restart adopts: progress, with one evidence
// comment and one body edit in total.
for (const how of ['fail', 'kill']) {
  const t = fixture()
  const cut = t.result('collection-late-finding', { patch: (r) => {
    r.payload.unanswered_thread_roots = []
    Object.assign(r.payload.collection, { complete: true, incomplete: [] })
    return r
  } })
  const judged = ['--adjudication', t.adjudication(1, read(cut).payload.findings.map((finding) => finding.id))]
  const once = { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 }
  expect(t.drive(cut), 10, 'judgment-needed', `${how}: judgment before the handoff`)
  const interrupted = how === 'kill' ? await killAtPublishedRead(t, cut, judged) : t.drive(cut, judged, { STUB_GH_FAIL: 'after-publish:fail' })
  if (how === 'kill') assert.deepEqual([interrupted.status, interrupted.signal, interrupted.stdout], [null, 'SIGKILL', ''], 'the driver died at the first read after the publish')
  else expect(interrupted, 2, 'terminal-blocker', 'the first read after the publish failed')
  assert.deepEqual(t.effects(), once, `${how}: the publish had completed`)
  assert.match(read(join(t.dir, 'drive-handoff.json')).body, /^[0-9a-f]{64}$/, `${how}: the published body was recorded before that read`)
  expect(t.drive(cut, judged), 0, 'progress', `${how}: the restart adopts the published body`)
  assert.deepEqual(t.effects(), once, `${how}: one evidence comment and one body edit in total`)
}
console.log('PASS: a failed read or a death right after a successful publish is adopted on restart, with one evidence comment and one body edit')

// Hold the publish command after the real renderer has finished, so SIGKILL
// prevents the driver from recording success while preserving the completion.
const renderBin = join(tmp, 'render-bin')
mkdirSync(renderBin)
writeFileSync(join(renderBin, 'bash'), `#!/bin/sh
if [ "$1" = "$HANDOFF_RENDER_ASSET" ] && [ "$2" = publish ]; then
  "$HANDOFF_REAL_BASH" "$@" || exit "$?"
  exec node "$HANDOFF_TREE" completed "$HANDOFF_RENDER_COMPLETE" "$HANDOFF_PROBE_MS"
fi
exec "$HANDOFF_REAL_BASH" "$@"
`, { mode: 0o755 })
{
  const t = fixture()
  const cut = t.result('collection-late-finding', { patch: (r) => {
    r.payload.unanswered_thread_roots = []
    Object.assign(r.payload.collection, { complete: true, incomplete: [] })
    return r
  } })
  const judged = ['--adjudication', t.adjudication(1, read(cut).payload.findings.map((finding) => finding.id))]
  const probe = join(tmp, 'kill-before-driver-records-publish')
  const release = `${probe}.release`
  const rendered = `${probe}.rendered`
  const lock = join(t.dir, '.publish-lock')
  const reservation = join(t.dir, '.publish-state.json')
  const completion = join(t.dir, '.publish-completion.json')
  const driverState = join(t.dir, 'drive-handoff.json')
  const once = { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 }
  let pending
  await probeDriver(t, cut, probe, {
    PATH: `${renderBin}:${t.env.PATH}`, HANDOFF_PROBE_FILE: probe, HANDOFF_PROBE_MS: '60000', HANDOFF_TREE: tree,
    STUB_EDIT_RELEASE: release, HANDOFF_REAL_BASH: realBash, HANDOFF_RENDER_ASSET: join(support, 'render-dev-flow.sh'), HANDOFF_RENDER_COMPLETE: rendered,
  }, async ({ driver, exited }) => {
    let held
    try {
      assert.equal(t.effects().edits, 0, 'the edit is in flight and has not landed')
      pending = read(reservation)
      assert.equal(pending.reservation_id, read(driverState).publish_id)
      writeFileSync(release, '')
      await waitFor(() => existsSync(rendered), 'the real renderer exited successfully')
      held = read(rendered).pid
      assert.ok(existsSync(completion) && !existsSync(lock) && !existsSync(reservation), 'the renderer published its completion and retired its pending state')
      assert.equal(read(driverState).body, undefined, 'the driver is still waiting for the command to return')
      process.kill(driver.pid, 'SIGKILL')
      const interrupted = await exited
      assert.deepEqual([interrupted.status, interrupted.signal, interrupted.stdout], [null, 'SIGKILL', ''])
      await waitFor(() => !running(held), 'the watchdog stopped the held publish command')
    } finally {
      cleanup(held)
    }
  }, { extra: judged, commandTimeout: 60_000 })
  const interruptedState = read(driverState)
  assert.equal(interruptedState.body, undefined, 'the driver never recorded renderer success')
  assert.deepEqual(t.effects(), once)
  const proof = read(completion)
  for (const [label, replacement] of [
    ['no completion', null],
    ['another run', { run_id: 'run-999-other' }],
    ['another reservation', { reservation_id: 'f'.repeat(32) }],
    ['another head', { head: t.base }],
    ['another body digest', { body_fingerprint: '0'.repeat(64) }],
  ]) {
    if (replacement) put(completion, { ...proof, ...replacement })
    else rmSync(completion)
    expect(t.drive(cut, judged), 14, 'terminal-blocker', `kill-during-render restart with ${label}`)
    assert.deepEqual(t.effects(), once, `${label}: no further write`)
  }
  // With no completion, each reservation describes the exact live body but
  // lacks the interrupted driver's run or reservation identity.
  rmSync(completion)
  for (const [label, replacement] of [
    ['a pending reservation from another run', { run_id: 'run-999-other' }],
    ['a pending reservation with another id', { reservation_id: 'f'.repeat(32) }],
    ['a pending reservation without an id', { reservation_id: undefined }],
  ]) {
    put(reservation, { ...pending, ...replacement })
    expect(t.drive(cut, judged), 14, 'terminal-blocker', `kill-during-render restart with ${label}`)
    assert.deepEqual(t.effects(), once, `${label}: no further write`)
  }
  rmSync(reservation)

  put(completion, proof)
  for (const [label, hasReservation] of [
    ['matching completion alone', false],
    ['matching completion and pending reservation', true],
  ]) {
    put(driverState, interruptedState)
    if (hasReservation) put(reservation, pending)
    expect(t.drive(cut, judged), 0, 'progress', `kill-during-render restart with ${label}`)
    assert.ok(!existsSync(reservation), `${label}: the reservation is retired after progress`)
    assert.equal(read(driverState).publish_id, undefined, `${label}: the driver retires its publish id after success`)
    assert.deepEqual(t.effects(), once, `${label}: one edit and one evidence comment`)
  }

  // The finished driver has no pending ID. A standalone same-run publish
  // can leave an ID-less reservation, but its digest is not the driver's.
  t.edit((d) => { d.pr.body = d.pr.body.replace('<!-- dev-flow:end:deferred-findings -->', `${handAdded}\n<!-- dev-flow:end:deferred-findings -->`) })
  const foreignBody = t.github().pr.body
  assert.ok(foreignBody.includes(handAdded))
  put(reservation, { ...pending, reservation_id: undefined, intended_fingerprint: createHash('sha256').update(foreignBody, 'utf8').digest('hex') })
  expect(t.drive(cut, judged), 14, 'terminal-blocker', 'completed driver refuses a same-run reservation without an id')
  assert.equal(t.github().pr.body, foreignBody, 'the hand-added line is preserved')
  assert.deepEqual(t.effects(), once, 'the foreign reservation cannot cause a second edit')
}
console.log('PASS: kill-during-render restart adopts only the matching completion, with one evidence comment and one edit')

// An old pin could have landed the edit and left a reservation before the
// driver and renderer recorded their run and reservation identities.
{
  const t = fixture()
  const cut = t.result('collection-clean-stable-head')
  const reservation = join(t.dir, '.publish-state.json')
  const lock = join(t.dir, '.publish-lock')
  const driverState = join(t.dir, 'drive-handoff.json')
  const once = { ...NONE, receipts: 1, edits: 1 }
  expect(t.drive(cut, [], { STUB_GH_FAIL: 'after:edit' }), 2, 'terminal-blocker', 'the old publish stopped after landing its edit')
  put(reservation, { ...read(reservation), run_id: undefined, reservation_id: undefined })
  put(driverState, { ...read(driverState), publish_id: undefined })
  const legacy = read(reservation)
  let publishId
  writeFileSync(lock, 'other renderer')
  try {
    const blocked = expect(t.drive(cut), 2, 'terminal-blocker', 'the first upgraded publish encounters a held lock')
    assert.match(blocked.outcome.next_action.reason, /concurrent-publish/)
    publishId = read(driverState).publish_id
    assert.match(publishId, /^[0-9a-f]{32}$/)
    assert.deepEqual(read(reservation), legacy, 'the blocked renderer leaves the old reservation')
    assert.deepEqual(t.effects(), once, 'the blocked retry does not edit the PR')
  } finally {
    rmSync(lock)
  }
  expect(t.drive(cut), 0, 'progress', 'legacy reservation survives a failed renderer call and a recorded driver id')
  assert.ok(!existsSync(reservation), 'the successful retry retires the old reservation')
  const completion = read(join(t.dir, '.publish-completion.json'))
  assert.deepEqual(completion, { ...legacy, run_id: t.runId, reservation_id: publishId, body_fingerprint: legacy.intended_fingerprint },
    'legacy completion binds to the saved driver id')
  assert.deepEqual(t.effects(), once, 'one edit across the interruption and both retries')
}
console.log('PASS: a legacy reservation survives a failed upgraded renderer call and is retired on retry with one edit')

// The same interruption after a publish that merged over someone else's edit
// outside the managed sections: the recorded body digest matches the live
// body, but the text outside the sections is not what was read before the
// edit, so the restart is the stale stop and the foreign text is kept.
for (const how of ['fail', 'kill']) {
  const u = fixture()
  const merged = u.result('collection-clean-stable-head')
  const stubs = { STUB_GH_INTERLEAVE: 'body' }
  const interrupted = how === 'kill' ? await killAtPublishedRead(u, merged, [], stubs) : u.drive(merged, [], { ...stubs, STUB_GH_FAIL: 'after-publish:fail' })
  if (how === 'kill') assert.deepEqual([interrupted.status, interrupted.signal], [null, 'SIGKILL'])
  else expect(interrupted, 2, 'terminal-blocker', 'the read after a publish that merged over a foreign edit failed')
  const body = u.github().pr.body
  assert.match(body, /^Someone else wrote this\./, 'the foreign text is in the live body')
  assert.equal(createHash('sha256').update(body, 'utf8').digest('hex'), read(join(u.dir, 'drive-handoff.json')).body, `${how}: the recorded digest is the live body's`)
  const kept = expect(u.drive(merged), 14, 'terminal-blocker', `${how}: restart over a body merged with a foreign edit`)
  assert.match(kept.outcome.next_action.reason, /review activity is [0-9a-f]{64}, not the result's final snapshot/)
  assert.equal(u.github().pr.body, body, `${how}: the foreign text is kept`)
  assert.equal(u.effects().edits, 1, `${how}: no second edit`)
}
console.log('PASS: a restart never adopts a body the publish merged over a foreign edit outside the managed sections')
}

if (part === 'evidence') {
// A credential-shaped string quoted in a finding and in its adjudication is
// redacted in the evidence comment, the JSON as well as the table, so the
// publication scanner does not refuse the round.
const v = fixture()
const quoted = v.result('collection-late-finding', { patch: (r) => {
  r.payload.unanswered_thread_roots = []
  r.payload.findings[0].body = `the log prints ${SECRET} in clear`
  Object.assign(r.payload.collection, { complete: true, incomplete: [] })
  return r
} })
const quotedIds = read(quoted).payload.findings.map((finding) => finding.id)
const quotedAdjudication = v.adjudication(1, quotedIds)
put(quotedAdjudication, { ...read(quotedAdjudication), adjudications: read(quotedAdjudication).adjudications.map((entry) => ({ ...entry, evidence: `change.txt:1 echoes ${SECRET}` })) })
expect(v.drive(quoted), 10, 'judgment-needed', 'a finding that quotes a credential-shaped string')
expect(v.drive(quoted, ['--adjudication', quotedAdjudication]), 0, 'progress', 'evidence with a credential-shaped string')
const posted = v.github().comments[v.n][0].body
assert.ok(!posted.includes(SECRET), 'the posted evidence does not contain the string')
assert.ok(posted.split('```json')[1].includes('[REDACTED:fixture-token]'), 'the evidence JSON carries the placeholder')
assert.ok(JSON.parse(posted.split('```json\n')[1].split('\n```')[0]).passes[0].payload.findings.length === 1, 'the redacted JSON still parses and keeps the finding')
console.log('PASS: a credential-shaped string in a finding is redacted in the evidence comment before it is posted')

// The restart adopts an interrupted body edit only when the live body is
// exactly the body that publish intended and nothing else moved. A comment
// that landed in between, or a line someone added inside the managed markers,
// is the stale stop: the body is not adopted, not rendered over, not edited
// again.
for (const [label, land] of [
  ['someone else\'s comment', (d, s) => { d.comments[s.PR] = [{ id: 901, user: { id: 9, login: 'reviewer' }, body: 'landed before the restart', created_at: d.now, updated_at: d.now }] }],
  ['a line hand-added inside the managed markers', (d) => { d.pr.body = d.pr.body.replace('<!-- dev-flow:end:deferred-findings -->', `${handAdded}\n<!-- dev-flow:end:deferred-findings -->`) }],
]) {
  const h = fixture()
  const first = h.result('collection-clean-stable-head')
  expect(h.drive(first, [], { STUB_GH_FAIL: 'after:edit' }), 2, 'terminal-blocker', 'interrupted after the body edit')
  h.edit((d) => land(d, h))
  const body = h.github().pr.body
  const notOwn = expect(h.drive(first), 14, 'terminal-blocker', `restart after an interrupted edit and ${label}`)
  assert.match(notOwn.outcome.next_action.reason, /review activity is [0-9a-f]{64}, not the result's final snapshot/)
  assert.equal(h.github().pr.body, body, `${label}: the live body is left exactly as it was`)
  assert.equal(body.split('<!-- dev-flow:begin:deferred-findings -->').length, 2, 'one managed section')
  assert.deepEqual(h.effects(), { ...NONE, receipts: 1, edits: 1 }, `${label}: the body is edited once`)
}
console.log('PASS: a restart adopts only the exact body its interrupted publish intended; a comment or a hand-added line inside the markers is a blocker and the body is left intact')

// An incomplete collection that asks for judgment is retained, adjudicated and
// evidenced, never reaches progress, and never edits the PR body. Once its
// adjudication is recorded, no outcome asks for that decision again: the
// answer is what the collection still owes.
const waitOn = (event) => ({ kind: 'wait', event, responsible: 'orchestrator', overdue_after_seconds: 900 })
for (const [owed, trigger, snapshot, code, outcome, rest] of [
  [['replies-owed'], 'late-review', {}, 11, 'waiting', waitOn('replies-owed')],
  [['replies-owed', 'activity-moved'], 'late-review', {}, 12, 'retryable', { kind: 'retry', retry_key: 'integrator-collection', attempt: 1, max_attempts: 2 }],
  [['replies-owed', 'activity-moved'], 'collection-retry', {}, 13, 'terminal-blocker', { kind: 'stop', reason: 'Collection retry spent: replies-owed, activity-moved' }],
  [['replies-owed', 'head-moved'], 'late-review', { head: 'a'.repeat(40) }, 13, 'terminal-blocker', { kind: 'stop', reason: 'Collection stopped: replies-owed, head-moved' }],
]) {
  const m = fixture()
  const partial = m.result('collection-late-finding', { snapshot, patch: (r) => { Object.assign(r.payload.collection, { incomplete: owed, trigger }); return r } })
  const own = read(partial).payload.collection.next_action
  const partialIds = read(partial).payload.findings.map((finding) => finding.id)
  const settled = { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 0 }
  for (const [label, extra, expected, expectedOutcome, action, effects] of [
    ['retained, judgment owed', [], 10, 'judgment-needed', own, { ...NONE, receipts: 1 }],
    ['adjudicated and evidenced', ['--adjudication', m.adjudication(1, partialIds)], code, outcome, rest, settled],
    ['rerun', [], code, outcome, rest, settled],
  ]) {
    const title = `incomplete ${owed.join('+')} (${trigger}), ${label}`
    const r = expect(m.drive(partial, extra), expected, expectedOutcome, title)
    assert.deepEqual(r.outcome.next_action, action, `${title}: next_action`)
    assert.deepEqual(refs(r, 'review'), partialIds, `${title}: the outcome carries the finding set`)
    assert.deepEqual(m.effects(), effects, `${title}: effects`)
  }
}
console.log('PASS: an incomplete collection never reaches progress, and once adjudicated is never asked for that judgment again')

// Activity that lands while the body is published is never taken as the
// driver's own: the expected value is derived from the pre-publish read.
for (const [landing, reason] of [['comment', /review activity moved while the PR body was published/], ['body', /not the pre-publish body with only this command's managed sections changed/]]) {
  const p = fixture()
  const landed = p.result('collection-clean-stable-head')
  const caught = expect(p.drive(landed, [], { STUB_GH_INTERLEAVE: landing }), 14, 'terminal-blocker', `a ${landing} lands during the publish`)
  assert.match(caught.outcome.next_action.reason, reason)
  assert.equal(read(join(p.dir, 'drive-handoff.json')).body, undefined, `${landing}: no published body stays recorded as this command's own`)
  expect(p.drive(landed), 14, 'terminal-blocker', `restart after a ${landing} landed during the publish`)
  assert.equal(p.effects().edits, 1, `${landing}: the body is edited once`)
}
// The same holds when the body is already current and the publish changes nothing.
const q = fixture()
const current = q.result('collection-clean-stable-head')
expect(q.drive(current), 0, 'progress', 'a handoff that leaves the body current')
const probe = expect(q.drive(current, [], { STUB_GH_INTERLEAVE: 'view' }), 14, 'terminal-blocker', 'a review lands during a publish that changes nothing')
assert.match(probe.outcome.next_action.reason, /review activity moved while the PR body was published/)
assert.equal(q.effects().edits, 1, 'the unchanged publish edits nothing')
// A push that lands after render publish's last head check, on either branch,
// is a moved head: never progress on a stale head.
for (const [landing, prepare] of [['push-after-write', () => {}], ['push-after-read', (s, file) => expect(s.drive(file), 0, 'progress', 'a handoff that leaves the body current')]]) {
  const s = fixture()
  const pushed = s.result('collection-clean-stable-head')
  prepare(s, pushed)
  const stale = expect(s.drive(pushed, [], { STUB_GH_INTERLEAVE: landing }), 14, 'terminal-blocker', `${landing}: a push lands after the publish's last head check`)
  assert.match(stale.outcome.next_action.reason, new RegExp(`the PR head is ${s.base}, not the result's head ${s.head}`))
  assert.equal(s.effects().edits, 1, `${landing}: the body is edited once`)
}
console.log('PASS: a review, a foreign body edit or a push landing during the publish is a blocker, never progress or own activity, whether or not the publish changes the body')

// A hand-written section (with or without a managed one beside it) and an
// invalid record stop before the result is retained or the body edited.
const k = fixture()
const heading = k.sh('bash', [join(support, 'render-dev-flow.sh'), 'deferred-findings', '--record', k.dir]).split('\n').find((line) => line.startsWith('## '))
const managed = `<!-- dev-flow:begin:deferred-findings -->\n${heading}\n\nNone.\n<!-- dev-flow:end:deferred-findings -->`
for (const [label, body] of [
  ['with no managed section', `Refs #${k.n}\n\n${heading}\n\n- [ ] by hand\n`],
  ['beside a managed section', `Refs #${k.n}\n\n${managed}\n\n${heading}\n\n- [ ] by hand\n`],
]) {
  k.edit((d) => { d.pr.body = body })
  const handWritten = expect(k.drive(k.result('collection-clean-stable-head')), 2, 'terminal-blocker', `hand-written section ${label}`)
  assert.match(handWritten.outcome.next_action.reason, /hand-written/)
  assert.deepEqual(k.effects(), NONE, `hand-written section ${label}: a result the body cannot take is not retained`)
}
k.edit((d) => { d.pr.body = `Refs #${k.n}\n` })
const repaired = k.result('collection-clean-stable-head')
const saved = readFileSync(join(k.dir, 'run.json'), 'utf8')
const broken = JSON.parse(saved)
broken.settlements = [{ finding_id: 'integration-r1-nobody-1', disposition: 'decline', settled_at: '2026-01-01T00:00:00Z', reference: { type: 'comment_id', value: '1' } }]
put(join(k.dir, 'run.json'), broken)
const invalid = expect(k.drive(repaired), 2, 'terminal-blocker', 'a settlement no adjudication holds')
assert.match(invalid.outcome.next_action.reason, /integration-r1-nobody-1/, 'the invalid record is refused, naming the orphan settlement, before anything is retained or published')
writeFileSync(join(k.dir, 'run.json'), saved)
assert.deepEqual(k.effects(), NONE, 'neither stop retains a pass or edits the body')
expect(k.drive(repaired), 0, 'progress', 'the handoff completes once both are repaired')
assert.deepEqual(k.effects(), { receipts: 1, adjudications: 0, comments: 0, markers: 0, edits: 1 })
console.log('PASS: a hand-written section and an invalid record stop before the PR body is edited')

const usage = spawnSync('bash', [command], { encoding: 'utf8' })
assert.equal(usage.status, 2); assert.equal(usage.stdout, ''); assert.match(usage.stderr, /usage: /)
console.log('PASS: usage errors exit 2 without an outcome')
}

// ---------------------------------------------------------------------------
// #1921: readiness, server-side catch-up, carry and promotion via promote.sh
// ---------------------------------------------------------------------------
const shipToml = readFileSync(join(source, '.devflow.toml'), 'utf8').replace(
  /finder = \[[\s\S]*?\n\]/,
  'finder = [\n  { id = "codex-cloud", trigger = "@codex review", completion = { kind = "comment", actor_id = 199175422, body = "Reviewed commit:" }, gates = true, carry = "identity" },\n]'
)
const setupCodexClean = (fx, { policy = shipToml, touch = 'other.txt', content = 'base\n' } = {}) => {
  const stateFile = join(git(fx.repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'integrate-codex/example/repo', `${fx.PR}.json`)
  mkdirSync(join(stateFile, '..'), { recursive: true })
  const codex = { id: 199175422, login: 'chatgpt-codex-connector[bot]', type: 'Bot' }
  const now = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')
  fx.edit((d) => { d.users = { [codex.login]: codex } })
  fx.sh('bash', [checker, 'reserve', '--state', stateFile, '--repo', 'example/repo', '--pr', String(fx.PR), '--head', fx.head, '--attempt', '1', '--run-id', fx.runId, '--timeout-min', '10', '--finder', 'codex-cloud'])
  fx.write('integration-review-capture', '--state', stateFile, '--authority-kind', 'reserve')
  fx.edit((d) => { d.comments[fx.PR] = [{ id: 200, body: '@codex review', issue_url: `https://api.github.com/repos/example/repo/issues/${fx.PR}`, created_at: now, updated_at: now, user: { id: ACTOR, login: 'solo-writer', type: 'User' } }] })
  fx.sh('bash', [checker, 'attach', '--state', stateFile, '--trigger-id', '200'])
  fx.edit((d) => { d.reactions = { 200: [{ id: 901, content: '+1', created_at: now, user: codex }] } })
  fx.write('integration-review-capture', '--state', stateFile, '--authority-kind', 'attach')
  const checkOut = fx.sh('bash', [checker, 'check', '--state', stateFile, '--run-id', fx.runId, '--repo-dir', fx.repo, '--actor-id', String(ACTOR), '--timeout-min', '10'])
  assert.match(checkOut, /"status":"clean"/)
  carryDisclosure(fx)
  return { stateFile, codex, now, touch, content }
}
// The checker-only path renders nothing into the body, so its fixtures carry
// the policy disclosure a lane publishes when it opens the PR (#1474).
const carryDisclosure = (fx) => {
  const disclosure = fx.sh('bash', [join(support, 'render-dev-flow.sh'), 'policy-disclosure', '--record', fx.dir])
  fx.edit((d) => { d.pr.body += `\n<!-- dev-flow:begin:policy-disclosure -->\n${disclosure}\n<!-- dev-flow:end:policy-disclosure -->\n` })
}
const addBehindCatchup = (fx, { touch = 'other.txt', content = 'base update\n', extraCommitFile, extraCommitContent } = {}) => {
  git(fx.repo, 'switch', '-q', 'main')
  writeFileSync(join(fx.repo, touch), content)
  git(fx.repo, 'add', '.'); git(fx.repo, 'commit', '-qm', `chore: base update ${touch}`)
  const baseTip = git(fx.repo, 'rev-parse', 'HEAD')
  git(fx.repo, 'push', '-q', 'origin', 'main')
  git(fx.repo, 'update-ref', 'refs/remotes/origin/main', baseTip)
  // Build the exact server merge commit in a scratch clone and push it to bare origin
  // as update-branch would, without advancing the lane branch yet.
  const scratchClone = join(tmp, `ub-clone-${fx.n}-${++counter}`)
  git(tmp, 'clone', '-q', `file://${fx.remote}`, scratchClone)
  identify(scratchClone)
  git(scratchClone, 'switch', '-q', fx.branch)
  if (extraCommitFile) {
    git(scratchClone, 'merge', '--no-ff', '--no-commit', '-q', baseTip)
    writeFileSync(join(scratchClone, extraCommitFile), extraCommitContent)
    git(scratchClone, 'add', extraCommitFile)
    git(scratchClone, 'commit', '-qm', `Merge branch 'main' into ${fx.branch}`)
  } else {
    git(scratchClone, 'merge', '--no-ff', '-qm', `Merge branch 'main' into ${fx.branch}`, baseTip)
  }
  const catchupSha = git(scratchClone, 'rev-parse', 'HEAD')
  git(scratchClone, 'push', '-q', 'origin', fx.branch)
  git(fx.repo, 'switch', '-q', fx.branch)
  fx.edit((d) => {
    d.behind_by = 1
    d.base_tip = baseTip
    d.next_catchup_sha = catchupSha
    d.commits = d.commits || {}
    d.commits[catchupSha] = {
      sha: catchupSha,
      parents: [{ sha: fx.head }, { sha: baseTip }],
      commit: { committer: { name: 'GitHub', email: 'noreply@github.com', date: d.now }, author: { date: d.now }, verification: { verified: true } },
    }
    d.workflow_runs_by_head = d.workflow_runs_by_head || {}
    d.workflow_runs_by_head[catchupSha] = [{
      id: 9001, workflow_id: 101, name: 'build', status: 'completed', conclusion: 'success', event: 'push',
      head_sha: catchupSha, run_number: 1, created_at: d.now, run_started_at: d.now, pull_requests: [],
    }]
  })
  return { baseTip, catchupSha }
}

if (part === 'watch') {
  // Exercise resolve → solo-init → policy.json → the real checker-only gate.
  const fx = fixture({ policy: shipToml + `
[stage.integration.expected_activity]
notices = [{ actor_id = 165735046, surface = "review", body = "Trial ended." }]
` })
  const { stateFile } = setupCodexClean(fx)
  const policy = read(join(fx.dir, 'policy.json'))
  const notice = { actor_id: 165735046, surface: 'review', body: 'Trial ended.' }
  assert.deepEqual(policy.stages.integration.expected_activity, { workflows: [], notices: [notice] })
  fx.edit(d => { d.activity = { reviews: [{ id: 55, state: 'COMMENTED', body: notice.body, submitted_at: d.now,
    user: { id: notice.actor_id, login: 'greptile[bot]', type: 'Bot' } }] } })
  // An earlier attempt returned to draft after its own exact notice arrived.
  fx.edit(d => {
    d.reviews = [{ ...d.activity.reviews[0], id: 54 }]
    d.activity.reviews.unshift(...d.reviews)
  })
  writeFileSync(fx.env.HANDOFF_GH_DB + '.clock', '0')
  expect(fx.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', fx.repo],
    { PATH: promotionClock(fx) + ':' + fx.env.PATH }), 20, 'handoff-complete', 'checker-only promotion with notice')
  const check = () => spawnSync('bash', [join(integrate, 'readiness-gate.sh'), 'promoted', '--repo', 'example/repo',
    '--pr', String(fx.PR), '--head', fx.head, '--record', fx.dir, '--integration-cap', String(policy.rounds.integration),
    '--remediation-cap', String(policy.rounds.remediation), '--codex-recheck', stateFile, '--codex-repo-dir', fx.repo],
  { cwd: fx.repo, env: fx.env, encoding: 'utf8' })
  for (let i = 0; i < 2; i++) {
    const live = check()
    assert.equal(live.status, 0, live.stdout + live.stderr)
    assert.equal(JSON.parse(live.stdout).fingerprint, fx.activity())
  }
  fx.edit(d => { d.reviews[0].body += ' Stop the migration.' })
  const changed = check()
  assert.equal(changed.status, 2)
  assert.equal(JSON.parse(changed.stdout).condition, 'checker-fast-path-unavailable')
  console.log('PASS: checker-only promotion survives two later plain checks and rejects added text')
}

if (part === 'promotion') {
// 4. Original reviewed head: readiness-gate -> promote.sh -> exit 20 (handoff-complete),
// plus Ruling 3 check and AC1 head-mismatch refusal.
{
  const p0 = fixture()
  const clean0 = p0.result('collection-clean-stable-head')
  // Ruling 3: omitting --result when integration_cap == 0 is refused before gating/promoting.
  expect(p0.drive(null, ['--promote']), 2, 'terminal-blocker', 'omitting --result at integration cap 0 is refused')
  assert.deepEqual(p0.effects(), NONE)

  const promoted0 = expect(p0.drive(clean0, ['--promote']), 20, 'handoff-complete', 'original reviewed head promotes via promote.sh')
  assert.deepEqual(promoted0.outcome.next_action, { kind: 'handoff', destination: 'orchestrator' })
  assert.ok(refs(promoted0, 'exit-code').includes('promote.sh:0'), 'outcome cites promote.sh:0')
  assert.equal(p0.github().pr.isDraft, false)
  assert.ok((p0.github().pr.labels || []).some((l) => (l.name || l) === 'merge-ready'), 'merge-ready label applied')
  assert.equal(p0.record().outcome, 'ready-for-review')
  assert.equal(p0.writeCount('ready'), 1)

  // Re-running --promote on an already-promoted recorded head runs promote.sh -> exit 12 -> progress (Ruling 5).
  const audit0 = expect(p0.drive(clean0, ['--promote']), 0, 'progress', 'already-promoted head returns progress for audit, never handoff-complete')
  assert.ok(refs(audit0, 'exit-code').includes('promote.sh:12'))
  assert.equal(p0.writeCount('ready'), 1, 'no second ready mutation')
}
{
  // AC1: driver refuses a readiness-gate result whose head disagrees with the captured head.
  const pm = fixture()
  const cleanM = pm.result('collection-clean-stable-head')
  const gateBin = join(tmp, 'mismatch-gate-bin')
  mkdirSync(gateBin, { recursive: true })
  writeFileSync(join(gateBin, 'bash'), `#!/bin/sh
if [ "$1" = "${join(integrate, 'readiness-gate.sh')}" ] && [ "$2" = check ]; then
  echo '{"status":"pass","condition":"ready","head":"${'b'.repeat(40)}","fingerprint":"fp"}'
  exit 0
fi
exec "${realBash}" "$@"
`, { mode: 0o755 })
  const resM = expect(pm.drive(cleanM, ['--promote'], { PATH: `${gateBin}:${pm.env.PATH}` }), 14, 'terminal-blocker', 'readiness-gate head mismatch stops stale without promote.sh')
  assert.equal(pm.writeCount('ready'), 0)
  assert.match(resM.outcome.next_action.reason, /head/)
}
console.log('PASS: original reviewed head promotes via promote.sh (exit 20), Ruling 3 and AC1 head check hold')

// 5. Behind queue head: byte-identical catch-up -> fresh CI -> carry -> re-gate -> promote.sh -> exit 20.
{
  const b = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(b)
  b.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', b.token, '--slate', b.slate, '--session', 'fixture', '--run-id', b.runId, '--state', stateFile, '--repo-dir', b.repo])
  const { catchupSha } = addBehindCatchup(b, { touch: 'other.txt', content: 'unrelated base change\n' })
  const carried = expect(b.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', b.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 'byte-identical catch-up carries and promotes')
  assert.equal(carried.outcome.head, catchupSha, 'outcome head matches caught-up head')
  assert.equal(b.writeCount('update-branch'), 1)
  assert.equal(b.writeCount('ready'), 1)
  assert.equal(b.record().outcome, 'ready-for-review')
  assert.equal(b.record().promotion.head, catchupSha)
  assert.equal(b.record().stage_transitions.filter((t) => t.stage === 'integration').length, 1, 'server-side catch-up spends no remediation loop')
  assert.equal(read(stateFile).carry.attests_head, catchupSha, 'carry recorded on checker state')
  assert.ok(b.record().interventions.some((i) => i.note.includes('integration-review-authority v1 carry ')), 'carry authority captured in run.json')
}
console.log('PASS: behind queue head with byte-identical diff catches up, waits CI, carries verdict, re-gates and promotes')

// harmon-devkit#1474: the checker-only path publishes nothing, so a body
// without the disclosure is held before promotion, and the named publish
// clears it.
{
  const nd = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(nd)
  nd.edit((d) => { d.pr.body = `Refs #${nd.issueNum}\n` })
  const args = ['--promote', '--codex-state', stateFile, '--codex-repo-dir', nd.repo, '--wait-seconds', '10', '--interval-seconds', '1']
  const held = expect(nd.drive(null, args), 2, 'terminal-blocker', 'checker-only promotion of a body without the disclosure')
  assert.match(held.outcome.next_action.reason, /has no rendered policy-disclosure section; run /)
  assert.equal(nd.writeCount('ready'), 0)
  nd.sh('bash', held.outcome.next_action.reason.split('run ').at(-1).split(' '))
  expect(nd.drive(null, args), 20, 'handoff-complete', 'checker-only promotion after the named publish')
}
console.log('PASS: the checker-only path holds a body without the policy disclosure and promotes once it is published')

// 6. Behind queue head: non-identical catch-up (carry exits 17) and carry=fresh owe a cycle, never promote.
for (const [label, policyText, opts] of [
  ['non-identical diff (carry exits 17)', shipToml, { touch: 'other.txt', content: 'disjoint base update\n', extraCommitFile: 'merge-drift.txt', extraCommitContent: 'introduced during merge\n' }],
  ['carry=fresh policy', shipToml.replace('carry = "identity"', 'carry = "fresh"'), { touch: 'other.txt', content: 'disjoint change\n' }],
]) {
  const c = fixture({ policy: policyText })
  const { stateFile } = setupCodexClean(c, { policy: policyText })
  c.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', c.token, '--slate', c.slate, '--session', 'fixture', '--run-id', c.runId, '--state', stateFile, '--repo-dir', c.repo])
  addBehindCatchup(c, opts)
  const resC = expect(c.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', c.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 0, 'progress', `${label}: returns progress`)
  assert.equal(c.writeCount('ready'), 0, `${label}: never calls promote.sh`)
  assert.equal(c.writeCount('update-branch'), 1)
  assert.match(resC.outcome.detail, /cycle/i)
}
console.log('PASS: non-identical catch-up (carry 17) and carry=fresh owe a cycle and never call promote.sh')
}

if (part === 'guard') {
// 7. Ruling 1 & Ruling 2: never request a catch-up twice; foreign/unreadable state stops blocked.
{
  // Ruling 1: configured PR-side finder state with a foreign run_id (or unreadable) stops blocked without update-branch.
  const rf = fixture()
  const r1Clean = rf.result('collection-clean-stable-head')
  const r1Adj = rf.adjudication(1, [])
  addBehindCatchup(rf)
  const foreignState = join(rf.dir, 'claude-review.json')
  writeFileSync(foreignState, JSON.stringify({ run_id: 'run-999-other', repo: 'example/repo', pr: rf.PR }))
  expect(rf.drive(r1Clean, ['--adjudication', r1Adj, '--promote', '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'foreign finder run_id stops blocked before update-branch')
  assert.equal(rf.writeCount('update-branch'), 0, 'update-branch not called when configured PR-side finder state belongs to foreign run')
  rmSync(foreignState)
  const corruptDir = join(git(rf.repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'integrate-claude/example/repo')
  mkdirSync(corruptDir, { recursive: true })
  const corruptState = join(corruptDir, `${rf.PR}.json`)
  writeFileSync(corruptState, '{not valid json')
  expect(rf.drive(r1Clean, ['--adjudication', r1Adj, '--promote', '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'unreadable finder state stops blocked before update-branch')
  assert.equal(rf.writeCount('update-branch'), 0, 'update-branch not called when finder state is unreadable')

  const r2 = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(r2)
  r2.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', r2.token, '--slate', r2.slate, '--session', 'fixture', '--run-id', r2.runId, '--state', stateFile, '--repo-dir', r2.repo])
  addBehindCatchup(r2)
  const ubCalls = () => r2.calls().filter((line) => line.includes('update-branch')).length
  // First attempt: update-branch fails (indeterminate) after recording request.
  expect(r2.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', r2.repo, '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_UB_MODE: 'fail' }), 2, 'terminal-blocker', 'update-branch failure stops blocked')
  assert.equal(ubCalls(), 1)
  // Resume with head unmoved: stops blocked without calling update-branch again and names --retry-catchup.
  const uRes = expect(r2.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', r2.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'resume with unmoved head stops blocked without second catch-up')
  assert.equal(ubCalls(), 1, 'update-branch never requested twice when head unmoved')
  assert.match(uRes.outcome.next_action.reason, /--retry-catchup/, 'stop message instructs owner about --retry-catchup')
  // Resume with head moved externally while lane is still at old head: stops stale without calling update-branch again.
  r2.edit((d) => { d.pr.headRefOid = 'c'.repeat(40) })
  expect(r2.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', r2.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 14, 'terminal-blocker', 'resume with moved head stops stale without second catch-up')
  assert.equal(ubCalls(), 1, 'update-branch never requested twice when head moved')
  // Finding 2 (Probe B): once PR head and lane advance to a new level head H2, the stale catch-up record on old head blocks nothing.
  const r2b = fixture()
  const h1Clean = r2b.result('collection-clean-stable-head')
  addBehindCatchup(r2b)
  expect(r2b.drive(h1Clean, ['--adjudication', r2b.adjudication(1, []), '--promote', '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_UB_MODE: 'fail' }), 2, 'terminal-blocker', 'failed update-branch leaves unresolved catchup on H1')
  git(r2b.repo, 'switch', '-q', r2b.branch)
  git(r2b.repo, 'fetch', '-q', 'origin', `refs/heads/${r2b.branch}`)
  git(r2b.repo, 'merge', '--ff-only', '-q', 'FETCH_HEAD')
  writeFileSync(join(r2b.repo, 'change.txt'), 'change\nfollow-up\n')
  git(r2b.repo, 'commit', '-qam', 'fix: follow-up on H2')
  const h2 = git(r2b.repo, 'rev-parse', 'HEAD')
  git(r2b.repo, 'push', '-q', 'origin', r2b.branch)
  r2b.edit((d) => {
    d.pr.headRefOid = h2
    d.pr.baseRefOid = d.base_tip || d.pr.baseRefOid
    d.behind_by = 0
  })
  const h2Clean = r2b.result('collection-clean-stable-head', { round: 2, patch: (res) => JSON.parse(JSON.stringify(res).replaceAll(r2b.head, h2)) })
  expect(r2b.drive(h2Clean, ['--promote']), 20, 'handoff-complete', 'new level head H2 is not blocked by unresolved catchup record on old head')
}
console.log('PASS: Ruling 2 catch-up request guard never requests update-branch twice on unmoved or moved head')
}

if (part === 'exits') {
// 8. Interruptions before and after the ready mutation + promote.sh exit-code mapping (AC3 & AC4).
{
  // Pre-ready refusal (claim:gemini on issue -> promote.sh exit 16 -> terminal-blocker, PR stays draft; then fixed -> exit 20).
  const pre = fixture()
  const preClean = pre.result('collection-clean-stable-head')
  pre.edit((d) => { d.issue_labels = ['claim:gemini'] })
  expect(pre.drive(preClean, ['--promote']), 13, 'terminal-blocker', 'pre-ready label blocker keeps PR draft')
  assert.equal(pre.github().pr.isDraft, true)
  assert.equal(pre.writeCount('ready'), 0)
  pre.edit((d) => { d.issue_labels = [] })
  expect(pre.drive(preClean, ['--promote']), 20, 'handoff-complete', 'restart after pre-ready blocker promotes')

  // Post-ready failures: exit 14 (undo failed) and exit 15 (ready failed/undone) and exit 17 (unrecorded non-draft) never report handoff-complete.
  const p15 = fixture()
  const p15Clean = p15.result('collection-clean-stable-head')
  expect(p15.drive(p15Clean, ['--promote'], { STUB_GH_FAIL: 'after:ready' }), 14, 'terminal-blocker', 'after:ready failure -> promote.sh 15 -> drive-handoff 14 (never handoff-complete)')
  assert.equal(p15.github().pr.isDraft, true, 'promote.sh undid ready on exit 15')

  const p14 = fixture()
  const p14Clean = p14.result('collection-clean-stable-head')
  p14.edit((d) => { d.pr.isDraft = true })
  // Make gh pr ready succeed, post-ready read fail (via STUB_GH_READY_MISMATCH) AND undo fail -> promote.sh 14!
  expect(p14.drive(p14Clean, ['--promote'], { STUB_GH_READY_MISMATCH: 'd'.repeat(40), STUB_GH_FAIL: 'before:ready-undo' }), 14, 'terminal-blocker', 'undo failure -> promote.sh 14 -> drive-handoff 14 (never handoff-complete)')

  const p17 = fixture()
  const p17Clean = p17.result('collection-clean-stable-head')
  expect(p17.drive(p17Clean), 0, 'progress', 'render body first')
  p17.edit((d) => { d.pr.isDraft = false })
  const r17 = expect(p17.drive(p17Clean, ['--promote']), 13, 'terminal-blocker', 'unrecorded non-draft -> promote.sh 17 -> terminal-blocker')
  assert.ok(refs(r17, 'exit-code').includes('promote.sh:17'))

  // Loop-driven table mapping every promote.sh exit code (0, 10..17) through stage-outcome contract.
  const stubPromoteBin = join(tmp, 'stub-promote-bin')
  mkdirSync(stubPromoteBin, { recursive: true })
  writeFileSync(join(stubPromoteBin, 'bash'), `#!/bin/sh
if [ "$1" = "${join(integrate, 'promote.sh')}" ]; then
  exit "\${STUB_PROMOTE_EXIT}"
fi
exec "${realBash}" "$@"
`, { mode: 0o755 })
  const pt = fixture()
  const ptClean = pt.result('collection-clean-stable-head')
  expect(pt.drive(ptClean), 0, 'progress', 'setup rendered body for promote exit table')
  for (const [pCode, expectedCode, expectedOutcome, expectedKind] of [
    [0, 20, 'handoff-complete', 'handoff'],
    [10, 13, 'terminal-blocker', 'stop'],
    [11, 2, 'terminal-blocker', 'stop'],
    [12, 0, 'progress', 'continue'],
    [13, 14, 'terminal-blocker', 'stop'],
    [14, 14, 'terminal-blocker', 'stop'],
    [15, 14, 'terminal-blocker', 'stop'],
    [16, 13, 'terminal-blocker', 'stop'],
    [17, 13, 'terminal-blocker', 'stop'],
  ]) {
    const res = expect(pt.drive(ptClean, ['--promote'], { PATH: `${stubPromoteBin}:${pt.env.PATH}`, STUB_PROMOTE_EXIT: String(pCode) }), expectedCode, expectedOutcome, `promote.sh exit ${pCode}`)
    assert.equal(res.outcome.next_action.kind, expectedKind, `promote.sh exit ${pCode}: next_action.kind`)
    assert.ok(refs(res, 'exit-code').includes(`promote.sh:${pCode}`), `promote.sh exit ${pCode}: evidence cites promote.sh:${pCode}`)
  }
}
console.log('PASS: interruptions before/after ready and every promote.sh exit code (0, 10..17) map cleanly through stage-outcome')
}

if (part === 'rb') {
// ---------------------------------------------------------------------------
// #1921 challenge round 1 findings 1..9
// ---------------------------------------------------------------------------

// 9. Finding 1: per-command wait/promote timeout composition overrides default COMMAND_TIMEOUT_MS.
{
  const driverMod = await import(pathToFileURL(join(integrate, 'drive-handoff.mjs')).href)
  assert.equal(typeof driverMod.commandRunOptions, 'function', 'drive-handoff exports commandRunOptions')
  assert.equal(driverMod.commandRunOptions('/tmp', 180_000, { timeout: 1_080_000 }).timeout, 1_080_000, 'per-command timeout overrides default timeout')
  assert.match(readFileSync(join(integrate, 'drive-handoff.mjs'), 'utf8'), /promoteTimeout = o\['command-timeout-ms'\] \? timeout : Math.max\(timeout, policy\.stages\?\.integration\?\.expected_activity \? 1_080_000 : 720_000\)/)
  assert.equal(driverMod.commandRunOptions('/tmp', 180_000, { timeout: 3_660_000 }).timeout, 3_660_000, 'waitTimeout overrides default timeout')
  assert.equal(driverMod.commandRunOptions('/tmp', 180_000, {}).timeout, 180_000, 'default timeout kept when omitted')
}
console.log('PASS: Finding 1 per-command timeouts override default command timeout')

// 10. Finding 2 & Finding 5: wrong branch or base retarget stops before recording or sending update-branch.
{
  const rb = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(rb)
  rb.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', rb.token, '--slate', rb.slate, '--session', 'fixture', '--run-id', rb.runId, '--state', stateFile, '--repo-dir', rb.repo])
  addBehindCatchup(rb)

  // Finding 5: repo root checked out on main (not lane branch) stops blocked without moving main.
  git(rb.repo, 'switch', '-q', 'main')
  const mainHeadBefore = git(rb.repo, 'rev-parse', 'main')
  expect(rb.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rb.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'wrong checked-out branch stops blocked before catch-up')
  assert.equal(git(rb.repo, 'rev-parse', 'main'), mainHeadBefore, 'main branch must not move')
  assert.equal(rb.calls().filter((line) => line.includes('update-branch')).length, 0, 'no update-branch PUT sent from wrong branch')
  assert.equal(existsSync(join(rb.dir, 'drive-handoff.json')), false, 'no catch-up recorded when root is on wrong branch')
  git(rb.repo, 'switch', '-q', rb.branch)
  console.log('PASS: Finding 5 wrong checked-out branch refuses catch-up and never moves main')

  const retargetBin = join(tmp, 'retarget-gh-bin')
  mkdirSync(retargetBin, { recursive: true })
  const flagFile = join(tmp, `retarget-${rb.n}.flag`)
  writeFileSync(join(retargetBin, 'gh'), `#!/bin/sh
case "$1:$*" in
  "api:"*"repos/example/repo/pulls/${rb.PR}"*)
    if [ -f "${flagFile}" ]; then
      "${join(tmp, 'bin/gh')}" "$@" | sed 's/"ref":"main"/"ref":"release"/g'
      exit $?
    fi
    ;;
  "api:"*"repos/example/repo/compare/"*)
    : > "${flagFile}"
    ;;
esac
exec "${join(tmp, 'bin/gh')}" "$@"
`, { mode: 0o755 })
  expect(rb.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rb.repo, '--wait-seconds', '10', '--interval-seconds', '1'], { PATH: `${retargetBin}:${rb.env.PATH}` }), 14, 'terminal-blocker', 'base retarget after gate stops stale before catch-up')
  assert.equal(rb.calls().filter((line) => line.includes('update-branch')).length, 0, 'no update-branch PUT sent after base retarget')
  assert.equal(existsSync(join(rb.dir, 'drive-handoff.json')), false, 'nothing recorded when base retargeted after gate')
}
console.log('PASS: Finding 2 base retarget between gate and catch-up stops stale before recording or sending')
}

if (part === 'resume') {
// 11. Finding 3: landed catch-up resumes after CI waiting (exit 11) and after crash before local fast-forward, on both checker-only and --result paths.
{
  // 11a: checker-only path exits 11 while CI is pending on catchupSha, then identical re-run promotes after CI completes.
  const rw = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(rw)
  rw.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', rw.token, '--slate', rw.slate, '--session', 'fixture', '--run-id', rw.runId, '--state', stateFile, '--repo-dir', rw.repo])
  const { catchupSha } = addBehindCatchup(rw)
  rw.edit((d) => {
    d.workflow_runs_by_head[catchupSha][0].status = 'in_progress'
    d.workflow_runs_by_head[catchupSha][0].conclusion = null
  })
  // Share the 10s wait budget used by sibling mock update-branch cases: --wait-seconds
  // also bounds update-branch.sh's post-PUT head read, so a 1s budget races on loaded hosts.
  const waitRes = expect(rw.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rw.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 11, 'waiting', 'pending CI on catch-up head returns waiting (11)')
  assert.equal(waitRes.outcome.next_action.event, `CI checks on ${catchupSha}`)
  assert.equal(rw.writeCount('update-branch'), 1)

  rw.edit((d) => {
    d.workflow_runs_by_head[catchupSha][0].status = 'completed'
    d.workflow_runs_by_head[catchupSha][0].conclusion = 'success'
  })
  const resumed = expect(rw.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rw.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 're-run after exit 11 carries, gates, and promotes')
  assert.equal(resumed.outcome.head, catchupSha)
  assert.equal(rw.writeCount('update-branch'), 1, 'update-branch not repeated on resume')
  assert.equal(rw.writeCount('ready'), 1)

  // 11b: crash right after recording result_head and before local fast-forward completes ff on resume.
  const rf2 = fixture({ policy: shipToml })
  const { stateFile: sf2 } = setupCodexClean(rf2)
  rf2.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', rf2.token, '--slate', rf2.slate, '--session', 'fixture', '--run-id', rf2.runId, '--state', sf2, '--repo-dir', rf2.repo])
  const { catchupSha: c2 } = addBehindCatchup(rf2)
  rf2.edit((d) => {
    d.pr.headRefOid = c2
    d.pr.baseRefOid = d.base_tip || d.pr.baseRefOid
    d.behind_by = 0
  })
  put(join(rf2.dir, 'drive-handoff.json'), {
    catchup: { requested_head: rf2.head, base: 'main', requested_at: '2026-01-01T00:00:00Z', result_head: c2, status: 'landed' },
  })
  const ffResumed = expect(rf2.drive(null, ['--promote', '--codex-state', sf2, '--codex-repo-dir', rf2.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 'resume before local ff completes fast-forward and promotes')
  assert.equal(git(rf2.repo, 'rev-parse', 'HEAD'), c2, 'lane branch fast-forwarded on resume')
  assert.equal(ffResumed.outcome.head, c2)

  // 11c: --result path rendered on oldHead -> behind-base catch-up -> exit 11 CI waiting -> re-run with same --result completes Step 8 without Step 2 stale refusal.
  const rr = fixture({ policy: shipToml })
  const { stateFile: rrState } = setupCodexClean(rr)
  rr.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', rr.token, '--slate', rr.slate, '--session', 'fixture', '--run-id', rr.runId, '--state', rrState, '--repo-dir', rr.repo])
  const rrClean = rr.result('collection-clean-stable-head', { cycles: true, patch: (r) => {
    r.payload.codex_cycle = { head: rr.head, cycle: 1, attempt: 1, trigger_comment_id: '200', exit_code: 0, accepted: { surface: 'reaction', id: '901', reviewed_commit: rr.head } }
    return r
  } })
  const { catchupSha: rrCatchup } = addBehindCatchup(rr)
  const rrAdj = rr.adjudication(1, [])
  rr.edit((d) => {
    d.workflow_runs_by_head[rrCatchup][0].status = 'in_progress'
    d.workflow_runs_by_head[rrCatchup][0].conclusion = null
  })
  // Same 10s wait budget as 11a and the resumed run below so update-branch.sh's mock
  // head read does not expire before settle-wait.sh observes pending CI on loaded hosts.
  expect(rr.drive(rrClean, ['--adjudication', rrAdj, '--promote', '--codex-state', rrState, '--codex-repo-dir', rr.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 11, 'waiting', '--result path waits cleanly on catch-up CI')
  rr.edit((d) => {
    d.workflow_runs_by_head[rrCatchup][0].status = 'completed'
    d.workflow_runs_by_head[rrCatchup][0].conclusion = 'success'
  })
  expect(rr.drive(rrClean, ['--adjudication', rrAdj, '--promote', '--codex-state', rrState, '--codex-repo-dir', rr.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 0, 'progress', '--result path resumes Step 8 after exit 11, carries, and asks for fresh pass on catch-up head')
  assert.equal(read(rrState).carry.attests_head, rrCatchup, 'carry completed on resumed --result path')
}
console.log('PASS: Finding 3 landed catch-up resumes across CI waiting, pre-ff crash, and --result re-run')
}

if (part === 'repair') {
// 12. Finding 4: writeless update-branch refusals (e.g., exit 17) do not wedge subsequent re-runs.
{
  const wl = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(wl)
  // Intentionally omit checker-cycle-receipt so update-branch.sh exits 17 (writeless).
  const { catchupSha } = addBehindCatchup(wl)
  expect(wl.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', wl.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'unreceipted cycle causes writeless update-branch exit 17')
  assert.equal(wl.calls().filter((line) => line.includes('update-branch')).length, 0, 'no PUT sent on exit 17')
  assert.equal(read(join(wl.dir, 'drive-handoff.json')).catchup.status, 'refused-writeless', 'writeless refusal recorded')

  wl.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', wl.token, '--slate', wl.slate, '--session', 'fixture', '--run-id', wl.runId, '--state', stateFile, '--repo-dir', wl.repo])
  const recovered = expect(wl.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', wl.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 're-run after writeless refusal repair requests catch-up and promotes')
  assert.equal(recovered.outcome.head, catchupSha)
  assert.equal(wl.writeCount('update-branch'), 1)
}
console.log('PASS: Finding 4 writeless update-branch refusals allow re-run once repaired')

// 13. Finding 6: failed integration-review-capture is repaired on re-run; handoff-complete never emits without carry authority.
{
  const fc = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(fc)
  fc.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', fc.token, '--slate', fc.slate, '--session', 'fixture', '--run-id', fc.runId, '--state', stateFile, '--repo-dir', fc.repo])
  const { catchupSha } = addBehindCatchup(fc)
  expect(fc.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', fc.repo, '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_WRITER_FAIL: 'before:integration-review-capture' }), 2, 'terminal-blocker', 'failed integration-review-capture stops blocked')
  assert.equal(read(stateFile).carry.attests_head, catchupSha, 'checker state already carried')
  assert.equal(fc.record().interventions.some((i) => i.note.includes('integration-review-authority v1 carry ')), false, 'carry authority absent after capture failure')
  assert.equal(fc.writeCount('ready'), 0)

  const captured = expect(fc.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', fc.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 're-run after failed capture records carry authority before promoting')
  assert.equal(captured.outcome.head, catchupSha)
  assert.ok(fc.record().interventions.some((i) => i.note.includes('integration-review-authority v1 carry ')), 'carry authority captured before promotion')
  assert.equal(fc.writeCount('ready'), 1)
}
console.log('PASS: Finding 6 failed carry authority capture repairs on re-run and guards promotion')

// 15. Finding 7: optional workflow failure (settle-wait checks exit 1) reaches gate and promotes when required check passes.
{
  const ow = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(ow)
  ow.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', ow.token, '--slate', ow.slate, '--session', 'fixture', '--run-id', ow.runId, '--state', stateFile, '--repo-dir', ow.repo])
  const { catchupSha } = addBehindCatchup(ow)
  ow.edit((d) => {
    d.check_runs_by_head = d.check_runs_by_head || {}
    d.check_runs_by_head[catchupSha] = [
      { name: 'build', status: 'completed', conclusion: 'success' },
      { name: 'advisory-lint', status: 'completed', conclusion: 'failure' },
    ]
    d.workflow_runs_by_head[catchupSha] = [
      { id: 9001, workflow_id: 101, name: 'build', status: 'completed', conclusion: 'success', event: 'push', head_sha: catchupSha, run_number: 1, created_at: d.now, run_started_at: d.now, pull_requests: [] },
      { id: 9002, workflow_id: 102, name: 'advisory-lint', status: 'completed', conclusion: 'failure', event: 'push', head_sha: catchupSha, run_number: 1, created_at: d.now, run_started_at: d.now, pull_requests: [] },
    ]
  })
  const resOw = expect(ow.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', ow.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 'failing optional workflow with green required check passes gate and promotes')
  assert.equal(resOw.outcome.head, catchupSha)
  assert.equal(ow.writeCount('ready'), 1)
}
console.log('PASS: Finding 7 non-required CI failure on catch-up head passes readiness gate and promotes')
}

if (part === 'timeout') {
// 16. Finding 8: promote.sh timeout/signal reports exit 14 terminal-blocker (remote state unknown), never exit 12 retryable.
{
  const stubTimeoutPromoteBin = join(tmp, 'stub-timeout-promote-bin')
  mkdirSync(stubTimeoutPromoteBin, { recursive: true })
  writeFileSync(join(stubTimeoutPromoteBin, 'bash'), `#!/bin/sh
if [ "$1" = "${join(integrate, 'promote.sh')}" ]; then
  sleep ${stubExitMs / 1000}
  exit 0
fi
exec "${realBash}" "$@"
`, { mode: 0o755 })
  const pt2 = fixture()
  const pt2Clean = pt2.result('collection-clean-stable-head')
  expect(pt2.drive(pt2Clean), 0, 'progress', 'setup rendered body for promote timeout test')
  const timedOut = expect(pt2.drive(pt2Clean, ['--promote', '--command-timeout-ms', String(hangTimeoutMs)], { PATH: `${stubTimeoutPromoteBin}:${pt2.env.PATH}` }), 14, 'terminal-blocker', 'promote.sh timeout maps to exit 14 terminal-blocker, never retryable')
  assert.equal(timedOut.outcome.next_action.kind, 'stop')
  assert.ok(refs(timedOut, 'exit-code').includes('promote.sh:14'))
}
console.log('PASS: Finding 8 promote.sh timeout maps to exit 14 terminal-blocker, never retryable')

// 17. Finding 9: finders added by run.json finder_selection have their checker states passed to update-branch.sh.
{
  const fsel = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(fsel)
  fsel.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', fsel.token, '--slate', fsel.slate, '--session', 'fixture', '--run-id', fsel.runId, '--state', stateFile, '--repo-dir', fsel.repo])
  addBehindCatchup(fsel)
  // Add an active integration finder_selection for 'extra-finder' directly into run.json and create an open reserved state file.
  const runJson = read(join(fsel.dir, 'run.json'))
  runJson.finder_selection = [{ stage: 'integration', configured: ['codex-cloud'], requested: ['extra-finder'], effective: ['codex-cloud', 'extra-finder'] }]
  put(join(fsel.dir, 'run.json'), runJson)
  const extraDir = join(git(fsel.repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'integrate-extra-finder/example/repo')
  mkdirSync(extraDir, { recursive: true })
  put(join(extraDir, `${fsel.PR}.json`), {
    version: 2, repo: 'example/repo', pr: fsel.PR, head: fsel.head, phase: 'reserved',
    trigger_comment_id: null, charged_cycles: 1, exempt_cycles: 0, attempt: 1,
    run_id: fsel.runId, timeout_min: 10, reserved_at: '2026-01-01T00:00:00Z',
    finder: { id: 'extra-finder', slug: 'extra-finder' },
  })
  expect(fsel.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', fsel.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'selected finder open state refuses catch-up before GitHub write')
  assert.equal(fsel.calls().filter((line) => line.includes('update-branch')).length, 0, 'no PUT sent when finder_selection state is unsettled')
}
console.log('PASS: Finding 9 finder_selection cycle states are passed to update-branch.sh')
}

if (part === 'carry') {
// ---------------------------------------------------------------------------
// #1921 challenge round 2 findings 1..6
// ---------------------------------------------------------------------------

// 18. R2 Finding 1 (Property A): external carry without prior capture captures carry authority before promote (never skipped via cs.head).
{
  const ext = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(ext)
  ext.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', ext.token, '--slate', ext.slate, '--session', 'fixture', '--run-id', ext.runId, '--state', stateFile, '--repo-dir', ext.repo])
  const { catchupSha } = addBehindCatchup(ext)
  git(ext.repo, 'fetch', '-q', 'origin', `refs/heads/${ext.branch}`)
  git(ext.repo, 'merge', '--ff-only', '-q', catchupSha)
  ext.edit((d) => {
    d.pr.headRefOid = catchupSha
    d.pr.baseRefOid = d.base_tip || d.pr.baseRefOid
    d.behind_by = 0
  })
  assert.equal(spawnSync('bash', [checker, 'carry', '--state', stateFile, '--head', catchupSha, '--run-id', ext.runId, '--repo-dir', ext.repo], { cwd: ext.repo, env: ext.env, encoding: 'utf8' }).status, 0)
  assert.match(ext.sh('bash', [checker, 'check', '--state', stateFile, '--run-id', ext.runId, '--repo-dir', ext.repo, '--actor-id', String(ACTOR), '--timeout-min', '10']), /"status":"clean"/)
  // Fail capture first: must stop blocked without promoting even though gate passes and cs.head != catchupSha.
  expect(ext.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', ext.repo], { STUB_WRITER_FAIL: 'before:integration-review-capture' }), 2, 'terminal-blocker', 'external carry without capture refuses promote when capture fails')
  assert.equal(ext.writeCount('ready'), 0)
  // Now re-run without failure: captures carry authority and promotes.
  expect(ext.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', ext.repo]), 20, 'handoff-complete', 'external carry captures carry authority before promote')
  assert.ok(ext.record().interventions.some((i) => i.note.includes('integration-review-authority v1 carry ')), 'carry authority retained in run.json for external carry')
}
console.log('PASS: R2 Finding 1 external carry captures carry authority before promote')

// 19. R2 Finding 2 (Property B): explicit --retry-catchup clears unresolved catch-up request on unmoved head.
{
  const rc = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(rc)
  rc.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', rc.token, '--slate', rc.slate, '--session', 'fixture', '--run-id', rc.runId, '--state', stateFile, '--repo-dir', rc.repo])
  const { catchupSha } = addBehindCatchup(rc)
  expect(rc.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rc.repo, '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_UB_MODE: 'fail' }), 2, 'terminal-blocker', 'failed update-branch leaves unresolved request')
  expect(rc.drive(null, ['--promote', '--retry-catchup', '--codex-state', stateFile, '--codex-repo-dir', rc.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', '--retry-catchup retries on unmoved head and promotes')
  assert.equal(rc.writeCount('update-branch'), 1)
  assert.equal(git(rc.repo, 'rev-parse', 'HEAD'), catchupSha)
}
console.log('PASS: R2 Finding 2 --retry-catchup retries unresolved same-head request')

// 20. R2 Finding 3 (Property C): final live checker check runs before update-branch; late finding stops without recording or sending PUT.
{
  const pc = fixture({ policy: shipToml })
  const { stateFile, codex } = setupCodexClean(pc)
  pc.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', pc.token, '--slate', pc.slate, '--session', 'fixture', '--run-id', pc.runId, '--state', stateFile, '--repo-dir', pc.repo])
  addBehindCatchup(pc)
  const lateAt = new Date(Date.now() + 2000).toISOString().replace(/\.\d{3}Z$/, 'Z')
  pc.edit((d) => {
    d.comments[pc.PR].push({
      id: 250,
      body: `**Reviewed commit:** \`${pc.head}\`\n\nP1: late finding on reviewed head\n`,
      issue_url: `https://api.github.com/repos/example/repo/issues/${pc.PR}`,
      created_at: lateAt, updated_at: lateAt, user: codex,
    })
  })
  const preRes = expect(pc.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', pc.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'late finding stops final pre-catchup checker check')
  assert.equal(pc.calls().filter((line) => line.includes('update-branch')).length, 0, 'no update-branch PUT when pre-catchup check is not clean')
  assert.equal(existsSync(join(pc.dir, 'drive-handoff.json')), false, 'no catchup recorded when pre-catchup check fails')
  assert.match(preRes.outcome.next_action.reason, /findings|10/, 'stop reason names checker answer')
}
console.log('PASS: R2 Finding 3 final checker check stops on late finding with nothing recorded or sent')
}

if (part === 'sync') {
// 21. R2 Finding 4 & 5 (Property D): separate --codex-repo-dir clone syncs even when lane.head === targetHead, and fetches refs/heads/<branch> despite a matching tag.
{
  const sc = fixture({ policy: shipToml })
  const codexClone = join(tmp, `codex-clone-${sc.n}`)
  git(tmp, 'clone', '-q', `file://${sc.remote}`, codexClone)
  identify(codexClone)

  const stateFile = join(git(sc.repo, 'rev-parse', '--path-format=absolute', '--git-common-dir'), 'integrate-codex/example/repo', `${sc.PR}.json`)
  mkdirSync(join(stateFile, '..'), { recursive: true })
  const codex = { id: 199175422, login: 'chatgpt-codex-connector[bot]', type: 'Bot' }
  const now = new Date().toISOString().replace(/\.\d{3}Z$/, 'Z')
  sc.edit((d) => { d.users = { [codex.login]: codex } })
  sc.sh('bash', [checker, 'reserve', '--state', stateFile, '--repo', 'example/repo', '--pr', String(sc.PR), '--head', sc.head, '--attempt', '1', '--run-id', sc.runId, '--timeout-min', '10', '--finder', 'codex-cloud'])
  sc.write('integration-review-capture', '--state', stateFile, '--authority-kind', 'reserve')
  sc.edit((d) => { d.comments[sc.PR] = [{ id: 200, body: '@codex review', issue_url: `https://api.github.com/repos/example/repo/issues/${sc.PR}`, created_at: now, updated_at: now, user: { id: ACTOR, login: 'solo-writer', type: 'User' } }] })
  sc.sh('bash', [checker, 'attach', '--state', stateFile, '--trigger-id', '200'])
  sc.edit((d) => { d.reactions = { 200: [{ id: 901, content: '+1', created_at: now, user: codex }] } })
  sc.write('integration-review-capture', '--state', stateFile, '--authority-kind', 'attach')
  carryDisclosure(sc)
  assert.match(sc.sh('bash', [checker, 'check', '--state', stateFile, '--run-id', sc.runId, '--repo-dir', codexClone, '--actor-id', String(ACTOR), '--timeout-min', '10']), /"status":"clean"/)
  sc.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', sc.token, '--slate', sc.slate, '--session', 'fixture', '--run-id', sc.runId, '--state', stateFile, '--repo-dir', codexClone])

  const { catchupSha } = addBehindCatchup(sc)
  // Push a matching tag onto remote (and create it in codexClone) after setup (Finding 5).
  git(sc.repo, 'push', '-q', 'origin', `${sc.head}:refs/tags/${sc.branch}`)
  git(codexClone, 'tag', sc.branch, sc.head)
  // Step 1 (Finding 5): fetch refs/heads/<branch> succeeds even with colliding tag, catch-up lands. Simulate separate codexClone fetch failing right after lane ff (Finding 4).
  const realGit = execFileSync('sh', ['-c', 'command -v git'], { env: baseEnv, encoding: 'utf8' }).trim()
  const failCodexFetch = join(tmp, 'fail-codex-fetch-git')
  mkdirSync(failCodexFetch, { recursive: true })
  writeFileSync(join(failCodexFetch, 'git'), `#!/bin/sh
if [ "$1" = "-C" ] && [ "$2" = "${codexClone}" ] && [ "$3" = "fetch" ]; then
  echo "simulated fetch failure" >&2
  exit 128
fi
exec "${realGit}" "$@"
`, { mode: 0o755 })
  expect(sc.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', codexClone, '--wait-seconds', '10', '--interval-seconds', '1'], { PATH: `${failCodexFetch}:${sc.env.PATH}` }), 2, 'terminal-blocker', 'failed codexRepoDir fetch stops blocked rather than reporting did not carry')
  assert.equal(git(sc.repo, 'rev-parse', 'HEAD'), catchupSha, 'lane branch already fast-forwarded despite tag collision')
  // Resume without failing git: even though lane.head === catchupSha, codexClone syncs cleanly, carries, and promotes.
  const synced = expect(sc.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', codexClone, '--wait-seconds', '10', '--interval-seconds', '1']), 20, 'handoff-complete', 'resumed sync of separate codexRepoDir carries and promotes')
  assert.equal(synced.outcome.head, catchupSha)
}
console.log('PASS: R2 Findings 4 and 5 sync checkouts idempotently and fetch refs/heads/<branch> despite tag collision')

// 22. R2 Finding 6 (Property E): checks-pending at gate returns waiting (11), while checks-failing keeps stopping (2).
{
  const pg = fixture()
  const pgClean = pg.result('collection-clean-stable-head')
  pg.edit((d) => {
    d.check_runs_by_head = { [pg.head]: [{ name: 'build', status: 'in_progress', conclusion: null }] }
  })
  const waitGate = expect(pg.drive(pgClean, ['--promote']), 11, 'waiting', 'checks-pending at gate returns waiting (11)')
  assert.equal(waitGate.outcome.next_action.kind, 'wait')
  assert.equal(waitGate.outcome.next_action.event, `CI checks on ${pg.head}`)
  assert.equal(pg.writeCount('ready'), 0)

  pg.edit((d) => {
    d.check_runs_by_head = { [pg.head]: [{ name: 'build', status: 'completed', conclusion: 'failure' }] }
  })
  expect(pg.drive(pgClean, ['--promote']), 2, 'terminal-blocker', 'failed required check at gate keeps stopping (2)')
}
console.log('PASS: R2 Finding 6 checks-pending reports waiting (11) while failed checks still stop (2)')
}

if (part === 'final') {
// ---------------------------------------------------------------------------
// #1921 challenge round 3 findings 1, 3, and 6
// ---------------------------------------------------------------------------

// 23. R3 Finding 1 (P1): clean behind-base result without adjudication & evidence stops with judgment (10) before catch-up; rerun with --adjudication completes; --adjudication is never ignored.
{
  const f1 = fixture()
  const f1Clean = f1.result('collection-clean-stable-head')
  const f1Adj = f1.adjudication(1, [])
  const { catchupSha } = addBehindCatchup(f1)

  const jStop = expect(f1.drive(f1Clean, ['--promote', '--wait-seconds', '10', '--interval-seconds', '1']), 10, 'judgment-needed', 'clean behind-base pass without adjudication stops judgment-needed before update-branch')
  assert.match(jStop.outcome.detail, /--adjudication/, 'judgment stop asks owner for --adjudication')
  assert.equal(f1.calls().filter((line) => line.includes('update-branch')).length, 0, 'no update-branch PUT sent before round adjudication')
  assert.equal(read(join(f1.dir, 'drive-handoff.json')).catchup, undefined, 'no catchup recorded before round adjudication')

  const caught = expect(f1.drive(f1Clean, ['--adjudication', f1Adj, '--promote', '--wait-seconds', '10', '--interval-seconds', '1']), 0, 'progress', 'rerun with --adjudication adjudicates, evidences, and catches up')
  assert.equal(caught.outcome.head, catchupSha)
  assert.equal(f1.writeCount('update-branch'), 1)
  assert.equal(f1.record().evidence_comments.length, 1, 'round-1 issue evidence posted on rerun')

  // Reject conflicting/stale --adjudication when resuming landed catch-up (never silently ignored).
  expect(f1.drive(f1Clean, ['--adjudication', f1.adjudication(1, ['fake-id']), '--promote', '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'conflicting --adjudication on landed-catchup resume is refused rather than silently ignored')

  const f1R2 = f1.result('collection-clean-stable-head', { round: 2, patch: (r) => JSON.parse(JSON.stringify(r).replaceAll(f1.head, catchupSha)) })
  expect(f1.drive(f1R2, ['--promote']), 20, 'handoff-complete', 'round-2 pass on caught-up head completes promotion after round-1 adjudication and evidence')

  // First --promote --adjudication FILE run on clean behind-base result works directly; --adjudication without --result refuses.
  const f1b = fixture()
  const f1bClean = f1b.result('collection-clean-stable-head')
  const f1bAdj = f1b.adjudication(1, [])
  addBehindCatchup(f1b)
  const noResultAdj = f1b.drive(null, ['--promote', '--adjudication', f1bAdj])
  assert.equal(noResultAdj.status, 2, '--adjudication without --result exits 2')
  assert.match(noResultAdj.stderr, /--adjudication requires --result/)
  expect(f1b.drive(f1bClean, ['--adjudication', f1bAdj, '--promote', '--wait-seconds', '10', '--interval-seconds', '1']), 0, 'progress', 'first --promote --adjudication run on clean behind-base result catches up directly')
  assert.equal(f1b.writeCount('update-branch'), 1)
  assert.equal(f1b.record().evidence_comments.length, 1)
}
console.log('PASS: R3 Finding 1 requires adjudication and evidence before catch-up and never ignores --adjudication')

// 24. R3 Finding 3 (P2): update-branch no-new-commits (result_head === requested_head) is never landed; next run re-reads live activity.
{
  const fn = fixture()
  const fnClean = fn.result('collection-clean-stable-head')
  const fnAdj = fn.adjudication(1, [])
  addBehindCatchup(fn)
  expect(fn.drive(fnClean, ['--adjudication', fnAdj, '--promote', '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_UB_MODE: 'no-new-commits' }), 14, 'terminal-blocker', 'no-new-commits answer stops stale instead of recording landed')
  const stateAfter = read(join(fn.dir, 'drive-handoff.json'))
  assert.notEqual(stateAfter.catchup?.status, 'landed', 'result_head === requested_head never recorded as landed')

  fn.edit((d) => {
    d.pr.baseRefOid = d.base_tip || d.pr.baseRefOid
    d.behind_by = 0
    ;(d.comments[fn.PR] = d.comments[fn.PR] || []).push({
      id: 301,
      body: 'new reviewer comment after no-new-commits',
      issue_url: `https://api.github.com/repos/example/repo/issues/${fn.PR}`,
      created_at: d.now, updated_at: d.now,
      user: { id: ACTOR + 1, login: 'reviewer', type: 'User' },
    })
  })
  expect(fn.drive(fnClean, ['--adjudication', fnAdj, '--promote']), 14, 'terminal-blocker', 're-run after no-new-commits re-reads live activity and stops stale on new comment')
  assert.equal(fn.writeCount('ready'), 0, 'PR must not promote when new comment arrived after no-new-commits')
}
console.log('PASS: R3 Finding 3 never records or resumes result_head === requested_head as landed')

// 25. R3 Finding 6 (P2): writeless refusal on --retry-catchup does not erase an earlier unresolved catch-up request.
{
  const rw6 = fixture({ policy: shipToml })
  const { stateFile } = setupCodexClean(rw6)
  rw6.sh(process.execPath, [writer, 'checker-cycle-receipt', '--owner-token', rw6.token, '--slate', rw6.slate, '--session', 'fixture', '--run-id', rw6.runId, '--state', stateFile, '--repo-dir', rw6.repo])
  addBehindCatchup(rw6)
  const ubCalls = () => rw6.calls().filter((line) => line.includes('update-branch')).length

  expect(rw6.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rw6.repo, '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_UB_MODE: 'fail' }), 2, 'terminal-blocker', 'initial update-branch failure leaves unresolved request')
  assert.equal(ubCalls(), 1)
  expect(rw6.drive(null, ['--promote', '--retry-catchup', '--codex-state', stateFile, '--codex-repo-dir', rw6.repo, '--wait-seconds', '10', '--interval-seconds', '1'], { STUB_UB_MODE: 'conflict' }), 2, 'terminal-blocker', 'writeless refusal on retried request stops blocked')
  assert.equal(ubCalls(), 2)

  const blockThird = expect(rw6.drive(null, ['--promote', '--codex-state', stateFile, '--codex-repo-dir', rw6.repo, '--wait-seconds', '10', '--interval-seconds', '1']), 2, 'terminal-blocker', 'subsequent run without --retry-catchup still blocks over earlier unresolved request')
  assert.match(blockThird.outcome.next_action.reason, /--retry-catchup/)
  assert.equal(ubCalls(), 2, 'no third PUT sent without --retry-catchup after writeless refusal of retry')
  assert.equal(rw6.writeCount('ready'), 0)
}
console.log('PASS: R3 Finding 6 preserves unresolved catch-up across writeless --retry-catchup refusal')

// ---------------------------------------------------------------------------
// #1405: Noncanonical planned run IDs through drive-handoff publication,
// replay, wrong destination, and unbound/stale-plan failure with no side effects.
// ---------------------------------------------------------------------------
{
  const completeFindings = (fx) => fx.result('collection-late-finding', { patch: (r) => {
    r.payload.unanswered_thread_roots = []
    Object.assign(r.payload.collection, { complete: true, incomplete: [] })
    return r
  } })

  // 26a. Synthetic noncanonical owned run (current lane) through judgment, publication interruption/adoption, and replay.
  const nc = fixture({ noncanonical: { runId: 'fx-158-r1', issueNum: 158, slateId: 'slate-fx-158' } })
  const ncFindings = completeFindings(nc)
  const ncAdj = ['--adjudication', nc.adjudication(1, read(ncFindings).payload.findings.map((finding) => finding.id))]
  expect(nc.drive(ncFindings), 10, 'judgment-needed', 'noncanonical run requests judgment')
  assert.deepEqual(nc.effects(), { ...NONE, receipts: 1 })
  expect(nc.drive(ncFindings, ncAdj, { STUB_GH_FAIL: 'before:comment' }), 2, 'terminal-blocker', 'noncanonical run interrupted before comment')
  assert.deepEqual(nc.effects(), { receipts: 1, adjudications: 1, comments: 0, markers: 0, edits: 0 })
  expect(nc.drive(ncFindings, ncAdj, { STUB_GH_FAIL: 'after:comment' }), 2, 'terminal-blocker', 'noncanonical run interrupted after comment')
  assert.deepEqual(nc.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 0, edits: 0 })
  expect(nc.drive(ncFindings, ncAdj), 0, 'progress', 'noncanonical run adopts comment on issue 158 and completes')
  assert.deepEqual(nc.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 })
  assert.equal(nc.github().comments[158].length, 1, 'evidence posted to bound issue 158')
  assert.ok(nc.github().comments[158][0].body.startsWith('<!-- dev-flow-v2-evidence: {"run_id":"fx-158-r1","stage":"integration","round":1,'))
  expect(nc.drive(ncFindings), 0, 'progress', 'noncanonical run replay without adjudication')
  expect(nc.drive(ncFindings, ncAdj), 0, 'progress', 'noncanonical run replay with adjudication')
  assert.deepEqual(nc.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 })

  // 26b. Synthetic noncanonical retained lane publishes and replays cleanly.
  const ncRet = fixture({ noncanonical: { runId: 'fx-158-r2', issueNum: 158, slateId: 'slate-fx-ret', retained: true } })
  const ncRetFindings = completeFindings(ncRet)
  const ncRetAdj = ['--adjudication', ncRet.adjudication(1, read(ncRetFindings).payload.findings.map((finding) => finding.id))]
  expect(ncRet.drive(ncRetFindings, ncRetAdj), 0, 'progress', 'noncanonical retained lane publishes and completes')
  assert.deepEqual(ncRet.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 })
  expect(ncRet.drive(ncRetFindings), 0, 'progress', 'noncanonical retained lane replays idempotently')
  assert.deepEqual(ncRet.effects(), { receipts: 1, adjudications: 1, comments: 1, markers: 1, edits: 1 })

  // 26c. Wrong destination (--repo) on noncanonical run refuses with ZERO side effects.
  const ncWrong = fixture({ noncanonical: { runId: 'fx-159-r1', issueNum: 159, slateId: 'slate-fx-wrong' } })
  const ncWrongFindings = completeFindings(ncWrong)
  const ncWrongAdj = ['--adjudication', ncWrong.adjudication(1, read(ncWrongFindings).payload.findings.map((finding) => finding.id))]
  const wrongDest = expect(ncWrong.drive(ncWrongFindings, ncWrongAdj, {}, { repoArg: 'example/other' }), 2, 'terminal-blocker', 'wrong destination repository refuses')
  assert.match(wrongDest.outcome.next_action.reason, /repository does not match/)
  assert.deepEqual(ncWrong.effects(), NONE, 'wrong destination must leave zero side effects')
  assert.equal(existsSync(join(ncWrong.dir, 'drive-handoff.json')), false, 'wrong destination writes no handoff state')

  // 26d. Unbound / stale-plan-only noncanonical run refuses with ZERO side effects.
  const ncStale = fixture({ noncanonical: { runId: 'fx-160-r1', issueNum: 160, slateId: 'slate-fx-stale', staleOnly: true } })
  const ncStaleFindings = completeFindings(ncStale)
  const ncStaleAdj = ['--adjudication', ncStale.adjudication(1, read(ncStaleFindings).payload.findings.map((finding) => finding.id))]
  const staleRes = expect(ncStale.drive(ncStaleFindings, ncStaleAdj), 2, 'terminal-blocker', 'stale-plan-only noncanonical run refuses')
  assert.match(staleRes.outcome.next_action.reason, /latest validated plan/)
  assert.deepEqual(ncStale.effects(), NONE, 'unbound/stale noncanonical run must leave zero side effects')
  assert.equal(existsSync(join(ncStale.dir, 'drive-handoff.json')), false, 'unbound/stale run writes no handoff state')
}
console.log('PASS: #1405 noncanonical owned current and retained lanes publish and replay through drive-handoff; wrong destination and stale/unbound runs fail with zero side effects')
}
JS
