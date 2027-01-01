#!/usr/bin/env node
// render-dev-flow.mjs — deterministic projections from validated Dev flow v2
// records (ai/schemas/adjudication.schema.json, run.schema.json, result
// envelopes), plus a `publish` subcommand that merges marked generated
// sections into a draft PR body. specs/dev-flow-v2.md 'Rendering is a
// projection, never another source of truth': every projection here is a
// pure function of its record inputs, never a place that infers a
// disposition or re-authors a decision the adjudication record already made.
//
// Usage:
//   render-dev-flow.mjs <projection> --record <dir> [options]
//   render-dev-flow.mjs publish --record <dir> --repo <owner/repo> --pr <n>
//                                --head <sha> --sections <a,b,...> [options]
//   render-dev-flow.mjs check-pr-body [--file <path>]
//
// Projections:
//   deferred-findings     Markdown task list of every `defer`-dispositioned
//                         finding — `` `<finding_id>` <location> — <summary> ``,
//                         unchecked until a run.json settlement terminalizes
//                         it (fix/decline/file grammar below).
//   adjudication-record   Markdown: one collapsed <details> table per
//                         supplied adjudication document (round), columns
//                         finding/reviewer-priority/adjudicated-priority/
//                         classification/evidence/action/provenance.
//   round-table           Markdown: the same table for exactly ONE round
//                         (--stage/--round, or the sole round supplied),
//                         plus an Exit line from --verdict when given.
//   policy-disclosure     Markdown: the rigor announcement line, plus any
//                         off-default/off-profile disclosures and each
//                         maintainer-authorized round actually used.
//   blocker-comment       Markdown: head/stage/outcome/unresolved/next
//                         action, from run.json + --verdict. Requires --head
//                         (the caller's actual current HEAD — never inferred
//                         from adjudication order, which can lag behind an
//                         unreviewed fix push).
//   thread-reply-plan     JSON: {finding_id, root_comment_id, reply_text,
//                         head, adjudicated_priority, classification,
//                         evidence, action} per integration-stage finding
//                         whose source_id is a still-unanswered inline
//                         thread root (result.integrator.schema.json
//                         unanswered_thread_roots) — the only stage whose
//                         findings carry a GitHub-native source_id at all
//                         (see ai/schemas/README.md).
//   readiness-input       JSON: settled/unsettled deferred findings by id,
//                         for the readiness gate to consume instead of
//                         parsing Markdown. Requires --head, same reasoning
//                         as blocker-comment. A finding a directive carried
//                         counts as deferred (carried_by names it).
//   directives            Markdown: every run.json directives[] entry (the
//                         persisted human workflow instruction,
//                         harmon-devkit#1008) plus each confidence stage's
//                         epochs and cumulative invocations — the PR-body
//                         handoff section.
//   stage-ledger          Markdown: the AGENTS.md stage-ledger table's Stage,
//                         Round (authorized overages), Directive and Next rows.
//                         Its Directive rows are the SAME directiveLine()
//                         strings the directives section renders, so the
//                         ledger and the handoff never keep independent
//                         summaries of one instruction.
//
// Carried findings: deferred-findings, readiness-input and blocker-comment
// treat a finding in any directive's carried_findings[] as deferred work —
// unchecked until a run.json settlement terminalizes it, with the directive
// named as its carry reason — whatever remedy its round chose.
//
// A record directory (--record <dir>) holds:
//   run.json              One run.schema.json document. Required except when
//                         rendering adjudication-record/round-table without
//                         any settlement/blocker context.
//   rulings/              Retained settlement evidence in the original
//                         dev-flow-v2/runs/<run_id> layout. Consulted only
//                         when disclosing integration authorizations.
//   adjudications/*.json  One or more adjudication.schema.json documents
//                         (one per round). Every *.json file in the
//                         directory is read; order is irrelevant, output
//                         order is always recomputed from content.
//   passes/*.json         Result envelopes (role challenger/reviewer/integrator) that
//                         the adjudications reference, enriching a finding
//                         with path/line/class/provenance/fingerprint/finder
//                         (challenge/review) or body/source_id (integration).
//                         Optional for most projections: a finding_id with no
//                         matching pass still renders, using only what the
//                         adjudication entry itself carries. deferred-findings
//                         and thread-reply-plan are the exceptions — both
//                         REQUIRE the matching pass for every finding they
//                         touch (a missing one is an indeterminate error, not
//                         a reduced-fidelity render), since both feed a
//                         downstream action (a PR-body task list, a GitHub
//                         reply) where "identity doubling as location" or "we
//                         couldn't tell if this thread is answered" would be
//                         silently wrong rather than merely thin.
//   verdict.json          Optional. The exit-computation verdict (#636):
//                         {outcome, reason, rounds_counted, next_round,
//                         corrections[], verified_findings[]}, consumed as-is.
//   policy.json           Optional. Resolved-policy disclosure input (this
//                         script's own contract, since no upstream schema
//                         defines one yet):
//                         {rigor:{level,source}, rounds:{challenge,review,
//                         integration,remediation,min_rounds,
//                         integration_exempt?}, disclosures:[{code:
//                         'off-profile-tier',role,tier,profile_tier,source} |
//                         {code:'role-tier-floor',role,tier,
//                         implementer_tier,implementer_source}]}. These reader
//                         shapes are canonical; legacy {kind,detail} display
//                         entries remain accepted for older records.
//                         integration_exempt is optional (harmon-init#1341):
//                         absent means the resolver has no exempt ceiling, so
//                         there is no exempt budget to disclose.
//
// Every record is checked, beyond schema validity, for local (single-
// directory) cross-document consistency before anything renders: a pass
// naming a different head/run_id than the adjudication that references it,
// a settlement naming a finding absent from every supplied adjudication
// document, a settlement for a finding never dispositioned `defer`, or a
// settlement whose reference shape (type AND value) disagrees with its own
// disposition are all rejected, as is a copied reviewer_priority that has
// drifted from its source pass, an adjudication document from a foreign
// run, a duplicate finding id across adjudication files, a pass whose role
// does not match the stage that cross-references it, and a `defer`
// disposition on an integration-stage finding (renderer/spec.md
// "Publication SHALL validate local sidecar entries against adjudications"
// — applied to every projection, not only publish, since an inconsistent
// record is suspect for all of them).
//
// publish additionally requires --repo, --pr, --head, and --sections (a
// comma list drawn from policy-disclosure, deferred-findings,
// adjudication-record — the three sections that live in the PR body; the
// caller states explicitly which ones this call updates, so a section is
// never silently republished or silently skipped), and rejects a --pr that
// disagrees with run.json's own `pr` (a `pr-mismatch` blocker) and a second
// concurrent invocation against the same --record directory (a
// `concurrent-publish` blocker; see "Publish algorithm" below).
//
// Exit 0 on success (rendered output on stdout, or --out). Exit 1 on a
// rendering error (malformed record, e.g. a settlement referencing an
// unknown finding) or a publish blocker (a JSON blocker object is printed
// instead of a result). Exit 2 on a usage error.
import fs from 'node:fs'
import path from 'node:path'
import process from 'node:process'
import crypto from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { adjudicationSources, hasExplicitGrouping, mismatchedGroup, representativeSource } from './dev-flow-exit.mjs'
import { createSchemaValidator } from './lib/json-schema-subset.mjs'
import { authorizedCeiling, isAuthorizedOverCap, integrationCycleAccounting, validateCapAuthorizations, contiguousRounds } from './lib/cap-authorizations.mjs'
import { integrationSettlementHistory } from './lib/checker-cycle-history.mjs'
import { integratorReceiptObservationErrors } from './lib/integrator-receipt-auth.mjs'
import { carriedFindings, carriedPriorityLabel, directiveLabel, exhaustedRounds, replayDirectives } from './lib/directives.mjs'
import { glyphsById } from './lib/glyph-legend.mjs'
import { carriedIndex, configuredSlots, isDeferredWork, isUnsettled, receiptedRounds } from './lib/open-findings.mjs'

// The package's OWN schema copy, resolved from this file's location — never a
// repository-root `ai/schemas`. A vendored consumer has no `ai/` tree, and the
// depth from an asset to a repository root differs between this source tree
// (`dev-flow-support/assets`) and a flattened consumer one
// (`.claude/skills/dev-flow-support/assets`), so a root-relative default is
// wrong in at least one of them (harmon-devkit#974, ruling 2). `ai/schemas/`
// stays the authoring source of truth; `assets/schemas/` is its byte-identical
// copy, asserted by `task test:schema-parity`.
const DEFAULT_SCHEMAS_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), 'schemas')
const PROJECTIONS = [
  'deferred-findings',
  'adjudication-record',
  'round-table',
  'policy-disclosure',
  'blocker-comment',
  'thread-reply-plan',
  'readiness-input',
  'directives',
  'stage-ledger'
]
// `directives` (harmon-devkit#1008) is appended last so a body that already
// carries the original three sections keeps their order byte for byte.
const PUBLISHABLE_SECTIONS = ['policy-disclosure', 'deferred-findings', 'adjudication-record', 'directives']
const FINDING_ID = /^(challenge|review|integration)-r([1-9][0-9]*)-([a-z0-9-]+)-([1-9][0-9]*)$/
const STAGE_ORDER = { challenge: 0, review: 1, integration: 2 }
// Which pass role(s) may legitimately back a finding at each stage. Challenge
// accepts both: result.challenger.schema.json (#635) is the current role for
// a challenge-stage pass, but result.reviewer.schema.json's own `stage` enum
// still admits "challenge" too (unchanged by #635) for a pre-#635 record
// still using that role — both remain schema-valid simultaneously. Review and
// integration accept exactly one role each; a challenger pass never carries a
// review-stage finding (its own schema fixes `stage` to a `const`).
const STAGE_ROLES = { challenge: ['challenger', 'reviewer'], review: ['reviewer'], integration: ['integrator'] }
const SETTLEMENT_GRAMMAR = { fix: 'fixed in', decline: 'declined:', file: 'filed as' }
// No `split` entry, deliberately (#813): a split receipt must not be published
// until the renderer applies the semantic reference check
// validate-result-schemas.mjs owns, so renderThreadReplyPlan fails closed on
// one rather than publishing a receipt whose filed issue was never validated.
const REPLY_VERB = { fix: 'Fixed', restructure: 'Restructured', delete: 'Removed', decline: 'Declined', file: 'Filed' }

function usage() {
  console.error(
    'usage: render-dev-flow.mjs <' +
      PROJECTIONS.join('|') +
      '> --record <dir> [--out <file>] [--stage <s>] [--round <n>] ' +
      '[--verdict <file>] [--policy <file>] [--schemas-dir <dir>]\n' +
      '   or: render-dev-flow.mjs publish --record <dir> --repo <owner/repo> --pr <n> ' +
      '--head <sha> --sections <a,b,...> [--reservation-id <hex>] [--max-retries <n>] [--schemas-dir <dir>]\n' +
      '   or: render-dev-flow.mjs check-pr-body [--file <path>]'
  )
}

function fail(message) {
  console.error(`render-dev-flow: ${message}`)
  process.exit(1)
}

function usageError(message) {
  console.error(`render-dev-flow: ${message}`)
  usage()
  process.exit(2)
}

// ── argv ────────────────────────────────────────────────────────────────

function parseArgs(argv) {
  if (argv.length === 0) usageError('missing projection or subcommand')
  const command = argv[0]
  if (command !== 'publish' && command !== 'check-pr-body' && !PROJECTIONS.includes(command)) {
    usageError(`unknown projection or subcommand: ${command}`)
  }
  const options = { command, sections: null }
  let i = 1
  while (i < argv.length) {
    const arg = argv[i]
    const need = (flag) => {
      if (i + 1 >= argv.length) usageError(`${flag} requires a value`)
      i += 1
      return argv[i]
    }
    switch (arg) {
      case '--record':
        options.record = need(arg)
        break
      case '--file':
        options.file = need(arg)
        break
      case '--out':
        options.out = need(arg)
        break
      case '--stage':
        options.stage = need(arg)
        break
      case '--round': {
        const raw = need(arg)
        options.round = Number.parseInt(raw, 10)
        if (!Number.isInteger(options.round) || String(options.round) !== raw) {
          usageError(`--round must be an integer, got ${raw}`)
        }
        break
      }
      case '--verdict':
        options.verdictFile = need(arg)
        break
      case '--policy':
        options.policyFile = need(arg)
        break
      case '--repo':
        options.repo = need(arg)
        break
      case '--pr': {
        const raw = need(arg)
        options.pr = Number.parseInt(raw, 10)
        if (!Number.isInteger(options.pr) || String(options.pr) !== raw || options.pr < 1) {
          usageError(`--pr must be a positive integer, got ${raw}`)
        }
        break
      }
      case '--head': {
        const raw = need(arg)
        // readiness-input/blocker-comment have no subsequent gh comparison
        // to reject a bad value the way publish's own head-mismatch check
        // does — a typo or abbreviated hash would otherwise sail through
        // and be emitted as machine-readable "current head" evidence.
        if (!REFERENCE_VALUE_PATTERN.sha.test(raw)) {
          usageError(`--head must be a full lowercase 40-hex sha, got ${raw}`)
        }
        options.head = raw
        break
      }
      case '--sections':
        options.sections = need(arg)
          .split(',')
          .map((s) => s.trim())
          .filter(Boolean)
        break
      case '--reservation-id':
        options.reservationId = need(arg)
        if (command !== 'publish' || !/^[0-9a-f]{32}$/.test(options.reservationId)) {
          usageError('--reservation-id is a 32-hex identifier for publish')
        }
        break
      case '--max-retries': {
        const raw = need(arg)
        options.maxRetries = Number.parseInt(raw, 10)
        if (!Number.isInteger(options.maxRetries) || String(options.maxRetries) !== raw) {
          usageError(`--max-retries must be an integer, got ${raw}`)
        }
        break
      }
      case '--schemas-dir':
        options.schemasDir = need(arg)
        break
      default:
        usageError(`unrecognized argument: ${arg}`)
    }
    i += 1
  }
  if (command !== 'check-pr-body') {
    if (!options.record) usageError('--record <dir> is required')
    if (!fs.existsSync(options.record) || !fs.statSync(options.record).isDirectory()) {
      usageError(`--record ${options.record} is not a directory`)
    }
  }
  if (command === 'publish') {
    if (!options.repo) usageError('publish requires --repo <owner/repo>')
    if (!options.pr) usageError('publish requires --pr <n>')
    if (!options.head) usageError('publish requires --head <sha>')
    if (!options.sections || options.sections.length === 0) {
      usageError('publish requires --sections <a,b,...>')
    }
    for (const section of options.sections) {
      if (!PUBLISHABLE_SECTIONS.includes(section)) {
        usageError(`unknown publishable section: ${section} (expected one of ${PUBLISHABLE_SECTIONS.join(', ')})`)
      }
    }
    options.maxRetries = Number.isInteger(options.maxRetries) ? options.maxRetries : 3
    if (options.maxRetries < 0) usageError(`--max-retries must be a non-negative integer, got ${options.maxRetries}`)
  }
  return options
}

// ── I/O + schema validation ────────────────────────────────────────────

function loadJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (error) {
    fail(`cannot read valid JSON from ${file}: ${error.message}`)
  }
  return undefined
}

function listJsonFiles(dir) {
  if (!fs.existsSync(dir)) return []
  return fs
    .readdirSync(dir)
    .filter((name) => name.endsWith('.json'))
    .sort()
    .map((name) => path.join(dir, name))
}

function validateAgainst(schemasDir, schemaBasename, instance, location) {
  const schema = loadJson(path.join(schemasDir, schemaBasename))
  const engine = createSchemaValidator(schema)
  const errors = engine.validate(instance, schema, location)
  if (errors.length > 0) {
    fail(`${location} fails ${schemaBasename}:\n  ${errors.join('\n  ')}`)
  }
}

// loadRecord DIR SCHEMAS_DIR — read and schema-validate every document in a
// record directory. Structural (schema) validation only — this schema
// family's full receipt suite (run chronology, run-wide id collisions,
// cross-run context) stays validate-result-schemas.mjs's job upstream of
// this renderer, since it needs context (prior runs, --known-ids) no single
// --record directory carries. What IS local to one record directory —
// whether its own settlements and passes agree with its own adjudications —
// is this renderer's obligation too (renderer/spec.md "Publication SHALL
// validate local sidecar entries against adjudications"): see
// validateCrossDocumentConsistency, run once in main() over the loaded
// record. A malformed document fails loudly naming the file, rather than
// silently rendering from a partial parse.
function loadRecord(dir, schemasDir) {
  const record = { dir, run: null, adjudications: [], passes: [], verdict: null, policy: null }

  const runFile = path.join(dir, 'run.json')
  if (fs.existsSync(runFile)) {
    record.run = loadJson(runFile)
    validateAgainst(schemasDir, 'run.schema.json', record.run, runFile)
  }

  const seenStageRound = new Map()
  for (const file of listJsonFiles(path.join(dir, 'adjudications'))) {
    const doc = loadJson(file)
    validateAgainst(schemasDir, 'adjudication.schema.json', doc, file)
    // The record-directory contract is one adjudication document per round
    // (this README's own "adjudications/*.json ... one per round"; a round
    // is one document because a round's evidence is posted as one comment,
    // docs/decisions/0002). Two files both claiming the same (stage, round)
    // with non-overlapping finding ids would not trip the duplicate-
    // finding-id check below, but adjudication-record would then render
    // BOTH files' rows under EACH file's <details> block (the row filter
    // matches by stage+round, not by source file) — the same table
    // duplicated, not two distinct rounds.
    const stageRoundKey = `${doc.stage}-r${doc.round}`
    if (seenStageRound.has(stageRoundKey)) {
      fail(`${file}: ${doc.stage} round ${doc.round} is already claimed by ${seenStageRound.get(stageRoundKey)} — one adjudication document per round`)
    }
    seenStageRound.set(stageRoundKey, file)
    record.adjudications.push({ file, doc })
  }

  for (const file of listJsonFiles(path.join(dir, 'passes'))) {
    const envelope = loadJson(file)
    validateAgainst(schemasDir, 'result.envelope.schema.json', envelope, file)
    if (envelope.role !== 'reviewer' && envelope.role !== 'integrator' && envelope.role !== 'challenger') {
      fail(`${file}: passes/ may only hold challenger, reviewer, or integrator envelopes, got role ${envelope.role}`)
    }
    validateAgainst(schemasDir, `result.${envelope.role}.schema.json`, envelope.payload, `${file}#/payload`)
    record.passes.push({ file, envelope })
  }

  const verdictFile = path.join(dir, 'verdict.json')
  if (fs.existsSync(verdictFile)) {
    record.verdict = loadJson(verdictFile)
    validateVerdictShape(record.verdict, verdictFile)
  }

  const policyFile = path.join(dir, 'policy.json')
  if (fs.existsSync(policyFile)) {
    record.policy = loadJson(policyFile)
    validatePolicyShape(record.policy, policyFile)
  }

  return record
}

// verdict.json and policy.json are this renderer's OWN contracts (no
// upstream ai/schemas/*.schema.json family owns them, so there is no
// createSchemaValidator schema to hand off to) — but they are still
// "present, so validated" like every other document here: a valid-JSON file
// that violates the documented shape must fail loudly naming the file, not
// silently render an incomplete disclosure or throw an uncaught TypeError
// reading a field that turned out to be the wrong type.
function validateVerdictShape(verdict, file) {
  if (typeof verdict !== 'object' || verdict === null || Array.isArray(verdict)) {
    fail(`${file}: must be a JSON object`)
  }
  if (typeof verdict.outcome !== 'string' || verdict.outcome === '') {
    fail(`${file}: outcome must be a non-empty string`)
  }
  if (verdict.reason !== undefined && typeof verdict.reason !== 'string') {
    fail(`${file}: reason, if present, must be a string`)
  }
  // Bounds, not just type: rounds_counted is a count (never negative) and
  // next_round is 1-based (never zero or negative) — an out-of-range value
  // is exactly the kind of corrupted-evaluator-result this shape check
  // exists to catch before it becomes authoritative-looking output like
  // "Spent: integration -1/4" or "Next action: dispatch round -2".
  if (verdict.rounds_counted !== undefined && !(Number.isInteger(verdict.rounds_counted) && verdict.rounds_counted >= 0)) {
    fail(`${file}: rounds_counted, if present, must be a non-negative integer`)
  }
  if (
    verdict.next_round !== undefined &&
    verdict.next_round !== null &&
    !(Number.isInteger(verdict.next_round) && verdict.next_round >= 1)
  ) {
    fail(`${file}: next_round, if present, must be null or a positive integer`)
  }
  if (verdict.shortfalls !== undefined) {
    if (!Array.isArray(verdict.shortfalls)) fail(`${file}: shortfalls must be an array`)
    const rounds = new Set()
    for (const item of verdict.shortfalls) {
      if (item?.code !== 'finder-shortfall' || !['challenge', 'review'].includes(item.stage) || item.stage !== verdict.stage ||
          !Number.isSafeInteger(item.round) || item.round < 1 || rounds.has(item.round) ||
          !Number.isSafeInteger(item.requested) || !Array.isArray(item.completed) ||
          item.completed.length === 0 || item.completed.length >= item.requested ||
          new Set(item.completed).size !== item.completed.length ||
          item.completed.some((id) => typeof id !== 'string' || !/^[a-z0-9-]+$/.test(id))) {
        fail(`${file}: invalid finder shortfall`)
      }
      rounds.add(item.round)
    }
  }
  if (verdict.incomplete_round !== undefined && !(Number.isInteger(verdict.incomplete_round) && verdict.incomplete_round >= 1)) {
    fail(`${file}: incomplete_round, if present, must be a positive integer`)
  }
  if (verdict.retained_rounds !== undefined) {
    if (verdict.stage !== 'challenge' && verdict.stage !== 'review') {
      fail(`${file}: stage must be challenge or review when retained_rounds is present`)
    }
    if (verdict.verified_findings === undefined) {
      fail(`${file}: retained_rounds requires verified_findings`)
    }
    if (
      !Array.isArray(verdict.retained_rounds) ||
      !verdict.retained_rounds.every((round) => Number.isInteger(round) && round >= 1)
    ) {
      fail(`${file}: retained_rounds, if present, must be an array of positive integers`)
    }
    for (let index = 1; index < verdict.retained_rounds.length; index += 1) {
      if (verdict.retained_rounds[index - 1] >= verdict.retained_rounds[index]) {
        fail(`${file}: retained_rounds must be strictly increasing and unique`)
      }
    }
  }
  if (verdict.partial_findings !== undefined) {
    if (
      (verdict.reason !== 'finder_unavailable' && verdict.reason !== 'breadth_exhausted') ||
      (verdict.stage !== 'challenge' && verdict.stage !== 'review') ||
      !(Number.isInteger(verdict.incomplete_round) && verdict.incomplete_round >= 1)
    ) {
      fail(`${file}: partial_findings requires a confidence-stage finder-exhaustion blocker and incomplete_round`)
    }
    if (!Array.isArray(verdict.partial_findings)) {
      fail(`${file}: partial_findings, if present, must be an array`)
    }
    const seen = new Set()
    for (const findingId of verdict.partial_findings) {
      const match = typeof findingId === 'string' ? FINDING_ID.exec(findingId) : null
      if (!match || match[1] !== verdict.stage || Number.parseInt(match[2], 10) !== verdict.incomplete_round) {
        fail(`${file}: partial finding ${findingId} does not bind to the incomplete stage and round`)
      }
      if (seen.has(findingId)) fail(`${file}: partial_findings contains duplicate id ${findingId}`)
      seen.add(findingId)
    }
  }
  if (verdict.corrections !== undefined) {
    const validCorrection = (correction) =>
      typeof correction === 'string' ||
      (typeof correction === 'object' &&
        correction !== null &&
        typeof correction.finding_id === 'string' &&
        (correction.field === 'provenance' || correction.field === 'fingerprint') &&
        typeof correction.asserted === 'string' &&
        typeof correction.corrected === 'string' &&
        typeof correction.evidence === 'string')
    if (!Array.isArray(verdict.corrections) || !verdict.corrections.every(validCorrection)) {
      fail(`${file}: corrections, if present, must contain strings or exit-computation correction objects`)
    }
  }
  if (verdict.verified_findings !== undefined) {
    const validStatuses = new Set(['verified', 'corrected', 'unverified'])
    const seen = new Set()
    if (verdict.stage !== 'challenge' && verdict.stage !== 'review') {
      fail(`${file}: stage must be challenge or review when verified_findings is present`)
    }
    if (!Array.isArray(verdict.verified_findings)) {
      fail(`${file}: verified_findings, if present, must be an array`)
    }
    for (const finding of verdict.verified_findings) {
      if (
        typeof finding !== 'object' ||
        finding === null ||
        typeof finding.id !== 'string' ||
        !validStatuses.has(finding.provenance_status) ||
        typeof finding.verified_provenance !== 'string' ||
        !validStatuses.has(finding.fingerprint_status) ||
        typeof finding.verified_fingerprint !== 'string'
      ) {
        fail(`${file}: each verified_findings entry must carry id, verified provenance, and verified fingerprint facts`)
      }
      if (seen.has(finding.id)) fail(`${file}: verified_findings contains duplicate id ${finding.id}`)
      seen.add(finding.id)
    }
  }
}

function validatePolicyShape(policy, file) {
  if (typeof policy !== 'object' || policy === null || Array.isArray(policy)) {
    fail(`${file}: must be a JSON object`)
  }
  if (typeof policy.rigor !== 'object' || policy.rigor === null || Array.isArray(policy.rigor)) {
    fail(`${file}: rigor must be an object`)
  }
  if (typeof policy.rigor.level !== 'string' || policy.rigor.level === '') {
    fail(`${file}: rigor.level must be a non-empty string`)
  }
  if (typeof policy.rigor.source !== 'string' || policy.rigor.source === '') {
    fail(`${file}: rigor.source must be a non-empty string`)
  }
  // rounds and each of its five caps are REQUIRED, not merely validated when
  // present: AGENTS.md's disclosure mandate is unconditional ("Announce the
  // resolved caps on entering the loop"), so any policy.json this renderer
  // sees should already carry the complete set. Treating a cap as optional
  // would let policyLine() silently publish a partial rigor announcement
  // (rounds omitted entirely, or missing just one cap) instead of failing
  // loudly on the incomplete upstream write.
  if (typeof policy.rounds !== 'object' || policy.rounds === null || Array.isArray(policy.rounds)) {
    fail(`${file}: rounds must be an object`)
  }
  for (const key of ['challenge', 'review', 'integration', 'remediation', 'min_rounds']) {
    const value = policy.rounds[key]
    // min_rounds is a FLOOR on the confidence stages (challenge and review): the
    // empty-round shortcut may not end a stage that has not run that many rounds.
    // While either stage is enabled the floor must be positive, so 0 is invalid
    // there. When BOTH are disabled (cap 0) no such stage ever opens and the
    // floor has nothing to bound, so 0 is valid — it is exactly what
    // harmon-init's template writes when Codex review is off, and what the
    // policy reader and .devflow.schema.json accept (harmon-devkit#2139).
    // Integration is deliberately not part of this test: it is bounded by its
    // own cap and never by min_rounds. The loop's order guarantees challenge
    // and review are already validated integers by the time min_rounds is read.
    const confidenceStagesOff = policy.rounds.challenge === 0 && policy.rounds.review === 0
    const minimum = key === 'min_rounds' && !confidenceStagesOff ? 1 : 0
    if (!(Number.isInteger(value) && value >= minimum)) {
      fail(
        `${file}: rounds.${key} must be ${minimum === 1 ? 'a positive integer' : 'a non-negative integer'}` +
          (minimum === 1 ? ' (0 is valid only when rounds.challenge and rounds.review are both 0)' : '')
      )
    }
  }
  // harmon-init#1341: the exempt ceiling bounds base-merge-only cloud-review
  // cycles, which do not spend `integration`. It is OPTIONAL rather than a
  // sixth required cap, because a repo pinned to a harmon-init that predates
  // it resolves no such value — and absent there genuinely means "no exempt
  // budget exists", so nothing is under-disclosed by omitting it. Present, it
  // is validated and rendered, because a run that CAN spend it must say so:
  // 4 charged + 4 exempt cycles disclosed as "integration 4" hides both the
  // effective ceiling and the real cost from the human reviewer.
  if (policy.rounds.integration_exempt !== undefined) {
    const exempt = policy.rounds.integration_exempt
    if (!(Number.isInteger(exempt) && exempt >= 0)) {
      fail(`${file}: rounds.integration_exempt, if present, must be a non-negative integer`)
    }
    // The resolver produces exactly two shapes: equal to `integration` on the
    // operating path, and 0 on any historical decode. Anything else describes
    // a policy that cannot exist, and the retro would parse it as the run's
    // effective budget — so a fabricated ceiling fails here rather than being
    // published. This subsumes the zero-cap case: with `integration: 0` the
    // only permitted values are 0 and 0.
    if (exempt !== 0 && exempt !== policy.rounds.integration) {
      fail(
        `${file}: rounds.integration_exempt must be 0 or equal to rounds.integration ` +
          `(${policy.rounds.integration}), got ${exempt}`
      )
    }
  }
  if (policy.rounds.full_gate_runs !== undefined && policy.rounds.full_gate_runs !== null) {
    const budget = policy.rounds.full_gate_runs
    if (!(Number.isInteger(budget) && budget >= 1 && budget <= 100)) {
      fail(`${file}: rounds.full_gate_runs, if present and non-null, must be an integer between 1 and 100`)
    }
  }
  if (policy.gates !== undefined && policy.gates !== null) {
    if (typeof policy.gates !== 'object' || Array.isArray(policy.gates)) {
      fail(`${file}: gates, if present, must be an object`)
    }
    const maxConcurrent = policy.gates.max_concurrent_full_gates
    if (maxConcurrent !== undefined && maxConcurrent !== null) {
      if (!(Number.isInteger(maxConcurrent) && maxConcurrent >= 1 && maxConcurrent <= 100)) {
        fail(`${file}: gates.max_concurrent_full_gates, if present and non-null, must be an integer between 1 and 100`)
      }
    }
  }
  if (policy.disclosures !== undefined) {
    if (!Array.isArray(policy.disclosures)) fail(`${file}: disclosures, if present, must be an array`)
    for (const d of policy.disclosures) validateDisclosureEntry(d, file)
    // A gate disclosure states the value the policy resolved. One that names
    // another value would publish it in the pull request body (harmon-devkit#2541).
    for (const d of policy.disclosures) {
      if (d.code !== 'gate-budget-override') continue
      const resolved = d.setting === 'full_gate_runs' ? policy.rounds.full_gate_runs : policy.gates?.max_concurrent_full_gates
      if (d.value !== String(resolved)) {
        fail(`${file}: disclosures[] gate-budget-override states ${d.setting} = ${d.value}, but the policy resolved ${resolved ?? 'no value'}`)
      }
    }
  }
  // harmon-devkit#942: the reader's per-finder (model, effort, source) triple.
  // Optional — projections from older readers, or resolved without a
  // registry, carry none — and rendered under the rigor line when present.
  if (policy.finder_models !== undefined) {
    const fm = policy.finder_models
    if (typeof fm !== 'object' || fm === null || Array.isArray(fm)) fail(`${file}: finder_models, if present, must be an object`)
    for (const [stage, entries] of Object.entries(fm)) {
      if (!['challenge', 'review'].includes(stage) || !Array.isArray(entries)) {
        fail(`${file}: finder_models may hold only challenge and review arrays`)
      }
      for (const entry of entries) {
        const strings = ['finder', 'slot', 'model_source', 'effort_source']
        const nullable = ['model', 'cli_model', 'tier', 'effort', 'requested_effort']
        const ok = typeof entry === 'object' && entry !== null &&
          strings.every((k) => typeof entry[k] === 'string' && entry[k].trim() !== '') &&
          nullable.every((k) => entry[k] === null || (typeof entry[k] === 'string' && entry[k].trim() !== ''))
        if (!ok) fail(`${file}: finder_models.${stage}[] entries need string ${strings.join('/')} and string-or-null ${nullable.join('/')}`)
      }
    }
  }
}

// One finder_models entry as a PR-body bullet: the model and effort the
// finder runs at, and where each came from.
function renderFinderModel(stage, entry) {
  const model = entry.model === null
    ? `harness default (${neutralizeMarkers(entry.model_source)})`
    : `${neutralizeMarkers(entry.cli_model ?? entry.model)} (${neutralizeMarkers(entry.model)}, ` +
      `${neutralizeMarkers(entry.tier ?? 'unknown tier')}; ${neutralizeMarkers(entry.model_source)})`
  const effort = entry.requested_effort === null
    ? `default (${neutralizeMarkers(entry.effort_source)})`
    : entry.effort === null
      ? `${neutralizeMarkers(entry.requested_effort)} not applied (${neutralizeMarkers(entry.effort_source)})`
      : `${neutralizeMarkers(entry.effort)} (${neutralizeMarkers(entry.effort_source)})`
  return `${neutralizeMarkers(stage)} finder ${neutralizeMarkers(entry.finder)} [${neutralizeMarkers(entry.slot)}]: model ${model}, effort ${effort}`
}

function validateDisclosureEntry(disclosure, file) {
  if (typeof disclosure !== 'object' || disclosure === null || Array.isArray(disclosure)) {
    fail(`${file}: each disclosures[] entry must be a policy-reader disclosure or {kind: string, detail: string}`)
  }
  // Preserve the renderer's original display input for older records. Its
  // additional properties were previously accepted and ignored, so keep that
  // compatibility while making the reader's discriminated formats strict.
  if (typeof disclosure.kind === 'string' && typeof disclosure.detail === 'string') return

  const fieldsByCode = {
    'off-profile-tier': ['code', 'role', 'tier', 'profile_tier', 'source'],
    'role-tier-floor': ['code', 'role', 'tier', 'implementer_tier', 'implementer_source'],
    'gate-budget-override': ['code', 'setting', 'value', 'baseline', 'source'],
    'off-profile-finder-model': ['code', 'role', 'stage', 'finder', 'model', 'tier', 'role_tier', 'source'],
    'finder-effort-ignored': ['code', 'role', 'stage', 'finder', 'effort', 'source', 'reason'],
  }
  if (typeof disclosure.code !== 'string' || !Object.hasOwn(fieldsByCode, disclosure.code)) {
    fail(`${file}: each disclosures[] entry must be {kind: string, detail: string} or use a recognized policy-reader code`)
  }
  const fields = fieldsByCode[disclosure.code]
  const exactFields = Object.keys(disclosure).length === fields.length && fields.every((field) => Object.hasOwn(disclosure, field))
  const stringFields = fields.every((field) => typeof disclosure[field] === 'string' && disclosure[field].trim() !== '')
  if (!exactFields || !stringFields) {
    fail(`${file}: disclosures[] ${disclosure.code} entry must contain exactly string fields {${fields.join(', ')}}`)
  }
  if (
    disclosure.code === 'gate-budget-override' &&
    disclosure.setting !== 'full_gate_runs' &&
    disclosure.setting !== 'max_concurrent_full_gates'
  ) {
    fail(`${file}: disclosures[] gate-budget-override setting must be full_gate_runs or max_concurrent_full_gates`)
  }
}

function renderPolicyDisclosureEntry(disclosure) {
  if (typeof disclosure.kind === 'string') {
    // Neutralized as one string: the joining ": " can complete a closing
    // keyword split across the two fields (kind "Fixes", detail "#12").
    return neutralizeMarkers(`${disclosure.kind}: ${disclosure.detail}`)
  }
  if (disclosure.code === 'gate-budget-override') {
    return `gate ${neutralizeMarkers(disclosure.setting)} overridden to ${neutralizeMarkers(disclosure.value)} ` +
      `(baseline ${neutralizeMarkers(disclosure.baseline)}; source ${neutralizeMarkers(disclosure.source)})`
  }
  if (disclosure.code === 'off-profile-tier') {
    return `${neutralizeMarkers(disclosure.role)} tier ${neutralizeMarkers(disclosure.tier)} is off-profile ` +
      `(profile ${neutralizeMarkers(disclosure.profile_tier)}; source ${neutralizeMarkers(disclosure.source)})`
  }
  if (disclosure.code === 'off-profile-finder-model') {
    return `${neutralizeMarkers(disclosure.stage)} finder ${neutralizeMarkers(disclosure.finder)} model ` +
      `${neutralizeMarkers(disclosure.model)} (${neutralizeMarkers(disclosure.tier)}) is off-profile ` +
      `(${neutralizeMarkers(disclosure.role)} tier ${neutralizeMarkers(disclosure.role_tier)}; source ${neutralizeMarkers(disclosure.source)})`
  }
  if (disclosure.code === 'finder-effort-ignored') {
    return `${neutralizeMarkers(disclosure.stage)} finder ${neutralizeMarkers(disclosure.finder)} effort ` +
      `${neutralizeMarkers(disclosure.effort)} ignored: ${neutralizeMarkers(disclosure.reason)} (source ${neutralizeMarkers(disclosure.source)})`
  }
  return `${neutralizeMarkers(disclosure.role)} tier ${neutralizeMarkers(disclosure.tier)} is below the implementer's ` +
    `${neutralizeMarkers(disclosure.implementer_tier)} (${neutralizeMarkers(disclosure.implementer_source)})`
}

// ── finding index ──────────────────────────────────────────────────────

// Join and validate every source against its own pass. The representative
// is the only row to render, carry or settle.
function* sourceEntries(doc, file) {
  for (const decision of doc.adjudications) {
    const sources = adjudicationSources(decision)
    if (decision.sources) {
      const best = representativeSource(sources)
      if (best.finding_id !== decision.finding_id || best.reviewer_priority !== decision.reviewer_priority ||
          new Set(sources.map((source) => source.finder)).size !== sources.length) {
        fail(`${file}: invalid source attribution for ${decision.finding_id}`)
      }
    }
    for (const source of sources) {
      const secondary = source.finding_id !== decision.finding_id
      yield { entry: secondary ? { ...decision, ...source } : decision, source, secondary }
    }
  }
}

// A finding's identity is the SAME across the adjudication entry and its
// originating pass (specs/dev-flow-v2.md: "a finding id is unique within the
// run by construction"). This joins the two so a projection can render
// path/line/class/provenance when a pass is supplied, while still rendering
// (with reduced fidelity) when it is not — a projection that only needs the
// adjudication side must not require passes/ to exist.
function buildFindingIndex(record, options = {}) {
  const passFindingsById = new Map()
  const verificationById = new Map((record.verdict?.verified_findings ?? []).map((finding) => [finding.id, finding]))
  const verificationStage = record.verdict?.verified_findings !== undefined ? record.verdict.stage : null
  const verificationRetainedRounds =
    record.verdict?.retained_rounds === undefined ? null : new Set(record.verdict.retained_rounds)
  if (record.verdict?.verified_findings !== undefined) {
    for (const finding of record.verdict.verified_findings) {
      const idMatch = FINDING_ID.exec(finding.id)
      if (!idMatch) fail(`verdict.json: verified finding has malformed id ${finding.id}`)
      if (idMatch[1] !== verificationStage) {
        fail(`verdict.json: verified finding ${finding.id} does not belong to declared stage ${verificationStage}`)
      }
      if (verificationRetainedRounds !== null && !verificationRetainedRounds.has(Number.parseInt(idMatch[2], 10))) {
        fail(`verdict.json: verified finding ${finding.id} does not belong to a retained round`)
      }
    }
  }
  for (const { file, envelope } of record.passes) {
    const findings = envelope.payload.findings || []
    for (const finding of findings) {
      if (passFindingsById.has(finding.id)) {
        fail(`${file}: finding id ${finding.id} also appears in an earlier pass file`)
      }
      passFindingsById.set(finding.id, {
        finding,
        file,
        role: envelope.role,
        head: envelope.head,
        runId: envelope.run.run_id,
        initiatedBy: envelope.run.initiated_by,
        // Only challenger/reviewer payloads declare these (result.challenger
        // and result.reviewer schema.json both require stage/round/finder/
        // reviewed_head at the top level; result.integrator's payload has no
        // equivalent fields) — undefined for an integrator pass, which is
        // fine since the comparison below is scoped to the two roles that
        // have them.
        payloadStage: envelope.payload.stage,
        payloadRound: envelope.payload.round,
        payloadFinder: envelope.payload.finder,
        payloadReviewedHead: envelope.payload.reviewed_head,
        // Only integrator payloads declare this (result.integrator.schema.json
        // requires integration_round at the top level; challenger/reviewer
        // have no equivalent) — undefined otherwise, harmless since the
        // integrator-specific comparison below is scoped to that one role.
        payloadIntegrationRound: envelope.payload.integration_round
      })
    }
  }

  const entries = []
  const seenFindingIds = new Map()
  for (const { file, doc } of record.adjudications) {
    if (hasExplicitGrouping(doc.adjudications)) {
      const passes = record.passes.filter(({ envelope: { payload } }) => payload.stage === doc.stage && payload.round === doc.round)
      // Audit records can omit an entire round's passes. Even an empty
      // findings list is evidence once a pass for this round is supplied.
      if (passes.length) {
        const findings = passes.flatMap(({ envelope: { payload } }) => payload.findings.map((finding) => ({ ...finding, finder: payload.finder })))
        const mismatch = mismatchedGroup(doc.adjudications, findings)
        if (mismatch) fail(`${file}: sources of ${mismatch.finding_id} do not match the round's findings by location and substance`)
      }
    }
    for (const { entry, source, secondary } of sourceEntries(doc, file)) {
      const idMatch = FINDING_ID.exec(entry.finding_id)
      if (source.finder && source.finder !== idMatch?.[3]) fail(`${file}: source finder disagrees with ${source.finding_id}`)
      if (!idMatch) fail(`${file}: malformed finding id ${entry.finding_id}`)
      // The finding id's own stage/round segments are a second, independent
      // encoding of where this finding belongs (specs/dev-flow-v2.md: ids
      // are unique per run by construction, built from stage/round/finder/n)
      // — they must agree with the document's own declared stage/round, or
      // a finding id could claim a different round than the very document
      // adjudicating it.
      if (idMatch[1] !== doc.stage || Number.parseInt(idMatch[2], 10) !== doc.round) {
        fail(
          `${file}: finding id ${entry.finding_id} encodes stage/round ${idMatch[1]}/${idMatch[2]}, but this document's stage/round is ${doc.stage}/${doc.round}`
        )
      }
      // A finding is adjudicated in exactly one round document, ever
      // (adjudication.schema.json's own $comment) — two adjudication files
      // naming the same finding_id (a stray copy, or two rounds disagreeing
      // about who owns it) must not silently render twice or let a Map
      // keyed by finding_id keep only the last one during settlement
      // validation.
      if (seenFindingIds.has(entry.finding_id)) {
        fail(`${file}: finding id ${entry.finding_id} was already adjudicated in ${seenFindingIds.get(entry.finding_id)}`)
      }
      seenFindingIds.set(entry.finding_id, file)
      entries.push({
        entry,
        secondary,
        stage: doc.stage,
        round: doc.round,
        reviewed_head: doc.reviewed_head,
        run_id: doc.run_id,
        finder: idMatch[3],
        n: Number.parseInt(idMatch[4], 10),
        pass: passFindingsById.get(entry.finding_id) || null,
        verification: verificationById.get(entry.finding_id) || null
      })
    }
  }
  // Every pass finding must be consumed by exactly one adjudication entry —
  // one that was never adjudicated stays in passFindingsById but is never
  // visited above (entries[] is built by iterating adjudications, never
  // passes), so it is silently invisible to every projection: a partially
  // written record can drop even a P1 from the published ledger with no
  // error at all (AGENTS.md: fail closed rather than under-report).
  for (const [findingId, pass] of passFindingsById) {
    if (!seenFindingIds.has(findingId)) {
      const idMatch = FINDING_ID.exec(findingId)
      if (
        idMatch &&
        options.allowUnadjudicatedStage === idMatch[1] &&
        options.allowUnadjudicatedRound === Number.parseInt(idMatch[2], 10)
      ) {
        const stage = idMatch[1]
        const round = Number.parseInt(idMatch[2], 10)
        const finder = idMatch[3]
        const expectedHead = options.expectedHead
        const prefix = `${pass.file}: unadjudicated finding ${findingId}`
        if (!record.run) fail(`${prefix} requires run.json to validate its run binding`)
        if (!expectedHead) fail(`${prefix} requires the caller's canonical head`)
        if (pass.runId !== record.run.run_id) {
          fail(`${prefix} names run_id ${pass.runId}, but run.json names ${record.run.run_id}`)
        }
        if (pass.head !== expectedHead) {
          fail(`${prefix} names envelope head ${pass.head}, but the caller's canonical head is ${expectedHead}`)
        }
        const allowedRoles = STAGE_ROLES[stage] || []
        if (!allowedRoles.includes(pass.role)) {
          fail(`${prefix} has role ${pass.role}, but stage ${stage} requires ${allowedRoles.join(' or ')}`)
        }
        if (pass.payloadStage !== stage || pass.payloadRound !== round) {
          fail(
            `${prefix} has payload stage/round ${pass.payloadStage}/${pass.payloadRound}, but its id encodes ${stage}/${round}`
          )
        }
        if (pass.payloadFinder !== finder) {
          fail(`${prefix} has payload finder ${pass.payloadFinder}, but its id encodes ${finder}`)
        }
        if (pass.payloadReviewedHead !== expectedHead) {
          fail(
            `${prefix} has payload reviewed_head ${pass.payloadReviewedHead}, but the caller's canonical head is ${expectedHead}`
          )
        }
        if (!options.unadjudicatedFindingIds?.has(findingId)) {
          fail(`${prefix} is not authenticated by verdict.partial_findings`)
        }
        if (options.unadjudicatedFindings) options.unadjudicatedFindings.push({ id: findingId, ...pass })
        continue
      }
      // A finding a persisted directive carried out of a round another
      // finder's exhaustion left unadjudicatable (harmon-devkit#1008) is
      // authenticated by that carry instead; partialCarriedRows renders it.
      const carry = carriedPartialIndex(record).get(findingId)
      if (carry) {
        if (pass.runId !== record.run.run_id) fail(`${pass.file}: carried finding ${findingId} names run_id ${pass.runId}, but run.json names ${record.run.run_id}`)
        if (pass.finding.priority !== carry.reported_priority) {
          fail(`run.json: ${directiveLabel(carry.directive)} carries ${findingId} as ${carry.reported_priority}, but its finder reported ${pass.finding.priority} — a directive never rescales a finding`)
        }
        continue
      }
      fail(`${pass.file}: finding ${findingId} was never adjudicated by any supplied adjudication document`)
    }
  }
  // dev-flow-exit emits verified_findings for every retained finding in the
  // stage it evaluates. Once that projection is present, producer provenance
  // is no longer an acceptable fallback for a same-stage omission: a stale or
  // interrupted verdict must fail closed instead of republishing unverified
  // reviewer assertions as authoritative evidence. When exit computation
  // explicitly reports a retained-round projection, ancestry-invalidated
  // adjudications are outside that projection and must not make a current
  // verdict look incomplete.
  for (const row of entries) {
    if (
      verificationStage === row.stage &&
      (verificationRetainedRounds === null || verificationRetainedRounds.has(row.round)) &&
      row.verification === null
    ) {
      fail(`verdict.json: verified_findings omits adjudicated finding ${row.entry.finding_id}`)
    }
  }
  for (const findingId of verificationById.keys()) {
    if (!seenFindingIds.has(findingId)) {
      fail(`verdict.json: verified finding ${findingId} has no supplied adjudication`)
    }
  }
  return options.includeSources ? entries : entries.filter((row) => !row.secondary)
}

const EXPECTED_REFERENCE_TYPE = { fix: 'sha', decline: 'comment_id', file: 'issue_number' }
// issue_number: a bare positive integer (same-repo) or an owner/repo#N
// qualified form (cross-repository) -- kept in sync with
// validate-result-schemas.mjs's ISSUE_NUMBER_PATTERN (harmon-devkit#639
// gauntlet challenge round 3: the bare-only pattern here rejected the exact
// cross-repo settlement shape the integrate skill's own text requires).
const REFERENCE_VALUE_PATTERN = {
  sha: /^[0-9a-f]{40}$/,
  issue_number: /^(?:[1-9][0-9]*|[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+#[1-9][0-9]*)$/
}

// Passes and retained settlements must meet the same admission rule.
function admittedIntegrationSpend(record, cycle) {
  const cap = record.policy.rounds.integration
  const spend = integrationCycleAccounting(cycle, { run: record.run, cap })
  if (!spend.admitted) fail(`policy.json: rounds.integration cap is ${cap}, but charged cycle ${spend.charged} has no cap authorization admitting it`)
  return spend
}

function requireContiguousRounds(stage, present) {
  if (!contiguousRounds(present)) fail(`${stage} rounds are not contiguous from 1 (present: ${present.join(', ')})`)
}

// validateCrossDocumentConsistency — the local (single-record-directory)
// checks renderer/spec.md requires before publication, and that every
// projection benefits from: a settlement naming a finding this record set
// never adjudicated ("orphan"), settling a finding that was never deferred,
// pairing a disposition with the wrong reference shape or a malformed
// reference value, or an adjudication document naming a different run
// entirely, are all indistinguishable from a real, in-run settlement by
// JSON Schema alone (schema validates each document on its own; these
// invariants span two or three documents). A pass envelope naming a
// different head/run_id than the adjudication it was cross-referenced by
// would otherwise let a stale or foreign pass silently enrich a finding it
// does not actually belong to; an adjudication document from a foreign run
// would otherwise let a same-run_id-looking-but-actually-different finding
// id (ids are unique only WITHIN a run, per specs/dev-flow-v2.md) satisfy a
// settlement that was never really adjudicated by this run.
function validateCrossDocumentConsistency(record, options = {}) {
  try {
    validateCapAuthorizations(record.run)
  } catch (error) {
    fail(`run.json: ${error.message}`)
  }
  const sourceRows = buildFindingIndex(record, { ...options, includeSources: true })
  const rows = sourceRows.filter((row) => !row.secondary)
  const byId = new Map(rows.map((row) => [row.entry.finding_id, row]))

  // buildSettlementIndex() itself rejects a duplicate settlement for one
  // finding — called here so EVERY projection benefits, not only the three
  // that happen to call it downstream (deferred-findings, blocker-comment,
  // readiness-input); adjudication-record, round-table, and
  // policy-disclosure would otherwise proceed from a run.json that violates
  // its own "at most one terminal settlement per finding" contract with
  // nothing to catch it.
  buildSettlementIndex(record.run)

  // A resolved policy cap that a supplied adjudication round already
  // contradicts is a self-contradictory disclosure — publishing
  // "challenge: 0" alongside an actual challenge round 1 adjudication would
  // present two documents that cannot both be true. Only rounds actually
  // present are checked; min_rounds is a floor, not a per-stage ceiling, so
  // it plays no part here. A challenge or review round above the cap is
  // admitted only when run.json's cap_authorizations[] authorizes it and every
  // round between (lib/cap-authorizations.mjs, the predicate dev-flow-exit.mjs
  // shares — harmon-devkit#1239); the cap itself is still the resolved value.
  // Integration uses cumulative charged cycles from passes, never pass rounds.
  if (record.policy?.rounds) {
    const maxRoundByStage = new Map()
    for (const { doc } of record.adjudications) {
      const current = maxRoundByStage.get(doc.stage) ?? 0
      if (doc.round > current) maxRoundByStage.set(doc.stage, doc.round)
    }
    for (const stage of ['challenge', 'review', 'remediation']) {
      const cap = record.policy.rounds[stage]
      const incompleteRound = options.allowUnadjudicatedStage === stage ? options.allowUnadjudicatedRound : undefined
      const maxRound = Math.max(maxRoundByStage.get(stage) ?? 0, incompleteRound ?? 0) || undefined
      const authorizable = stage === 'challenge' || stage === 'review'
      const ceiling = authorizable ? authorizedCeiling(record.run, stage, cap) : cap
      if (authorizable && isAuthorizedOverCap(record.run, stage, maxRound, cap)) {
        const adjudicated = record.adjudications.filter(({ doc }) => doc.stage === stage).map(({ doc }) => doc.round)
        // A round that can never be adjudicated is present too, but only on
        // the record's proof that it exhausted every configured slot
        // (lib/directives.mjs, the predicate nextConfidenceRound and
        // dev-flow-exit.mjs agree on). Without a policy slot projection there
        // is no such proof, and continuity stays adjudication-only.
        const slots = configuredSlots(record.policy, record.run, stage)
        // A future round is never credited: only rounds up to the highest
        // adjudicated (or current incomplete) one count.
        const proved = slots && record.run ? exhaustedRounds(record.run, stage, adjudicated, slots).filter((round) => round <= maxRound) : []
        const present = [...adjudicated, ...proved]
        if (incompleteRound !== undefined) present.push(incompleteRound)
        requireContiguousRounds(stage, present)
      }
      if (cap !== undefined && maxRound !== undefined && maxRound > ceiling) {
        fail(
          `policy.json: rounds.${stage} cap is ${cap}, but round ${maxRound} was supplied for stage ${stage}` +
            (authorizable ? ' and run.json records no cap authorization admitting it' : '')
        )
      }
    }
    for (const { envelope } of record.passes) {
      if (envelope.role === 'integrator') admittedIntegrationSpend(record, envelope.payload.codex_cycle)
    }
  }

  // Adjudication documents must agree on run_id with EACH OTHER even when
  // there is no run.json to anchor the comparison against — run.json is
  // optional for several projections (adjudication-record, round-table),
  // and without this, two adjudication documents from genuinely different
  // runs could combine into one PR-body ledger that looks like a single
  // run's coherent history but is not.
  if (record.adjudications.length > 0) {
    const anchorIsRunJson = Boolean(record.run)
    const referenceRunId = anchorIsRunJson ? record.run.run_id : record.adjudications[0].doc.run_id
    const referenceLabel = anchorIsRunJson ? "run.json's run_id" : `${record.adjudications[0].file}'s run_id`
    for (const { file, doc } of record.adjudications) {
      if (doc.run_id !== referenceRunId) {
        fail(`${file}: its run_id ${doc.run_id} does not match ${referenceLabel} ${referenceRunId}`)
      }
    }
  }

  // Establish one expected initiated_by for the whole record and validate
  // EVERY supplied pass against it — not only passes joined to a row, which
  // a zero-finding pass never is (this is exactly how a foreign-run
  // integration snapshot was reachable: such a pass bypasses every
  // row-scoped check entirely). run_id alone is not the run's full identity
  // — ai/schemas/README.md names the pair "run_id AND initiated_by" — so a
  // pass claiming a Foreman-initiated run must not enrich a human-initiated
  // record merely because its free-form run_id was copied or collided.
  if (record.passes.length > 0) {
    const referenceInitiatedBy = record.run ? record.run.initiated_by : record.passes[0].envelope.run.initiated_by
    const referenceLabel2 = record.run ? "run.json's initiated_by" : `${record.passes[0].file}'s initiated_by`
    for (const { file, envelope } of record.passes) {
      if (envelope.run.initiated_by !== referenceInitiatedBy) {
        fail(`${file}: its envelope names initiated_by ${envelope.run.initiated_by}, but ${referenceLabel2} is ${referenceInitiatedBy}`)
      }
    }
  }

  for (const row of sourceRows) {
    // "disposition: defer is rejected for stage integration" is a receipt
    // check in the schema family's own validator (adjudication.schema.json's
    // $comment; ai/schemas/README.md "Field-shape decisions"), not a
    // structural enum restriction the schema itself expresses — a
    // single-document violation could otherwise reach this renderer intact
    // and crash a projection (thread-reply-plan) with a confusing "unknown
    // disposition" error instead of a clear, attributed one.
    if (row.stage === 'integration' && row.entry.disposition === 'defer') {
      fail(`${row.entry.finding_id}: disposition 'defer' is not valid for stage integration (nothing downstream would ever settle it)`)
    }
    // AGENTS.md: "only P0/P1 gate the local loops" — a P0/P1 finding must be
    // fixed (or adjudicated down) at the stage that found it, never carried
    // forward. adjudicated_priority is the authoritative post-adjudication
    // value (unlike reviewer_priority, a copy of the raw finding), so this
    // checks the value that actually decided the disposition. A downward
    // override to P2/P3 is the sanctioned way to defer something a reviewer
    // flagged P0/P1 but the adjudicator judged otherwise — that path already
    // requires a non-null override recording why.
    if (row.entry.disposition === 'defer' && (row.entry.adjudicated_priority === 'P0' || row.entry.adjudicated_priority === 'P1')) {
      fail(
        `${row.entry.finding_id}: disposition 'defer' is not valid for adjudicated_priority ${row.entry.adjudicated_priority} (only P2/P3 may carry forward; P0/P1 must be fixed at the originating stage)`
      )
    }
    if (!row.pass) continue
    if (row.pass.head !== row.reviewed_head) {
      fail(
        `${row.entry.finding_id}: its pass envelope names head ${row.pass.head}, but the adjudicating document's reviewed_head is ${row.reviewed_head}`
      )
    }
    if (row.pass.runId !== row.run_id) {
      fail(
        `${row.entry.finding_id}: its pass envelope names run_id ${row.pass.runId}, but the adjudicating document's run_id is ${row.run_id}`
      )
    }
    const allowedRoles = STAGE_ROLES[row.stage] || []
    if (!allowedRoles.includes(row.pass.role)) {
      fail(
        `${row.entry.finding_id}: stage ${row.stage} requires a pass with role ${allowedRoles.join(' or ')}, but its matching pass has role ${row.pass.role}`
      )
    }
    // A pass's payload independently declares its own stage/round/finder/
    // reviewed_head (result.challenger/result.reviewer schema.json) — these
    // must agree with the adjudicating document's row, or a pass from a
    // genuinely different round/stage could still enrich this row via the
    // finding_id join alone (only envelope-level head/run_id/role are
    // checked above, and none of those catch a payload-level mismatch).
    if (row.pass.role === 'reviewer' || row.pass.role === 'challenger') {
      if (row.pass.payloadStage !== row.stage || row.pass.payloadRound !== row.round) {
        fail(
          `${row.entry.finding_id}: its pass payload declares stage/round ${row.pass.payloadStage}/${row.pass.payloadRound}, but the adjudicating document's stage/round is ${row.stage}/${row.round}`
        )
      }
      if (row.pass.payloadFinder !== row.finder) {
        fail(
          `${row.entry.finding_id}: its pass payload declares finder ${row.pass.payloadFinder}, but the finding id's own finder segment is ${row.finder}`
        )
      }
      if (row.pass.payloadReviewedHead !== row.reviewed_head) {
        fail(
          `${row.entry.finding_id}: its pass payload declares reviewed_head ${row.pass.payloadReviewedHead}, but the adjudicating document's reviewed_head is ${row.reviewed_head}`
        )
      }
    } else if (row.pass.role === 'integrator' && row.pass.payloadIntegrationRound !== row.round) {
      // integrator payloads have no stage/finder/reviewed_head fields to
      // compare (see the field comment in buildFindingIndex), but they do
      // declare their own integration_round — the same class of gap as the
      // reviewer/challenger check above, just for the one role it excludes.
      fail(
        `${row.entry.finding_id}: its pass payload declares integration_round ${row.pass.payloadIntegrationRound}, but the adjudicating document's round is ${row.round}`
      )
    }
    // The adjudication's reviewer_priority is a COPY of the pass finding's
    // own priority, kept so "reviewer-vs-orchestrator disagreement can be
    // measured" (specs/dev-flow-v2.md) from the adjudication document alone.
    // A copy that has drifted from its source is worse than no copy: it
    // would publish a reviewer priority the actual pass no longer asserts,
    // silently hiding the very disagreement it exists to preserve. Mirrors
    // validate-result-schemas.mjs's own cross-check for the same reason.
    // Applies to challenger passes too — result.challenger.schema.json's
    // finding.priority is the same field under the same name, just from a
    // different role.
    if (
      (row.pass.role === 'reviewer' || row.pass.role === 'challenger') &&
      row.entry.reviewer_priority !== row.pass.finding.priority
    ) {
      fail(
        `${row.entry.finding_id}: its adjudication copies reviewer_priority ${row.entry.reviewer_priority}, but the matching pass finding's own priority is ${row.pass.finding.priority}`
      )
    }
  }

  if (!record.run) return
  // Directives (harmon-devkit#1008): the record's own replay must hold, and a
  // carried finding is the adjudicated finding at its adjudicated priority —
  // checked whenever the adjudications are supplied.
  const { errors: directiveErrors } = replayDirectives(record.run)
  if (directiveErrors.length > 0) fail(`run.json: ${directiveErrors[0]}`)
  const carried = new Map(carriedFindings(record.run).map((entry) => [entry.finding_id, entry]))
  if (record.adjudications.length > 0) {
    for (const entry of carried.values()) {
      const row = byId.get(entry.finding_id)
      if (entry.reported_priority !== undefined) {
        if (row) fail(`run.json: ${directiveLabel(entry.directive)} carries ${entry.finding_id} as an unadjudicated partial-round finding, but it is adjudicated`)
        continue
      }
      if (!row) fail(`run.json: ${directiveLabel(entry.directive)} carries ${entry.finding_id}, which no supplied adjudication document adjudicates`)
      if (row.entry.adjudicated_priority !== entry.adjudicated_priority) {
        fail(`run.json: ${directiveLabel(entry.directive)} carries ${entry.finding_id} as ${entry.adjudicated_priority}, but it was adjudicated ${row.entry.adjudicated_priority} — a directive never rescales a finding`)
      }
    }
  }
  for (const settlement of record.run.settlements) {
    const row = byId.get(settlement.finding_id)
    if (!row && carried.get(settlement.finding_id)?.reported_priority !== undefined) continue
    if (!row) {
      fail(
        `run.json: settlement for ${settlement.finding_id} names a finding absent from every supplied adjudication document (orphan settlement)`
      )
    }
    if (row.entry.disposition !== 'defer' && !carried.has(settlement.finding_id)) {
      fail(
        `run.json: settlement for ${settlement.finding_id} names a finding whose adjudicated disposition is '${row.entry.disposition}', not 'defer' — only a deferred finding is ever settled`
      )
    }
    const expectedType = EXPECTED_REFERENCE_TYPE[settlement.disposition]
    if (settlement.reference.type !== expectedType) {
      fail(
        `run.json: settlement for ${settlement.finding_id} has disposition '${settlement.disposition}' but reference.type '${settlement.reference.type}' (expected '${expectedType}')`
      )
    }
    const valuePattern = REFERENCE_VALUE_PATTERN[settlement.reference.type]
    if (valuePattern && !valuePattern.test(settlement.reference.value)) {
      fail(
        `run.json: settlement for ${settlement.finding_id} has reference.type '${settlement.reference.type}' but value '${settlement.reference.value}' does not match the expected shape`
      )
    }
  }
}

function sortKey(row) {
  return [STAGE_ORDER[row.stage] ?? 99, row.round, row.finder, row.n]
}

function compareRows(a, b) {
  const ka = sortKey(a)
  const kb = sortKey(b)
  for (let i = 0; i < ka.length; i += 1) {
    if (ka[i] < kb[i]) return -1
    if (ka[i] > kb[i]) return 1
  }
  return 0
}

// Sourced from the originating pass's own `class` (design/correctness/
// hasFindingCore — true for a pass whose finding shares the challenge/review
// "finding core" (path/line/class/provenance/fingerprint/priority/
// recommended_disposition/evidence): result.reviewer.schema.json and
// result.challenger.schema.json declare it field-for-field identically
// (agent-registry.json #635 calls this the shared finding core, so #636's
// exit script can compute over both with no role-specific branch); an
// integrator finding has none of it.
function hasFindingCore(pass) {
  return Boolean(pass) && (pass.role === 'reviewer' || pass.role === 'challenger')
}

// consistency/hardening/nit) — never derived from `disposition`. Disposition
// and classification are independent workflow decisions (AGENTS.md's
// confirmed/plausible-but-unproven/false-positive taxonomy): a finding can be
// uncertain and still get `defer`red or `file`d, so "non-decline therefore
// confirmed" was a fabricated certainty the record never actually claimed.
// adjudication.schema.json carries no classification field of its own
// (additionalProperties: false, and it is not this renderer's schema to
// extend), so `class` — the one real, schema-backed categorical judgment a
// pass provides — is what this column actually reflects; 'n/a' without a
// matching pass or for an integration-stage finding (result.integrator
// findings carry no `class` either), same graceful-degradation rule
// `provenance()` already follows.
function classification(row) {
  return hasFindingCore(row.pass) ? row.pass.finding.class : 'n/a'
}

function shortSha(sha) {
  return typeof sha === 'string' ? sha.slice(0, 7) : sha
}

// The reviewer schema permits any non-empty string for `path` — free text a
// malformed or adversarial model output could shape into a marker token,
// same reasoning as summary()/reason. Every caller embeds this in Markdown,
// so it is neutralized here rather than at each call site.
function location(row) {
  if (row.pass && row.pass.finding.path) {
    const { path: p, line } = row.pass.finding
    return neutralizeMarkers(line === null || line === undefined ? p : `${p}:${line}`)
  }
  return row.entry.finding_id
}

// adjudication.schema.json requires evidence (non-empty) on every entry,
// with or without a matching pass, so this is never a degraded fallback —
// it is always the authoritative value. Preferring a pass's raw finding
// text here (the previous behavior) published the ORIGINAL, possibly
// superseded reviewer/integrator claim instead of the orchestrator's own
// adjudicated reasoning: a finding downgraded because the original concern
// turned out to be wrong would still show the wrong original concern as
// its "Evidence" on every authoritative surface (adjudication-record,
// deferred-findings, blocker-comment, thread-reply-plan).
function summary(row) {
  return row.entry.evidence
}

function provenance(row) {
  if (row.verification) {
    return `${row.verification.verified_provenance} (${row.verification.provenance_status})`
  }
  return hasFindingCore(row.pass) ? row.pass.finding.provenance : 'n/a'
}

// neutralizeMarkers — free text (a finding's own evidence/reason, a policy
// disclosure detail) is reviewer- or human-authored prose that this renderer
// does not control, and it is embedded verbatim inside a marked PR-body
// section or a Markdown task-list item. Two independent hazards, both fixed
// here so every plain-text (non-table) call site gets both for free:
//
// 1. Text that happens to quote "<!-- dev-flow:end:deferred-findings -->" —
//    a plausible thing to write when reviewing THIS renderer, and exactly
//    how one earlier finding here was raised — forges an extra marker:
//    mergeSections' regex has no way to tell a legitimate boundary from one
//    sitting inside a rendered sentence. HTML-entity-escaping just the
//    comment delimiters (not full HTML-escaping, which would mangle
//    unrelated `<`/`>` in ordinary prose) keeps the text human-readable — a
//    browser or GFM renderer still shows `<!--` — while making it
//    byte-distinct from a real marker on every later parse.
// 2. An embedded newline in a `- [ ] <location> — <summary>` task-list item
//    (schema-legal: `path`/`evidence` are unconstrained strings) turns a
//    continuation line into what Markdown parses as a SEPARATE list item —
//    a fabricated checkbox the human integration stage never adjudicated,
//    if the continuation happens to start with something list-item-shaped.
//    Folding every newline to `<br>` keeps the visual line break GFM
//    renders while keeping the raw source on one physical line, so there is
//    no line boundary left for a second `- [ ]`/`- [x]` to start on.
// 3. A closing keyword followed by an issue reference ("Fixes #12", "closes:
//    owner/repo#5", "Resolved https://…/issues/3") in a PR body closes that
//    issue at merge — a finding naming its own follow-up would close it
//    (harmon-devkit#2432). A U+2060 WORD JOINER after the keyword's first
//    letter leaves the text reading the same while no keyword remains to
//    match, whatever reference form follows. The match uses the gate's own
//    grammar (readiness-gate.sh, check-closing-keywords.sh): a keyword not
//    preceded by a letter, digit, "_" or "-", so a slug that merely contains
//    one ("owner/build-fixes#12", "my_fixes #12") stays byte-identical. The
//    renderer's own grammar ("fixed in <sha>", "filed as #n") never pairs a
//    keyword with a reference, so it is untouched.
const CLOSING_KEYWORD =
  /(?<![A-Za-z0-9_-])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)(?=\s*:?\s*(?:#\d|GH-\d|https?:\/\/|[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+#\d))/gi
function neutralizeMarkers(text) {
  return String(text)
    .replace(CLOSING_KEYWORD, (keyword) => `${keyword[0]}\u2060${keyword.slice(1)}`)
    .replaceAll('<!--', '&lt;!--')
    .replaceAll('-->', '--&gt;')
    .replaceAll('\r\n', '<br>')
    .replaceAll('\n', '<br>')
    .replaceAll('\r', '<br>')
}

function escapeCell(text) {
  return neutralizeMarkers(text).replaceAll('|', '\\|')
}

// Scan before escaping: Markdown escapes can split a credential prefix.
// Escape input tags before escapeCell adds its own line breaks.
function escapeAttribution(text) {
  const literal = secretScanAndRedact(text).replaceAll('\\', '\\\\').replace(/&(?=#?\w+;)/g, '&amp;')
    .replaceAll('<', '&lt;').replaceAll('>', '&gt;')
  return escapeCell(literal).replace(/[`*_\[\]~$]/g, '\\$&')
}

// ── settlements ─────────────────────────────────────────────────────────

function buildSettlementIndex(run) {
  const byId = new Map()
  if (!run) return byId
  for (const settlement of run.settlements) {
    if (byId.has(settlement.finding_id)) {
      fail(`run.json: duplicate settlement for finding ${settlement.finding_id}`)
    }
    byId.set(settlement.finding_id, settlement)
  }
  return byId
}

// The settlement schema carries only a bare comment id for a decline (see
// ai/schemas/README.md and run.schema.json's own reference.type comment) —
// no issue/PR number to build a permalink from, and no free-text reason: the
// reason lives in the referenced comment itself, not in this record. This
// renders exactly what the record has rather than guessing a URL shape.
// disposition (not reference.type) is authoritative — "there it is settled
// to fix, decline, or file" (specs/dev-flow-v2.md § Results) — validated by
// validateCrossDocumentConsistency to actually agree with reference.type
// before this ever runs.
function settlementSuffix(settlement) {
  const { disposition, reference } = settlement
  if (disposition === 'fix') return `${SETTLEMENT_GRAMMAR.fix} ${shortSha(reference.value)}`
  if (disposition === 'file') {
    // reference.value is either a bare "<n>" (same-repo) or an already-
    // qualified "owner/repo#<n>" (cross-repository) -- the qualified form
    // already carries its own "#", so prepending a second one would render
    // "filed as #owner/repo#<n>" (harmon-devkit#639 gauntlet challenge
    // round 3).
    const value = String(reference.value)
    return `${SETTLEMENT_GRAMMAR.file} ${value.includes('#') ? value : `#${value}`}`
  }
  if (disposition === 'decline') return `${SETTLEMENT_GRAMMAR.decline} see comment ${neutralizeMarkers(reference.value)}`
  fail(`run.json: settlement for ${settlement.finding_id} has unknown disposition ${disposition}`)
  return ''
}

// ── markers ─────────────────────────────────────────────────────────────

function beginMarker(section) {
  return `<!-- dev-flow:begin:${section} -->`
}
function endMarker(section) {
  return `<!-- dev-flow:end:${section} -->`
}
function wrapSection(section, body) {
  return `${beginMarker(section)}\n${body.replace(/\n+$/, '')}\n${endMarker(section)}`
}

// mergeSections BODY SECTIONS — replace each named section's marked block in
// BODY with fresh content, preserving every other byte; append a new marked
// block (in PUBLISHABLE_SECTIONS order) for any section absent from BODY.
// Throws with a message naming the section on a malformed (mismatched or
// duplicated) marker pair — the caller reports that as a publish blocker
// rather than guessing which block to replace.
function mergeSections(body, sections) {
  let result = body
  // Reject nested/overlapping marker pairs before any replacement: a lazy
  // begin...end match for a requested section spans over whatever sits
  // between its own markers, so a different, unrequested section's marker
  // pair nested inside it would be silently deleted along with its content
  // — e.g. publishing only policy-disclosure could erase a nested
  // deferred-findings block and its open tasks — while reporting success.
  // Checked against every KNOWN section, not just the ones being written
  // this call, since the nesting could involve either side.
  const spans = {}
  for (const section of PUBLISHABLE_SECTIONS) {
    const beginIdx = result.indexOf(beginMarker(section))
    const endIdx = result.indexOf(endMarker(section))
    if (beginIdx === -1 || endIdx === -1) continue
    spans[section] = [beginIdx, endIdx + endMarker(section).length]
  }
  const spanNames = Object.keys(spans)
  for (const outer of spanNames) {
    for (const inner of spanNames) {
      if (outer === inner) continue
      const [outerStart, outerEnd] = spans[outer]
      const [innerStart] = spans[inner]
      if (innerStart > outerStart && innerStart < outerEnd) {
        throw new Error(`section ${inner} is nested inside section ${outer}'s marker pair`)
      }
    }
  }
  const toAppend = []
  for (const section of Object.keys(sections)) {
    const re = new RegExp(
      `${escapeRegExp(beginMarker(section))}[\\s\\S]*?${escapeRegExp(endMarker(section))}`,
      'g'
    )
    const matches = result.match(re) || []
    if (matches.length > 1) {
      throw new Error(`duplicate marker pair for section ${section}`)
    }
    const beginCount = countOccurrences(result, beginMarker(section))
    const endCount = countOccurrences(result, endMarker(section))
    if (beginCount !== matches.length || endCount !== matches.length) {
      throw new Error(`mismatched begin/end marker for section ${section}`)
    }
    if (matches.length === 1) {
      result = result.replace(re, () => wrapSection(section, sections[section]))
    } else {
      toAppend.push(section)
    }
  }
  if (toAppend.length > 0) {
    const ordered = PUBLISHABLE_SECTIONS.filter((s) => toAppend.includes(s))
    const appended = ordered.map((s) => wrapSection(s, sections[s])).join('\n\n')
    // Every byte outside a marked section must survive verbatim — including
    // the existing body's own trailing newlines, which stripping-then-
    // re-adding a fixed separator would silently rewrite (3 trailing
    // newlines becoming exactly 2, say). Add only however many MORE
    // newlines are needed to reach a one-blank-line separation; never
    // remove what is already there.
    const trailingNewlines = (result.match(/\n*$/) || [''])[0].length
    const separator = '\n'.repeat(Math.max(0, 2 - trailingNewlines))
    result = `${result}${separator}${appended}\n`
  }
  return result
}

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function countOccurrences(haystack, needle) {
  return haystack.split(needle).length - 1
}

// ── projections ─────────────────────────────────────────────────────────

function tableHeader() {
  return (
    '| Finding | Reviewer | Adjudicated | Classification | Evidence | Action | Provenance |\n' +
    '| --- | --- | --- | --- | --- | --- | --- |'
  )
}

function tableRow(row) {
  const { entry } = row
  const adjudicated =
    entry.override === null
      ? entry.adjudicated_priority
      : `${entry.adjudicated_priority} (override: ${escapeCell(entry.override.reason)})`
  const action = `${entry.disposition} — ${escapeCell(entry.reason)}`
  const sources = adjudicationSources(entry)
  const ids = sources.map((source) => source.finding_id).join(', ')
  const priorities = sources.map((source) => source.reviewer_priority ?? 'n/a').join(', ')
  const match = entry.match_reason ? ` (match rationale — ${escapeCell(entry.match_reason)})` : ''
  return `| ${ids} | ${priorities} | ${adjudicated} | ${classification(
    row
  )} | ${escapeCell(summary(row))}${match} | ${action} | ${provenance(row)} |`
}

// Unlike adjudication-record/blocker-comment (audit trails that still carry
// value at reduced fidelity), a deferred-findings entry with no matching
// pass collapses "location" into a copy of "identity" (both become the bare
// finding_id) and "summary" into the adjudication's OWN evidence rather than
// the reviewer's — silently failing the renderer spec's own requirement
// that every deferred finding render with distinct identity, location, and
// summary. This is the PR-body task list a human or the integration stage
// acts on directly, so a missing pass here is an indeterminate error, the
// same treatment thread-reply-plan already gives a missing integrator pass.
// Deferred work: every `defer` disposition, plus every finding a directive
// carried out of a stage it ended (harmon-devkit#1008) — whatever remedy its
// round chose, no further round of that stage verifies it.
// Partial-round carries: findings a directive carried with their reported
// priority, from passes no adjudication covers. Rendered from the pass itself.
function carriedPartialIndex(record) {
  return new Map(record.run ? carriedFindings(record.run).filter((entry) => entry.reported_priority !== undefined).map((entry) => [entry.finding_id, entry]) : [])
}

function partialCarriedRows(record) {
  const rows = []
  for (const [id, carry] of carriedPartialIndex(record)) {
    const source = record.passes.find(({ envelope }) => (envelope.payload.findings ?? []).some((finding) => finding.id === id))
    if (!source) fail(`${id}: carried by ${directiveLabel(carry.directive)} but no supplied pass holds it — a carried finding needs its source pass`)
    const finding = source.envelope.payload.findings.find((candidate) => candidate.id === id)
    const match = FINDING_ID.exec(id)
    rows.push({
      partial: true, carry, stage: match[1], round: Number(match[2]), finder: match[3], n: Number(match[4]),
      entry: { finding_id: id, adjudicated_priority: null, disposition: null, evidence: finding.evidence },
      pass: { finding, role: source.envelope.role },
    })
  }
  return rows
}

// A finding carried at its adjudicated priority is rendered from the
// adjudication it was carried out of: without that row it would silently drop
// out of every actionable projection, so a missing source is an error, as a
// partial carry's missing pass already is. Reported-only carries are checked
// by partialCarriedRows.
function requireCarriedSources(rows, carried) {
  const present = new Set(rows.map((row) => row.entry.finding_id))
  for (const [id, carry] of carried) {
    if (carry.reported_priority !== undefined || present.has(id)) continue
    fail(`${id}: carried by ${directiveLabel(carry.directive)} at ${carry.adjudicated_priority} but no supplied adjudication holds it — a carried finding needs its source adjudication`)
  }
}

function deferredRows(record, carried = carriedIndex(record.run)) {
  const index = buildFindingIndex(record)
  requireCarriedSources(index, carried)
  return [
    ...index.filter((row) => isDeferredWork(row.entry, carried)),
    ...partialCarriedRows(record),
  ]
}

function priorityText(row) {
  return row.partial ? ` (${carriedPriorityLabel(row.carry)})` : ''
}

function carrySuffix(entry) {
  return entry ? ` — carried: ${escapeCell(directiveLabel(entry.directive))}` : ''
}

function renderDeferredFindings(record) {
  const carried = carriedIndex(record.run)
  const rows = deferredRows(record, carried).sort(compareRows)
  for (const row of rows) {
    if (!row.pass) {
      fail(
        `${row.entry.finding_id}: no matching pass supplied — deferred-findings requires the source pass for a real location and summary, not just the adjudication's own fields`
      )
    }
  }
  const settlements = buildSettlementIndex(record.run)
  const lines = ['## Deferred findings', '']
  if (rows.length === 0) {
    lines.push('None.')
  } else {
    for (const row of rows) {
      const settlement = settlements.get(row.entry.finding_id)
      // finding_id is required alongside location/summary — the renderer
      // spec names identity, location, and summary as three distinct
      // fields, and readiness-input/settlements are keyed by this id, so a
      // reader (or the integration stage) needs it visible here to
      // correlate a checkbox with either, especially when two findings
      // share a location or summary text. The id's own grammar
      // (^(challenge|review|integration)-r\d+-[a-z0-9-]+-\d+$) cannot
      // contain a marker or newline, so it needs no neutralization.
      const id = row.entry.finding_id
      const loc = location(row)
      const text = `${neutralizeMarkers(summary(row))}${priorityText(row)}`
      const carry = carrySuffix(carried.get(id))
      if (settlement) {
        lines.push(`- [x] \`${id}\` ${loc} — ${text}${carry} — ${settlementSuffix(settlement)}`)
      } else {
        lines.push(`- [ ] \`${id}\` ${loc} — ${text}${carry}`)
      }
    }
  }
  return lines.join('\n')
}

// `round n/cap (authorized)` for a round above the resolved cap that the
// run record authorizes; the plain `round n` otherwise. An unauthorized
// over-cap round never reaches here: validateCrossDocumentConsistency
// refuses the record first.
function integrationSpendForRound(record, doc) {
  const passes = record.passes.filter(({ envelope }) => envelope.role === 'integrator' && envelope.payload.integration_round === doc.round)
  // Audit projections can omit passes; without one, disclose no cycle count.
  if (passes.length !== 1) return null
  return integrationCycleAccounting(passes[0].envelope.payload.codex_cycle, { run: record.run, cap: record.policy?.rounds?.integration })
}

function roundLabel(record, doc) {
  const cap = record.policy?.rounds?.[doc.stage]
  if (doc.stage === 'integration' && cap !== undefined) {
    const spend = integrationSpendForRound(record, doc)
    return spend?.authorized ? `round ${doc.round} · charged cycle ${spend.charged}/${cap} (authorized)` : `round ${doc.round}`
  }
  return isAuthorizedOverCap(record.run, doc.stage, doc.round, cap) ? `round ${doc.round}/${cap} (authorized)` : `round ${doc.round}`
}

function renderOneRoundTable(record, doc, rows) {
  const lines = [`<details>`, `<summary>${doc.stage} ${roundLabel(record, doc)} — reviewed ${doc.reviewed_head}</summary>`, '']
  const shortfall = record.verdict?.shortfalls?.find((item) => item.stage === doc.stage && item.round === doc.round)
  if (shortfall) {
    lines.push(`Finder shortfall — ${shortfall.completed.length} of ${shortfall.requested} completed (${shortfall.completed.join(', ')}).`, '')
  }
  lines.push(tableHeader())
  for (const row of rows) lines.push(tableRow(row))
  lines.push('', '</details>')
  return lines.join('\n')
}

function renderAdjudicationRecord(record) {
  const allRows = buildFindingIndex(record)
  const lines = ['## Adjudication record', '']
  const docs = [...record.adjudications].sort((a, b) => {
    const sa = STAGE_ORDER[a.doc.stage] ?? 99
    const sb = STAGE_ORDER[b.doc.stage] ?? 99
    return sa !== sb ? sa - sb : a.doc.round - b.doc.round
  })
  if (docs.length === 0) {
    lines.push('None.')
    return lines.join('\n')
  }
  const blocks = docs.map(({ doc }) => {
    const rows = allRows.filter((r) => r.stage === doc.stage && r.round === doc.round).sort(compareRows)
    return renderOneRoundTable(record, doc, rows)
  })
  lines.push(blocks.join('\n\n'))
  return lines.join('\n')
}

function verdictLine(verdict) {
  if (!verdict) return null
  const outcome = neutralizeMarkers(verdict.outcome)
  const reason = verdict.reason ? neutralizeMarkers(verdict.reason) : null
  const head = reason ? `${outcome} — ${reason}` : outcome
  const details = []
  if (Number.isInteger(verdict.rounds_counted)) details.push(`rounds counted: ${verdict.rounds_counted}`)
  if (Number.isInteger(verdict.next_round)) details.push(`next round: ${verdict.next_round}`)
  if (Array.isArray(verdict.corrections) && verdict.corrections.length > 0) {
    const correctionText = (correction) =>
      typeof correction === 'string'
        ? correction
        : `${correction.finding_id} ${correction.field}: ${correction.asserted} → ${correction.corrected} (${correction.evidence})`
    details.push(`corrections: ${verdict.corrections.map((c) => neutralizeMarkers(correctionText(c))).join('; ')}`)
  }
  return details.length > 0 ? `**Exit:** ${head} (${details.join('; ')})` : `**Exit:** ${head}`
}

function renderRoundTable(record, options) {
  const allRows = buildFindingIndex(record)
  // --stage/--round must be given together or not at all: a PARTIAL
  // selector (e.g. --stage only) previously fell through to "the sole
  // document" whenever exactly one was supplied, silently ignoring a
  // selector that might not even match it — a mistyped command would then
  // publish the wrong round with no error at all.
  if ((options.stage === undefined) !== (options.round === undefined)) {
    fail('round-table requires --stage and --round together, never only one')
  }
  let target
  if (options.stage !== undefined && Number.isInteger(options.round)) {
    target = record.adjudications.find((a) => a.doc.stage === options.stage && a.doc.round === options.round)
    if (!target) fail(`no adjudication document for stage ${options.stage} round ${options.round}`)
  } else if (record.adjudications.length === 1) {
    target = record.adjudications[0]
  } else {
    fail('round-table requires --stage and --round when more than one adjudication document is supplied')
  }
  const rows = allRows.filter((r) => r.stage === target.doc.stage && r.round === target.doc.round).sort(compareRows)
  const lines = ['### Round', '', renderOneRoundTable(record, target.doc, rows)]
  const line = verdictLine(record.verdict)
  if (line) lines.push('', line)
  return lines.join('\n')
}

function policyLine(policy) {
  const { rigor, rounds } = policy
  // validatePolicyShape guarantees rounds and all five caps are present by
  // the time this runs — no defensive branching left to do here.
  // harmon-init#1341: name the exempt ceiling beside the charged one when the
  // resolver supplied it, so the announcement discloses the effective budget.
  const exemptText =
    rounds.integration_exempt === undefined ? '' : ` (+${rounds.integration_exempt} exempt)`
  const capText = ` → challenge ≤${rounds.challenge}, review ≤${rounds.review}, integration ${rounds.integration}${exemptText}, remediation ${rounds.remediation}, min_rounds ${rounds.min_rounds}`
  // Backticks make GFM render this literally, but mergeSections' marker
  // scan is a raw byte match with no Markdown awareness — a code span does
  // not stop it from reading a forged marker inside rigor.level/source.
  return `rigor: \`${neutralizeMarkers(rigor.level)}\` (\`${neutralizeMarkers(rigor.source)}\`)${capText}`
}

// Older audit records predate receipts. Once the run tracks them, a pass
// file left behind before its receipt landed is not evidence of spend.
function recordedPasses(record) {
  const receipts = record.run?.receipts
  if (receipts === undefined) return record.passes
  const files = new Set(receipts.filter((r) => r.kind === 'pass').map((r) => r.file))
  return record.passes.filter(({ file }) => files.has(path.basename(file, '.json')))
}

// A later observation of the same cycle can move a charge to the exempt
// counter or back. Pass filenames sort lexically, so replay by numeric round.
// Settlements account for spent ordinals without claiming a completed review.
function integrationBudgetHistory(record, receipts) {
  const { run, dir } = record
  const cycles = new Map()
  const passes = recordedPasses(record)
    .filter(({ envelope }) => envelope.role === 'integrator' && envelope.run.run_id === run.run_id)
    // Legacy directories may also contain unreceiptable pending diagnostics.
    .filter(({ envelope }) => envelope.status === 'completed' && integratorReceiptObservationErrors(envelope.payload).length === 0)
    .sort((a, b) => a.envelope.payload.integration_round - b.envelope.payload.integration_round)
  // A missing trailing pass could have corrected the last known split.
  const latest = receipts.filter((r) => r.stage === 'integration').sort((a, b) => b.round - a.round)[0]
  if (latest && !passes.some(({ file, envelope }) =>
    path.basename(file, '.json') === latest.file && envelope.payload.integration_round === latest.round)) {
    fail(`integration spend indeterminate: missing pass for ${latest.file}`)
  }
  for (const { envelope } of passes) {
    const cycle = envelope.payload.codex_cycle
    if (cycle) cycles.set(cycle.cycle, cycle)
  }
  try {
    for (const cycle of integrationSettlementHistory(run, dir).cycles) cycles.set(cycle.cycle, cycle)
  } catch (error) {
    fail(`integration settlement history: ${error.message}`)
  }
  return [...cycles.values()].sort((a, b) => a.cycle - b.cycle).map((cycle) => ({
    ...admittedIntegrationSpend(record, cycle),
    carried: cycle.carried?.generation ?? 0,
    settled: cycle.settled_at !== undefined
  }))
}

// One line per used authorization, shared by the ledger and the PR budget.
// An extend-cap directive supplies attribution, never evidence that work ran.
function authorizedRoundLines(record) {
  const { run, policy } = record
  if (!policy || !run?.cap_authorizations?.length) return []
  // Validate the stage's spend before filtering grants. A gap or disabled
  // stage must not hide an inadmissible settlement.
  const stages = new Set(run.cap_authorizations.map(({ stage }) => stage))
  const receipts = receiptedRounds(run)
  const history = stages.has('integration') ? integrationBudgetHistory(record, receipts) : []
  const latest = history.at(-1)
  // A finding-free pass can be receipted before adjudication. Raw findings
  // still have to pass buildFindingIndex before either projection can run.
  const rounds = new Map()
  for (const stage of CONFIDENCE) {
    if (!stages.has(stage)) continue
    const slots = configuredSlots(policy, run, stage)
    const adjudicated = record.adjudications.filter(({ doc }) => doc.stage === stage).map(({ doc }) => doc.round)
    const exhausted = slots ? exhaustedRounds(run, stage, adjudicated, slots) : []
    // Adjudicated and exhausted rounds stand on their own in partial audits.
    // Otherwise require the completed pass the writer receipts for this slot.
    const proved = new Set([...adjudicated, ...exhausted])
    const present = [...proved]
    const role = stage === 'challenge' ? 'challenger' : 'reviewer'
    for (const receipt of receipts) {
      if (receipt.stage !== stage || proved.has(receipt.round)) continue
      const pass = record.passes.find(({ file }) => path.basename(file, '.json') === receipt.file)?.envelope
      if (!pass || pass.run.run_id !== run.run_id || pass.role !== role || pass.status !== 'completed' ||
          pass.payload.stage !== stage || pass.payload.round !== receipt.round || pass.payload.reviewed_head !== pass.head ||
          (pass.payload.slot ?? pass.payload.finder) !== receipt.slot) {
        fail(`confidence receipt without a matching pass: ${receipt.file}`)
      }
      present.push(receipt.round)
    }
    requireContiguousRounds(stage, present)
    const ceiling = authorizedCeiling(run, stage, policy.rounds[stage])
    const excess = present.find((round) => round > ceiling)
    if (excess !== undefined) fail(`${stage} round ${excess} exceeds the authorized ceiling of ${ceiling}`)
    rounds.set(stage, new Set(present))
  }
  const lines = []
  for (const { stage, round, at, actor, instruction } of run.cap_authorizations) {
    const cap = policy.rounds[stage]
    if (!isAuthorizedOverCap(run, stage, round, cap)) continue
    let counts = ''
    if (stage === 'integration') {
      if (!latest || round > latest.charged) continue
      // Cumulative spend proves the charge, but only a matching snapshot
      // establishes the exempt and carried counts at that charge.
      const snapshot = history.findLast((item) => item.charged === round)
      counts = snapshot
        ? ` (+${snapshot.exempt} exempt, +${snapshot.carried} carried)`
        : ' (exempt and carried counts unknown)'
    } else if (!rounds.get(stage).has(round)) continue
    const directive = run.directives?.find((d) => d.kind === 'extend-cap' && d.cap?.stage === stage &&
      d.cap.round === round && d.actor === actor && d.instruction === instruction && d.at === at)
    const source = directive ? ` via ${escapeAttribution(directive.source)}` : ''
    lines.push(`${stage} round ${round}/${cap}${counts} — maintainer authorized on ${at.slice(0, 10)} at ${at.slice(11, -1)} UTC ` +
      `by ${escapeAttribution(actor)}${source} — “${escapeAttribution(instruction)}”`)
  }
  if (latest?.authorized && history.some((item) => item.settled)) {
    lines.push('Retained settlements show budget spent without proving review completion.')
  }
  return lines
}

function renderPolicyDisclosure(record) {
  if (!record.policy) fail('policy-disclosure requires policy.json in the record directory')
  const lines = [policyLine(record.policy)]
  const overages = authorizedRoundLines(record)
  const disclosures = record.policy.disclosures || []
  const finderModels = Object.entries(record.policy.finder_models || {})
    .flatMap(([stage, entries]) => entries.map((entry) => renderFinderModel(stage, entry)))
  if (overages.length > 0 || disclosures.length > 0 || finderModels.length > 0) {
    lines.push('')
    for (const line of overages) lines.push(`- ${line}`)
    for (const d of disclosures) lines.push(`- ${renderPolicyDisclosureEntry(d)}`)
    for (const line of finderModels) lines.push(`- ${line}`)
  }
  const effortObservations = recordedPasses(record)
    .flatMap(({ envelope }) => {
      const payload = envelope.payload
      return (payload.invocation_observations || []).map((observation) => ({
        stage: payload.stage,
        round: payload.round,
        finder: payload.finder,
        observation
      }))
    })
  if (effortObservations.length > 0) {
    lines.push('')
    for (const { stage, round, finder, observation } of effortObservations) {
      lines.push(
        `- Codex effort: ${neutralizeMarkers(stage)} round ${round}, ${neutralizeMarkers(finder)}, ` +
          `attempt ${observation.attempt} — requested ${observation.requested}, ` +
          `effective ${observation.effective} (source ${observation.source}; matched ${observation.matched})`
      )
    }
  }
  return lines.join('\n')
}

// ── directives (harmon-devkit#1008) ─────────────────────────────────────
//
// directiveLine is the ONE rendering of a persisted directive. The PR-body
// `directives` section and the `stage-ledger` table both print exactly this
// string (pipes already escaped, markers neutralized), so the ledger and the
// handoff cannot drift into two summaries of one instruction.
function directiveLine(directive) {
  const route = directive.to_stage ? `${directive.from_stage} → ${directive.to_stage}` : `at ${directive.from_stage}`
  const parts = [`#${directive.seq} \`${directive.kind}\` ${route}`]
  if (directive.ended_stages.length > 0) parts.push(`ends ${directive.ended_stages.join(', ')}`)
  if (directive.cap) parts.push(`authorizes ${directive.cap.stage} round ${directive.cap.round}`)
  if (directive.carried_findings.length > 0) {
    parts.push(`carries ${directive.carried_findings.map((entry) => `\`${entry.finding_id}\` (${carriedPriorityLabel(entry)})`).join(', ')}`)
  }
  const quote = directive.kind === 'extend-cap' ? escapeAttribution : escapeCell
  parts.push(`by ${quote(directive.actor)} via ${quote(directive.source)} at \`${shortSha(directive.head)}\`, ${directive.at}`)
  return `${parts.join('; ')} — “${quote(directive.instruction)}”`
}

const CONFIDENCE = ['challenge', 'review']

// Run-wide invocations so far: the highest round a receipted pass names.
function stageInvocations(run, stage) {
  const pattern = new RegExp(`^${stage}-r([1-9][0-9]*)-`)
  const rounds = (run.receipts ?? []).filter((r) => r?.kind === 'pass').map((r) => pattern.exec(r.file ?? '')).filter(Boolean).map((m) => Number(m[1]))
  for (const failure of run.slot_failures ?? []) if (failure.stage === stage) rounds.push(failure.round)
  return Math.max(0, ...rounds)
}

// Epoch boundaries from the recorded stage_transitions[].epoch fields: each
// epoch's first run-wide round and, past epoch 1, the directive that opened it.
function stageEpochs(run, stage) {
  const epochs = []
  for (const [index, transition] of run.stage_transitions.entries()) {
    if (transition.stage !== stage || !transition.epoch || epochs.some((e) => e.number === transition.epoch.number)) continue
    const opener = transition.epoch.number > 1
      ? [...(run.directives ?? [])].reverse().find((d) => d.to_stage === stage && d.transition_index < index) ?? null
      : null
    epochs.push({ number: transition.epoch.number, first: transition.epoch.invocations - transition.epoch.round + 2, opener })
  }
  return epochs
}

function epochText(run, stage) {
  const epochs = stageEpochs(run, stage)
  if (epochs.length === 0) return null
  const total = stageInvocations(run, stage)
  const spans = epochs.map((epoch, index) => {
    const last = index + 1 < epochs.length ? epochs[index + 1].first - 1 : total
    const span = last >= epoch.first ? (last === epoch.first ? `round ${epoch.first}` : `rounds ${epoch.first}–${last}`) : `from round ${epoch.first}`
    return `epoch ${epoch.number} (${span}${epoch.opener ? `, opened by directive #${epoch.opener.seq}` : ''})`
  })
  return `${stage}: ${spans.join(' · ')} · ${total} invocation${total === 1 ? '' : 's'} total`
}

function renderDirectives(record) {
  if (!record.run) fail('directives requires run.json in the record directory')
  const directives = record.run.directives ?? []
  const lines = ['## Human directives', '']
  if (directives.length === 0) lines.push('None.')
  else for (const directive of directives) lines.push(`- ${directiveLine(directive)}`)
  const epochs = CONFIDENCE.map((stage) => epochText(record.run, stage)).filter(Boolean)
  if (epochs.length > 0) {
    lines.push('', '**Epochs:**', '')
    for (const text of epochs) lines.push(`- ${text}`)
  }
  return lines.join('\n')
}

const STAGE_GLYPH = glyphsById('stages')

function renderStageLedger(record) {
  if (!record.run) fail('stage-ledger requires run.json in the record directory')
  const run = record.run
  const { state, errors } = replayDirectives(run)
  if (errors.length > 0) fail(`run.json: ${errors[0]}`)
  const open = run.stage_transitions.at(-1)
  const stageParts = [`${STAGE_GLYPH[open.stage] ? `${STAGE_GLYPH[open.stage]} ` : ''}${open.stage}`]
  if (CONFIDENCE.includes(open.stage) && open.epoch) {
    const total = stageInvocations(run, open.stage)
    const start = open.epoch.invocations - open.epoch.round + 1
    const cap = record.policy?.rounds?.[open.stage]
    const ceiling = Number.isInteger(cap) ? authorizedCeiling(run, open.stage, cap) : undefined
    const denominator = ceiling === undefined ? '' : `/${cap}${ceiling > cap ? ` (authorized to ${ceiling})` : ''}`
    stageParts.push(`**epoch ${open.epoch.number} · round ${Math.max(total - start, 0)}** · invocation ${total}${denominator}`)
  }
  const ended = state.ended.get(open.stage)
  if (ended) stageParts.push(`ended by directive #${ended.seq}`)
  const lines = ['| 📍 Ledger | |', '|---|---|', `| **Stage** | ${stageParts.join(' · ')} |`]
  for (const line of authorizedRoundLines(record)) lines.push(`| **Round** | ${line} |`)
  for (const directive of run.directives ?? []) lines.push(`| **Directive** | ${directiveLine(directive)} |`)
  let next
  if (run.outcome !== null) next = `run ended (${run.outcome})`
  else if (state.cancelled) next = `close --outcome abandoned (directive #${state.cancelled.seq} cancelled the workflow)`
  else if (state.pending) next = `${state.pending.to_stage} (directive #${state.pending.seq} destination)`
  else next = 'default flow — no pending directive'
  const endedStages = [...state.ended.keys()]
  if (endedStages.length > 0 && !state.cancelled) next += `; never re-enter ${endedStages.join(', ')} without a newer directive`
  lines.push(`| **Next** | ${next} |`)
  return lines.join('\n')
}

function renderBlockerComment(record, options = {}) {
  if (!record.run) fail('blocker-comment requires run.json in the record directory')
  // --head must be the caller's actual current HEAD, never inferred from
  // adjudication order: after the final permitted cycle finds an issue, the
  // resulting fix moves the head PAST the last round any adjudication
  // document ever reviewed, so "most recent reviewed_head" would silently
  // name a stale, already-superseded commit instead of the new unreviewed
  // one the blocker must name (renderer/spec.md "Blocker reports bind to
  // unresolved state": "A head change SHALL invalidate a blocker ...
  // projection that claims a prior head").
  if (!options.head) fail('blocker-comment requires --head <sha> (the caller\'s current HEAD, never inferred)')
  const lastTransition = record.run.stage_transitions[record.run.stage_transitions.length - 1]
  // renderer/spec.md: "Blocker projections SHALL identify the affected
  // head, stage, outcome, unresolved conditions or findings, spent limits,
  // and the attributable next action" — outcome and the spent limit are
  // required inputs, not a graceful degradation: an outcome silently
  // defaulting to "unknown", or a Spent line silently omitted, is exactly
  // the incomplete, still-authoritative-looking report the SHALL exists to
  // prevent.
  if (!record.verdict) fail('blocker-comment requires verdict.json (or --verdict) in the record directory')
  const verdict = record.verdict
  // validateVerdictShape (loadRecord, or main() for a --verdict override)
  // already guarantees a non-empty verdict.outcome whenever record.verdict
  // is set at all, so there is no separate "present but empty" case to
  // guard here — only "absent entirely", handled above.
  if (!record.policy || record.policy.rounds?.[lastTransition.stage] === undefined) {
    fail(`blocker-comment requires policy.json's rounds.${lastTransition.stage} cap (or --policy) to report the spent limit`)
  }
  if (!Number.isInteger(verdict.rounds_counted)) {
    fail('blocker-comment requires verdict.rounds_counted to report the spent limit')
  }
  const outcome = neutralizeMarkers(verdict.outcome)
  const reason = neutralizeMarkers(verdict.reason || lastTransition.exit || 'unresolved')
  const incompleteScope = incompleteBlockerScope(record, 'blocker-comment')
  const unadjudicatedFindings = []
  const rows = buildFindingIndex(record, {
    allowUnadjudicatedStage: incompleteScope?.stage,
    allowUnadjudicatedRound: incompleteScope?.round,
    expectedHead: options.head,
    unadjudicatedFindingIds: incompleteScope?.findingIds,
    unadjudicatedFindings
  })
  const settlements = buildSettlementIndex(record.run)
  // A capped confidence verdict with findings_remain means the final
  // reviewed round's P0/P1 entries are still gating even when their chosen
  // remedy is fix/delete/restructure. Those dispositions describe what the
  // implementer tried; without another permitted review round they are not
  // verification that the finding is gone. Keep older superseded P0/P1s out
  // by selecting only the latest adjudicated round for the blocked stage.
  const confidenceFindingsRemain =
    (lastTransition.stage === 'challenge' || lastTransition.stage === 'review') &&
    verdict.outcome === 'capped' &&
    verdict.reason === 'findings_remain'
  const blockedStageRows = rows.filter((row) => row.stage === lastTransition.stage)
  const finalBlockedRound =
    blockedStageRows.length > 0 ? Math.max(...blockedStageRows.map((row) => row.round)) : null
  const carried = carriedIndex(record.run)
  requireCarriedSources(rows, carried)
  const unresolved = rows.filter((row) => {
    const deferredAndUnsettled = isUnsettled(row.entry, carried, settlements)
    const finalRoundGating =
      confidenceFindingsRemain &&
      row.stage === lastTransition.stage &&
      row.round === finalBlockedRound &&
      (row.entry.adjudicated_priority === 'P0' || row.entry.adjudicated_priority === 'P1')
    return deferredAndUnsettled || finalRoundGating
  })
  // Carried partial-round findings stay unresolved until settled, too.
  unresolved.push(...partialCarriedRows(record).filter((row) => !settlements.has(row.entry.finding_id)))
  const lines = [`## Blocker: ${lastTransition.stage} ${outcome} (${reason})`, '']
  lines.push(`- Head: \`${options.head}\``)
  lines.push(`- Stage: ${lastTransition.stage}`)
  lines.push(`- Outcome: \`${outcome}\` (\`${reason}\`)`)
  // "Spent" names the BLOCKED stage's own round count against its cap — the
  // verdict's rounds_counted is the exit script's authoritative count for
  // that one stage; record.policy.rounds only supplies the matching cap.
  // Both are validated required above, so this always renders now.
  const spentCap = record.policy.rounds[lastTransition.stage]
  const spentRound = incompleteScope?.round ?? verdict.rounds_counted
  const spentAuthorized = isAuthorizedOverCap(record.run, lastTransition.stage, spentRound, spentCap) ? ' (authorized)' : ''
  lines.push(`- Spent: ${lastTransition.stage} ${verdict.rounds_counted}/${spentCap}${spentAuthorized}${incompleteScope && spentAuthorized ? ` · incomplete round ${spentRound}` : ''}`)
  lines.push('- Unresolved:')
  if (unresolved.length === 0 && unadjudicatedFindings.length === 0) {
    lines.push('  - None.')
  } else {
    for (const row of unresolved.sort(compareRows)) {
      lines.push(
        `  - ${row.entry.finding_id} — ${location(row)} — ${neutralizeMarkers(summary(row))}${row.partial ? priorityText(row) : ` (${row.entry.adjudicated_priority}, ${row.entry.disposition})`}`
      )
    }
    for (const partial of unadjudicatedFindings.sort((a, b) => a.id.localeCompare(b.id))) {
      const finding = partial.finding
      const loc = neutralizeMarkers(finding.path ? `${finding.path}${finding.line ? `:${finding.line}` : ''}` : partial.id)
      lines.push(
        `  - ${partial.id} — ${loc} — ${neutralizeMarkers(finding.evidence)} (${finding.priority}, unadjudicated partial-round evidence)`
      )
    }
  }
  const nextAction = Number.isInteger(verdict.next_round) ? `dispatch round ${verdict.next_round}` : 'escalate to a human'
  lines.push(`- Next action: ${nextAction}`)
  return lines.join('\n')
}

// A configured finder can return a valid pass before another slot exhausts
// its fallback chain. That logical round is incomplete, so its raw findings
// deliberately have no adjudication and never enter verified_findings. Only
// the terminal blocker projection may carry those partial findings forward;
// every other projection retains the ordinary fail-closed orphan check.
function incompleteBlockerScope(record, command) {
  if (command !== 'blocker-comment') return null
  const verdict = record.verdict
  if (!verdict || verdict.outcome !== 'capped') return null
  if (verdict.reason !== 'finder_unavailable' && verdict.reason !== 'breadth_exhausted') return null
  if (verdict.stage !== 'challenge' && verdict.stage !== 'review') return null
  if (!(Number.isInteger(verdict.incomplete_round) && verdict.incomplete_round >= 1)) return null
  if (!Array.isArray(verdict.partial_findings)) return null
  return { stage: verdict.stage, round: verdict.incomplete_round, findingIds: new Set(verdict.partial_findings) }
}

// Only a finding whose source_id is named in ITS OWN pass's
// unanswered_thread_roots is an open inline thread still owed a reply: the
// integrator schema's source_id is the GitHub-native id of "an inline review
// comment id, a review id, [or] a locally-minted CI-failure marker"
// (ai/schemas/README.md) — most of those are not a thread at all, and even
// a genuine thread may already carry its reply. Emitting a plan entry for
// any of those would attempt an invalid API reply or duplicate an existing
// one.
//
// passes/ is optional for every OTHER projection — a finding with no
// matching pass still renders, just with reduced fidelity. That degradation
// is wrong here specifically: without the pass, this renderer cannot tell
// "already answered" from "not a thread at all" from "genuinely still
// open," so an integration-stage finding with no matching pass is an
// indeterminate error, never a silent omission — an empty entries[] must
// mean "confirmed nothing to reply to," not "we couldn't tell."
// "Still open" is a property of the CURRENT integration snapshot, not of
// whichever pass first reported a given finding: a finding from an earlier
// integration round whose thread was answered by a later round would
// otherwise be judged against its own originating pass's now-stale
// unanswered_thread_roots forever (risking a duplicate reply), since a
// finding_id is reported by exactly one pass file by construction
// (buildFindingIndex's own duplicate-id check) and never re-reported once
// its thread is settled.
function currentUnansweredThreadRoots(record) {
  // "Latest by round" must first be scoped to THIS run — validateCrossDocument
  // Consistency (already run by the time this executes) guarantees every
  // supplied adjudication document agrees on one run_id, so that id (or
  // run.json's, when supplied) is the one reference to filter against.
  // Without this, a schema-valid integrator pass from an unrelated run (no
  // adjudicated findings of its own, so none of the per-row checks ever
  // examine it) could still win "latest" by round number alone and silently
  // report every genuinely open thread in the active run as answered.
  const referenceRunId = record.run ? record.run.run_id : record.adjudications[0]?.doc.run_id
  let latest = null
  for (const { envelope } of record.passes) {
    if (envelope.role !== 'integrator') continue
    if (referenceRunId !== undefined && envelope.run.run_id !== referenceRunId) continue
    if (!latest || envelope.payload.integration_round > latest.payload.integration_round) {
      latest = envelope
    }
  }
  return latest ? new Set(latest.payload.unanswered_thread_roots || []) : new Set()
}

function renderThreadReplyPlan(record) {
  const integrationRows = buildFindingIndex(record).filter((row) => row.stage === 'integration')
  for (const row of integrationRows) {
    if (!row.pass) {
      fail(
        `${row.entry.finding_id}: no matching integrator pass supplied — cannot determine whether its thread is still unanswered`
      )
    }
  }
  const currentRoots = currentUnansweredThreadRoots(record)
  const rows = integrationRows.filter((row) => currentRoots.has(row.pass.finding.source_id))
  const entries = rows
    .sort(compareRows)
    .map((row) => {
      const { entry } = row
      const verb = REPLY_VERB[entry.disposition]
      if (!verb) fail(`${entry.finding_id}: unknown disposition ${entry.disposition} for a reply plan`)
      return {
        finding_id: entry.finding_id,
        root_comment_id: row.pass.finding.source_id,
        reply_text: `${verb}: ${entry.reason}`,
        // Carried alongside root_comment_id/reply_text so a consumer can
        // verify this entry's semantic equivalence with the ledger and
        // PR-body projections, and so a head change invalidates a stale
        // plan instead of it being replayed against different code
        // (renderer/spec.md "Multi-surface dispositions remain equivalent").
        head: row.reviewed_head,
        adjudicated_priority: entry.adjudicated_priority,
        classification: classification(row),
        evidence: summary(row),
        action: `${entry.disposition} — ${entry.reason}`
      }
    })
  return JSON.stringify({ schema: 'dev-flow-render.thread-reply-plan.v1', entries }, null, 2)
}

function renderReadinessInput(record, options = {}) {
  if (!record.run) fail('readiness-input requires run.json in the record directory')
  // Same reasoning as renderBlockerComment: the readiness gate evaluates
  // against the CURRENT head, which a fix push can move past every
  // adjudication document this record set has ever seen.
  if (!options.head) fail('readiness-input requires --head <sha> (the caller\'s current HEAD, never inferred)')
  const settlements = buildSettlementIndex(record.run)
  const carried = carriedIndex(record.run)
  const rows = deferredRows(record, carried)
  const settled = []
  const unsettled = []
  for (const row of rows.sort(compareRows)) {
    const settlement = settlements.get(row.entry.finding_id)
    // Additive: the directive that carried this finding, when one did.
    const carriedBy = carried.has(row.entry.finding_id) ? { carried_by: carried.get(row.entry.finding_id).directive.seq } : {}
    if (settlement) {
      settled.push({
        finding_id: row.entry.finding_id,
        disposition: settlement.disposition,
        reference: settlement.reference,
        settled_at: settlement.settled_at,
        ...carriedBy
      })
    } else {
      unsettled.push({
        finding_id: row.entry.finding_id,
        // A partial-round carry was never adjudicated: its finder's priority,
        // named as such, never an adjudicated one (harmon-devkit#1008).
        ...(row.partial ? { reported_priority: row.carry.reported_priority } : { adjudicated_priority: row.entry.adjudicated_priority }),
        stage: row.stage,
        round: row.round,
        ...carriedBy
      })
    }
  }
  return JSON.stringify(
    {
      schema: 'dev-flow-render.readiness-input.v1',
      run_id: record.run.run_id,
      head: options.head,
      deferred_findings: { settled, unsettled }
    },
    null,
    2
  )
}

// specs/dev-flow-v2/specs/evidence/spec.md § "Evidence is scanned and safely
// redacted": every free-text evidence projection SHALL pass the repository's
// secret scanner before posting, replacing any detected span with a stable
// placeholder and rule ID. This is a SHALL, not best-effort, so a scanner
// that cannot run is a hard failure here — never a silent skip, which would
// let an environment without gitleaks quietly publish unscanned evidence.
// Always scan the whole rendered text, even for pre-scanned attribution: every
// projection's output ultimately becomes something that can be posted to
// GitHub, and scanning the complete text is simpler and cannot miss a field
// by omission the way scattering calls across individual interpolations can.
function secretScanAndRedact(text) {
  if (!text) return text
  let raw
  try {
    raw = execFileSync(
      'gitleaks',
      ['detect', '--pipe', '--no-banner', '--exit-code', '0', '--report-format', 'json', '--report-path', '-'],
      { input: text, encoding: 'utf8' }
    )
  } catch (error) {
    const stderr = error.stderr ? error.stderr.toString() : error.message
    fail(`secret scan failed (gitleaks): ${stderr}`)
  }
  let findings
  try {
    findings = JSON.parse(raw)
  } catch {
    fail(`secret scan produced unparseable output: ${raw.slice(0, 200)}`)
  }
  let redacted = text
  for (const finding of findings) {
    redacted = redacted.split(finding.Secret).join(`[REDACTED:${finding.RuleID}]`)
  }
  return redacted
}

function render(command, record, options) {
  switch (command) {
    case 'deferred-findings':
      return renderDeferredFindings(record)
    case 'adjudication-record':
      return renderAdjudicationRecord(record)
    case 'round-table':
      return renderRoundTable(record, options)
    case 'policy-disclosure':
      return renderPolicyDisclosure(record)
    case 'blocker-comment':
      return renderBlockerComment(record, options)
    case 'thread-reply-plan':
      return renderThreadReplyPlan(record)
    case 'readiness-input':
      return renderReadinessInput(record, options)
    case 'directives':
      return renderDirectives(record)
    case 'stage-ledger':
      return renderStageLedger(record)
    default:
      throw new Error(`unhandled projection: ${command}`)
  }
}

const SECTION_RENDERERS = {
  'policy-disclosure': renderPolicyDisclosure,
  'deferred-findings': renderDeferredFindings,
  'adjudication-record': renderAdjudicationRecord,
  directives: renderDirectives
}

// ── publish ─────────────────────────────────────────────────────────────

function sha256(text) {
  return crypto.createHash('sha256').update(text, 'utf8').digest('hex')
}

function gh(args, input) {
  try {
    return execFileSync('gh', args, { input, encoding: 'utf8' })
  } catch (error) {
    const stderr = error.stderr ? error.stderr.toString() : error.message
    throw new Error(`gh ${args.join(' ')} failed: ${stderr}`)
  }
}

function reservationPath(recordDir) {
  return path.join(recordDir, '.publish-state.json')
}

function writeReservation(recordDir, state) {
  fs.writeFileSync(reservationPath(recordDir), JSON.stringify(state, null, 2))
}

// Finish only the matching reservation, including on a no-op retry. A repair
// can verify a different fingerprint after merging against a fresh read, so
// the completion carries the digest we just verified. Keep the reservation in
// place until the completion is visible, in case the caller died in the edit.
function completeReservation(options, runId, fingerprint) {
  const p = reservationPath(options.record)
  let stored
  try {
    stored = JSON.parse(fs.readFileSync(p, 'utf8'))
  } catch (error) {
    if (error.code === 'ENOENT') return
    fail(`${p}: reservation file exists but could not be read as JSON (${error.message})`)
  }
  const sameSections =
    Array.isArray(stored.sections) &&
    stored.sections.length === options.sections.length &&
    options.sections.every((section) => stored.sections.includes(section))
  const sameTarget = stored.repo === options.repo && stored.pr === options.pr && stored.head === options.head && sameSections
  const legacy = stored.run_id === undefined && stored.reservation_id === undefined
  const sameReservation = stored.run_id === runId && stored.reservation_id === options.reservationId
  if (!sameTarget || !(sameReservation || legacy)) return
  const completion = path.join(options.record, '.publish-completion.json')
  const candidate = `${completion}.tmp.${process.pid}`
  fs.writeFileSync(candidate, JSON.stringify({ ...stored, run_id: runId, reservation_id: options.reservationId, body_fingerprint: fingerprint }, null, 2))
  fs.renameSync(candidate, completion)
  fs.rmSync(p, { force: true })
}

function blockerResult(reason, detail, extra = {}) {
  return { status: 'blocker', reason, detail, ...extra }
}

function lockPath(recordDir) {
  return path.join(recordDir, '.publish-lock')
}

// publish: see the module doc comment's "Publish algorithm". Acquires an
// exclusive, record-directory-scoped lock first: `gh pr edit` has no
// compare-and-swap, so two publish() calls racing the same PR can each read
// the same original body, write independently, and each verify their OWN
// write before the other's lands — both report success while the
// last-writer body silently drops the first. A same-record-directory lock
// closes the most likely real trigger (an accidental double-invocation, a
// caller retrying while a prior attempt is still in flight); it does not —
// and cannot, from one process alone — close two publish calls against
// DIFFERENT record directories racing the SAME PR, which stays the same
// disclosed GitHub read-modify-write limitation as a concurrent human edit.
// A lock left behind by a crashed process is a stale-lock recovery: remove
// it and retry, the same operational shape as any other file-based recovery
// state in this family.
function publish(record, options) {
  const lock = lockPath(options.record)
  try {
    fs.writeFileSync(lock, String(process.pid), { flag: 'wx' })
  } catch (error) {
    if (error.code === 'EEXIST') {
      return blockerResult(
        'concurrent-publish',
        `another publish is already in flight for this record directory (${lock}); if left behind by a crashed process, remove it and retry`
      )
    }
    throw error
  }
  // A section renderer can call fail() on malformed record data (e.g. a
  // deferred finding with no matching pass) while this lock is held, and
  // fail() terminates via process.exit(), which skips the finally below
  // entirely — Node runs no pending finally block on that path. The 'exit'
  // event is the one hook Node guarantees fires (synchronously) on every
  // exit, explicit or not, so the lock is released there too. On a NORMAL
  // return this handler stays registered until main() later calls
  // process.exit() to set the CLI's own exit code — during that window a
  // second publisher can legitimately acquire the now-vacant lock path, so
  // an unconditional removal here would delete a successor's active lock
  // (opening the same race a third publisher could then win). Reading the
  // lock file back and removing it only when it still names THIS process
  // makes the cleanup self-verifying regardless of which path fires it.
  process.on('exit', () => {
    try {
      if (fs.readFileSync(lock, 'utf8') === String(process.pid)) fs.rmSync(lock, { force: true })
    } catch {
      // Already removed (the normal finally-based path) or unreadable —
      // nothing of ours left to clean up either way.
    }
  })
  try {
    return publishLocked(record, options)
  } finally {
    fs.rmSync(lock, { force: true })
  }
}

function publishLocked(record, options) {
  // A schema-valid but wrong PR: the caller's --pr/--repo happen to name a
  // draft at the expected head, but run.json's own pr identifies a
  // DIFFERENT PR entirely (a stale terminal, a copy-pasted number, a
  // stacked/cross-repo mistake). headRefOid/isDraft alone cannot catch
  // this — only the run record knows which PR this run's adjudications
  // actually belong to.
  if (record.run && record.run.pr) {
    if (record.run.pr.number !== options.pr) {
      return blockerResult(
        'pr-mismatch',
        `run.json names PR #${record.run.pr.number}, but publish was invoked for PR #${options.pr}`
      )
    }
    const urlMatch = /^https:\/\/github\.com\/([^/]+\/[^/]+)\/pull\/(\d+)$/.exec(record.run.pr.url)
    // An unparseable or unexpected-host URL must BLOCK, not silently skip
    // the check it was meant to feed: the same repo/number can otherwise
    // collide across a fork, and a malformed URL disabling the very safety
    // check that exists to catch this is worse than not having the check.
    if (!urlMatch) {
      return blockerResult('pr-mismatch', `run.json's PR URL is not a recognized github.com pull URL: ${record.run.pr.url}`)
    }
    if (urlMatch[1] !== options.repo) {
      return blockerResult(
        'pr-mismatch',
        `run.json's PR URL names repo ${urlMatch[1]}, but publish was invoked for --repo ${options.repo}`
      )
    }
    // The URL's own trailing number is a second, independent encoding of the
    // same PR — checking only options.pr against record.run.pr.number (above)
    // would silently accept a run.json where those two fields already
    // disagree with each other (a copy-pasted number, a stale terminal).
    if (Number(urlMatch[2]) !== record.run.pr.number) {
      return blockerResult(
        'pr-mismatch',
        `run.json's PR URL names #${urlMatch[2]}, but run.json.pr.number is ${record.run.pr.number}`
      )
    }
  }

  const sections = {}
  for (const section of options.sections) {
    sections[section] = secretScanAndRedact(SECTION_RENDERERS[section](record))
  }

  const maxAttempts = options.maxRetries + 1
  const runId = record.run?.run_id ?? null
  // wroteAny answers "did this call change the PR body at all" — distinct
  // from a single attempt's own no-op/wrote classification. A write in
  // attempt 1 followed by a attempt-2 fresh read that finds nothing further
  // to change (its own content already landed, a concurrent addition
  // preserved alongside it) still changed the PR body overall; only a call
  // whose every attempt was a no-op never did.
  let wroteAny = false
  try {
    for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
      const view = JSON.parse(
        gh(['pr', 'view', String(options.pr), '--repo', options.repo, '--json', 'number,url,headRefOid,isDraft,body,state'])
      )
      if (view.headRefOid !== options.head) {
        return blockerResult('head-mismatch', `PR head is ${view.headRefOid}, expected ${options.head}`, { pr: options.pr })
      }
      // isDraft alone is not "open and in progress": a closed PR can still
      // report isDraft: true (closed without ever being marked ready), so
      // checking only draft state would let this edit a closed PR's body.
      if (view.state !== 'OPEN') {
        return blockerResult('not-open', `PR #${options.pr} is ${view.state}, not OPEN`, { pr: options.pr })
      }
      if (!view.isDraft) {
        return blockerResult('not-draft', `PR #${options.pr} is not a draft`, { pr: options.pr })
      }

      let intendedBody
      try {
        intendedBody = mergeSections(view.body, sections)
      } catch (error) {
        return blockerResult('malformed-markers', error.message, { pr: options.pr })
      }
      const intendedFingerprint = sha256(intendedBody)

      if (intendedBody === view.body) {
        completeReservation(options, runId, intendedFingerprint)
        return { status: 'published', pr: options.pr, head: options.head, sections: options.sections, fingerprint: intendedFingerprint, attempts: attempt, changed: wroteAny }
      }

      writeReservation(options.record, {
        run_id: runId,
        reservation_id: options.reservationId,
        head: options.head,
        pr: options.pr,
        repo: options.repo,
        sections: options.sections,
        intended_fingerprint: intendedFingerprint,
        attempt
      })

      gh(['pr', 'edit', String(options.pr), '--repo', options.repo, '--body-file', '-'], intendedBody)
      wroteAny = true

      const reread = JSON.parse(
        gh(['pr', 'view', String(options.pr), '--repo', options.repo, '--json', 'headRefOid,isDraft,body,state'])
      )
      if (reread.headRefOid !== options.head) {
        return blockerResult('head-changed-during-publish', `PR head moved to ${reread.headRefOid} mid-write`, { pr: options.pr })
      }
      if (reread.state !== 'OPEN') {
        return blockerResult('closed-during-publish', `PR #${options.pr} left OPEN state during the write (now ${reread.state})`, {
          pr: options.pr
        })
      }
      if (!reread.isDraft) {
        // A known external actor (AGENTS.md's Codex-connector signature) can
        // promote a draft outside this transaction; the write already
        // landed, but reporting success would tell the caller a routine
        // publish where actually the PR just left draft mid-write.
        return blockerResult('promoted-during-publish', `PR #${options.pr} left draft state during the write`, {
          pr: options.pr
        })
      }
      const actualFingerprint = sha256(reread.body)
      if (actualFingerprint === intendedFingerprint) {
        completeReservation(options, runId, actualFingerprint)
        return { status: 'published', pr: options.pr, head: options.head, sections: options.sections, fingerprint: actualFingerprint, attempts: attempt, changed: true }
      }
      // Mismatch: a concurrent edit landed in the write window. Loop for a
      // fresh read and repair, bounded by maxAttempts.
    }
  } catch (error) {
    // A failed gh call (network, auth, rate limit) is indeterminate, not a
    // defaultable success or a silent crash: retain the reservation (if one
    // was written) so a retry can resume, and report why.
    return blockerResult('gh-failed', error.message, { pr: options.pr })
  }

  return blockerResult('retry-exhausted', `no matching write after ${maxAttempts} attempts`, {
    pr: options.pr,
    attempts: maxAttempts
  })
}

// ── main ────────────────────────────────────────────────────────────────

function checkPrBody(body) {
  const beginMarker = '<!-- dev-flow:begin:policy-disclosure -->'
  const endMarker = '<!-- dev-flow:end:policy-disclosure -->'
  const policyLineRe =
    /^rigor:\s*`([^`]*)`\s*\(`([^`]*)`\)\s*→\s*challenge ≤(\d+), review ≤(\d+), integration (\d+)(?: \(\+(\d+) exempt\))?, remediation (\d+), min_rounds (\d+)\s*$/
  if (typeof body !== 'string' || !body.includes(beginMarker)) {
    fail('the PR body carries no dev-flow policy-disclosure section')
  }
  if (body.indexOf(beginMarker) !== body.lastIndexOf(beginMarker)) {
    fail('the PR body carries more than one policy-disclosure section')
  }
  const start = body.indexOf(beginMarker) + beginMarker.length
  const end = body.indexOf(endMarker, start)
  if (end === -1) {
    fail('the PR body policy-disclosure section is not closed by its end marker')
  }
  const lines = body
    .slice(start, end)
    .replace(/\r/g, '')
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line.length > 0)
  if (lines.length === 0 || !policyLineRe.test(lines[0])) {
    fail('the PR body policy-disclosure section does not open with a parseable rigor line')
  }
}

async function readStdin() {
  const chunks = []
  for await (const chunk of process.stdin) {
    chunks.push(typeof chunk === 'string' ? Buffer.from(chunk) : chunk)
  }
  return Buffer.concat(chunks).toString('utf8')
}

async function main(argv) {
  const options = parseArgs(argv)
  if (options.command === 'check-pr-body') {
    let body
    try {
      body = options.file ? fs.readFileSync(options.file, 'utf8') : await readStdin()
    } catch (error) {
      fail(`cannot read PR body: ${error.message}`)
    }
    checkPrBody(body)
    return
  }
  const schemasDir = options.schemasDir || process.env.RESULT_SCHEMAS_DIR || DEFAULT_SCHEMAS_DIR
  const record = loadRecord(options.record, schemasDir)
  if (options.verdictFile) {
    record.verdict = loadJson(options.verdictFile)
    validateVerdictShape(record.verdict, options.verdictFile)
  }
  if (options.policyFile) {
    record.policy = loadJson(options.policyFile)
    validatePolicyShape(record.policy, options.policyFile)
  }
  // Cross-document checks apply once to the EFFECTIVE record, after any
  // explicit override replaces the directory copy. Incomplete-round raw
  // findings are accepted only for their terminal blocker projection; all
  // other projections continue to reject an unadjudicated pass finding.
  const incompleteScope = incompleteBlockerScope(record, options.command)
  validateCrossDocumentConsistency(record, {
    allowUnadjudicatedStage: incompleteScope?.stage,
    allowUnadjudicatedRound: incompleteScope?.round,
    expectedHead: options.head,
    unadjudicatedFindingIds: incompleteScope?.findingIds
  })

  if (options.command === 'publish') {
    const result = publish(record, options)
    const output = JSON.stringify(result, null, 2)
    if (options.out) fs.writeFileSync(options.out, `${output}\n`)
    else console.log(output)
    process.exit(result.status === 'published' ? 0 : 1)
  }

  const rendered = render(options.command, record, options)
  // readiness-input is the one projection never posted anywhere — the
  // readiness gate's own shell/jq logic is its only consumer — and it is
  // pure structured data (finding ids, dispositions, references, an ISO
  // timestamp), never free text a reviewer or contributor wrote, so the
  // evidence-scanning spec's own rationale ("something that can be posted to
  // GitHub") does not apply to it. Scanning it anyway bought nothing but an
  // external `gitleaks` dependency on the readiness gate's hot path (review
  // round 3 gauntlet review, harmon-devkit#639).
  const output = options.command === 'readiness-input' ? rendered : secretScanAndRedact(rendered)
  if (options.out) fs.writeFileSync(options.out, `${output}\n`)
  else console.log(output)
}

main(process.argv.slice(2))
