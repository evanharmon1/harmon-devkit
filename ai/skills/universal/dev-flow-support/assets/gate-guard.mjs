#!/usr/bin/env node
// gate-guard.mjs — flag edits that can weaken a gate (specs/dev-flow-v3.md, "Trust controls").
//   gate-guard.mjs --base <commit id> --head <commit id> [--repo <dir>]   |   gate-guard.mjs --kinds
// It compares the merge base of the two commits with the head through `diff-tree` and `cat-file`, never a textual
// `git diff`, so attributes and diff settings cannot hide an edit. It flags and never blocks. One JSON document:
//   exit 0: {"schema":1,"status":"complete"|"partial","base","merge_base","head",
//    "flags":[{"kind","path","removed","added","lines":{"base":[],"head":[]},"config"?,"deleted"?}],
//    "unscanned":[{"path","reason":"binary"|"too-large"|"symlink"|"submodule"}]}
//   exit 2, wrong arguments, a failed read, a head that is an earlier commit of the base, several merge bases or grafts:
//    {"schema":1,"status":"indeterminate","reason"}, with no "flags" key, so no empty list stands for it.
// `removed`/`added` count lines; `lines` holds at most ten numbers per side (for identical lines, the number
// of one of them). No source text is output. A `path` is branch text: escape it.
// An empty list means "no flagged edit", never "no gate weakened". Covered: Bash, JavaScript and TypeScript,
// Python, YAML, TOML, Terraform, and no other language (Go, Ruby, bats). The tables hold common forms, not all.
// Not seen: code made dead (`if false`, a block comment, a heredoc); an assertion weakened or swapped in the same
// file, or one of several checks on a line; an early exit; a flipped expectation; `|| true`; a limit removed or set
// to 0; Ansible `that:` items; a limit compared across paths; a raise where the text before the number changes too
// (`timeout 30 x` to `retry timeout 60 x`); of two limits with the same text in front, a raise where one takes
// the old value of the other; a marker moved to another line of its file; a lost executable bit outside
// configuration files; a line added outside `tasks:` in a Taskfile (`env:`, `set:`, `silent:`). A calculation
// (`5 * 60 * 1000`) or mixed units (`2m30s`) is read by its first number, so it can be flagged wrongly or missed.
// A path that is not valid UTF-8 is printed inexactly. An assertion whose identical text arrived among another
// file's assertions is not removed. A renamed shell, JavaScript, TypeScript, Python or Terraform test is flagged
// under its old path. The TypeScript, Terraform and Ansible rules are untried on real changes. The fixed lists
// below are governing code: a caller judging a change runs that change's governing commit's copy. It imports
// nothing local.
import { spawnSync } from 'node:child_process'
import { existsSync } from 'node:fs'
import path from 'node:path'

const KINDS = ['assertion-removed', 'skip-added', 'suppression-added', 'limit-raised', 'gate-config-edited']
const MAX_FILE_BYTES = 4 * 1024 * 1024
const MAX_READ_BYTES = 512 * 1024 * 1024

const CONFIG = {
  workflow: /^\.github\/(workflows|actions)\/|^\.gitlab-ci\.yml$/,
  hook: /(^|\/)(\.?lefthook(-local)?\.(ya?ml|toml|json)|\.pre-commit-config\.yaml)$|^\.husky\/|^\.claude\/(hooks\/|settings(\.local)?\.json$)|^\.codex\/(hooks\.json|config\.toml)$|^\.agents\/hooks\.json$|^\.devcontainer\/.*(hook|settings)/,
  policy: /^(\.devflow\.toml|agent-registry\.json|\.foreman\.toml)$/,
  'test-config': /(^|\/)((jest|vitest|vite|playwright)(\.[\w-]+)?\.config\.([cm]?[jt]s|json)|\.?pytest\.(ini|toml)|tox\.ini|setup\.cfg|conftest\.py|\.mocharc[^/]*|package\.json|pyproject\.toml)$/,
  'scanner-config': /(^|\/)(\.gitleaks\.toml|\.gitleaksignore|\.semgrepignore|eslint\.config\.[cm]?[jt]s|\.eslintrc[^/]*|commitlint\.config\.[^/]+|tsconfig[^/]*\.json|ruff\.toml|\.shellcheckrc|\.yamllint[^/]*|\.ansible-lint|\.tflint\.hcl|\.markdownlint[^/]*|\.gitattributes)$/,
  'gate-entry': /(^|\/)([Tt]askfile(\.[\w-]+)?\.ya?ml|Makefile)$|^taskfiles\//,
}
const MANIFEST = /(^|\/)(package\.json|pyproject\.toml)$/
const configOf = (file) => Object.keys(CONFIG).find((name) => CONFIG[name].test(file))
const EXTENSIONS = { sh: /\.(sh|bash|zsh)$/, js: /\.([cm]?[jt]s|[jt]sx)$/, py: /\.py$/, yaml: /\.ya?ml$/, toml: /\.toml$/, tf: /\.(tf|hcl)$/, json: /\.json$/ }
const CODE = ['sh', 'js', 'py', 'yaml', 'toml', 'tf']
const extensionOf = (file) => Object.keys(EXTENSIONS).find((name) => EXTENSIONS[name].test(file))
const hasNoExtension = (file) => !path.posix.basename(file).slice(1).includes('.')
function languageOf(file, text) {
  if (!hasNoExtension(file)) return extensionOf(file)
  const shebang = /^#!.*?\b(bash|sh|zsh|python3?|node)\b/.exec(text)?.[1]
  return shebang && (shebang.startsWith('python') ? 'py' : shebang === 'node' ? 'js' : 'sh')
}
const TEST_PATH = /(^|\/)(test[-_][^/]*|[^/]*_test\.py|[^/]*\.(test|spec)\.[cm]?[jt]sx?|[^/]*\.tftest\.hcl)$|(^|\/)(tests?|__tests__)\//

const JS_ASSERT = /\bassert(\.[A-Za-z]+)?\s*\(|\bexpect\s*\(/
const PY_ASSERT = /^\s*assert\b|\.assert[A-Z_]\w*\s*\(|\bpytest\.raises\s*\(/
const SH_ASSERT = /(^|\|\||&&|;|\)|\{(?=\s)|\bthen\b|\belse\b|\bif\b|!)\s*((expect|assert|check)_\w+\b(?!\s*\(\))|(bad|fail)\s+["'$])/
const ASSERT = {
  sh: [SH_ASSERT, JS_ASSERT, PY_ASSERT], // shell suites embed node and python
  js: [JS_ASSERT],
  py: [PY_ASSERT],
  yaml: [/^\s*(-\s+)?(ansible\.builtin\.)?assert:\s*$/],
  tf: [/^\s*assert\s*\{/],
}
const JS_SKIP = /\b(it|test|describe|context|suite|t)\.(skip|only|todo|fixme|skipIf)\b|\bx(it|describe|test)\s*\(|(?<![.\w])fit\s*\(|\bthis\.skip\s*\(|([{,]|^)\s*(skip|todo)\s*:\s*(true\b|['"`])/
const PY_SKIP = /\bpytest\.mark\.(skip|skipif|xfail)\b|@unittest\.(skip|skipIf|skipUnless|expectedFailure)\b|\b(pytest\.(skip|xfail|importorskip)|self\.skipTest)\s*\(/
const SH_SKIP = /(^|\|\||&&|;|\)|\bthen\b)\s*(skip|skip_case|skip_test)\s+["'$]|\b(echo|printf)\s+["'](SKIP|skip(ped|ping)?)[: ]/
const YAML_SKIP = /^\s*(-\s+)?(continue-on-error:\s*true\b|if:\s*(false|\$\{\{\s*false\s*\}\})\s*$|(ignore_errors?|ignore_unreachable):\s*(true|yes)\b|failed_when:\s*false\b)/i
const skipPatterns = (language, file) => language === 'sh'
  ? (TEST_PATH.test(file) ? [SH_SKIP, JS_SKIP, PY_SKIP] : []) // other scripts print "SKIP" too
  : ({ js: [JS_SKIP], py: [PY_SKIP], yaml: [YAML_SKIP] }[language] ?? [])
const SHELLCHECK = /#\s*shellcheck\s+disable=[\w,-]+/g
const SUPPRESS = {
  sh: [SHELLCHECK],
  js: [/\beslint-disable(-next-line|-line)?([ \t]+[\w@/-]+([ \t]*,[ \t]*[\w@/-]+)*)?/g, /@ts-(ignore|expect-error|nocheck)\b/g, /\b(c8|istanbul|v8) ignore\b/g, /\b(biome|prettier)-ignore\b/g],
  py: [/#\s*(ruff:\s*)?noqa(:[ \t]*[A-Z0-9, ]+)?/g, /#\s*nosec(:[ \t]*[A-Z0-9, ]+|([ \t,]+B\d+)+)?/g, /#\s*type:\s*ignore(\[[^\]]*\])?/g, /#\s*pylint:\s*disable(-next)?(=[\w,-]+)?/g, /pragma:\s*no\s*cover/g],
  yaml: [SHELLCHECK, /#\s*yamllint\s+disable(-line|-file)?( rule:[\w-]+)*/g, /#\s*noqa(:?[ \t]+[\w[\]-]+)?/g],
  toml: [],
  tf: [/(tflint-ignore|tfsec:ignore|trivy:ignore|checkov:skip)[=:]?[ \t]*[\w:.-]*/g],
}
const SCANNER_MARKERS = /\bgitleaks:allow\b|\bnosemgrep\b(:[ \t]*[\w.-]+([ \t]*,[ \t]*[\w.-]+)*)?/g
const LIMIT_WORDS = /time[-_]?out|deadline|max[-_]?wait|elapsed|seconds|minutes|[-_](secs?|ms|mins?)\b/gi
const NUMBER = /(\d[\d_]*(?:\.\d+)?)(?:(ms|m|h|d)\b)?/g
const UNIT = { ms: 0.001, m: 60, h: 3600, d: 86400 } // seconds, also the unit of a bare number
const isComment = (text) => /^(#|\/\/|\/\*|\*(?![^\s/]))/.test(text) // `*)` is a case arm, no comment
const matches = (patterns, line) => !isComment(line.text) && patterns.some((pattern) => pattern.test(line.text))

class Unreadable extends Error {}
const OVERRIDE_ENV = /^GIT_(DIR|WORK_TREE|INDEX_FILE|COMMON_DIR|OBJECT_DIRECTORY|ALTERNATE_OBJECT_DIRECTORIES|PREFIX|(LITERAL|GLOB|NOGLOB|ICASE)_PATHSPECS)$/

function git(repo, args, input) { // environment and grafts handling as in dev-flow-exit.mjs
  const env = { ...process.env, GIT_NO_REPLACE_OBJECTS: '1' }
  for (const key of Object.keys(env)) if (OVERRIDE_ENV.test(key)) delete env[key]
  const result = spawnSync('git', ['--no-replace-objects', '-C', repo, ...args], { env, input, maxBuffer: MAX_READ_BYTES })
  if (result.error || result.status !== 0) throw new Unreadable(`git ${args[0]} failed`)
  return result.stdout
}

function mergeBase(repo, base, head) {
  const dirs = git(repo, ['rev-parse', '--path-format=absolute', '--git-dir', '--git-common-dir']).toString().trim().split('\n')
  if (process.env.GIT_GRAFT_FILE || dirs.some((dir) => existsSync(path.join(dir, 'info', 'grafts')))) throw new Unreadable('grafts override the commit history here')
  for (const id of [base, head]) if (git(repo, ['cat-file', '-t', id]).toString().trim() !== 'commit') throw new Unreadable(`${id} is not a commit`)
  const found = git(repo, ['merge-base', '--all', base, head]).toString().trim().split('\n')
  if (found.length !== 1) throw new Unreadable('more than one merge base')
  if (found[0] === head && base !== head) throw new Unreadable('head is already in base: there is nothing to judge')
  return found[0]
}

function changedEntries(repo, from, to) {
  const fields = git(repo, ['diff-tree', '-r', '-z', '--no-renames', '--no-abbrev', '--ignore-submodules=none', from, to]).toString().split('\0')
  const side = (mode, id) => (/^0+$/.test(id) ? null : { mode, id })
  const entries = []
  for (let i = 0; i + 1 < fields.length; i += 2) {
    const [oldMode, newMode, oldId, newId] = fields[i].slice(1).split(' ')
    entries.push({ path: fields[i + 1], old: side(oldMode, oldId), new: side(newMode, newId) })
  }
  return entries
}

const bucket = (map, key, value) => map.get(key)?.push(value) ?? map.set(key, [value])
// A rename that keeps the blob and the known extension (or has none) changes no gate, unless either
// path is configuration or a test, or it is a submodule: then both sides are judged.
function withoutPureRenames(entries) {
  const key = (file, side) => `${side.id} ${extensionOf(file)}`
  const exempt = (file, side) => side.mode !== '160000' && !configOf(file) && !TEST_PATH.test(file)
  const arrived = new Map()
  for (const entry of entries) if (!entry.old && exempt(entry.path, entry.new)) bucket(arrived, key(entry.path, entry.new), entry)
  const dropped = new Set()
  for (const gone of entries) {
    const twin = !gone.new && exempt(gone.path, gone.old) && arrived.get(key(gone.path, gone.old))?.pop()
    if (twin) dropped.add(gone).add(twin)
  }
  return entries.filter((entry) => !dropped.has(entry))
}

// Every blob that is small enough to judge; null for a larger one.
function readBlobs(repo, ids) {
  const blobs = new Map()
  if (ids.length === 0) return blobs
  const small = git(repo, ['cat-file', '--batch-check'], `${ids.join('\n')}\n`).toString().trim().split('\n').flatMap((row) => {
    const [id, type, size] = row.split(' ')
    if (type !== 'blob') throw new Unreadable(`blob ${id} is missing`)
    if (Number(size) <= MAX_FILE_BYTES) return [id]
    blobs.set(id, null)
    return []
  })
  const out = git(repo, ['cat-file', '--batch'], `${small.join('\n')}\n`)
  let at = 0
  for (const id of small) {
    const end = out.indexOf(0x0a, at)
    const [answer, type, size] = out.subarray(at, end).toString().split(' ')
    at = end + Number(size) + 2
    // Checked again: an object can go missing between the two calls.
    if (answer !== id || type !== 'blob' || out[at - 1] !== 0x0a) throw new Unreadable(`blob ${id} is missing`)
    blobs.set(id, out.subarray(end + 1, at - 1))
  }
  return blobs
}

const normalize = (line) => line.trim().replace(/\s+/g, ' ')
const tally = (keys) => keys.reduce((counts, key) => counts.set(key, (counts.get(key) ?? 0) + 1), new Map())
const take = (counts, key) => counts.get(key) > 0 && Boolean(counts.set(key, counts.get(key) - 1))

// The lines of `mine` that `theirs` does not hold, as {n, text}.
function only(mine, theirs) {
  const spare = tally(theirs.map(normalize))
  return mine.map((raw, index) => ({ n: index + 1, text: normalize(raw) })).filter((line) => !take(spare, line.text) && line.text)
}

function loadFiles(repo, entries) {
  const judged = (file) => configOf(file) || CODE.includes(extensionOf(file)) || hasNoExtension(file)
  const regular = (side) => side && side.mode !== '160000' && side.mode !== '120000'
  const blobs = readBlobs(repo, [...new Set(entries.flatMap((entry) => [entry.old, entry.new].filter(regular).map((side) => side.id)))])
  const read = (file, side) => {
    if (side?.mode === '160000') return { problem: 'submodule' }
    if (side?.mode === '120000') return { problem: judged(file) && 'symlink', text: '' } // a link's text is a path
    if (!side) return { text: '' }
    const blob = blobs.get(side.id)
    if (blob === null) return { problem: 'too-large' } // any file can hold a scanner marker
    if (!blob.includes(0)) return { text: blob.toString() }
    return judged(file) ? { problem: 'binary', text: blob.toString() } : { text: '' }
  }
  const unscanned = []
  const files = entries.map((entry) => {
    const sides = [read(entry.path, entry.old), read(entry.path, entry.new)]
    const reason = sides[1].problem || sides[0].problem
    if (reason) unscanned.push({ path: entry.path, reason })
    const known = sides.every((side) => side.text !== undefined)
    const [before, after] = sides.map((side) => (known ? side.text : ''))
    const [beforeLines, afterLines] = [before, after].map((text) => text.split('\n'))
    const [was, is] = [languageOf(entry.path, before), languageOf(entry.path, after)]
    return {
      path: entry.path, deleted: !entry.new, known, language: is || was, languages: [was || is, is || was],
      before: entry.old ? before : null, after: entry.new ? after : null,
      gone: only(beforeLines, afterLines), came: only(afterLines, beforeLines),
    }
  })
  return { files, unscanned }
}
// An assertion has moved when its text arrived as an assertion of the file it landed in.
function cancelMoves(files) {
  const arrived = new Map()
  for (const file of files) for (const line of file.came) if (matches(ASSERT[file.languages[1]] ?? [], line)) bucket(arrived, line.text, line)
  for (const line of files.flatMap((file) => file.gone)) {
    const twin = arrived.get(line.text)?.pop()
    if (twin) line.moved = twin.moved = true
  }
}

function flag(kind, file, gone, came, extra = {}) {
  const numbers = (lines) => lines.map((line) => line.n).sort((a, b) => a - b).slice(0, 10)
  return { kind, path: file.path, removed: gone.length, added: came.length, lines: { base: numbers(gone), head: numbers(came) }, ...extra }
}

// The lines of `lines` whose suppression markers those of `others` do not match one for one.
function newMarkers(lines, patterns, others, theirs) {
  const keys = (line, list) => list.flatMap((pattern) => [...line.text.matchAll(pattern)].map((found) => found[0].replace(/\s+/g, '')))
  const spare = tally(others.flatMap((line) => keys(line, theirs)))
  return lines.filter((line) => keys(line, patterns).map((key) => take(spare, key)).includes(false))
}
// A limit is the first number after a word that names it. In `timeout -k 10 90`, or `"$timeout_bin" -k`, the 10 is none.
function limitsOf(line) {
  const found = new Map() // by where the number stands: two words can name one
  const text = line.text.replace(/(timeout\w*["}]*)\s+(-k\s*|--kill-after[= ])\S+/gi, '$1')
  for (const word of isComment(text) ? [] : text.matchAll(LIMIT_WORDS)) {
    NUMBER.lastIndex = word.index + word[0].length
    const number = NUMBER.exec(text)
    if (!number) break
    const value = Number(number[1].replaceAll('_', '')) * (UNIT[number[2]] ?? 1)
    found.set(number.index, { line, ahead: text.slice(0, number.index), value })
  }
  return [...found.values()]
}
// The pairs that grew, among limits with the same text in front, paired in file order.
function raisedLimits(gone, came) {
  const arrived = new Map()
  for (const limit of came.flatMap(limitsOf).reverse()) bucket(arrived, limit.ahead, limit)
  return gone.flatMap(limitsOf).flatMap((old) => {
    const next = arrived.get(old.ahead)?.pop()
    return next?.value > old.value ? [[old.line, next.line]] : []
  })
}

// The parts of a package.json or pyproject.toml that steer a gate; null, then reported, if it cannot be followed.
function gatePart(file, text) {
  if (file.endsWith('package.json')) {
    let data
    try { data = JSON.parse(text ?? '{}') } catch { return null }
    return JSON.stringify(['scripts', 'jest', 'mocha', 'eslintConfig', 'lint-staged'].map((key) => data?.[key] ?? null))
  }
  if (/"""|'''/.test(text ?? '')) return null
  const kept = []
  let [table, open, tool] = ['', 0, false] // `open` counts the arrays and inline tables a line is in
  for (const line of (text ?? '').split('\n').map((raw) => raw.trim())) {
    const code = line.replace(/"(\\.|[^"\\])*"|'[^']*'|#.*$/g, (part) => (part[0] === '#' ? '' : '_'))
    if (open === 0) {
      if (code.startsWith('[')) {
        const header = /^\[\[?\s*([\w."' -]+?)\s*\]\]?$/.exec(line.replace(/#.*$/, '').trim())
        if (!header) return null
        table = header[1].replace(/["' ]/g, '')
      }
      tool = /^tool(\.|$)/.test(table) || (!table && /^["']?tool\b/.test(line))
    }
    if (tool && line && !line.startsWith('#')) kept.push(line)
    open += (code.match(/[[{]/g)?.length ?? 0) - (code.match(/[\]}]/g)?.length ?? 0)
  }
  return kept.join('\n')
}
// Each line, blanks and comments aside, with the less indented lines above it: a new owner makes a new line.
function owned(text) {
  const above = []
  return text.split('\n').map((line) => line.trimEnd()).filter((line) => line && !line.trimStart().startsWith('#')).map((line) => {
    const depth = line.length - line.trimStart().length
    while (above.length > 0 && above.at(-1).depth >= depth) above.pop()
    above.push({ depth, line })
    return above.map((entry) => entry.line).join('\n')
  })
}
// Whether every old line of a Taskfile keeps its order and owner, and a target that was there, a
// key under `tasks:`, gains only list entries.
function onlyAdds(file) {
  const wanted = owned(file.before ?? '')
  const old = new Set(wanted)
  let found = 0
  for (const line of owned(file.after)) {
    if (line === wanted[found] && ++found) continue
    const chain = line.split('\n')
    const inside = chain.length > 2 && chain[0].startsWith('tasks:') && !/^-(?!\S)/.test(chain.at(-1).trim())
    if (inside && chain.slice(1).every((_, i) => old.has(chain.slice(0, i + 1).join('\n')))) return false
  }
  return found === wanted.length
}
function configEdited(file, config) {
  if (!file.known || file.after === null) return true // unreadable, deleted or renamed away
  if (config === 'gate-entry') return file.path.endsWith('Makefile') || !onlyAdds(file)
  if (!MANIFEST.test(file.path)) return true
  const [before, after] = [file.before, file.after].map((text) => gatePart(file.path, text))
  return before === null || after === null || before !== after
}

const matching = (file, sides, patterns) => sides.map((lines, side) => lines.filter((line) => matches(patterns(file.languages[side]), line))) // by each side's language
function judge(files) {
  // Only assertions follow moved text: a skip, marker, limit or configuration line counts where it lands.
  const early = files.map((file) => {
    const config = configOf(file.path)
    const raised = (file.language || config) && !MANIFEST.test(file.path) ? raisedLimits(file.gone, file.came) : []
    const skips = matching(file, [file.gone, file.came], (language) => skipPatterns(language, file.path))
    const [oldMarks, newMarks] = file.languages.map((language) => [...(SUPPRESS[language] ?? []), SCANNER_MARKERS]) // theirs: any file
    const added = newMarkers(file.came, newMarks, file.gone, oldMarks)
    return [skips[1].length > 0 && flag('skip-added', file, ...skips),
      added.length > 0 && flag('suppression-added', file, newMarkers(file.gone, oldMarks, file.came, newMarks), added),
      raised.length > 0 && flag('limit-raised', file, raised.map(([old]) => old), raised.map(([, line]) => line)),
      config && configEdited(file, config) && flag('gate-config-edited', file, file.gone, file.came, { config })].filter(Boolean)
  })
  cancelMoves(files)
  const flags = []
  for (const [index, file] of files.entries()) {
    const stayed = [file.gone, file.came].map((lines) => lines.filter((line) => !line.moved))
    const assertions = matching(file, stayed, (language) => ASSERT[language] ?? [])
    const deletedTest = file.deleted && TEST_PATH.test(file.path) && ['sh', 'js', 'py', 'tf'].includes(file.language)
    if (deletedTest) flags.push(flag('assertion-removed', file, ...assertions, { deleted: true }))
    else if (assertions[0].length > assertions[1].length) flags.push(flag('assertion-removed', file, ...assertions))
    flags.push(...early[index])
  }
  return flags
}

function run(argv) {
  if (argv.length === 1 && argv[0] === '--kinds') return { kinds: KINDS, configs: Object.keys(CONFIG) }
  const options = {}
  for (let i = 0; i < argv.length; i += 2) {
    const name = /^--(base|head|repo)$/.exec(argv[i])?.[1]
    if (!name || name in options || !argv[i + 1]) throw new Unreadable('usage: gate-guard.mjs --base <commit id> --head <commit id> [--repo <dir>]')
    options[name] = argv[i + 1]
  }
  const { repo = '.', base, head } = options
  if (![base, head].every((id) => /^([0-9a-f]{40}|[0-9a-f]{64})$/.test(id))) throw new Unreadable('--base and --head must be full commit ids')
  const from = mergeBase(repo, base, head)
  const { files, unscanned } = loadFiles(repo, withoutPureRenames(changedEntries(repo, from, head)))
  return { schema: 1, status: unscanned.length > 0 ? 'partial' : 'complete', base, merge_base: from, head, flags: judge(files), unscanned }
}

try {
  process.stdout.write(`${JSON.stringify(run(process.argv.slice(2)))}\n`)
} catch (error) {
  const reason = error instanceof Unreadable ? error.message : `unexpected ${error.code ?? error.name}`
  process.stdout.write(`${JSON.stringify({ schema: 1, status: 'indeterminate', reason })}\n`)
  process.exitCode = 2
}
