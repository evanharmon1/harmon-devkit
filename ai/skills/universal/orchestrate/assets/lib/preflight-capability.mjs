import { existsSync } from 'node:fs'
import { basename, join } from 'node:path'

function isValidAgentRunBudget(budget) {
  return (
    budget !== null &&
    typeof budget === 'object' &&
    !Array.isArray(budget) &&
    Number.isSafeInteger(budget.max_agent_runs) &&
    budget.max_agent_runs >= 0 &&
    Array.isArray(budget.reservations) &&
    budget.reservations.every(
      (entry) =>
        entry !== null &&
        typeof entry === 'object' &&
        !Array.isArray(entry) &&
        typeof entry.event === 'string' &&
        entry.event.length > 0 &&
        Number.isSafeInteger(entry.ordinal) &&
        entry.ordinal > 0 &&
        (entry.tuple === undefined ||
          entry.tuple === null ||
          (typeof entry.tuple === 'object' &&
            !Array.isArray(entry.tuple) &&
            typeof entry.tuple.harness === 'string' &&
            entry.tuple.harness.length > 0 &&
            typeof entry.tuple.model === 'string' &&
            entry.tuple.model.length > 0 &&
            typeof entry.tuple.effort === 'string' &&
            typeof entry.tuple.role === 'string' &&
            entry.tuple.role.length > 0 &&
            typeof entry.tuple.stage === 'string' &&
            entry.tuple.stage.length > 0)) &&
        (entry.outcome === undefined ||
          entry.outcome === null ||
          entry.outcome === 'completed' ||
          entry.outcome === 'no-required-artifact')
    )
  )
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

function modelMatchesEntry(familySlug, modelEntry, harness, modelName) {
  if (!modelEntry || typeof modelEntry !== 'object') return null
  if (modelEntry.cli_ids?.[harness] === modelName || modelEntry.slug === modelName) {
    return modelEntry.tier ?? null
  }
  if (!Array.isArray(modelEntry.versions)) return null
  for (const version of modelEntry.versions) {
    if (!version || typeof version !== 'object') continue
    const candidates = [
      `${modelEntry.slug}-${version.slug}`,
      `${familySlug}-${version.slug}-${modelEntry.slug}`,
      `${familySlug}-${modelEntry.slug}-${version.slug}`,
    ]
    if (
      candidates.includes(modelName) ||
      modelName.startsWith(`${familySlug}-${version.slug}-${modelEntry.slug}-`) ||
      modelName.startsWith(`${familySlug}-${modelEntry.slug}-${version.slug}-`)
    ) {
      return version.tier ?? modelEntry.tier ?? null
    }
  }
  return null
}

function resolveModelContext(registry, harness, model) {
  const harnesses = Array.isArray(registry?.harnesses) ? registry.harnesses : []
  const families = Array.isArray(registry?.families) ? registry.families : []
  const harnessEntry = harnesses.find((entry) => entry?.slug === harness)
  if (!harnessEntry) return { familySlug: null, familyEntry: null, modelTier: null }

  if (harnessEntry.family_constraint?.kind === 'fixed') {
    const familySlug = harnessEntry.family_constraint.family
    const familyEntry = families.find((entry) => entry?.slug === familySlug) ?? null
    let modelTier = null
    for (const modelEntry of familyEntry?.models ?? []) {
      modelTier = modelMatchesEntry(familySlug, modelEntry, harness, model)
      if (modelTier) break
    }
    return { familySlug, familyEntry, modelTier }
  }

  const matched = []
  for (const familyEntry of families) {
    if (!familyEntry || typeof familyEntry.slug !== 'string') continue
    for (const modelEntry of familyEntry.models ?? []) {
      const tier = modelMatchesEntry(familyEntry.slug, modelEntry, harness, model)
      if (tier) matched.push({ familySlug: familyEntry.slug, familyEntry, modelTier: tier })
    }
  }
  if (matched.length === 1) return matched[0]
  return { familySlug: null, familyEntry: null, modelTier: null }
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

export function preflightCapability(registry, { harness, role, effort }, schemasDir) {
  const selected = Array.isArray(registry?.harnesses) ? registry.harnesses.find((entry) => entry?.slug === harness) : undefined
  if (!selected) return 'unsupported-harness'
  if (!Array.isArray(selected.roles) || !selected.roles.includes(role)) return 'unsupported-role'
  if (typeof effort !== 'string' || !Array.isArray(selected.efforts) || (selected.efforts.length ? !selected.efforts.includes(effort) : Boolean(effort))) return 'unsupported-effort'
  const schema = Array.isArray(registry?.roles) ? registry.roles.find((entry) => entry?.slug === role)?.result_schema : undefined
  if (typeof schema !== 'string' || !/^ai\/schemas\/result\.[a-z]+\.schema\.json$/.test(schema) || !existsSync(join(schemasDir, basename(schema)))) return 'missing-result-schema'
  return null
}

export function preflightRetry(monitor, tuple) {
  if (monitor === null || monitor === undefined) return null
  if (typeof monitor !== 'object' || Array.isArray(monitor)) return 'monitor-state-invalid'
  const budget = monitor.agent_run_budget
  if (budget === undefined || budget === null) return null
  if (!isValidAgentRunBudget(budget)) return 'monitor-state-invalid'
  if (budget.reservations.some((entry) => entry.outcome === 'no-required-artifact' && sameTuple(entry.tuple, tuple))) {
    return 'identical-retry-after-no-required-artifact'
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

// Only offer an escalation option that [role.*] preferences and the registry
// authorize within the same family, without exceeding one rung above the profile.
export function authorizedEscalationOption(policy, registry, { harness, model, role, stage, monitor }) {
  const option = escalationOption(policy, role)
  if (!option) return null
  const roleConfig = policy.roles[role]
  if (Array.isArray(roleConfig.harnesses) && roleConfig.harnesses.length > 0 && !roleConfig.harnesses.includes(harness)) return null
  const { familySlug, familyEntry, modelTier } = resolveModelContext(registry, harness, model)
  if (!familySlug || !Array.isArray(roleConfig.families) || !roleConfig.families.includes(familySlug)) return null
  if (!familySupportsTier(familyEntry, option.to)) return null
  const ladder = policy.tier_order
  const toIndex = ladder.indexOf(option.to)
  if (modelTier && ladder.indexOf(modelTier) >= toIndex) return null
  const reservations = monitor?.agent_run_budget?.reservations ?? []
  if (
    reservations.some(
      (entry) =>
        entry?.outcome === 'no-required-artifact' &&
        entry?.tuple?.harness === harness &&
        entry?.tuple?.role === role &&
        entry?.tuple?.stage === stage &&
        resolveModelContext(registry, harness, entry.tuple.model).modelTier === option.to
    )
  ) {
    return null
  }
  return option
}
