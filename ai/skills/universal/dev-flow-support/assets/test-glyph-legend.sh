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
// Files under ai/ that hold the text, new files included.
function filesWith(text) {
  const found = spawnSync('git', ['-C', root, 'grep', '-lF', '--untracked', '-e', text, '--', 'ai'], { encoding: 'utf8' })
  assert.ok(found.status === 0 || found.status === 1, `git grep failed: ${found.stderr}`)
  return found.stdout.split('\n').filter(Boolean)
}
// The legend a Markdown text prints, unwrapped to one line; null when it has none.
function printedLegend(text) {
  return text.replace(/\s+/g, ' ').match(/Stage glyphs: .*? mean nothing else\./u)?.[0] ?? null
}

// The set agreed in harmon-devkit#2516, in the wording harmon-init v5.23.0 ships.
const AGREED = {
  stages: ['🔨 implement', '🧪 verify', '⚔️ challenge', '🔍 review', '🛡️ security', '🏗️ ci', '🧩 integrate'],
  status: ['✅ clean/green', '🔴 P0/P1 open', '🟡 P2 deferred', '⚪ P3 noted', '⏳ waiting on CI or a reviewer', '⛔ blocked/escalating', '🏁 stage converged'],
  lanes: [
    '👤 needs the operator', '❓ question waiting on the operator', '🚀 merge-ready', '📦 parked', '📝 draft PR',
    '💤 quiet past the stall threshold', '⏰ past deadline', '🔁 behind base', '🔧 fix round in progress',
    '💬 review thread awaiting a reply', '🧊 held by a limit (gate concurrency, capacity)',
    '♻️ review verdict carried to a new head', '🪫 usage limit reached', '🎉 merged',
  ],
}

check('the legend holds the agreed set and nothing else', () => {
  for (const [group, entries] of Object.entries(AGREED)) {
    assert.deepEqual(LEGEND[group].map(({ glyph, meaning }) => `${glyph} ${meaning}`), entries, group)
  }
  assert.deepEqual(Object.keys(LEGEND).sort(), [...Object.keys(AGREED), 'reserved'].sort())
  const fallbacks = Object.keys(AGREED).flatMap((group) => LEGEND[group]).filter((entry) => 'fallback' in entry)
  assert.deepEqual(fallbacks.map(({ glyph, fallback }) => [glyph, fallback]), [['🪫', '🔋']])
  assert.deepEqual(LEGEND.reserved, { glyphs: ['🟩', '🟨', '🟥'], meaning: 'file overlap' })
})

check('no two entries share a glyph or a meaning, and a repeat is found', () => {
  assert.deepEqual(legendProblems(LEGEND), [])
  const changed = (change) => { const copy = structuredClone(LEGEND); change(copy); return legendProblems(copy).join('; ') }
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
  const files = filesWith('Stage glyphs:').filter((file) => file.endsWith('.md'))
  assert.ok(files.includes('ai/skills/universal/integrate/SKILL.md'), `the integrate legend was not found in ${files}`)
  for (const file of files) assert.equal(printedLegend(read(file)), legendText(), file)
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
// template update. Until that update shows a new glyph the comparison is
// pending; from then on the whole legend must match.
const NEW_GLYPHS = ['🧩', '🔋', ...LEGEND.lanes.map(({ glyph }) => glyph), ...LEGEND.reserved.glyphs]
function agentsLegend(text) {
  if (!NEW_GLYPHS.some((glyph) => text.includes(glyph))) return 'pending'
  return printedLegend(text) === legendText() ? 'equal' : 'different'
}

check('the AGENTS.md comparison starts with the first new glyph', () => {
  assert.equal(agentsLegend('Stage glyphs: 🔨 implement.'), 'pending')
  assert.equal(agentsLegend(`before\n${legendText().replace(/ · /g, ' ·\n')} after`), 'equal')
  assert.equal(agentsLegend('Stage glyphs: 🔨 implement · 🧩 integrate.'), 'different')
  assert.equal(agentsLegend(legendText().replace('🎉 merged', '🎉 landed')), 'different')
})

check('the AGENTS.md legend matches the data file or is still pending', () => {
  const state = agentsLegend(read('AGENTS.md'))
  assert.notEqual(state, 'different', 'AGENTS.md shows a new glyph but not the whole legend')
  if (state === 'pending') console.log('PENDING: AGENTS.md has no new glyph yet; it needs the harmon-init v5.23.0 template update')
})

if (failed) { console.log(`${failed} check(s) failed`); process.exitCode = 1 } else console.log('=== All glyph-legend tests passed ===')
NODE
