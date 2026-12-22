#!/usr/bin/env node
// Prints the banner for one of the five events that need the operator's eye: a
// diff block of fixed art, then one line of detail, then the full URL. Read-only.
import { existsSync, realpathSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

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

// The detail is often an issue title, so untrusted: it stays one line of text
// that can neither open nor close a block around the URL below it.
function checkDetail(detail) {
  if (/[\p{Cc}\p{Zl}\p{Zp}`]/u.test(detail)) throw new Error('--detail must be one line without a backtick')
  if (!/^[\p{L}\p{N}#(]/u.test(detail)) throw new Error('--detail must begin with a letter, a digit, # or (')
}

export function renderBanner({ event, detail = '', url = '' }) {
  if (!EVENTS.includes(event)) throw new Error(`--event must be one of ${EVENTS.join(', ')}`)
  checkDetail(detail)
  if (!/^https:\/\/[^\s/`<>]+\/[^\s`<>]+$/u.test(url)) throw new Error('--url must be one full https URL')
  const [sign, art] = BANNERS[event]
  const lines = art.slice(1, -1).split('\n').map((line) => `${sign}${line}`)
  return ['```diff', ...lines, '```', detail, url].join('\n')
}

function main() {
  const option = { type: 'string' }
  const { values } = parseArgs({ options: { event: option, detail: option, url: option, help: { type: 'boolean' } } })
  if (values.help) console.log(`Usage: event-banner.mjs --event ${EVENTS.join('|')} --detail <one line> --url <full URL>`)
  else console.log(renderBanner(values))
}

if (existsSync(process.argv[1] ?? '') && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  try {
    main()
  } catch (error) {
    console.error(`event-banner: ${error.message}`)
    process.exitCode = 1
  }
}
