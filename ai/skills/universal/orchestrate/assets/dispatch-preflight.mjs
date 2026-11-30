#!/usr/bin/env node
import { execFileSync } from 'node:child_process'
import { existsSync, lstatSync, readFileSync, realpathSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { resolveAbsentPolicy, resolvePolicy } from '../../dev-flow-support/assets/devflow-policy.mjs'
import { parseToml } from '../../dev-flow-support/assets/lib/toml-lite.mjs'
import { authorizedEscalationOption, escalationOption, preflightCapability, preflightRetry } from './lib/preflight-capability.mjs'

const git = (repo, args) => execFileSync('git', ['--no-replace-objects', ...args], { cwd: repo, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })

// Only the fetched default ref is a trusted snapshot; a branch never supplies it.
function trustedRef(repo, defaultRef) {
  const ref = git(repo, ['symbolic-ref', 'refs/remotes/origin/HEAD']).trim()
  if (defaultRef !== ref || !ref.startsWith('refs/remotes/origin/')) throw new Error(`default ref ${defaultRef} is not the trusted ${ref}`)
  return ref
}

function readMonitorState(repo, { runId, statePath }) {
  let target = statePath
  if (target !== undefined) {
    if (typeof target !== 'string' || !target || !existsSync(target) || lstatSync(target).isSymbolicLink()) {
      return { error: 'monitor-state-invalid' }
    }
  } else {
    if (typeof runId !== 'string' || !/^[A-Za-z0-9._-]+$/.test(runId) || runId === '.' || runId === '..') {
      return { error: 'monitor-state-invalid' }
    }
    const commonDir = git(repo, ['rev-parse', '--path-format=absolute', '--git-common-dir']).trim()
    target = join(commonDir, 'dev-flow-v2', 'runs', runId, 'monitor.json')
    if (!existsSync(target)) return { monitor: null }
    if (lstatSync(target).isSymbolicLink()) return { error: 'monitor-state-invalid' }
  }
  try {
    return { monitor: JSON.parse(readFileSync(target, 'utf8')) }
  } catch {
    return { error: 'monitor-state-invalid' }
  }
}

function loadRetryContext({ repo, model, stage, runId, statePath }) {
  const hasRetryArg = model !== undefined || stage !== undefined || runId !== undefined || statePath !== undefined
  if (!hasRetryArg) return { active: false }
  if (typeof model !== 'string' || !model || typeof stage !== 'string' || !stage || (runId === undefined && statePath === undefined) || (runId !== undefined && statePath !== undefined)) {
    return { active: true, error: 'incomplete-retry-context' }
  }
  const state = readMonitorState(repo, { runId, statePath })
  if (state.error) return { active: true, error: state.error }
  return { active: true, monitor: state.monitor }
}

export function dispatchPreflight({ repo, defaultRef, harness, role, effort, model, stage, runId, statePath }) {
  let registry
  try {
    registry = JSON.parse(git(repo, ['show', `${trustedRef(repo, defaultRef)}:agent-registry.json`]))
  } catch {
    return 'registry-snapshot-unavailable'
  }
  const schemas = resolve(dirname(fileURLToPath(import.meta.url)), '../../dev-flow-support/assets/schemas')
  const capabilityRefusal = preflightCapability(registry, { harness, role, effort }, schemas)
  if (capabilityRefusal) return capabilityRefusal
  const context = loadRetryContext({ repo, model, stage, runId, statePath })
  if (!context.active) return null
  if (context.error) return context.error
  return preflightRetry(context.monitor, { harness, model, effort, role, stage })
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
  const valueFlags = new Set(['--rigor', '--model', '--stage', '--run-id', '--state'])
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
    console.error('usage: dispatch-preflight.mjs [--rigor LEVEL] [--run-id ID | --state FILE] [--stage STAGE] [--model MODEL] REPO DEFAULT_REF HARNESS ROLE [EFFORT]')
    process.exitCode = 2
  } else {
    const { options, repo, defaultRef, harness, role, effort } = parsed
    const retryFlagsPresent =
      options.model !== undefined || options.stage !== undefined || options['run-id'] !== undefined || options.state !== undefined
    if (retryFlagsPresent && (!options.model || !options.stage || (!options['run-id'] && !options.state) || (options['run-id'] && options.state))) {
      console.error('usage: dispatch-preflight.mjs [--rigor LEVEL] [--run-id ID | --state FILE] [--stage STAGE] [--model MODEL] REPO DEFAULT_REF HARNESS ROLE [EFFORT]')
      process.exitCode = 2
    } else {
      const refusal = dispatchPreflight({
        repo,
        defaultRef,
        harness,
        role,
        effort,
        model: options.model,
        stage: options.stage,
        runId: options['run-id'],
        statePath: options.state,
      })
      if (refusal) {
        console.error(`dispatch-preflight: ${refusal}`)
        if (refusal !== 'monitor-state-invalid' && refusal !== 'incomplete-retry-context') {
          let retryContext
          if (refusal === 'identical-retry-after-no-required-artifact') {
            const loaded = loadRetryContext({
              repo,
              model: options.model,
              stage: options.stage,
              runId: options['run-id'],
              statePath: options.state,
            })
            retryContext = { harness, model: options.model, effort, role, stage: options.stage, monitor: loaded.monitor }
          }
          const { option, unavailable } = escalationReport({ repo, defaultRef, role, rigor: options.rigor, retryContext })
          if (unavailable) console.error(`dispatch-preflight: escalation-unavailable: ${unavailable}`)
          else if (option) console.error(`dispatch-preflight: escalation-option role=${option.role} rigor=${option.rigor} tier_escalation=${option.tier_escalation} from=${option.from} to=${option.to}`)
        }
        process.exitCode = 1
      } else console.log('ok')
    }
  }
}
