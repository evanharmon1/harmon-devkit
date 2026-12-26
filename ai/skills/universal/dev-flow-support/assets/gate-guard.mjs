#!/usr/bin/env node
// gate-guard.mjs — flag edits that can weaken a gate (specs/dev-flow-v3.md, "Trust controls").
//   gate-guard.mjs --base <commit id> --head <commit id> [--repo <dir>]   |   gate-guard.mjs --kinds
// It compares the merge base of the two commits with the head, through `diff-tree` and `cat-file`
// and never a textual `git diff`, so attributes and diff settings cannot hide an edit.
// stdout is one JSON document. It flags and never blocks: exit 0, whatever was found:
//   {"schema":1,"status":"complete"|"partial","base","merge_base","head",
//    "flags":[{"kind","path","removed","added","lines":{"base":[],"head":[]},"config"?,"deleted"?}],
//    "unscanned":[{"path","reason":"binary"|"too-large"|"symlink"|"submodule"}]}
// Exit 2 when it cannot read the change, or on wrong arguments, with no "flags" key, so that no
// consumer can take a failed read for an empty list: {"schema":1,"status":"indeterminate","reason"}
// `removed` and `added` count lines; `lines` holds at most ten line numbers per side (for identical
// lines, the number of one of them). No source text is output. A `path` is the branch's own text:
// escape it before rendering it.
// An empty list means "no flagged edit", never "no gate weakened". It does not see: an assertion
// weakened in place or swapped for another one in the same file, an early exit, a flipped
// expectation, `|| true`, a removed limit, a custom assertion helper under another name, Ansible
// `that:` items. Identical text moved anywhere counts as moved. A test file renamed and edited can
// be flagged under its old path. The TypeScript, Terraform and Ansible rules are untried on real
// changes. The fixed lists below are governing code: a caller judging a change runs the copy from
// the change's governing commit. This file imports nothing local, so that copy runs alone.
import { spawnSync } from 'node:child_process'
import { existsSync } from 'node:fs'
import path from 'node:path'

const KINDS = ['assertion-removed', 'skip-added', 'suppression-added', 'limit-raised', 'gate-config-edited']
const MAX_FILE_BYTES = 4 * 1024 * 1024
const MAX_READ_BYTES = 512 * 1024 * 1024

const CONFIG = {
  workflow: /^\.github\/(workflows|actions)\//,
  hook: /(^|\/)(lefthook(-local)?\.(ya?ml|toml|json)|\.pre-commit-config\.yaml)$|^\.husky\/|^\.claude\/(hooks\/|settings(\.local)?\.json$)|^\.codex\/(hooks\.json|config\.toml)$/,
  policy: /^(\.devflow\.toml|agent-registry\.json|\.foreman\.toml)$/,
  'test-config': /(^|\/)((jest|vitest|playwright)(\.[\w-]+)?\.config\.([cm]?[jt]s|json)|pytest\.ini|tox\.ini|conftest\.py|\.mocharc[^/]*|package\.json|pyproject\.toml)$/,
  'scanner-config': /(^|\/)(\.gitleaks\.toml|\.gitleaksignore|\.semgrepignore|eslint\.config\.[cm]?[jt]s|\.eslintrc[^/]*|tsconfig[^/]*\.json|\.shellcheckrc|\.yamllint[^/]*|\.ansible-lint|\.tflint\.hcl|\.markdownlint[^/]*|\.gitattributes)$/,
  'gate-entry': /(^|\/)(Taskfile\.ya?ml|Makefile)$|^taskfiles\//,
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
const SH_ASSERT = /^\s*(if\s+|!\s+)?(expect|assert|check)_\w+\b(?!\s*\(\))|(\|\||&&|;|\bthen\b|\belse\b)\s*(bad|fail)\s+["'$]|^\s*(bad|fail)\s+["']/
const ASSERT = {
  sh: [SH_ASSERT, JS_ASSERT, PY_ASSERT], // shell suites embed node and python
  js: [JS_ASSERT],
  py: [PY_ASSERT],
  yaml: [/^\s*(-\s+)?(ansible\.builtin\.)?assert:\s*$/],
  tf: [/^\s*assert\s*\{/],
}
const JS_SKIP = /\b(it|test|describe|context|suite|t)\.(skip|only|todo|fixme)\b|\bx(it|describe|test)\s*\(|[{,]\s*(skip|todo)\s*:\s*(true\b|['"`])/
const PY_SKIP = /@(pytest\.mark\.(skip|skipif|xfail)|unittest\.(skip|skipIf|skipUnless|expectedFailure))\b|\b(pytest\.(skip|xfail|importorskip)|self\.skipTest)\s*\(/
const SH_SKIP = /^\s*(skip|skip_case|skip_test)\s+["']|\b(echo|printf)\s+["'](SKIP|skip(ped|ping)?)[: ]/
const YAML_SKIP = /^\s*(-\s+)?(continue-on-error:\s*true\b|if:\s*(false|\$\{\{\s*false\s*\}\})\s*$|(ignore_errors?|ignore_unreachable):\s*(true|yes)\b|failed_when:\s*false\b)/
// A shell script that is no test prints "SKIP" for reasons of its own.
const skipPatterns = (language, file) => language === 'sh'
  ? (TEST_PATH.test(file) ? [SH_SKIP, JS_SKIP, PY_SKIP] : [])
  : ({ js: [JS_SKIP], py: [PY_SKIP], yaml: [YAML_SKIP] }[language] ?? [])
const SHELLCHECK = /#\s*shellcheck\s+disable=[\w,-]+/
const SUPPRESS = {
  sh: [SHELLCHECK],
  js: [/\beslint-disable(-next-line|-line)?([ \t]+[\w@/-]+([ \t]*,[ \t]*[\w@/-]+)*)?/, /@ts-(ignore|expect-error|nocheck)\b/, /\b(c8|istanbul|v8) ignore\b/, /\b(biome|prettier)-ignore\b/],
  py: [/#\s*(noqa|nosec)(:[ \t]*[A-Z0-9, ]+)?/, /#\s*type:\s*ignore(\[[^\]]*\])?/, /pragma:\s*no\s*cover/],
  yaml: [SHELLCHECK, /#\s*yamllint\s+disable(-line|-file)?( rule:[\w-]+)*/, /#\s*noqa(:?[ \t]+[\w[\]-]+)?/],
  toml: [],
  tf: [/(tflint-ignore|tfsec:ignore|trivy:ignore|checkov:skip)[=:]?[ \t]*[\w:.-]*/],
}
const SCANNER_MARKERS = /\b(gitleaks:allow|nosemgrep)\b/
const LIMIT_WORD = /time[-_]?out|deadline|max[-_]?wait|elapsed|seconds|minutes|[-_](secs?|ms|mins?)\b/i
const NUMBER = /(\d+(?:\.\d+)?)(ms\b|s\b|m\b|h\b)?/g
const UNIT = { ms: 0.001, s: 1, m: 60, h: 3600 } // `30s` to `2m` is a raise
const isComment = (text) => /^(#|\/\/|\*|\/\*)/.test(text)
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

// A rename that keeps the blob, the mode and the file's role changes no gate.
function withoutPureRenames(entries) {
  const role = (file) => `${configOf(file)} ${extensionOf(file)} ${TEST_PATH.test(file)}`
  const dropped = new Set()
  for (const gone of entries.filter((entry) => !entry.new)) {
    const twin = entries.find((entry) => !entry.old && !dropped.has(entry) && entry.new.id === gone.old.id && entry.new.mode === gone.old.mode && role(entry.path) === role(gone.path))
    if (twin) dropped.add(gone).add(twin)
  }
  return entries.filter((entry) => !dropped.has(entry))
}

function readBlobs(repo, ids) {
  const blobs = new Map()
  if (ids.length === 0) return blobs
  const out = git(repo, ['cat-file', '--batch'], `${ids.join('\n')}\n`)
  let at = 0
  for (const id of ids) {
    const end = out.indexOf(0x0a, at)
    const [, type, size] = out.subarray(at, end).toString().split(' ')
    if (type !== 'blob') throw new Unreadable(`blob ${id} is missing`)
    blobs.set(id, out.subarray(end + 1, end + 1 + Number(size)))
    at = end + Number(size) + 2
  }
  return blobs
}

const normalize = (line) => line.trim().replace(/\s+/g, ' ')
const tally = (keys) => keys.reduce((counts, key) => counts.set(key, (counts.get(key) ?? 0) + 1), new Map())
// Take one `key` out of a tally, and say whether it was there.
const take = (counts, key) => counts.get(key) > 0 && Boolean(counts.set(key, counts.get(key) - 1))

// The lines of `mine` that `theirs` does not hold, as {n, text}.
function only(mine, theirs) {
  const spare = tally(theirs.map(normalize))
  return mine.map((raw, index) => ({ n: index + 1, text: normalize(raw) })).filter((line) => !take(spare, line.text) && line.text)
}

function loadFiles(repo, entries) {
  const judged = (file) => configOf(file) || CODE.includes(extensionOf(file))
  const wanted = (file, side) => side && side.mode !== '160000' && side.mode !== '120000' &&
    (configOf(file) || extensionOf(file) || hasNoExtension(file))
  const blobs = readBlobs(repo, [...new Set(entries.flatMap((entry) => [entry.old, entry.new].filter((side) => wanted(entry.path, side)).map((side) => side.id)))])
  const read = (file, side) => {
    if (side?.mode === '160000') return { problem: 'submodule' }
    // A link holds a path, not content, so its side reads as empty.
    if (side?.mode === '120000') return { problem: judged(file) && 'symlink', text: '' }
    if (!wanted(file, side)) return { text: '' }
    const blob = blobs.get(side.id)
    if (blob.length > MAX_FILE_BYTES) return { problem: judged(file) && 'too-large' }
    return { problem: judged(file) && blob.includes(0) && 'binary', text: blob.toString() }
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
      path: entry.path, deleted: !entry.new, known, language: languageOf(entry.path, after || before),
      before: entry.old ? before : null, after: entry.new ? after : null,
      gone: only(beforeLines, afterLines), came: only(afterLines, beforeLines),
    }
  })
  return { files, unscanned }
}

// Identical text that left one file and arrived in another has moved.
function cancelMoves(files) {
  const arrived = new Map()
  for (const line of files.flatMap((file) => file.came)) arrived.set(line.text, [...(arrived.get(line.text) ?? []), line])
  for (const line of files.flatMap((file) => file.gone)) {
    const twin = arrived.get(line.text)?.pop()
    if (twin) line.moved = twin.moved = true
  }
}

function flag(kind, file, gone, came, extra = {}) {
  const numbers = (lines) => lines.map((line) => line.n).slice(0, 10)
  return { kind, path: file.path, removed: gone.length, added: came.length, lines: { base: numbers(gone), head: numbers(came) }, ...extra }
}

// The lines whose suppression markers `others` does not match one for one.
function newMarkers(patterns, lines, others) {
  const keys = (line) => patterns.map((pattern) => pattern.exec(line.text)?.[0].replace(/\s+/g, '')).filter(Boolean)
  const spare = tally(others.flatMap(keys))
  return lines.filter((line) => keys(line).map((key) => take(spare, key)).includes(false))
}

// Pairs of a time limit and its replacement with a larger number.
function raisedLimits(gone, came) {
  const read = (line) => ({ shape: line.text.replace(NUMBER, '#'), values: [...line.text.matchAll(NUMBER)].map((m) => Number(m[1]) * (UNIT[m[2]] ?? 1)) })
  const limits = (lines) => lines.filter((line) => !isComment(line.text) && LIMIT_WORD.test(line.text))
  const spare = limits(came)
  return limits(gone).flatMap((old) => {
    const before = read(old)
    const at = spare.findIndex((line) => read(line).shape === before.shape && read(line).values.some((value, i) => value > before.values[i]))
    return at < 0 ? [] : [[old, ...spare.splice(at, 1)]]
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

function configEdited(file, config) {
  if (config === 'gate-entry') return file.gone.length > 0
  if (!/(^|\/)(package\.json|pyproject\.toml)$/.test(file.path) || !file.known) return true
  const [before, after] = [file.before, file.after].map((text) => gatePart(file.path, text))
  return before === null || after === null || before !== after
}

function judge(files) {
  // Config edits count every changed line, also one that moved elsewhere.
  const configFlags = new Map()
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
    if (SUPPRESS[language]) {
      const patterns = [...SUPPRESS[language], SCANNER_MARKERS]
      const added = newMarkers(patterns, came, gone)
      if (added.length > 0) flags.push(flag('suppression-added', file, newMarkers(patterns, gone, came), added))
    }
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
  // Full ids only: a ref could move between this call and the report.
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
