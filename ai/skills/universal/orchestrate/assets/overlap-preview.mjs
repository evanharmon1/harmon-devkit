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
const MAX_TOKEN = 300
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
const extension = (path) => /[^/]\.([A-Za-z0-9]+)$/.exec(path)?.[1]
const testFile = (path) => /(^|\/)(tests?|__tests__)\/|(^|\/)test[-_][^/]*$|[-_.](test|spec)\.[^/]+$|\.bats$/.test(path)
// "a/b/**" is shown as "a/b/"; a longer path keeps its last two parts.
function shown(pattern) {
  const directory = pattern.endsWith('/**')
  const parts = clean(directory ? pattern.slice(0, -3) : pattern).split('/')
  return shorten(`${parts.length > 2 ? `…/${parts.slice(-2).join('/')}` : parts.join('/')}${directory ? '/' : ''}`, MAX_PATH)
}

function readTree(raw, repo) {
  if (raw?.truncated !== false || !Array.isArray(raw.tree)) throw new Error(`incomplete file tree for ${repo}`)
  const files = new Set(), directories = new Set(), extensions = new Set()
  for (const entry of raw.tree) {
    if (typeof entry?.path !== 'string') throw new Error(`incomplete file tree for ${repo}`)
    if (entry.type === 'tree') { directories.add(entry.path); continue }
    files.add(entry.path)
    if (extension(entry.path)) extensions.add(extension(entry.path))
  }
  return { files, directories, extensions }
}

// One written token to {pattern, found}, or null when it is not a path. A path that matches
// nothing keeps its literal text: two issues may both plan to create that file.
function resolvePath(written, quoted, tree) {
  if (written.length > MAX_TOKEN) return null
  const token = written.replace(/^\.\//, '').replace(/:\d+(-\d+)?$/, '')
  const path = token.replace(/\/+$/, '')
  const directory = path !== token
  const known = tree.extensions.has(extension(path))
  if (!path || /^[/~-]|\\|:\/\/|(^|\/)\.\.?(\/|$)/.test(path)) return null
  if ((path.match(/[*?]/g) ?? []).length > MAX_WILDCARDS) return null
  if (wildcard(path)) {
    if (!path.includes('/') && !known) return null
    const pattern = directory ? `${path}/**` : path
    return { pattern, found: [...tree.files].some((file) => pathMatches(file, pattern)) }
  }
  if (!directory && tree.files.has(path) && (quoted || path.includes('/') || known)) return { pattern: path, found: true }
  if (tree.directories.has(path) && (quoted || token.includes('/'))) return { pattern: `${path}/**`, found: true }
  if (token.includes('/') || known) {
    const matches = [
      ...(directory ? [] : [...tree.files].filter((file) => file.endsWith(`/${path}`))),
      ...[...tree.directories].filter((entry) => entry.endsWith(`/${path}`)).map((entry) => `${entry}/**`),
    ]
    if (matches.length === 1) return { pattern: matches[0], found: true }
  }
  // Prose such as "read/write" or a slash command must not turn an unknown issue into a known one.
  const inTree = path.includes('/') && tree.directories.has(path.split('/')[0])
  if (!inTree && !(known && (quoted || path.includes('/')))) return null
  return { pattern: directory ? `${path}/**` : path, found: false }
}

// The bullets and paragraphs under every "Surface" heading.
function surfaceEntries(body) {
  const entries = []
  let level = 0, fenced = false, open = false
  for (const line of body.split(/\r\n|\r|\n/)) {
    if (/^\s*(```|~~~)/.test(line)) { fenced = !fenced; open = false; continue }
    const heading = fenced ? null : /^(#{1,6})\s/.exec(line)
    if (heading && /^#+\s+surface(\s+#+)?$/i.test(line.trim())) { level = heading[1].length; open = false; continue }
    if (heading && level && heading[1].length <= level) level = 0
    if (!level) continue
    const bullet = /^\s*(?:[-*+]|\d+[.)])\s+/.test(line)
    if (!line.trim()) open = false
    else if (open && !bullet && !heading && !fenced) entries.at(-1).text += ` ${line.trim()}`
    else { entries.push({ bullet, text: line.trim() }); open = !heading && !fenced }
  }
  return entries
}

// Paths one issue names, each with the sections named for it. `null` means the region is not
// stated: only a "§ name" written straight after the path counts, and a "§" anywhere else in
// the entry leaves all of that entry's regions unstated.
function readSurface(body, tree) {
  const paths = new Map(), unmatched = new Set()
  let pathless = 0
  for (const { bullet, text: raw } of surfaceEntries(body)) {
    const text = raw.replace(/https?:\/\/[^\s)>]+/g, ' ').replace(/\s+/g, ' ')
    const mentions = []
    let loose = false, end = -1
    for (const match of text.matchAll(/`([^`]+)`|§\s*(?=("[^"]+"|“[^”]+”|[^\s,;:()`§][^,;:()`§]*)?)|[\w.@*?+-]+(?:\/[\w.@*?+-]+)*\/?/gu)) {
      if (match[0].startsWith('§')) {
        const section = match[2]?.replace(/["“”]/g, '').split(/\s+(?:and|or|[-–—])\s+/)[0].trim().toLowerCase()
        if (section && end >= 0 && /^[\s(,–—-]*$/.test(text.slice(end, match.index))) mentions.at(-1).section = section
        else loose = true
        end = -1
        continue
      }
      const quoted = match[1] !== undefined
      if (!quoted && match[0].length > MAX_TOKEN) { end = -1; continue }
      const words = quoted ? match[1].trim().split(/\s+/) : [match[0].replace(/^\*+|[*.]+$/g, '')]
      end = -1
      for (const word of words) {
        const path = resolvePath(word, quoted && words.length === 1, tree)
        if (!path) continue
        mentions.push({ pattern: path.pattern, section: null })
        if (!path.found) unmatched.add(path.pattern)
        end = match.index + match[0].length
      }
    }
    if (bullet && !mentions.length) pathless += 1
    for (const { pattern, section } of mentions) {
      const earlier = paths.get(pattern)
      if (loose || !section || earlier === null) paths.set(pattern, null)
      else paths.set(pattern, (earlier ?? new Set()).add(section))
    }
  }
  return { paths, unmatched: [...unmatched], pathless }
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
  const trees = new Map()
  const issues = slate.candidates.map((issue) => {
    const body = bodies.get(issue.url.toLowerCase())
    if (typeof body !== 'string') throw new Error(`no issue body returned for ${issue.url}`)
    if (!trees.has(issue.repo)) trees.set(issue.repo, readTree(get(`repos/${issue.repository}/git/trees/HEAD?recursive=1`), issue.repository))
    const pages = get(`repos/${issue.repository}/issues/${issue.number}/dependencies/blocked_by?per_page=100`, '--paginate', '--slurp')
    if (!Array.isArray(pages) || pages.some((page) => !Array.isArray(page))) throw new Error(`incomplete blocked-by list for ${issue.url}`)
    const blockers = pages.flat().map((blocker) => {
      const match = /^https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/(?:issues|pull)\/(\d+)$/.exec(blocker?.html_url)
      if (!match || !['open', 'closed'].includes(blocker.state)) throw new Error(`incomplete blocked-by list for ${issue.url}`)
      return { state: blocker.state, name: name(match[1], match[2]) }
    }).filter((blocker) => blocker.state === 'open').map((blocker) => blocker.name)
    return { name: name(issue.repository, issue.number), repo: issue.repo, title: issue.title, blockers, ...readSurface(body, trees.get(issue.repo)) }
  })
  return { issues, skipped: slate.done.length + slate.excluded.length }
}

function render({ issues, skipped }) {
  const known = (issue) => issue.paths.size > 0
  const overlaps = new Map(issues.map((left) => [left, new Map(issues.filter((right) => right !== left && known(left) && known(right))
    .map((right) => [right, compare(left, right)]))]))
  const cell = (left, right) => {
    if (left === right) return '·'
    const overlap = overlaps.get(left).get(right)
    if (!overlap) return '?'
    return overlap.files.length ? `${overlap.separate ? '🟨' : '🟥'} ${overlap.files.length}` : '🟩'
  }
  const started = []
  for (const issue of issues) {
    if (known(issue) && !issue.blockers.length && started.every((other) => !overlaps.get(issue).get(other).files.length)) started.push(issue)
  }
  const lines = ['**Overlap preview**: an estimate from each issue\'s `## Surface` section. The checks at dispatch still decide.', '']
  if (issues.length) {
    lines.push(`| | ${issues.map((issue) => issue.name).join(' | ')} |`, `| --- |${' :-: |'.repeat(issues.length)}`)
    for (const issue of issues) {
      lines.push(`| ${issue.name} ${code(shorten(issue.title, MAX_TITLE))} | ${issues.map((other) => cell(issue, other)).join(' | ')} |`)
    }
    lines.push('', '🟩 no shared file · 🟨 shared file, each issue names a different section · 🟥 shared test, same section, or region not stated · number: shared files or directories · ?: files unknown', '')
  } else lines.push('No open issues to compare.', '')
  for (const issue of issues) {
    const notes = [
      ...(issue.unmatched.length ? [`not matched to one tracked file: ${listed(issue.unmatched.map((path) => code(shorten(path.replace(/\/\*\*$/, '/'), MAX_PATH))))}`] : []),
      ...(issue.pathless ? [`Surface entries without a path: ${issue.pathless}`] : []),
    ]
    if (notes.length) lines.push(`- ${issue.name}: ${notes.join('; ')}`)
  }
  if (issues.some((issue) => issue.unmatched.length || issue.pathless)) lines.push('')
  if (skipped) lines.push(`Not shown: ${skipped} closed, \`human\` or \`umbrella\`.`, '')
  lines.push('Issues are taken in the listed order; another order can give another count. Only GitHub\'s own blocked-by links are read, not a `Blocked by:` line in an issue.', '', '```diff')
  const width = Math.max(0, ...issues.map((issue) => issue.name.length))
  for (const issue of issues) {
    const label = issue.name.padEnd(width)
    if (started.includes(issue)) { lines.push(`+ ${label} ━━━━━━▶ can start`); continue }
    const reasons = [
      ...(known(issue) ? [] : ['files unknown']),
      ...issue.blockers.map((blocker) => `waits on ${blocker} (open blocker)`),
      ...started.filter((other) => overlaps.get(issue).get(other)?.files.length)
        .map((other) => `waits on ${other.name}: ${listed(overlaps.get(issue).get(other).files.map(shown))}`),
    ]
    reasons.forEach((reason, index) => lines.push(`- ${index ? ' '.repeat(width) : label} ━┛ ${reason}`))
  }
  lines.push(`! useful parallel lanes now: ${started.length}`, '```')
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
