#!/usr/bin/env node
// Prints the banner for one of the five events that need the operator's eye: a
// diff block of fixed art, then one line of detail, then the full URL. Read-only.
import { existsSync, readFileSync, realpathSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import { stripEmoji } from './status-board.mjs'

const TICK = '`' // a template literal cannot hold one, and the N of QUESTION needs it

// figlet "Small". Green events begin every line with +, red ones with -.
const BANNERS = {
  'merge-ready': ['+', String.raw`
  ___ ___   _   _____   __
 | _ \ __| /_\ |   \ \ / /
 |   / _| / _ \| |) \ V /
 |_|_\___/_/ \_\___/ |_|
`],
  'slate-complete': ['+', String.raw`
   ___ ___  __  __ ___ _    ___ _____ ___
  / __/ _ \|  \/  | _ \ |  | __|_   _| __|
 | (_| (_) | |\/| |  _/ |__| _|  | | | _|
  \___\___/|_|  |_|_| |____|___| |_| |___|
`],
  blocked: ['-', String.raw`
  ___ _    ___   ___ _  _____ ___
 | _ ) |  / _ \ / __| |/ / __|   \
 | _ \ |_| (_) | (__| ' <| _|| |) |
 |___/____\___/ \___|_|\_\___|___/
`],
  question: ['-', String.raw`
   ___  _   _ ___ ___ _____ ___ ___  _  _
  / _ \| | | | __/ __|_   _|_ _/ _ \| \| |
 | (_) | |_| | _|\__ \ | |  | | (_) | .${TICK} |
  \__\_\\___/|___|___/ |_| |___\___/|_|\_|
`],
  'usage-limit': ['-', String.raw`
  _    ___ __  __ ___ _____
 | |  |_ _|  \/  |_ _|_   _|
 | |__ | || |\/| || |  | |
 |____|___|_|  |_|___| |_|
`],
}

export const EVENTS = Object.freeze(Object.keys(BANNERS))

const DETAIL_MAX = 200
// The characters that the URL of an issue, a pull request, a milestone or a run needs.
const PLAIN_URL = /^https:\/\/[A-Za-z0-9.-]+(:\d+)?\/[A-Za-z0-9._/?&#=:-]+$/
// A character reference counts too: some terminal viewers decode &copy; and &#27,
// the numeric one without its semicolon, even inside a code span.
const UNPRINTABLE = /[\p{Cc}\p{Zl}\p{Zp}\p{Bidi_Control}]|&(#[\dxX]|\w+;)/u

// The detail is often an issue title, so untrusted. One code span prints it as
// literal text; without emoji, no glyph in it can pass for one of the legend.
function detailLine(detail) {
  const text = stripEmoji(detail).replaceAll(TICK, "'")
  // Both, because stripEmoji folds line breaks and can join the parts of a reference.
  if ([detail, text].some((value) => UNPRINTABLE.test(value))) throw new Error('the detail must be one line without control characters or character references')
  if ([...detail].length > DETAIL_MAX) throw new Error(`the detail must be at most ${DETAIL_MAX} characters`)
  if (!text) throw new Error('the detail is empty')
  return TICK + text + TICK
}

function fullUrl(url) {
  // Checked before parsing too, because the parser drops line breaks and tabs.
  const href = PLAIN_URL.test(url) && URL.canParse(url) ? new URL(url).href : ''
  if (!PLAIN_URL.test(href) || UNPRINTABLE.test(href)) {
    throw new Error('--url must be one full https URL with only letters, digits and . _ / ? & # = : -, and no character reference')
  }
  return href
}

export function renderBanner({ event, detail = '', url = '' }) {
  if (!EVENTS.includes(event)) throw new Error(`--event must be one of ${EVENTS.join(', ')}`)
  const [sign, art] = BANNERS[event]
  const lines = art.slice(1, -1).split('\n').map((line) => `${sign}${line}`)
  return ['```diff', ...lines, '```', detailLine(detail), '', fullUrl(url)].join('\n')
}

function main() {
  const option = { type: 'string' }
  const { values } = parseArgs({ options: { event: option, 'detail-file': option, url: option, help: { type: 'boolean' } } })
  if (values.help) {
    console.log(`Usage: event-banner.mjs --event ${EVENTS.join('|')} --detail-file <file with one line of text> --url <full URL>`)
    return
  }
  if (!values['detail-file']) throw new Error('--detail-file is required')
  const detail = readFileSync(values['detail-file'], 'utf8').replace(/\r?\n$/, '')
  console.log(renderBanner({ event: values.event, detail, url: values.url }))
}

if (existsSync(process.argv[1] ?? '') && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  try {
    main()
  } catch (error) {
    console.error(`event-banner: ${error.message}`)
    process.exitCode = 1
  }
}
