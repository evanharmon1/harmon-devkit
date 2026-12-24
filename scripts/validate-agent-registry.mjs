#!/usr/bin/env node

import fs from 'node:fs'
import path from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'
// The subset validator moved into the dev-flow-support skill package with the
// rest of the v2 runtime (harmon-devkit#974). This registry validator stays at
// the repository root — it guards `agent-registry.json`, a root file, and is
// not something a consumer runs — so it reaches INTO the skills tree for the
// one implementation rather than keeping a second copy under scripts/lib/.
// Root-to-skill is the allowed direction; the reverse — a vendored asset
// reaching a repository-root scripts/ path — is what #974 forbids. Nothing
// enforces that mechanically yet: scripts/test-skills.sh covers AC 5 (a synced
// consumer can execute the dev-flow runtime entrypoints), and the guard itself
// is tracked as harmon-devkit#1099.
import { createSchemaValidator } from '../ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs'
import { canonicalTier } from './lib/tier-ladder.mjs'

// REPO_ROOT — resolved from this script's own location, not the caller's cwd,
// so a role/finder's repo-relative result_schema path (e.g.
// "ai/schemas/result.challenger.schema.json") checks against the real schema
// tree even when the registry document under validation lives in a tmpdir
// copy (scripts/test-agent-registry.sh's mutation tests) or an unrelated cwd.
const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')

const registryPath = path.resolve(process.argv[2] ?? 'agent-registry.json')
const schemaPath = path.resolve(
  process.argv[3] ?? path.join(path.dirname(registryPath), 'agent-registry.schema.json')
)

function loadJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (error) {
    console.error(`agent registry: cannot read valid JSON from ${file}: ${error.message}`)
    process.exit(1)
  }
}

const registry = loadJson(registryPath)
const schema = loadJson(schemaPath)
const errors = []
const engine = createSchemaValidator(schema)

try {
  engine.assertSupportedSchema(schema)
} catch (error) {
  console.error(`agent registry: invalid or unsupported schema: ${error.message}`)
  process.exit(1)
}

function duplicateSlugs(rows) {
  const seen = new Set()
  return rows.map((row) => row.slug).filter((slug) => seen.has(slug) || !seen.add(slug))
}

function semanticError(message) {
  errors.push(`registry: ${message}`)
}

errors.push(...engine.validate(registry, schema, '$registry'))

// A caller can supply a legacy schema that does not require kind. Check it
// before selecting the fields below, even when that schema accepts the row.
const REQUIRED_FINDER_FIELDS = {
  agent: ['harness', 'family', 'prompt_file', 'role'],
  cli: ['normalizer', 'invocation', 'raw_shape', 'severity_map', 'role'],
  pr: ['collection', 'trusted_actor_id', 'trusted_actor_login', 'raw_shape', 'severity_map']
}
if (Array.isArray(registry?.finders)) {
  for (const finder of registry.finders) {
    if (typeof finder?.kind !== 'string' || !Object.hasOwn(REQUIRED_FINDER_FIELDS, finder.kind)) {
      semanticError(
        `finder ${finder?.slug}: set kind to cli for local-cli, pr for pr-cloud, or agent for a role agent`
      )
    }
  }
}

// Cross-record constraints cannot be expressed by the structural schema alone.
if (errors.length === 0) {
  const familySlugs = new Set(registry.families.map((family) => family.slug))
  const harnessesBySlug = new Map(registry.harnesses.map((harness) => [harness.slug, harness]))

  for (const slug of duplicateSlugs(registry.families))
    semanticError(`duplicate family slug: ${slug}`)
  for (const slug of duplicateSlugs(registry.harnesses))
    semanticError(`duplicate harness slug: ${slug}`)
  const legacyClaimOwners = new Map()
  for (const family of registry.families) {
    for (const label of family.legacy_claim_labels ?? []) {
      const owner = legacyClaimOwners.get(label)
      if (owner) {
        semanticError(
          `legacy claim label ${label} is shared by families ${owner} and ${family.slug}`
        )
      } else {
        legacyClaimOwners.set(label, family.slug)
      }
    }
  }
  for (const slug of duplicateSlugs(registry.foreman_adapters)) {
    semanticError(`duplicate Foreman adapter slug: ${slug}`)
  }

  // The one check of a row that names a harness: the harness is registered,
  // accepts the family and, when the row names a role, supports that role.
  function checkHarness(label, harnessSlug, familySlug, role = null) {
    const harness = harnessesBySlug.get(harnessSlug)
    if (!familySlugs.has(familySlug)) {
      semanticError(`${label} references unknown family ${familySlug}`)
    }
    if (!harness) {
      semanticError(`${label} references unknown harness ${harnessSlug}`)
      return
    }
    if (
      harness.family_constraint.kind === 'fixed' &&
      harness.family_constraint.family !== familySlug
    ) {
      semanticError(
        `${label} references harness ${harnessSlug}, which is fixed to family ${harness.family_constraint.family}`
      )
    }
    if (role !== null && !harness.roles.includes(role)) {
      semanticError(
        `${label} references harness ${harnessSlug}, which does not support role ${role} (roles: ${harness.roles.join(', ')})`
      )
    }
  }

  // Broker harnesses look up identifiers across every value of cli_ids.
  const cliIdOwners = new Map()
  for (const family of registry.families) {
    for (const slug of duplicateSlugs(family.models)) {
      semanticError(`family ${family.slug} has duplicate model slug: ${slug}`)
    }
    for (const model of family.models) {
      for (const [harnessSlug, cliId] of Object.entries(model.cli_ids ?? {})) {
        checkHarness(`family ${family.slug} model ${model.slug} cli_ids`, harnessSlug, family.slug)
        if (typeof cliId !== 'string' || cliId.trim().length === 0 || cliId !== cliId.trim()) {
          semanticError(
            `family ${family.slug} model ${model.slug} cli_ids.${harnessSlug} must be a non-empty string without surrounding whitespace`
          )
          continue
        }
        const owner = cliIdOwners.get(cliId)
        const line = `${family.slug}/${model.slug}`
        if (owner && owner !== line) {
          semanticError(`CLI id ${cliId} is shared by ${owner} and ${line}`)
        } else {
          cliIdOwners.set(cliId, line)
        }
      }
    }
    if (harnessesBySlug.has(family.slug)) {
      semanticError(`slug ${family.slug} is both a model family and a harness`)
    }
  }

  for (const [name, namespace] of Object.entries(registry.labels)) {
    if (namespace.prefix !== name) semanticError(`${name} label prefix must be ${name}`)
    if (namespace.axis !== 'model') semanticError(`${name} labels must use the model axis`)
    if (!namespace.scopes.includes('family') || !namespace.scopes.includes('model')) {
      semanticError(`${name} labels must support family-level and optional model-level forms`)
    }
    if (namespace.arming !== false) semanticError(`${name} labels must never arm dispatch`)
  }

  for (const harness of registry.harnesses) {
    const constraint = harness.family_constraint
    if (constraint.kind === 'fixed') {
      if (!constraint.family) {
        semanticError(`harness ${harness.slug} has a fixed family constraint without a family`)
      } else if (!familySlugs.has(constraint.family)) {
        semanticError(`harness ${harness.slug} references unknown family ${constraint.family}`)
      }
      if (Object.hasOwn(constraint, 'default_family')) {
        semanticError(
          `harness ${harness.slug} has a default_family on a fixed constraint — fixed constraints use family, not default_family`
        )
      }
    } else if (constraint.kind === 'broker') {
      if (Object.hasOwn(constraint, 'family')) {
        semanticError(
          `harness ${harness.slug} has family ${constraint.family} on a broker constraint — did you mean default_family?`
        )
      }
      if (
        Object.hasOwn(constraint, 'default_family') &&
        !familySlugs.has(constraint.default_family)
      ) {
        semanticError(
          `harness ${harness.slug} broker default_family references unknown family ${constraint.default_family}`
        )
      }
    }

    // Provider-rewired harnesses are named claude-code-<fixed-family>, optionally
    // with a -local suffix for a local-endpoint variant of the same family (ADR
    // 0005 D9 amendment) — claude-code-qwen-local stays fixed to family "qwen",
    // not a separate "qwen-local" family.
    if (harness.provider_rewired) {
      const expected = constraint.kind === 'fixed' ? `claude-code-${constraint.family}` : null
      if (
        constraint.kind !== 'fixed' ||
        (harness.slug !== expected && harness.slug !== `${expected}-local`)
      ) {
        semanticError(
          `provider-rewired harness ${harness.slug} must be named claude-code-<fixed-family> or claude-code-<fixed-family>-local`
        )
      }
      if (harness.model_resolution.owner !== 'provider-wrapper') {
        semanticError(
          `provider-rewired harness ${harness.slug} must delegate model resolution to provider-wrapper`
        )
      }
    } else if (harness.model_resolution.owner === 'provider-wrapper') {
      semanticError(
        `non-rewired harness ${harness.slug} cannot delegate model resolution to provider-wrapper`
      )
    }
  }

  for (const adapter of registry.foreman_adapters) {
    if (adapter.harness !== null && !harnessesBySlug.has(adapter.harness)) {
      semanticError(`Foreman adapter ${adapter.slug} maps unknown harness ${adapter.harness}`)
    }
    if (adapter.production_dispatchable) {
      if (adapter.classification !== 'production' || adapter.harness === null) {
        semanticError(
          `production-dispatchable Foreman adapter ${adapter.slug} needs a production harness mapping`
        )
      }
      if (!adapter.provision_label) {
        semanticError(
          `production-dispatchable Foreman adapter ${adapter.slug} must provision its selector label`
        )
      }
    }
    if (adapter.classification === 'test-only') {
      if (adapter.production_dispatchable || adapter.provision_label) {
        semanticError(
          `test-only Foreman adapter ${adapter.slug} cannot dispatch or provision a public label`
        )
      }
    }
    if (adapter.provision_label && !adapter.production_dispatchable) {
      semanticError(
        `Foreman adapter ${adapter.slug} cannot provision a label unless it is production-dispatchable`
      )
    }
  }

  const mock = registry.foreman_adapters.find((adapter) => adapter.slug === 'mock')
  if (
    !mock ||
    mock.source_file !== 'mock.sh' ||
    mock.classification !== 'test-only' ||
    mock.harness !== null ||
    mock.production_dispatchable ||
    mock.provision_label
  ) {
    semanticError('mock must be a mapped file-only, test-only, non-provisionable Foreman adapter')
  }

  const claude = registry.foreman_adapters.find((adapter) => adapter.slug === 'claude')
  if (!claude || claude.harness !== 'claude-code' || claude.source_file !== 'claude.sh') {
    semanticError('legacy Foreman adapter claude must map claude.sh to harness claude-code')
  }
  if (
    !claude ||
    claude.classification !== 'production' ||
    !claude.production_dispatchable ||
    !claude.provision_label
  ) {
    semanticError('legacy Foreman adapter claude must be production-dispatchable and provisionable')
  }

  const minimax = registry.harnesses.find((harness) => harness.slug === 'claude-code-minimax')
  if (
    !familySlugs.has('minimax') ||
    !minimax ||
    minimax.family_constraint.kind !== 'fixed' ||
    minimax.family_constraint.family !== 'minimax' ||
    !minimax.provider_rewired
  ) {
    semanticError(
      'MiniMax must use family minimax and provider-rewired harness claude-code-minimax'
    )
  }

  // ── roles[] (specs/dev-flow-v2.md 'Roles and authority', #635) ──────────
  const REQUIRED_ROLE_SLUGS = ['orchestrator', 'implementer', 'challenger', 'reviewer', 'integrator']
  // The exact writes[] set each role must declare — verbatim from
  // specs/dev-flow-v2.md's 'Roles and authority' table. challenger/reviewer
  // are omitted (checked separately above: must be empty).
  const EXPECTED_ROLE_WRITES = {
    orchestrator: [
      'dispositions',
      'the adjudication record',
      'gh pr create --draft',
      'the PR body',
      'evidence and run-record comments',
      'gh pr ready'
    ],
    implementer: [
      'commits on the branch its dispatch names',
      'feature-branch round pushes through the round-push broker'
    ],
    integrator: [
      'the brokered Codex trigger comment',
      'brokered thread replies containing text supplied by the orchestrator'
    ]
  }
  const roleBySlug = new Map(registry.roles.map((role) => [role.slug, role]))

  for (const required of REQUIRED_ROLE_SLUGS) {
    if (!roleBySlug.has(required)) semanticError(`roles[] is missing required role ${required}`)
  }
  for (const slug of duplicateSlugs(registry.roles)) {
    semanticError(`duplicate role slug: ${slug}`)
  }
  for (const role of registry.roles) {
    if (role.slug === 'orchestrator') {
      if (role.result_schema !== null) {
        semanticError('role orchestrator returns no result and must have result_schema: null')
      }
    } else {
      // Bound to the role's OWN slug, not merely "non-null and some existing
      // file" — the latter would accept e.g. challenger.result_schema
      // pointing at result.implementer.schema.json, letting a payload with
      // no finding core satisfy the challenge stage's own role contract.
      const expected = `ai/schemas/result.${role.slug}.schema.json`
      if (role.result_schema !== expected) {
        semanticError(`role ${role.slug} must name its own result schema (${expected}), found ${role.result_schema}`)
      } else if (!fs.existsSync(path.join(REPO_ROOT, role.result_schema))) {
        // Defense in depth, not reachable via a registry-only mutation now
        // that the branch above pins the value to the role's own slug: every
        // enum member IS one of today's real files by construction, so this
        // only fires if a future change deletes/renames that file on disk
        // without updating the registry to match.
        semanticError(`role ${role.slug} names result_schema ${role.result_schema}, which does not exist`)
      }
    }
    // Challenger and reviewer write nothing outside their own result, so
    // writes must be empty. The integrator has two brokered actions, while the
    // orchestrator and implementer have their own declared write sets; those
    // three roles therefore require non-empty writes.
    const mustBeEmpty = role.slug === 'challenger' || role.slug === 'reviewer'
    if (mustBeEmpty && role.writes.length !== 0) {
      semanticError(`role ${role.slug} must declare no external writes (writes: [])`)
    }
    if (!mustBeEmpty && role.writes.length === 0) {
      semanticError(`role ${role.slug} must declare its permitted external writes (writes must be non-empty)`)
    }
    // The schema's enum bounds writes[] to the fixed vocabulary the anchor
    // spec's table uses at all, but a subset or a mixed-role write (e.g.
    // orchestrator declaring only "gh pr ready", or integrator borrowing
    // orchestrator's "the PR body") is still a false claim about that SPECIFIC
    // role's own authority — so the set for each non-empty-writes role must
    // match its own expected set exactly, not merely draw from the shared pool.
    const expectedWrites = EXPECTED_ROLE_WRITES[role.slug]
    if (expectedWrites && Array.isArray(role.writes)) {
      const actual = new Set(role.writes)
      const expected = new Set(expectedWrites)
      const missing = expectedWrites.filter((w) => !actual.has(w))
      const extra = role.writes.filter((w) => !expected.has(w))
      if (missing.length > 0 || extra.length > 0) {
        semanticError(
          `role ${role.slug} writes must exactly match its own expected set` +
            (missing.length > 0 ? `; missing: ${missing.join(', ')}` : '') +
            (extra.length > 0 ? `; unexpected: ${extra.join(', ')}` : '')
        )
      }
    }
  }

  // ── finders[] (docs/glossary.md 'finder', #635) ──────────────────────────
  const PRE_PR_STAGES = new Set(['challenge', 'review'])
  const ROLE_STAGE_AFFINITY = { challenger: 'challenge', reviewer: 'review', integrator: 'integration' }
  // Keep the schema readable by pinned Breakdown validators. It checks the
  // shape of each field (including taskfile-target), while kind selects which
  // fields must be present and non-null.
  const SURFACE_RAW_SHAPE = { 'local-cli': 'labelled-text', 'pr-cloud': 'github-review-json' }

  for (const slug of duplicateSlugs(registry.finders)) {
    semanticError(`duplicate finder slug: ${slug}`)
  }
  for (const finder of registry.finders) {
    const label = `finder ${finder.slug} (kind ${finder.kind})`
    for (const field of REQUIRED_FINDER_FIELDS[finder.kind]) {
      if (finder[field] == null) semanticError(`${label}: missing ${field}`)
    }
    // The fields the policy reader resolves a finder's model and effort from
    // (harmon-devkit#942). Optional on a cli finder, required on an agent one;
    // where present they must name registry records that agree with each other,
    // or the reader would cross-check an override against the wrong family.
    if (finder.harness != null && finder.family != null) {
      checkHarness(label, finder.harness, finder.family, finder.kind === 'agent' ? finder.role : null)
    } else if (finder.harness != null && !harnessesBySlug.has(finder.harness)) {
      semanticError(`${label} references unknown harness ${finder.harness}`)
    } else if (finder.family != null && !familySlugs.has(finder.family)) {
      semanticError(`${label} references unknown family ${finder.family}`)
    }
    if (finder.model != null) {
      const finderFamily = registry.families.find((family) => family.slug === finder.family)
      const model = finderFamily?.models.find((candidate) => candidate.slug === finder.model)
      if (!model) {
        semanticError(`${label}: model ${finder.model} is not a model of its family ${finder.family ?? '(none)'}`)
      } else if (finder.tier != null && canonicalTier(model.tier) !== canonicalTier(finder.tier)) {
        semanticError(`${label}: model ${finder.model} is tier ${model.tier}, not the declared tier ${finder.tier}`)
      }
    }
    if (finder.effort != null && !(harnessesBySlug.get(finder.harness)?.efforts ?? []).includes(finder.effort)) {
      semanticError(`${label}: effort ${finder.effort} is not an effort level of its harness ${finder.harness ?? '(none)'}`)
    }
    // Severity rules are ordered and the first match wins, so a second rule
    // with the same lower-cased match and anchor can never apply. uniqueItems
    // in the schema refuses only identical objects.
    const seenRules = new Set()
    for (const rule of finder.severity_map?.rules ?? []) {
      const match = rule.match.toLowerCase()
      const key = JSON.stringify([match, rule.anchor])
      if (seenRules.has(key)) {
        semanticError(
          `${label}: severity_map repeats match ${JSON.stringify(match)} at anchor ${rule.anchor} — the first rule wins, so the later one can never apply`
        )
      }
      seenRules.add(key)
    }
    // Among the anywhere rules, an earlier match also hides a later one that
    // starts with it as a whole word, directly or after the markup the finding
    // normalizer skips before a badge (* _ ` [ and the opening parenthesis).
    // Any text the later rule matches then matches the earlier one too.
    const anywhereRules = (finder.severity_map?.rules ?? []).filter(
      (rule) => rule.anchor === 'anywhere'
    )
    for (const [index, laterRule] of anywhereRules.entries()) {
      const later = laterRule.match.toLowerCase()
      for (const earlierRule of anywhereRules.slice(0, index)) {
        const earlier = earlierRule.match.toLowerCase()
        const at = later.indexOf(earlier)
        if (at === -1 || earlier === later) continue
        const next = later[at + earlier.length] ?? ''
        if (/^[*_`[(]*$/.test(later.slice(0, at)) && !/[a-z0-9]/.test(next)) {
          semanticError(
            `${label}: severity_map rule "${earlierRule.match}" (${earlierRule.priority}) hides later rule "${laterRule.match}" (${laterRule.priority}) at anchor anywhere — the later match starts with the earlier one as a whole word, ignoring leading markup, so it can never apply`
          )
        }
      }
    }
    if ((finder.kind === 'agent' || finder.kind === 'cli') && finder.role === 'integrator') {
      semanticError(`${label}: role must be challenger or reviewer`)
    }
    if (finder.kind === 'cli' && finder.surface !== 'local-cli') {
      semanticError(`${label}: surface must be local-cli`)
    }
    if (finder.kind === 'pr' && finder.surface !== 'pr-cloud') {
      semanticError(`${label}: surface must be pr-cloud`)
    }
    const shape = SURFACE_RAW_SHAPE[finder.surface]
    if (shape && finder.raw_shape !== shape) {
      semanticError(`${label}: surface ${finder.surface} requires raw_shape ${shape}`)
    }
    if (finder.surface === 'pr-cloud') {
      if (finder.stages.some((stage) => PRE_PR_STAGES.has(stage))) {
        semanticError(
          `finder ${finder.slug} has surface pr-cloud but is configured for a pre-PR stage (${finder.stages.filter((s) => PRE_PR_STAGES.has(s)).join(', ')}) — a PR-only finder cannot serve a stage that runs before a PR exists`
        )
      }
      if (finder.invocation != null) {
        semanticError(
          `finder ${finder.slug} has surface pr-cloud but declares an invocation — pr-cloud finders are collected, never invoked`
        )
      }
    } else if (finder.surface === 'local-cli') {
      if (finder.collection != null) {
        semanticError(
          `finder ${finder.slug} has surface local-cli but declares a collection protocol — local-cli finders are invoked, never collected`
        )
      }
    }
    if (
      finder.kind !== 'pr' &&
      (finder.trusted_actor_id != null || finder.trusted_actor_login != null)
    ) {
      semanticError(`${label}: trusted_actor_id and trusted_actor_login must both be null`)
    }
    if ((finder.trusted_actor_id == null) !== (finder.trusted_actor_login == null)) {
      semanticError(`finder ${finder.slug} must set trusted_actor_id and trusted_actor_login together (both null or both present)`)
    }
    // A pre-PR confidence stage (challenge/review) has no "collected,
    // role-less" concept the way integration's codex-cloud does — the ONLY
    // way to produce evidence for those stages in this contract is a real
    // challenger/reviewer dispatch returning its own enveloped result, so a
    // finder configured for one must declare that role. Without this, a
    // role:null finder skipped every role/schema/stage-affinity check below
    // entirely (they all live inside `if (finder.role !== null)`) and could
    // be selected for a confidence stage with no schema-bound contract at
    // all — the reverse half of role dispatch (finder -> role), unchecked.
    if (finder.role === null && finder.stages.some((stage) => PRE_PR_STAGES.has(stage))) {
      semanticError(
        `finder ${finder.slug} serves a pre-PR confidence stage (${finder.stages.filter((s) => PRE_PR_STAGES.has(s)).join(', ')}) but declares no role — challenge/review has no collected, role-less finder concept; every such finder must be a real challenger or reviewer dispatch`
      )
    }
    // Digits-only shape, checked here rather than a schema `pattern`: the
    // breakdown skill's independent, more restrictive schema-subset engine
    // (for validating a fetched remote repo's registry) only permits a fixed,
    // pre-vetted allowlist of pattern strings, and a GitHub actor id has no
    // fixed enum to fall back on the way result_schema/role do.
    if (typeof finder.trusted_actor_id === 'string' && !/^[1-9][0-9]*$/.test(finder.trusted_actor_id)) {
      semanticError(`finder ${finder.slug} trusted_actor_id must be a digits-only GitHub actor id: ${finder.trusted_actor_id}`)
    }
    if (finder.role === null) {
      // The converse of the "own result_schema" binding below: a role-less
      // finder (a collected review product, never its own enveloped result —
      // see the field's own description) has no role to derive an expected
      // result_schema from, so it must declare none either. Without this, a
      // finder could claim role:null (skipping every role check below)
      // while still naming a real result_schema, an internally contradictory
      // pair no check caught.
      if (finder.result_schema !== null) {
        semanticError(
          `finder ${finder.slug} declares role null but names result_schema ${finder.result_schema} — a role-less finder has no role to derive an expected schema from and must declare result_schema null too`
        )
      }
    } else {
      const role = roleBySlug.get(finder.role)
      if (!role) {
        semanticError(`finder ${finder.slug} names unknown role ${finder.role}`)
      } else {
        if (finder.result_schema !== role.result_schema) {
          semanticError(
            `finder ${finder.slug} declares role ${finder.role} but result_schema ${finder.result_schema} does not match that role's own result_schema ${role.result_schema}`
          )
        }
        const requiredStage = ROLE_STAGE_AFFINITY[finder.role]
        if (requiredStage && finder.stages.some((stage) => stage !== requiredStage)) {
          semanticError(
            `finder ${finder.slug} declares role ${finder.role} but is configured for a stage outside that role's own affinity (${finder.stages.join(', ')}, expected only ${requiredStage})`
          )
        }
      }
    }
  }

  // ── finder collection profiles, raw shapes and severity maps (#796) ─────
  // A second cloud finder is meant to be a REGISTRY entry rather than a second
  // checker, so the trigger mechanism, the terminal-result signals and the
  // severity vocabulary all live in the entry. That only holds if a
  // half-declared profile is refused here: a mode whose driving field is null
  // would otherwise reach the checker and silently take Codex's path.
  // Per verdict_mode, the terminal_signals fields the mode CONSUMES (each must
  // be non-null) and the fields it cannot consume (each must be null).
  // severity_marker is deliberately in neither list: it is an extra
  // fail-closed guard on a body, not a mode driver, and is optional in all
  // three modes.
  const VERDICT_MODE_FIELDS = {
    'clean-sentence': {
      required: ['clean_verdict', 'metadata_line', 'about_summary', 'heading', 'carrier_sentence'],
      forbidden: ['actionable_pattern']
    },
    'actionable-count': {
      required: ['actionable_pattern'],
      forbidden: ['clean_verdict', 'metadata_line', 'about_summary', 'heading', 'carrier_sentence']
    },
    'inline-comment-count': {
      required: [],
      forbidden: ['clean_verdict', 'actionable_pattern', 'metadata_line', 'about_summary', 'heading', 'carrier_sentence']
    }
  }
  // harmon-devkit#1927: under head_binding commit-link the inline-comment-count
  // mode also reads a top-level summary comment: metadata_line is the regex for
  // that comment's marker line and carrier_sentence is the text the reviewed
  // commit's link follows — so the binding flips both from forbidden to
  // required for this one mode.
  const COMMIT_LINK_MODE_FIELDS = {
    required: ['metadata_line', 'carrier_sentence'],
    forbidden: ['clean_verdict', 'actionable_pattern', 'about_summary', 'heading']
  }

  const finderActorIds = new Map()
  for (const finder of registry.finders) {
    // A shared actor id would make two finders' evidence indistinguishable:
    // the checker authenticates a result by immutable actor id alone, so one
    // finder's clean verdict would satisfy the other's cycle.
    if (typeof finder.trusted_actor_id === 'string') {
      const owner = finderActorIds.get(finder.trusted_actor_id)
      if (owner) {
        semanticError(
          `finder ${finder.slug} shares trusted_actor_id ${finder.trusted_actor_id} with finder ${owner} — two finders' evidence would be indistinguishable`
        )
      } else {
        finderActorIds.set(finder.trusted_actor_id, finder.slug)
      }
    }
    // Cross-anchor shadows (#893): priorityOf (normalize-finder-findings.mjs)
    // walks ALL rules through leadingHit in declaration order regardless of
    // anchor. For a non-anywhere rule, leadingHit delegates to matchesRule
    // and returns 0 or -1 — the rule still occupies its array position in the
    // loop. An earlier anywhere rule whose match is identical to or a
    // word-bounded prefix of a later leading-token rule's match fires first
    // whenever that match appears at a line start, because leadingHit's
    // anywhere path finds it before the loop reaches the leading-token rule's
    // matchesRule delegation. The reverse (earlier leading-token, later
    // anywhere) is NOT a shadow: leading-token's matchesRule requires the
    // trimmed text's first whitespace-delimited token to equal the match
    // exactly, so the anywhere rule fires independently for any occurrence
    // that is not the leading token. No finder mixes anchors today; this
    // guards future edits.
    const allRules = finder.severity_map?.rules ?? []
    for (let j = 1; j < allRules.length; j++) {
      for (let i = 0; i < j; i++) {
        if (allRules[i].anchor === allRules[j].anchor) continue
        if (allRules[i].anchor !== 'anywhere' || allRules[j].anchor !== 'leading-token') continue
        const earlier = String(allRules[i].match).toLowerCase()
        const later = String(allRules[j].match).toLowerCase()
        if (
          later.startsWith(earlier) &&
          (earlier.length === later.length || !/[a-z0-9]/.test(later[earlier.length]))
        ) {
          semanticError(
            `finder ${finder.slug} severity_map rule "${allRules[i].match}" (${allRules[i].priority}) at anchor ${allRules[i].anchor} shadows later rule "${allRules[j].match}" (${allRules[j].priority}) at anchor ${allRules[j].anchor} — priorityOf evaluates leadingHit for all rules in declaration order, and the earlier anywhere match fires first at any line-start position`
          )
        }
      }
    }
    const collection = finder.collection
    if (collection === null || collection === undefined) continue

    const trigger = collection.trigger
    if (trigger) {
      const usesBody = trigger.mechanism === 'review-comment'
      if (usesBody && (trigger.body === null || trigger.reviewer_login !== null)) {
        semanticError(
          `finder ${finder.slug} declares a review-comment trigger but not exactly a body — mechanism review-comment posts \`body\` and names no reviewer`
        )
      }
      if (!usesBody && (trigger.reviewer_login === null || trigger.body !== null)) {
        semanticError(
          `finder ${finder.slug} declares a requested-reviewer trigger but not exactly a reviewer_login — mechanism requested-reviewer names \`reviewer_login\` and posts no body`
        )
      }
    }

    const signals = collection.terminal_signals
    if (!signals) continue
    const modeFields =
      signals.head_binding === 'commit-link' && signals.verdict_mode === 'inline-comment-count'
        ? COMMIT_LINK_MODE_FIELDS
        : VERDICT_MODE_FIELDS[signals.verdict_mode]
    if (modeFields) {
      for (const field of modeFields.required) {
        if (signals[field] === null) {
          semanticError(
            `finder ${finder.slug} verdict_mode ${signals.verdict_mode} requires terminal_signals.${field}, which is null`
          )
        }
      }
      for (const field of modeFields.forbidden) {
        if (signals[field] !== null) {
          semanticError(
            `finder ${finder.slug} verdict_mode ${signals.verdict_mode} does not consume terminal_signals.${field}, which must be null`
          )
        }
      }
    }
    // Regex-valued fields are stored as strings and compiled at runtime. A
    // malformed pattern passes the structural schema but throws SyntaxError
    // when the normalizer constructs the RegExp. Compile each now so a broken
    // pattern fails validation instead of crashing at runtime (#833).
    const REGEX_SIGNAL_FIELDS = ['actionable_pattern', 'severity_marker', 'metadata_line', 'heading']
    for (const field of REGEX_SIGNAL_FIELDS) {
      const pattern = signals[field]
      if (typeof pattern !== 'string') continue
      try {
        new RegExp(pattern.replace(/\[\[:space:\]\]/g, '\\s'), 'i')
      } catch (error) {
        semanticError(
          `finder ${finder.slug} terminal_signals.${field} is not a valid regex: ${pattern} — ${error.message}`
        )
      }
    }
    const surfaces = new Set(signals.surfaces ?? [])
    const reactions = [signals.success_reaction, signals.pending_reaction]
    if (!surfaces.has('reaction') && reactions.some((value) => value !== null)) {
      semanticError(
        `finder ${finder.slug} declares a trigger reaction but does not list the reaction surface — an unpolled surface cannot make a result terminal`
      )
    }
    if (surfaces.has('reaction') && reactions.every((value) => value === null)) {
      semanticError(
        `finder ${finder.slug} lists the reaction surface but names no success or pending reaction — there is nothing on it to read`
      )
    }
    // A top-level conversation comment carries no commit_id, so the only thing
    // that can bind one to a head is its own body: a reviewed-commit line, or
    // (#1927) a link to exactly the reviewed commit.
    if (surfaces.has('comment') && !['reviewed-commit-line', 'commit-link'].includes(signals.head_binding)) {
      semanticError(
        `finder ${finder.slug} lists the comment surface under head_binding ${signals.head_binding} — a top-level comment carries no commit_id and can only be bound by its own body (reviewed-commit-line or commit-link)`
      )
    }
    if (signals.head_binding === 'commit-link') {
      if (!surfaces.has('comment')) {
        semanticError(
          `finder ${finder.slug} binds heads through commit-link but does not list the comment surface — the commit link is read from a top-level summary comment`
        )
      }
      if (!surfaces.has('inline')) {
        semanticError(
          `finder ${finder.slug} binds heads through commit-link but does not list the inline surface — inline-comment-count reads its findings there, so a summary would clear findings nobody fetched`
        )
      }
      if (signals.verdict_mode !== 'inline-comment-count') {
        semanticError(
          `finder ${finder.slug} binds heads through commit-link under verdict_mode ${signals.verdict_mode} — the checker honours commit-link only under inline-comment-count`
        )
      }
    }
    if (signals.head_binding === 'review-commit-id' && !surfaces.has('review')) {
      semanticError(
        `finder ${finder.slug} binds heads through review-commit-id but does not list the review surface — nothing it polls carries a commit_id`
      )
    }
  }

  // ── trusted_orchestrator_actor_ids (#741; specs/dev-flow-v2.md 'Evidence')
  // The structural schema already binds the shape (array, minItems 1,
  // uniqueItems, integer items). Two things it cannot say: the >= 1 bound
  // (no `minimum` — the breakdown skill's restrictive schema-subset engine
  // for fetched remote registries does not support it, and a 0/negative id
  // is not a GitHub actor), and DISTINCTNESS from finder identities — the
  // allowlist authenticates run records and evidence comments, a finder's
  // trusted_actor_id authenticates that bot's findings, and one id must
  // never serve both: a review bot listed here could vouch for a forged run
  // record. Absence is schema-legal (a consumer registry predating the field
  // still validates) and is instead fail-closed by every consumer at the
  // registry revision in effect for a write — see the schema's own
  // description and ai/schemas/README.md 'Trust'.
  if (Object.hasOwn(registry, 'trusted_orchestrator_actor_ids')) {
    const finderIds = new Map(
      registry.finders
        .filter((finder) => typeof finder.trusted_actor_id === 'string')
        .map((finder) => [finder.trusted_actor_id, finder.slug])
    )
    for (const id of registry.trusted_orchestrator_actor_ids) {
      if (!Number.isInteger(id) || id < 1) {
        semanticError(`trusted_orchestrator_actor_ids entry ${JSON.stringify(id)} must be a positive integer GitHub actor id`)
        continue
      }
      const finderSlug = finderIds.get(String(id))
      if (finderSlug) {
        semanticError(
          `trusted_orchestrator_actor_ids entry ${id} is finder ${finderSlug}'s own trusted_actor_id — a finder identity vouches for findings, never for a run record, and the two allowlists must stay distinct`
        )
      }
    }
  }

  // ── model tiers (specs/dev-flow-v2.md 'Model strata live in registry
  // inventory', #635) — group every model by (family, tier); a rung with more
  // than one model needs exactly one default, a singleton rung needs none. ──
  for (const family of registry.families) {
    const rungs = new Map()
    for (const model of family.models) {
      // `local` is the deprecated spelling of the `micro` rung: one rung.
      const key = canonicalTier(model.tier)
      const rung = rungs.get(key) ?? []
      rung.push(model)
      rungs.set(key, rung)
    }
    for (const [tier, models] of rungs) {
      const defaults = models.filter((model) => model.default === true)
      if (models.length > 1 && defaults.length === 0) {
        semanticError(
          `family ${family.slug} has ${models.length} models at tier ${tier} (${models.map((m) => m.slug).join(', ')}) and none is marked default`
        )
      } else if (defaults.length > 1) {
        semanticError(
          `family ${family.slug} has ${defaults.length} default models at tier ${tier} (${defaults.map((m) => m.slug).join(', ')}) — at most one may be default`
        )
      }
    }
  }

  // ── reasoning efforts (harmon-init#1516) — one registry-wide ladder in canonical
  // order; each harness and version draws its accepted efforts from it, in ladder order.
  const EFFORT_ORDER = ['minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra']
  const ladderRank = (ladder) => ladder.map((effort) => EFFORT_ORDER.indexOf(effort))
  const ascending = (ranks) => ranks.every((rank, index) => index === 0 || rank > ranks[index - 1])
  if (!ascending(ladderRank(registry.effort_ladder))) {
    semanticError(
      `effort_ladder ${JSON.stringify(registry.effort_ladder)} is out of order — it must follow ${EFFORT_ORDER.join(' < ')}`
    )
  }
  function checkEfforts(where, efforts) {
    const outside = efforts.filter((effort) => !registry.effort_ladder.includes(effort))
    if (outside.length > 0) {
      semanticError(
        `${where} declares effort(s) ${outside.join(', ')} that are not on effort_ladder`
      )
    } else if (!ascending(ladderRank(efforts))) {
      semanticError(`${where} efforts ${JSON.stringify(efforts)} are out of ladder order`)
    }
  }
  for (const harness of registry.harnesses) {
    checkEfforts(`harness ${harness.slug}`, harness.efforts)
  }

  // ── model lines and versions (harmon-init#1516) — a model entry is a LINE whose slug
  // never embeds a version; its releases live in `versions`, newest first.
  // The policy readers reason about `models[].tier` per line, so the line
  // needs at least one current version. All current versions take the line
  // tier. Only retired versions may carry a historical override.
  const VERSION_SLUG = /^[a-z0-9]+(?:[.-][a-z0-9]+)*$/
  // A segment that is a bare number, or a single letter plus a number
  // (`5`, `v4`, `k3`), is a version, not a product word.
  const VERSION_SEGMENT = /^[a-z]?[0-9]+$/
  // Version order (newest first): split each slug into components on `.`
  // and `-` and compare them left to right. Two numeric components compare
  // as numbers (`3.10` is newer than `3.9`); any other pair compares as
  // strings by code point. A slug that runs out of components first is the
  // older one (`3` before `3.1`). Returns > 0 when `a` is newer than `b`.
  const compareVersions = (a, b) => {
    const left = a.split(/[.-]/)
    const right = b.split(/[.-]/)
    for (let index = 0; index < Math.max(left.length, right.length); index++) {
      if (index >= left.length) return -1
      if (index >= right.length) return 1
      const [x, y] = [left[index], right[index]]
      if (/^[0-9]+$/.test(x) && /^[0-9]+$/.test(y)) {
        if (Number(x) !== Number(y)) return Number(x) - Number(y)
      } else if (x !== y) {
        return x < y ? -1 : 1
      }
    }
    return 0
  }
  for (const family of registry.families) {
    for (const model of family.models) {
      const where = `family ${family.slug} model line ${model.slug}`
      const embedded = model.slug.split('-').find((segment) => VERSION_SEGMENT.test(segment))
      if (embedded) {
        semanticError(
          `${where} embeds a version in its slug (segment ${embedded}) — name the line, and record the version in versions[]`
        )
      }
      for (const version of model.versions) {
        if (!VERSION_SLUG.test(version.slug)) {
          semanticError(
            `${where} version slug ${JSON.stringify(version.slug)} must be lowercase alphanumeric segments separated by . or -`
          )
        }
      }
      const seen = new Set()
      for (const version of model.versions) {
        if (seen.has(version.slug))
          semanticError(`${where} has duplicate version slug: ${version.slug}`)
        seen.add(version.slug)
      }
      if (model.versions.every((version) => VERSION_SLUG.test(version.slug))) {
        for (let index = 1; index < model.versions.length; index++) {
          const [newer, older] = [model.versions[index - 1].slug, model.versions[index].slug]
          if (compareVersions(newer, older) <= 0) {
            semanticError(
              `${where} lists version ${older} after ${newer} — versions must be newest first`
            )
          }
        }
      }
      const current = model.versions.filter((version) => version.status === 'current')
      // A line may keep several versions current: work is done with more than
      // one release of a line at a time, and each must stay recordable and
      // usable (#2222). At least one is required, and the newest listed
      // version is current, so a line never leads with a historical release.
      if (current.length === 0) {
        semanticError(`${where} has 0 current versions — at least one is required`)
      } else if (model.versions[0] !== current[0]) {
        semanticError(
          `${where} lists current version ${current[0].slug} after ${model.versions[0].slug} — versions are newest first and a current one leads`
        )
      }
      for (const version of model.versions) {
        const release = `${where} version ${version.slug}`
        if ((version.retired === true) !== (version.status === 'retired')) {
          semanticError(`${release} requires "retired": true exactly when status is retired`)
        }
        if (version.efforts) checkEfforts(release, version.efforts)
        if (version.default_effort) {
          if (!registry.effort_ladder.includes(version.default_effort)) {
            semanticError(`${release} default_effort is not on effort_ladder`)
          } else if (version.efforts && !version.efforts.includes(version.default_effort)) {
            semanticError(`${release} default_effort must be in efforts`)
          }
        }
        if (version.status !== 'retired' && Object.hasOwn(version, 'tier')) {
          semanticError(
            `${where} ${version.status} version ${version.slug} overrides the line tier — only a retired version may carry its own tier; every current version takes the line tier`
          )
        }
      }
    }
  }
}

if (errors.length > 0) {
  for (const error of errors) console.error(`FAIL: ${error}`)
  // Legacy rows fail structural validation, so guard each array on this path.
  const rows = (value) => (Array.isArray(value) ? value : [])
  const hasLegacyVersion = rows(registry?.families).some((family) =>
    rows(family?.models).some((model) =>
      rows(model?.versions).some(
        (version) => typeof version?.retired === 'boolean' && !Object.hasOwn(version, 'status')
      )
    )
  )
  if (hasLegacyVersion) {
    console.error(
      'For legacy versions, replace "retired": false with "status": "current". For "retired": true, add "status": "retired" and keep "retired": true for pinned skills.'
    )
  }
  process.exit(1)
}

console.log(
  `agent registry OK: ${registry.families.length} families, ${registry.harnesses.length} harnesses, ${registry.foreman_adapters.length} Foreman adapters`
)
