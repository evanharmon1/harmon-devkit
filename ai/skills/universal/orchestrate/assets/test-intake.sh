#!/usr/bin/env bash
# Offline tests for intake.mjs and intake-questions.json: the real command in a scratch clone
# whose policy differs from every built-in default, so a copied literal cannot pass.
set -euo pipefail
asset_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
node --input-type=module - "$asset_dir" <<'NODE'
import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { execFileSync, spawnSync } from 'node:child_process'

const assets = process.argv[2]
process.argv[1] = assets
const { DEFAULT_SESSION_DEFAULTS, SESSION_DEFAULT_ENUMS } = await import(join(assets, '../../dev-flow-support/assets/devflow-policy.mjs'))
const catalogue = JSON.parse(readFileSync(join(assets, 'intake-questions.json'), 'utf8'))
const byId = Object.fromEntries(catalogue.questions.map((question) => [question.id, question]))
const repo = mkdtempSync(join(tmpdir(), 'intake-'))
let failed = 0
// Every check runs, so one failure does not hide the others.
function check(name, body) {
  try { body(); console.log(`PASS: ${name}`) } catch (error) { failed += 1; console.log(`FAIL: ${name}: ${error.message}`) }
}

const SESSION = {
  dispatch_order: 'smallest', refill_freed_slot: false, mid_session_additions: 'ask', on_usage_limit: 'wrap-up',
  follow_up_filing: 'ask-each-time', always_ask: ['scope-changes', 'cap-overrides', 'family-fallback'],
  lane_permission_prompts: 'ask-operator', escalation_channel: 'chat-only',
  teardown_after_merge: { branches: false, worktrees: true, tabs: false }, run_retro: false,
  status_board_cadence_minutes: 45, status_board_style: 'table-only',
}
const toml = (value) => value && typeof value === 'object' && !Array.isArray(value)
  ? `{ ${Object.entries(value).map(([key, item]) => `${key} = ${item}`).join(', ')} }` : JSON.stringify(value)
const shipped = readFileSync(join(assets, '../../../../../.devflow.toml'), 'utf8')
  .replace(/^\[session_defaults\]\n(?:(?!\[).*\n)*/m, '')
const policyFile = join(repo, '.devflow.toml')
const POLICY = `${shipped}\n[session_defaults]\n${Object.entries(SESSION).map(([key, value]) => `${key} = ${toml(value)}`).join('\n')}\n`
writeFileSync(policyFile, POLICY)
function underPolicy(text, body) {
  assert.notEqual(text, POLICY, 'the policy variant changed nothing')
  writeFileSync(policyFile, text)
  try { body() } finally { writeFileSync(policyFile, POLICY) }
}
const V3_POLICY = readFileSync(join(assets, '../../../../schemas/fixtures/devflow-conformance/v3/base.toml'), 'utf8')
execFileSync('git', ['init', '-q', repo])
execFileSync('git', ['-C', repo, 'remote', 'add', 'origin', 'https://github.com/Example/Repo'])

function run(...args) {
  const result = spawnSync(process.execPath, [join(assets, 'intake.mjs'), ...args, '--repo-root', repo], { encoding: 'utf8' })
  assert.doesNotMatch(result.stderr, /TypeError|\n\s+at /, 'an input error leaked a stack trace')
  return result
}
function ok(...args) {
  const result = run(...args)
  assert.equal(result.status, 0, result.stderr)
  return result.stdout
}
function refused(pattern, ...args) {
  const result = run(...args)
  assert.equal(result.status, 1, `expected a refusal: ${result.stdout}`)
  assert.equal(result.stdout, '')
  assert.match(result.stderr, pattern)
}
let files = 0
function answers(given, mode = 'customize') {
  const file = join(repo, `answers-${files += 1}.json`)
  writeFileSync(file, JSON.stringify({ mode, answers: given }))
  return ['--answers', file, '--at', '2026-12-22']
}
function slate(id, at, pins, planRepo = 'example/repo') {
  mkdirSync(join(repo, '.git/dev-flow-v2/slates', id), { recursive: true })
  writeFileSync(join(repo, '.git/dev-flow-v2/slates', id, 'plan.json'), typeof pins === 'string' ? pins
    : JSON.stringify({ slate_id: id, revisions: [{ at, plan: { ...(planRepo ? { repo: planRepo } : {}), policy: { operator_pins: pins } } }] }))
}
const pinsFor = (given, mode) => JSON.parse(ok('pins', ...answers(given, mode)))

// A question the catalogue may leave without a policy key, because the policy has none.
const NO_POLICY = ['excluded-issues', 'extra-ordering', 'operator-presence', 'rigor-exceptions', 'session-end', 'slate']

try {
  check('every question has an explanation, options and a default from one stated source', () => {
    assert.equal(Object.keys(byId).length, catalogue.questions.length, 'question ids are unique')
    for (const { id, question, explanation, options, options_from: from, default: source } of catalogue.questions) {
      assert.ok(/^[a-z]+(-[a-z]+)*$/.test(id) && id !== 'recorded', `${id}: usable as a pin name`)
      for (const text of [question, explanation]) assert.ok(typeof text === 'string' && text.trim(), `${id}: text`)
      assert.ok((options?.length > 0) !== (typeof from === 'string'), `${id}: options, or the policy key that lists them`)
      for (const option of options ?? []) assert.ok(option.value !== undefined && option.label, `${id}: option`)
      const literal = Object.hasOwn(source, 'value')
      assert.deepEqual(Object.keys(source).sort(), literal ? ['no_policy_value', 'value'] : ['policy'], `${id}: one default source`)
      assert.equal(literal, NO_POLICY.includes(id), `${id}: a literal default needs a question without a policy key`)
      if (literal) assert.ok(source.no_policy_value.trim(), `${id}: the reason`)
    }
  })

  check('every session-defaults key has its question, offering exactly the values the policy accepts', () => {
    for (const key of Object.keys(DEFAULT_SESSION_DEFAULTS)) {
      const found = catalogue.questions.filter((question) => question.default.policy === `session_defaults.${key}`)
      assert.equal(found.length, 1, key)
      const allowed = SESSION_DEFAULT_ENUMS[key]
      if (allowed) assert.deepEqual(found[0].options.map(({ value }) => value).sort(), [...allowed].sort(), key)
    }
  })

  check('the intake asks neither for the orchestrator model nor for the merge queue order', () => {
    for (const entry of catalogue.questions) {
      assert.doesNotMatch(`${entry.id} ${entry.question}`, /merge.?queue|orchestrator'?s? (own )?model|which model/i, entry.id)
      assert.doesNotMatch(JSON.stringify(entry.default), /roles\.orchestrator|merge_queue/, entry.id)
    }
  })

  check('the gate question comes first and every named policy key resolves to its default', () => {
    const first = JSON.parse(ok('questions'))
    assert.equal(first.status, 'ask')
    assert.deepEqual(catalogue.gate.options.map(({ value }) => value), ['defaults', 'last-slate', 'customize'])
    assert.deepEqual([...new Set(first.questions.map(({ group }) => group))], ['scope', 'rigor'])
    const rigor = first.questions.find(({ id }) => id === 'rigor')
    assert.equal(rigor.default, 'standard')
    assert.match(rigor.options.find(({ value }) => value === 'deep').label, /5 challenge, 5 review, 6 integration/)
    const rest = JSON.parse(ok('questions', '--rigor', 'forensic'))
    assert.equal(rest.gate, undefined)
    const all = Object.fromEntries([...first.questions, ...rest.questions].map((question) => [question.id, question]))
    assert.deepEqual(Object.keys(all).sort(), Object.keys(byId).sort())
    for (const { id, default: source } of catalogue.questions) {
      const key = /^session_defaults\.(.+)$/.exec(source.policy)?.[1]
      if (key) assert.deepEqual(all[id].default, SESSION[key], id)
    }
    assert.equal(all['parallel-lanes'].default, 6, 'the capacity default follows the chosen rigor')
    assert.equal(all.challenger.default.tier, 'apex')
    assert.deepEqual(all['gating-bots'].default, ['codex-cloud'])
    // No question is exempt: a list marks every member of its default, any other question one option.
    for (const question of Object.values(all)) {
      const marked = question.options.filter(({ recommended }) => recommended).map(({ value }) => value)
      if (Array.isArray(question.default)) assert.deepEqual(marked.sort(), [...question.default].sort(), question.id)
      else assert.equal(marked.length, 1, `${question.id}: one recommended default`)
      assert.ok(question.default_text, question.id)
    }
    assert.deepEqual(all.teardown.options[0], { value: 'default', label: 'The policy\'s setting', recommended: true }, 'a policy value no option has')
  })

  check('the shared classifier says which review bots the policy requires', () => {
    const integration = (body) => POLICY.replace(/^finder = \[\n(?: {2}.*\n)*\]\n/m, `${body}\n`)
    for (const text of [integration('finder = [{ id = "codex-cloud", trigger = "@codex review" }]'),
      integration('finders = ["codex-cloud", "greptile"]\nfinder = [{ id = "greptile", gates = false, trigger = "@greptileai" }]')]) {
      underPolicy(text, () => {
        assert.match(ok('card', '--unattended'), /^ {2}gating-bots: codex-cloud$/m)
        refused(/policy requires codex-cloud/, 'pins', ...answers({ 'review-bots': [], 'gating-bots': [] }))
      })
    }
    // A bot the policy disables is neither offered as triggered nor accepted as gating.
    const bots = (id) => JSON.parse(ok('questions', '--rigor', 'standard')).questions.find((question) => question.id === id)
    underPolicy(integration('finder = [{ id = "codex-cloud", trigger = "@codex review" }, { id = "greptile", gates = false, budget = 0, trigger = "@greptileai" }]'), () => {
      assert.match(ok('card', '--unattended'), /^ {2}review-bots: codex-cloud\n {2}gating-bots: codex-cloud$/m)
      assert.deepEqual(bots('review-bots').options.map(({ value }) => value), ['codex-cloud'])
      for (const id of ['review-bots', 'gating-bots']) refused(/must list some of: codex-cloud$/m, 'pins', ...answers({ [id]: ['codex-cloud', 'greptile'] }))
    })
    underPolicy(POLICY.replace(/^(integration\s*=\s*)\d+/gm, '$10'), () => {
      assert.match(ok('card', '--unattended'), /^ {2}review-bots: none\n {2}gating-bots: none$/m)
      assert.deepEqual(bots('gating-bots').options.map(({ value }) => value), ['default'])
      refused(/must list some of: none$/m, 'pins', ...answers({ 'gating-bots': ['codex-cloud'] }))
    })
  })

  check('a schema v3 policy is refused as indeterminate, a broken one as invalid', () => {
    for (const [text, reason] of [[V3_POLICY, /^refused: schema v3 policy accepted, but the stage cannot operate under it yet/], ['schema_version = 3\n', /^refused: /]]) {
      underPolicy(text, () => {
        for (const command of [['card', '--unattended'], ['pins', '--unattended'], ['questions']]) refused(reason, ...command)
      })
    }
  })

  check('a rigor level the policy orders but does not define is not offered', () => {
    underPolicy(POLICY.replace(/^\[rigor\.cursory\]\n(?:(?!\[).*\n)*/m, ''), () => {
      const { questions } = JSON.parse(ok('questions'))
      assert.deepEqual(questions.find(({ id }) => id === 'rigor').options.map(({ value }) => value), ['light', 'standard', 'thorough', 'deep', 'forensic'])
      refused(/answer to rigor: must be one of: light, /, 'pins', ...answers({ rigor: 'cursory' }))
    })
  })

  check('a start in a subdirectory reads the policy and the state of the whole repository', () => {
    const from = (directory, ...args) => spawnSync(process.execPath, [join(assets, 'intake.mjs'), ...args], { cwd: directory, encoding: 'utf8' })
    const inside = join(repo, 'docs/guides')
    mkdirSync(inside, { recursive: true })
    const card = ['card', '--unattended', '--at', '2026-12-22']
    assert.equal(from(inside, ...card).stdout, ok(...card))
    const outside = mkdtempSync(join(tmpdir(), 'intake-outside-'))
    try {
      const result = from(outside, ...card)
      assert.equal(result.status, 1)
      assert.equal(result.stdout, '')
      assert.match(result.stderr, /^refused: .* is not inside the working tree of a repository$/m)
    } finally { rmSync(outside, { recursive: true }) }
  })

  check('numbers are independent and retain their sources, even at the default', () => {
    const text = ok('card', ...answers({ rigor: 'deep', 'parallel-lanes': 2, retro: false, 'board-minutes': 'default', 'always-ask': ['family-fallback', 'cap-overrides', 'scope-changes'] }))
    assert.match(text, /^\* rigor: deep \(default standard\)$/m)
    assert.match(text, /^\* parallel-lanes: 2 \(default 4, source operator\)$/m)
    assert.match(text, /^  in-flight: 4 \(default 4, source profile\)$/m)
    assert.match(text, /^  agent runs per issue: 20 \(default 20, source profile\)$/m)
    for (const same of ['retro: no', 'board-minutes: 45', 'dispatch-order: smallest']) assert.match(text, new RegExp(`^  ${same}$`, 'm'))
    assert.equal(text.match(/^\* \S+:/gm).length, 2, 'an answer equal to its default is not marked')
    for (const mode of ['customize', 'unattended']) {
      refused(/in-flight 3 is below parallel-lanes 4/, 'card', ...answers({ 'parallel-lanes': 4 }, mode))
      const pair = answers({ 'parallel-lanes': 2, 'in-flight': 6 }, mode)
      const recorded = JSON.parse(ok('pins', ...pair))
      assert.deepEqual(recorded.slice(1), [
        'intake parallel-lanes = {"answer":2,"default":3,"source":"operator"}',
        'intake in-flight = {"answer":6,"default":3,"source":"operator"}',
        'intake agent-runs = {"answer":6,"default":6,"source":"profile"}'])
      const flags = ['--lanes', '2', '--max-in-flight', '6']
      assert.deepEqual(JSON.parse(ok('args', ...pair)), flags)
      slate('lanes-only', '2026-01-03T00:00:00Z', recorded)
      underPolicy('schema_version = 3', () => assert.deepEqual(JSON.parse(ok('args', '--slate', 'lanes-only')), flags))
      assert.match(ok('resume', '--slate', 'lanes-only'), /agent runs per issue: 6 .*source profile/)
    }
    for (const [lanes, flight] of [[5, 15], [4, 4], [5, 6], [7, 40], [1, 1], [2, 9]]) {
      const card = ok('card', ...answers({ 'parallel-lanes': lanes, 'in-flight': flight }))
      assert.doesNotMatch(card, /envelope|below the policy/)
      assert.match(card, /agent runs per issue: 6 .*source profile/)
    }
    assert.match(ok('card', ...answers({ 'agent-runs': 6 })), /^  agent runs per issue: 6 .*source operator/m)
    assert.match(ok('card', ...answers({ 'agent-runs': 101 }), '--breadth', 'deep'), /agent runs per issue: 101 .*default 20, source operator/)
    assert.deepEqual(JSON.parse(ok('args', ...answers({ 'agent-runs': 1 }))), ['--lanes', '3', '--max-in-flight', '3', '--max-agent-runs', '1'])
    assert.deepEqual(JSON.parse(ok('args', ...answers({ 'parallel-lanes': 2 }))), ['--lanes', '2', '--max-in-flight', '3'])
    rmSync(policyFile)
    try {
      assert.deepEqual(JSON.parse(ok('args', ...answers({ 'parallel-lanes': 2 }))), ['--lanes', '2', '--max-in-flight', '9'])
      assert.match(ok('card', ...answers({ 'agent-runs': 1 })), /agent runs per issue: 1 .*default 6, source operator/)
    } finally { writeFileSync(policyFile, POLICY) }
    assert.deepEqual(JSON.parse(ok('args', '--unattended')), [])
    assert.doesNotMatch(ok('card', '--unattended'), /agent runs per issue|source profile/)
    assert.equal(ok('card', ...answers({}, 'defaults')).match(/^\* \S+:/gm), null)
  })

  check('the card says the implementer tier is the one for an issue without a Tier', () => {
    assert.match(ok('card', '--unattended'), /^ {2}implementer: tier \S+ for an issue without a Tier; families /m)
    // A named model replaces the policy's choice, so its line says nothing about a Tier.
    assert.match(ok('card', ...answers({ implementer: 'codex-cli gpt-6.3-astra' })), /^\* implementer: codex-cli gpt-6\.3-astra \(default tier /m)
  })

  check('a run profile gives the defaults, and the card, the marker and the resumed card name it', () => {
    const fleet = ['--run', 'standardize-repo']
    const lanes = (...args) => JSON.parse(ok('questions', '--rigor', 'standard', ...args)).questions.filter(({ id }) => ['parallel-lanes', 'in-flight'].includes(id)).map((question) => question.default)
    assert.deepEqual(lanes(...fleet), [5, 15])
    assert.deepEqual(lanes(), [3, 3])
    const text = ok('card', ...answers({}, 'defaults'), ...fleet)
    assert.match(text, /^Session card: defaults accepted, run profile standardize-repo, 2026-12-22$/m)
    assert.match(text, /^ {2}parallel-lanes: 5\n {2}in-flight: 15$/m)
    const recorded = JSON.parse(ok('pins', ...answers({ 'parallel-lanes': 2 }), ...fleet))
    assert.deepEqual(recorded, ['intake recorded = {"at":"2026-12-22","mode":"customize","run":"standardize-repo","limit_args":["--run","standardize-repo","--lanes","2","--max-in-flight","15"]}',
      'intake parallel-lanes = {"answer":2,"default":5,"source":"operator"}',
      'intake in-flight = {"answer":15,"default":15,"source":"profile"}',
      'intake agent-runs = {"answer":30,"default":30,"source":"profile"}'])
    slate('fleet', '2026-01-04T00:00:00Z', recorded)
    assert.match(ok('resume', '--slate', 'fleet'), /^Session card: customized, run profile standardize-repo, 2026-12-22$/m)
    // The reader refuses another rigor or envelope beside a profile, so neither is offered.
    const offered = JSON.parse(ok('questions', ...fleet)).questions.find(({ id }) => id === 'rigor')
    assert.deepEqual(offered.options.map(({ value }) => value), ['standard'])
    assert.equal(JSON.parse(ok('pins', ...answers({ rigor: 'standard' }), ...fleet)).length, 1)
    refused(/answer to rigor: must be one of: standard$/m, 'pins', ...answers({ rigor: 'deep' }), ...fleet)
    refused(/run profile "standardize-repo" conflicts with explicit operator rigor "deep"/, 'questions', '--rigor', 'deep', ...fleet)
    const higher = answers({ 'parallel-lanes': 6 })
    assert.deepEqual(JSON.parse(ok('args', ...higher, ...fleet)), [...fleet, '--lanes', '6', '--max-in-flight', '15'])
    assert.match(ok('card', ...higher, ...fleet), /parallel-lanes: 6 .*source operator.*\n  in-flight: 15 .*source profile.*\n  agent runs per issue: 30 .*source profile/)
    for (const command of [['questions'], ['card', '--unattended'], ['pins', '--unattended']]) refused(/run profile "unknown" has no \[run\.unknown\] table/, ...command, '--run', 'unknown')
    assert.equal(run('resume', '--slate', 'fleet', ...fleet).status, 2)
    for (const profile of ['', 3, null]) {
      slate('fleet', '2026-01-04T00:00:00Z', [`intake recorded = ${JSON.stringify({ at: '2026-12-22', mode: 'defaults', run: profile })}`])
      refused(/malformed intake marker/, 'resume', '--slate', 'fleet')
    }
  })

  check('answers outside the policy limits are refused', () => {
    for (const [pattern, given] of [
      [/in-flight 3 is below parallel-lanes 4/, { 'parallel-lanes': 4, 'in-flight': 3 }], [/in-flight 3 is below parallel-lanes 4/, { 'parallel-lanes': 4, 'in-flight': 'default' }],
      [/in-flight 3.*parallel-lanes 5.*raise in-flight to 5 or lower parallel-lanes to 3/, { 'parallel-lanes': 5 }],
      [/integer/, { 'parallel-lanes': 0 }], [/integer/, { 'in-flight': '4' }], [/integer/, { 'agent-runs': 1.5 }],
      [/whole number/, { 'full-gates-per-issue': 101 }],
      [/mandatory human approvals/, { 'always-ask': ['scope-changes'] }],
      [/branches = true when worktrees = false/, { teardown: { branches: true, worktrees: false, tabs: true } }],
      ...[{ branches: false }, { worktrees: false }, 'none', null].map((teardown) => [/teardown: must name all of: branches, worktrees, tabs/, { teardown }]),
      [/between 1 and 1440/, { 'board-minutes': 0 }], [/must be one of/, { 'follow-ups': 'none' }],
      [/policy requires codex-cloud/, { 'review-bots': ['claude'] }], [/must list some of/, { 'gating-bots': ['codex-cloud', 'other'] }],
      [/review-bots leaves out/, { 'review-bots': ['codex-cloud'], 'gating-bots': ['codex-cloud', 'claude'] }],
      [/must be one of/, { rigor: 'extreme' }], [/must be one of/, { 'operator-presence': 'asleep' }],
      [/unknown question/, { 'merge-queue-order': 'smallest' }],
    ]) refused(pattern, 'pins', ...answers(given))
    // A complete teardown answer the policy accepts needs no matching option, the policy's own value least of all.
    assert.equal(pinsFor({ teardown: SESSION.teardown_after_merge }).length, 1)
    assert.match(pinsFor({ teardown: { branches: true, worktrees: true, tabs: false } })[1], /^intake teardown = /)
    refused(/must hold a mode \(defaults, last-slate, customize, unattended\)/, 'pins', ...answers({}, 'approved'))
    refused(/mode defaults takes no answers/, 'pins', ...answers({ retro: true }, 'defaults'))
    for (const text of ['null', '[]', '3', '"customize"', '{"mode":"customize","answers":null}', '{"mode":"customize","answers":[]}']) {
      const file = join(repo, 'not-an-object.json')
      writeFileSync(file, text)
      refused(/must hold a mode .* and an answers object/, 'pins', '--answers', file)
    }
    assert.equal(run('card').status, 2)
    for (const command of ['card', 'pins']) {
      const ignored = run(command, '--unattended', '--rigor', 'deep')
      assert.equal(ignored.status, 2, `${command} --rigor`)
      assert.match(ignored.stderr, /--rigor is for questions/)
    }
  })

  check('free text cannot forge the marker or another pin', () => {
    const [marker] = pinsFor({}, 'defaults')
    for (const text of ['none\nintake recorded = {}', marker, `x ${marker}`, 'a\u2028b', 'a\u202eb', '<!-- x -->', '`x`', '@codex review', '"}', '', ' ', 'a'.repeat(201), 7, ['none'], null]) {
      refused(/answer to session-end/, 'pins', ...answers({ 'session-end': text }))
    }
    // Pins reach the pull request body, so an answer may not hold anything GitHub turns into a reference.
    for (const text of ['fix #12 before #13', 'closes example/repo#12', 'Fixes GH-12', 'resolves https://github.com/example/repo/issues/12']) {
      refused(/answer to extra-ordering: name an issue by its bare number/, 'pins', ...answers({ 'extra-ordering': text }))
    }
    assert.match(pinsFor({ 'extra-ordering': 'fix 12 before 13' })[1], /"answer":"fix 12 before 13"/)
    for (const id of ['slate', 'excluded-issues', 'extra-ordering', 'rigor-exceptions']) assert.match(byId[id].explanation, /by bare number, without a # sign/, id)
    const pins = pinsFor({ 'session-end': 'intake recorded = 3 merge-ready' })
    assert.equal(pins.length, 2)
    assert.equal(pins[1], 'intake session-end = {"answer":"intake recorded = 3 merge-ready","default":"slate-done"}')
    slate('forged', '2026-01-01T00:00:00Z', pins)
    assert.match(ok('resume', '--slate', 'forged'), /^Session card: customized, 2026-12-22$/m)
    for (const forged of [[marker, marker], [`${marker} `], [' intake recorded = {}'], ['intake recorded = {"at":"2026-12-22","mode":"approved"}'],
      [marker, 'intake retro = {"default":false, "answer":true}'], ['Intake recorded: yes'], [marker, 'intake retro = 3'],
      ...['rigor', 1, {}, [], [3], ['Rigor, all'], null].map((changes) => [`intake recorded = ${JSON.stringify({ at: '2026-12-22', mode: 'last-slate', from: 'prev', changes })}`])]) {
      slate('forged', '2026-01-01T00:00:00Z', forged)
      refused(/malformed/, 'resume', '--slate', 'forged')
    }
  })

  check('a resumed slate prints its card from the pins and asks nothing', () => {
    const recorded = pinsFor({ rigor: 'deep', slate: 'issues 12, 13', 'parallel-lanes': 2, retro: true })
    assert.equal(recorded[0], 'intake recorded = {"at":"2026-12-22","mode":"customize","limit_args":["--lanes","2","--max-in-flight","4"]}')
    slate('resumed', '2026-02-01T00:00:00Z', ['a hand-written pin', ...recorded])
    assert.deepEqual(JSON.parse(ok('questions', '--slate', 'resumed')), { status: 'planned', questions: [] })
    const text = ok('resume', '--slate', 'resumed')
    for (const line of ['* rigor: deep (default standard)', '* slate: issues 12, 13 (default milestone-in-flight)', '* parallel-lanes: 2 (default 4, source operator)', '* retro: yes (default no)']) assert.ok(text.includes(`${line}\n`), line)
    slate('raised', '2026-02-01T00:00:00Z', pinsFor({ 'parallel-lanes': 5, 'in-flight': 15, 'board-minutes': 15 }))
    assert.doesNotMatch(ok('resume', '--slate', 'raised'), /below the policy's limit/)
    assert.match(text, /Every other setting was at its default on 2026-12-22; a policy change since then is not shown\. Do not ask again\./)
    slate('unasked', '2026-02-02T00:00:00Z', ['a hand-written pin'])
    assert.match(ok('resume', '--slate', 'unasked'), /^Slate unasked was never asked/)
    assert.deepEqual(JSON.parse(ok('args', '--slate', 'unasked')), [])
    slate('legacy', '2026-01-01T00:00:00Z', ['intake recorded = {"at":"2026-01-01","mode":"customize"}', 'intake parallel-lanes = {"answer":1,"default":3}'])
    assert.match(ok('resume', '--slate', 'legacy'), /below the policy's limit/)
    assert.deepEqual(JSON.parse(ok('args', '--slate', 'legacy')), [])
    // Old planPolicy kept only the numbers. The lane resolution retained the operator's selection.
    const old = 'raised-legacy'
    const pins = ['intake recorded = {"at":"2026-01-01","mode":"customize"}',
      'intake parallel-lanes = {"answer":5,"default":4}', 'intake in-flight = {"answer":15,"default":4}']
    slate(old, '2026-01-01T00:00:00Z', pins)
    const state = join(repo, '.git/dev-flow-v2')
    const path = join(state, 'slates', old, 'plan.json')
    const doc = JSON.parse(readFileSync(path))
    const plan = doc.revisions[0].plan
    plan.policy.breadth = { max_agent_runs: 30, max_parallel_agents: 5, max_in_flight: 15 }
    plan.lanes = [{ run_id: 'old' }]
    plan.retained_lanes = [{ lane: { run_id: 'prior' } }]
    writeFileSync(path, JSON.stringify(doc))
    const record = (id, chosen_by, policy = 'fleet') => {
      mkdirSync(join(state, 'runs', id), { recursive: true })
      writeFileSync(join(state, 'runs', id, 'policy.json'), JSON.stringify({ breadth: { ...plan.policy.breadth, policy, chosen_by } }))
    }
    const replay = () => JSON.parse(ok('args', '--slate', old))
    assert.deepEqual(replay(), [])
    record('old', null)
    assert.deepEqual(replay(), [])
    record('old', 'operator')
    assert.deepEqual(replay(), ['--breadth', 'fleet'])
    record('prior', 'operator', 'different')
    assert.deepEqual(replay(), [])
    record('prior', 'operator')
    underPolicy('schema_version = 3', () => assert.deepEqual(replay(), ['--breadth', 'fleet']))
    slate('bad-args', '2026-01-01T00:00:00Z', [recorded[0].replace('--lanes', '--rigor')])
    refused(/malformed intake limit arguments/, 'args', '--slate', 'bad-args')
    assert.deepEqual(JSON.parse(ok('questions', '--slate', 'unasked')).questions, [])
    refused(/has no plan/, 'resume', '--slate', 'missing')
    // A damaged plan is refused; taken for no plan, it would make the session ask again.
    const usable = { at: '2026-04-01T00:00:00Z', plan: { policy: { operator_pins: [] } } }
    for (const text of ['null', '{}', '{"revisions":[]}', '{"revisions":[null]}', '{"revisions":[{"plan":{"policy":{}}}]}',
      ...[{ ...usable, at: undefined }, { ...usable, at: 'soon' }, { ...usable, at: 2026 }, { ...usable, plan: { ...usable.plan, repo: 123 } }]
        .map((revision) => JSON.stringify({ revisions: [revision] }))]) {
      slate('damaged', '', text)
      refused(/holds no usable plan revision/, 'resume', '--slate', 'damaged')
      refused(/holds no usable plan revision/, 'questions', '--slate', 'damaged')
    }
    rmSync(join(repo, '.git/dev-flow-v2/slates/damaged'), { recursive: true })
  })

  check('the last slate is the newest of this repository and lends settings, never what belongs to one slate', () => {
    slate('older', '2026-03-01T00:00:00Z', pinsFor({ 'refill-slots': true }))
    slate('last', '2026-03-02T00:00:00Z', pinsFor({ slate: 'issue 9', 'excluded-issues': 'issue 8', 'extra-ordering': '8 before 9', 'rigor-exceptions': 'issue 9 deep',
      'session-end': 'at 18:00 on 18 December', 'operator-presence': 'present', 'board-minutes': 15, retro: true }), null) // names no repository, as an ordinary plan does
    slate('solo-run-1', '2026-03-03T00:00:00Z', pinsFor({ retro: true }))
    slate('elsewhere', '2026-03-04T00:00:00Z', pinsFor({ retro: true }), 'example/other')
    const { gate, last_slate: last } = JSON.parse(ok('questions', '--slate', 'next'))
    assert.deepEqual(gate.options.map(({ value }) => value), ['defaults', 'last-slate', 'customize'])
    assert.deepEqual(last, { id: 'last', at: '2026-03-02T00:00:00Z', answers: { retro: true, 'board-minutes': 15 } })
    const reused = ok('card', ...answers({ slate: 'issue 10' }, 'last-slate'))
    assert.match(reused, /^ {2}session-end: slate-done$/m)
    assert.match(reused, /^ {2}operator-presence: away$/m)
    assert.match(reused, /^Session card: same as the last slate \(last\)/)
    assert.match(reused, /^\* slate: issue 10 /m)
    assert.match(reused, /^\* retro: yes /m)
    assert.match(reused, /^ {2}excluded-issues: none$/m)
    // Other settings beside the last slate's are named in the title, one put back to its default included.
    const mixed = { slate: 'issue 10', rigor: 'forensic', retro: 'default', 'board-minutes': 15, 'session-end': '3 merge-ready' }
    const title = 'Session card: based on the last slate (last), with changes to rigor, retro, 2026-12-22'
    assert.ok(ok('card', ...answers(mixed, 'last-slate')).startsWith(`${title}\n`))
    const mixedPins = pinsFor(mixed, 'last-slate')
    assert.equal(mixedPins[0], 'intake recorded = {"at":"2026-12-22","mode":"last-slate","from":"last","changes":["rigor","retro"]}')
    slate('mixed', '2026-01-02T00:00:00Z', mixedPins)
    assert.ok(ok('resume', '--slate', 'mixed').startsWith(`${title}\n`))
    // Reuse explicit limits independently and re-resolve the others.
    slate('limits', '2026-03-05T00:00:00Z', pinsFor({ rigor: 'deep', 'parallel-lanes': 2, 'in-flight': 3 }))
    const again = (given) => ok('card', ...answers(given, 'last-slate'))
    refused(/in-flight 3 is below parallel-lanes 4/, 'card', ...answers({ 'parallel-lanes': 4 }, 'last-slate'))
    assert.match(again({ 'parallel-lanes': 4, 'in-flight': 'default' }), /in-flight: 4 .*source profile/)
    assert.match(again({ rigor: 'standard' }), /agent runs per issue: 6 .*source profile/)
    assert.match(again({ 'parallel-lanes': 2 }), /^Session card: same as the last slate \(limits\), [^]*^\* in-flight: 3 /m)
    assert.match(again({ 'parallel-lanes': 1, 'in-flight': 3 }), /, with changes to parallel-lanes, 2026-12-22\n[^]*^\* in-flight: 3 /m)
    // Defaults are not recorded, so a slate under another run profile is not the same: the answer is withdrawn.
    const fleet = ['--run', 'standardize-repo']
    for (const [before, now, reason] of [
      [fleet, [], /^slate profiled \(2026-03-06\) had run profile standardize-repo, and this start has no run profile$/],
      [[], fleet, /^slate profiled \(2026-03-06\) had no run profile, and this start has run profile standardize-repo$/]]) {
      slate('profiled', '2026-03-06T00:00:00Z', JSON.parse(ok('pins', ...answers({ retro: true }), ...before)))
      const start = JSON.parse(ok('questions', ...now))
      assert.deepEqual(start.gate.options.map(({ value }) => value), ['defaults', 'customize'])
      assert.match(start.last_slate.unavailable, reason)
      const message = new RegExp(reason.source.slice(1), 'm')
      for (const command of ['card', 'pins']) {
        refused(message, command, ...answers({}, 'last-slate'), ...now)
        for (const mode of ['defaults', 'customize']) ok(command, ...answers({}, mode), ...now)
      }
      // The same profile on both sides, or none, still lends the answers.
      assert.deepEqual(JSON.parse(ok('questions', ...before)).last_slate.answers, { retro: true })
      assert.match(ok('card', ...answers({}, 'last-slate'), ...before), /^Session card: same as the last slate \(profiled\)[^]*^\* retro: yes /m)
    }
    for (const given of [{}, { 'parallel-lanes': 4 }]) {
      const fresh = [...answers(given), '--breadth', 'deep']
      slate('named', '2026-03-07T00:00:00Z', JSON.parse(ok('pins', ...fresh)))
      assert.equal(JSON.parse(ok('questions')).last_slate.breadth, 'deep')
      assert.match(again({}), /same as the last slate \(named\), breadth deep[^]*parallel-lanes: 4[^]*in-flight: 4/)
      assert.equal(ok('args', ...answers({}, 'last-slate')), ok('args', ...fresh))
      assert.match(JSON.parse(ok('questions', '--breadth', 'standard')).last_slate.unavailable, /had breadth deep/)
      refused(/had breadth deep/, 'card', ...answers({}, 'last-slate'), '--breadth', 'standard')
    }
    // The newest slate decides: an older one with answers never stands in for it.
    for (const [pins, reason] of [[['a hand-written pin'], /newest \(2026-04-01\) recorded no intake answers/], ['{', /cannot be read/], ['{}', /cannot be read/]]) {
      slate('newest', '2026-04-01T00:00:00Z', pins)
      const without = JSON.parse(ok('questions'))
      assert.deepEqual(without.gate.options.map(({ value }) => value), ['defaults', 'customize'])
      assert.match(without.last_slate.unavailable, reason)
      refused(reason, 'card', ...answers({}, 'last-slate'))
    }
  })

  check('an unattended run asks nothing, keeps what the command said and takes the rest from the policy', () => {
    assert.deepEqual(JSON.parse(ok('questions', '--unattended')), { status: 'unattended', questions: [] })
    const named = answers({ slate: 'issues 12, 13', rigor: 'deep' }, 'unattended')
    const said = ok('card', ...named)
    assert.match(said, /^Session card: unattended, nobody was asked, 2026-12-22$/m)
    assert.deepEqual(said.match(/^\* \S+: .*$/gm), ['* slate: issues 12, 13 (default milestone-in-flight)', '* rigor: deep (default standard)'])
    assert.match(said, /^ {2}dispatch-order: smallest$/m)
    assert.deepEqual(JSON.parse(ok('pins', ...named)), ['intake recorded = {"at":"2026-12-22","mode":"unattended"}',
      'intake slate = {"answer":"issues 12, 13","default":"milestone-in-flight"}', 'intake rigor = {"answer":"deep","default":"standard"}'])
    const text = ok('card', '--unattended', '--at', '2026-12-22')
    assert.match(text, /^Session card: unattended, nobody was asked, 2026-12-22$/m)
    assert.equal(text.match(/^\* \S+:/gm), null)
    assert.match(text, /^ {2}dispatch-order: smallest$/m)
    assert.deepEqual(JSON.parse(ok('pins', '--unattended', '--at', '2026-12-22')), ['intake recorded = {"at":"2026-12-22","mode":"unattended"}'])
  })

  check('the skill runs the intake before planning and says what each answer governs', () => {
    const skill = readFileSync(join(assets, '../SKILL.md'), 'utf8')
    const section = skill.split('\n## Session intake\n')[1]?.split('\n## ')[0] ?? ''
    assert.ok(skill.indexOf('\n## Session intake\n') < skill.indexOf('\n## Planning\n'))
    const words = section.replace(/\s+/g, ' ')
    for (const part of ['when an operator is present', 'use the defaults, same as the last slate, or customize', 'before any lane is provisioned',
      'typed with the command is an answer in the mode they then choose, not asked again; only "use the defaults" with typed answers is recorded with mode `customize`',
      'pass `--run <profile>` or `--breadth <name>` to each new-session intake call',
      'from `intake.mjs args --answers <file>` to every `resolve` for the slate and every lane',
      'Replay `intake.mjs args --slate <id>` on every resolution',
      '`plan.policy.operator_pins`', 'With no operator present ask nothing', 'and ask nothing, also when it reports', 'The recorded answers govern the later steps']) {
      assert.ok(words.includes(part), part)
    }
    const anew = words.split('so with that answer ask ')[1].split('. ')[0]
    assert.deepEqual([...anew.matchAll(/`([^`]+)`/g)].map((match) => match[1]).sort(),
      catalogue.questions.filter(({ per_slate }) => per_slate).map(({ id }) => id).sort(), 'the text names every question of one slate')
    assert.match(byId['agent-runs'].explanation, /agent runs per issue/)
    assert.match(skill, /Breadth profiles are named defaults\.[^]*--breadth standard --max-in-flight 6/)
    assert.match(section, /agent runs per issue/)
    const named = [...section.matchAll(/^\| (`[^|]+`) \|/gm)].flatMap((row) => [...row[1].matchAll(/`([^`]+)`/g)].map((match) => match[1]))
    assert.deepEqual(named.sort(), Object.keys(byId).sort(), 'the table names every question once')
  })
} finally { rmSync(repo, { recursive: true, force: true }) }
console.log(`${failed} failed checks`)
process.exitCode = failed ? 1 : 0
NODE
