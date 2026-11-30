#!/usr/bin/env node
import { execFileSync } from 'node:child_process'
import { lstatSync, readdirSync, readFileSync, realpathSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { resolveAbsentPolicy, resolvePolicy } from '../../dev-flow-support/assets/devflow-policy.mjs'
import { parseToml } from '../../dev-flow-support/assets/lib/toml-lite.mjs'
import { authorizedEscalationOption, escalationOption, preflightCapability, preflightRetry } from './lib/preflight-capability.mjs'

const git = (repo, args) => execFileSync('git', ['--no-replace-objects', ...args], { cwd: repo, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
const NON_ESCALATING_REFUSALS = new Set([
  'monitor-state-invalid', 'unknown-run', 'incomplete-retry-context', 'unsupported-stage', 'unsupported-model',
])

// Only the fetched default ref is a trusted snapshot; a branch never supplies it.
function trustedRef(repo, defaultRef) {
  const ref = git(repo, ['symbolic-ref', 'refs/remotes/origin/HEAD']).trim()
  if (defaultRef !== ref || !ref.startsWith('refs/remotes/origin/')) throw new Error(`default ref ${defaultRef} is not the trusted ${ref}`)
  return ref
}

function readRegularJson(path) {
  let stat
  try {
    stat = lstatSync(path)
  } catch (error) {
    if (error?.code === 'ENOENT') return { absent: true }
    return { error: true }
  }
  if (stat.isSymbolicLink() || !stat.isFile()) return { error: true }
  try {
    return { value: JSON.parse(readFileSync(path, 'utf8')) }
  } catch {
    return { error: true }
  }
}

function runReservedInPlans(commonDir, runId) {
  const slatesDir = join(commonDir, 'dev-flow-v2', 'slates')
  let entries
  try {
    entries = readdirSync(slatesDir, { withFileTypes: true })
  } catch {
    return false
  }
  for (const entry of entries) {
    if (!entry.isDirectory()) continue
    const planRead = readRegularJson(join(slatesDir, entry.name, 'plan.json'))
    if (planRead.absent || planRead.error) continue
    const latest = Array.isArray(planRead.value?.revisions) ? planRead.value.revisions.at(-1)?.plan : null
    const lanes = [...(latest?.lanes ?? []), ...(latest?.retained_lanes ?? []).map((item) => item?.lane)]
    if (lanes.some((lane) => lane?.run_id === runId)) return true
  }
  return false
}

function loadRetryContext({ repo, model, stage, runId }) {
  const hasRetryArg = model !== undefined || stage !== undefined || runId !== undefined
  if (!hasRetryArg) return { active: false }
  if (typeof model !== 'string' || !model || typeof stage !== 'string' || !stage || typeof runId !== 'string' || !runId) {
    return { active: true, error: 'incomplete-retry-context' }
  }
  if (!/^[A-Za-z0-9._-]+$/.test(runId) || runId === '.' || runId === '..') {
    return { active: true, error: 'monitor-state-invalid' }
  }
  const commonDir = git(repo, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim()
  const runDir = join(commonDir, 'dev-flow-v2', 'runs', runId)

  const monitorRead = readRegularJson(join(runDir, 'monitor.json'))
  if (monitorRead.error) return { active: true, error: 'monitor-state-invalid' }

  const runRead = readRegularJson(join(runDir, 'run.json'))
  if (runRead.error) return { active: true, error: 'monitor-state-invalid' }
  if (runRead.absent) {
    if (!runReservedInPlans(commonDir, runId)) return { active: true, error: 'unknown-run' }
  } else if (runRead.value?.schema !== 2 || runRead.value?.run_id !== runId) {
    return { active: true, error: 'monitor-state-invalid' }
  }

  let runRigor
  const policyRead = readRegularJson(join(runDir, 'policy.json'))
  if (policyRead.error) return { active: true, error: 'monitor-state-invalid' }
  if (!policyRead.absent) {
    const level = policyRead.value?.rigor?.level
    if (typeof level !== 'string' || !level) return { active: true, error: 'monitor-state-invalid' }
    runRigor = level
  }
  return { active: true, monitorAbsent: Boolean(monitorRead.absent), monitor: monitorRead.absent ? null : monitorRead.value, runRigor }
}

function preflightCheck({ repo, defaultRef, harness, role, effort, model, stage, runId }) {
  let registry
  try {
    registry = JSON.parse(git(repo, ['show', `${trustedRef(repo, defaultRef)}:agent-registry.json`]))
  } catch {
    return { refusal: 'registry-snapshot-unavailable' }
  }
  const schemas = resolve(dirname(fileURLToPath(import.meta.url)), '../../dev-flow-support/assets/schemas')
  const capabilityRefusal = preflightCapability(registry, { harness, role, effort }, schemas)
  if (capabilityRefusal) return { refusal: capabilityRefusal }
  const context = loadRetryContext({ repo, model, stage, runId })
  if (!context.active) return { refusal: null }
  if (context.error) return { refusal: context.error }
  if (context.monitorAbsent) {
    return {
      refusal: preflightCapability(registry, { harness, role, effort, model, stage }, schemas),
      monitor: null,
      runRigor: context.runRigor,
    }
  }
  const refusal = preflightRetry(context.monitor, { harness, model, effort, role, stage }, registry)
  return { refusal, monitor: context.monitor, runRigor: context.runRigor }
}

export function dispatchPreflight(params) {
  return preflightCheck(params).refusal
}

// Resolve the trusted default ref's policy and report the escalation option
// for a refused role: { option } (null when none) or { unavailable }.
export function escalationReport({ repo, defaultRef, role, rigor, retryContext }) {
  try {
    const ref = trustedRef(repo, defaultRef)
    const selection = rigor === undefined ? {} : { rigor }
    const present = git(repo, ['ls-tree', '--full-tree', '--name-only', ref, '--', '.devflow.toml']).trim() !== ''
    const policy = present ? resolvePolicy(parseToml(git(repo, ['show', `${ref}:.devflow.toml`])), selection) : resolveAbsentPolicy(selection)
    if (retryContext) {
      const registry = JSON.parse(git(repo, ['show', `${ref}:agent-registry.json`]))
      return { option: authorizedEscalationOption(policy, registry, retryContext) }
    }
    return { option: escalationOption(policy, role) }
  } catch (error) {
    return { unavailable: String(error?.message ?? error).replace(/\s+/g, ' ').trim() }
  }
}

function parseCliArgs(argv) {
  const options = {}
  const positional = []
  const valueFlags = new Set(['--rigor', '--model', '--stage', '--run-id'])
  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i]
    if (valueFlags.has(token)) {
      if (i + 1 >= argv.length) return { error: true }
      const key = token.slice(2)
      if (Object.hasOwn(options, key)) return { error: true }
      options[key] = argv[i + 1]
      i += 1
    } else if (token.startsWith('--')) {
      return { error: true }
    } else {
      positional.push(token)
    }
  }
  if (options.rigor === '' || positional.length < 4 || positional.length > 5) return { error: true }
  const [repo, defaultRef, harness, role, effort = ''] = positional
  if (!repo || !defaultRef || !harness || !role) return { error: true }
  return { options, repo, defaultRef, harness, role, effort }
}

if (process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))) {
  const parsed = parseCliArgs(process.argv.slice(2))
  if (parsed.error) {
    console.error('usage: dispatch-preflight.mjs [--rigor LEVEL] [--run-id ID] [--stage STAGE] [--model MODEL] REPO DEFAULT_REF HARNESS ROLE [EFFORT]')
    process.exitCode = 2
  } else {
    const { options, repo, defaultRef, harness, role, effort } = parsed
    const retryFlagsPresent =
      options.model !== undefined || options.stage !== undefined || options['run-id'] !== undefined
    if (retryFlagsPresent && (!options.model || !options.stage || !options['run-id'])) {
      console.error('usage: dispatch-preflight.mjs [--rigor LEVEL] [--run-id ID] [--stage STAGE] [--model MODEL] REPO DEFAULT_REF HARNESS ROLE [EFFORT]')
      process.exitCode = 2
    } else {
      const result = preflightCheck({
        repo,
        defaultRef,
        harness,
        role,
        effort,
        model: options.model,
        stage: options.stage,
        runId: options['run-id'],
      })
      if (result.refusal) {
        console.error(`dispatch-preflight: ${result.refusal}`)
        if (!NON_ESCALATING_REFUSALS.has(result.refusal)) {
          const retryContext = result.refusal === 'identical-retry-after-no-required-artifact'
            ? { harness, model: options.model, effort, role, stage: options.stage, monitor: result.monitor }
            : undefined
          const { option, unavailable } = escalationReport({ repo, defaultRef, role, rigor: options.rigor ?? result.runRigor, retryContext })
          if (unavailable) console.error(`dispatch-preflight: escalation-unavailable: ${unavailable}`)
          else if (option) console.error(`dispatch-preflight: escalation-option role=${option.role} rigor=${option.rigor} tier_escalation=${option.tier_escalation} from=${option.from} to=${option.to}`)
        }
        process.exitCode = 1
      } else console.log('ok')
    }
  }
}
