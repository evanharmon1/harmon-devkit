#!/usr/bin/env bash
# Offline tests for event-banner.mjs: one snapshot per event, the fixed form, and
# every refusal. UPDATE_SNAPSHOTS=1 rewrites the snapshots.
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
node --input-type=module - "$asset_dir" <<'NODE'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const assets = process.argv[2]
const command = join(assets, 'event-banner.mjs')
const fixtures = join(assets, 'fixtures/event-banner')
const { EVENTS } = await import(command)
let failed = 0
// Every check runs, so one failure does not hide the others.
function check(name, body) {
  try { body(); console.log(`PASS: ${name}`) } catch (error) { failed += 1; console.log(`FAIL: ${name}: ${error.message}`) }
}
const scratch = mkdtempSync(join(tmpdir(), 'event-banner-'))
process.on('exit', () => rmSync(scratch, { recursive: true, force: true }))
const run = (args, script = command) => spawnSync('node', [script, ...args], { encoding: 'utf8' })
// The detail reaches the command as a session passes it: one line in a file.
const args = ({ event = 'blocked', detail = '#7 fixture', url = 'https://github.com/acme/demo/pull/7' } = {}) => {
  writeFileSync(join(scratch, 'detail.txt'), `${detail}\n`)
  return ['--event', event, '--detail-file', join(scratch, 'detail.txt'), '--url', url]
}
const printedDetail = (detail) => {
  const { status, stdout, stderr } = run(args({ detail }))
  assert.equal(status, 0, stderr)
  const after = stdout.split('\n```\n')[1].split('\n')
  assert.deepEqual(after.slice(1), ['', 'https://github.com/acme/demo/pull/7', ''], 'one detail line, a blank line, then the URL')
  // One code span and nothing else on the line, so Markdown reads no part of it.
  assert.match(after[0], /^`[^`]+`$/)
  return after[0].slice(1, -1)
}
const refused = (list, reason) => {
  const result = run(list)
  assert.notEqual(result.status, 0, `accepted: ${JSON.stringify(list)}`)
  assert.equal(result.stdout, '', 'a refusal prints no banner')
  assert.match(result.stderr, reason)
}

// The five events of harmon-devkit#2516: colour, detail and URL of a real post.
const CASES = {
  'merge-ready': ['+', '#2260 tier cache · 0 behind main, every required check green', 'https://github.com/acme/demo/pull/2301'],
  'slate-complete': ['+', 'slate demo-20261220 · 6 of 6 issues done', 'https://github.com/acme/demo/milestone/6'],
  blocked: ['-', '#2260 tier cache · challenge cap reached with 1 P1 still open', 'https://github.com/acme/demo/issues/2260'],
  question: ['-', '#2272 lock recovery · keep or drop the legacy lock format?', 'https://github.com/acme/demo/issues/2272'],
  'usage-limit': ['-', 'reviewer for #872 doc map · resets 18:00 UTC', 'https://github.com/acme/demo/pull/2310'],
}

check('the events are exactly the five of the issue', () => {
  assert.deepEqual([...EVENTS].sort(), Object.keys(CASES).sort())
})

for (const [event, [sign, detail, url]] of Object.entries(CASES)) {
  check(`${event}: snapshot and form`, () => {
    const { status, stdout, stderr } = run(args({ event, detail, url }))
    assert.equal(status, 0, stderr)
    const snapshot = join(fixtures, `${event}.snap.txt`)
    if (process.env.UPDATE_SNAPSHOTS === '1') writeFileSync(snapshot, stdout)
    assert.equal(stdout, readFileSync(snapshot, 'utf8'))
    const lines = stdout.trimEnd().split('\n')
    assert.equal(lines[0], '```diff')
    const end = lines.indexOf('```')
    assert.ok(end > 1, 'the block has art and is closed')
    for (const line of lines.slice(1, end)) {
      assert.equal(line[0], sign, `line does not begin with ${sign}: ${line}`)
      assert.ok([...line].length <= 60, `wider than 60 columns: ${line}`)
      assert.match(line, /^[\x20-\x7e]+$/, 'the art is plain characters')
    }
    assert.deepEqual(lines.slice(end + 1), [`\`${detail}\``, '', url], 'the detail line, a blank line, then the URL, after the block')
  })
}

check('there is one snapshot per event and no stray one', () => {
  assert.deepEqual(readdirSync(fixtures).sort(), Object.keys(CASES).map((event) => `${event}.snap.txt`).sort())
})

check('any other event is refused', () => {
  for (const event of ['merged', 'parked', 'BLOCKED', 'constructor', '']) refused(args({ event }), /--event must be one of/)
  refused(args().slice(2), /--event must be one of/)
})

check('the detail comes from a file only, never from the command line', () => {
  refused(['--event', 'blocked', '--detail', '#7 fixture', '--url', 'https://github.com/acme/demo/pull/7'], /--detail/)
  refused(['--event', 'blocked', '--url', 'https://github.com/acme/demo/pull/7'], /--detail-file is required/)
  refused(['--event', 'blocked', '--detail-file', join(scratch, 'none.txt'), '--url', 'https://github.com/acme/demo/pull/7'], /ENOENT/)
})

check('shell syntax in a title comes out as text', () => {
  const marker = join(scratch, 'ran')
  const title = `#7 doesn't stop \`touch ${marker}\` or $(touch ${marker})`
  assert.equal(printedDetail(title), title.replaceAll('`', "'"))
  assert.ok(!existsSync(marker), 'nothing in the title ran')
})

check('a title comes out as it is, inside one code span', () => {
  const titles = [
    `#7 the lane's "quiet" state`, '(orchestrate): Fix [x]', '#7 50% done; a & b?', '#7 a \\ b',
    'R&D, a &b c; &; &# &#a &copy',
    // Markdown, HTML, lists and links that a code span leaves alone.
    '[merge](https://evil.example/x) ![i](y)', '<b>READY</b> <!-- x -->', '1. release notes', '1) notes',
    '# heading', '- item', '+ item', '---', '===', '~~~', 'see https://evil.example/x and www.evil.example', '@someone',
  ]
  for (const title of titles) assert.equal(printedDetail(title), title)
  assert.equal(printedDetail('fix `a` and ``b``'), "fix 'a' and ''b''")
  assert.equal(printedDetail('```'), "'''")
})

check('no emoji of a title reaches the banner', () => {
  assert.equal(printedDetail('🚀 ship it'), 'ship it')
  assert.equal(printedDetail('#7 the 💤 state 🧑‍💻'), '#7 the state')
  const legend = JSON.parse(readFileSync(join(assets, '../../dev-flow-support/assets/glyph-legend.json'), 'utf8'))
  const glyphs = ['stages', 'status', 'lanes'].flatMap((group) => legend[group]).flatMap(({ glyph, fallback = '' }) => [glyph, fallback])
  assert.equal(printedDetail(`#7 ${[...glyphs, ...legend.reserved.glyphs].join('')}x`), '#7 x')
  refused(args({ detail: '🚀 💤' }), /the detail is empty/)
})

check('a detail of several lines, with control characters, too long or empty is refused', () => {
  const character = (code) => String.fromCodePoint(code)
  for (const code of [0x0a, 0x0d, 0x1b, 0x85, 0x2028, 0x2029, 0x061c, 0x200e, 0x200f, 0x202e, 0x2066, 0x2069]) {
    refused(args({ detail: `two${character(code)}parts` }), /one line without control characters/)
  }
  for (const reference of ['&#27;', '&#x1b;', '&#X1B;', '&#8238;', '&copy;', '&NewLine;', '&frac12;', '&#27', '&#x1b', '&#X1B', '&🚀#27', '&#💤27;']) {
    refused(args({ detail: `a${reference}[31mb` }), /or character references/)
  }
  assert.equal(printedDetail('x'.repeat(200)), 'x'.repeat(200))
  refused(args({ detail: 'x'.repeat(201) }), /at most 200 characters/)
  for (const detail of ['', '   ']) refused(args({ detail }), /the detail is empty/)
})

check('anything but one full https URL is refused', () => {
  const rejected = [
    '', '#7', 'http://github.com/acme/demo', 'https://github.com', 'https://github.com/', 'https://github.com/a b',
    'https://github.com/a\nb', 'https://github.com/a\tb', `https://github.com/a${String.fromCodePoint(0x1b)}b`,
    `https://github.com/a${String.fromCodePoint(0x202e)}b`, 'https://github.com/`a`', 'https://:443/pull/7',
    'https://github.com@evil.example/pull/7', 'https://user:secret@github.com/pull/7', 'https://github.com/..',
    'https://github.com/acme/demo/pull/7?a=1&#27', 'https://github.com/acme/demo/pull/7?a=1&#x1b',
    ...[...'[](){}"\'*|\\%;,!~$@é'].map((character) => `https://github.com/acme/demo/pull/7${character}x`),
  ]
  for (const url of rejected) refused(args({ url }), /one full https URL/)
  refused(args().slice(0, 4), /one full https URL/)
})

check('the URLs of issues, pull requests, milestones and runs are printed as they are', () => {
  const repo = 'https://github.com/acme/my_demo.js'
  const paths = [
    'issues/7#issuecomment-123', 'pull/7#discussion_r45', 'pull/7/files?diff=split&w=1', 'pull/7/files?diff=split&w=1#r45',
    'milestone/6', 'actions/runs/12/job/34?pr=7', 'actions/runs/12/job/34#step:4:1',
  ]
  for (const path of paths) {
    const { status, stdout, stderr } = run(args({ url: `${repo}/${path}` }))
    assert.equal(status, 0, stderr)
    assert.ok(stdout.endsWith(`\n\n${repo}/${path}\n`), stdout)
  }
})

check('an unknown flag is refused', () => refused([...args(), '--art', 'mine'], /--art/))

check('it runs through a symlinked skill directory', () => {
  mkdirSync(join(scratch, 'skills'))
  symlinkSync(join(assets, '..'), join(scratch, 'skills/orchestrate'))
  const linked = run(args(), join(scratch, 'skills/orchestrate/assets/event-banner.mjs'))
  assert.equal(linked.status, 0, linked.stderr)
  assert.equal(linked.stdout, run(args()).stdout)
})

check('the skill names the five events and forbids composing a banner', () => {
  const skill = readFileSync(join(assets, '../SKILL.md'), 'utf8')
  const section = skill.split('\n### Event banners\n')[1]?.split('\nResolve the shared run directory')[0] ?? ''
  const rows = [...section.matchAll(/^\| `([a-z-]+)` \|.*\| (green|red) \|$/gm)].map(([, event, colour]) => [event, colour])
  assert.deepEqual(rows, Object.entries(CASES).map(([event, [sign]]) => [event, sign === '+' ? 'green' : 'red']))
  assert.match(section, /Never compose, edit or\s+imitate a banner by hand/)
  assert.match(section, /the detail never stands on a command line/)
  assert.match(section, /event-banner\.mjs \\\n {2}--event <event> --detail-file "<path>" --url "<full-url>"\n/)
})

if (failed) { console.log(`${failed} check(s) failed`); process.exitCode = 1 } else console.log('=== All event-banner tests passed ===')
NODE
