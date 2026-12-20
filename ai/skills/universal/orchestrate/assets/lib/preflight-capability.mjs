import { existsSync } from 'node:fs'
import { basename, join } from 'node:path'
import { canonicalTier } from '../../../dev-flow-support/assets/devflow-policy.mjs'

export const RUN_STAGES = new Set([
  'kickoff', 'claim', 'explore', 'plan', 'implement', 'verify', 'challenge', 'review', 'security', 'integration',
])

const isPlainObject = (value) => value !== null && typeof value === 'object' && !Array.isArray(value)

// One shared rule set for durable monitor budget state (read by both JS and shell).
export function isValidMonitorBudgetState(monitor) {
  if (!isPlainObject(monitor) || monitor.version !== 1 || !Array.isArray(monitor.actions)) return false
  const budget = monitor.agent_run_budget
  if (budget === undefined || budget === null) return true
  if (
    !isPlainObject(budget) ||
    !Number.isSafeInteger(budget.max_agent_runs) ||
    budget.max_agent_runs < 0 ||
    !Array.isArray(budget.reservations)
  ) {
    return false
  }
  return budget.reservations.every(
    (entry) =>
      isPlainObject(entry) &&
      typeof entry.event === 'string' &&
      entry.event.length > 0 &&
      Number.isSafeInteger(entry.ordinal) &&
      entry.ordinal > 0 &&
      (entry.tuple === undefined ||
        entry.tuple === null ||
        (isPlainObject(entry.tuple) &&
          typeof entry.tuple.harness === 'string' &&
          entry.tuple.harness.length > 0 &&
          typeof entry.tuple.model === 'string' &&
          entry.tuple.model.length > 0 &&
          typeof entry.tuple.effort === 'string' &&
          typeof entry.tuple.role === 'string' &&
          entry.tuple.role.length > 0 &&
          RUN_STAGES.has(entry.tuple.stage))) &&
      (entry.outcome === undefined || entry.outcome === null || entry.outcome === 'no-required-artifact')
  )
}

function versionDisplayIds(familySlug, version) {
  if (typeof version?.display_name !== 'string' || !version.display_name) return []
  const slugified = version.display_name.toLowerCase().replaceAll(' ', '-')
  return [
    `${familySlug}-${slugified}`,
    `${familySlug}-${slugified.replaceAll('.', '-')}`,
  ]
}

// Resolve a model identifier strictly through agent-registry.json (no guessing).
function resolveModelIdentity(registry, harness, modelName) {
  if (typeof modelName !== 'string' || !modelName) return null
  const harnesses = Array.isArray(registry?.harnesses) ? registry.harnesses : []
  const families = Array.isArray(registry?.families) ? registry.families : []
  const harnessEntry = harnesses.find((entry) => entry?.slug === harness)
  if (!harnessEntry) return null

  const fixedFamily = harnessEntry.family_constraint?.kind === 'fixed' ? harnessEntry.family_constraint.family : null
  const candidateFamilies = fixedFamily ? families.filter((entry) => entry?.slug === fixedFamily) : families
  const matched = []

  for (const familyEntry of candidateFamilies) {
    if (!familyEntry || typeof familyEntry.slug !== 'string') continue
    for (const modelEntry of familyEntry.models ?? []) {
      if (!modelEntry || typeof modelEntry.slug !== 'string') continue
      const cliIdMatch = fixedFamily
        ? modelEntry.cli_ids?.[harness] === modelName
        : Object.values(modelEntry.cli_ids ?? {}).includes(modelName)
      let tier = null
      if (cliIdMatch || modelEntry.slug === modelName || `${familyEntry.slug}/${modelEntry.slug}` === modelName) {
        tier = modelEntry.tier ?? null
      } else if (Array.isArray(modelEntry.versions)) {
        const hit = modelEntry.versions.find((version) => versionDisplayIds(familyEntry.slug, version).includes(modelName))
        if (hit) tier = hit.tier ?? modelEntry.tier ?? null
      }
      if (typeof tier === 'string' && tier) {
        matched.push({ familySlug: familyEntry.slug, familyEntry, modelSlug: modelEntry.slug, tier })
      }
    }
  }
  return matched.length === 1 ? matched[0] : null
}

function resolveModelForEscalation(registry, harness, modelName, effort) {
  const direct = resolveModelIdentity(registry, harness, modelName)
  if (direct) return direct
  if (typeof modelName === 'string' && typeof effort === 'string' && effort && modelName.endsWith(`-${effort}`)) {
    return resolveModelIdentity(registry, harness, modelName.slice(0, -(effort.length + 1)))
  }
  return null
}

function familySupportsTier(familyEntry, tier) {
  if (!Array.isArray(familyEntry?.models)) return false
  return familyEntry.models.some((modelEntry) => {
    if (!modelEntry || typeof modelEntry !== 'object') return false
    if (Array.isArray(modelEntry.versions) && modelEntry.versions.length > 0) {
      return modelEntry.versions.some((version) => version && version.retired !== true && (version.tier ?? modelEntry.tier) === tier)
    }
    return modelEntry.tier === tier
  })
}

export function preflightCapability(registry, { harness, role, effort, stage }, schemasDir) {
  const selected = Array.isArray(registry?.harnesses) ? registry.harnesses.find((entry) => entry?.slug === harness) : undefined
  if (!selected) return 'unsupported-harness'
  if (!Array.isArray(selected.roles) || !selected.roles.includes(role)) return 'unsupported-role'
  if (typeof effort !== 'string' || !Array.isArray(selected.efforts) || (selected.efforts.length ? !selected.efforts.includes(effort) : Boolean(effort))) return 'unsupported-effort'
  const schema = Array.isArray(registry?.roles) ? registry.roles.find((entry) => entry?.slug === role)?.result_schema : undefined
  if (typeof schema !== 'string' || !/^ai\/schemas\/result\.[a-z]+\.schema\.json$/.test(schema) || !existsSync(join(schemasDir, basename(schema)))) return 'missing-result-schema'
  if (stage !== undefined && !RUN_STAGES.has(stage)) return 'unsupported-stage'
  return null
}

function sameTuple(recorded, target) {
  return (
    recorded !== null &&
    typeof recorded === 'object' &&
    recorded.harness === target.harness &&
    recorded.model === target.model &&
    recorded.effort === target.effort &&
    recorded.role === target.role &&
    recorded.stage === target.stage
  )
}

export function preflightRetry(monitor, tuple) {
  if (!RUN_STAGES.has(tuple?.stage)) return 'unsupported-stage'
  if (!isValidMonitorBudgetState(monitor)) return 'monitor-state-invalid'
  for (const entry of monitor.agent_run_budget?.reservations ?? []) {
    if (entry.outcome === 'no-required-artifact' && sameTuple(entry.tuple, tuple)) {
      return 'identical-retry-after-no-required-artifact'
    }
  }
  return null
}

// The one-rung escalation option a resolved policy allows for a role. Report
// only: callers disclose it and never apply it. The ladder and the switch are
// the resolved policy's own (tier_order, rigor.tier_escalation).
export function escalationOption(policy, role) {
  const ladder = policy?.tier_order
  if (policy?.rigor?.tier_escalation !== true || !Array.isArray(ladder) || !Object.hasOwn(policy.roles ?? {}, role)) return null
  const from = policy.roles[role]?.tier
  const at = ladder.indexOf(from)
  if (at < 0 || at === ladder.length - 1) return null
  return { role, rigor: policy.rigor.level, tier_escalation: true, from, to: ladder[at + 1] }
}

// Only offer escalation when the failed model sits on the role's profile rung,
// [role.*] preferences allow a non-retired higher-tier model in the same family,
// and no prior no-required-artifact failure already reached the offered rung.
export function authorizedEscalationOption(policy, registry, { harness, model, effort, role, stage, monitor }) {
  const option = escalationOption(policy, role)
  if (!option) return null
  const roleConfig = policy.roles[role]
  if (Array.isArray(roleConfig.harnesses) && roleConfig.harnesses.length > 0 && !roleConfig.harnesses.includes(harness)) return null
  const resolved = resolveModelForEscalation(registry, harness, model, effort)
  // The registry may spell the bottom rung either way (`micro`, or its
  // deprecated alias `local`); compare in the policy ladder's spelling.
  if (!resolved || canonicalTier(resolved.tier, policy.tier_order) !== option.from) return null
  if (!Array.isArray(roleConfig.families) || !roleConfig.families.includes(resolved.familySlug)) return null
  if (!familySupportsTier(resolved.familyEntry, option.to)) return null
  const ladder = policy.tier_order
  const toIndex = ladder.indexOf(option.to)
  const reservations = monitor?.agent_run_budget?.reservations ?? []
  for (const entry of reservations) {
    if (
      entry?.outcome === 'no-required-artifact' &&
      entry?.tuple?.harness === harness &&
      entry?.tuple?.role === role &&
      entry?.tuple?.stage === stage
    ) {
      const prior = resolveModelForEscalation(registry, harness, entry.tuple.model, entry.tuple.effort)
      if (!prior) return null
      const priorIndex = ladder.indexOf(canonicalTier(prior.tier, ladder))
      if (priorIndex < 0 || priorIndex >= toIndex) return null
    }
  }
  return option
}
