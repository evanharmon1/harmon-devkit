#!/usr/bin/env node
// Session intake for /orchestrate. Read-only: it resolves defaults, prints the questions, the
// session card and the pin strings. The agent asks the questions; this script asks nothing.
//   intake.mjs questions [--rigor LEVEL] [--slate ID] [--unattended]   JSON: the gate, scope and
//       rigor questions; with --rigor the remaining groups, their defaults resolved at that rigor
//   intake.mjs card (--answers FILE | --unattended) [--slate ID] [--at YYYY-MM-DD]   the card
//   intake.mjs pins (--answers FILE | --unattended) [--slate ID] [--at YYYY-MM-DD]
//       JSON array for the genesis input's plan.policy.operator_pins
//   intake.mjs resume --slate ID   the card of a slate that already has a plan, from its pins
//   intake.mjs args (--answers FILE | --unattended | --slate ID)   JSON arguments for resolve
// New sessions accept --run PROFILE or --breadth NAME. Resume takes its arguments from the plan.
// Every command takes --repo-root DIR, any directory of the repository (default: the current one).
// FILE holds {"mode": "defaults"|"last-slate"|"customize"|"unattended", "answers": {question id: value}}.
// Exit 0 printed, 1 refused, 2 usage.
import { execFileSync } from 'node:child_process'
import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { PolicyError, SESSION_LIMITS, policyCatalog, readBranchPolicy, resolveSessionDefaults, resolveStagePolicy, stageRounds } from '../../dev-flow-support/assets/devflow-policy.mjs'
import { classifyIntegrationFinders } from '../../dev-flow-support/assets/lib/integration-finder-requirements.mjs'
import { Refusal, UsageError, canonicalJson, originRepository, parseFlags, readJson, requireId, runCli, stateRoot } from '../../dev-flow-support/assets/run-record.mjs'

const { gate, questions } = JSON.parse(readFileSync(join(dirname(fileURLToPath(import.meta.url)), 'intake-questions.json'), 'utf8'))
const FIRST_GROUPS = ['scope', 'rigor']
const MODES = { defaults: 'defaults accepted', 'last-slate': 'same as the last slate', customize: 'customized', unattended: 'unattended, nobody was asked' }
// Letters, digits, spaces and plain punctuation: no line break, control or format character,
// quote, brace, backtick, mention or HTML can enter a pin or the pull request body through an answer.
// Nor can a reference GitHub links: "fix #12 before #13" would close issue 12 at the merge.
const TEXT = /^[\p{L}\p{N}][\p{L}\p{N} .,:;/()+_'=&%-]{0,199}$/u
const REFERENCE = /#|\/\/|(?<![\p{L}\p{N}])GH-\d/iu
const MAX_COUNT = 100
const KEPT = 'below the policy\'s limit, so the orchestrator keeps this one itself'

const comparable = (value) => canonicalJson(Array.isArray(value) ? [...value].sort() : value)
const same = (a, b) => comparable(a) === comparable(b)

function describe(value) {
  if (value === null) return 'unbounded'
  if (typeof value === 'boolean') return value ? 'yes' : 'no'
  if (Array.isArray(value)) return value.join(', ') || 'none'
  if (typeof value === 'object') return Object.entries(value).map(([key, item]) => `${key} ${describe(item)}`).join('; ')
  return String(value)
}

// The parsed file goes to the policy reader unread; every value below comes from a resolution.
function reader(action) {
  try { return action() }
  catch (error) { if (error instanceof PolicyError) throw new Refusal(error.message); throw error }
}

function policyAt(repoRoot, rigor, run, breadth) {
  const document = reader(() => readBranchPolicy(join(repoRoot, '.devflow.toml')))
  const policy = reader(() => resolveStagePolicy(document, { rigor, run, breadth }))
  // The order may name a level the policy does not define; only a defined one can be chosen, and
  // beside a run profile only its own, because the reader refuses every other.
  if (document) policy.rigor.order = run === undefined ? policy.rigor.order.filter((level) => policyCatalog(document).rigors.includes(level)) : [policy.rigor.level]
  // The handoff check's own classifier says which bots the policy requires. Asked about the same
  // bots with none marked advisory, it leaves out exactly those the policy disables.
  const { integration } = policy.stages
  const requiredOf = (finder) => classifyIntegrationFinders({}, { ...policy, stages: { integration: { ...integration, finder } } }, integration.finders).required
  const able = requiredOf(integration.finder?.map(({ gates, ...entry }) => entry))
  Object.assign(integration, { required: requiredOf(integration.finder), enabled: integration.finders.filter((id) => able.includes(id)) })
  return { document, policy }
}

const byLimit = new Map(SESSION_LIMITS.map(([id, field]) => [id, field]))

function savedArgs(marker) {
  const args = marker?.limit_args ?? []
  const named = marker?.run ?? marker?.breadth
  const start = named && args.length ? 2 : 0
  const flags = SESSION_LIMITS.map(([, , , flag]) => flag)
  if (!Array.isArray(args) || (start && (args[0] !== (marker.run ? '--run' : '--breadth') || args[1] !== named || typeof named !== 'string' || named.startsWith('-'))) ||
      ![0, 4, 6].includes(args.length - start) || args.slice(start).some((v, i) => i % 2
        ? typeof v !== 'string' || !/^[1-9][0-9]*$/.test(v) || !Number.isSafeInteger(Number(v)) : v !== flags[i / 2])) throw new Refusal('malformed intake limit arguments')
  return args
}

function lookup(policy, path) {
  return path.split('.').reduce((value, key) => {
    if (value?.[key] === undefined) throw new Refusal(`the resolved policy has no key ${path}`)
    return value[key]
  }, policy)
}

function defaultOf(question, policy) {
  const { policy: source, value } = question.default
  if (source === undefined) return value
  return Array.isArray(source) ? Object.fromEntries(source.map((path) => [path.split('.').at(-1), lookup(policy, path)])) : lookup(policy, source)
}

const optionsOf = (question, policy) => question.options ?? lookup(policy, question.options_from).map((value) => ({ value, label: value }))

function checkAnswer(question, value, policy) {
  const refuse = (why) => { throw new Refusal(`answer to ${question.id}: ${why}`) }
  const table = /^session_defaults\.(\w+)$/.exec(question.default.policy)
  if (table) {
    // The reader completes a partial table from its own defaults, so the answer must name every key.
    const current = policy.session_defaults[table[1]]
    const keys = typeof current === 'object' && !Array.isArray(current) ? Object.keys(current) : []
    if (keys.some((key) => !value || !Object.hasOwn(value, key))) refuse(`must name all of: ${keys.join(', ')}`)
    // The policy reader owns these values, so the answer meets the same limits as the file.
    try { resolveSessionDefaults({ session_defaults: { ...policy.session_defaults, [table[1]]: value } }) }
    catch (error) { if (error instanceof PolicyError) refuse(error.message); throw error }
    return
  }
  if (byLimit.has(question.id)) return // The reader validates these counts.
  if (question.count) {
    if (!Number.isSafeInteger(value) || value < 1 || value > MAX_COUNT) refuse(`must be a whole number from 1 to ${MAX_COUNT}`)
    return
  }
  const allowed = optionsOf(question, policy).map((option) => option.value)
  if (question.subset) {
    if (!Array.isArray(value) || new Set(value).size !== value.length || value.some((entry) => !allowed.includes(entry))) refuse(`must list some of: ${describe(allowed)}`)
    const missing = policy.stages.integration.required.filter((id) => !value.includes(id))
    if (missing.length) refuse(`the policy requires ${missing.join(', ')}`)
    return
  }
  if (allowed.includes(value)) return
  if (!question.free_text) refuse(`must be one of: ${allowed.join(', ')}`)
  if (typeof value === 'string' && REFERENCE.test(value)) refuse('name an issue by its bare number, without #, GH- or a link')
  if (typeof value !== 'string' || !TEXT.test(value)) refuse('must be one line of at most 200 letters, digits, spaces and plain punctuation')
}

const pinOf = (name, data) => `intake ${name} = ${JSON.stringify(data)}`

// Only an exact re-serialization counts, so a pin that merely resembles one is refused.
function readPins(pins) {
  const found = new Map()
  for (const pin of pins.filter((entry) => /^\s*intake\b/i.test(entry))) {
    const match = /^intake ([a-z-]+) = (.*)$/.exec(pin)
    let data
    try { data = JSON.parse(match[2]) } catch { /* refused below */ }
    if (!data || pinOf(match[1], data) !== pin || found.has(match[1])) throw new Refusal(`malformed or repeated intake pin: ${JSON.stringify(pin)}`)
    found.set(match[1], data)
  }
  const marker = found.get('recorded') ?? null
  found.delete('recorded')
  for (const [id, data] of found) if (data.answer === undefined || data.default === undefined) throw new Refusal(`malformed intake pin: ${id}`)
  // The form of an id, not today's list: a question may have been dropped since the plan was written.
  const { changes = ['none'] } = marker ?? {}
  const ids = Array.isArray(changes) && changes.length > 0 && changes.every((id) => typeof id === 'string' && /^[a-z]+(-[a-z]+)*$/.test(id))
  if (marker && (!Object.hasOwn(MODES, marker.mode) || !/^\d{4}-\d{2}-\d{2}$/.test(marker.at) || !ids ||
      (marker.run !== undefined && (typeof marker.run !== 'string' || !marker.run)))) throw new Refusal('malformed intake marker')
  return { marker, answers: found }
}

// The one place a plan is read. A file without a usable revision is refused, never taken for no plan.
function planOf(root, slate) {
  const file = join(root, 'slates', slate, 'plan.json')
  if (!existsSync(file)) return null
  const revisions = readJson(file, file)?.revisions
  const [first, last] = Array.isArray(revisions) ? [revisions[0], revisions.at(-1)] : []
  const { repo, policy } = last?.plan ?? {}
  if (!Array.isArray(policy?.operator_pins) || typeof first?.at !== 'string' || !Number.isFinite(Date.parse(first.at)) ||
      !['string', 'undefined'].includes(typeof repo)) throw new Refusal(`${file} holds no usable plan revision`)
  return { at: first.at, repo, pins: policy.operator_pins, plan: last.plan }
}

// The newest plan of this repository, by its first revision, without solo runs and this slate.
// A plan that cannot be read only withdraws the option; the other two answers still work.
function lastSlate(repoRoot, args) {
  try { return newestSlate(repoRoot, args) }
  catch (error) { return { unavailable: `the last slate cannot be read: ${error.message}` } }
}

const profileText = (run) => run === undefined ? 'no run profile' : `run profile ${run}`

function newestSlate(repoRoot, { slate: current, run, breadth }) {
  const { root } = stateRoot(repoRoot)
  const directory = join(root, 'slates')
  const repo = originRepository(repoRoot)
  const slates = []
  for (const id of existsSync(directory) ? readdirSync(directory) : []) {
    if (id === current || id.startsWith('solo-')) continue
    const plan = planOf(root, id)
    // A plan that names no repository is the conductor's own.
    if (plan && (plan.repo ?? repo).toLowerCase() === repo) slates.push({ id, ...plan })
  }
  const last = slates.sort((a, b) => Date.parse(a.at) - Date.parse(b.at)).at(-1)
  if (!last) return { unavailable: 'this clone holds no earlier slate for this repository' }
  const { marker, answers } = readPins(last.pins)
  if (!marker) return { id: last.id, at: last.at, unavailable: `slate ${last.id} (${last.at.slice(0, 10)}) recorded no intake answers` }
  // Reuse explicit answers, leaving profile defaults to the new session.
  if (marker.run !== run) return { id: last.id, at: last.at, unavailable: `slate ${last.id} (${last.at.slice(0, 10)}) had ${profileText(marker.run)}, and this start has ${profileText(run)}` }
  if (breadth !== undefined && marker.breadth !== breadth) return { id: last.id, at: last.at, unavailable: `slate ${last.id} had breadth ${marker.breadth ?? 'unnamed'}, and this start has ${breadth}` }
  const reusable = questions.filter(({ id, per_slate }) => !per_slate && answers.has(id) && answers.get(id).source !== 'profile')
  return { id: last.id, at: last.at, ...(marker.breadth && { breadth: marker.breadth }), answers: Object.fromEntries(reusable.map(({ id }) => [id, answers.get(id).answer])) }
}

function printQuestions(repoRoot, args) {
  const plan = args.slate === undefined ? null : planOf(stateRoot(repoRoot).root, requireId('slate', args.slate))
  if (args.unattended || plan) return { status: args.unattended ? 'unattended' : 'planned', questions: [] }
  const { document, policy } = policyAt(repoRoot, args.rigor, args.run, args.breadth)
  const last = lastSlate(repoRoot, args)
  const caps = (level) => {
    const rounds = stageRounds(document === null ? policy : reader(() => resolveStagePolicy(document, { rigor: level })))
    return `${level}: at most ${rounds.challenge} challenge, ${rounds.review} review, ${rounds.integration} integration and ${rounds.remediation} fix rounds`
  }
  const shown = questions.filter(({ group }) => FIRST_GROUPS.includes(group) === (args.rigor === undefined)).map((question) => {
    const value = defaultOf(question, policy)
    const { default: source, options: listed, options_from: from, ...rest } = question
    const options = optionsOf(question, policy).map((option) => ({ ...option,
      ...(question.id === 'rigor' ? { label: caps(option.value) } : {}),
      recommended: option.value === 'default' || (Array.isArray(value) ? value.includes(option.value) : same(option.value, value)) }))
    // A policy value no option has is still the recommended answer.
    if (!options.some(({ recommended }) => recommended)) options.unshift({ value: 'default', label: 'The policy\'s setting', recommended: true })
    return { ...rest, options,
      default: value, default_text: describe(value), default_source: source.policy ?? source.no_policy_value,
      ...(last.answers && Object.hasOwn(last.answers, question.id) ? { last_slate_answer: last.answers[question.id] } : {}) }
  })
  if (args.rigor !== undefined) return { status: 'ask', questions: shown }
  const offered = gate.options.filter(({ value }) => value !== 'last-slate' || last.answers)
  return { status: 'ask', gate: { ...gate, options: offered }, last_slate: last, questions: shown }
}

function readSession(repoRoot, args) {
  const at = args.at ?? new Date().toISOString().slice(0, 10)
  if (!/^\d{4}-\d{2}-\d{2}$/.test(at)) throw new UsageError('--at must be YYYY-MM-DD')
  if ((args.answers === undefined) !== Boolean(args.unattended)) throw new UsageError('give exactly one of --answers and --unattended')
  const { mode, answers = {}, ...extra } = args.unattended ? { mode: 'unattended' } : readJson(resolve(args.answers), '--answers') ?? {}
  if (!Object.hasOwn(MODES, mode) || Object.keys(extra).length ||
      !answers || typeof answers !== 'object' || Array.isArray(answers)) throw new Refusal(`--answers must hold a mode (${Object.keys(MODES).join(', ')}) and an answers object`)
  if (mode === 'defaults' && Object.keys(answers).length) throw new Refusal('mode defaults takes no answers; use customize to change some and keep the other defaults')
  const unknown = Object.keys(answers).filter((id) => !questions.some((question) => question.id === id))
  if (unknown.length) throw new Refusal(`unknown question: ${unknown.map((id) => JSON.stringify(id)).join(', ')}`)
  const last = mode === 'last-slate' ? lastSlate(repoRoot, args) : { answers: {} }
  if (!last.answers) throw new Refusal(last.unavailable)
  const breadth = args.breadth ?? last.breadth
  const said = { ...last.answers, ...answers }
  const given = Object.fromEntries(Object.entries(said).filter(([, value]) => value !== 'default'))
  const base = policyAt(repoRoot, undefined, args.run, breadth)
  if (given.rigor !== undefined) checkAnswer(questions.find(({ id }) => id === 'rigor'), given.rigor, base.policy)
  const { document, policy } = policyAt(repoRoot, given.rigor, args.run, breadth)
  const supplied = SESSION_LIMITS.filter(([id]) => Object.hasOwn(given, id))
  const options = Object.fromEntries(supplied.map(([id, , key]) => [key, given[id]]))
  const effective = supplied.length ? reader(() => resolveStagePolicy(document, { rigor: given.rigor, run: args.run, breadth, ...options })) : policy
  const rows = questions.map((question) => {
    const fallback = defaultOf(question, question.id === 'rigor' ? base.policy : policy)
    const field = byLimit.get(question.id)
    if (field && supplied.length) {
      const value = effective.breadth[field]
      return { question, value, fallback, changed: value !== fallback, source: Object.hasOwn(given, question.id) ? 'operator' : 'profile' }
    }
    if (!Object.hasOwn(given, question.id)) return { question, value: fallback, fallback, changed: false }
    const value = given[question.id]
    checkAnswer(question, value, policy)
    return { question, value, fallback, changed: !same(value, fallback) }
  })
  const row = (id) => rows.find(({ question }) => question.id === id)
  if (row('gating-bots').value.some((id) => !row('review-bots').value.includes(id))) throw new Refusal('gating-bots names a bot that review-bots leaves out')
  const marker = { at, mode, run: args.run, breadth }
  const flags = args.run ? ['--run', args.run] : breadth ? ['--breadth', breadth] : []
  if (supplied.length) for (const [id, field, , flag] of SESSION_LIMITS) {
    if (id !== 'agent-runs' || Object.hasOwn(given, id)) flags.push(flag, String(effective.breadth[field]))
  }
  if (flags.length) marker.limit_args = savedArgs({ ...marker, limit_args: flags })
  if (!last.id) return { marker, rows }
  // Settings that differ from the last slate's, one put back to its default included.
  const changes = rows.filter(({ question: { id, per_slate }, value, fallback }) => !per_slate &&
    !same(value, Object.hasOwn(last.answers, id) ? last.answers[id] : fallback)).map(({ question }) => question.id)
  return { marker: { ...marker, from: last.id, ...(changes.length ? { changes } : {}) }, rows }
}

function card({ marker, rows }, footer = []) {
  const { at, mode, run, from, changes } = marker
  const title = changes ? `based on the last slate (${from}), with changes to ${changes.join(', ')}` : `${MODES[mode]}${from ? ` (${from})` : ''}`
  const lines = [`Session card: ${title}${run ? `, run profile ${run}` : marker.breadth ? `, breadth ${marker.breadth}` : ''}, ${at}`, '* marks a value that differs from its default']
  let group
  for (const { question, value, fallback, changed, note, source } of rows) {
    if (question.id === 'agent-runs' && !source) continue
    if (question.group !== group) lines.push('', (group = question.group))
    // The policy's implementer tier applies only to an issue that has no Tier of its own.
    const shown = question.id === 'implementer' && !changed ? describe(value).replace(/^tier [^;]+/, '$& for an issue without a Tier') : describe(value)
    const label = question.id === 'agent-runs' ? 'agent runs per issue' : question.id
    const detail = source ? ` (default ${fallback}, source ${source})` : changed ? ` (default ${describe(fallback)})` : ''
    lines.push(`${changed ? '*' : ' '} ${label}: ${shown}${detail}${note ? `; ${note}` : ''}`)
  }
  return [...lines, ...footer].join('\n')
}

function resume(repoRoot, slate, replay = false) {
  const plan = planOf(stateRoot(repoRoot).root, requireId('slate', slate))
  if (!plan) throw new Refusal(`slate ${slate} has no plan`)
  const { marker, answers } = readPins(plan.pins)
  if (replay && !marker?.limit_args && !marker?.run && ['parallel-lanes', 'in-flight'].some(id => answers.get(id)?.answer > answers.get(id)?.default)) {
    const { lanes = [], retained_lanes = [], policy } = plan.plan
    const names = new Set()
    for (const { run_id } of [...lanes, ...retained_lanes.map(entry => entry.lane)]) {
      const file = join(stateRoot(repoRoot).root, 'runs', requireId('run-id', run_id), 'policy.json')
      if (!existsSync(file)) continue
      const { breadth, run } = readJson(file, file)
      names.add(!run && breadth?.chosen_by === 'operator' && SESSION_LIMITS.every(([, field]) => breadth[field] === policy.breadth[field]) ? breadth.policy : null)
    }
    const [name] = names
    if (names.size === 1 && name) return savedArgs({ breadth: name, limit_args: ['--breadth', name] })
  }
  if (replay) return savedArgs(marker)
  if (!marker) return `Slate ${slate} was never asked: its plan records no intake. Follow the plan's own policy and pins.`
  const rows = [...answers].map(([id, pin]) => ({ value: pin.answer, fallback: pin.default, source: pin.source, changed: !same(pin.answer, pin.default),
    note: !pin.source && ['parallel-lanes', 'in-flight'].includes(id) && pin.answer < pin.default ? KEPT : undefined,
    question: questions.find((question) => question.id === id) ?? { id, group: 'no longer asked' } }))
  return card({ marker, rows }, ['', `Every other setting was at its default on ${marker.at}; a policy change since then is not shown. Do not ask again.`])
}

function topLevel(directory) {
  try { return execFileSync('git', ['-C', directory, 'rev-parse', '--show-toplevel'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim() }
  catch { throw new Refusal(`${directory} is not inside the working tree of a repository`) }
}

function main([command, ...rest]) {
  const args = parseFlags(rest, new Set(['answers', 'at', 'breadth', 'repo-root', 'rigor', 'run', 'slate']), new Set(['unattended']))
  if (args.rigor !== undefined && command !== 'questions') throw new UsageError('--rigor is for questions; elsewhere the answers set the rigor')
  const replay = command === 'args' && args.slate !== undefined && args.answers === undefined && !args.unattended
  if ((replay || command === 'resume') && (args.run !== undefined || args.breadth !== undefined)) throw new UsageError('resume reads the profile from the plan')
  const repoRoot = topLevel(resolve(args['repo-root'] ?? '.'))
  if (command === 'questions') return JSON.stringify(printQuestions(repoRoot, args), null, 2)
  if (command === 'card') return card(readSession(repoRoot, args))
  if (command === 'args') return JSON.stringify(replay ? resume(repoRoot, args.slate, true) : savedArgs(readSession(repoRoot, args).marker))
  if (command === 'pins') {
    const { marker, rows } = readSession(repoRoot, args)
    const changed = rows.filter((entry) => entry.changed || entry.source).map(({ question, value, fallback, source }) => pinOf(question.id, { answer: value, default: fallback, source }))
    return JSON.stringify([pinOf('recorded', marker), ...changed], null, 2)
  }
  if (command === 'resume') return resume(repoRoot, args.slate)
  throw new UsageError('intake.mjs questions|card|pins|args|resume (see the header)')
}

runCli(main)
