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
let failed = 0
// Every check runs, so one failure does not hide the others.
function check(name, body) {
  try { body(); console.log(`PASS: ${name}`) } catch (error) { failed += 1; console.log(`FAIL: ${name}: ${error.message}`) }
}

// The fake answers only the exact read-only request shape, so any write request fails the run.
mkdirSync(join(scratch, 'bin'))
writeFileSync(join(scratch, 'bin/gh'), `#!/usr/bin/env node
const fs = require('node:fs')
const args = process.argv.slice(2)
fs.appendFileSync(process.env.GH_LOG, JSON.stringify(args) + '\\n')
if (JSON.stringify(args.slice(0, 5)) !== JSON.stringify(['api', '--hostname', 'github.com', '--method', 'GET'])) process.exit(99)
const endpoint = args[5], extra = args.slice(6).join(' ')
if (process.env.GH_FAIL && endpoint.includes(process.env.GH_FAIL)) { console.error('gh: HTTP 502'); process.exit(1) }
const { tree, issues, milestones, sub_issues } = JSON.parse(fs.readFileSync(process.env.GH_DATA))
const issue = (number) => {
  const { repo = 'example/repo', state = 'open', labels = [], title, body } = issues[number]
  return { number: Number(number), title, state, labels: labels.map((name) => ({ name })),
    html_url: 'https://github.com/' + repo + '/issues/' + number, repository_url: 'https://api.github.com/repos/' + repo,
    ...(process.env.GH_NO_BODY ? {} : { body }) }
}
const reply = (value, flags = '') => { if (extra !== flags) process.exit(98); console.log(JSON.stringify(value)) }
const pages = (value) => reply(value, '--paginate --slurp')
let match
if (/\\/git\\/trees\\/HEAD\\?recursive=1$/.test(endpoint)) {
  const parents = [...new Set(tree.flatMap((path) => path.split('/').slice(0, -1).map((_, i, all) => all.slice(0, i + 1).join('/'))))]
  reply({ truncated: Boolean(process.env.GH_TRUNCATED), tree: [...parents.map((path) => ({ path, type: 'tree' })), ...tree.map((path) => ({ path, type: 'blob' }))] })
} else if ((match = /\\/issues\\/(\\d+)\\/dependencies\\/blocked_by\\?per_page=100$/.exec(endpoint))) {
  const edges = (issues[match[1]].blocked_by || []).map(([repo, number, state]) => ({ number, state, html_url: 'https://github.com/' + repo + '/issues/' + number }))
  pages([edges.slice(0, 1), edges.slice(1)]) // edges on a later page must count
} else if ((match = /\\/issues\\/(\\d+)\\/sub_issues\\?per_page=100$/.exec(endpoint))) pages((sub_issues[match[1]] || [[]]).map((page) => page.map(issue)))
else if ((match = /\\/issues\\?milestone=(\\d+)&state=all&per_page=100$/.exec(endpoint))) pages(milestones[match[1]].map((page) => page.map(issue)))
else if ((match = /\\/milestones\\/(\\d+)$/.exec(endpoint))) reply({ number: Number(match[1]) })
else if ((match = /^repos\\/(.+)\\/issues\\/(\\d+)$/.exec(endpoint)) && match[1] === ((issues[match[2]] || {}).repo || 'example/repo')) reply(issue(match[2]))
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
function preview(selection, selector = '--issues') {
  const result = run(['--repo', 'example/repo', selector, selection])
  assert.equal(result.status, 0, result.stderr)
  const text = result.stdout
  const block = /\n```diff\n([\s\S]*)\n```\n$/.exec(text)
  assert.ok(block, 'the output ends with one diff block')
  assert.equal(text.match(/```/g).length, 2, 'only the schedule opens or closes a fence')
  const schedule = block[1].split('\n')
  const count = /^! useful parallel lanes now: (\d+) \((\d+) in progress, (\d+) can start\)$/.exec(schedule.at(-1))
  assert.ok(count, 'the schedule ends with the lane count and its parts')
  for (const line of schedule.slice(0, -1)) assert.match(line, /^(\+ .* can start|- .* ━┛ \S.*| {2}\S.* (in progress|holds its files) \(.*)$/)
  assert.equal(schedule.filter((line) => line.startsWith('+')).length, Number(count[3]), 'the startable lines')
  assert.equal(schedule.filter((line) => line.includes('▶ in progress')).length, Number(count[2]), 'the lines in progress')
  assert.equal(Number(count[1]), Number(count[2]) + Number(count[3]))
  const table = text.split('\n').filter((line) => line.startsWith('|'))
  const cells = table.map((line) => line.split('|').slice(1, -1).map((value) => value.trim()))
  for (const row of cells) assert.equal(row.length, cells[0].length, 'every table row has the same number of cells')
  for (const row of cells.slice(2)) for (const value of row.slice(1)) assert.match(value, /^(·|\?|🟩|🟨 \d+|🟥 \d+)$/u)
  assert.deepEqual([...new Set(text.match(/[🟥🟧🟨🟩🟦🟪🟫⬛⬜]/gu) ?? [])].sort(), ['🟥', '🟨', '🟩'].sort(), 'only the three overlap squares')
  assert.match(text, /^🟩 no shared file · 🟨 .* · 🟥 .*region not stated · .*\?: files unknown$/mu)
  return { text, schedule, table, count: Number(count[3]),
    cell: (left, right) => cells.slice(2).find((row) => row[0].startsWith(`${left} `))[cells[0].indexOf(right)],
    line: (name) => schedule.find((line) => line.slice(2).startsWith(`${name} `)) }
}
function snapshot(name, text) {
  const file = join(fixtures, `${name}.snap.txt`)
  if (process.env.UPDATE_SNAPSHOTS === '1') writeFileSync(file, text)
  assert.equal(text, readFileSync(file, 'utf8'), `output drifted from ${name}.snap.txt`)
}

try {
  check('no overlap: every issue can start', () => {
    const none = preview('1,2,3')
    snapshot('no-overlap', none.text)
    assert.equal(none.count, 3)
  })

  check('chain: a waiting line names every issue holding its files, in listed order', () => {
    const chain = preview('11,12,13')
    snapshot('chain', chain.text)
    assert.equal(chain.cell('#11', '#12'), '🟥 2')
    assert.equal(chain.cell('#12', '#13'), '🟥 1')
    assert.equal(chain.cell('#11', '#13'), '🟩')
    // #12 waits on both of its neighbours, including the one listed after it.
    assert.deepEqual(chain.schedule, ['+ #11 ━━━━━━▶ can start',
      '- #12 ━┛ waits on #11: src/record.mjs, tests/record-check.sh', '-     ━┛ waits on #13: src/watch.mjs',
      '+ #13 ━━━━━━▶ can start', '! useful parallel lanes now: 2 (0 in progress, 2 can start)'])
    assert.equal(preview('12,11,13').count, 1, 'the listed order decides, not the largest independent set')
    assert.match(chain.text, /taken in the listed order/)
  })

  check('unknown: no Surface section, no path in it, or an empty body is never free and never counted', () => {
    const unknown = preview('1,21,22,23')
    snapshot('unknown', unknown.text)
    for (const name of ['#21', '#22', '#23']) {
      assert.equal(unknown.cell('#1', name), '?')
      assert.equal(unknown.cell(name, '#1'), '?')
      assert.equal(unknown.line(name), `- ${name} ━┛ files unknown`)
    }
    assert.equal(unknown.count, 1)
    assert.equal(preview('21').count, 0, 'an unknown issue alone still cannot start')
  })
  check('an example Surface heading inside a fence is not the issue\'s own', () => assert.equal(preview('24').line('#24'), '- #24 ━┛ files unknown'))

  const entryUnread = (name) => `- ${name} ━┛ files partly unknown: 1 Surface entry not read`
  check('an entry without a path keeps red cells, hides green ones and is not counted', () => {
    const partly = preview('67,1,3')
    assert.equal(partly.line('#67'), entryUnread('#67'))
    assert.equal(partly.cell('#67', '#1'), '🟥 1')
    assert.equal(partly.cell('#67', '#3'), '?')
    assert.equal(partly.cell('#1', '#3'), '🟩')
    assert.equal(partly.count, 2, 'only the two issues read completely')
  })
  check('a brace list beside a path is an entry not read', () => assert.equal(preview('68').line('#68'), entryUnread('#68')))
  check('a link to a file beside a path is an entry not read', () => assert.equal(preview('69').line('#69'), entryUnread('#69')))

  check('open blockers, in and outside the repository, make an issue wait; closed ones do not', () => {
    const blocked = preview('31,2')
    assert.equal(blocked.line('#31'), '- #31 ━┛ waits on #90 (open blocker)')
    assert.match(blocked.text, /^- {5}━┛ waits on other\/project#7 \(open blocker\)$/m)
    assert.doesNotMatch(blocked.text, /#91/)
    // #31 cannot start, so it holds no file against #2 although both name src/tier.mjs.
    assert.equal(blocked.cell('#31', '#2'), '🟥 1')
    assert.equal(blocked.count, 1)
  })
  check('the fixed blocker line is read in all three reference forms, and no looser wording', () => {
    const written = preview('32,33')
    assert.equal(written.line('#32'), '- #32 ━┛ waits on #90 (open blocker)')
    assert.match(written.text, /^- {5}━┛ waits on other\/project#7 \(open blocker\)$/m)
    assert.doesNotMatch(written.text, /#91|could not be read/)
    assert.equal(written.line('#33'), '+ #33 ━━━━━━▶ can start')
    assert.equal(written.count, 1)
  })
  check('a blocker line that names no readable reference makes the issue wait', () => {
    const unreadable = preview('106,107')
    assert.equal(unreadable.line('#106'), '- #106 ━┛ a Blocked by: line could not be read')
    assert.equal(unreadable.line('#107'), '- #107 ━┛ a Blocked by: line could not be read')
  })
  check('an issue labelled blocked waits', () => assert.equal(preview('105').line('#105'), '- #105 ━┛ waits: labelled blocked'))

  check('an issue waits on a holder whose files are not fully known, but not on one in another repository', () => {
    const doubtful = preview('104,1')
    assert.equal(doubtful.cell('#104', '#1'), '?')
    assert.equal(doubtful.line('#1'), '- #1   ━┛ waits on #104: its files are not fully known')
    const elsewhere = preview('https://github.com/other/project/issues/108,1')
    assert.equal(elsewhere.cell('#1', 'other/project#108'), '🟩')
    assert.equal(elsewhere.count, 1)
  })
  check('the last line gives the total and its parts; only claimed work counts as in progress', () => {
    assert.equal(preview('101,2').schedule.at(-1), '! useful parallel lanes now: 2 (1 in progress, 1 can start)')
    assert.equal(preview('102,1').schedule.at(-1), '! useful parallel lanes now: 1 (0 in progress, 1 can start)')
  })
  check('claimed work with an open blocker or an unreadable blocker line holds its files and is not counted', () => {
    const waiting = preview('110,111')
    assert.equal(waiting.line('#110'), '  #110 ━━━━━━▶ holds its files (claim:gpt); waits on #90 (open blocker)')
    assert.equal(waiting.line('#111'), '  #111 ━━━━━━▶ holds its files (claim:gpt); a Blocked by: line could not be read')
    assert.equal(waiting.schedule.at(-1), '! useful parallel lanes now: 0 (0 in progress, 0 can start)')
  })
  check('claimed work that is labelled blocked holds its files and is not counted', () => {
    const stuck = preview('109,1')
    assert.equal(stuck.line('#109'), '  #109 ━━━━━━▶ holds its files (claim:gpt); waits: labelled blocked')
    assert.equal(stuck.line('#1'), '- #1   ━┛ waits on #109: src/lock.mjs')
    assert.equal(stuck.schedule.at(-1), '! useful parallel lanes now: 0 (0 in progress, 0 can start)')
  })
  check('issues under way hold their files wherever they are listed', () => {
    const progress = preview('1,2,3,101,102,103,104')
    assert.equal(progress.line('#101'), "  #101 ━━━━━━▶ in progress (claim:cla'ude¦x)")
    assert.equal(progress.line('#102'), '  #102 ━━━━━━▶ holds its files (stage:integration)')
    assert.equal(progress.line('#103'), '  #103 ━━━━━━▶ holds its files (parked); files partly unknown: 1 Surface entry not read')
    assert.equal(progress.line('#104'), '  #104 ━━━━━━▶ holds its files (merge-ready); files unknown')
    assert.equal(progress.line('#1'), '- #1   ━┛ waits on #101: src/lock.mjs')
    assert.equal(progress.line('#2'), '- #2   ━┛ waits on #102: src/tier.mjs')
    assert.equal(progress.line('#3'), '- #3   ━┛ waits on #103: docs/map.md')
    assert.equal(progress.count, 0)
  })

  check('yellow only for two different quoted sections; same, unstated and test files are red', () => {
    const sections = preview('41,42,43,44,45,46,47')
    assert.equal(sections.cell('#41', '#42'), '🟨 1')
    assert.equal(sections.cell('#41', '#43'), '🟥 1', 'same section')
    assert.equal(sections.cell('#41', '#44'), '🟥 1', 'a section described without a § mark is not stated')
    assert.equal(sections.cell('#42', '#47'), '🟥 1', 'unquoted names are not stated')
    assert.equal(sections.cell('#45', '#46'), '🟥 1', 'a shared test is red whatever its sections')
    assert.equal(sections.line('#42'), '- #42 ━┛ waits on #41: docs/guide.md', 'yellow waits like red')
  })
  check('a compound section description that names the same section is red', () => {
    const compound = preview('42,48,49')
    assert.equal(compound.cell('#42', '#48'), '🟥 1')
    assert.equal(compound.cell('#42', '#49'), '🟥 1')
  })

  check('a hostile title or path cannot break the table, close the block or add a schedule line', () => {
    const hostile = preview('51,1')
    const row = hostile.table.at(-2)
    assert.ok(row.startsWith("| #51 `x ¦ y 'z' ''' - #1 evil @maintainer Clos"), row)
    assert.match(row, /… \+\d+` \|/)
    assert.equal(row.match(/`/g).length, 2, 'the title is one closed code span')
    assert.doesNotMatch(hostile.text, /[\u202a-\u202e\u2066-\u2069\r\0]/)
    assert.deepEqual(hostile.schedule, ['- #51 ━┛ files partly unknown: 2 Surface entries not read', '-     ━┛ waits on #1: src/lock.mjs',
      '+ #1  ━━━━━━▶ can start', '! useful parallel lanes now: 1 (0 in progress, 1 can start)'])
  })

  check('an oversized Surface section is unknown', () => assert.equal(preview('50').line('#50'), '- #50 ━┛ files unknown'))

  check('directories, globs, suffixes, planned files and long lists', () => {
    const paths = preview('61,62,63,64,66')
    assert.equal(paths.cell('#61', '#62'), '🟥 1', 'a directory covers what is beneath it; a suffix resolves')
    assert.equal(paths.cell('#63', '#64'), '🟥 1', 'two issues naming the same new file share it')
    assert.equal(paths.cell('#64', '#66'), '🟩')
    assert.match(paths.text, /^- #63: not matched to a tracked file: `src\/new-thing\.mjs`$/m)
    assert.match(paths.text, /^- #64: not matched to a tracked file: `src\/new-thing\.mjs`, `src\/new-dir\/`$/m)
    assert.match(paths.line('#66'), /waits on #61: src\/lock\.mjs, …\/one\/index\.mjs, src\/record\.mjs and 2 more$/)
  })
  check('a path in a subheading counts', () => assert.equal(preview('70,13').cell('#70', '#13'), '🟥 1'))
  check('a name matching several tracked files counts as all of them', () => {
    const several = preview('66,65')
    assert.equal(several.cell('#65', '#66'), '🟥 1')
    assert.equal(several.count, 1)
  })
  check('a tracked name with spaces is one path', () => {
    const spaces = preview('52,53')
    assert.equal(spaces.cell('#52', '#53'), '🟩')
    assert.equal(spaces.count, 2)
    assert.doesNotMatch(spaces.text, /not matched/)
  })
  check('a tracked name needs no backticks and no extension', () => assert.equal(preview('54,55').cell('#54', '#55'), '🟥 1'))
  check('a new name with a space is an entry not read', () => {
    const spaced = preview('78')
    assert.equal(spaced.line('#78'), entryUnread('#78'))
    assert.doesNotMatch(spaced.text, /not matched/)
  })
  check('a name in backticks is found below the root without an extension', () => assert.equal(preview('72,73').cell('#72', '#73'), '🟥 1'))
  check('code and prose words do not make an unknown issue known', () => assert.equal(preview('74').line('#74'), '- #74 ━┛ files unknown'))
  check('a name matching more than twenty tracked paths is not read', () => assert.equal(preview('75').line('#75'), '- #75 ━┛ files unknown'))
  check('both directions of a pair show the same count', () => {
    const globs = preview('76,77')
    assert.equal(globs.cell('#76', '#77'), '🟥 2')
    assert.equal(globs.cell('#77', '#76'), '🟥 2')
  })
  check('a glob without a letter or digit is not plain text', () => {
    assert.equal(preview('80,3').cell('#80', '#3'), '🟥 1')
    assert.equal(preview('83,3').cell('#83', '#3'), '🟥 1', 'the same without backticks')
  })
  check('a wildcard without backticks is kept as written', () => {
    assert.equal(preview('56,11').cell('#56', '#11'), '🟥 1')
    assert.equal(preview('57,79').cell('#57', '#79'), '🟥 1')
  })
  check('a wildcard in backticks is kept at both ends', () => assert.equal(preview('59,65').cell('#59', '#65'), '🟥 1'))
  check('a line suffix is dropped', () => assert.equal(preview('58,2').cell('#58', '#2'), '🟥 1'))

  check('issues in different repositories never share a file; closed and human issues are left out', () => {
    const across = preview('1,https://github.com/other/project/issues/71,81,82')
    assert.equal(across.cell('#1', 'other/project#71'), '🟩')
    assert.equal(across.count, 2)
    assert.match(across.text, /^Not shown: 2 closed, `human` or `umbrella`\.$/m)
    const empty = run(['--repo', 'example/repo', '--issues', '81'])
    assert.equal(empty.status, 0, empty.stderr)
    assert.match(empty.stdout, /No open issues to compare\.[\s\S]*! useful parallel lanes now: 0 \(0 in progress, 0 can start\)\n```\n$/)
  })
  check('the output states what is not checked', () => {
    const { text } = preview('1')
    assert.match(text, /^Only the listed issues are compared, so work in progress that is not in the list is not seen\./m)
    assert.match(text, /Only the paths an issue names are compared; phrases such as "and its tests" are not\./)
    assert.match(text, /Foreman's Depends-on lines and open pull requests are not checked\. Issues are taken in the listed order/)
  })
  check('a milestone and an issue with sub-issues are previewed, later pages included', () => {
    assert.equal(preview('4', '--milestone').text, preview('11,12,13').text)
    assert.equal(preview('10', '--issue').text, preview('1,2').text)
  })

  check('any failed or incomplete read prints no preview', () => {
    const failures = [['issue read', '11,12', { GH_FAIL: 'issues/12' }], ['blocked-by read', '11,12', { GH_FAIL: '12/dependencies' }],
      ['tree read', '11', { GH_FAIL: 'git/trees' }], ['truncated tree', '11', { GH_TRUNCATED: '1' }],
      ['missing body', '11', { GH_NO_BODY: '1' }], ['written blocker read', '32,1', { GH_FAIL: 'issues/91' }]]
    for (const [name, issues, env] of failures) {
      const result = run(['--repo', 'example/repo', '--issues', issues], env)
      assert.equal(result.status, 1, name)
      assert.equal(result.stdout, '', `${name} printed a preview`)
      assert.match(result.stderr, /^overlap-preview: \S/, name)
    }
  })
  check('a usage error reads nothing', () => {
    for (const args of [[], ['--repo', 'example/repo'], ['--repo', 'example/repo', '--issues', '0'], ['--repo', 'example/repo', '--write', 'x']]) {
      const usage = run(args)
      assert.equal(usage.status, 2, args.join(' '))
      assert.equal(usage.stdout, '')
      assert.equal(usage.calls.length, 0)
    }
  })

  check('the orchestrate skill shows the preview before asking for a lane count', () => {
    const skill = readFileSync(join(assets, '../SKILL.md'), 'utf8')
    const passage = skill.split(/\n\s*\n/).filter((paragraph) => paragraph.includes('**Overlap preview.**'))
    assert.equal(passage.length, 1, 'the skill has one overlap preview passage')
    const words = passage[0].replace(/\s+/g, ' ')
    assert.match(words, /[Bb]efore asking the operator for a lane count/)
    assert.match(words, /assets\/overlap-preview\.mjs/)
    assert.match(words, /dispatch-time overlap checks still govern/)
    assert.match(words, /issues step 2 left `valid` or `partial`, not the original selection/)
    assert.match(words, /add every open issue labelled `claim:\*`, `agent:\*`, `stage:integration`, `parked` or `merge-ready`: unlisted work is not seen/)
    assert.match(words, /lane count is what can start plus its own claimed lanes; leave out another slate's lanes/)
    assert.match(words, /The preview is an estimate/)
  })
} finally { rmSync(scratch, { recursive: true, force: true }) }
// run() itself requires GET requests only and no file left behind, in every run above.
console.log(`${runs} runs, ${failed} failed checks`)
process.exitCode = failed ? 1 : 0
NODE
