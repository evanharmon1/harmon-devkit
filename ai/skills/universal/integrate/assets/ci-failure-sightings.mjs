// node ci-failure-sightings.mjs --repo OWNER/REPO --job ID [--days 14]
// One workflow, all branches, by run creation. Single-attempt green runs
// are skipped, so failures masked by a green workflow are outside this search.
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
  requireRead(timeout > 0 && report.requests + 1 <= limits.requests && (!log || report.logs + 1 <= limits.logs), 'search limit')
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

async function list(path, key) {
  const rows = new Map()
  let total
  for (let page = 1; ; page++) {
    const data = await read(`${path}&per_page=100&page=${page}`)
    total ??= data.total_count
    const batch = data[key]
    requireRead(Number.isSafeInteger(total) && total >= 0 && data.total_count === total &&
      (key !== 'workflow_runs' || total < 1000) && Array.isArray(batch) &&
      batch.length === Math.min(100, total - rows.size), `incomplete ${key} page ${page}`)
    for (const row of batch) {
      requireRead(validId(row.id) && !rows.has(row.id), `invalid or duplicate ${key} ID`)
      rows.set(row.id, row)
    }
    if (rows.size === total) return rows
  }
}

// Consume successful reads in input order before reporting any gap in the batch.
async function* batches(items, fetch) {
  for (let i = 0; i < items.length; i += 4) {
    const batch = items.slice(i, i + 4)
    const results = await Promise.allSettled(batch.map(fetch))
    for (const [index, result] of results.entries()) {
      if (result.status === 'fulfilled') yield [batch[index], result.value]
    }
    const gap = results.find(result => result.status === 'rejected')
    if (gap) throw gap.reason
  }
}

const stamp = /^\d{4}-\d\d-\d\dT[\d:.]+Z /
const clean = raw => stripVTControlCharacters(raw).replace(stamp, '').replace(/[\p{Cc}\p{Cf}\p{Z}]+/gu, ' ')
  .trim().replace(/^(?:(?:##\[error\]|::error(?: .*?)?::|[✗✘✖❌])\s*)+/, '')
const duration = /\b(?:(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?\s*(?:[munµ]?s|sec(?:onds?)?|min(?:utes?)?|hours?|[hm])|\d+:\d\d:\d\d(?:\.\d+)?)\b/gi
const normalize = line => clean(line)
  .replace(/(\/(?:tmp|_temp)\/)[^/\s]+/g, '$1<tmp>')
  .replace(/\b[0-9a-f]{7,40}\b/gi, id => /[a-f]/i.test(id) && /\d/.test(id) ? '<commit>' : id)
  .replace(duration, '<duration>')
const numeric = line => line.replace(/\d+(?:\.\d+)?/g, '#')
const display = line => line.slice(0, 300)

function subject(rows, job) {
  const [step, extra] = job.steps.filter(s => s.conclusion === 'failure')
  requireRead(step && !extra, 'expected one failed step')
  const from = Date.parse(step.started_at) - 1000, until = Date.parse(step.completed_at) + 1000
  const lines = rows.filter(row => {
    const time = Date.parse(row.match(stamp)?.[0].trim())
    return time >= from && time < until
  }).map(row => stripVTControlCharacters(row).replace(stamp, '').trim())
  const exit = lines.findLastIndex(line => /^##\[error\]Process completed with exit code \d+\.?$/i.test(line))
  if (exit >= 0) lines.length = exit
  const target = [...lines.join('\n').matchAll(/task: Failed to run task "([^"\n]+)"/g)].at(-1)?.[1]
  const stack = [], marked = new Set(), errors = new Set()
  let scoped, last
  for (const raw of lines) {
    const start = raw.match(/^(?:##\[group\]|::group::)(.+)/)?.[1]
    if (start) {
      stack.push(clean(start))
      if (stack.at(-1) === target) scoped ??= new Set()
      continue
    }
    if (/^(?:##\[endgroup\]|::endgroup::)/.test(raw)) { stack.pop(); continue }
    const line = normalize(raw)
    const diagnostic = line.replace(/^(?:(?:TEST |ASSERT |--- )?FAIL(?:ED)?:? |AssertionError: )/, '')
    if (!diagnostic || /^(?:process completed with |command )?exit(?:ed)?(?: with)?(?: status| code)? \d+\.?$/i.test(diagnostic)) continue
    last = line
    if (raw.startsWith('##[error]')) errors.add(line)
    if (diagnostic !== line || /^[✗✘✖❌]/.test(raw)) {
      marked.add(line)
      if (stack.includes(target)) scoped.add(line)
    }
  }
  const failures = scoped ?? marked
  report.test = display(clean(target ?? step.name ?? ''))
  requireRead(report.test && last, 'cannot name failed test or failure line')
  return failures.size ? [...failures] : errors.size ? [...errors] : [last]
}

async function search() {
  const string = { type: 'string' }
  const { values: { repo, job, days = '14' } } = parseArgs({ options: { repo: string, job: string, days: string } })
  requireRead(/^[\w-]+\/[\w.-]+$/.test(repo) && !/\/\.+$/.test(repo) && /^[1-9]\d*$/.test(job) &&
    validId(Number(job)) && /^(?:[1-9]|[12]\d|30)$/.test(days), 'expected --repo OWNER/REPO --job ID [--days 1..30]')
  report.repo = repo
  const current = await read(`jobs/${job}`)
  const end = Date.parse(current.completed_at)
  requireRead(current.id === Number(job) && validId(current.run_id) && current.conclusion === 'failure' &&
    validId(current.run_attempt) && Number.isFinite(end), 'invalid or non-failing subject')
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
  requireRead(runs.get(owner.id)?.run_attempt === owner.run_attempt, 'subject missing or changed')
  const candidates = new Map()
  const pending = [...runs.values()].filter(run => {
    requireRead(run.workflow_id === owner.workflow_id && validId(run.run_attempt) && run.head_sha &&
      Date.parse(run.created_at) >= Date.parse(from) && Date.parse(run.created_at) <= end, 'invalid run')
    return run.conclusion !== 'success' || run.run_attempt > 1 || run.id === owner.id
  })
  for await (const [run, jobs] of batches(pending, r => list(`runs/${r.id}/jobs?filter=all`, 'jobs'))) {
    const attempts = new Set()
    for (const j of jobs.values()) {
      requireRead(j.run_id === run.id && validId(j.run_attempt) && j.run_attempt <= run.run_attempt, 'invalid job')
      attempts.add(j.run_attempt)
      if (j.conclusion !== 'failure' || (run.id === owner.id && j.run_attempt === current.run_attempt)) continue
      const date = Date.parse(j.completed_at)
      requireRead(Number.isFinite(date) && j.name && !candidates.has(j.id), 'missing job evidence')
      if (date >= end) continue
      candidates.set(j.id, { run: run.id, job: j.id, name: display(clean(j.name)), attempt: j.run_attempt,
        branch: display(clean(run.head_branch || 'unknown')), date: j.completed_at, sha: run.head_sha })
    }
    if (run.conclusion === 'cancelled') attempts.add(run.run_attempt)
    if (jobs.size && run.status === 'completed') requireRead(attempts.size === run.run_attempt, `missing attempt of run ${run.id}`)
    if (run.id === owner.id) {
      const listed = jobs.get(current.id)
      requireRead(listed?.conclusion === 'failure' && listed.run_attempt === current.run_attempt &&
        listed.completed_at === current.completed_at && listed.head_sha === current.head_sha, 'subject job missing or changed')
    }
  }

  const earlier = [...candidates.values()].sort((a, b) => a.date.localeCompare(b.date))
  for await (const [evidence, rows] of batches(earlier, j => read(`jobs/${j.job}/logs`, true))) {
    const found = new Set()
    for (const raw of rows) {
      const line = normalize(raw)
      for (const [key, result] of shapes.get(numeric(line)) ?? []) {
        if (key === line) found.add(result)
        else if (!result.ambiguous.length) result.ambiguous.push({ ...evidence, line: display(line) })
      }
    }
    for (const result of found) result.matches.push(evidence)
  }
  requireRead(performance.now() < deadline, 'search timed out')
}

await search().catch(error => { report.reason = display(clean(error.message)) || 'incomplete search' })
for (const result of report.failures) {
  result.status = result.matches.length ? 'seen-before'
    : report.reason || result.ambiguous.length ? 'could-not-tell' : 'first-sighting'
}
if (report.failures.some(r => r.ambiguous.length)) report.reason ??= 'lines differ only in numbers'
const seen = report.failures.some(r => r.matches.length)
if (seen && report.reason) report.reason = display(`sighting list may be incomplete: ${report.reason}`)
process.exitCode = seen ? 1 : report.reason ? 2 : 0
report.status = ['first-sighting', 'seen-before', 'could-not-tell'][process.exitCode]
console.log(JSON.stringify(report))
