#!/usr/bin/env node
// Prints the banner for one of the five events that need the operator's eye: a
// diff block of fixed art, then one line of detail, then the full URL. Read-only.
import { existsSync, readFileSync, realpathSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import { escapeUntrusted } from './status-board.mjs'

const TICK = '`' // the N of QUESTION holds one, which a template literal cannot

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
const UNPRINTABLE = /[\p{Cc}\p{Zl}\p{Zp}\p{Bidi_Control}]/u

// The detail is often an issue title, so untrusted: it comes out as one line of
// literal text, whatever Markdown it holds.
function detailLine(detail) {
  if (UNPRINTABLE.test(detail)) throw new Error('the detail must be one line without control characters')
  if ([...detail].length > DETAIL_MAX) throw new Error(`the detail must be at most ${DETAIL_MAX} characters`)
  const text = escapeUntrusted(detail)
  if (!text) throw new Error('the detail is empty')
  // What escapeUntrusted leaves, because it matters only where a line begins.
  return text.replace(/^(#(?!\d)|[-+=])/, '\\$1')
}

function fullUrl(url) {
  const parsed = !UNPRINTABLE.test(url) && !/[\s`<>]/u.test(url) && URL.canParse(url) ? new URL(url) : null
  if (parsed?.protocol !== 'https:' || !parsed.hostname || parsed.username || parsed.password || parsed.pathname === '/') {
    throw new Error('--url must be one full https URL without credentials')
  }
  return parsed.href
}

export function renderBanner({ event, detail = '', url = '' }) {
  if (!EVENTS.includes(event)) throw new Error(`--event must be one of ${EVENTS.join(', ')}`)
  const [sign, art] = BANNERS[event]
  const lines = art.slice(1, -1).split('\n').map((line) => `${sign}${line}`)
  return ['```diff', ...lines, '```', detailLine(detail), fullUrl(url)].join('\n')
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
