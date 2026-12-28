// node ci-failure-sightings.mjs --repo OWNER/REPO --job ID [--days 14]
// One workflow, all branches, by run creation. Single-attempt green runs
// are skipped, so failures masked by a green workflow are outside this search.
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
function requireRead(ok, reason) {
  if (!ok) throw new Error(reason)
}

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
  .trim().replace(/^(?:##\[error\]|::error(?: [^:]*)?::|[✗✘✖❌])\s*/, '')
const duration = /\b(?:(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?\s*(?:[munµ]?s|sec(?:onds?)?|min(?:utes?)?|hours?|[hm])|\d+:\d\d:\d\d(?:\.\d+)?)\b/gi
const normalize = line => clean(line)
  .replace(/(\/[^\s/]*)\.[a-z0-9]{6,}(?=\/|\s|$|['":,)])/gi, '$1.<tmp>')
  .replace(/\b[0-9a-f]{7,40}\b/gi, id => /[a-f]/i.test(id) && /\d/.test(id) ? '<commit>' : id)
  .replace(duration, '<duration>').replace(/\b\d+(?:\.\d+)?\s*(?:[kmgt]?i?b|bytes?)\b/gi, '<size>')
  .replace(/\b\d+(?:\.\d+)?\s*(?:lines?\b|%)/gi, unit => unit.endsWith('%') ? '#%' : '# lines')
const numeric = line => line.replace(/\d+(?:\.\d+)?/g, '#')
const display = line => line.slice(0, 300)

function subject(rows, job) {
  const steps = job.steps.filter(s => s.conclusion === 'failure')
  requireRead(steps.length === 1, 'expected one failed step')
  const [step] = steps
  const from = Date.parse(step.started_at) - 1000, until = Date.parse(step.completed_at) + 1000
  const lines = rows.filter(row => {
    const time = Date.parse(row.match(stamp)?.[0].trim())
    return time >= from && time < until
  }).map(raw => ({ raw, line: clean(raw) }))
  const targets = new Set(), groups = new Map()
  let group
  for (const { raw, line } of lines) {
    const start = line.match(/^(?:##\[group\]|::group::)(.+)/)?.[1]
    if (start) {
      group = start
      if (!groups.has(group)) groups.set(group, [])
    }
    if (/^(?:##\[endgroup\]|::endgroup::)/.test(line)) group = undefined
    const leaf = [...line.matchAll(/task: Failed to run task "([^"]+)"/g)].at(-1)
    if (leaf) targets.add(leaf[1])
    if (group) groups.get(group).push(raw)
  }
  requireRead(targets.size <= 1, 'ambiguous failed target')
  const [target] = targets
  const section = groups.has(target) && new Set(groups.get(target))
  const failures = new Set(), errors = new Set()
  for (const { raw } of lines) {
    const marked = stripVTControlCharacters(raw).replace(stamp, '').trim()
    const error = marked.startsWith('##[error]')
    if (!error && section && !section.has(raw)) continue
    const line = normalize(raw)
    const diagnostic = line.replace(/^(?:(?:TEST |ASSERT |--- )?FAIL(?:ED)?:? |AssertionError: )/, '')
    if (!diagnostic || /^(?:process completed with |command )?exit(?:ed)?(?: with)?(?: status| code)? \d+\.?$/i.test(diagnostic)) continue
    if (error) errors.add(line)
    if ((!section || section.has(raw)) && (diagnostic !== line || /^[✗✘✖❌]/.test(marked))) failures.add(line)
  }
  const name = clean(target ?? step.name ?? '')
  requireRead(name && (failures.size || errors.size), 'cannot name failed test or failure line')
  report.test = display(name)
  return [...(failures.size ? failures : errors)]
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
  const keys = subject(await read(`jobs/${job}/logs`, true), current)
  report.failures = keys.map(line => ({ line: display(line), matches: [], ambiguous: [] }))
  const exact = new Map(keys.map((line, i) => [line, report.failures[i]]))
  const shapes = new Map()
  for (const [line, result] of exact) {
    const shape = numeric(line)
    if (!shapes.has(shape)) shapes.set(shape, [])
    shapes.get(shape).push(result)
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
      requireRead(Number.isFinite(date) && j.name && run.head_branch && !candidates.has(j.id), 'missing job evidence')
      if (date >= end) continue
      candidates.set(j.id, { run: run.id, job: j.id, name: display(clean(j.name)), attempt: j.run_attempt,
        branch: display(clean(run.head_branch)), date: j.completed_at, sha: run.head_sha })
    }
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
      for (const result of shapes.get(numeric(line)) ?? []) {
        if (result === exact.get(line)) found.add(result)
        else if (!result.ambiguous.length) result.ambiguous.push({ ...evidence, line: display(line) })
      }
    }
    for (const result of found) result.matches.push(evidence)
  }
  requireRead(performance.now() < deadline, 'search timed out')
}

try {
  await search()
} catch (error) {
  report.reason = display(clean(error.message)) || 'incomplete search'
}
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
