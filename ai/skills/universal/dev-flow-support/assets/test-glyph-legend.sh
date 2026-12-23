#!/usr/bin/env bash
# Offline tests for the one glyph legend (glyph-legend.json): its content, and
# that every renderer and every prose legend in this repository agrees with it.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(git -C "$asset_dir" rev-parse --show-toplevel)"
node --input-type=module - "$asset_dir" "$root" <<'NODE'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const [assets, root] = process.argv.slice(2)
const orchestrate = join(root, 'ai/skills/universal/orchestrate/assets')
const { LEGEND, glyphsById, legendProblems, legendText } = await import(join(assets, 'lib/glyph-legend.mjs'))
const { GLYPHS } = await import(join(orchestrate, 'status-board.mjs'))
const read = (file) => readFileSync(join(root, file), 'utf8')
let failed = 0
// Every check runs, so one failure does not hide the others.
function check(name, body) {
  try { body(); console.log(`PASS: ${name}`) } catch (error) { failed += 1; console.log(`FAIL: ${name}: ${error.message}`) }
}
// Files under ai/ that hold the text, new files included. The setting stands for
// a user who always wants colour: the file names have to come out plain anyway.
const COLOUR = { GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: 'color.grep', GIT_CONFIG_VALUE_0: 'always' }
function filesWith(text) {
  const found = spawnSync('git', ['-C', root, 'grep', '--no-color', '-lF', '--untracked', '-e', text, '--', 'ai'], { encoding: 'utf8', env: { ...process.env, ...COLOUR } })
  assert.ok(found.status === 0 || found.status === 1, `git grep failed: ${found.stderr}`)
  return found.stdout.split('\n').filter(Boolean)
}
const HEADINGS = ['Stage glyphs:', 'Status glyphs:', 'Lane and PR glyphs:']
// How the legends in a Markdown text compare with the expected one. Every place
// that starts a legend, or a part of one, has to be a whole and equal legend.
function printedLegends(text, expected = legendText()) {
  const line = text.replace(/\s+/g, ' ')
  if (!HEADINGS.some((heading) => line.includes(heading))) return 'none'
  const rest = line.replaceAll(expected, '')
  return HEADINGS.some((heading) => rest.includes(heading)) ? 'different' : 'equal'
}

// The set agreed in harmon-devkit#2516, in the wording harmon-init v5.23.0 ships,
// each under the id by which a renderer looks it up.
const AGREED = {
  stages: [
    'implement 🔨 implement', 'verify 🧪 verify', 'challenge ⚔️ challenge', 'review 🔍 review', 'security 🛡️ security',
    'ci 🏗️ ci', 'integration 🧩 integrate',
  ],
  status: [
    'clean ✅ clean/green', 'p0_p1_open 🔴 P0/P1 open', 'p2_deferred 🟡 P2 deferred', 'p3_noted ⚪ P3 noted',
    'waiting ⏳ waiting on CI or a reviewer', 'blocked ⛔ blocked/escalating', 'converged 🏁 stage converged',
  ],
  lanes: [
    'needs_operator 👤 needs the operator', 'question ❓ question waiting on the operator', 'merge_ready 🚀 merge-ready',
    'parked 📦 parked', 'draft 📝 draft PR', 'quiet 💤 quiet past the stall threshold', 'past_deadline ⏰ past deadline',
    'behind_base 🔁 behind base', 'fix_round 🔧 fix round in progress', 'awaiting_reply 💬 review thread awaiting a reply',
    'held 🧊 held by a limit (gate concurrency, capacity)', 'carried ♻️ review verdict carried to a new head',
    'usage_limit 🪫 usage limit reached', 'merged 🎉 merged',
  ],
}

check('the legend holds the agreed set, each glyph under its id, and nothing else', () => {
  for (const [group, entries] of Object.entries(AGREED)) {
    assert.deepEqual(LEGEND[group].map(({ id, glyph, meaning }) => `${id} ${glyph} ${meaning}`), entries, group)
    assert.deepEqual(Object.entries(glyphsById(group)).map((pair) => pair.join(' ')), entries.map((entry) => entry.split(' ', 2).join(' ')), group)
  }
  assert.deepEqual(Object.keys(LEGEND).sort(), [...Object.keys(AGREED), 'reserved'].sort())
  const fallbacks = Object.keys(AGREED).flatMap((group) => LEGEND[group]).filter((entry) => 'fallback' in entry)
  assert.deepEqual(fallbacks.map(({ glyph, fallback }) => [glyph, fallback]), [['🪫', '🔋']])
  assert.deepEqual(LEGEND.reserved, { glyphs: ['🟩', '🟨', '🟥'], meaning: 'file overlap' })
})

check('no two entries share an id, a glyph or a meaning, and a repeat is found', () => {
  assert.deepEqual(legendProblems(LEGEND), [])
  const changed = (change) => { const copy = structuredClone(LEGEND); change(copy); return legendProblems(copy).join('; ') }
  assert.equal(changed((copy) => { copy.lanes[0].id = 'parked' }), 'id parked is used twice')
  assert.match(changed((copy) => { copy.lanes[0].glyph = copy.stages[0].glyph }), /glyph 🔨 is used twice/u)
  assert.match(changed((copy) => { copy.lanes[0].glyph = '⚔' }), /glyph ⚔ is used twice/u, 'without its variation selector')
  assert.match(changed((copy) => { copy.lanes[0].glyph = '🔋' }), /glyph 🔋 is used twice/u, 'a fallback')
  assert.match(changed((copy) => { copy.status[0].glyph = '🟩' }), /glyph 🟩 is used twice/u, 'a reserved square')
  assert.match(changed((copy) => { copy.lanes[0].meaning = 'Parked' }), /meaning "parked" is used twice/)
})

check('the retired integrate glyph is nowhere under ai/', () => {
  assert.deepEqual(filesWith(String.fromCodePoint(0x1f6a2)), [])
})

check('every Markdown legend under ai/ is the generated text', () => {
  const files = new Set(HEADINGS.flatMap(filesWith).filter((file) => file.endsWith('.md')))
  assert.ok(files.has('ai/skills/universal/integrate/SKILL.md'), `the integrate legend was not found in ${[...files]}`)
  for (const file of files) assert.equal(printedLegends(read(file)), 'equal', file)
})

check('a second or partial legend in the same file is found', () => {
  const whole = legendText()
  assert.equal(printedLegends(`${whole}\ntext\n${whole.replace(/ · /g, ' ·\n')}`), 'equal')
  assert.equal(printedLegends(`${whole}\ntext\n${whole.replace('🎉 merged', '🎉 landed')}`), 'different')
  assert.equal(printedLegends(`${whole}\nStatus glyphs: ✅ clean/green.`), 'different')
  assert.equal(printedLegends('no legend'), 'none')
})

check('the renderers take their glyphs from the legend and keep no copy', () => {
  assert.deepEqual(GLYPHS.stages, glyphsById('stages'))
  assert.deepEqual(GLYPHS.status, glyphsById('status'))
  const glyphs = Object.keys(AGREED).flatMap((group) => LEGEND[group]).flatMap(({ glyph, fallback }) => (fallback ? [glyph, fallback] : [glyph]))
  for (const file of [join(orchestrate, 'status-board.mjs'), join(assets, 'render-dev-flow.mjs')]) {
    const source = readFileSync(file, 'utf8')
    assert.deepEqual(glyphs.filter((glyph) => source.includes(glyph)), [], file)
  }
})

check('the rendered stage ledger shows the integration glyph', () => {
  const record = mkdtempSync(join(tmpdir(), 'glyph-legend-'))
  try {
    writeFileSync(join(record, 'run.json'), read('ai/schemas/fixtures/run.schema/valid/ready-with-no-adjudications.json'))
    const ledger = spawnSync('node', [join(assets, 'render-dev-flow.mjs'), 'stage-ledger', '--record', record], { encoding: 'utf8' })
    assert.equal(ledger.status, 0, ledger.stderr)
    assert.match(ledger.stdout, /^\| \*\*Stage\*\* \| 🧩 integration \|$/mu)
  } finally { rmSync(record, { recursive: true, force: true }) }
})

check('the overlap preview uses exactly the reserved squares', () => {
  const used = readFileSync(join(orchestrate, 'overlap-preview.mjs'), 'utf8').match(/[🟥🟧🟨🟩🟦🟪🟫⬛⬜]/gu)
  assert.deepEqual([...new Set(used)].sort(), [...LEGEND.reserved.glyphs].sort())
})

// AGENTS.md comes from the harmon-init template, so its legend changes with a
// template update. While its § Stage Ledger holds the old legend, word for word,
// the comparison is pending; any other legend there must be the generated one.
const OLD_LEGEND = 'Stage glyphs: 🔨 implement · 🧪 verify · ⚔️ challenge · 🔍 review · 🛡️ security · ' +
  `🏗️ ci · ${String.fromCodePoint(0x1f6a2)} integrate. Status glyphs: ✅ clean/green · 🔴 P0/P1 open · 🟡 P2 deferred · ` +
  '⚪ P3 noted · ⏳ waiting on CI or a reviewer · ⛔ blocked/escalating · 🏁 stage converged — one glyph, one meaning,'
function agentsLegend(text) {
  const section = text.split(/^(?=## )/m).find((part) => /^## Stage Ledger$/m.test(part)) ?? ''
  return printedLegends(section, OLD_LEGEND) === 'equal' ? 'pending' : printedLegends(section)
}

check('the AGENTS.md comparison reads the legend of § Stage Ledger', () => {
  const agents = (legend, elsewhere = '') => `# A\n\n${elsewhere}\n\n## Stage Ledger\n\n${legend}\n\n## Rigor\n\n${elsewhere}\n`
  const old = OLD_LEGEND.replace(/ · /g, ' ·\n')
  assert.equal(agentsLegend(agents(old)), 'pending')
  assert.equal(agentsLegend(agents(old, 'A 📦 elsewhere')), 'pending', 'a new glyph elsewhere plays no part')
  assert.equal(agentsLegend(agents(legendText().replace(/ · /g, ' ·\n'))), 'equal')
  assert.equal(agentsLegend(agents('no legend')), 'none')
  assert.equal(agentsLegend(agents('no legend', old)), 'none', 'a legend elsewhere does not count')
  assert.equal(agentsLegend(agents(old.replace('P3 noted', 'P3 seen'))), 'different', 'an edited old legend')
  assert.equal(agentsLegend(agents(old.replace(' — one glyph', ' · 📦 parked — one glyph'))), 'different', 'a half-updated legend')
  assert.equal(agentsLegend(agents(`${old}\n${legendText()}`)), 'different', 'both legends')
  assert.equal(agentsLegend('# A\n'), 'none')
  assert.equal(agentsLegend(agents('Stage glyphs: 🔨 implement.')), 'different')
  assert.equal(agentsLegend(agents(legendText().replace('🎉 merged', '🎉 landed'))), 'different')
})

check('the AGENTS.md legend equals the data file or is still pending', () => {
  const state = agentsLegend(read('AGENTS.md'))
  assert.ok(['equal', 'pending'].includes(state), `the § Stage Ledger legend is: ${state}`)
  if (state === 'pending') console.log('PENDING: AGENTS.md still has the old legend; it needs the harmon-init v5.23.0 template update')
})

if (failed) { console.log(`${failed} check(s) failed`); process.exitCode = 1 } else console.log('=== All glyph-legend tests passed ===')
NODE
