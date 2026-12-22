#!/usr/bin/env node
// Read-only preview of which slate issues touch the same files, for choosing a lane count.
// Usage: overlap-preview.mjs --repo OWNER/REPO (--issue N|URL | --issues N,URL,... | --milestone N)
// Issues are selected exactly as slate-input.mjs selects them. Files come from each issue's
// `## Surface` section, matched against the default branch's file tree read from GitHub.
// Emits GET requests only, needs no plan and writes no file.
// Exit 0 with the preview on stdout; 1 when any read fails (nothing on stdout); 2 usage.
import { execFileSync } from 'node:child_process'
import { mayOverlap, pathMatches } from '../../dev-flow-support/assets/plan-revise.mjs'
import { resolveSlateInput } from './slate-input.mjs'

const MAX_TITLE = 40
const MAX_PATH = 80
const MAX_NAME = 300
const MAX_SURFACE = 5000
const MAX_MATCHES = 20
const MAX_LISTED = 3
const MAX_WILDCARDS = 6

// Issue text is untrusted. No control or format character, line break, pipe, backtick or
// emoji survives, so it cannot end a table cell or a fence, or imitate an overlap square.
const clean = (text) => String(text).replace(/\p{Extended_Pictographic}/gu, '').replace(/[\p{C}\p{Z}]+/gu, ' ')
  .replaceAll('|', '¦').replaceAll('`', "'").trim()
// A code span also keeps mentions, links and closing keywords in a title inert.
const code = (text) => `\`${clean(text) || '(blank)'}\``

function shorten(text, max) {
  const characters = [...clean(text)]
  return characters.length <= max ? characters.join('') : `${characters.slice(0, max).join('')}… +${characters.length - max}`
}

function listed(items) {
  const rest = items.length - MAX_LISTED
  return items.slice(0, MAX_LISTED).join(', ') + (rest > 0 ? ` and ${rest} more` : '')
}

const wildcard = (pattern) => /[*?]/.test(pattern)
const hasExtension = (path) => /[^/]\.[A-Za-z]\w*$/.test(path)
const BLOCKED = 'waits: labelled blocked'
const WORKING = /^(claim|agent):./i
const HOLDING = /^((claim|agent):.+|stage:integration|parked|merge-ready)$/i
const testFile = (path) => /(^|\/)(tests?|__tests__)\/|(^|\/)test[-_][^/]*$|[-_.](test|spec)\.[^/]+$|\.bats$/.test(path)
// "a/b/**" is shown as "a/b/"; a longer path keeps its last two parts.
function shown(pattern) {
  const directory = pattern.endsWith('/**')
  const parts = clean(directory ? pattern.slice(0, -3) : pattern).split('/')
  return shorten(`${parts.length > 2 ? `…/${parts.slice(-2).join('/')}` : parts.join('/')}${directory ? '/' : ''}`, MAX_PATH)
}

function readTree(raw, repo) {
  if (raw?.truncated !== false || !Array.isArray(raw.tree)) throw new Error(`incomplete file tree for ${repo}`)
  const files = new Set(), directories = new Set()
  for (const entry of raw.tree) {
    if (typeof entry?.path !== 'string') throw new Error(`incomplete file tree for ${repo}`)
    ;(entry.type === 'tree' ? directories : files).add(entry.path)
  }
  return { files, directories }
}

// The tracked paths a name stands for: itself, else (anywhere) everything it is a path suffix of.
function tracked(path, directory, anywhere, tree) {
  if (wildcard(path)) {
    const globs = [path, ...(anywhere ? [`**/${path}`] : [])].map((glob) => (directory ? `${glob}/**` : glob))
    return globs.filter((glob) => [...tree.files].some((file) => pathMatches(file, glob))).slice(0, 1)
  }
  if (!directory && tree.files.has(path)) return [path]
  if (tree.directories.has(path)) return [`${path}/**`]
  const ends = (entries) => (anywhere ? [...entries].filter((entry) => entry.endsWith(`/${path}`)) : [])
  return [...(directory ? [] : ends(tree.files)), ...ends(tree.directories).map((entry) => `${entry}/**`)]
}

// One code span or bare word to the patterns it names, [] for plain text, or null for something
// path-like that is not read. A path matching nothing may be a file the issue plans to create.
function readName(written, quoted, tree, planned) {
  const name = written.slice(0, MAX_NAME).replace(/^[\s("'“‘[<]+|[\s.,;:!)"'”’\]>]+$/g, '').replace(/^\.\//, '').replace(/(:\d+(-\d+)?|#L\d+(-L?\d+)?)$/, '')
  const path = name.replace(/\/+$/, '')
  if (written.length > MAX_NAME || name.split(/[*?]/).length > MAX_WILDCARDS + 1) return null
  if (name.includes('://')) return /\/(blob|tree)\//.test(name) ? null : []
  // Punctuation is plain text; a glob such as "**/*" is not.
  if (!/[\p{L}\p{N}]|[*?].*\/|\/.*[*?]/u.test(name)) return []
  const names = tracked(path, path !== name, quoted || name.includes('/'), tree)
  if (names.length) return names.length > MAX_MATCHES ? null : names
  if (!/[/\\]|^\S*\.[^\s\d.]\S*$/.test(name) || /^(e\.g|i\.e|\/[\w-]+)$/.test(name)) return []
  if (!/^[\w.@+*?-]+(\/[\w.@+*?-]+)+$/.test(path) || /(^|\/)\.\.?(\/|$)/.test(path)) return null
  if (!hasExtension(path) && !tree.directories.has(path.split('/')[0])) return null
  planned.add(path === name ? path : `${path}/**`)
  return [path === name ? path : `${path}/**`]
}

// Body lines with a flag for those inside a fence, which only a matching marker closes.
function bodyLines(body) {
  let fence = ''
  return body.split(/\r\n|\r|\n/).flatMap((text) => {
    const marker = /^\s*(`{3,}(?=[^`]*$)|~{3,})\s*(.*)$/.exec(text)
    if (!fence && marker) { fence = marker[1]; return [] }
    if (fence && marker && marker[1].startsWith(fence) && !marker[2]) { fence = ''; return [] }
    return [{ text, fenced: fence !== '' }]
  })
}

// The bullets, paragraphs, subheadings and fenced lines under every "Surface" heading.
function surfaceEntries(body) {
  const entries = []
  let level = 0, open = false
  for (const { text, fenced } of bodyLines(body)) {
    const heading = fenced ? null : /^(#{1,6})\s/.exec(text)
    if (heading && (!level || heading[1].length <= level)) {
      level = /^#+\s+surface(\s+#+)?$/i.test(text.trim()) ? heading[1].length : 0
      open = false
      continue
    }
    const alone = heading || fenced
    if (!level || !text.trim()) open = false
    else if (open && !alone && !/^\s*(?:[-*+]|\d+[.)])\s/.test(text)) entries.push(`${entries.pop()} ${text.trim()}`)
    else { entries.push(text.trim()); open = !alone }
  }
  return entries
}

// Paths one issue names, each with the sections named for it, and the number of entries not read
// completely. A region is stated only by § "name" straight after the path; any other § or quoted
// text in the entry leaves its regions unstated, which is `null`.
function readSurface(body, tree) {
  const paths = new Map(), planned = new Set()
  const entries = surfaceEntries(body)
  // Matching is bounded: an oversized section stays unknown.
  if (entries.join('').length > MAX_SURFACE) return { paths, planned: [], unread: entries.length }
  let unread = 0
  for (const entry of entries) {
    const mentions = []
    let complete = true, stated = true, last = null
    for (const [token, span, straight, curly] of entry.replace(/\s+/g, ' ').matchAll(/`([^`]+)`|§ ?(?:"([^"]+)"|“([^”]+)”)|[^\s`]+/gu)) {
      const section = straight ?? curly
      if (section && last) { for (const mention of last) mention.section = section.trim().toLowerCase(); last = null; continue }
      if (span === undefined && /[§"“”]/.test(token)) stated = false
      const names = readName(span ?? token, span !== undefined, tree, planned)
      if (!names) complete = false
      last = names?.length ? names.map((pattern) => ({ pattern, section: null })) : null
      mentions.push(...(last ?? []))
    }
    if (!complete || !mentions.length) unread += 1
    for (const { pattern, section } of mentions) {
      const earlier = paths.get(pattern)
      paths.set(pattern, stated && section && earlier !== null ? (earlier ?? new Set()).add(section) : null)
    }
  }
  return { paths, planned: [...planned], unread }
}

// One name that starts the other may be the same section, so it does not prove two regions.
const differentSections = (left, right) => Boolean(left && right) &&
  [...left].every((a) => [...right].every((b) => !a.startsWith(b) && !b.startsWith(a)))

function compare(left, right) {
  if (left.repo !== right.repo) return { files: [], separate: true }
  const shared = new Map()
  for (const [a, sectionsA] of left.paths) for (const [b, sectionsB] of right.paths) {
    if (!mayOverlap(a, b)) continue
    const file = !wildcard(a) ? a : !wildcard(b) ? b : a.length >= b.length ? a : b
    const separate = !testFile(file) && differentSections(sectionsA, sectionsB)
    shared.set(file, separate && shared.get(file) !== false)
  }
  return { files: [...shared.keys()].sort(), separate: [...shared.values()].every(Boolean) }
}

const ISSUE_URL = /https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/(?:issues|pull)\/(\d+)/

async function readIssues(options) {
  const bodies = new Map()
  const gh = (argv) => {
    const data = JSON.parse(execFileSync('gh', argv, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 64 * 1024 * 1024 }))
    for (const item of [data].flat(2)) if (item?.html_url && item.body !== undefined) bodies.set(item.html_url.toLowerCase(), item.body ?? '')
    return data
  }
  const get = (endpoint, ...extra) => gh(['api', '--hostname', 'github.com', '--method', 'GET', endpoint, ...extra])
  const slate = await resolveSlateInput(options, { gh })
  if (!slate.ok) throw new Error(slate.errors.join('; '))
  const name = (repo, number) => (repo.toLowerCase() === options.repo.toLowerCase() ? `#${number}` : `${repo}#${number}`)
  // Reasons to wait: GitHub's blocked-by links, the issues named on a fixed "Blocked by:" line of
  // the body, such a line that names none, and the blocked label.
  const waits = (issue, body) => {
    const pages = get(`repos/${issue.repository}/issues/${issue.number}/dependencies/blocked_by?per_page=100`, '--paginate', '--slurp')
    if (!Array.isArray(pages) || pages.some((page) => !Array.isArray(page))) throw new Error(`incomplete blocked-by list for ${issue.url}`)
    const written = bodyLines(body).filter(({ text, fenced }) => !fenced && text.startsWith('Blocked by:'))
      .map(({ text }) => [...text.matchAll(new RegExp(`${ISSUE_URL.source}|([\\w.-]{1,100}/[\\w.-]{1,100})?#(\\d+)`, 'g'))]
        .map(([, urlRepo, urlNumber, repo, number]) => `repos/${urlRepo ?? repo ?? issue.repository}/issues/${urlNumber ?? number}`))
    const blockers = [...pages.flat(), ...[...new Set(written.flat())].map((endpoint) => get(endpoint))]
    const open = blockers.flatMap((blocker) => {
      const match = ISSUE_URL.exec(blocker?.html_url)
      if (!match || !['open', 'closed'].includes(blocker.state)) throw new Error(`incomplete blocker data for ${issue.url}`)
      return blocker.state === 'open' ? [`waits on ${name(match[1], match[2])} (open blocker)`] : []
    })
    return [...new Set(open), ...(written.some((references) => !references.length) ? ['a Blocked by: line could not be read'] : []),
      ...(issue.labels.some((label) => label.toLowerCase() === 'blocked') ? [BLOCKED] : [])]
  }
  const trees = new Map()
  const issues = slate.candidates.map((issue) => {
    const body = bodies.get(issue.url.toLowerCase())
    if (typeof body !== 'string') throw new Error(`no issue body returned for ${issue.url}`)
    if (!trees.has(issue.repo)) trees.set(issue.repo, readTree(get(`repos/${issue.repository}/git/trees/HEAD?recursive=1`), issue.repository))
    return { name: name(issue.repository, issue.number), repo: issue.repo, title: issue.title, waits: waits(issue, body),
      holds: issue.labels.filter((label) => HOLDING.test(label)), ...readSurface(body, trees.get(issue.repo)) }
  })
  return { issues, skipped: slate.done.length + slate.excluded.length }
}

function render({ issues, skipped }) {
  const doubt = ({ paths, unread }) => {
    if (!paths.size) return 'files unknown'
    return unread ? `files partly unknown: ${unread} Surface ${unread === 1 ? 'entry' : 'entries'} not read` : ''
  }
  const read = (issue) => !doubt(issue)
  // Each pair is compared once, so both directions agree.
  const overlaps = new Map(issues.map((issue) => [issue, new Map()]))
  issues.forEach((left, index) => issues.slice(index + 1).forEach((right) => {
    const overlap = compare(left, right)
    overlaps.get(left).set(right, overlap)
    overlaps.get(right).set(left, overlap)
  }))
  const cell = (left, right) => {
    if (left === right) return '·'
    const { files, separate } = overlaps.get(left).get(right), complete = read(left) && read(right)
    if (files.length) return `${separate && complete ? '🟨' : '🟥'} ${files.length}`
    return complete || left.repo !== right.repo ? '🟩' : '?'
  }
  // An issue whose labels say it is under way holds its files wherever it is listed; then the
  // listed order decides. Only a green cell against every holder lets an issue start.
  const holding = issues.filter((issue) => issue.holds.length)
  const working = holding.filter((issue) => issue.holds.some((label) => WORKING.test(label)) && !issue.waits.includes(BLOCKED))
  const started = []
  for (const issue of issues) {
    if (issue.holds.length || !read(issue) || issue.waits.length || holding.some((other) => cell(issue, other) !== '🟩')) continue
    started.push(issue)
    holding.push(issue)
  }
  const conflict = (issue, other) => {
    const { files } = overlaps.get(issue).get(other)
    if (files.length) return [`waits on ${other.name}: ${listed(files.map(shown))}`]
    return read(other) || cell(issue, other) === '🟩' ? [] : [`waits on ${other.name}: its files are not fully known`]
  }
  const lines = ['**Overlap preview**: an estimate from each issue\'s `## Surface` section. The checks at dispatch still decide.', '']
  if (issues.length) {
    lines.push(`| | ${issues.map((issue) => issue.name).join(' | ')} |`, `| --- |${' :-: |'.repeat(issues.length)}`)
    for (const issue of issues) {
      lines.push(`| ${issue.name} ${code(shorten(issue.title, MAX_TITLE))} | ${issues.map((other) => cell(issue, other)).join(' | ')} |`)
    }
    lines.push('', '🟩 no shared file · 🟨 shared file, each issue names a different section · 🟥 shared test, same section, or region not stated · number: shared files or directories · ?: files unknown', '')
  } else lines.push('No open issues to compare.', '')
  const planned = issues.filter((issue) => issue.planned.length)
  for (const issue of planned) {
    lines.push(`- ${issue.name}: not matched to a tracked file: ${listed(issue.planned.map((path) => code(shorten(path.replace(/\/\*\*$/, '/'), MAX_PATH))))}`)
  }
  if (planned.length) lines.push('')
  if (skipped) lines.push(`Not shown: ${skipped} closed, \`human\` or \`umbrella\`.`, '')
  lines.push('Only the listed issues are compared, so work in progress that is not in the list is not seen. '
    + 'Only the paths an issue names are compared; phrases such as "and its tests" are not. '
    + 'Blockers come from GitHub\'s blocked-by links, "Blocked by:" lines and the blocked label, and ownership comes from labels; '
    + 'Foreman\'s Depends-on lines and open pull requests are not checked. '
    + 'Issues are taken in the listed order, and another order can give another count.', '', '```diff')
  const width = Math.max(0, ...issues.map((issue) => issue.name.length))
  for (const issue of issues) {
    const label = issue.name.padEnd(width)
    if (issue.holds.length) {
      const state = working.includes(issue) ? 'in progress' : `${issue.waits.includes(BLOCKED) ? 'blocked, ' : ''}holds its files`
      lines.push(`  ${label} ━━━━━━▶ ${state} (${listed(issue.holds.map((entry) => shorten(entry, MAX_TITLE)))})${read(issue) ? '' : `; ${doubt(issue)}`}`)
      continue
    }
    if (started.includes(issue)) { lines.push(`+ ${label} ━━━━━━▶ can start`); continue }
    const reasons = [...(read(issue) ? [] : [doubt(issue)]), ...issue.waits, ...holding.flatMap((other) => conflict(issue, other))]
    reasons.forEach((reason, index) => lines.push(`- ${index ? ' '.repeat(width) : label} ━┛ ${reason}`))
  }
  lines.push(`! useful parallel lanes now: ${working.length + started.length} (${working.length} in progress, ${started.length} can start)`, '```')
  return lines.join('\n')
}

function parse(argv) {
  const options = {}
  for (let i = 0; i < argv.length; i += 2) {
    const key = /^--(repo|issue|issues|milestone)$/.exec(argv[i])?.[1]
    if (!key || argv[i + 1] === undefined || Object.hasOwn(options, key)) throw new Error(`invalid or duplicate option: ${argv[i]}`)
    options[key] = argv[i + 1]
  }
  return options
}

let stage = 2
try {
  const options = parse(process.argv.slice(2))
  // An unusable selection is a usage error; resolveSlateInput rejects it before any read.
  await resolveSlateInput(options, { gh: () => { throw new Error('selection check only') } })
  stage = 1
  console.log(render(await readIssues(options)))
} catch (error) {
  console.error(`overlap-preview: ${error.stderr?.toString().trim() || error.message}`)
  process.exitCode = stage
}
