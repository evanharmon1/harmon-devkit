// node ci-failure-sightings.mjs --repo OWNER/REPO --job ID [--days 14]
// Exit 0 for a first sighting, 1 for a repeat, 2 if the search cannot tell.
// One workflow, all branches, by run creation. Skips single-attempt green runs
// and failures in cancelled jobs with a different name from the subject.
// Outside agent mode, log reads require gh api with --allow-escape-sequences.
import { ok as requireRead } from 'node:assert'
import { execFile } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { parseArgs, promisify, stripVTControlCharacters } from 'node:util'

const execute = promisify(execFile)
const wrapper = fileURLToPath(new URL('./gh-ro.sh', import.meta.url))
const agent = process.env.FOREMAN_DEVCONTAINER === 'agent'
const MiB = 1024 * 1024
const limits = { requests: 300, logs: 150, perLog: 4 * MiB, total: 32 * MiB, searchMs: 180_000, callMs: 15_000 }
const deadline = performance.now() + limits.searchMs
const report = { requests: 0, logs: 0, bytes: 0, failures: [] }
const validId = n => Number.isSafeInteger(n) && n > 0

async function read(path, log = false) {
  const endpoint = `repos/${report.repo}/actions/${path}`
  const [cmd, ...args] = agent ? ['/usr/local/bin/gh-api-read']
    : log ? ['gh', 'api', '--method', 'GET', '--allow-escape-sequences'] : [wrapper]
  const timeout = Math.min(limits.callMs, Math.floor(deadline - performance.now()))
  requireRead(timeout > 0 && report.requests + 1 <= limits.requests, 'request or time limit')
  requireRead(!log || (report.logs + 1 <= limits.logs && report.bytes < limits.total), 'log count or byte limit')
  report.requests++
  if (log) report.logs++
  try {
    const maxBuffer = log ? limits.perLog : 16 * MiB
    const pending = execute(cmd, [...args, endpoint], { timeout, maxBuffer, killSignal: 'SIGKILL', encoding: 'buffer' })
    if (log) pending.child.stdout.on('data', chunk => {
      report.bytes += chunk.length
      if (report.bytes >= limits.total) pending.child.kill('SIGKILL')
    })
    const { stdout } = await pending
    const text = new TextDecoder('utf-8', { fatal: true }).decode(stdout).replaceAll('\uFEFF', '')
    if (!log) return JSON.parse(text)
    if (stdout.length < maxBuffer && report.bytes < limits.total && stamp.test(text) && text.endsWith('\n')) return text.split('\n')
  } catch { /* Never echo child diagnostics, raw logs or signed redirects. */ }
  throw new Error(`unreadable, incomplete or over limit: ${path}`)
}

const gaps = new Set()
function check(ok, reason) {
  if (!ok) gaps.add(display(clean(reason)))
  return ok
}
const available = () => check(report.requests < limits.requests && performance.now() < deadline, 'request or time limit')

async function list(path, key) {
  const rows = new Map()
  let total, pages = 2 // If page one fails, the next page can still supply the total.
  for (let page = 1; page <= pages && available(); page++) {
    const url = `${path}&per_page=100&page=${page}`
    const data = await read(url).catch(() => null)
    if (!check(Number.isSafeInteger(data?.total_count) && data.total_count >= 0, `missing page: ${url}`)) continue
    total ??= data.total_count
    pages = Math.ceil(Math.min(total, key === 'workflow_runs' ? 1000 : Infinity) / 100)
    const batch = data[key]
    check(data.total_count === total && (key !== 'workflow_runs' || total < 1000) &&
      batch?.length === Math.min(100, total - 100 * (page - 1)), `incomplete page: ${url}`)
    if (!check(Array.isArray(batch), `invalid page: ${url}`)) continue
    for (const row of batch) {
      if (check(validId(row?.id) && !rows.has(row.id), `invalid or duplicate ID: ${url}`)) rows.set(row.id, row)
    }
  }
  return rows
}

// A failed read cannot invalidate evidence from another page, run or log.
async function* batches(items, fetch) {
  for (let i = 0; i < items.length && available(); i += 4) {
    const batch = items.slice(i, i + 4)
    const results = await Promise.allSettled(batch.map(fetch))
    for (const [index, result] of results.entries()) {
      if (result.status === 'fulfilled') yield [batch[index], result.value]
      else gaps.add(result.reason.message)
    }
  }
}

const stamp = /^(?:\d{4}-\d\d-\d\dT[\d:.]+Z +)+/
const prefix = /^(?:(?:##\[error\]|::error(?: .*?)?::|[✗✘✖❌])\s*)+/
const plain = raw => stripVTControlCharacters(raw).replace(stamp, '').replace(/[\p{Cc}\p{Cf}\p{Z}]+/gu, ' ').trim()
const clean = raw => plain(raw).replace(prefix, '')
const duration = /\b(?:(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?\s*(?:[munµ]?s|sec(?:onds?)?|min(?:utes?)?|hours?|[hm])|\d+:\d\d:\d\d(?:\.\d+)?)\b/gi
const normalize = line => clean(line)
  .replace(/(\/(?:tmp|_temp)\/)([^/\s]+\/)*([^/\s]+)/g, (_, root, dir, tail) => root + '<tmp>' + (dir ? '/' + tail : ''))
  .replace(/\b[0-9a-f]{7,64}\b/gi, id => /[a-f]/i.test(id) && /\d/.test(id) ? '<commit>' : id)
  .replace(duration, '<duration>')
const numeric = line => line.replace(/\d+(?:\.\d+)?/g, '#')
const display = line => line.slice(0, 300)

function subject(rows, job) {
  const [step, extra] = job.steps.filter(s => s.conclusion === 'failure')
  requireRead(step && !extra, 'expected one failed step')
  const from = Date.parse(step.started_at) - 1000, until = Date.parse(step.completed_at) + 1000
  const lines = rows.filter(row => {
    const time = Date.parse(row.match(stamp)?.[0].split(' ', 1)[0])
    return time >= from && time < until
  }).map(plain)
  const exit = lines.findLastIndex(line => /^##\[error\]Process completed with exit code \d+\.?$/i.test(line))
  if (exit >= 0) lines.length = exit
  const target = [...lines.join('\n').matchAll(/task: Failed to run task "([^"\n]+)"/g)].at(-1)?.[1]
  const stack = [], whole = [], scoped = []
  for (const raw of lines) {
    const start = raw.match(/^(?:##\[group\]|::group::)(.+)/)?.[1]
    if (start) stack.push(clean(start))
    else if (/^(?:##\[endgroup\]|::endgroup::)/.test(raw)) stack.pop()
    else {
      whole.push(raw)
      if (stack.includes(target)) scoped.push(raw)
    }
  }
  report.test = display(clean(target ?? step.name ?? ''))
  for (const part of [scoped, whole]) {
    const marked = new Set(), errors = new Set()
    let last
    for (const raw of part) {
      const line = normalize(raw), mark = raw.match(prefix)?.[0]
      if (/^FAILED \((?:failures|errors)=\d+(?:, [^()]*)?\)$/.test(line)) continue
      const diagnostic = line.replace(/^(?:TEST |ASSERT |--- )?FAIL(?:ED)?:? /, '')
      if (!diagnostic || /^task: .*\bexit status \d+/.test(diagnostic) ||
        /^(?:process completed with |command )?exit(?:ed)?(?: with)?(?: status| code)? \d+\.?$/i.test(diagnostic)) continue
      last = line
      if (diagnostic !== line || /^(?:AssertionError\b|ERROR: test_)/.test(line) || /[✗✘✖❌]/.test(mark)) marked.add(line)
      else if (mark) errors.add(line)
    }
    if (report.test && last) return marked.size ? [...marked] : errors.size ? [...errors] : [last]
  }
  throw new Error('cannot name failed test or failure line')
}

async function search() {
  const string = { type: 'string' }
  const { values: { repo, job, days = '14' } } = parseArgs({ options: { repo: string, job: string, days: string } })
  requireRead(/^[\w-]+\/[\w.-]+$/.test(repo) && !/\/\.+$/.test(repo) && /^[1-9]\d*$/.test(job) &&
    validId(Number(job)) && /^(?:[1-9]|[12]\d|30)$/.test(days), 'expected --repo OWNER/REPO --job ID [--days 1..30]')
  report.repo = repo
  const current = await read(`jobs/${job}`)
  requireRead(current.conclusion !== 'timed_out', 'timed out, no failure line')
  const end = Date.parse(current.completed_at)
  requireRead(current.id === Number(job) && validId(current.run_id) && current.conclusion === 'failure' &&
    validId(current.run_attempt) && Number.isFinite(end) && typeof current.name === 'string' && current.name, 'invalid or non-failing subject')
  const owner = await read(`runs/${current.run_id}`)
  requireRead(owner.id === current.run_id && validId(owner.workflow_id) && owner.run_attempt === current.run_attempt &&
    current.head_sha && current.head_sha === owner.head_sha, 'stale or inconsistent subject attempt')
  const from = new Date(end - Number(days) * 86400000).toISOString()
  Object.assign(report, { job: current.id, workflow: owner.workflow_id, from, until: current.completed_at })
  const shapes = new Map()
  for (const line of subject(await read(`jobs/${job}/logs`, true), current)) {
    const result = { line: display(line), matches: [], ambiguous: [] }
    report.failures.push(result)
    const shape = numeric(line)
    if (!shapes.has(shape)) shapes.set(shape, new Map())
    shapes.get(shape).set(line, result)
  }

  const period = encodeURIComponent(`${from.slice(0, 19)}Z..${current.completed_at}`)
  const runs = await list(`workflows/${owner.workflow_id}/runs?created=${period}`, 'workflow_runs')
  check(runs.get(owner.id)?.run_attempt === owner.run_attempt, 'subject missing or changed')
  const candidates = new Map()
  const sameName = j => j.name === current.name
  const pending = [...runs.values()].filter(run => check(run.workflow_id === owner.workflow_id &&
    validId(run.run_attempt) && run.head_sha && Date.parse(run.created_at) >= Date.parse(from) &&
    Date.parse(run.created_at) <= end, `invalid run ${run.id}`) &&
    (run.conclusion !== 'success' || run.run_attempt > 1 || run.id === owner.id))
  for await (const [run, jobs] of batches(pending, r => list(`runs/${r.id}/jobs?filter=all`, 'jobs'))) {
    for (const j of jobs.values()) {
      if (!check(j.run_id === run.id && validId(j.run_attempt) && j.run_attempt <= run.run_attempt, `invalid job ${j.id}`)) continue
      if (run.id === owner.id && j.run_attempt === current.run_attempt) continue
      const interrupted = j.conclusion === 'timed_out' || (j.conclusion === 'cancelled' && sameName(j))
      if (j.conclusion !== 'failure' && !(interrupted && j.steps?.length)) continue
      const date = Date.parse(j.completed_at)
      if (!check(Number.isFinite(date) && typeof j.name === 'string' && j.name && !candidates.has(j.id), `missing evidence for job ${j.id}`)) continue
      if (date >= end) continue
      candidates.set(j.id, { run: run.id, job: j.id, name: j.name, attempt: j.run_attempt,
        branch: display(clean(typeof run.head_branch === 'string' && run.head_branch || 'unknown')), date: j.completed_at, sha: run.head_sha })
    }
    if (run.id === owner.id) {
      const listed = jobs.get(current.id)
      check(listed?.conclusion === 'failure' && listed.run_attempt === current.run_attempt &&
        listed.completed_at === current.completed_at && listed.head_sha === current.head_sha, 'subject job missing or changed')
    }
  }

  const earlier = [...candidates.values()].sort((a, b) => sameName(b) - sameName(a) || b.date.localeCompare(a.date))
  for await (const [evidence, rows] of batches(earlier, j => read(`jobs/${j.job}/logs`, true))) {
    evidence.name = display(clean(evidence.name))
    const found = new Set()
    for (const raw of rows) {
      const line = normalize(raw)
      for (const [key, result] of shapes.get(numeric(line)) ?? []) {
        if (key === line && !line.endsWith(':')) found.add(result)
        else if (!result.ambiguous.length) result.ambiguous.push({ ...evidence, line: display(line) })
      }
    }
    for (const result of found) result.matches.push(evidence)
  }
  check(performance.now() < deadline, 'search timed out')
}

await search().catch(error => gaps.add(display(clean(error.message)) || 'incomplete search'))
for (const result of report.failures) {
  result.status = result.matches.length ? 'seen-before'
    : gaps.size || result.ambiguous.length ? 'could-not-tell' : 'first-sighting'
}
if (report.failures.some(r => r.ambiguous.length)) gaps.add('ambiguous match (only numbers differ or the line ends in a colon)')
const seen = report.failures.some(r => r.matches.length)
report.gaps = [...gaps].sort()
if (gaps.size) report.reason = display((seen ? 'sighting list may be incomplete: ' : '') + report.gaps.join(', '))
process.exitCode = seen ? 1 : report.reason ? 2 : 0
report.status = ['first-sighting', 'seen-before', 'could-not-tell'][process.exitCode]
console.log(JSON.stringify(report))
