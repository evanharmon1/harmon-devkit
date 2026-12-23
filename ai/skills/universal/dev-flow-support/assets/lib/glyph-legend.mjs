#!/usr/bin/env node
// The one glyph legend, read from ../glyph-legend.json. Renderers take their
// glyphs from glyphsById(); prose copies of the legend are checked against
// legendText(), which this file prints when it is run.
import { existsSync, readFileSync, realpathSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const GROUPS = { stages: 'Stage glyphs', status: 'Status glyphs', lanes: 'Lane and PR glyphs' }

export const LEGEND = JSON.parse(readFileSync(new URL('../glyph-legend.json', import.meta.url), 'utf8'))

export function glyphsById(group) {
  return Object.freeze(Object.fromEntries(LEGEND[group].map(({ id, glyph }) => [id, glyph])))
}

// Every way two entries could be confused; empty when each glyph has one meaning.
export function legendProblems(legend) {
  const entries = Object.keys(GROUPS).flatMap((group) => legend[group])
  // The variation selector changes how a glyph is drawn, not which glyph it is.
  const glyphs = [...entries.flatMap(({ glyph, fallback }) => (fallback ? [glyph, fallback] : [glyph])), ...legend.reserved.glyphs]
    .map((glyph) => glyph.replaceAll('\uFE0F', ''))
  const meanings = [...entries, legend.reserved].map(({ meaning }) => meaning.trim().toLowerCase())
  const repeated = (values) => [...new Set(values.filter((value, index) => values.indexOf(value) !== index))]
  return [
    ...repeated(entries.map(({ id }) => id)).map((id) => `id ${id} is used twice`),
    ...repeated(glyphs).map((glyph) => `glyph ${glyph} is used twice`),
    ...repeated(meanings).map((meaning) => `meaning "${meaning}" is used twice`),
  ]
}

export function legendText(legend = LEGEND) {
  const entry = ({ glyph, meaning, fallback }) => `${glyph} ${meaning}${fallback ? ` (${fallback} where ${glyph} does not render)` : ''}`
  const groups = Object.entries(GROUPS).map(([group, heading]) => `${heading}: ${legend[group].map(entry).join(' · ')}.`)
  return `${groups.join(' ')} ${legend.reserved.glyphs.join(' ')} are reserved for ${legend.reserved.meaning} and mean nothing else.`
}

// `node -` leaves no file in argv[1]; existsSync keeps an import from there quiet.
if (existsSync(process.argv[1] ?? '') && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) console.log(legendText())
