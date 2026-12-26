#!/usr/bin/env node
// gate-guard.mjs — flag edits that can weaken a gate (specs/dev-flow-v3.md, "Trust controls").
//   gate-guard.mjs --base <commit id> --head <commit id> [--repo <dir>]   |   gate-guard.mjs --kinds
// It compares the merge base of the two commits with the head through `diff-tree` and `cat-file`,
// never a textual `git diff`, so attributes and diff settings cannot hide an edit. stdout is one
// JSON document. It flags and never blocks: exit 0, whatever was found:
//   {"schema":1,"status":"complete"|"partial","base","merge_base","head",
//    "flags":[{"kind","path","removed","added","lines":{"base":[],"head":[]},"config"?,"deleted"?}],
//    "unscanned":[{"path","reason":"binary"|"too-large"|"symlink"|"submodule"}]}
// Exit 2 when it cannot read the change, or on wrong arguments: {"schema":1,"status":
// "indeterminate","reason"}, with no "flags" key, so a failed read is never an empty list.
// `removed`/`added` count lines; `lines` holds at most ten numbers per side (for identical lines,
// the number of one of them). No source text is output. A `path` is branch text: escape it.
// An empty list means "no flagged edit", never "no gate weakened". Covered: Bash, JavaScript and
// TypeScript, Python, YAML, TOML, Terraform; no other language (Go, Ruby, bats and more). The
// tables hold common forms, not all. It does not see: code made dead (`if false`, a block comment,
// a heredoc), an assertion weakened in place or swapped for another in the same file, an early
// exit, a flipped expectation, `|| true`, a removed limit, Ansible `that:` items. Identical text
// moved between code files counts as moved. A test file renamed and edited can be flagged under
// its old path. The TypeScript, Terraform and Ansible rules are untried on real changes. The fixed
// lists below are governing code: a caller judging a change runs the copy from that change's
// governing commit. This file imports nothing local, so that copy runs alone.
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
  'test-config': /(^|\/)((jest|vitest|vite|playwright)(\.[\w-]+)?\.config\.([cm]?[jt]s|json)|pytest\.ini|tox\.ini|setup\.cfg|conftest\.py|\.mocharc[^/]*|package\.json|pyproject\.toml)$/,
  'scanner-config': /(^|\/)(\.gitleaks\.toml|\.gitleaksignore|\.semgrepignore|eslint\.config\.[cm]?[jt]s|\.eslintrc[^/]*|commitlint\.config\.[^/]+|tsconfig[^/]*\.json|ruff\.toml|\.shellcheckrc|\.yamllint[^/]*|\.ansible-lint|\.tflint\.hcl|\.markdownlint[^/]*|\.gitattributes)$/,
  'gate-entry': /(^|\/)([Tt]askfile\.ya?ml|Makefile)$|^taskfiles\//,
}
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
const SHELLCHECK = /#\s*shellcheck\s+disable=[\w,-]+/
const SUPPRESS = {
  sh: [SHELLCHECK],
  js: [/\beslint-disable(-next-line|-line)?([ \t]+[\w@/-]+([ \t]*,[ \t]*[\w@/-]+)*)?/, /@ts-(ignore|expect-error|nocheck)\b/, /\b(c8|istanbul|v8) ignore\b/, /\b(biome|prettier)-ignore\b/],
  py: [/#\s*(ruff:\s*)?noqa(:[ \t]*[A-Z0-9, ]+)?/, /#\s*nosec(:[ \t]*[A-Z0-9, ]+)?/, /#\s*type:\s*ignore(\[[^\]]*\])?/, /#\s*pylint:\s*disable(-next)?(=[\w,-]+)?/, /pragma:\s*no\s*cover/],
  yaml: [SHELLCHECK, /#\s*yamllint\s+disable(-line|-file)?( rule:[\w-]+)*/, /#\s*noqa(:?[ \t]+[\w[\]-]+)?/],
  toml: [],
  tf: [/(tflint-ignore|tfsec:ignore|trivy:ignore|checkov:skip)[=:]?[ \t]*[\w:.-]*/],
}
const SCANNER_MARKERS = /\b(gitleaks:allow|nosemgrep)\b/
const LIMIT_WORDS = /time[-_]?out|deadline|max[-_]?wait|elapsed|seconds|minutes|[-_](secs?|ms|mins?)\b/gi
const NUMBER = /(\d[\d_]*(?:\.\d+)?)(?:(ms|m|h)\b)?/g
const UNIT = { ms: 0.001, m: 60, h: 3600 } // seconds, also the unit of a bare number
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
// A rename that keeps the blob, the mode and the test role changes no gate, unless
// either path is configuration: then both sides are judged.
function withoutPureRenames(entries) {
  const key = (file, side) => `${side.id} ${side.mode} ${extensionOf(file)} ${TEST_PATH.test(file)}`
  const arrived = new Map()
  for (const entry of entries) if (!entry.old && !configOf(entry.path)) bucket(arrived, key(entry.path, entry.new), entry)
  const dropped = new Set()
  for (const gone of entries) {
    const twin = !gone.new && !configOf(gone.path) && arrived.get(key(gone.path, gone.old))?.pop()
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
    const size = Number(out.subarray(at, end).toString().split(' ')[2])
    blobs.set(id, out.subarray(end + 1, end + 1 + size))
    at = end + size + 2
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
    return {
      path: entry.path, deleted: !entry.new, known, language: languageOf(entry.path, after) || languageOf(entry.path, before),
      before: entry.old ? before : null, after: entry.new ? after : null,
      gone: only(beforeLines, afterLines), came: only(afterLines, beforeLines),
    }
  })
  return { files, unscanned }
}

// Identical text that left one code file and arrived in another has moved.
function cancelMoves(files) {
  const code = files.filter((file) => CODE.includes(file.language))
  const arrived = new Map()
  for (const file of code) for (const line of file.came) bucket(arrived, line.text, line)
  for (const line of code.flatMap((file) => file.gone)) {
    const twin = arrived.get(line.text)?.pop()
    if (twin) line.moved = twin.moved = true
  }
}

function flag(kind, file, gone, came, extra = {}) {
  const numbers = (lines) => lines.map((line) => line.n).sort((a, b) => a - b).slice(0, 10)
  return { kind, path: file.path, removed: gone.length, added: came.length, lines: { base: numbers(gone), head: numbers(came) }, ...extra }
}

// The lines whose suppression markers `others` does not match one for one.
function newMarkers(patterns, lines, others) {
  const keys = (line) => patterns.map((pattern) => pattern.exec(line.text)?.[0].replace(/\s+/g, '')).filter(Boolean)
  const spare = tally(others.flatMap(keys))
  return lines.filter((line) => keys(line).map((key) => take(spare, key)).includes(false))
}

// A limit is the first number after a word that names it.
function limitsOf(line) {
  const found = new Map() // by where the number stands: two words can name one
  for (const word of isComment(line.text) ? [] : line.text.matchAll(LIMIT_WORDS)) {
    NUMBER.lastIndex = word.index + word[0].length
    const number = NUMBER.exec(line.text)
    if (!number) break
    const value = Number(number[1].replaceAll('_', '')) * (UNIT[number[2]] ?? 1)
    found.set(number.index, { line, ahead: line.text.slice(0, number.index), value })
  }
  return [...found.values()]
}

// Pairs of a removed limit and a larger one with the same text in front of it.
function raisedLimits(gone, came) {
  const arrived = new Map()
  for (const limit of came.flatMap(limitsOf).sort((a, b) => b.value - a.value)) bucket(arrived, limit.ahead, limit)
  return gone.flatMap(limitsOf).sort((a, b) => a.value - b.value).flatMap((old) => {
    const rest = arrived.get(old.ahead) ?? []
    while (rest.length > 0 && rest.at(-1).value <= old.value) rest.pop()
    return rest.length > 0 ? [[old.line, rest.pop().line]] : []
  })
}

// The parts of a package.json or pyproject.toml that steer a gate; null when
// the text cannot be followed, which is then reported.
function gatePart(file, text) {
  if (file.endsWith('package.json')) {
    let data
    try { data = JSON.parse(text ?? '{}') } catch { return null }
    return JSON.stringify(['scripts', 'jest', 'mocha', 'eslintConfig', 'lint-staged'].map((key) => data?.[key] ?? null))
  }
  if (/"""|'''/.test(text ?? '')) return null
  let table = ''
  const kept = []
  for (const line of (text ?? '').split('\n').map((raw) => raw.trim())) {
    const bare = line.replace(/#.*$/, '').trim()
    if (bare.startsWith('[') && !bare.includes(',')) {
      const header = /^\[\[?\s*([\w."' -]+?)\s*\]\]?$/.exec(bare)
      if (!header) return null
      table = header[1].replace(/["' ]/g, '')
    }
    if (line && !line.startsWith('#') && (/^tool(\.|$)/.test(table) || (!table && /^["']?tool\b/.test(line)))) kept.push(line)
  }
  return kept.join('\n')
}

// Each line that is no blank and no comment, with the less indented lines above
// it: a line that gets another owner is another line.
function owned(text) {
  const above = []
  return text.split('\n').map((line) => line.trimEnd()).filter((line) => line && !line.trimStart().startsWith('#')).map((line) => {
    const depth = line.length - line.trimStart().length
    while (above.length > 0 && above.at(-1).depth >= depth) above.pop()
    above.push({ depth, line })
    return above.map((entry) => entry.line).join('\n')
  })
}

// Whether every old line is still there, in order: the change only adds.
function onlyAdds(before, after) {
  const wanted = owned(before)
  let found = 0
  for (const line of owned(after)) if (line === wanted[found]) found++
  return found === wanted.length
}

function configEdited(file, config) {
  if (!file.known || file.after === null) return true // unreadable, deleted or renamed away
  if (config === 'gate-entry') return !onlyAdds(file.before ?? '', file.after)
  if (!/(^|\/)(package\.json|pyproject\.toml)$/.test(file.path)) return true
  const [before, after] = [file.before, file.after].map((text) => gatePart(file.path, text))
  return before === null || after === null || before !== after
}

function judge(files) {
  const configFlags = new Map() // counted before moves cancel: a moved config line is an edit
  for (const file of files) {
    const config = configOf(file.path)
    if (config && configEdited(file, config)) configFlags.set(file, flag('gate-config-edited', file, file.gone, file.came, { config }))
  }
  cancelMoves(files)
  const flags = []
  for (const file of files) {
    const { language } = file
    const [gone, came] = [file.gone, file.came].map((lines) => lines.filter((line) => !line.moved))
    const matching = (patterns) => [gone, came].map((lines) => lines.filter((line) => matches(patterns, line)))
    const assertions = matching(ASSERT[language] ?? [])
    const deletedTest = file.deleted && TEST_PATH.test(file.path) && ['sh', 'js', 'py', 'tf'].includes(language)
    if (deletedTest) flags.push(flag('assertion-removed', file, ...assertions, { deleted: true }))
    else if (assertions[0].length > assertions[1].length) flags.push(flag('assertion-removed', file, ...assertions))
    const skips = matching(skipPatterns(language, file.path))
    if (skips[1].length > 0) flags.push(flag('skip-added', file, ...skips))
    const patterns = [...(SUPPRESS[language] ?? []), SCANNER_MARKERS] // honoured in every file
    const added = newMarkers(patterns, came, gone)
    if (added.length > 0) flags.push(flag('suppression-added', file, newMarkers(patterns, gone, came), added))
    const raised = language || configOf(file.path) ? raisedLimits(gone, came) : []
    if (raised.length > 0) flags.push(flag('limit-raised', file, raised.map(([old]) => old), raised.map(([, line]) => line)))
    if (configFlags.has(file)) flags.push(configFlags.get(file))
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
