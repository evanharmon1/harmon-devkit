#!/usr/bin/env bash
# Offline tests for overlap-preview.mjs: the real command, with a fake gh serving
# fixtures/overlap-preview/github.json. UPDATE_SNAPSHOTS=1 rewrites the snapshots.
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
node --input-type=module - "$asset_dir" <<'NODE'
import assert from 'node:assert/strict'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { delimiter, dirname, join } from 'node:path'
import { spawnSync } from 'node:child_process'

const assets = process.argv[2]
const fixtures = join(assets, 'fixtures/overlap-preview')
const scratch = mkdtempSync(join(tmpdir(), 'overlap-preview-'))
const pass = (message) => console.log(`PASS: ${message}`)

// The fake answers only the exact read-only request shape, so any write request fails the run.
mkdirSync(join(scratch, 'bin'))
writeFileSync(join(scratch, 'bin/gh'), `#!/usr/bin/env node
const fs = require('node:fs')
const args = process.argv.slice(2)
fs.appendFileSync(process.env.GH_LOG, JSON.stringify(args) + '\\n')
if (JSON.stringify(args.slice(0, 5)) !== JSON.stringify(['api', '--hostname', 'github.com', '--method', 'GET'])) process.exit(99)
const endpoint = args[5], extra = args.slice(6).join(' ')
if (process.env.GH_FAIL && endpoint.includes(process.env.GH_FAIL)) { console.error('gh: HTTP 502'); process.exit(1) }
const { tree, issues } = JSON.parse(fs.readFileSync(process.env.GH_DATA))
const issue = (number) => {
  const { repo = 'example/repo', state = 'open', labels = [], title, body } = issues[number]
  return { number: Number(number), title, state, labels: labels.map((name) => ({ name })),
    html_url: 'https://github.com/' + repo + '/issues/' + number, repository_url: 'https://api.github.com/repos/' + repo,
    ...(process.env.GH_NO_BODY ? {} : { body }) }
}
const reply = (value, flags = '') => { if (extra !== flags) process.exit(98); console.log(JSON.stringify(value)) }
let match
if (/\\/git\\/trees\\/HEAD\\?recursive=1$/.test(endpoint)) {
  const parents = [...new Set(tree.flatMap((path) => path.split('/').slice(0, -1).map((_, i, all) => all.slice(0, i + 1).join('/'))))]
  reply({ truncated: Boolean(process.env.GH_TRUNCATED), tree: [...parents.map((path) => ({ path, type: 'tree' })), ...tree.map((path) => ({ path, type: 'blob' }))] })
} else if ((match = /\\/issues\\/(\\d+)\\/dependencies\\/blocked_by\\?per_page=100$/.exec(endpoint))) {
  const edges = (issues[match[1]].blocked_by || []).map(([repo, number, state]) => ({ number, state, html_url: 'https://github.com/' + repo + '/issues/' + number }))
  reply([edges.slice(0, 1), edges.slice(1)], '--paginate --slurp') // edges on a later page must count
} else if ((match = /\\/issues\\/(\\d+)$/.exec(endpoint))) reply(issue(match[1]))
else process.exit(97)
`, { mode: 0o755 })

let runs = 0
function run(args, extra = {}) {
  // Each run gets its own empty working, home and temporary directory.
  const base = join(scratch, `run-${runs += 1}`), log = `${base}.log`
  for (const name of ['cwd', 'home', 'tmp']) mkdirSync(join(base, name), { recursive: true })
  const result = spawnSync(process.execPath, [join(assets, 'overlap-preview.mjs'), ...args], {
    cwd: join(base, 'cwd'), encoding: 'utf8',
    env: { PATH: [join(scratch, 'bin'), dirname(process.execPath), process.env.PATH].join(delimiter),
      HOME: join(base, 'home'), TMPDIR: join(base, 'tmp'), GH_LOG: log, GH_DATA: join(fixtures, 'github.json'), ...extra },
  })
  for (const name of ['cwd', 'home', 'tmp']) assert.deepEqual(readdirSync(join(base, name)), [], `the command left a file in ${name}`)
  const calls = existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line)) : []
  for (const call of calls) assert.deepEqual(call.slice(0, 5), ['api', '--hostname', 'github.com', '--method', 'GET'])
  return { ...result, calls }
}
function preview(issues) {
  const result = run(['--repo', 'example/repo', '--issues', issues])
  assert.equal(result.status, 0, result.stderr)
  const text = result.stdout
  const block = /\n```diff\n([\s\S]*)\n```\n$/.exec(text)
  assert.ok(block, 'the output ends with one diff block')
  assert.equal(text.match(/```/g).length, 2, 'only the schedule opens or closes a fence')
  const schedule = block[1].split('\n')
  const count = /^! useful parallel lanes now: (\d+)$/.exec(schedule.at(-1))
  assert.ok(count, 'the schedule ends with the lane count')
  for (const line of schedule.slice(0, -1)) assert.match(line, /^(\+ .* can start|- .*(waits on|files unknown).*)$/)
  assert.equal(schedule.filter((line) => line.startsWith('+')).length, Number(count[1]), 'the count is the startable lines')
  const table = text.split('\n').filter((line) => line.startsWith('|'))
  const cells = table.map((line) => line.split('|').slice(1, -1).map((value) => value.trim()))
  for (const row of cells) assert.equal(row.length, cells[0].length, 'every table row has the same number of cells')
  for (const row of cells.slice(2)) for (const value of row.slice(1)) assert.match(value, /^(·|\?|🟩|🟨 \d+|🟥 \d+)$/u)
  assert.deepEqual([...new Set(text.match(/[🟥🟧🟨🟩🟦🟪🟫⬛⬜]/gu) ?? [])].sort(), ['🟥', '🟨', '🟩'].sort(), 'only the three overlap squares')
  assert.match(text, /^🟩 no shared file · 🟨 .* · 🟥 .*region not stated · .*\?: files unknown$/mu)
  return { text, schedule, table, count: Number(count[1]),
    cell: (left, right) => cells.slice(2).find((row) => row[0].startsWith(`${left} `))[cells[0].indexOf(right)],
    lines: (name) => schedule.filter((line) => line.split(/\s+/)[1] === name) }
}
function snapshot(name, text) {
  const file = join(fixtures, `${name}.snap.txt`)
  if (process.env.UPDATE_SNAPSHOTS === '1') writeFileSync(file, text)
  assert.equal(text, readFileSync(file, 'utf8'), `output drifted from ${name}.snap.txt`)
}

try {
  const none = preview('1,2,3')
  snapshot('no-overlap', none.text)
  assert.equal(none.count, 3)
  pass('no overlap: every issue can start')

  const chain = preview('11,12,13')
  snapshot('chain', chain.text)
  assert.equal(chain.cell('#11', '#12'), '🟥 2')
  assert.equal(chain.cell('#12', '#13'), '🟥 1')
  assert.equal(chain.cell('#11', '#13'), '🟩')
  // #12 waits on both of its neighbours, including the one listed after it.
  assert.deepEqual(chain.schedule, ['+ #11 ━━━━━━▶ can start',
    '- #12 ━┛ waits on #11: src/record.mjs, tests/record-check.sh', '-     ━┛ waits on #13: src/watch.mjs',
    '+ #13 ━━━━━━▶ can start', '! useful parallel lanes now: 2'])
  assert.equal(preview('12,11,13').count, 1, 'the listed order decides, not the largest independent set')
  assert.match(chain.text, /taken in the listed order/)
  pass('chain: waiting lines name every started issue and the shared files, in listed order')

  const unknown = preview('1,21,22,23')
  snapshot('unknown', unknown.text)
  for (const name of ['#21', '#22', '#23']) {
    assert.equal(unknown.cell('#1', name), '?')
    assert.equal(unknown.cell(name, '#1'), '?')
    assert.deepEqual(unknown.lines(name), [`- ${name} ━┛ files unknown`])
  }
  assert.equal(unknown.count, 1)
  assert.equal(preview('21').count, 0, 'an unknown issue alone still cannot start')
  pass('unknown: no Surface section, no path in it, or an empty body is never free and never counted')

  const blocked = preview('31,2')
  assert.deepEqual(blocked.lines('#31'), ['- #31 ━┛ waits on #90 (open blocker)'])
  assert.match(blocked.text, /^- {5}━┛ waits on other\/project#7 \(open blocker\)$/m)
  assert.doesNotMatch(blocked.text, /#91/)
  // #31 cannot start, so it holds no file against #2 although both name src/tier.mjs.
  assert.equal(blocked.cell('#31', '#2'), '🟥 1')
  assert.equal(blocked.count, 1)
  assert.match(blocked.text, /not a `Blocked by:` line/)
  pass('open blockers, in and outside the repository, make an issue wait; closed ones do not')

  const sections = preview('41,42,43,44,45,46,47')
  assert.equal(sections.cell('#41', '#42'), '🟨 1')
  assert.equal(sections.cell('#41', '#43'), '🟥 1', 'same section')
  assert.equal(sections.cell('#41', '#44'), '🟥 1', 'section described without a § mark is not stated')
  assert.equal(sections.cell('#45', '#46'), '🟥 1', 'a shared test is red whatever its sections')
  assert.equal(sections.cell('#41', '#47'), '🟥 1', 'a § not directly after the path leaves the region unstated')
  assert.match(sections.lines('#42')[0], /^- #42 ━┛ waits on #41: docs\/guide\.md$/, 'yellow waits like red')
  pass('yellow only for two different stated sections; same, unstated and test files are red')

  const hostile = preview('51,1')
  const row = hostile.table.at(-2)
  assert.ok(row.startsWith("| #51 `x ¦ y 'z' ''' - #1 evil @maintainer Clos"), row)
  assert.match(row, /… \+\d+` \|/)
  assert.equal(row.match(/`/g).length, 2, 'the title is one closed code span')
  assert.doesNotMatch(hostile.text, /[\u202a-\u202e\u2066-\u2069\r\0]/)
  assert.equal(hostile.schedule.length, 3)
  assert.deepEqual(hostile.lines('#1'), ['- #1  ━┛ waits on #51: src/lock.mjs'])
  pass('a hostile title or path cannot break the table, close the block or add a schedule line')

  const paths = preview('61,62,63,64,65,66')
  assert.equal(paths.cell('#61', '#62'), '🟥 1', 'a directory covers what is beneath it; a unique suffix resolves')
  assert.equal(paths.cell('#63', '#64'), '🟥 1', 'two issues naming the same new file share it')
  assert.equal(paths.cell('#64', '#66'), '🟩', 'a link is not a path')
  assert.equal(paths.cell('#65', '#66'), '🟩')
  assert.match(paths.text, /^- #63: not matched to one tracked file: `src\/new-thing\.mjs`; Surface entries without a path: 1$/m)
  assert.match(paths.text, /^- #65: not matched to one tracked file: `index\.mjs`$/m)
  assert.match(paths.lines('#66')[0], /waits on #61: src\/lock\.mjs, …\/one\/index\.mjs, src\/record\.mjs and 2 more$/)
  pass('directories, globs, suffixes, planned files, ambiguous names and long lists')

  const across = preview('1,https://github.com/other/project/issues/71,81,82')
  assert.equal(across.cell('#1', 'other/project#71'), '🟩')
  assert.equal(across.count, 2)
  assert.match(across.text, /^Not shown: 2 closed, `human` or `umbrella`\.$/m)
  const empty = run(['--repo', 'example/repo', '--issues', '81'])
  assert.equal(empty.status, 0, empty.stderr)
  assert.match(empty.stdout, /No open issues to compare\.[\s\S]*! useful parallel lanes now: 0\n```\n$/)
  pass('issues in different repositories never share a file; closed and human issues are left out')

  const failures = { 'issue read': { GH_FAIL: 'issues/12' }, 'blocked-by read': { GH_FAIL: '13/dependencies' },
    'tree read': { GH_FAIL: 'git/trees' }, 'truncated tree': { GH_TRUNCATED: '1' }, 'missing body': { GH_NO_BODY: '1' } }
  for (const [name, env] of Object.entries(failures)) {
    const failed = run(['--repo', 'example/repo', '--issues', '11,12,13'], env)
    assert.equal(failed.status, 1, name)
    assert.equal(failed.stdout, '', `${name} printed a preview`)
    assert.match(failed.stderr, /^overlap-preview: \S/, name)
  }
  for (const args of [[], ['--repo', 'example/repo'], ['--repo', 'example/repo', '--issues', '0'], ['--repo', 'example/repo', '--write', 'x']]) {
    const usage = run(args)
    assert.equal(usage.status, 2, args.join(' '))
    assert.equal(usage.stdout, '')
    assert.equal(usage.calls.length, 0, 'a usage error reads nothing')
  }
  pass('any failed or incomplete read prints no preview; usage errors read nothing')
  pass(`${runs} runs made GET requests only and left no file behind`)

  const skill = readFileSync(join(assets, '../SKILL.md'), 'utf8')
  const passage = skill.split(/\n\s*\n/).filter((paragraph) => paragraph.includes('**Overlap preview.**'))
  assert.equal(passage.length, 1, 'the skill has one overlap preview passage')
  const words = passage[0].replace(/\s+/g, ' ')
  assert.match(words, /[Bb]efore asking the operator for a lane count/)
  assert.match(words, /assets\/overlap-preview\.mjs/)
  assert.match(words, /dispatch-time overlap checks still govern/)
  pass('the orchestrate skill shows the preview before asking for a lane count')
} finally { rmSync(scratch, { recursive: true, force: true }) }
NODE
