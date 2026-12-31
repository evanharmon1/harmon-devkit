#!/usr/bin/env bash
# ai/skills/universal/dev-flow-support/assets/test-result-schemas.sh — schema-check the dev-flow-v2 brief/result/record fixture
# corpus (ai/schemas/fixtures/) and exercise the receipt-validation semantic
# checks ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs layers on top of raw schema
# validation.
#
# Fixture corpus conventions (see ai/schemas/README.md):
#   ai/schemas/fixtures/<schema-dir>/valid/*.json     — must validate (exit 0)
#   ai/schemas/fixtures/<schema-dir>/invalid/*.json   — must be rejected
#   ai/schemas/fixtures/<schema-dir>/invalid/*.reason — sibling plain-text
#     file (one line) naming a substring the validator's rejection MUST
#     contain, so "rejected" is checked for the expected reason, not just
#     rejected at all. Every invalid fixture requires one.
#   The stage-outcome directory instead uses multiple nonblank lines: every
#     validator FAIL line must contain a fragment, and every fragment must
#     appear in a FAIL line (see ai/schemas/README.md).
set -euo pipefail

repo="$(git rev-parse --show-toplevel)"
cd "$repo"

validator="ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs"
schemas_dir="ai/schemas"
fixtures_dir="ai/schemas/fixtures"

test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT

# Receipt waivers must be governed by the same complete projection a run
# retains. Generate test variants through the production resolver so a partial
# fixture cannot accidentally imply review-off.
resolve_receipt_policy() {
    local destination="$1" integration="$2" trigger="${3:-after-ci}" source="$test_tmp/receipt-policy.toml"
    sed -E "s/^[[:space:]]*integration[[:space:]]*=[[:space:]]*[0-9]+/integration = $integration/;s/^[[:space:]]*review_trigger[[:space:]]*=[[:space:]]*\"after-ci\"/review_trigger = \"$trigger\"/" \
        .devflow.toml >"$source"
    node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$source" --registry agent-registry.json \
        --taskfile-dir . --json >"$destination"
}

# Replace this repo's [stage.integration] reviewer declaration (the per-reviewer
# `finder = [ ... ]` table, or a legacy `finders = [...]` line) with the given
# text, so each variant states exactly the configured finders it models.
integration_finders_variant() {
    REPLACEMENT="$1" awk '
        /^\[stage\.integration\]$/ { in_int = 1; print; print ENVIRON["REPLACEMENT"]; next }
        in_int && /^\[/ { in_int = 0 }
        in_int && /^finder = \[$/ { skipping = 1; next }
        skipping { if ($0 == "]") skipping = 0; next }
        in_int && /^finders[[:space:]]*=/ { next }
        { print }
    ' .devflow.toml
}

# Produce each policy variant with the production resolver.  The receipt
# boundary must consume the same resolved finder entries as the integrator and
# readiness gate, rather than a hand-built approximation of their output.
resolve_receipt_policy_variant() {
    local destination="$1" integration="$2" variant="$3"
    local source="$test_tmp/receipt-policy-${variant}.toml"
    case "$variant" in
    gates-false)
        integration_finders_variant 'finder = [{ id = "codex-cloud", gates = false, budget = 1 }]' >"$source"
        ;;
    budget-zero)
        integration_finders_variant 'finder = [{ id = "codex-cloud", budget = 0 }]' >"$source"
        ;;
    explicit-required)
        integration_finders_variant 'finder = [{ id = "codex-cloud", gates = true, budget = 1 }]' >"$source"
        ;;
    selected-codex)
        integration_finders_variant 'finders = ["coderabbit-cloud"]' >"$source"
        ;;
    *) fail "unknown receipt policy variant $variant" ;;
    esac
    sed -E "s/^[[:space:]]*integration[[:space:]]*=[[:space:]]*[0-9]+/integration = $integration/" "$source" >"$source.resolved"
    node ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs resolve --policy "$source.resolved" --registry agent-registry.json \
        --taskfile-dir . --json >"$destination"
}

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

command -v node >/dev/null 2>&1 || fail "node is required to validate the result schemas"
[ -f "$validator" ] || fail "missing required asset: $validator"

# The native-composition check that used to run from here now has its own root
# target, `task test:result-schema-composition` (harmon-devkit#974). It belongs
# there rather than here: it validates the AUTHORING schema tree at
# `ai/schemas/`, which exists only in harmon-devkit, so a vendored copy of this
# test could never run it — and reaching a repository-root `scripts/` path from
# inside a vendored asset is exactly the dependency this issue removes.
# `task verify` runs both, in the same `test:schemas` group.

# Briefs are rendered Markdown rather than JSON documents. Exercise their
# dedicated corpus separately so the established result/run fixture walker
# below remains unchanged apart from skipping this non-JSON directory.
brief_fixture_dir="$fixtures_dir/brief.envelope"
brief_valid_count=0
brief_invalid_count=0
[ -f "$brief_fixture_dir/invalid/live-overlap-self.md" ] || fail "missing own-lane overlap regression fixture"
for f in "$brief_fixture_dir"/valid/*.md; do
    [ -f "$f" ] || continue
    brief_valid_count=$((brief_valid_count + 1))
    if ! out="$(node "$validator" brief "$f" 2>&1)"; then
        fail "valid brief fixture rejected: $f -> $out"
    fi
done
for f in "$brief_fixture_dir"/invalid/*.md; do
    [ -f "$f" ] || continue
    reason_file="${f%.md}.reason"
    [ -f "$reason_file" ] || fail "invalid brief fixture $f has no sibling .reason file"
    expected="$(<"$reason_file")"
    [ -n "$expected" ] || fail "$reason_file is empty"
    brief_invalid_count=$((brief_invalid_count + 1))
    if out="$(node "$validator" brief "$f" 2>&1)"; then
        fail "invalid brief fixture accepted: $f"
    fi
    case "$out" in
    *"$expected"*) ;;
    *) fail "$f rejected for the wrong reason — expected substring '$expected', got: $out" ;;
    esac
done
[ "$brief_valid_count" -ge 3 ] || fail "brief corpus requires at least 3 valid fixtures"
[ "$brief_invalid_count" -ge 6 ] || fail "brief corpus requires at least 6 invalid fixtures"
echo "PASS: brief envelope corpus OK ($brief_valid_count valid, $brief_invalid_count invalid)"

# Require the builder's canonical tuple before comparing identity. Incidental
# branch components, dependency references and fenced examples are not labels.
node --input-type=module - "$brief_fixture_dir/valid/minimal.md" "$test_tmp" "$validator" <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
const [file, dir, validator] = process.argv.slice(2)
const template = readFileSync(file, 'utf8')
const match = template.match(/```json\n([^\n]+)\n```/)
function check(name, label, overlap, expected, reason, customize = () => {}, body = template) {
  const facts = JSON.parse(match[1])
  facts.sentinels = { ready: `MERGE-READY-${label}-n`, handoff: `DRAFT-PUBLISHED-${label}-n`, blocked: `BLOCKED-${label}-n`, attempt_nonce: 'n' }
  facts.live_lane_overlaps = overlap
  customize(facts)
  const path = `${dir}/${name}.md`
  writeFileSync(path, body.replace(match[1], JSON.stringify(facts)))
  const result = spawnSync(process.execPath, [validator, 'brief', path], { encoding: 'utf8' })
  assert.equal(result.status, expected, `${name}: ${result.stderr}`)
  if (reason) assert.ok(result.stderr.includes(reason), `${name}: ${result.stderr}`)
}
const other = 'lane `l10` (#2, branch `other`, wave 1) has a disjoint effective fence.'
const self = 'lane `l1` (#2, branch `other`, wave 1) has a disjoint effective fence.'
check('self-string', 'l1', self, 1, 'names its own lane')
check('canonical-other-prefix', 'l1', [other], 0)
for (const [name, entry] of Object.entries({
  capital: self.replace('lane ', 'Lane '),
  nobackticks: self.replace('`l1`', 'l1'),
  bold: self.replace('lane', '**lane**'),
  star: `* ${self}`,
  numbered: `1. ${self}`,
  prose: `Parallel ${self}`,
  bullet: `- ${self}`,
})) check(`noncanonical-${name}`, 'l1', [entry], 1, 'non-canonical lane tuple')
for (const fence of ['```', '~~~~', '````']) {
  check(`fenced-heading-${fence.length}-${fence[0]}`, 'l1', [other], 0, undefined, undefined,
    `${template}\n${fence}markdown\n# Lane brief — l10\n${fence}\n`)
}
check('branch-component', 'api', ['lane `other` (#2, branch `feature/api`, wave 1) has a disjoint effective fence.'], 0)
check('merge-predecessor', '1542', ['lane `other` (#2, branch `feature/other`, wave 1) shares x; #1542 merges before #2.'], 0)
check('own-branch-alias', 'l1', ['lane `alias` (#2, branch `b`, wave 1) has a disjoint effective fence.'], 1, 'names its own lane')
check('own-issue-alias', 'l1', ['lane `alias` (#1, branch `other`, wave 1) has a disjoint effective fence.'], 1, 'names its own lane')
check('missing-identity', 'l1', [], 1, 'cannot derive its own lane identity', (facts) => {
  facts.sentinels = { ready: 'MERGE-READY--n', handoff: 'DRAFT-PUBLISHED--n', blocked: 'BLOCKED--n', attempt_nonce: 'n' }
})
console.log('PASS: canonical lane tuples, identity outside code fences, aliases and missing identity')
NODE

# The deadline cross-check is contextual: it activates only when the rendered
# record_directory exists. Materialize that context without making a fixture
# depend on a repository-local absolute path.
brief_run_dir="$test_tmp/brief-run"
mkdir -p "$brief_run_dir"
printf '%s\n' '{"started_at":"2026-09-13T12:01:00Z"}' >"$brief_run_dir/run.json"
sed "s#/nonexistent/r#$brief_run_dir#" \
    "$brief_fixture_dir/valid/minimal.md" >"$test_tmp/deadline-before-start.md"
if out="$(node "$validator" brief "$test_tmp/deadline-before-start.md" 2>&1)"; then
    fail "brief deadline before run started_at was accepted"
fi
case "$out" in
*'is before run started_at'*) ;;
*) fail "brief deadline cross-check rejected for the wrong reason: $out" ;;
esac
echo "PASS: brief deadline is checked against an existing run record"

# brief.envelope uses rendered Markdown fixtures, so it cannot participate in
# the JSON fixture/reason coverage walker below. Mutate the valid rendered
# fixtures instead: every required property is removed once, and every enum is
# replaced once, then the real brief validator must reject the mutation at the
# expected schema location.
node --input-type=module - "$schemas_dir/brief.envelope.schema.json" \
    "$brief_fixture_dir/valid" "$validator" "$test_tmp/brief-mutations" <<'NODE'
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import path from 'node:path'
import { createHash } from 'node:crypto'
import { canonicalJson } from './ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs'

const [schemaFile, validDir, validator, mutationDir] = process.argv.slice(2)
const beginMarker = '<!-- BEGIN SCHEMA-BOUND ENVELOPE FACTS -->'
const endMarker = '<!-- END SCHEMA-BOUND ENVELOPE FACTS -->'
const schema = JSON.parse(readFileSync(schemaFile, 'utf8'))

function loadFixture(file) {
  const source = readFileSync(file, 'utf8')
  const begin = source.indexOf(beginMarker)
  const blockStart = begin + beginMarker.length
  const openingFence = /^\s*```json\s*\n/.exec(source.slice(blockStart))
  const jsonStart = openingFence ? blockStart + openingFence[0].length : -1
  const closingFence = jsonStart === -1 ? null : /\n```[\t ]*(?=\r?\n|$)/.exec(source.slice(jsonStart))
  const closingFenceEnd = closingFence ? jsonStart + closingFence.index + closingFence[0].length : -1
  const end = closingFenceEnd === -1 ? -1 : source.indexOf(endMarker, closingFenceEnd)
  const block = source.slice(begin + beginMarker.length, end).trim()
  const match = /^```json\s*\n([\s\S]*)\n```$/.exec(block)
  if (begin === -1 || !openingFence || !closingFence || end === -1 || !match) {
    throw new Error(`cannot parse valid brief fixture ${file}`)
  }
  return { source, begin, end, envelope: JSON.parse(match[1]) }
}

function collect(node, currentPath, required, enums) {
  if (node === null || typeof node !== 'object' || Array.isArray(node)) return
  for (const name of node.required ?? []) required.push({ parent: currentPath, name })
  if (Array.isArray(node.enum)) enums.push(currentPath)
  for (const [name, child] of Object.entries(node.properties ?? {})) {
    collect(child, [...currentPath, name], required, enums)
  }
  if (node.items) collect(node.items, [...currentPath, '*'], required, enums)
}

function concretePaths(value, pattern, prefix = []) {
  if (pattern.length === 0) return [prefix]
  const [part, ...rest] = pattern
  if (part === '*') {
    if (!Array.isArray(value)) return []
    return value.flatMap((entry, index) => concretePaths(entry, rest, [...prefix, index]))
  }
  if (value === null || typeof value !== 'object' || !Object.hasOwn(value, part)) return []
  return concretePaths(value[part], rest, [...prefix, part])
}

function valueAt(value, concretePath) {
  return concretePath.reduce((current, part) => current[part], value)
}

function location(concretePath) {
  return concretePath.reduce(
    (result, part) => (typeof part === 'number' ? `${result}[${part}]` : `${result}.${part}`),
    '$brief'
  )
}

function renderMutation(fixture, envelope) {
  const block = `\n\`\`\`json\n${JSON.stringify(envelope)}\n\`\`\`\n`
  return fixture.source.slice(0, fixture.begin + beginMarker.length) + block + fixture.source.slice(fixture.end)
}

const fixtures = readdirSync(validDir)
  .filter((entry) => entry.endsWith('.md'))
  .sort()
  .map((entry) => loadFixture(path.join(validDir, entry)))
const required = []
const enums = []
collect(schema, [], required, enums)
mkdirSync(mutationDir, { recursive: true })

let failures = 0
let caseNumber = 0
function runMutation(kind, pattern, name = null) {
  let selected
  const derivedBody = kind === 'required' && pattern.length === 0 && name === 'body'
  for (const fixture of fixtures) {
    if (derivedBody) {
      selected = { fixture, concrete: [] }
      break
    }
    const targets = concretePaths(fixture.envelope, pattern)
    const concrete = targets.find((candidate) => {
      const value = valueAt(fixture.envelope, candidate)
      return name === null || (value !== null && typeof value === 'object' && Object.hasOwn(value, name))
    })
    if (concrete) {
      selected = { fixture, concrete }
      break
    }
  }
  if (!selected) {
    console.error(`FAIL: no valid brief fixture contains mutation target ${location(pattern)}${name ? `.${name}` : ''}`)
    failures += 1
    return
  }

  const envelope = structuredClone(selected.fixture.envelope)
  const target = valueAt(envelope, selected.concrete)
  const expectedLocation = location(selected.concrete) + (name === null ? '' : `.${name}`)
  const expected =
    derivedBody
      ? '$brief.body: body is absent'
      : kind === 'required'
      ? `${location(selected.concrete)}: missing required property ${name}`
      : `${expectedLocation}: must be one of`
  if (kind === 'required' && !derivedBody) delete target[name]
  else {
    if (!derivedBody) {
      const parent = valueAt(envelope, selected.concrete.slice(0, -1))
      parent[selected.concrete.at(-1)] = '__invalid_enum__'
    }
  }

  const mutationFile = path.join(mutationDir, `${String(++caseNumber).padStart(3, '0')}-${kind}.md`)
  const mutation = derivedBody
    ? selected.fixture.source.slice(
        selected.fixture.begin,
        selected.fixture.end + endMarker.length
      )
    : renderMutation(selected.fixture, envelope)
  writeFileSync(mutationFile, mutation)
  const result = spawnSync(process.execPath, [validator, 'brief', mutationFile], { encoding: 'utf8' })
  const output = `${result.stdout ?? ''}${result.stderr ?? ''}`
  if (result.status === 0 || !output.includes(expected)) {
    console.error(`FAIL: ${kind} mutation at ${expectedLocation} did not produce ${JSON.stringify(expected)}: ${output.trim()}`)
    failures += 1
  }
}

for (const entry of required) runMutation('required', entry.parent, entry.name)
for (const enumPath of enums) runMutation('enum', enumPath)

if (failures > 0) process.exit(1)
console.log(
  `PASS: brief.envelope.schema.json mutation coverage complete (${required.length} required, ${enums.length} enum)`
)
NODE

# is_context_only_fixture PATH — true for a fixture the generic per-directory
# valid/invalid loops below must not validate directly (checked in BOTH —
# a sidecar or a flag-dependent document can live under either, e.g. a
# --pass sidecar naming a real reviewer envelope belongs beside the valid
# adjudication document it supports). Three kinds:
#   - a *.known-ids.json / *.pass.json / *.known-adjudicated.json /
#     *.adjudication.json sidecar: matches the *.json glob (it IS a .json
#     file) but is never itself passed to the validator as a document to
#     validate — only as the argument to another fixture's --known-ids /
#     --pass / --known-adjudicated / --adjudication.
#   - a fixture whose invalid-ness depends ENTIRELY on a run-context flag
#     (--known-ids, --run-id/--initiated-by, --pass, --known-adjudicated,
#     --adjudication) the generic loop never passes. By construction these
#     are schema-valid and receipt-valid on their own — that is what makes
#     the flagged case meaningful to test — so the generic loop's flagless
#     invocation would otherwise accept them, contradicting "every
#     invalid/*.json is rejected". They are exercised instead by the named
#     run-context regression cases below, which pass the exact flag each
#     one needs.
is_context_only_fixture() {
    case "$1" in
    *.known-ids.json | *.pass.json | *.known-adjudicated.json | *.adjudication.json | *.receipts.json) return 0 ;;
    */result.envelope.schema/invalid/run-mismatch.json) return 0 ;;
    */result.reviewer.schema/invalid/duplicate-id-across-passes.json) return 0 ;;
    */result.challenger.schema/invalid/duplicate-id-across-passes.json) return 0 ;;
    */result.integrator.schema/invalid/known-ids-collision.json) return 0 ;;
    */result.integrator.schema/invalid/applied-dispositions-unknown-finding-id.json) return 0 ;;
    */adjudication.schema/invalid/pass-cross-check-missing-entry.json) return 0 ;;
    */adjudication.schema/invalid/pass-cross-check-extra-entry.json) return 0 ;;
    */adjudication.schema/invalid/pass-cross-check-reviewer-priority-drift.json) return 0 ;;
    */adjudication.schema/invalid/mixed-role-union-adjudication.json) return 0 ;;
    */adjudication.schema/invalid/pass-cross-check-head-mismatch.json) return 0 ;;
    */adjudication.schema/invalid/integration-head-mismatch.json) return 0 ;;
    */adjudication.schema/invalid/integration-round-mismatch.json) return 0 ;;
    */adjudication.schema/invalid/known-adjudicated-collision.json) return 0 ;;
    */run.schema/invalid/adjudicated-round-without-issue-evidence-marker.json) return 0 ;;
    */run.schema/invalid/adjudicated-round-capped-without-issue-evidence-marker.json) return 0 ;;
    */run.schema/invalid/adjudicated-round-only-pr-evidence-marker.json) return 0 ;;
    */run.schema/invalid/settlement-of-fixed-finding.json) return 0 ;;
    */run.schema/invalid/settlement-of-unknown-finding.json) return 0 ;;
    */run.schema/invalid/ready-with-unsettled-deferral.json) return 0 ;;
    */run.schema/invalid/split-of-fixed-finding.json) return 0 ;;
    */run.schema/invalid/split-issue-disagrees-with-adjudication.json) return 0 ;;
    */run.schema/invalid/split-adjudication-not-recorded.json) return 0 ;;
    */run.schema/invalid/split-omitted-on-capped-run.json) return 0 ;;
    */run.schema/invalid/adjudication-not-in-receipts.json) return 0 ;;
    *) return 1 ;;
    esac
}

# kind_for_dir DIR — map a fixtures/<dir> basename to the validator's <kind>
# positional argument.
kind_for_dir() {
    case "$1" in
    result.envelope.schema) echo "envelope" ;;
    result.implementer.schema) echo "implementer" ;;
    result.challenger.schema) echo "challenger" ;;
    result.reviewer.schema) echo "reviewer" ;;
    result.integrator.schema) echo "integrator" ;;
    adjudication.schema) echo "adjudication" ;;
    run.schema) echo "run" ;;
    plan) echo "plan" ;;
    lane-status) echo "lane-status" ;;
    stage-outcome) echo "stage-outcome" ;;
    *) fail "fixtures directory does not map to a known schema kind: $1" ;;
    esac
}

schema_file_for_dir() {
    case "$1" in
    result.envelope.schema) echo "result.envelope.schema.json" ;;
    result.implementer.schema) echo "result.implementer.schema.json" ;;
    result.challenger.schema) echo "result.challenger.schema.json" ;;
    result.reviewer.schema) echo "result.reviewer.schema.json" ;;
    result.integrator.schema) echo "result.integrator.schema.json" ;;
    adjudication.schema) echo "adjudication.schema.json" ;;
    run.schema) echo "run.schema.json" ;;
    plan) echo "plan.schema.json" ;;
    lane-status) echo "lane-status.schema.json" ;;
    stage-outcome) echo "stage-outcome.schema.json" ;;
    *) fail "fixtures directory does not map to a known schema file: $1" ;;
    esac
}

[ -d "$fixtures_dir" ] || fail "missing fixtures directory: $fixtures_dir"

fixture_dirs_found=0
valid_count=0
invalid_count=0

for dir in "$fixtures_dir"/*/; do
    [ -d "$dir" ] || continue
    base="$(basename "${dir%/}")"
    # ai/schemas/fixtures/exit/ is a separate conformance corpus (the Dev
    # flow v2 policy reader and exit-computation engine, #636) with its own
    # per-case directory shape (policy.toml, registry.json, run/, ...) and
    # its own test driver (ai/skills/universal/dev-flow-support/assets/test-dev-flow-exit.sh / task
    # test:dev-flow-exit) — it is not one of this script's schema-fixture
    # directories, so it is intentionally skipped here rather than mapped to
    # a <kind>.
    [ "$base" = "exit" ] && continue
    # render/ holds golden fixtures for ai/skills/universal/dev-flow-support/assets/render-dev-flow.mjs, a
    # projection tool rather than one of this family's six schema kinds
    # (ai/schemas/README.md "Rendering"); ai/skills/universal/dev-flow-support/assets/test-render-dev-flow.sh
    # owns it, so it is not iterated here.
    [ "$base" = "render" ] && continue
    # registry-trust/ holds the harvester's registry-allowlist timeline
    # corpus (#741; ai/schemas/README.md "Fixture layout"): declarative
    # scenarios for ai/skills/universal/retro/assets/dev-flow-stats.mjs's per-write trust binding,
    # not documents of any schema kind; ai/skills/universal/retro/assets/test-dev-flow-stats.sh
    # (task test:dev-flow-stats) renders and runs them, so it is not
    # iterated here.
    [ "$base" = "registry-trust" ] && continue
    # finder-normalization/ holds one directory per REGISTERED FINDER: that
    # finder's raw output in its own vendor shape, the arguments to decode it
    # with, and the pass core it must decode to (#796; ai/schemas/README.md
    # "Fixture layout"). Raw vendor output is not a document of any schema
    # kind, so ai/skills/universal/review/assets/test-finder-normalization.sh (task
    # test:finder-normalization) owns it and it is not iterated here.
    [ "$base" = "finder-normalization" ] && continue
    # devflow-conformance/ holds the base policy and registry for harmon-init's
    # vendored .devflow.toml v2 conformance corpus (harmon-devkit#1248;
    # ai/schemas/README.md "Tier inputs and the shared conformance corpus") —
    # policy inputs, not documents of any schema kind. scripts/
    # test-devflow-conformance.sh (task test:devflow-conformance) owns it.
    [ "$base" = "devflow-conformance" ] && continue
    # Reviewer policy inputs are exercised by test-devflow-finders.sh,
    # not result-envelope documents.
    [ "$base" = "devflow-finders" ] && continue
    # Session-defaults policy fixtures are exercised by scripts/test-devflow-conformance.sh,
    # not result-envelope documents (harmon-devkit#2511).
    [ "$base" = "devflow-session-defaults" ] && continue
    # brief.envelope is the rendered-Markdown corpus exercised above.
    [ "$base" = "brief.envelope" ] && continue
    kind="$(kind_for_dir "$base")"
    fixture_dirs_found=$((fixture_dirs_found + 1))

    if [ -d "${dir}valid" ]; then
        for f in "${dir}valid"/*.json; do
            [ -f "$f" ] || continue
            is_context_only_fixture "$f" && continue
            valid_count=$((valid_count + 1))
            if ! out="$(node "$validator" "$kind" "$f" 2>&1)"; then
                fail "valid fixture rejected: $f -> $out"
            fi
        done
    fi
    echo "PASS: every valid $base fixture validates"

    if [ -d "${dir}invalid" ]; then
        for f in "${dir}invalid"/*.json; do
            [ -f "$f" ] || continue
            is_context_only_fixture "$f" && continue
            reason_file="${f%.json}.reason"
            [ -f "$reason_file" ] ||
                fail "invalid fixture $f has no sibling .reason file naming the expected rejection"
            expected="$(cat "$reason_file")"
            [ -n "$expected" ] || fail "$reason_file is empty"
            invalid_count=$((invalid_count + 1))
            if out="$(node "$validator" "$kind" "$f" 2>&1)"; then
                fail "invalid fixture accepted (should have been rejected): $f"
            fi
            if [ "$base" = stage-outcome ]; then
                reason_fragments="$test_tmp/stage-outcome-$base-reasons.txt"
                fail_output="$test_tmp/stage-outcome-$base-failures.txt"
                : >"$reason_fragments"
                while IFS= read -r reason || [ -n "$reason" ]; do
                    [[ "$reason" =~ [^[:space:]] ]] || continue
                    printf '%s\n' "$reason" >>"$reason_fragments"
                done <"$reason_file"
                [ -s "$reason_fragments" ] || fail "$reason_file has no non-empty reason lines"
                printf '%s\n' "$out" | grep '^FAIL' >"$fail_output" || true
                [ -s "$fail_output" ] || fail "$f produced no FAIL lines"
                while IFS= read -r fail_line; do
                    grep -Fqf "$reason_fragments" <<<"$fail_line" || fail "$f has a FAIL line with no reason fragment: $fail_line"
                done <"$fail_output"
                while IFS= read -r reason; do
                    grep -Fq -- "$reason" "$fail_output" || fail "$f has no FAIL line containing reason fragment '$reason'"
                done <"$reason_fragments"
            else
                case "$out" in
                *"$expected"*) ;;
                *) fail "$f rejected for the wrong reason — expected substring '$expected', got: $out" ;;
                esac
            fi
        done
    fi
    echo "PASS: every invalid $base fixture is rejected for its documented reason"
done

[ "$fixture_dirs_found" -gt 0 ] || fail "no fixture directories found under $fixtures_dir"
echo "PASS: fixture corpus OK ($valid_count valid, $invalid_count invalid, $fixture_dirs_found schema(s))"

# These named plan-history regressions are the contract behind the generic
# fixture walk above: a run keeps its original fence, can only append expansion
# records after first appearing, and split dependencies follow wave order.
for regression in \
    plan/valid/released-wave-queue-binding.json \
    plan/valid/released-wave-issue-binding.json \
    plan/valid/wave-release-revision.json \
    plan/invalid/released-wave-forged-revision.json \
    plan/invalid/released-wave-cleared-revision.json \
    plan/invalid/released-wave-transferred-revision.json \
    plan/invalid/released-wave-renumbered-cleared-revision.json \
    plan/valid/released-wave-renumbered-carried-revision.json \
    plan/invalid/released-wave-live-predecessor.json \
    plan/invalid/released-wave-open-blocker.json \
    plan/invalid/released-wave-missing-pr.json \
    plan/invalid/released-wave-skipped.json \
    plan/valid/recomputed.json \
    plan/valid/merge-queue.json \
    plan/valid/handed-off-without-queue.json \
    plan/invalid/queue-non-handed-off.json \
    plan/invalid/queue-duplicate-issue.json \
    plan/invalid/queue-reversed-dependency.json \
    plan/invalid/queue-live-unqueued-predecessor.json \
    plan/invalid/queue-eligible-handoff-omitted.json \
    plan/invalid/waiting-handoff-missing-pr.json \
    plan/invalid/queue-pr-binding-mismatch.json \
    plan/invalid/blocked-by-queue-reversed.json \
    plan/invalid/handed-off-blocker-no-wave.json \
    plan/invalid/duplicate-waiting-handoff-pr.json \
    plan/invalid/rewritten-run-fence.json \
    plan/invalid/removed-run-expansion.json \
    plan/invalid/reversed-split-wave-dependency.json \
    plan/invalid/first-snapshot-expansion.json; do
    [ -f "$fixtures_dir/$regression" ] || fail "missing plan-history regression fixture: $regression"
done
echo "PASS: plan-history regression fixture set is complete"

# plan.schema.json is a new closed top-level record with nested required fields.
# Mutate one complete valid plan so every required property and enum is proved
# through the real `plan` entry point without maintaining dozens of repetitive
# hand-copied fixtures; the curated corpus above retains reason-sidecar cases
# for structural and cross-record semantic failures.
node --input-type=module - "$schemas_dir/plan.schema.json" \
    "$fixtures_dir/plan/valid/interactive.json" \
    "$fixtures_dir/plan/valid/recomputed.json" \
    "$fixtures_dir/plan/valid/lane-profiles.json" \
    "$fixtures_dir/plan/valid/merge-queue.json" \
    "$fixtures_dir/plan/valid/multi-repo-bases.json" \
    "$fixtures_dir/plan/valid/retained-pending-lane.json" \
    "$fixtures_dir/plan/valid/gate-budget.json" \
    "$validator" "$test_tmp/plan-mutations" <<'NODE'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import path from 'node:path'
import { createHash } from 'node:crypto'
import { canonicalJson } from './ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs'

const [schemaFile, fixtureFile, expansionFixtureFile, profileFixtureFile, queueFixtureFile, multiRepoFixtureFile, retainedFixtureFile, gateBudgetFixtureFile, validator, mutationDir] = process.argv.slice(2)
const schema = JSON.parse(readFileSync(schemaFile, 'utf8'))
const fixtures = [fixtureFile, expansionFixtureFile, profileFixtureFile, queueFixtureFile, multiRepoFixtureFile, retainedFixtureFile, gateBudgetFixtureFile].map((file) => JSON.parse(readFileSync(file, 'utf8')))

function resolveRef(ref) {
  if (typeof ref !== 'string' || !ref.startsWith('#/')) return null
  return ref
    .slice(2)
    .split('/')
    .reduce((node, part) => node?.[part], schema)
}

function collect(node, currentPath, required, enums, stack = new Set()) {
  if (!node || typeof node !== 'object' || Array.isArray(node)) return
  if (node.$ref) {
    const target = resolveRef(node.$ref)
    if (target && !stack.has(target)) collect(target, currentPath, required, enums, new Set([...stack, target]))
    return
  }
  for (const name of node.required ?? []) required.push({ parent: currentPath, name })
  if (Array.isArray(node.enum)) enums.push(currentPath)
  for (const [name, child] of Object.entries(node.properties ?? {})) {
    collect(child, [...currentPath, name], required, enums, stack)
  }
  if (node.items) collect(node.items, [...currentPath, '*'], required, enums, stack)
}

function concretePaths(value, pattern, prefix = []) {
  if (pattern.length === 0) return [prefix]
  const [part, ...rest] = pattern
  if (part === '*') {
    if (!Array.isArray(value)) return []
    return value.flatMap((entry, index) => concretePaths(entry, rest, [...prefix, index]))
  }
  if (!value || typeof value !== 'object' || !Object.hasOwn(value, part)) return []
  return concretePaths(value[part], rest, [...prefix, part])
}

function valueAt(value, concretePath) {
  return concretePath.reduce((current, part) => current[part], value)
}

function location(concretePath) {
  return concretePath.reduce(
    (result, part) => (typeof part === 'number' ? `${result}[${part}]` : `${result}.${part}`),
    '$plan'
  )
}

const required = []
const enums = []
collect(schema, [], required, enums)
mkdirSync(mutationDir, { recursive: true })
let failures = 0
let caseNumber = 0

function runMutation(kind, pattern, name = null) {
  const fixture = fixtures.find((candidate) => concretePaths(candidate, pattern).length > 0)
  const concrete = fixture && concretePaths(fixture, pattern)[0]
  if (!concrete) {
    console.error(`FAIL: no valid plan fixture contains ${location(pattern)}${name ? `.${name}` : ''}`)
    failures += 1
    return
  }
  const mutation = structuredClone(fixture)
  const expected = kind === 'required'
    ? `${location(concrete)}: missing required property ${name}`
    : `${location(concrete)}: must be one of`
  if (kind === 'required') delete valueAt(mutation, concrete)[name]
  else {
    const parent = valueAt(mutation, concrete.slice(0, -1))
    parent[concrete.at(-1)] = '__invalid_enum__'
  }
  const file = path.join(mutationDir, `${String(++caseNumber).padStart(3, '0')}-${kind}.json`)
  writeFileSync(file, `${JSON.stringify(mutation)}\n`)
  const result = spawnSync(process.execPath, [validator, 'plan', file], { encoding: 'utf8' })
  const output = `${result.stdout ?? ''}${result.stderr ?? ''}`
  if (result.status === 0 || !output.includes(expected)) {
    console.error(`FAIL: plan ${kind} mutation did not produce ${JSON.stringify(expected)}: ${output.trim()}`)
    failures += 1
  }
}

for (const [name, mutate, expected] of [
  ['missing-repository-base', (p) => { delete p.repository_bases }, 'requires a repository_bases entry'],
  ['duplicate-repository-base', (p) => { p.repository_bases.push(p.repository_bases[0]) }, 'duplicate repository_bases repository'],
  ['unowned-repository-base', (p) => { p.repository_bases.push({ repo: 'example/absent', base_sha: 'a'.repeat(40) }) }, 'must name a foreign repository'],
]) {
  const mutation = JSON.parse(readFileSync(multiRepoFixtureFile, 'utf8'))
  const entry = mutation.revisions[0]
  mutate(entry.plan)
  entry.digest = createHash('sha256').update(canonicalJson({ seq: entry.seq, plan: entry.plan, at: entry.at, reason: entry.reason, prev_digest: entry.prev_digest })).digest('hex')
  const file = path.join(mutationDir, name + '.json')
  writeFileSync(file, JSON.stringify(mutation))
  const result = spawnSync(process.execPath, [validator, 'plan', file], { encoding: 'utf8' })
  if (result.status !== 1 || !result.stderr.includes(expected)) {
    console.error('FAIL: ' + name + ': ' + result.stderr)
    failures += 1
  }
}

// Live -> retained must preserve the full effective policy even without lane_profiles.
for (const change of [false, true]) {
  const mutation = JSON.parse(readFileSync(retainedFixtureFile, 'utf8'))
  if (mutation.revisions.some(({plan}) => plan.lane_profiles !== undefined)) throw new Error('fallback fixture unexpectedly has lane_profiles')
  if (change) mutation.revisions[1].plan.retained_lanes[0].policy.caps.challenge += 1
  let previous = 'genesis'
  for (const entry of mutation.revisions) {
    entry.prev_digest = previous
    entry.digest = createHash('sha256').update(canonicalJson({ seq: entry.seq, plan: entry.plan, at: entry.at, reason: entry.reason, prev_digest: entry.prev_digest })).digest('hex')
    previous = entry.digest
  }
  const file = path.join(mutationDir, `retained-fallback-policy-${change}.json`)
  writeFileSync(file, JSON.stringify(mutation))
  const result = spawnSync(process.execPath, [validator, 'plan', file], { encoding: 'utf8' })
  if (result.status !== (change ? 1 : 0) || (change && !result.stderr.includes('must remain byte-identical across revision history'))) {
    console.error('FAIL: retained fallback policy transition: ' + result.stderr)
    failures += 1
  }
}

// A fresh retained run keeps the stable lane's policy pinned.
for (const change of [false, true]) {
  const mutation = JSON.parse(readFileSync(retainedFixtureFile, 'utf8'))
  const last = structuredClone(mutation.revisions.at(-1))
  last.seq += 1
  last.at = '2026-11-03T00:00:00Z'
  last.reason = 'fresh retained run'
  last.plan.retained_lanes[0].lane.run_id = 'fresh-retained-policy-run'
  last.plan.retained_lanes[0].lane.expansions = []
  if (change) last.plan.retained_lanes[0].policy.caps.challenge += 1
  mutation.revisions.push(last)
  let previous = 'genesis'
  for (const entry of mutation.revisions) {
    entry.prev_digest = previous
    entry.digest = createHash('sha256').update(canonicalJson({ seq: entry.seq, plan: entry.plan, at: entry.at, reason: entry.reason, prev_digest: entry.prev_digest })).digest('hex')
    previous = entry.digest
  }
  const file = path.join(mutationDir, `fresh-retained-policy-${change}.json`)
  writeFileSync(file, JSON.stringify(mutation))
  const result = spawnSync(process.execPath, [validator, 'plan', file], { encoding: 'utf8' })
  if (result.status !== (change ? 1 : 0) || (change && !result.stderr.includes('must remain byte-identical across revision history'))) {
    console.error('FAIL: fresh retained policy transition: ' + result.stderr)
    failures += 1
  }
}

// Retirement permits an unrelated delivery to reuse the old lane name.
{
  const mutation = JSON.parse(readFileSync(retainedFixtureFile, 'utf8'))
  const last = structuredClone(mutation.revisions.at(-1))
  last.seq += 1
  last.at = '2026-11-03T00:00:00Z'
  last.reason = 'retire completed delivery and reuse lane name'
  const retained = last.plan.retained_lanes[0]
  const retiredIssue = retained.lane.issue
  last.plan.issues.find((issue) => issue.number === retiredIssue).verdict = 'done'
  last.plan.merge_queue = last.plan.merge_queue.filter((entry) => entry.issue !== retiredIssue)
  last.plan.issues.push({ number: 938, title: 'New delivery', url: 'https://github.com/example/repo/issues/938',
    verdict: 'handed-off', candidate_files: ['first.txt'], blocked_by: [], pr: 1938 })
  retained.lane.issue = 938
  retained.lane.branch = '938-new'
  retained.lane.run_id = 'run-938'
  retained.lane.expansions = []
  retained.policy.caps.challenge += 1
  for (const wave of last.plan.waves) {
    wave.issues = wave.issues.map((issue) => issue === retiredIssue ? 938 : issue)
  }
  last.plan.merge_queue.push({ issue: 938, pr: 1938 })
  mutation.revisions.push(last)
  let previous = 'genesis'
  for (const entry of mutation.revisions) {
    entry.prev_digest = previous
    entry.digest = createHash('sha256').update(canonicalJson({ seq: entry.seq, plan: entry.plan, at: entry.at, reason: entry.reason, prev_digest: entry.prev_digest })).digest('hex')
    previous = entry.digest
  }
  const file = path.join(mutationDir, 'retired-delivery-lane-reuse.json')
  writeFileSync(file, JSON.stringify(mutation))
  const result = spawnSync(process.execPath, [validator, 'plan', file], { encoding: 'utf8' })
  if (result.status !== 0) {
    console.error('FAIL: unrelated retained delivery may reuse lane name: ' + result.stderr)
    failures += 1
  }
}

// A duplicate must not invent a second dependency-order failure (challenge r1).
const duplicateFixture = path.join(path.dirname(fixtureFile), '../invalid/queue-duplicate-issue.json')
const duplicateResult = spawnSync(process.execPath, [validator, 'plan', duplicateFixture], { encoding: 'utf8' })
const duplicateErrors = duplicateResult.stderr.trim().split('\n').filter((line) => line.startsWith('FAIL:'))
if (duplicateResult.status !== 1 || duplicateErrors.length !== 1 || !duplicateErrors[0].endsWith('duplicate issue 935')) {
  console.error(`FAIL: duplicate issue fixture must fail for its stated reason only: ${duplicateResult.stderr}`)
  failures += 1
}

// File merge-order errors retain their own diagnostic, without an extra
// blocked_by-wave message for a dependency that is not a blocked_by edge.
for (const name of ['reversed-split-wave-dependency', 'cyclic-merge-dependencies', 'split-fence-overlap']) {
  const file = path.join(path.dirname(fixtureFile), `../invalid/${name}.json`)
  const result = spawnSync(process.execPath, [validator, 'plan', file], { encoding: 'utf8' })
  if (result.status !== 1 || /: blocker [0-9]+ must be in an earlier wave/.test(result.stderr)) {
    console.error(`FAIL: ${name} gained a blocked_by diagnostic: ${result.stderr}`)
    failures += 1
  }
}

for (const entry of required) runMutation('required', entry.parent, entry.name)
for (const enumPath of enums) runMutation('enum', enumPath)
if (failures > 0) process.exit(1)
console.log(`PASS: plan.schema.json mutation coverage complete (${required.length} required, ${enums.length} enum)`)
NODE

# --- Native harness composition (result.schema.json) -----------------------
# result.schema.json is a self-contained composition (envelope properties +
# $defs.<role> + allOf role dispatch) a native JSON-Schema validator can use
# with no separate dispatch script. Two properties to prove: (a) it accepts
# every valid role fixture and rejects every invalid one whose violation is
# schema-level (a receipt/context-only violation — one that needs a sibling
# envelope field, another document, or run context this composed schema
# cannot see — is correctly NOT caught here; that is
# ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs's job, and SEMANTIC_ONLY below is the
# explicit, auditable list of which fixtures those are); (b) $defs.<role>
# never drifts from the standalone result.<role>.schema.json it was copied
# from.
node --input-type=module - "$schemas_dir" "$fixtures_dir" <<'NODE'
import { createSchemaValidator, canonicalJson } from './ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs'
import { readFileSync, readdirSync } from 'node:fs'
import path from 'node:path'

const [schemasDir, fixturesDir] = process.argv.slice(2)

const composed = JSON.parse(readFileSync(path.join(schemasDir, 'result.schema.json'), 'utf8'))
const engine = createSchemaValidator(composed)
engine.assertSupportedSchema(composed)

const ROLE_DIRS = {
  implementer: 'result.implementer.schema',
  challenger: 'result.challenger.schema',
  reviewer: 'result.reviewer.schema',
  integrator: 'result.integrator.schema'
}

// Fixtures whose invalid-ness needs a receipt-validation / run-context check
// this composed schema alone cannot express (ai/schemas/README.md's
// "Composition" / "Receipt validation" sections name every one of these
// checks). result.schema.json correctly ACCEPTS these fixtures on their
// own; ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs is what rejects them.
const SEMANTIC_ONLY = new Set([
  // The "missing-*" implementer status-conditional fixtures moved OFF this
  // list once result.schema.json's allOf gained the completed/blocked
  // requiredness branches, and the "empty"/"null" variants moved off too
  // once that same allOf's then-branches gained minLength/minItems
  // (role+status are both envelope-level, visible to the composed
  // document unlike the standalone payload-only schema, whose SHARED
  // property definitions cannot add minLength themselves — Foreman v1
  // serializes summary as "" on a blocked result) — see
  // ai/schemas/result.schema.json's own $comment.
  'result.reviewer.schema/invalid/counts-mismatch-tally.json',
  'result.reviewer.schema/invalid/duplicate-finding-id-within-pass.json',
  'result.reviewer.schema/invalid/duplicate-id-across-passes.json',
  'result.reviewer.schema/invalid/finding-id-finder-mismatch.json',
  'result.reviewer.schema/invalid/finding-id-round-mismatch.json',
  'result.reviewer.schema/invalid/finding-id-stage-mismatch.json',
  'result.reviewer.schema/invalid/head-mismatch.json',
  'result.reviewer.schema/invalid/blocked-with-findings.json',
  // result.challenger.schema shares the same finding core and the same
  // receipt-validation functions (checkFindingIds, checkReviewerBlockedStatus,
  // checkHeadAgreement — see ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs), so it needs
  // the identical set of receipt-only fixtures, plus two challenger-only ones
  // that need array-to-array comparison (attack_scenarios[] against
  // findings[]) no single-document schema keyword can express.
  'result.challenger.schema/invalid/counts-mismatch-tally.json',
  'result.challenger.schema/invalid/duplicate-finding-id-within-pass.json',
  'result.challenger.schema/invalid/duplicate-id-across-passes.json',
  'result.challenger.schema/invalid/finding-id-finder-mismatch.json',
  'result.challenger.schema/invalid/finding-id-round-mismatch.json',
  'result.challenger.schema/invalid/finding-id-stage-mismatch.json',
  'result.challenger.schema/invalid/head-mismatch.json',
  'result.challenger.schema/invalid/blocked-with-findings.json',
  'result.challenger.schema/invalid/attack-scenario-unknown-finding-reference.json',
  'result.challenger.schema/invalid/attack-scenario-duplicate-id.json',
  'result.integrator.schema/invalid/accepted-reviewed_commit-mismatch.json',
  // harmon-init#752: which commit a receipt must name is conditional on a
  // sibling object's CONTENT (carried.origin_head), which no keyword in this
  // subset can compare a field against — the same category as the line above.
  'result.integrator.schema/invalid/carried-receipt-names-neither-head.json',
  // harmon-init#752 round 3: which head a carry ATTESTS is a cross-field
  // comparison against the envelope, which no keyword in this subset can
  // express — same category as the two lines above.
  'result.integrator.schema/invalid/carried-attests-another-head.json',
  // harmon-init#752 integration cycle 1: whether the codex-cloud mirror
  // agrees with codex_cycle is a comparison between two sibling objects,
  // which no keyword in this subset can express.
  'result.integrator.schema/invalid/carried-mirror-contradicts-cycle.json',
  'result.integrator.schema/invalid/applied-dispositions-duplicate-finding-id.json',
  'result.integrator.schema/invalid/blocked-with-clean-verdict.json',
  'result.integrator.schema/invalid/clean-with-empty-checks.json',
  'result.integrator.schema/invalid/clean-with-failing-check.json',
  'result.integrator.schema/invalid/clean-with-pending-cycle.json',
  'result.integrator.schema/invalid/clean-with-required-check-skipping.json',
  'result.integrator.schema/invalid/clean-with-unanswered-thread.json',
  'result.integrator.schema/invalid/clean-with-unapplied-finding.json',
  'result.integrator.schema/invalid/codex-cycle-nonterminal-with-accepted.json',
  'result.integrator.schema/invalid/head-mismatch.json',
  'result.integrator.schema/invalid/findings-duplicate-id.json',
  'result.integrator.schema/invalid/findings-wrong-cycle.json',
  'result.integrator.schema/invalid/known-ids-collision.json',
  'result.integrator.schema/invalid/clean-with-fix-disposition.json',
  'result.integrator.schema/invalid/clean-verdict-known-id-defer.json',
  'result.integrator.schema/invalid/applied-dispositions-unknown-finding-id.json',
  'result.integrator.schema/invalid/exit-code-13-with-pending.json',
  'result.integrator.schema/invalid/exit-code-14-with-clean.json',
  'result.integrator.schema/invalid/exit-code-10-with-pending.json',
  'result.integrator.schema/invalid/exit-code-2-with-pending.json',
  // harmon-devkit#573/#508: the two new exit codes pair with a verdict the
  // same way 13/2 and 11/12 already do, and that pairing lives in
  // EXIT_CODE_VERDICT_CONSTRAINTS rather than in the schema — a JSON Schema
  // if/then cannot express "which rule applies depends on this sibling
  // value". `accepted` on a non-terminal exit is likewise the validator's
  // checkCodexCycleAcceptedScope, exactly as for its 11 counterpart above.
  'result.integrator.schema/invalid/exit-code-15-with-pending.json',
  'result.integrator.schema/invalid/exit-code-15-with-accepted.json',
  'result.integrator.schema/invalid/exit-code-16-with-escalate.json',
  // Exit 19 has the same verdict pairing as exit 13, but that conditional
  // relationship is enforced by the semantic validator, not JSON Schema.
  'result.integrator.schema/invalid/exit-code-19-with-pending.json',
  // harmon-devkit#1050 integration cycle 1, finding 4064588966: the same
  // pairing aggregated over codex_cycle AND every finder_cycles[] entry, by
  // precedence escalate > findings > pending > clean. A schema cannot express
  // it for the same reason it cannot express the single-cycle rule, and less
  // so: the governing cycle is whichever one demands the most, which is not a
  // fixed node the way `codex_cycle` was.
  // Codex cycle 3 finding 4067133478: 11/12/16 are a floor of `pending`, so
  // `escalate` is rejected by the exclusion rather than by an equality, and a
  // `clean` mis-statement is caught by the clean rule before the floor. Both
  // are validator-side for the same reason the rest of this family is.
  'result.integrator.schema/invalid/transient-read-claims-clean.json',
  'result.integrator.schema/invalid/cycles-escalate-outranks-pending.json',
  'result.integrator.schema/invalid/finder-cycle-quota-exhausted-claims-pending.json',
  'result.integrator.schema/invalid/finder-cycle-transient-read-claims-clean.json',
  'result.integrator.schema/invalid/settled-at-produced-at-mismatch.json',
  'result.integrator.schema/invalid/applied-dispositions-future-integration-round.json',
  // harmon-devkit#1897: whether `collection.incomplete` names what the
  // payload's own evidence and the envelope head show is a comparison between
  // sibling fields, which no keyword in this subset can express.
  'result.integrator.schema/invalid/collection-head-moved-unnamed.json',
  'result.integrator.schema/invalid/collection-read-failed-unnamed.json',
  // challenge-r1-codex-adversarial-4: the one bounded retry compares
  // next_action with the sibling trigger and pins two integers together.
  'result.integrator.schema/invalid/collection-retry-after-retry.json',
  'result.integrator.schema/invalid/collection-retry-unbounded.json',
  // challenge-r5-codex-adversarial-1: a blocked result's next action compares
  // the payload with the envelope status, which the payload schema cannot see.
  'result.integrator.schema/invalid/collection-blocked-not-stop.json'
])

let failures = 0
let validChecked = 0
let invalidChecked = 0
const semanticOnlySeen = new Set()

for (const dir of Object.values(ROLE_DIRS)) {
  const validDir = path.join(fixturesDir, dir, 'valid')
  for (const entry of readdirSync(validDir)) {
    if (!entry.endsWith('.json')) continue
    const file = path.join(validDir, entry)
    const instance = JSON.parse(readFileSync(file, 'utf8'))
    const errors = engine.validate(instance, composed, '$result')
    validChecked += 1
    if (errors.length > 0) {
      console.error(`FAIL: valid fixture rejected by result.schema.json: ${file} -> ${errors.join('; ')}`)
      failures += 1
    }
  }
  const invalidDir = path.join(fixturesDir, dir, 'invalid')
  for (const entry of readdirSync(invalidDir)) {
    if (!entry.endsWith('.json') || entry.includes('.known-ids.')) continue
    const relKey = `${dir}/invalid/${entry}`
    const file = path.join(invalidDir, entry)
    if (SEMANTIC_ONLY.has(relKey)) {
      semanticOnlySeen.add(relKey)
      continue
    }
    const instance = JSON.parse(readFileSync(file, 'utf8'))
    const errors = engine.validate(instance, composed, '$result')
    invalidChecked += 1
    if (errors.length === 0) {
      console.error(
        `FAIL: invalid fixture accepted by result.schema.json alone, expected a schema-level rejection: ${file}`
      )
      failures += 1
    }
  }
}
for (const key of SEMANTIC_ONLY) {
  if (!semanticOnlySeen.has(key)) {
    console.error(`FAIL: SEMANTIC_ONLY names a fixture that no longer exists: ${key}`)
    failures += 1
  }
}
if (failures === 0) {
  console.log(
    `PASS: result.schema.json accepts ${validChecked} valid role fixtures and rejects ${invalidChecked} schema-level invalid ones (${semanticOnlySeen.size} left to the validator script)`
  )
}

// $defs.<role> must never drift from the standalone result.<role>.schema.json
function stripDocMeta(doc) {
  const { $schema, $id, title, $comment, ...rest } = doc
  return rest
}
// The one necessary edit when nesting reviewer's own $defs.finding under
// this file's $defs.reviewer: its internal #/$defs/finding reference
// becomes #/$defs/reviewer/$defs/finding so it still resolves. Normalize
// exactly that rewrite back before comparing — nothing else should differ.
function normalizeReviewerRefs(fragment) {
  return JSON.parse(JSON.stringify(fragment).replaceAll('#/$defs/reviewer/$defs/finding', '#/$defs/finding'))
}
// The challenger twin: its $defs nests both `finding` and `attackScenario`
// under $defs.challenger in the composed document, so both internal refs need
// the same rewrite-then-compare treatment.
function normalizeChallengerRefs(fragment) {
  return JSON.parse(
    JSON.stringify(fragment).replaceAll('#/$defs/challenger/$defs/', '#/$defs/')
  )
}

for (const role of Object.keys(ROLE_DIRS)) {
  const standalone = stripDocMeta(
    JSON.parse(readFileSync(path.join(schemasDir, `result.${role}.schema.json`), 'utf8'))
  )
  let composedDef = composed.$defs[role]
  if (role === 'reviewer') composedDef = normalizeReviewerRefs(composedDef)
  if (role === 'challenger') composedDef = normalizeChallengerRefs(composedDef)
  if (canonicalJson(standalone) !== canonicalJson(composedDef)) {
    console.error(
      `FAIL: result.schema.json's \$defs.${role} has drifted from result.${role}.schema.json (compared minus $schema/$id/title/$comment)`
    )
    failures += 1
  } else {
    console.log(`PASS: result.schema.json's \$defs.${role} matches result.${role}.schema.json`)
  }
}

// The role-fixture loop above proves the composed schema accepts/rejects
// role-PAYLOAD-shaped violations, but exercises only the four role fixture
// directories — it never runs the standalone envelope-invalid fixtures
// (missing/malformed schema, role, status, head, produced_at, producer,
// run) against the composed root, so an envelope-level regression there
// (e.g. a required envelope field silently dropped from result.schema.json's
// own root) would slip through this test file untouched. Every
// envelope-invalid fixture is a violation of a field the composed root
// ALSO carries directly (this file's own $comment: the composed root is
// copied from result.envelope.schema.json, payload aside), so each one
// must be schema-level rejectable by `composed` too — except the two named
// below, whose violations need reasoning no JSON-Schema keyword (in either
// copy of the field) can express at all, the same category as SEMANTIC_ONLY
// above: produced_at-impossible-date is a calendar-validity check (the
// pattern matches the STRING SHAPE of "2026-02-30T10:00:00Z"; only a real
// date parse knows February has no 30th), and run-mismatch needs external
// context (which run is "active") no single document carries.
const ENVELOPE_SEMANTIC_ONLY = new Set(['produced_at-impossible-date.json', 'run-mismatch.json'])
const envelopeInvalidDir = path.join(fixturesDir, 'result.envelope.schema', 'invalid')
let envelopeChecked = 0
const envelopeSemanticOnlySeen = new Set()
for (const entry of readdirSync(envelopeInvalidDir)) {
  if (!entry.endsWith('.json')) continue
  if (ENVELOPE_SEMANTIC_ONLY.has(entry)) {
    envelopeSemanticOnlySeen.add(entry)
    continue
  }
  const file = path.join(envelopeInvalidDir, entry)
  const instance = JSON.parse(readFileSync(file, 'utf8'))
  const errors = engine.validate(instance, composed, '$result')
  envelopeChecked += 1
  if (errors.length === 0) {
    console.error(
      `FAIL: envelope-invalid fixture accepted by result.schema.json, expected a schema-level rejection: ${file}`
    )
    failures += 1
  }
}
for (const name of ENVELOPE_SEMANTIC_ONLY) {
  if (!envelopeSemanticOnlySeen.has(name)) {
    console.error(`FAIL: ENVELOPE_SEMANTIC_ONLY names a fixture that no longer exists: ${name}`)
    failures += 1
  }
}
if (envelopeChecked === 0) {
  console.error(`FAIL: no envelope-invalid fixtures found under ${envelopeInvalidDir} — the composed-root check ran nothing`)
  failures += 1
} else if (failures === 0) {
  console.log(
    `PASS: result.schema.json rejects all ${envelopeChecked} envelope-level invalid fixtures (${envelopeSemanticOnlySeen.size} left to the validator script)`
  )
}

// $defs.<role> drift is checked above; the composed ROOT itself (everything
// but the role-dispatched payload, which has no independent schema of its
// own at this level) must never drift from result.envelope.schema.json
// either — this is what actually caught the finding: removing `head` from
// result.schema.json.required left every role-fixture and envelope-invalid
// check above green, because none of those fixtures happens to omit head
// AND rely on the composed root (rather than $defs) to reject it.
{
  const envelopeSchema = JSON.parse(
    readFileSync(path.join(schemasDir, 'result.envelope.schema.json'), 'utf8')
  )
  const withoutPayload = (list) => (list ?? []).filter((name) => name !== 'payload')
  const composedRequired = withoutPayload(composed.required).sort()
  const envelopeRequired = withoutPayload(envelopeSchema.required).sort()
  // Comparing Object.keys(...) alone (challenge r2 P2) proves only that the
  // same NAMES exist on both sides — weakening just the composed copy's
  // head.pattern to accept a 39-character SHA leaves the key lists equal and
  // passes here, exactly the drift this check exists to catch. Compare the
  // full property DEFINITION objects instead, canonicalized the same way the
  // $defs.<role> drift check above already does, so a changed pattern/type/
  // enum on either copy is caught, not only an added or removed key.
  const withoutPayloadProps = (properties) => {
    const { payload, ...rest } = properties ?? {}
    return rest
  }
  const composedProperties = withoutPayloadProps(composed.properties)
  const envelopeProperties = withoutPayloadProps(envelopeSchema.properties)
  if (
    canonicalJson(composedRequired) !== canonicalJson(envelopeRequired) ||
    canonicalJson(composedProperties) !== canonicalJson(envelopeProperties)
  ) {
    console.error(
      'FAIL: result.schema.json\'s root (required/properties, minus payload) has drifted from result.envelope.schema.json ' +
        `(composed required=${JSON.stringify(composedRequired)} vs envelope required=${JSON.stringify(envelopeRequired)}; ` +
        `composed properties=${JSON.stringify(composedProperties)} vs envelope properties=${JSON.stringify(envelopeProperties)})`
    )
    failures += 1
  } else {
    console.log('PASS: result.schema.json\'s root (required/properties, minus payload) matches result.envelope.schema.json')
  }
}

process.exit(failures === 0 ? 0 : 1)
NODE

# --- Engine-level keyword tests (ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs) -------
# minimum/maximum and if/then/else were added to the shared subset engine
# for this schema family (agent-registry.schema.json never needed them).
# The fixture corpus exercises both in situ (round/line/attempt/sequence
# lower bounds; the integrator's clean-verdict conditional), but the engine
# itself is shared with scripts/validate-agent-registry.mjs, so it earns
# direct, schema-agnostic tests of its own, isolated from any one schema's
# semantics — mirroring how test-agent-registry.sh unit-tests the rest of
# the engine's keywords via tiny inline schema/instance pairs.
node --input-type=module - <<'NODE'
import { createSchemaValidator } from './ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs'

let failures = 0
function expect(description, condition) {
  if (!condition) {
    console.error(`FAIL: ${description}`)
    failures += 1
  } else {
    console.log(`PASS: ${description}`)
  }
}

// minimum / maximum
{
  const schema = { type: 'integer', minimum: 1, maximum: 3 }
  const engine = createSchemaValidator(schema)
  expect('minimum: rejects a value below it', engine.validate(0, schema, '$x').length > 0)
  expect('minimum: accepts the boundary value', engine.validate(1, schema, '$x').length === 0)
  expect('maximum: rejects a value above it', engine.validate(4, schema, '$x').length > 0)
  expect('maximum: accepts the boundary value', engine.validate(3, schema, '$x').length === 0)
  expect(
    'minimum/maximum: error message names the bound',
    engine.validate(0, schema, '$x').some((e) => e.includes('>= 1'))
  )
}

// maxItems (added for #635's challenger completed/blocked attack_scenarios
// conditional — minItems already existed for ac_test_map's non-emptiness)
{
  const schema = { type: 'array', minItems: 1, maxItems: 2 }
  const engine = createSchemaValidator(schema)
  expect('maxItems: rejects an array above it', engine.validate([1, 2, 3], schema, '$x').length > 0)
  expect('maxItems: accepts the boundary value', engine.validate([1, 2], schema, '$x').length === 0)
  expect('maxItems of 0: rejects any non-empty array', (() => {
    const zeroSchema = { type: 'array', maxItems: 0 }
    const zeroEngine = createSchemaValidator(zeroSchema)
    return zeroEngine.validate([1], zeroSchema, '$x').length > 0
  })())
  expect('maxItems of 0: accepts an empty array', (() => {
    const zeroSchema = { type: 'array', maxItems: 0 }
    const zeroEngine = createSchemaValidator(zeroSchema)
    return zeroEngine.validate([], zeroSchema, '$x').length === 0
  })())
  expect(
    'maxItems: error message names the bound',
    engine.validate([1, 2, 3], schema, '$x').some((e) => e.includes('at most 2 item(s)'))
  )
}

// if / then / else
{
  const schema = {
    type: 'object',
    properties: { status: { enum: ['completed', 'blocked'] }, summary: { type: 'string' } },
    if: { properties: { status: { const: 'completed' } }, required: ['status'] },
    then: { required: ['summary'] },
    else: { required: ['reason'] }
  }
  const engine = createSchemaValidator(schema)
  expect(
    'if/then: the then-branch requirement applies when if matches',
    engine.validate({ status: 'completed' }, schema, '$x').some((e) => e.includes('summary'))
  )
  expect(
    'if/then: the then-branch requirement is satisfied, no false positive',
    engine.validate({ status: 'completed', summary: 'ok' }, schema, '$x').length === 0
  )
  expect(
    'if/then/else: the else-branch requirement applies when if does not match',
    engine.validate({ status: 'blocked' }, schema, '$x').some((e) => e.includes('reason'))
  )
  expect(
    'if/then/else: a non-matching if never triggers the then-branch requirement',
    !engine.validate({ status: 'blocked', reason: 'why' }, schema, '$x').some((e) => e.includes('summary'))
  )
}

// if / then nested at a non-root property (result.integrator.schema.json's
// codex_cycle: exit_code 0/10 requires accepted) — proves the engine
// evaluates if/then wherever it appears in the schema tree, not only when
// the whole instance is the thing being conditioned.
{
  const schema = {
    type: 'object',
    properties: {
      cycle: {
        type: ['object', 'null'],
        properties: { exit_code: { enum: [0, 10, 11] }, accepted: { type: 'object' } },
        if: { properties: { exit_code: { enum: [0, 10] } }, required: ['exit_code'] },
        then: { required: ['accepted'] }
      }
    }
  }
  const engine = createSchemaValidator(schema)
  expect(
    'nested if/then: fires for a matching child object',
    engine
      .validate({ cycle: { exit_code: 0 } }, schema, '$x')
      .some((e) => e.includes('cycle') && e.includes('accepted'))
  )
  expect(
    'nested if/then: satisfied requirement produces no false positive',
    engine.validate({ cycle: { exit_code: 0, accepted: {} } }, schema, '$x').length === 0
  )
  expect(
    'nested if/then: a non-matching exit_code never requires accepted',
    engine.validate({ cycle: { exit_code: 11 } }, schema, '$x').length === 0
  )
  expect(
    'nested if/then: a null child is untouched by a condition scoped to it',
    engine.validate({ cycle: null }, schema, '$x').length === 0
  )
}

// allOf — unconditional composition (result.schema.json's role dispatch:
// one {if, then} member per role, ALL of them always evaluated against the
// whole instance).
{
  const schema = {
    type: 'object',
    properties: { role: { enum: ['a', 'b'] } },
    allOf: [
      { if: { properties: { role: { const: 'a' } }, required: ['role'] }, then: { required: ['x'] } },
      { if: { properties: { role: { const: 'b' } }, required: ['role'] }, then: { required: ['y'] } }
    ]
  }
  const engine = createSchemaValidator(schema)
  expect(
    'allOf: the matching member\'s then-branch fires',
    engine.validate({ role: 'a' }, schema, '$x').some((e) => e.includes('missing required property x'))
  )
  expect(
    'allOf: a non-matching member\'s then-branch never fires',
    !engine.validate({ role: 'a', x: 1 }, schema, '$x').some((e) => e.includes('missing required property y'))
  )
  expect(
    'allOf: every member is evaluated (not just the first)',
    engine.validate({ role: 'b' }, schema, '$x').some((e) => e.includes('missing required property y'))
  )
  expect(
    'allOf: satisfying every member\'s requirement produces no false positive',
    engine.validate({ role: 'a', x: 1 }, schema, '$x').length === 0
  )
}

// oneOf — exclusive composition. Two matching children must fail, which is
// the semantic difference from anyOf and the path the disjoint receipt
// variants cannot exercise themselves.
{
  const schema = {
    oneOf: [
      { type: 'object', required: ['shared'] },
      { type: 'object', properties: { shared: { type: 'number' } } }
    ]
  }
  const engine = createSchemaValidator(schema)
  expect(
    'oneOf: rejects a value matching two members',
    engine
      .validate({ shared: 1 }, schema, '$x')
      .some((e) => e.includes('must match exactly one schema in oneOf (matched 2)'))
  )
}

process.exit(failures === 0 ? 0 : 1)
NODE
echo "PASS: engine-level minimum/maximum, condition, and composition keyword tests"

# --- Receipt-validation regression tests requiring run context -------------
# These need an argument no single fixture file can carry on its own (a set
# of prior finding ids, or the run the envelope is checked against), so they
# are explicit named cases rather than entries in the generic corpus loop
# above. Each still lives beside a real fixture file under the corpus so
# Foreman's Python conformance run also has it to replay structurally (the
# extra CLI context is this script's concern, not the fixture's).

run_context_case() {
    local description="$1" kind="$2" file="$3" expected="$4"
    shift 4
    local out
    if out="$(node "$validator" "$kind" "$file" "$@" 2>&1)"; then
        fail "$description: expected rejection, validator accepted $file"
    fi
    case "$out" in
    *"$expected"*) ;;
    *) fail "$description failed for the wrong reason: $out" ;;
    esac
    echo "PASS: $description"
}

run_context_case \
    "duplicate finding id across passes in the same run is rejected" \
    reviewer \
    "$fixtures_dir/result.reviewer.schema/invalid/duplicate-id-across-passes.json" \
    "collides with a finding already in the run" \
    --known-ids "$fixtures_dir/result.reviewer.schema/invalid/duplicate-id-across-passes.known-ids.json"

run_context_case \
    "duplicate finding id across passes in the same run is rejected (challenger)" \
    challenger \
    "$fixtures_dir/result.challenger.schema/invalid/duplicate-id-across-passes.json" \
    "collides with a finding already in the run" \
    --known-ids "$fixtures_dir/result.challenger.schema/invalid/duplicate-id-across-passes.known-ids.json"

run_context_case \
    "a run that is not the active run is rejected" \
    implementer \
    "$fixtures_dir/result.envelope.schema/invalid/run-mismatch.json" \
    "is not the active run" \
    --run-id "run-0001-active" --initiated-by human

adjudication_pass_dir="$fixtures_dir/adjudication.schema/invalid"

run_context_case \
    "an adjudication missing an entry for a pass finding is rejected" \
    adjudication \
    "$adjudication_pass_dir/pass-cross-check-missing-entry.json" \
    "has no adjudication entry" \
    --pass "$adjudication_pass_dir/pass-cross-check.pass.json"

run_context_case \
    "a blocked pass is rejected as --pass context" \
    adjudication \
    "$adjudication_pass_dir/pass-cross-check-missing-entry.json" \
    "a blocked pass contributes no findings and cannot be used as --pass context" \
    --pass "$adjudication_pass_dir/pass-cross-check-blocked-pass.pass.json"

run_context_case \
    "a blocked INTEGRATOR pass with no findings is still rejected as --pass context" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/integration-adjudication.json" \
    "a blocked pass contributes no findings and cannot be used as --pass context" \
    --pass "$fixtures_dir/adjudication.schema/invalid/integration-blocked-pass-no-findings.pass.json"

run_context_case \
    "an adjudication entry naming an id absent from the pass is rejected" \
    adjudication \
    "$adjudication_pass_dir/pass-cross-check-extra-entry.json" \
    "names a finding id absent from every --pass" \
    --pass "$adjudication_pass_dir/pass-cross-check.pass.json"

run_context_case \
    "an adjudication entry's reviewer_priority drifting from the pass finding's priority is rejected" \
    adjudication \
    "$adjudication_pass_dir/pass-cross-check-reviewer-priority-drift.json" \
    "does not match the pass finding's own priority" \
    --pass "$adjudication_pass_dir/pass-cross-check.pass.json"

run_context_case \
    "an adjudication document naming a reviewed_head that disagrees with the pass is rejected" \
    adjudication \
    "$adjudication_pass_dir/pass-cross-check-head-mismatch.json" \
    "does not match the pass payload's reviewed_head" \
    --pass "$adjudication_pass_dir/pass-cross-check.pass.json"

two_finder_dir="$fixtures_dir/adjudication.schema/valid"

run_context_case \
    "a union adjudication checked against only one of its two passes is rejected" \
    adjudication \
    "$two_finder_dir/two-finder-union-adjudication.json" \
    "names a finding id absent from every --pass" \
    --pass "$two_finder_dir/two-finder-a.pass.json"

run_context_case \
    "two --pass files repeating the same finder are rejected" \
    adjudication \
    "$two_finder_dir/two-finder-union-adjudication.json" \
    "repeats finder codex-cli" \
    --pass "$two_finder_dir/two-finder-a.pass.json" \
    --pass "$two_finder_dir/two-finder-a.pass.json"

# --pass agreement covers the full run identity (run_id AND initiated_by),
# not just run_id -- a --pass file with a foreign initiated_by is otherwise
# schema-valid on its own, so this is context-only (needs the OTHER pass to
# disagree with).
sed 's/"initiated_by": "human"/"initiated_by": "foreman"/' "$two_finder_dir/two-finder-b.pass.json" \
    >"$test_tmp/two-finder-b-foreign-initiated-by.pass.json"
run_context_case \
    "two --pass files disagreeing on initiated_by (same run_id) are rejected" \
    adjudication \
    "$two_finder_dir/two-finder-union-adjudication.json" \
    "disagreeing with" \
    --pass "$two_finder_dir/two-finder-a.pass.json" \
    --pass "$test_tmp/two-finder-b-foreign-initiated-by.pass.json"

run_context_case \
    "a --pass file whose run identity disagrees with the given --run-id/--initiated-by is rejected" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json" \
    "is not the active run" \
    --pass "$fixtures_dir/result.reviewer.schema/valid/omator-397-challenge-r1.json" \
    --run-id "wrong-run-id" --initiated-by human

run_context_case \
    "an adjudication entry already adjudicated by an earlier round document is rejected" \
    adjudication \
    "$adjudication_pass_dir/known-adjudicated-collision.json" \
    "already adjudicated in an earlier round document of this run" \
    --known-adjudicated "$adjudication_pass_dir/known-adjudicated-collision.known-adjudicated.json"

settlement_cross_check_adjudication="$fixtures_dir/run.schema/invalid/settlement-cross-check.adjudication.json"

run_context_case \
    "a settlement of a finding adjudicated fix (not deferred) is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/settlement-of-fixed-finding.json" \
    "was adjudicated fix, not defer" \
    --adjudication "$settlement_cross_check_adjudication"

run_context_case \
    "a settlement of a finding absent from every supplied adjudication document is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/settlement-of-unknown-finding.json" \
    "is not adjudicated in any supplied --adjudication document" \
    --adjudication "$settlement_cross_check_adjudication"

# Raw schema consumers must reject bad issue shapes without semantic context.
node --input-type=module - "$schemas_dir" "$fixtures_dir" <<'NODE'
import { readFileSync } from 'node:fs'
import { createSchemaValidator } from './ai/skills/universal/dev-flow-support/assets/lib/json-schema-subset.mjs'
const [schemas, fixtures] = process.argv.slice(2)
const schema = JSON.parse(readFileSync(`${schemas}/adjudication.schema.json`, 'utf8'))
const engine = createSchemaValidator(schema)
for (const name of ['split-reference-zero', 'split-reference-non-issue']) {
  const data = JSON.parse(readFileSync(`${fixtures}/adjudication.schema/invalid/${name}.json`, 'utf8'))
  if (engine.validate(data, schema, '$adjudication').length === 0) throw new Error(`schema accepted ${name}`)
}
const data = JSON.parse(readFileSync(`${fixtures}/adjudication.schema/valid/split-mechanism-filed-as-issue.json`, 'utf8'))
for (const value of ['649', 'owner/repo#649']) {
  data.adjudications[0].reference.value = value
  if (engine.validate(data, schema, '$adjudication').length > 0) throw new Error(`schema rejected ${value}`)
}
NODE

# Stage intervals include their start and exclude the next transition. A
# later occurrence and an active final occurrence both remain valid.
for timestamp in 2026-09-01T10:10:00Z 2026-09-01T12:29:59Z; do
    jq --arg timestamp "$timestamp" '.splits[0].split_at = $timestamp' \
        "$fixtures_dir/run.schema/valid/split-recorded.json" >"$test_tmp/split-time.json"
    if ! out="$(node "$validator" run "$test_tmp/split-time.json" 2>&1)"; then
        fail "split inside stage rejected: $out"
    fi
done
jq '.splits[0].split_at = "2026-09-01T12:30:00Z"' \
    "$fixtures_dir/run.schema/valid/split-recorded.json" >"$test_tmp/split-time.json"
run_context_case "a split at the next transition belongs to the new stage" \
    run "$test_tmp/split-time.json" "must fall within an occurrence of stage review"
jq '.stage_transitions += [{"stage":"verify","entered_at":"2026-09-01T12:40:00Z","exit":"green"},
    {"stage":"review","entered_at":"2026-09-01T12:50:00Z"}] |
    .stage_transitions[6].exit = "fixed" | .splits[0].split_at = "2026-09-01T13:00:00Z"' \
    "$fixtures_dir/run.schema/valid/split-recorded.json" >"$test_tmp/split-time.json"
if ! out="$(node "$validator" run "$test_tmp/split-time.json" 2>&1)"; then
    fail "split in repeated, active stage rejected: $out"
fi
echo "PASS: split raw issue shape and stage intervals validated"

split_cross_check_adjudication="$fixtures_dir/run.schema/invalid/split-cross-check.adjudication.json"

# The run-level splits[] projection and the per-finding `split` adjudications
# are two documents describing one decision (#747). Neither proves the other
# alone, so the binding is context-only: a split naming a finding that was
# actually fixed, or naming a different issue than the adjudication filed it
# as, is the "left to memory" failure with a paper trail.
run_context_case \
    "a split naming a finding adjudicated fix (not split) is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/split-of-fixed-finding.json" \
    "was adjudicated fix, not split" \
    --adjudication "$split_cross_check_adjudication"

run_context_case \
    "a split naming a different issue than its adjudication filed it as is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/split-issue-disagrees-with-adjudication.json" \
    "but this split names 999" \
    --adjudication "$split_cross_check_adjudication"

split_promotion_adjudication="$fixtures_dir/run.schema/invalid/split-promotion.adjudication.json"

# The two halves of the split's promotion contract, both context-only because
# each needs the adjudication documents the run record cannot see (challenge
# round 1, both confirmed): splits[] -> adjudications was checked, but neither
# the converse nor the deletion round was.
run_context_case \
    "a promoted run whose splits[] omits a finding adjudicated split is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/split-adjudication-not-recorded.json" \
    "was adjudicated split but no splits[] entry records it" \
    --adjudication "$settlement_cross_check_adjudication" \
    --adjudication "$split_promotion_adjudication"

# The terminal-outcome half of the converse check, which `ready-for-review`
# alone does not exercise (review round 2, confirmed: the fixture was on the
# context-only allowlist with no case invoking it, so a regression restoring
# the ready-for-review-only gate would have gone unnoticed).
run_context_case \
    "a capped run whose splits[] omits an adjudicated split is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/split-omitted-on-capped-run.json" \
    "was adjudicated split but no splits[] entry records it" \
    --adjudication "$split_promotion_adjudication"

# The positive control: with every split recorded, the same promoted run
# validates. Without it, the case above would pass just as well against a
# check that rejected every split.
split_complete_run="$test_tmp/split-complete-run.json"
jq '.splits[0].finding_ids = ["review-r2-codex-cli-1", "review-r2-codex-cli-2"]' \
    "$fixtures_dir/run.schema/invalid/split-adjudication-not-recorded.json" >"$split_complete_run"
if ! out="$(node "$validator" run "$split_complete_run" \
    --adjudication "$settlement_cross_check_adjudication" \
    --adjudication "$split_promotion_adjudication" 2>&1)"; then
    fail "a fully recorded split must validate: $out"
fi
echo "PASS: a promoted run recording every split validates"

run_context_case \
    "an --adjudication document belonging to a foreign run is rejected" \
    run \
    "$fixtures_dir/run.schema/valid/fresh-kickoff.json" \
    "not this run's own run_id" \
    --adjudication "$settlement_cross_check_adjudication"

run_context_case \
    "an --adjudication document naming a stage this run's stage_transitions never visited is rejected" \
    run \
    "$fixtures_dir/run.schema/valid/fresh-kickoff.json" \
    "never appears in this run's stage_transitions" \
    --adjudication "$fixtures_dir/run.schema/invalid/stage-not-visited.adjudication.json"

run_context_case \
    "the same --adjudication document supplied twice is rejected: a finding cannot be adjudicated more than once" \
    run \
    "$fixtures_dir/run.schema/valid/settlement-of-deferred.json" \
    "is adjudicated more than once across the supplied --adjudication documents" \
    --adjudication "$settlement_cross_check_adjudication" \
    --adjudication "$settlement_cross_check_adjudication"

run_context_case \
    "a ready-for-review run with an unsettled deferred finding is rejected" \
    run \
    "$fixtures_dir/run.schema/invalid/ready-with-unsettled-deferral.json" \
    "has no settlement, required when outcome is ready-for-review" \
    --adjudication "$settlement_cross_check_adjudication"

# Accepting cases for the same flags, so a false-positive rejection (the flag
# firing when it should not) is caught too.
accept_context_case() {
    local description="$1" kind="$2" file="$3"
    shift 3
    local out
    if ! out="$(node "$validator" "$kind" "$file" "$@" 2>&1)"; then
        fail "$description: expected acceptance, validator rejected $file -> $out"
    fi
    echo "PASS: $description"
}

accept_context_case \
    "a --pass file matching the given --run-id/--initiated-by is accepted" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json" \
    --pass "$fixtures_dir/result.reviewer.schema/valid/omator-397-challenge-r1.json" \
    --run-id "omator-397" --initiated-by human

accept_context_case \
    "a run matching the active run is accepted" \
    implementer \
    "$fixtures_dir/result.implementer.schema/valid/completed.json" \
    --run-id "run-0397-omator" --initiated-by human

accept_context_case \
    "a finding id absent from known-ids is accepted" \
    reviewer \
    "$fixtures_dir/result.reviewer.schema/valid/single-finding-null-line.json" \
    --known-ids "$fixtures_dir/result.reviewer.schema/invalid/duplicate-id-across-passes.known-ids.json"

accept_context_case \
    "a genuine adjudication of its own pass is accepted (omator-397 challenge round 1)" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json" \
    --pass "$fixtures_dir/result.reviewer.schema/valid/omator-397-challenge-r1.json"

# #635 challenge round 2: a challenge-stage --pass used to be hard-rejected as
# "expected reviewer, found challenger" regardless of its actual content,
# because passAllowedRoles/passRole never admitted the new role at all. Proven
# both ways: a genuine CHALLENGER pass is now accepted (the fix), and a
# REVIEWER pass for the same stage still is too (a pre-#635 trajectory, e.g.
# every omator-397 challenge-round fixture above, must keep working).
accept_context_case \
    "a challenge-stage adjudication is accepted against a CHALLENGER --pass envelope" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/challenger-pass-adjudication.json" \
    --pass "$fixtures_dir/result.challenger.schema/valid/single-finding-null-line.json"

run_context_case \
    "a challenge-stage adjudication rejects an IMPLEMENTER --pass envelope (the role allowlist still excludes it)" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/challenger-pass-adjudication.json" \
    "expected reviewer or challenger, found" \
    --pass "$fixtures_dir/result.implementer.schema/valid/completed.json"

accept_context_case \
    "an integration-stage adjudication is checked against an INTEGRATOR --pass envelope, priority fidelity skipped" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/integration-adjudication.json" \
    --pass "$fixtures_dir/adjudication.schema/valid/integration-adjudication.pass.json"

accept_context_case \
    "a blocked INTEGRATOR pass with non-empty findings is accepted as --pass context" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/integration-blocked-adjudication.json" \
    --pass "$fixtures_dir/adjudication.schema/valid/integration-blocked-pass-with-findings.pass.json"

run_context_case \
    "an integration-stage adjudication naming a reviewed_head that disagrees with the --pass envelope's head is rejected" \
    adjudication \
    "$fixtures_dir/adjudication.schema/invalid/integration-head-mismatch.json" \
    "does not match the pass envelope's head" \
    --pass "$fixtures_dir/adjudication.schema/valid/integration-adjudication.pass.json"

run_context_case \
    "an integration-stage adjudication naming a round that disagrees with the --pass envelope's integration_round is rejected" \
    adjudication \
    "$fixtures_dir/adjudication.schema/invalid/integration-round-mismatch.json" \
    "does not match the pass envelope's integration_round" \
    --pass "$fixtures_dir/adjudication.schema/invalid/integration-round-mismatch.pass.json"

run_context_case \
    "a second --pass for an integration-stage adjudication is rejected, naming the extra file" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/integration-adjudication.json" \
    "stage integration accepts at most one --pass" \
    --pass "$fixtures_dir/adjudication.schema/valid/integration-adjudication.pass.json" \
    --pass "$fixtures_dir/adjudication.schema/valid/integration-adjudication.pass.json"

accept_context_case \
    "a union adjudication checked against both of a two-finder round's passes is accepted" \
    adjudication \
    "$two_finder_dir/two-finder-union-adjudication.json" \
    --pass "$two_finder_dir/two-finder-a.pass.json" \
    --pass "$two_finder_dir/two-finder-b.pass.json"

# #2300: two immutable sources, including a different priority, one decision.
pass_a="$two_finder_dir/two-finder-a.pass.json"
pass_b="$test_tmp/matching.pass.json"
grouped="$test_tmp/grouped.json"
jq --slurpfile a "$pass_a" '
    .payload.findings[0] |= (.path = $a[0].payload.findings[0].path |
      .line = $a[0].payload.findings[0].line |
      .evidence = ("P2  " + $a[0].payload.findings[0].evidence + "  "))' \
    "$two_finder_dir/two-finder-b.pass.json" >"$pass_b"
jq '.adjudications |= [.[0] + {sources: [ .[] | {finding_id, reviewer_priority,
    finder: (.finding_id | sub("^challenge-r1-"; "") | sub("-1$"; ""))} ]}]' \
    "$two_finder_dir/two-finder-union-adjudication.json" >"$grouped"
accept_context_case "a shared decision covers both original findings in either pass order" \
    adjudication "$grouped" --pass "$pass_b" --pass "$pass_a"
legacy="$two_finder_dir/two-finder-union-adjudication.json"
accept_context_case "retained decisions predating grouped sources still validate" \
    adjudication "$legacy" --pass "$pass_a" --pass "$pass_b"
printf '[]\n' >"$test_tmp/no-prior.json"
receipt_context=(--receipt --run-id run-3010-two-finder --initiated-by human --known-adjudicated "$test_tmp/no-prior.json")
run_context_case "a new receipt cannot separate suggested matches without reasons" \
    adjudication "$legacy" "do not match" --pass "$pass_a" --pass "$pass_b" "${receipt_context[@]}"
accept_context_case "a new grouped receipt binds both immutable passes" \
    adjudication "$grouped" --pass "$pass_a" --pass "$pass_b" "${receipt_context[@]}"
separated="$test_tmp/separated.json"
jq '.adjudications[0].match_reason = "A lost acknowledgement duplicates a completed write." |
    .adjudications[1] += {disposition:"defer", match_reason:"A missing deadline can stall the first attempt."}' \
    "$legacy" >"$separated"
accept_context_case "each separated singleton explains the distinct defect" \
    adjudication "$separated" --pass "$pass_b" --pass "$pass_a" "${receipt_context[@]}"
for index in 0 1; do
    jq "del(.adjudications[$index].match_reason)" "$separated" >"$test_tmp/one-reason.json"
    run_context_case "missing reason on separated singleton $index fails receipt validation" \
        adjudication "$test_tmp/one-reason.json" "match_reason" --pass "$pass_a" --pass "$pass_b" "${receipt_context[@]}"
    run_context_case "replaying a partial explanation for singleton $index fails" \
        adjudication "$test_tmp/one-reason.json" "match_reason" --pass "$pass_a" --pass "$pass_b"
done
jq '.adjudications[0].match_reason = "   "' "$separated" >"$test_tmp/blank-singleton.json"
run_context_case "a separated singleton requires a nonblank reason" adjudication "$test_tmp/blank-singleton.json" "match_reason"
jq 'del(.adjudications[0])' "$separated" >"$test_tmp/omitted-singleton.json"
run_context_case "a separation cannot omit the strongest finding" \
    adjudication "$test_tmp/omitted-singleton.json" "has no adjudication entry" --pass "$pass_a" --pass "$pass_b" "${receipt_context[@]}"
# Internal whitespace can change the input itself. Only the orchestrator can
# confirm that a spacing difference is purely presentational.
quoted_a="$test_tmp/quoted-a.pass.json"
quoted_b="$test_tmp/quoted-b.pass.json"
jq --arg text 'Parser rejects "a b"' '.payload.findings[0].evidence = $text' "$pass_a" >"$quoted_a"
jq --arg text 'Parser rejects "a  b"' '.payload.findings[0].evidence = $text' "$pass_b" >"$quoted_b"
accept_context_case "different quoted inputs can receive separate decisions" \
    adjudication "$legacy" --pass "$quoted_a" --pass "$quoted_b" "${receipt_context[@]}"
run_context_case "a receipt cannot automatically merge different quoted inputs" \
    adjudication "$grouped" "match_reason" --pass "$quoted_a" --pass "$quoted_b" "${receipt_context[@]}"
jq --arg text 'Parser  rejects "a b"' '.payload.findings[0].evidence = $text' "$pass_b" >"$test_tmp/spaced.pass.json"
jq '.adjudications[0].match_reason = "The parser rejects the same input. Only the spacing outside the quotes differs."' \
    "$grouped" >"$test_tmp/spaced.json"
accept_context_case "a rationale can confirm a presentation difference" \
    adjudication "$test_tmp/spaced.json" --pass "$quoted_a" --pass "$test_tmp/spaced.pass.json" "${receipt_context[@]}"
# Different words can describe the same defect. The explanation belongs to
# the decision, never to either finder's immutable pass.
null_a="$test_tmp/null-a.pass.json"
null_b="$test_tmp/null-b.pass.json"
confirmed="$test_tmp/confirmed.json"
jq '.payload.findings[0].evidence = "Missing null check before user.name"' "$pass_a" >"$null_a"
jq '.payload.findings[0].evidence = "Reading user.name throws for a null user"' "$pass_b" >"$null_b"
jq '.adjudications[0].match_reason = "Both reports trace the same unguarded name read when user is null."' "$grouped" >"$confirmed"
accept_context_case "an explained paraphrase shares one receipt" \
    adjudication "$confirmed" --pass "$null_b" --pass "$null_a" "${receipt_context[@]}"
run_context_case "paraphrases require the orchestrator's match rationale" \
    adjudication "$grouped" "match_reason" --pass "$null_a" --pass "$null_b"
# File-level findings share an anchor only when both passes explicitly
# supply null for the same path. The pass schemas validate each coordinate.
file_a="$test_tmp/file-a.pass.json"
file_b="$test_tmp/file-b.pass.json"
jq '.payload.findings[0].line = null' "$null_a" >"$file_a"
jq '.payload.findings[0].line = null' "$null_b" >"$file_b"
accept_context_case "an explained file-level paraphrase shares one receipt" \
    adjudication "$confirmed" --pass "$file_a" --pass "$file_b" "${receipt_context[@]}"
run_context_case "file-level paraphrases still need a reason" \
    adjudication "$grouped" "match_reason" --pass "$file_a" --pass "$file_b" "${receipt_context[@]}"
for mutation in '.line = 1' '.path = "other.md"'; do
    jq ".payload.findings[0] |= ($mutation)" "$file_b" >"$test_tmp/moved-file.pass.json"
    run_context_case "a file-level anchor must match exactly ($mutation)" \
        adjudication "$confirmed" "do not match" --pass "$file_a" --pass "$test_tmp/moved-file.pass.json" "${receipt_context[@]}"
done
for mutation in 'del(.line)' '.line = 0' '.line = 1.5' '.line = "null"' 'del(.path)' '.path = ""'; do
    jq ".payload.findings[0] |= ($mutation)" "$file_b" >"$test_tmp/invalid-anchor.pass.json"
    run_context_case "a match rationale cannot excuse an invalid pass coordinate ($mutation)" \
        adjudication "$confirmed" "invalid-anchor.pass.json is invalid" --pass "$file_a" --pass "$test_tmp/invalid-anchor.pass.json" "${receipt_context[@]}"
done
jq '.adjudications[0].match_reason = "  \t\n"' "$confirmed" >"$test_tmp/blank-match.json"
run_context_case "a blank match rationale is rejected" adjudication "$test_tmp/blank-match.json" "match_reason"
jq '.adjudications[0].match_reason = "Not a confidence decision."' \
    "$two_finder_dir/integration-adjudication.json" >"$test_tmp/integration-match.json"
run_context_case "integration decisions cannot carry match rationales" adjudication "$test_tmp/integration-match.json" "match_reason"
for mutation in '.path = "other.md"' '.line += 1' '.line = null'; do
    jq ".payload.findings[0] |= ($mutation)" "$null_b" >"$test_tmp/moved.pass.json"
    run_context_case "a rationale cannot join different locations ($mutation)" \
        adjudication "$confirmed" "do not match" --pass "$null_a" --pass "$test_tmp/moved.pass.json"
done
jq '.adjudications[0].sources[1] |= (.finder = "codex-cli" | .finding_id = "challenge-r1-codex-cli-2")' "$confirmed" >"$test_tmp/same-finder.json"
run_context_case "a rationale cannot join two reports from one finder" adjudication "$test_tmp/same-finder.json" "repeats a source finder"
# The third report matches A automatically. Joining A to B changes the
# membership of both decisions if the third report remains separate.
jq --slurpfile a "$null_a" '.payload.finder = "third" | .payload.findings[0] |=
    (.id = "challenge-r1-third-1" | .evidence = $a[0].payload.findings[0].evidence)' "$null_b" >"$test_tmp/third.pass.json"
three_passes=(--pass "$null_a" --pass "$null_b" --pass "$test_tmp/third.pass.json")
jq '.adjudications[0].sources += [{finding_id:"challenge-r1-third-1", finder:"third", reviewer_priority:"P2"}]' \
    "$confirmed" >"$test_tmp/whole-match.json"
accept_context_case "an explicit decision joins complete automatic groups" \
    adjudication "$test_tmp/whole-match.json" "${three_passes[@]}" "${receipt_context[@]}"
jq '.adjudications += [.adjudications[0] | del(.sources, .match_reason) | .finding_id = "challenge-r1-third-1" |
    .reviewer_priority = "P2" | .adjudicated_priority = "P2"]' "$confirmed" >"$test_tmp/split-match.json"
run_context_case "explaining the join alone does not explain the separated third report" \
    adjudication "$test_tmp/split-match.json" "match_reason" "${three_passes[@]}" "${receipt_context[@]}"
jq '.adjudications[1].match_reason = "The third report concerns a separate read on the same line."' \
    "$test_tmp/split-match.json" >"$test_tmp/explained-split.json"
accept_context_case "explained decisions may both separate and join suggested matches" \
    adjudication "$test_tmp/explained-split.json" "${three_passes[@]}" "${receipt_context[@]}"
# Separate the P1 from a suggestion and combine only the two actual P2s.
jq '.adjudications[0] as $all | .adjudications = [
    ($all | del(.sources) | .match_reason = "The P1 concerns the first read on this line."),
    ($all | .sources |= .[1:] | .finding_id = .sources[0].finding_id |
        .reviewer_priority = "P2" | .adjudicated_priority = "P2" |
        .match_reason = "Both P2s concern the second read on the same line.")]' \
    "$test_tmp/whole-match.json" >"$test_tmp/regrouped.json"
accept_context_case "a changed pair takes the strongest actual source with its own tie break" \
    adjudication "$test_tmp/regrouped.json" "${three_passes[@]}" "${receipt_context[@]}"
jq 'del(.adjudications[1].match_reason)' "$test_tmp/regrouped.json" >"$test_tmp/unexplained-pair.json"
run_context_case "a changed pair needs its own explanation" \
    adjudication "$test_tmp/unexplained-pair.json" "match_reason" "${three_passes[@]}" "${receipt_context[@]}"
jq '.adjudications[0] |= (.finding_id = .sources[1].finding_id | .reviewer_priority = "P2")' \
    "$grouped" >"$test_tmp/weaker-source.json"
run_context_case "using a weaker representative cannot hide a downgrade" \
    adjudication "$test_tmp/weaker-source.json" "strongest source"
# Generate invalid variants from the same valid grouped document. Feed the
# validator's actual path-specific diagnostics into the coverage check below.
for mutation in 'del(.finding_id)' 'del(.finder)' 'del(.reviewer_priority)' '.reviewer_priority = "P9"'; do
    jq ".adjudications[0].sources[1] |= ($mutation)" "$grouped" >"$test_tmp/invalid-source.json"
    if node "$validator" adjudication "$test_tmp/invalid-source.json" 2>>"$test_tmp/invalid-source.reason"; then
        fail "accepted invalid source ($mutation)"
    fi
done
run_context_case "a grouped source must exist in the supplied passes" \
    adjudication "$grouped" "absent from every --pass" --pass "$pass_a"
for mutation in '.evidence = "another defect"' '.line += 1' '.path = "other.md"'; do
    jq ".payload.findings[0] |= ($mutation)" "$pass_b" >"$test_tmp/distinct.pass.json"
    run_context_case "a different location or substance cannot be grouped ($mutation)" \
        adjudication "$grouped" "do not match" --pass "$pass_a" --pass "$test_tmp/distinct.pass.json"
done
jq '.adjudications[0].sources[1].reviewer_priority = "P3"' "$grouped" >"$test_tmp/drift.json"
run_context_case "every source retains its own priority" adjudication "$test_tmp/drift.json" \
    "does not match the pass finding" --pass "$pass_a" --pass "$pass_b"
jq '.adjudications[0].sources[1].finder = "other"' "$grouped" >"$test_tmp/foreign.json"
run_context_case "a fabricated source finder is rejected" adjudication "$test_tmp/foreign.json" "finder segment"
jq '.adjudications[0].sources[1].finding_id |= sub("r1"; "r2")' "$grouped" >"$test_tmp/later.json"
run_context_case "a source belongs to the same round" adjudication "$test_tmp/later.json" "names round 2"
jq '.adjudications += [.adjudications[0] | del(.sources) | .finding_id = "challenge-r1-coderabbit-1"]' \
    "$grouped" >"$test_tmp/double.json"
run_context_case "a secondary source cannot be adjudicated twice" adjudication "$test_tmp/double.json" "duplicate finding_id"
jq '[.adjudications[0].sources[1].finding_id]' "$grouped" >"$test_tmp/known-source.json"
run_context_case "earlier adjudications include secondary sources" adjudication "$grouped" \
    "already adjudicated" --known-adjudicated "$test_tmp/known-source.json"

# #635 challenge round 2: a challenge-stage round can now legitimately mix a
# pre-#635 reviewer pass with a #635 challenger one ACROSS DIFFERENT rounds
# (each stays internally single-role), but never WITHIN one round's own
# union — that would combine two different evidence contracts (challenger's
# attack_scenarios vs reviewer's absence of them) into one adjudication.
run_context_case \
    "a union adjudication mixing a reviewer pass and a challenger pass in one round is rejected" \
    adjudication \
    "$fixtures_dir/adjudication.schema/invalid/mixed-role-union-adjudication.json" \
    "a round aggregates passes from one role, never a mix" \
    --pass "$fixtures_dir/adjudication.schema/valid/mixed-role-reviewer.pass.json" \
    --pass "$fixtures_dir/adjudication.schema/valid/mixed-role-challenger.pass.json"

accept_context_case \
    "a settlement of a genuinely deferred finding is accepted" \
    run \
    "$fixtures_dir/run.schema/valid/settlement-of-deferred.json" \
    --adjudication "$settlement_cross_check_adjudication"

accept_context_case \
    "a ready-for-review run whose deferred finding IS settled is accepted" \
    run \
    "$fixtures_dir/run.schema/valid/ready-with-settled-deferral.json" \
    --adjudication "$settlement_cross_check_adjudication"

# harmon-devkit#961: receipts are part of the run record in every run-kind
# mode. The generic corpus loop above proves plain `run`; these explicit cases
# prove the receipt-required and receipt-binding modes accept the same records.
for receipt_fixture in \
    "$fixtures_dir/run.schema/valid/receipts-transition-only.json" \
    "$fixtures_dir/run.schema/valid/receipts-transition-pass.json" \
    "$fixtures_dir/run.schema/valid/receipts-transition-no-entered-at.json"; do
    accept_context_case \
        "a receipt-bearing run is accepted by run --receipt ($(basename "$receipt_fixture"))" \
        run \
        "$receipt_fixture" \
        --no-adjudications --receipt

    accept_context_case \
        "a receipt-bearing run is accepted by run --receipts ($(basename "$receipt_fixture"))" \
        run \
        "$receipt_fixture" \
        --no-adjudications --receipts "$receipt_fixture"
done

# Each item-shape violation is already rejected by plain `run` in the corpus
# loop. Exercise the two flag modes too and require their diagnostics to retain
# the receipt's array index rather than collapsing to an unlocated oneOf error.
for malformed_receipt in \
    receipts-unknown-kind \
    receipts-missing-stage \
    receipts-missing-file \
    receipts-extra-property; do
    malformed_file="$fixtures_dir/run.schema/invalid/$malformed_receipt.json"
    run_context_case \
        "$malformed_receipt is rejected by run --receipt with an indexed diagnostic" \
        run \
        "$malformed_file" \
        '$run.receipts[0]' \
        --no-adjudications --receipt

    run_context_case \
        "$malformed_receipt is rejected by run --receipts with an indexed diagnostic" \
        run \
        "$malformed_file" \
        '$run.receipts[0]' \
        --no-adjudications --receipts "$malformed_file"
done

receipts_not_array="$fixtures_dir/run.schema/invalid/receipts-not-array.json"
run_context_case \
    "a non-array receipts value is rejected by run --receipt" \
    run \
    "$receipts_not_array" \
    '$run.receipts' \
    --no-adjudications --receipt

run_context_case \
    "a non-array receipts value is rejected by run --receipts before binding" \
    run \
    "$receipts_not_array" \
    'has a non-array receipts field' \
    --no-adjudications --receipts "$receipts_not_array"

# harmon-devkit#821: --receipts strict mode — an adjudication whose stage has
# no transition receipt in the --receipts record is rejected; without the flag,
# the same fixture is accepted (the adjudication's stage IS in stage_transitions).
receipts_strict_adjudication="$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.adjudication.json"
receipts_strict_receipts="$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.receipts.json"
receipts_split_valid="$test_tmp/receipts-split-valid.json"
receipts_split_malformed="$test_tmp/receipts-split-malformed.json"
receipts_split_impossible="$test_tmp/receipts-split-impossible.json"

jq -n \
    --arg run_id "run-0821-receipts-strict" \
    '{run_id: $run_id, receipts: [{kind: "transition", stage: "challenge", entered_at: "2026-09-01T00:30:00Z"}]}' \
    >"$receipts_split_valid"
jq 'del(.receipts[0].stage)' "$receipts_split_valid" >"$receipts_split_malformed"
jq '.receipts[0].entered_at = "2026-02-30T00:00:00Z"' \
    "$receipts_split_valid" >"$receipts_split_impossible"

run_context_case \
    "a malformed independent --receipts entry is rejected with its index" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.json" \
    '$receipts.receipts[0]' \
    --adjudication "$receipts_strict_adjudication" \
    --receipts "$receipts_split_malformed"

run_context_case \
    "an impossible independent --receipts timestamp is rejected with its index" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.json" \
    '$receipts.receipts[0].entered_at' \
    --adjudication "$receipts_strict_adjudication" \
    --receipts "$receipts_split_impossible"

accept_context_case \
    "valid independent --receipts entries authorize their adjudication stage" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.json" \
    --adjudication "$receipts_strict_adjudication" \
    --receipts "$receipts_split_valid"

run_context_case \
    "an independent --receipts transition must name a stage the run entered" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.json" \
    '$receipts.receipts[0].stage' \
    --adjudication "$receipts_strict_adjudication" \
    --receipts "$fixtures_dir/run.schema/invalid/receipts-stage-not-visited.json"

run_context_case \
    "an --adjudication whose stage has no transition receipt is rejected in --receipts strict mode (#821)" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.json" \
    "has no transition receipt in the --receipts record" \
    --adjudication "$receipts_strict_adjudication" \
    --receipts "$receipts_strict_receipts"

accept_context_case \
    "the same adjudication is accepted without --receipts (default mode, stage is in stage_transitions) (#821)" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudication-not-in-receipts.json" \
    --adjudication "$receipts_strict_adjudication"

# harmon-devkit#685 (de-scoped receipt invariant, acceptance criterion 7):
# "every adjudicated round has a matching issue evidence marker
# (destination: issue, same stage/round); a `pr`-destination marker does not
# substitute". The two rejections and the acceptance above are one pair: the
# accepted fixture carries exactly the per-round issue marker the two
# rejected ones lack, so the check cannot be satisfied by an over-broad
# reading of either failure.
run_context_case \
    "a PROMOTED run with an adjudicated round and no issue evidence marker is rejected (#685)" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudicated-round-without-issue-evidence-marker.json" \
    'but no evidence marker with destination "issue" records it' \
    --adjudication "$settlement_cross_check_adjudication"

# The in-flight neighbour, and the reason the missing-marker half is gated on
# promotion at all: a run adjudicates a round and THEN publishes its evidence
# comment, so between those two writes the record legitimately holds the
# adjudication without the marker. settlement-of-deferred.json is that state
# (outcome: null) and must stay accepted — an unconditional rule would fault
# the normal sequence rather than an attack.
accept_context_case \
    "an UNPROMOTED run whose adjudicated round has not published its evidence yet is accepted (#685)" \
    run \
    "$fixtures_dir/run.schema/valid/settlement-of-deferred.json" \
    --adjudication "$settlement_cross_check_adjudication"

# The in-flight window is `outcome: null` specifically, not "not promoted".
# A capped/escalated/abandoned run has ENDED, and a capped run that never
# opened a PR relies on its issue comments as the only harvestable record it
# will ever have (Codex cloud-review cycle 1 on PR #800, confirmed).
run_context_case \
    "a CAPPED run with an adjudicated round and no issue evidence marker is rejected (#685)" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudicated-round-capped-without-issue-evidence-marker.json" \
    'required once the run has ended' \
    --adjudication "$settlement_cross_check_adjudication"

run_context_case \
    "a per-stage pr rollup marker does not substitute for the per-round issue comment (#685)" \
    run \
    "$fixtures_dir/run.schema/invalid/adjudicated-round-only-pr-evidence-marker.json" \
    'the per-round record belongs on the issue, and a pr comment never substitutes for it' \
    --adjudication "$settlement_cross_check_adjudication"

# Criterion 1 (harmon-devkit#2517): an abandoned run may substitute a recorded
# maintainer ruling for missing per-round issue evidence, while never relaxing
# non-abandoned outcomes, pr-only mismatches, or promotion/takeover gates.
TEST_TMP="$test_tmp" VALIDATOR="$validator" \
    CAPPED_FIXTURE="$fixtures_dir/run.schema/invalid/adjudicated-round-capped-without-issue-evidence-marker.json" \
    PROMOTED_FIXTURE="$fixtures_dir/run.schema/invalid/adjudicated-round-without-issue-evidence-marker.json" \
    PR_ONLY_FIXTURE="$fixtures_dir/run.schema/invalid/adjudicated-round-only-pr-evidence-marker.json" \
    ADJ_FIXTURE="$settlement_cross_check_adjudication" \
    node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'

const tmp = process.env.TEST_TMP
const validator = process.env.VALIDATOR
const adj = process.env.ADJ_FIXTURE
const canon = (v) => v === null || typeof v !== 'object' ? JSON.stringify(v)
  : Array.isArray(v) ? `[${v.map(canon).join(',')}]`
    : `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(',')}}`
const sha = (s) => createHash('sha256').update(s).digest('hex')
const reOutcome = (doc, outcome) => {
  const at = doc.outcome_transitions.at(-1).at
  const entry = { outcome, at }
  const digest = sha(canon({ ...entry, prev_digest: 'genesis' }))
  doc.outcome = outcome
  doc.outcome_transitions = [{ seq: 0, prev_digest: 'genesis', digest, ...entry }]
}
const validateRun = (name, doc) => {
  const path = `${tmp}/abandoned-ruling-${name}.json`
  writeFileSync(path, JSON.stringify(doc, null, 2))
  return spawnSync(process.execPath, [validator, 'run', path, '--adjudication', adj], { encoding: 'utf8' })
}
const rulingDigest = 'a'.repeat(64)
const rulingNote = (runId, digest = rulingDigest) =>
  `abandoned-without-round-evidence v1 sha256=${digest} [ruling dev-flow-v2/runs/${runId}/rulings/${digest} sha256=${digest}]`

const cappedBase = JSON.parse(readFileSync(process.env.CAPPED_FIXTURE, 'utf8'))
const abandonedNoRuling = structuredClone(cappedBase)
reOutcome(abandonedNoRuling, 'abandoned')
let r = validateRun('no-ruling', abandonedNoRuling)
assert.equal(r.status, 1, 'abandoned without ruling must still fail')
assert.match(r.stderr, /required once the run has ended/)

const abandonedWithRuling = structuredClone(abandonedNoRuling)
abandonedWithRuling.interventions.push({ kind: 'other', at: abandonedWithRuling.outcome_transitions[0].at, note: rulingNote(abandonedWithRuling.run_id) })
r = validateRun('with-ruling', abandonedWithRuling)
assert.equal(r.status, 0, `abandoned with recorded ruling should validate: ${r.stdout}${r.stderr}`)

const abandonedWrongRunId = structuredClone(abandonedNoRuling)
abandonedWrongRunId.interventions.push({ kind: 'other', at: abandonedWrongRunId.outcome_transitions[0].at, note: rulingNote('run-other-999') })
r = validateRun('wrong-run-id', abandonedWrongRunId)
assert.equal(r.status, 1)
assert.match(r.stderr, /required once the run has ended/)

const abandonedMismatchedDigest = structuredClone(abandonedNoRuling)
abandonedMismatchedDigest.interventions.push({
  kind: 'other',
  at: abandonedMismatchedDigest.outcome_transitions[0].at,
  note: `abandoned-without-round-evidence v1 sha256=${'a'.repeat(64)} [ruling dev-flow-v2/runs/${abandonedMismatchedDigest.run_id}/rulings/${'b'.repeat(64)} sha256=${'a'.repeat(64)}]`,
})
r = validateRun('mismatched-digest', abandonedMismatchedDigest)
assert.equal(r.status, 1)
assert.match(r.stderr, /required once the run has ended/)

const cappedWithRuling = structuredClone(cappedBase)
cappedWithRuling.interventions.push({ kind: 'other', at: cappedWithRuling.outcome_transitions[0].at, note: rulingNote(cappedWithRuling.run_id) })
r = validateRun('capped-with-ruling', cappedWithRuling)
assert.equal(r.status, 1)
assert.match(r.stderr, /abandoned-without-round-evidence ruling is permitted only when outcome is "abandoned"/)
assert.match(r.stderr, /required once the run has ended/)

const promotedWithRuling = JSON.parse(readFileSync(process.env.PROMOTED_FIXTURE, 'utf8'))
promotedWithRuling.interventions.push({ kind: 'other', at: promotedWithRuling.promotion.promoted_at, note: rulingNote(promotedWithRuling.run_id) })
r = validateRun('promoted-with-ruling', promotedWithRuling)
assert.equal(r.status, 1)
assert.match(r.stderr, /abandoned-without-round-evidence ruling is permitted only when outcome is "abandoned"/)

const abandonedWithPromotion = structuredClone(abandonedWithRuling)
abandonedWithPromotion.promotion = { head: 'b'.repeat(40), promoted_at: abandonedWithPromotion.outcome_transitions[0].at, gate_fingerprint: 'fp' }
r = validateRun('abandoned-with-promotion', abandonedWithPromotion)
assert.equal(r.status, 1)
assert.match(r.stderr, /present but outcome is "abandoned", not "ready-for-review"/)

const abandonedPrOnly = JSON.parse(readFileSync(process.env.PR_ONLY_FIXTURE, 'utf8'))
abandonedPrOnly.promotion = null
reOutcome(abandonedPrOnly, 'abandoned')
abandonedPrOnly.interventions.push({ kind: 'other', at: abandonedPrOnly.outcome_transitions[0].at, note: rulingNote(abandonedPrOnly.run_id) })
r = validateRun('abandoned-pr-only', abandonedPrOnly)
assert.equal(r.status, 1)
assert.match(r.stderr, /pr comment never substitutes for it/)

console.log('PASS: abandoned-run maintainer ruling substitutes for missing issue evidence only when outcome is abandoned and never satisfies promotion (harmon-devkit#2517)')
NODE

# --- Argument validation: fail closed, never silently skip a check --------

# A malformed --known-ids / --known-adjudicated file (valid JSON, but not an
# array of strings) must abort validation entirely rather than silently
# disable the check it was meant to feed — reuse any existing object-shaped
# fixture as "not an array".
not_an_array_file="$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json"

fail_closed_case() {
    local description="$1" kind="$2" file="$3" flag="$4" bad_file="$5" expected="$6"
    local out status=0
    out="$(node "$validator" "$kind" "$file" "$flag" "$bad_file" 2>&1)" || status=$?
    if [ "$status" -ne 1 ]; then
        fail "$description: expected exit 1, got $status: $out"
    fi
    case "$out" in
    *"$expected"*) ;;
    *) fail "$description failed for the wrong reason: $out" ;;
    esac
    echo "PASS: $description"
}

fail_closed_case \
    "a --known-ids file that is not a JSON array of strings fails closed" \
    reviewer \
    "$fixtures_dir/result.reviewer.schema/valid/single-finding-null-line.json" \
    --known-ids "$not_an_array_file" \
    "must be a JSON array of strings"

fail_closed_case \
    "a --known-adjudicated file that is not a JSON array of strings fails closed" \
    adjudication \
    "$adjudication_pass_dir/known-adjudicated-collision.json" \
    --known-adjudicated "$not_an_array_file" \
    "must be a JSON array of strings"

# --run-id and --initiated-by are a pair: one without the other is a usage
# error (exit 2), not a guaranteed (and misleading) mismatch rejection.
usage_error_case() {
    local description="$1"
    shift
    local out status=0
    out="$(node "$validator" "$@" 2>&1)" || status=$?
    if [ "$status" -ne 2 ]; then
        fail "$description: expected exit 2 (usage error), got $status: $out"
    fi
    echo "PASS: $description"
}

usage_error_case \
    "--run-id without --initiated-by is a usage error" \
    implementer "$fixtures_dir/result.implementer.schema/valid/completed.json" --run-id "run-0397-omator"

usage_error_case \
    "--initiated-by without --run-id is a usage error" \
    implementer "$fixtures_dir/result.implementer.schema/valid/completed.json" --initiated-by human

# harmon-devkit#1272 challenge round 1: stop-and-file is a
# filing or a decline, never a fix push.
cp "$fixtures_dir/adjudication.schema/valid/integration-checkpoint-round-2.json" "$test_tmp/remedy-fix.json"
node -e '
  const fs = require("node:fs");
  const doc = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  doc.adjudications[0].disposition = "fix";
  doc.adjudications[0].checkpoint.remedy = "stop-and-file";
  fs.writeFileSync(process.argv[1], JSON.stringify(doc));
' "$test_tmp/remedy-fix.json"
if out="$(node "$validator" adjudication "$test_tmp/remedy-fix.json" 2>&1)"; then
    fail "a stop-and-file remedy on a fix disposition: expected rejection, validator accepted it"
fi
case "$out" in
*"remedy stop-and-file requires disposition file or decline, found fix"*) ;;
*) fail "a stop-and-file remedy on a fix disposition was rejected for the wrong reason: $out" ;;
esac
echo "PASS: a stop-and-file remedy on a fix disposition is rejected"

# A malformed --pass file must fail immediately, naming the --pass file
# itself, before the primary document's own cross-checks ever run.
printf '%s' '{"payload":{"findings":[]}}' >"$test_tmp/malformed-pass.json"
if out="$(node "$validator" adjudication "$adjudication_pass_dir/pass-cross-check-missing-entry.json" \
    --pass "$test_tmp/malformed-pass.json" 2>&1)"; then
    fail "a malformed --pass file: expected rejection, validator accepted it"
fi
case "$out" in
*"--pass file $test_tmp/malformed-pass.json is invalid"*) ;;
*) fail "a malformed --pass file failed for the wrong reason: $out" ;;
esac
echo "PASS: a malformed --pass file fails immediately, naming the file"

# Same contract for --adjudication (run kind's own context flag).
printf '%s' '{"stage":"challenge"}' >"$test_tmp/malformed-adjudication.json"
if out="$(node "$validator" run "$fixtures_dir/run.schema/valid/settlement-of-deferred.json" \
    --adjudication "$test_tmp/malformed-adjudication.json" 2>&1)"; then
    fail "a malformed --adjudication file: expected rejection, validator accepted it"
fi
case "$out" in
*"--adjudication file $test_tmp/malformed-adjudication.json is invalid"*) ;;
*) fail "a malformed --adjudication file failed for the wrong reason: $out" ;;
esac
echo "PASS: a malformed --adjudication file fails immediately, naming the file"

# The validator must find its own schemas by its OWN location, not the
# caller's cwd — run each of these from $test_tmp, a directory with no
# ai/schemas of its own, using absolute paths for the validator and fixture.
if ! out="$(cd "$test_tmp" && node "$repo/$validator" implementer \
    "$repo/$fixtures_dir/result.implementer.schema/valid/completed.json" \
    --run-id "run-0397-omator" --initiated-by human 2>&1)"; then
    fail "default schemas dir from a different cwd: expected acceptance, got -> $out"
fi
echo "PASS: the validator resolves its schemas script-relatively, independent of the caller's cwd"

if ! out="$(cd "$test_tmp" && RESULT_SCHEMAS_DIR="$repo/$schemas_dir" node "$repo/$validator" implementer \
    "$repo/$fixtures_dir/result.implementer.schema/valid/completed.json" \
    --run-id "run-0397-omator" --initiated-by human 2>&1)"; then
    fail "RESULT_SCHEMAS_DIR override: expected acceptance, got -> $out"
fi
echo "PASS: RESULT_SCHEMAS_DIR overrides the default schemas directory"

if ! out="$(cd "$test_tmp" && node "$repo/$validator" implementer \
    "$repo/$fixtures_dir/result.implementer.schema/valid/completed.json" \
    --run-id "run-0397-omator" --initiated-by human --schemas-dir "$repo/$schemas_dir" 2>&1)"; then
    fail "--schemas-dir override: expected acceptance, got -> $out"
fi
echo "PASS: --schemas-dir overrides the default schemas directory"

if ! out="$(cd "$test_tmp" && RESULT_SCHEMAS_DIR="/nonexistent-dir-xyz" node "$repo/$validator" implementer \
    "$repo/$fixtures_dir/result.implementer.schema/valid/completed.json" \
    --schemas-dir "$repo/$schemas_dir" 2>&1)"; then
    fail "--schemas-dir should win over a conflicting RESULT_SCHEMAS_DIR: got -> $out"
fi
echo "PASS: --schemas-dir wins over a conflicting RESULT_SCHEMAS_DIR"

# --receipt: without it, an omitted context flag simply skips the checks it
# would have fed, and the success message says so; with it, every context
# flag applicable to <kind> is required, naming each missing one.
reviewer_receipt_fixture="$fixtures_dir/result.reviewer.schema/valid/single-finding-null-line.json"
reviewer_receipt_run_id="run-2150-single-finding-null-line"
empty_ids_file="$test_tmp/empty-ids.json"
printf '[]' >"$empty_ids_file"

out="$(node "$validator" reviewer "$reviewer_receipt_fixture" 2>&1)" || fail "reviewer with no context flags should still be accepted: $out"
case "$out" in
*"context skipped: --known-ids, --run-id"*) ;;
*) fail "the success message should name every applicable flag that was skipped, got: $out" ;;
esac
echo "PASS: the success message names every applicable context flag left unsupplied"

out="$(node "$validator" reviewer "$reviewer_receipt_fixture" \
    --run-id "$reviewer_receipt_run_id" --initiated-by human --known-ids "$empty_ids_file" 2>&1)" ||
    fail "reviewer with every applicable flag supplied should be accepted: $out"
case "$out" in
*"context skipped"*) fail "no context was actually skipped, the message should not claim otherwise: $out" ;;
esac
echo "PASS: the success message omits 'context skipped' once every applicable flag is supplied"

receipt_status=0
out="$(node "$validator" reviewer "$reviewer_receipt_fixture" --receipt 2>&1)" || receipt_status=$?
[ "$receipt_status" -eq 2 ] || fail "--receipt with no context flags: expected exit 2 (usage error), got $receipt_status: $out"
case "$out" in
*"--receipt requires --known-ids"*"--receipt requires --run-id"*) ;;
*) fail "--receipt's usage error should name every missing applicable flag, got: $out" ;;
esac
echo "PASS: --receipt's usage error names every missing applicable flag"

accept_context_case \
    "--receipt is satisfied once every applicable reviewer flag is supplied" \
    reviewer "$reviewer_receipt_fixture" \
    --receipt --run-id "$reviewer_receipt_run_id" --initiated-by human --known-ids "$empty_ids_file"

# challenger shares reviewer's exact CONTEXT_FLAGS shape (--known-ids,
# --run-id/--initiated-by) since it shares checkFindingIds — one round-trip
# smoke test proves the wiring, not a full repeat of every reviewer case above.
challenger_receipt_fixture="$fixtures_dir/result.challenger.schema/valid/single-finding-null-line.json"
challenger_receipt_run_id="run-4002-single-finding-null-line"

out="$(node "$validator" challenger "$challenger_receipt_fixture" 2>&1)" || fail "challenger with no context flags should still be accepted: $out"
case "$out" in
*"context skipped: --known-ids, --run-id"*) ;;
*) fail "the challenger success message should name every applicable flag that was skipped, got: $out" ;;
esac
echo "PASS: the success message names every applicable context flag left unsupplied (challenger)"

accept_context_case \
    "--receipt is satisfied once every applicable challenger flag is supplied" \
    challenger "$challenger_receipt_fixture" \
    --receipt --run-id "$challenger_receipt_run_id" --initiated-by human --known-ids "$empty_ids_file"

usage_error_case \
    "--receipt on an adjudication with none of --pass, --known-adjudicated, or --run-id is a usage error" \
    adjudication "$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json" --receipt

run_context_case \
    "an adjudication document naming a run_id other than the given --run-id is rejected" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json" \
    "is not the active run" \
    --run-id "wrong-run-id" --initiated-by human

accept_context_case \
    "an adjudication document naming the given --run-id is accepted" \
    adjudication \
    "$fixtures_dir/adjudication.schema/valid/omator-397-challenge-r1-adjudication.json" \
    --run-id "omator-397" --initiated-by human

usage_error_case \
    "--receipt on a run record without --adjudication is a usage error" \
    run "$fixtures_dir/run.schema/valid/fresh-kickoff.json" --receipt

usage_error_case \
    "--receipt on an integrator result without --known-ids or --run-id is a usage error" \
    integrator "$fixtures_dir/result.integrator.schema/valid/verdict-clean.json" --receipt

# A schema-valid pending report is useful while an integrator is waiting for
# CI, but receipt mode is the durable admission boundary.  Keep the bare
# validator permissive for that truthful diagnostic and refuse its promotion
# to immutable evidence only when every receipt context flag is present.
pending_integrator_receipt="$test_tmp/pending-integrator-receipt.json"
jq '.payload.checks[0].bucket = "pending" | .payload.verdict = "pending" | .payload.codex_cycle.exit_code = 11 | del(.payload.codex_cycle.accepted, .payload.applied_dispositions)' \
    "$fixtures_dir/result.integrator.schema/valid/verdict-clean.json" >"$pending_integrator_receipt"
node "$validator" integrator "$pending_integrator_receipt" >/dev/null ||
    fail "a pending integrator diagnostic should remain schema-valid outside receipt mode"
run_context_case \
    "a strict integrator receipt requires live authentication context" \
    integrator "$pending_integrator_receipt" \
    "--receipt requires --codex-repo-dir" \
    --receipt --run-id "run-4001-verdict-clean" --initiated-by human --known-ids "$empty_ids_file"

# Receipt mode must reject incomplete observations wherever they appear.  The
# auth context is intentionally unreachable here: terminality is a local,
# shared admission invariant, so strict validation must fail before attempting
# to authenticate a checker state for a pending finder or transient Codex read.
unreachable_integrator_record="$test_tmp/unreachable-run.json"
printf '%s\n' '{"run_id":"unreachable"}' >"$unreachable_integrator_record"
pending_finder_receipt="$test_tmp/pending-finder-integrator-receipt.json"
jq '.run = {run_id:"run-4004-completed-observation",initiated_by:"human"}
  | .payload.verdict = "findings"
  | .payload.findings = [{id:"integration-r1-human-1",body:"human finding",source_id:"1004"}]
  | .payload.finder_cycles = [{finder:"coderabbit-cloud",head:.head,cycle:1,attempt:1,exit_code:11}]
  | del(.payload.applied_dispositions)' \
    "$fixtures_dir/result.integrator.schema/valid/verdict-clean.json" >"$pending_finder_receipt"
run_context_case \
    "a strict integrator receipt rejects a pending finder even with findings" \
    integrator "$pending_finder_receipt" \
    "finder_cycles[0] (coderabbit-cloud): checker exit_code 11 is not a completed observation" \
    --receipt --run-id "run-4004-completed-observation" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$unreachable_integrator_record" --codex-state "$test_tmp/unreachable-state.json" --codex-repo-dir "$test_tmp"

transient_codex_receipt="$test_tmp/transient-codex-integrator-receipt.json"
jq '.run = {run_id:"run-4004-completed-observation",initiated_by:"human"}' \
    "$fixtures_dir/result.integrator.schema/valid/transient-read-with-finding-findings.json" >"$transient_codex_receipt"
run_context_case \
    "a strict integrator receipt rejects a transient Codex read even with findings" \
    integrator "$transient_codex_receipt" \
    "codex_cycle: checker exit_code 16 is not a completed observation" \
    --receipt --run-id "run-4004-completed-observation" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$unreachable_integrator_record" --codex-state "$test_tmp/unreachable-state.json" --codex-repo-dir "$test_tmp"

# A cap-zero/null cycle has no live checker state to authenticate. It must
# still supply the retained run record, whose adjacent policy is the evidence
# that Codex was disabled; requiring a dummy state file would turn the strict
# boundary into an invitation to fabricate one. Conversely, an effective
# selection only ADDS finders to the policy's configured set: selecting another
# finder may not silently waive configured codex-cloud.
null_cycle_receipt="$test_tmp/null-cycle-integrator-receipt.json"
cp "$fixtures_dir/result.integrator.schema/valid/codex-cycle-null.json" "$null_cycle_receipt"
receipt_context_dir="$test_tmp/null-cycle-receipt-context"
mkdir -p "$receipt_context_dir"
null_cycle_record="$receipt_context_dir/run.json"
cat >"$null_cycle_record" <<'JSON'
{"run_id":"run-4003-codex-cycle-null"}
JSON
resolve_receipt_policy "$receipt_context_dir/policy.json" 0
accept_context_case \
    "a strict cap-zero/null integrator receipt authenticates its retained policy without checker state" \
    integrator "$null_cycle_receipt" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"

# Keep the full rollup in the receipt (harmon-init#2243). The Actions
# fallback also marks rows required=false when requiredness is unknown.
advisory_receipt="$test_tmp/advisory-receipt.json"
receipt_args=(--receipt --run-id run-4003-codex-cycle-null --initiated-by human --known-ids "$empty_ids_file" --integrator-record "$null_cycle_record")
jq '.payload.checks += [
  {name:"macos-bash-compat",bucket:"cancel",run_id:"1005",required:false},
  {name:"advisory",bucket:"fail",run_id:"1006",required:false}
]' "$null_cycle_receipt" >"$advisory_receipt"
accept_context_case \
    "terminal advisory failures coexist with passing required checks" \
    integrator "$advisory_receipt" "${receipt_args[@]}"
jq '.payload.checks[].required = false' "$advisory_receipt" >"$test_tmp/unknown-required.json"
run_context_case \
    "an unclassified rollup cannot excuse terminal failures" \
    integrator "$test_tmp/unknown-required.json" "incompatible with verdict clean" "${receipt_args[@]}"
jq '.payload.checks[1].required = true' "$advisory_receipt" >"$test_tmp/required-cancel.json"
run_context_case \
    "a canceled required job still blocks despite a passing sibling" \
    integrator "$test_tmp/required-cancel.json" 'is required but has bucket "cancel"' "${receipt_args[@]}"
jq '.payload.checks[1].bucket = "pending"' "$advisory_receipt" >"$test_tmp/advisory-pending.json"
run_context_case \
    "a pending advisory job is not a terminal observation" \
    integrator "$test_tmp/advisory-pending.json" "incompatible with verdict clean" "${receipt_args[@]}"

selected_other_record="$receipt_context_dir/selected-other-run.json"
printf '%s\n' '{"run_id":"run-4003-codex-cycle-null","finder_selection":[{"stage":"integration","effective":["other-finder"]}]}' >"$selected_other_record"
accept_context_case \
    "a selected non-Codex finder opens no cycle under cap zero" \
    integrator "$null_cycle_receipt" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$selected_other_record"

resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 0 selected-codex
jq -e '.rounds.integration == 0 and (.stages.integration.finders | index("coderabbit-cloud") != null)' \
    "$receipt_context_dir/policy.json" >/dev/null || fail "cap-zero policy omitted the configured non-Codex finder"
accept_context_case \
    "a configured non-Codex finder opens no cycle under cap zero" \
    integrator "$null_cycle_receipt" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"
resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 1 selected-codex
run_context_case \
    "a configured non-Codex finder still requires evidence with positive integration capacity" \
    integrator "$null_cycle_receipt" \
    "finder_cycles: required finder coderabbit-cloud has no reported cycle" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"
resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 1 gates-false
run_context_case \
    "a selected non-Codex finder still requires evidence with positive integration capacity" \
    integrator "$null_cycle_receipt" \
    "finder_cycles: required finder other-finder has no reported cycle" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$selected_other_record"

resolve_receipt_policy "$receipt_context_dir/policy.json" 1 after-ci
run_context_case \
    "an added integration finder cannot waive configured codex-cloud for a null receipt" \
    integrator "$null_cycle_receipt" \
    "null is allowed only when the recorded resolved integration/finder policy disables Codex" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$selected_other_record"

resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 1 gates-false
accept_context_case \
    "a gates-false Codex finder from the resolved policy permits a null receipt" \
    integrator "$null_cycle_receipt" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"

resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 1 budget-zero
accept_context_case \
    "a budget-zero Codex finder from the resolved policy permits a null receipt" \
    integrator "$null_cycle_receipt" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"

resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 1 explicit-required
run_context_case \
    "an explicitly required Codex finder still rejects a null receipt" \
    integrator "$null_cycle_receipt" \
    "null is allowed only when the recorded resolved integration/finder policy disables Codex" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"

selected_codex_record="$receipt_context_dir/selected-codex-run.json"
printf '%s\n' '{"run_id":"run-4003-codex-cycle-null","finder_selection":[{"stage":"integration","effective":["codex-cloud"]}]}' >"$selected_codex_record"
resolve_receipt_policy_variant "$receipt_context_dir/policy.json" 1 selected-codex
run_context_case \
    "a selected Codex finder adds to the resolved policy and rejects a null receipt" \
    integrator "$null_cycle_receipt" \
    "null is allowed only when the recorded resolved integration/finder policy disables Codex" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$selected_codex_record"

# A required-Codex terminal CI failure is a blocked diagnostic, never a
# completed immutable receipt. The policy timing does not waive that boundary.
after_ci_failure_receipt="$test_tmp/after-ci-failure-integrator-receipt.json"
jq '
  .payload.verdict = "findings"
  | .payload.checks[0].bucket = "fail"
  | .payload.findings = [{id:"integration-r1-human-1",body:"required build failed",source_id:"1004"}]
  | del(.payload.applied_dispositions)
' "$null_cycle_receipt" >"$after_ci_failure_receipt"
resolve_receipt_policy "$receipt_context_dir/policy.json" 1 after-ci
run_context_case \
    "a strict after-ci required-check failure remains outside completed receipts" \
    integrator "$after_ci_failure_receipt" \
    "required-Codex failures remain blocked diagnostics, not completed receipts" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"
resolve_receipt_policy "$receipt_context_dir/policy.json" 1 after-ci-first
run_context_case \
    "after-ci-first keeps a failed first integration head outside completed receipts" \
    integrator "$after_ci_failure_receipt" \
    "required-Codex failures remain blocked diagnostics, not completed receipts" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"
jq '.payload.checks[0].bucket = "pending"' "$after_ci_failure_receipt" >"$test_tmp/pending-after-ci-receipt.json"
run_context_case \
    "a pending after-ci receipt cannot use the failed-check null-cycle admission" \
    integrator "$test_tmp/pending-after-ci-receipt.json" \
    "pending checks cannot be admitted as an integrator receipt" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"

# Identity is checked before every null-cycle return, including cap zero.
foreign_null_cycle_record="$test_tmp/foreign-null-cycle-run.json"
printf '%s\n' '{"run_id":"foreign-run"}' >"$foreign_null_cycle_record"
cp "$receipt_context_dir/policy.json" "$test_tmp/policy.json"
run_context_case \
    "a null-cycle receipt refuses a retained record for another run before evaluating its waiver" \
    integrator "$null_cycle_receipt" \
    "integrator authentication record does not name this envelope run" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$foreign_null_cycle_record"

rm "$receipt_context_dir/policy.json"
run_context_case \
    "a strict null-cycle receipt refuses an absent retained policy" \
    integrator "$null_cycle_receipt" \
    "cannot read the recorded resolved policy" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"
printf '{not json\n' >"$receipt_context_dir/policy.json"
run_context_case \
    "a strict null-cycle receipt refuses a malformed retained policy" \
    integrator "$null_cycle_receipt" \
    "cannot read the recorded resolved policy" \
    --receipt --run-id "run-4003-codex-cycle-null" --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record"

run_context_case \
    "an integrator finding id colliding with --known-ids is rejected" \
    integrator \
    "$fixtures_dir/result.integrator.schema/invalid/known-ids-collision.json" \
    "collides with a finding already in the run" \
    --known-ids "$fixtures_dir/result.integrator.schema/invalid/known-ids-collision.known-ids.json"

accept_context_case \
    "an integrator finding id absent from --known-ids is accepted" \
    integrator \
    "$fixtures_dir/result.integrator.schema/invalid/known-ids-collision.json" \
    --known-ids "$empty_ids_file"

run_context_case \
    "an applied_dispositions finding_id absent from both current findings and --known-ids is rejected" \
    integrator \
    "$fixtures_dir/result.integrator.schema/invalid/applied-dispositions-unknown-finding-id.json" \
    "is neither one of this payload's own findings nor in --known-ids" \
    --known-ids "$empty_ids_file"

accept_context_case \
    "an applied_dispositions finding_id present in --known-ids (an earlier cycle's finding) is accepted" \
    integrator \
    "$fixtures_dir/result.integrator.schema/invalid/applied-dispositions-unknown-finding-id.json" \
    --known-ids "$fixtures_dir/result.integrator.schema/invalid/applied-dispositions-unknown-finding-id.known-ids.json"

# harmon-devkit#685 (de-scoped receipt invariant, acceptance criterion 10):
# "nested integrator passes' applied_dispositions ids are validated against
# the run's known finding universe". The --known-ids pair above is the full
# check; this pair is the half that needs no run context at all, so it holds
# on the flagless path too — an integration finding from a round LATER than
# this pass's own integration_round cannot be in any run's universe, while
# one from an earlier round (and any challenge/review round, which counts a
# different stage's rounds entirely) is ordinary and must stay accepted.
run_context_case \
    "an applied_dispositions id naming a later integration round than this pass is rejected without --known-ids (#685)" \
    integrator \
    "$fixtures_dir/result.integrator.schema/invalid/applied-dispositions-future-integration-round.json" \
    "later than this pass's own integration_round"

accept_context_case \
    "an applied_dispositions id naming an earlier integration round, or any challenge round, stays accepted (#685)" \
    integrator \
    "$fixtures_dir/result.integrator.schema/valid/applied-dispositions-earlier-integration-round.json"

run_context_case \
    "a clean-verdict defer on a --known-ids finding is rejected exactly like a defer on the payload's own findings" \
    integrator \
    "$fixtures_dir/result.integrator.schema/invalid/clean-verdict-known-id-defer.json" \
    "incompatible with verdict clean, even when supplied via --known-ids" \
    --known-ids "$fixtures_dir/result.integrator.schema/invalid/clean-verdict-known-id-defer.known-ids.json"

usage_error_case \
    "--no-adjudications and --adjudication together are a usage error" \
    run "$fixtures_dir/run.schema/valid/fresh-kickoff.json" \
    --no-adjudications --adjudication "$settlement_cross_check_adjudication"

accept_context_case \
    "--receipt is satisfied for a fresh kickoff run by --no-adjudications" \
    run "$fixtures_dir/run.schema/valid/fresh-kickoff.json" --receipt --no-adjudications

accept_context_case \
    "--receipt is satisfied for a ready-for-review run that never adjudicated anything" \
    run "$fixtures_dir/run.schema/valid/ready-with-no-adjudications.json" --receipt --no-adjudications

run_context_case \
    "--no-adjudications rejects any existing settlement, since nothing can have adjudicated it" \
    run \
    "$fixtures_dir/run.schema/valid/ready-with-settled-deferral.json" \
    "is not adjudicated in any supplied --adjudication document" \
    --no-adjudications

# --- Coverage: every required field and every enum has an invalid fixture --
# Walks each schema file's own required[]/enum[] declarations (following
# properties/items/$ref/$defs — the only containers this family's schemas
# use) and cross-checks that the schema's invalid/*.reason corpus names each
# one, so "mutation tests per required field and per enum" is verified
# rather than merely hand-curated. Each requirement/enum is keyed by its
# FULL schema path (e.g. "adjudications[].override.reason"), matching the
# validator's own error-location format, not by its bare property name —
# two different properties sharing a name at different paths in the same
# schema (adjudication.schema.json has a bare `reason` on every entry AND
# a nested `override.reason`) must not let one satisfy coverage for the
# other. The path is turned into a regex ([] -> \[\d+\] for array items) and
# matched against the actual "$loc: missing required property X" / "$loc:
# must be one of" text the validator prints — i.e. this checks that the
# .reason corpus quotes an error at THIS path, not merely that the words
# appear somewhere in the corpus. Include the generated source mutations.
node --input-type=module - "$schemas_dir" "$fixtures_dir" "$test_tmp/invalid-source.reason" <<'NODE'
import { readFileSync, readdirSync, existsSync } from 'node:fs'
import path from 'node:path'

const [schemasDir, fixturesDir, sourceReasons] = process.argv.slice(2)

const DIR_TO_SCHEMA = {
  'result.envelope.schema': ['result.envelope.schema.json', '$result'],
  'result.implementer.schema': ['result.implementer.schema.json', '$result.payload'],
  'result.challenger.schema': ['result.challenger.schema.json', '$result.payload'],
  'result.reviewer.schema': ['result.reviewer.schema.json', '$result.payload'],
  'result.integrator.schema': ['result.integrator.schema.json', '$result.payload'],
  'adjudication.schema': ['adjudication.schema.json', '$adjudication'],
  'run.schema': ['run.schema.json', '$run']
}

function resolveRef(root, ref) {
  if (typeof ref !== 'string' || !ref.startsWith('#/')) return undefined
  return ref
    .slice(2)
    .split('/')
    .reduce((node, part) => (node && typeof node === 'object' ? node[part] : undefined), root)
}

// collect ROOT SCHEMA CURRENT_PATH — CURRENT_PATH is the location of the
// object SCHEMA itself describes (starts at the schema's own root
// location, e.g. "$adjudication" or "$result.payload").
function collect(root, schema, currentPath, required, enums, seen) {
  if (schema === null || typeof schema !== 'object' || Array.isArray(schema)) return
  if (schema.$ref) {
    const target = resolveRef(root, schema.$ref)
    if (target) collect(root, target, currentPath, required, enums, seen)
    return
  }
  if (seen.has(schema)) return
  seen.add(schema)
  // Self-check at CURRENT_PATH, not just from the parent's properties loop:
  // a type-conditional field (e.g. adjudication.schema.json's
  // reviewer_priority, {type: [string,null], if: {type: string}, then:
  // {enum: [...]}}) puts its enum inside `then`, still describing the SAME
  // location — if/then/else recurse at the SAME currentPath below for
  // exactly this reason, so the enum must be attributed there too, not
  // only when a schema node is reached directly as a named property.
  if (Array.isArray(schema.enum) && schema.enum.some((v) => v !== null)) {
    enums.add(currentPath)
  }
  for (const name of schema.required ?? []) {
    required.add(JSON.stringify({ parent: currentPath, name }))
  }
  for (const [key, child] of Object.entries(schema.properties ?? {})) {
    collect(root, child, `${currentPath}.${key}`, required, enums, seen)
  }
  if (schema.items) collect(root, schema.items, `${currentPath}[]`, required, enums, seen)
  for (const child of schema.oneOf ?? []) {
    collect(root, child, currentPath, required, enums, seen)
  }
  for (const key of ['if', 'then', 'else']) {
    if (schema[key]) collect(root, schema[key], currentPath, required, enums, seen)
  }
}

function escapeRegExp(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

// pathRegexFragment PATH — PATH with literal regex metacharacters escaped
// and every "[]" (an array item, index unknown at schema-walk time) turned
// into a digit wildcard, so it matches the validator's real "[N]" location
// segment for whatever N a fixture's violating item happens to sit at.
function pathRegexFragment(p) {
  return p
    .split(/(\[\])/g)
    .map((part) => (part === '[]' ? '\\[\\d+\\]' : escapeRegExp(part)))
    .join('')
}

// checkCoverage — pure function of the collected requirement/enum sets and
// the corpus's .reason text; returns one failure message per uncovered
// item. Kept separate from disk I/O so the self-test below can call it
// directly against a synthetic (fixture-free) reasons string.
function checkCoverage(schemaFile, required, enums, reasonsText) {
  const failures = []
  for (const raw of required) {
    const { parent, name } = JSON.parse(raw)
    const re = new RegExp(`${pathRegexFragment(parent)}: missing required property ${escapeRegExp(name)}\\b`)
    if (!re.test(reasonsText)) {
      failures.push(`${schemaFile}: no invalid fixture covers missing required property '${name}' at '${parent}'`)
    }
  }
  for (const fullPath of enums) {
    const re = new RegExp(`${pathRegexFragment(fullPath)}: must be one of`)
    if (!re.test(reasonsText)) {
      failures.push(`${schemaFile}: no invalid fixture covers an enum violation at '${fullPath}'`)
    }
  }
  return failures
}

function reasonsTextFor(dir) {
  const sourceDirs = [dir]
  // Role payloads also appear inside the composed envelope fixture corpus.
  // Reuse those diagnostics for nested role-field coverage so a new shared
  // payload property need not duplicate whole envelopes under each role.
  if (dir === 'result.challenger.schema' || dir === 'result.reviewer.schema') {
    sourceDirs.push('result.envelope.schema')
  }
  let reasons = dir === 'adjudication.schema' ? readFileSync(sourceReasons, 'utf8') : ''
  for (const sourceDir of sourceDirs) {
    const invalidDir = path.join(fixturesDir, sourceDir, 'invalid')
    if (existsSync(invalidDir)) {
      for (const entry of readdirSync(invalidDir)) {
        if (entry.endsWith('.reason')) reasons += `${readFileSync(path.join(invalidDir, entry), 'utf8')}\n`
      }
    }
  }
  return reasons
}

// Negative self-test FIRST: prove checkCoverage actually fails when
// coverage is missing, against a REAL schema's REAL requirement/enum set,
// before trusting it to pass the real corpus below. Without this, a
// checker that always reports "complete" (the exact bug this replaces —
// the old version split each entry into individual characters and matched
// on the first one, which was satisfied by nearly anything) would go
// uncaught by its own test suite.
{
  const [schemaFile] = DIR_TO_SCHEMA['adjudication.schema']
  const schema = JSON.parse(readFileSync(path.join(schemasDir, schemaFile), 'utf8'))
  const required = new Set()
  const enums = new Set()
  collect(schema, schema, '$adjudication', required, enums, new Set())
  if (required.size === 0 || enums.size === 0) {
    console.error('FAIL: self-test: adjudication.schema.json unexpectedly has no required fields or enums to test with')
    process.exit(1)
  }
  const emptyCorpusFailures = checkCoverage(schemaFile, required, enums, '')
  if (emptyCorpusFailures.length !== required.size + enums.size) {
    console.error(
      `FAIL: self-test: checkCoverage against an EMPTY fixture corpus should report all ${required.size + enums.size} items uncovered, reported ${emptyCorpusFailures.length} — the checker is not actually checking anything`
    )
    process.exit(1)
  }
  // And the inverse: the REAL corpus must not ALSO fail against this same
  // schema's requirements — proves the self-test's "empty" case and the
  // real case actually exercise the same code path with different inputs,
  // not two independently-broken checks that coincidentally agree.
  const realFailures = checkCoverage(schemaFile, required, enums, reasonsTextFor('adjudication.schema'))
  if (realFailures.length >= emptyCorpusFailures.length) {
    console.error(
      'FAIL: self-test: the real fixture corpus covers no more than an empty corpus would — checkCoverage is not path-sensitive'
    )
    process.exit(1)
  }
  console.log(
    `PASS: coverage self-test (empty corpus: ${emptyCorpusFailures.length}/${emptyCorpusFailures.length} uncovered, real corpus: ${realFailures.length} uncovered)`
  )
}

let failures = 0
for (const [dir, [schemaFile, rootLocation]] of Object.entries(DIR_TO_SCHEMA)) {
  const schema = JSON.parse(readFileSync(path.join(schemasDir, schemaFile), 'utf8'))
  const required = new Set()
  const enums = new Set()
  collect(schema, schema, rootLocation, required, enums, new Set())

  const schemaFailures = checkCoverage(schemaFile, required, enums, reasonsTextFor(dir))
  for (const message of schemaFailures) console.error(`FAIL: ${message}`)
  failures += schemaFailures.length
  if (schemaFailures.length === 0) console.log(`PASS: ${schemaFile} required/enum coverage complete`)
}
process.exit(failures === 0 ? 0 : 1)
NODE

echo "result schemas conformance OK"

# Atomic publisher: invalid writes preserve the exact old bytes, successful
# writes advance seq, and a competing publisher cannot overwrite the file.
node --input-type=module - "$test_tmp" "$validator" <<'NODE'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
const [dir, validator] = process.argv.slice(2)
const writer = path.join(path.dirname(validator), 'lane-status.mjs')
const file = path.join(dir, 'lane-status-a1.json')
const common = ['set', '--file', file, '--stage', 'challenge', '--round', '1', '--head', 'a'.repeat(40), '--summary', 'Waiting for ruling']
function set(args, expected = 0) {
  const result = spawnSync(process.execPath, [writer, ...common, ...args], { encoding: 'utf8' })
  assert.equal(result.status, expected, result.stderr)
}
set(['--state', 'working', '--seq', '2'], 1)
assert.equal(fs.existsSync(file), false)
set(['--state', 'working'])
const first = fs.readFileSync(file, 'utf8')
for (const args of [['--state', 'unknown'], ['--state', 'decision-request'], ['--state', 'working', '--seq', '1'], ['--state', 'working', '--seq', '3']]) {
  set(args, 1)
  assert.equal(fs.readFileSync(file, 'utf8'), first)
}
const candidate = path.join(dir, 'unchanged-status.json')
fs.writeFileSync(candidate, first)
const unchanged = spawnSync(process.execPath, [validator, 'lane-status', candidate, '--prev', file], { encoding: 'utf8' })
assert.equal(unchanged.status, 1)
assert.match(unchanged.stderr, /increase by exactly 1/)
set(['--state', 'decision-request', '--request-id', 'DR-7'])
assert.equal(JSON.parse(fs.readFileSync(file)).seq, 2)
set(['--state', 'working'])
assert.equal(JSON.parse(fs.readFileSync(file)).request_id, undefined)
assert.equal(JSON.parse(fs.readFileSync(file)).seq, 3)
const latest = fs.readFileSync(file, 'utf8')
fs.writeFileSync(`${file}.lock`, 'held')
set(['--state', 'blocked'], 1)
assert.equal(fs.readFileSync(file, 'utf8'), latest)
fs.unlinkSync(`${file}.lock`)
fs.writeFileSync(file, '{invalid')
set(['--state', 'working'], 1)
assert.equal(fs.readFileSync(file, 'utf8'), '{invalid')
assert.deepEqual(fs.readdirSync(dir).filter(name => name.startsWith('.lane-status-a1.json.')), [])
console.log('PASS: lane status sequence and atomic publication')
NODE

# The documented strict null-cycle invocation needs the retained policy proof.
resolve_receipt_policy "$receipt_context_dir/policy.json" 0
node "$validator" integrator "$null_cycle_receipt" \
    --receipt --run-id run-4003-codex-cycle-null --initiated-by human --known-ids "$empty_ids_file" \
    --integrator-record "$null_cycle_record" >/dev/null || fail "documented null-cycle invocation failed"
null_missing_rc=0
null_missing_output="$(node "$validator" integrator "$null_cycle_receipt" \
    --receipt --run-id run-4003-codex-cycle-null --initiated-by human --known-ids "$empty_ids_file" 2>&1)" || null_missing_rc=$?
[ "$null_missing_rc" -eq 2 ] || fail "missing null-cycle record returned $null_missing_rc"
grep -Fxq -- 'validate-result-schemas: --receipt requires --integrator-record for kind integrator' <<<"$null_missing_output" || fail "missing null-cycle record was not named"
echo 'PASS: documented strict null-cycle invocation and missing record'

# A takeover appends recovery evidence without laundering the lane outcome.
TAKEOVER_TEST_DIR="$test_tmp" node --input-type=module <<'NODE'
import {readFileSync,writeFileSync} from 'node:fs'
import {chainDigest} from './ai/skills/universal/dev-flow-support/assets/run-record.mjs'
const dir=process.env.TAKEOVER_TEST_DIR
const r=JSON.parse(readFileSync('ai/schemas/fixtures/run.schema/valid/further-along.json'))
r.outcome='escalated';r.promotion=null
r.stage_transitions.at(-1).exit='tooling blocker'
const terminal={outcome:'escalated',at:'2026-10-01T00:00:00Z'}
r.outcome_transitions=[{seq:0,...terminal,prev_digest:'genesis',digest:chainDigest(terminal,'genesis')}]
const start={kind:'takeover',slate:'recovery',session:'bob',actor:'orchestrator-bob',reason:'tooling blocker',pr:r.pr,terminal_digest:r.outcome_transitions[0].digest,at:'2026-10-01T00:01:00Z'}
const promotion={...start,kind:'promotion',at:'2026-10-01T00:02:00Z',head:'a'.repeat(40),gate_fingerprint:'fp'}
const chain=(items)=>{let prev='genesis';return items.map((c,seq)=>{const digest=chainDigest(c,prev);const e={seq,...c,prev_digest:prev,digest};prev=digest;return e})}
r.takeover_history=chain([start,promotion])
writeFileSync(dir+'/takeover-valid.json',JSON.stringify(r))
const variants={
  'wrong-pr':items=>{items[0].pr={number:999,url:'https://github.com/o/r/pull/999'}},
  'wrong-terminal':items=>{items[0].terminal_digest='b'.repeat(64)},
  'backdated':items=>{items[1].at='2026-09-01T00:00:00Z'},
  'identity-drift':items=>{items[1].session='eve'},
  'missing-gate':items=>{delete items[1].gate_fingerprint},
  'promotion-first':items=>{items[0].kind='promotion'},
}
for(const [name,mutate] of Object.entries(variants)){
 const items=structuredClone([start,promotion]);mutate(items)
 writeFileSync(dir+'/takeover-'+name+'.json',JSON.stringify({...r,takeover_history:chain(items)}))
}
for (const entry of r.takeover_history) entry.reason='tampered'
writeFileSync(dir+'/takeover-tampered.json',JSON.stringify(r))
NODE
node "$validator" run "$test_tmp/takeover-valid.json" >/dev/null || fail 'valid escalated takeover refused'
for mutation in wrong-pr wrong-terminal backdated identity-drift missing-gate promotion-first tampered; do
    rc=0
    node "$validator" run "$test_tmp/takeover-$mutation.json" >"$test_tmp/takeover-validation.log" 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || fail "takeover $mutation expected validation refusal, got $rc"
    case "$mutation" in
    wrong-pr | wrong-terminal) expected='must bind the original terminal outcome digest and same PR' ;;
    backdated) expected='timestamp must not precede terminal outcome or takeover' ;;
    identity-drift) expected='session must retain the taking-over orchestrator identity and reason' ;;
    missing-gate) expected='only promotion records an exact head and gate fingerprint, both required' ;;
    promotion-first) expected='expected one takeover followed by at most one promotion' ;;
    tampered) expected='digest: does not match its own content — tampered' ;;
    esac
    grep -Fq -- "$expected" "$test_tmp/takeover-validation.log" || fail "takeover $mutation missing intended diagnostic: $expected"
done
echo 'PASS: takeover semantic binding, chronology, identity, promotion proof and digest checks'

# Stage outcome fixtures, mapper contract, and lane-state projection.
stage_fixture_dir="$fixtures_dir/stage-outcome"
for fixture in "$stage_fixture_dir"/valid/*.json; do
    node "$validator" stage-outcome "$fixture" >/dev/null || fail "valid stage outcome fixture rejected: $fixture"
done
TEST_TMP="$test_tmp" node --input-type=module <<'NODE'
import assert from 'node:assert/strict'
import { readFileSync, readdirSync, symlinkSync, writeFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { resolve } from 'node:path'
import { EXIT_CODES } from './ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs'
import { laneStateForOutcome, mapStageExit, stageExitTable } from './ai/skills/universal/dev-flow-support/assets/lib/stage-outcome.mjs'

const sortCodes = (codes) => [...new Set(codes)].sort((left, right) => left - right)
const numericMatches = (text, pattern) => [...text.matchAll(pattern)].map((match) => Number(match[1]))
const context = { run: { run_id: 'run-example', generation: 1 }, head: '0123456789abcdef0123456789abcdef01234567' }
const table = stageExitTable()

// The validator must run when invoked through a consumer-style symlinked
// ancestor, not only through this checkout's real path.
const symlinkedSupport = `${process.env.TEST_TMP}/symlinked-dev-flow-support`
symlinkSync(resolve('ai/skills/universal/dev-flow-support'), symlinkedSupport, 'dir')
const symlinkedInvalid = spawnSync(process.execPath, [
  `${symlinkedSupport}/assets/validate-result-schemas.mjs`,
  'stage-outcome',
  resolve('ai/schemas/fixtures/stage-outcome/invalid/spent-retry.json'),
], { encoding: 'utf8' })
assert.equal(symlinkedInvalid.status, 1, 'symlinked validator must reject an invalid stage outcome')
assert.match(symlinkedInvalid.stderr, /^FAIL: /m, 'symlinked validator must report its rejection')

// The mapper paragraph keeps the contextual-stage qualification and the
// reconcile-first rule for a failed round push.
const mapperParagraph = readFileSync('ai/skills/universal/dev-flow-support/SKILL.md', 'utf8').replace(/\s+/g, ' ')
for (const sentence of [
  'The run-dependent rows, `record-pass.sh` exits 0, 20, and 25 and `push-fix-round.sh` exit 0, take a validated contextual stage instead.',
  '`push-fix-round.sh` exit 4 cannot tell a landed, an absent and an indeterminate push apart, so before retrying the owner reconciles the attempt and uses a new event id for the replacement push.',
]) assert.ok(mapperParagraph.includes(sentence), `dev-flow-support SKILL.md mapper paragraph keeps: ${sentence}`)
assert.ok(!mapperParagraph.includes('every `progress` row declares its own continuation stage'), 'dev-flow-support SKILL.md mapper paragraph must not restore the unqualified progress-stage clause')

// Each primitive owns its documented list: the review skill's recorder table,
// the push broker's exit header, or the primitive header itself. The driver
// documents every exit it can propagate; carry's 17 is consumed internally.
const recordPassDoc = readFileSync('ai/skills/universal/review/SKILL.md', 'utf8')
const recordPassSection = recordPassDoc.slice(recordPassDoc.indexOf('| Recorder exit |'), recordPassDoc.indexOf('`--owner-token` is also accepted'))
const recordPassCodes = [...recordPassSection.matchAll(/^\|\s*([0-9][0-9, ]*)\s*\|/gm)]
  .flatMap((match) => match[1].split(',').map((value) => Number(value.trim())))
assert.ok(recordPassCodes.length, 'record-pass documentation table is missing')

const exitEngineSource = readFileSync('ai/skills/universal/dev-flow-support/assets/dev-flow-exit.mjs', 'utf8')
function assertRecorderCoversEngine(source, declaredCodes) {
  const header = source.match(/^\/\/ Exit codes:\n((?:\/\/   \d+ [^\n]+\n)+)/m)?.[1] ?? ''
  const documentedCodes = numericMatches(header, /^\/\/   (\d+) /gm)
  assert.deepEqual(sortCodes(documentedCodes), sortCodes([1, ...Object.values(declaredCodes)]),
    'exit engine documentation differs from declared statuses plus usage exit 1')
  // The recorder translates engine usage exit 1 into its own exit 2. The
  // recorder alone returns 23 (adjudication) and 24 (finder slots).
  const expectedRecorderCodes = sortCodes([...documentedCodes.filter(code => code !== 1), 23, 24])
  assert.deepEqual(sortCodes(recordPassCodes), expectedRecorderCodes,
    'record-pass documentation differs from forwarded engine and recorder-only statuses')
}
assertRecorderCoversEngine(exitEngineSource, EXIT_CODES)
const newEngineStatus = exitEngineSource.replace('// Exit codes:\n', '// Exit codes:\n//   99 new status\n')
assert.throws(() => assertRecorderCoversEngine(newEngineStatus, EXIT_CODES), /engine documentation differs/)
assert.throws(() => assertRecorderCoversEngine(newEngineStatus, { ...EXIT_CODES, newStatus: 99 }), /record-pass documentation differs/)

const brokerDoc = readFileSync('ai/skills/universal/review/assets/round-push.sh', 'utf8')
const brokerSection = brokerDoc.slice(brokerDoc.indexOf('Exit status:'), brokerDoc.indexOf('EOF', brokerDoc.indexOf('Exit status:')))
const pushFixCodes = numericMatches(brokerSection, /^\s+(\d+)\s/gm)
assert.ok(pushFixCodes.length, 'round-push documented exit list is missing')

const checkerDoc = readFileSync('ai/skills/universal/integrate/assets/check-codex-cloud-review.sh', 'utf8')
const checkerHeader = checkerDoc.slice(0, checkerDoc.indexOf('set -euo pipefail'))
const checkerCodes = numericMatches(checkerHeader, /^\s*#\s+(\d+)\s/gm)
assert.ok(checkerCodes.length, 'checker documented exit list is missing')

// The driver's documented list is its whole `Exit:` sentence, through the
// period that ends it: every integer there is a returned code except the one
// carry-only code it consumes.
const driverDoc = readFileSync('ai/skills/universal/integrate/assets/drive-codex-cycle.sh', 'utf8')
const driverExitSentence = (doc) => {
  const start = doc.indexOf('Exit: checker codes (')
  assert.ok(start >= 0, 'drive-cycle documented exit list is missing')
  return doc.slice(start, doc.indexOf('.', start))
}
const driverExitCodes = (doc) => {
  const sentence = driverExitSentence(doc)
  const consumed = numericMatches(sentence, /carry-only (\d+) is consumed/g)
  assert.deepEqual(consumed, [17], 'drive-cycle documents carry exit 17 as consumed')
  return numericMatches(sentence.replace(/carry-only \d+ is consumed/, ''), /\b(\d+)\b/g)
}
const driverCodes = driverExitCodes(driverDoc)
assert.match(driverExitSentence(driverDoc), /failed steps retain their nonzero status/)
assert.ok(driverCodes.includes(11) && driverCodes.includes(16), 'driver must document propagated carry-check pending and transient exits')
assert.ok(!driverCodes.includes(17), 'drive-cycle consumes carry exit 17 rather than returning it')
for (const anchor of ['2 indeterminate', 'is consumed']) {
  for (const wording of [', 99 Novel', '; 99 novel', ', 99 3rd']) {
    const mutant = driverDoc.replace(anchor, `${anchor}${wording}`)
    assert.notDeepEqual(sortCodes(driverExitCodes(mutant)), sortCodes(driverCodes), `driver oracle must read "${wording}" after "${anchor}"`)
  }
}

// Only the `Exit codes:` block of the promotion header is the documented list;
// the timeout arithmetic after it is prose, never an exit code.
const promoteDoc = readFileSync('ai/skills/universal/integrate/assets/promote.sh', 'utf8')
const promoteExitCodes = (doc) => {
  const start = doc.indexOf('Exit codes:')
  const end = doc.indexOf('# After mutation:', start)
  assert.ok(start >= 0 && end > start, 'promotion documented exit list is missing')
  return numericMatches(doc.slice(start, end), /\b(\d+)\b/g)
}
const promoteCodes = promoteExitCodes(promoteDoc)
const promoteWithoutTen = promoteDoc.replace('10 gate failed (no mutation);', '')
assert.notEqual(promoteWithoutTen, promoteDoc, 'promotion header documents exit 10')
assert.ok(!promoteExitCodes(promoteWithoutTen).includes(10), 'promotion oracle must not read the timing prose as exit 10')

// The chaining command documents its list in its `Exit codes:` header block.
const advanceDoc = readFileSync('ai/skills/universal/dev-flow-support/assets/advance-to-integration.sh', 'utf8')
const advanceExitCodes = (doc) => {
  const start = doc.indexOf('# Exit codes:')
  const end = doc.indexOf('set -euo pipefail', start)
  assert.ok(start >= 0 && end > start, 'advance-to-integration documented exit list is missing')
  return numericMatches(doc.slice(start, end), /^#\s+(\d+)\s/gm)
}
const advanceCodes = advanceExitCodes(advanceDoc)
assert.ok(!advanceExitCodes(advanceDoc.replace('#   4  judgment', '#   x  judgment')).includes(4), 'advance-to-integration oracle reads each documented exit line')

// The handoff driver documents its list the same way, in its own header.
const handoffCodes = advanceExitCodes(readFileSync('ai/skills/universal/integrate/assets/drive-handoff.sh', 'utf8'))

const documented = {
  'advance-to-integration.sh': advanceCodes,
  'drive-handoff.sh': handoffCodes,
  'record-pass.sh': recordPassCodes,
  'push-fix-round.sh': pushFixCodes,
  'drive-codex-cycle.sh': driverCodes,
  'promote.sh': promoteCodes,
  'check-codex-cloud-review.sh': checkerCodes,
}

const expectedOutcomes = {
  'advance-to-integration.sh': {
    0: { outcome: 'progress', nextStage: 'integration', detail: 'Integration entered; run integrate/assets/drive-codex-cycle.sh, which waits for CI on this head before requesting the review.' },
    2: { outcome: 'terminal-blocker' }, 3: { outcome: 'terminal-blocker' },
    4: { outcome: 'judgment-needed', question: 'A confidence stage is still owed, no advance verdict binds this head, or the head moved since the gates ran', responsible: 'orchestrator' },
    5: { outcome: 'terminal-blocker' },
    10: { outcome: 'progress', nextStage: 'integration', detail: 'Integration entered; run integrate/assets/drive-codex-cycle.sh now: review_trigger requests the review with the push.' },
    11: { outcome: 'progress', nextStage: 'integration', detail: 'Integration entered with no Codex review cycle owed (integration cap 0 or Codex not required); continue with the handoff check once CI concludes.' },
  },
  'drive-handoff.sh': {
    0: { outcome: 'progress', nextStage: 'integration' }, 2: { outcome: 'terminal-blocker' },
    10: { outcome: 'judgment-needed', question: 'The integrator result\'s findings need the owner before the handoff can continue', responsible: 'orchestrator' },
    11: { outcome: 'waiting', event: 'the predicate the integrator result names', responsible: 'orchestrator', overdueAfterSeconds: 900 },
    12: { outcome: 'retryable', maxAttempts: 2 }, 13: { outcome: 'terminal-blocker' },
    14: { outcome: 'terminal-blocker' },
    20: { outcome: 'handoff-complete', destination: 'orchestrator' },
  },
  'record-pass.sh': {
    0: { outcome: 'progress', nextStage: 'context' }, 2: { outcome: 'terminal-blocker' },
    20: { outcome: 'progress', nextStage: 'context' },
    21: { outcome: 'judgment-needed', question: 'record-pass diverged and needs adjudication', responsible: 'orchestrator' },
    22: { outcome: 'terminal-blocker' },
    23: { outcome: 'judgment-needed', question: 'record-pass awaits adjudication', responsible: 'orchestrator' },
    24: { outcome: 'waiting', event: 'record-pass completion', responsible: 'stage owner', overdueAfterSeconds: 900 },
    25: { outcome: 'progress', nextStage: 'context' },
  },
  'push-fix-round.sh': {
    0: { outcome: 'progress', nextStage: 'context' }, 2: { outcome: 'terminal-blocker' },
    3: { outcome: 'terminal-blocker' }, 4: { outcome: 'retryable', maxAttempts: 2 },
    5: { outcome: 'terminal-blocker' },
  },
  'drive-codex-cycle.sh': {
    0: { outcome: 'progress', nextStage: 'integration' }, 2: { outcome: 'terminal-blocker' },
    10: { outcome: 'judgment-needed', question: 'Codex cloud review returned findings', responsible: 'orchestrator' },
    11: { outcome: 'waiting', event: 'Codex cloud review completion', responsible: 'integrator', overdueAfterSeconds: 900 },
    12: { outcome: 'retryable', maxAttempts: 2 }, 13: { outcome: 'terminal-blocker' },
    14: { outcome: 'terminal-blocker' }, 15: { outcome: 'terminal-blocker' },
    16: { outcome: 'retryable', maxAttempts: 2 }, 18: { outcome: 'retryable', maxAttempts: 2 },
    19: { outcome: 'terminal-blocker' },
  },
  'promote.sh': {
    0: { outcome: 'handoff-complete', destination: 'orchestrator' }, 10: { outcome: 'terminal-blocker' },
    11: { outcome: 'terminal-blocker' },
    12: { outcome: 'progress', nextStage: 'integration', detail: 'Run a fresh readiness audit of the already-promoted head before reporting handoff complete.' },
    13: { outcome: 'terminal-blocker' }, 14: { outcome: 'terminal-blocker' },
    15: { outcome: 'terminal-blocker' }, 16: { outcome: 'terminal-blocker' },
    17: { outcome: 'terminal-blocker' },
  },
  'check-codex-cloud-review.sh': {
    0: { outcome: 'progress', nextStage: 'integration' }, 2: { outcome: 'terminal-blocker' },
    10: { outcome: 'judgment-needed', question: 'Codex cloud review returned findings', responsible: 'orchestrator' },
    11: { outcome: 'waiting', event: 'Codex cloud review completion', responsible: 'integrator', overdueAfterSeconds: 900 },
    12: { outcome: 'retryable', maxAttempts: 2 }, 13: { outcome: 'terminal-blocker' },
    14: { outcome: 'terminal-blocker' }, 15: { outcome: 'terminal-blocker' },
    16: { outcome: 'retryable', maxAttempts: 2 }, 17: { outcome: 'progress', nextStage: 'integration' },
    18: { outcome: 'retryable', maxAttempts: 2 }, 19: { outcome: 'terminal-blocker' },
  },
}

// Constraint: completeness is based on the primitive documentation, not a
// second hand-maintained inventory. Missing and extra table rows both fail.
for (const [tool, codes] of Object.entries(documented)) {
  assert.deepEqual(sortCodes(Object.keys(table[tool]).map(Number)), sortCodes(codes), `${tool} table differs from documented exits`)
  assert.deepEqual(sortCodes(Object.keys(expectedOutcomes[tool]).map(Number)), sortCodes(codes), `${tool} expectation table differs from documented exits`)
}

for (const [tool, rows] of Object.entries(expectedOutcomes)) {
  for (const [code, expectedOutcome] of Object.entries(rows)) {
    if (expectedOutcome.outcome !== 'progress') continue
    const stages = expectedOutcome.nextStage === 'context' ? ['review', 'security'] : [expectedOutcome.nextStage]
    for (const nextStage of stages) {
      const output = mapStageExit(tool, Number(code), { ...context, nextStage })
      assert.equal(output.next_action.stage, nextStage, `${tool}:${code} maps to expected next stage ${nextStage}`)
    }
  }
}

// Without a contextual stage, every fixed progress row still returns its own
// stage and exactly the three named run-dependent rows refuse.
const contextualRows = []
for (const [tool, rows] of Object.entries(expectedOutcomes)) {
  for (const [code, expectedOutcome] of Object.entries(rows)) {
    if (expectedOutcome.outcome !== 'progress') continue
    if (expectedOutcome.nextStage === 'context') {
      assert.throws(() => mapStageExit(tool, Number(code), context), TypeError, `${tool}:${code} refuses without a contextual stage`)
      contextualRows.push(`${tool}:${code}`)
    } else {
      let ownStage
      try { ownStage = mapStageExit(tool, Number(code), context).next_action.stage } catch { ownStage = undefined }
      assert.equal(ownStage, expectedOutcome.nextStage, `${tool}:${code} returns its own stage without context`)
    }
  }
}
assert.deepEqual(contextualRows.sort(), ['push-fix-round.sh:0', 'record-pass.sh:0', 'record-pass.sh:20', 'record-pass.sh:25'],
  'only the documented progress rows take a contextual stage')

// Constraint: every progress row owns a stage; only explicitly run-dependent
// rows use the validated contextual stage and refuse absent or invalid context.
for (const [tool, rows] of Object.entries(table)) {
  for (const [code, specification] of Object.entries(rows)) {
    if (specification.outcome !== 'progress') continue
    if (specification.stageFromContext) {
      assert.throws(() => mapStageExit(tool, Number(code), context), TypeError)
      assert.throws(() => mapStageExit(tool, Number(code), { ...context, nextStage: 'bogus' }), TypeError)
      assert.equal(mapStageExit(tool, Number(code), { ...context, nextStage: 'review' }).next_action.stage, 'review')
    } else {
      assert.ok(['implement', 'verify', 'challenge', 'review', 'security', 'integration'].includes(specification.stage), `${tool}:${code} progress row lacks its own stage`)
    }
  }
}

assert.equal(mapStageExit('record-pass.sh', 20, { ...context, nextStage: 'review' }).next_action.stage, 'review')
assert.equal(mapStageExit('record-pass.sh', 20, { ...context, nextStage: 'security' }).next_action.stage, 'security')
assert.throws(() => mapStageExit('record-pass.sh', 20, context), TypeError)
assert.equal(mapStageExit('push-fix-round.sh', 0, { ...context, nextStage: 'review' }).next_action.stage, 'review')
assert.equal(mapStageExit('push-fix-round.sh', 0, { ...context, nextStage: 'security' }).next_action.stage, 'security')
assert.throws(() => mapStageExit('push-fix-round.sh', 0, context), TypeError)

// Constraint: the recorder's stop states and an already-recorded promotion
// never become ordinary completion or caller approval requests.
assert.equal(mapStageExit('record-pass.sh', 21, context).outcome, 'judgment-needed')
assert.equal(mapStageExit('record-pass.sh', 22, context).outcome, 'terminal-blocker')
assert.equal(mapStageExit('record-pass.sh', 23, context).outcome, 'judgment-needed')
assert.equal(mapStageExit('record-pass.sh', 24, context).outcome, 'waiting')
assert.notEqual(mapStageExit('record-pass.sh', 21, context).next_action.question, mapStageExit('record-pass.sh', 23, context).next_action.question)
const copiedRun = mapStageExit('record-pass.sh', 22, { ...context, run: { ...context.run, ignored: true } })
assert.deepEqual(copiedRun.run, context.run)
assert.notEqual(copiedRun.run, context.run)
const alreadyPromoted = mapStageExit('promote.sh', 12, context)
assert.equal(alreadyPromoted.outcome, 'progress')
assert.equal(alreadyPromoted.next_action.stage, 'integration')
assert.notEqual(laneStateForOutcome(alreadyPromoted.outcome), 'handoff')
assert.equal(mapStageExit('promote.sh', 10, context).outcome, 'terminal-blocker')
assert.equal(mapStageExit('promote.sh', 16, context).outcome, 'terminal-blocker')
assert.ok(Object.values(table['promote.sh']).every((specification) => specification.outcome !== 'retryable'), 'no promote exit is retryable')

// Fixed continuation rows have no global or caller-supplied next-stage escape
// hatch; only rows marked run-dependent consume context.nextStage.
globalThis.nextStage = 'security'
assert.throws(() => mapStageExit('record-pass.sh', 20, context), TypeError)
delete globalThis.nextStage
assert.equal(mapStageExit('promote.sh', 12, { ...context, nextStage: 'review' }).next_action.stage, 'integration')

// Constraint: retry rows use a validated caller attempt. They are retryable
// before the documented bound, block when it is spent, and reject an overflow.
const retryFirst = mapStageExit('check-codex-cloud-review.sh', 12, { ...context, attempt: 1 })
assert.equal(retryFirst.outcome, 'retryable')
assert.equal(retryFirst.next_action.max_attempts, 2)
assert.equal(mapStageExit('check-codex-cloud-review.sh', 12, { ...context, attempt: 2 }).outcome, 'terminal-blocker')
assert.throws(() => mapStageExit('check-codex-cloud-review.sh', 12, { ...context, attempt: 3 }), TypeError)
assert.throws(() => mapStageExit('check-codex-cloud-review.sh', 12, context), TypeError)
assert.equal(mapStageExit('check-codex-cloud-review.sh', 12, { ...context, attempt: 1, retryKey: '' }).next_action.retry_key, 'check-codex-cloud-review.sh:12')
assert.equal(mapStageExit('record-pass.sh', 24, { ...context, event: '', responsible: '', overdueAfterSeconds: 0 }).next_action.event, 'record-pass completion')
assert.equal(mapStageExit('record-pass.sh', 24, { ...context, event: '', responsible: '', overdueAfterSeconds: 0 }).next_action.overdue_after_seconds, 900)
assert.equal(mapStageExit('record-pass.sh', 21, { ...context, question: '', responsible: '' }).next_action.question, 'record-pass diverged and needs adjudication')
assert.equal(mapStageExit('promote.sh', 0, { ...context, destination: '' }).next_action.destination, 'orchestrator')
assert.ok(mapStageExit('unknown', 0, { ...context, reason: '' }).next_action.reason.length > 0)

// Constraint: push propagates the broker's declared statuses, while the
// driver derives every returned checker row from the script's own exit list.
assert.equal(mapStageExit('push-fix-round.sh', 4, { ...context, attempt: 1 }).outcome, 'retryable')
assert.equal(mapStageExit('drive-codex-cycle.sh', 18, { ...context, attempt: 1 }).outcome, 'retryable')
assert.equal(Object.hasOwn(table['drive-codex-cycle.sh'], 17), false)
for (const code of driverCodes) {
  const driverContext = table['drive-codex-cycle.sh'][code].outcome === 'retryable' ? { ...context, attempt: 1 } : context
  const checkerContext = table['check-codex-cloud-review.sh'][code].outcome === 'retryable' ? { ...context, attempt: 1 } : context
  assert.equal(mapStageExit('drive-codex-cycle.sh', code, driverContext).outcome, mapStageExit('check-codex-cloud-review.sh', code, checkerContext).outcome)
}

for (const [tool, codes] of Object.entries(documented)) {
  for (const code of sortCodes(codes)) {
    const expectedOutcome = expectedOutcomes[tool][code]
    const mappedContext = {
      ...context,
      ...(expectedOutcome.nextStage ? { nextStage: expectedOutcome.nextStage === 'context' ? 'review' : expectedOutcome.nextStage } : {}),
      ...(expectedOutcome.maxAttempts ? { attempt: 1 } : {}),
    }
    const output = mapStageExit(tool, code, mappedContext)
    assert.equal(output.outcome, expectedOutcome.outcome, `${tool}:${code} maps to its expected outcome`)
    if (expectedOutcome.maxAttempts) assert.equal(output.next_action.max_attempts, expectedOutcome.maxAttempts, `${tool}:${code} retry bound matches its expected maximum`)
    const mappedFields = {
      question: output.next_action.question, event: output.next_action.event,
      responsible: output.next_action.responsible, overdueAfterSeconds: output.next_action.overdue_after_seconds,
      destination: output.next_action.destination, detail: output.detail,
    }
    for (const [field, value] of Object.entries(mappedFields)) {
      assert.equal(value, expectedOutcome[field], `${tool}:${code} ${field} matches its pinned value`)
    }
    assert.deepEqual(mapStageExit(`ai/skills/universal/assets/${tool}`, code, mappedContext), output, `${tool}:${code} maps the same through a path-qualified tool name`)
    const file = `${process.env.TEST_TMP}/stage-outcome-${tool}-${code}.json`
    writeFileSync(file, JSON.stringify(output))
    const result = spawnSync(process.execPath, ['./ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs', 'stage-outcome', file], { encoding: 'utf8' })
    assert.equal(result.status, 0, `${tool}:${code} mapping invalid: ${result.stderr}`)
  }
}
assert.equal(mapStageExit('unknown', 0, context).outcome, 'terminal-blocker')
assert.equal(mapStageExit('promote.sh', 999, context).outcome, 'terminal-blocker')
assert.equal(mapStageExit('check-codex-cloud-review.sh', [12], context).outcome, 'terminal-blocker')
assert.equal(mapStageExit('check-codex-cloud-review.sh', Object.create({ toString: () => '12' }), context).outcome, 'terminal-blocker')
assert.throws(() => mapStageExit(['check-codex-cloud-review.sh'], 12, context), TypeError)
assert.throws(() => mapStageExit('check-codex-cloud-review.sh', 0, { ...context, run: true }), TypeError)
const expected = {
  progress: 'working', waiting: 'working', 'judgment-needed': 'decision-request',
  'approval-blocked': 'blocked', retryable: 'working',
  'terminal-blocker': 'blocked', 'handoff-complete': 'handoff',
}
const laneStatusSchema = JSON.parse(readFileSync('ai/schemas/lane-status.schema.json', 'utf8'))
for (const [outcome, state] of Object.entries(expected)) {
  assert.equal(laneStateForOutcome(outcome), state, `projection for ${outcome}`)
  assert.ok(laneStatusSchema.properties.state.enum.includes(state), `projected ${outcome} state is in lane-status enum`)
}
for (const outcome of ['constructor', 'toString', '__proto__']) assert.equal(laneStateForOutcome(outcome), 'blocked', `inherited name ${outcome}`)
for (const outcome of [['progress'], { toString() { return 'progress' } }, new String('waiting')]) {
  assert.equal(laneStateForOutcome(outcome), 'blocked', 'non-string outcomes fail closed')
}
assert.equal(laneStateForOutcome('unknown'), 'blocked')
const stageOutcomeSchema = JSON.parse(readFileSync('ai/schemas/stage-outcome.schema.json', 'utf8'))
const outcomeKinds = stageOutcomeSchema.properties.outcome.enum
assert.deepEqual(Object.keys(expected).sort(), [...outcomeKinds].sort(), 'projection map keys equal the schema outcome enum')
const validFixtureNames = readdirSync('ai/schemas/fixtures/stage-outcome/valid').filter((name) => name.endsWith('.json'))
const validOutcomes = validFixtureNames.map((name) => JSON.parse(readFileSync(`ai/schemas/fixtures/stage-outcome/valid/${name}`, 'utf8')).outcome)
assert.equal(new Set(validOutcomes).size, validOutcomes.length, 'valid fixture outcomes are distinct')
assert.deepEqual([...validOutcomes].sort(), [...outcomeKinds].sort(), 'valid fixture outcomes equal the schema enum')
const nextActionKinds = stageOutcomeSchema.properties.next_action.oneOf.map((branch) => branch.properties.kind.const)
const invalidFixtureNames = readdirSync('ai/schemas/fixtures/stage-outcome/invalid').filter((name) => name.endsWith('.json'))
for (const branch of nextActionKinds) {
  for (const defect of ['missing-required-field', 'unknown-outcome', 'bad-head', 'extra-property']) {
    const name = `${branch}-${defect}`
    assert.ok(readdirSync('ai/schemas/fixtures/stage-outcome/invalid').includes(`${name}.json`), `invalid fixture exists: ${name}`)
    assert.ok(readdirSync('ai/schemas/fixtures/stage-outcome/invalid').includes(`${name}.reason`), `isolating reason exists: ${name}`)
  }
}
for (const name of invalidFixtureNames) {
  const kind = nextActionKinds.find((candidate) => name.startsWith(`${candidate}-`))
  if (kind) {
    const fixture = JSON.parse(readFileSync(`ai/schemas/fixtures/stage-outcome/invalid/${name}`, 'utf8'))
    assert.equal(fixture.next_action.kind, kind, `${name} next_action kind matches filename prefix`)
  }
}
const validatorSource = readFileSync('ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs', 'utf8')
const usageBlock = validatorSource.slice(validatorSource.indexOf('function usage()'), validatorSource.indexOf('// resolveSchemasDir'))
assert.match(usageBlock, /usage: validate-result-schemas\.mjs <[^']*stage-outcome[^']*> <file>/, 'stage-outcome appears in validator usage string')
const validatorHeader = validatorSource.slice(0, validatorSource.indexOf('function usage()'))
assert.match(validatorHeader, /kind: .*stage-outcome/, 'stage-outcome appears in validator header comment')
const skillSource = readFileSync('ai/skills/universal/dev-flow-support/SKILL.md', 'utf8')
const assetTableStart = skillSource.indexOf('## Assets')
const assetTableEnd = skillSource.indexOf('\n## ', assetTableStart + 1)
const assetTable = skillSource.slice(assetTableStart, assetTableEnd)
assert.match(assetTable, /\| `assets\/lib\/stage-outcome\.mjs` \|/, 'stage-outcome appears in the SKILL.md asset-table row')
assert.match(assetTable, /\| `assets\/validate-result-schemas\.mjs` \|[^\n]*stage-outcome/, 'validator asset-table row lists stage-outcome')
const sourceTruthIntro = skillSource.match(/ai\/schemas\/`\s+in\s+harmon-devkit\s+remains\s+the\s+authoring\s+source\s+of\s+truth:[\s\S]*?task\s+`?test:schema-parity`?\s+fails\s+the\s+build\s+when\s+the\s+two\s+diverge\./)
const stablePathIntro = skillSource.match(/A\s+consumer\s+that\s+\*also\*\s+wants\s+the\s+schemas\s+at\s+a\s+stable\s+top-level\s+path[\s\S]*?does\s+not\s+depend\s+on\s+it\./)
const contractHeading = skillSource.indexOf('### Stage outcome contract')
assert.ok(sourceTruthIntro && sourceTruthIntro.index < contractHeading, 'first original schema intro precedes subsection')
assert.ok(stablePathIntro && stablePathIntro.index < contractHeading, 'second original schema intro precedes subsection')
assert.match(skillSource, /copy\s+`next_action\.question`\s+to\s+lane-status\s+`request_id`\s+only\s+when\s+it\s+contains\s+no\s+carriage\s+return\s+or\s+line\s+feed\s+and\s+at\s+least\s+one\s+non-whitespace\s+character/, 'judgment request id grammar is documented')
const judgmentFixture = JSON.parse(readFileSync('ai/schemas/fixtures/stage-outcome/valid/judgment-needed.json', 'utf8'))
for (const [suffix, question, expectedStatus] of [
  ['valid', judgmentFixture.next_action.question, 0],
  ['multiline', 'first line\nsecond line', 1],
  ['trailing-line-feed', 'Review this?\n', 1],
  ['blank', '   ', 1],
]) {
  const status = { state: 'decision-request', seq: 1, stage: 'implement', round: 1,
    head: context.head, updated_at: '2026-11-15T00:00:00Z', summary: 'judgment request', request_id: question }
  const file = `${process.env.TEST_TMP}/judgment-${suffix}.json`
  writeFileSync(file, JSON.stringify(status))
  const result = spawnSync(process.execPath, ['./ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs', 'lane-status', file], { encoding: 'utf8' })
  assert.equal(result.status, expectedStatus, `${suffix} judgment request_id validation`)
}
const unmappedAction = JSON.parse(readFileSync('ai/schemas/fixtures/stage-outcome/invalid/unmapped-next-action.json', 'utf8'))
assert.ok(unmappedAction.evidence.length > 0, 'unmapped-next-action fixture has valid evidence')
NODE
echo 'PASS: stage outcome mapper, retry bounds, documented completeness, and lane-state projection'

# harmon-devkit#1897 — the finite-collection record. The corpus above carries
# the six named cases as fixtures; this table mutates those fixtures once per
# remaining rule, so each rule is rejected for its own reason and the two
# permissive directions stay accepted. `next_action` is the one field whose
# shape the role schema leaves to the validator, which checks it against
# stage-outcome.schema.json itself. Row: label, base fixture, mutation,
# expected rejection fragment (null = must validate).
TEST_TMP="$test_tmp" node --input-type=module - <<'NODE'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { readFileSync, writeFileSync } from 'node:fs'

const valid = 'ai/schemas/fixtures/result.integrator.schema/valid'
const validator = 'ai/skills/universal/dev-flow-support/assets/validate-result-schemas.mjs'
const collection = (doc) => doc.payload.collection
const rows = [
  ['a pending check must be named', 'collection-late-finding', (doc) => { doc.payload.checks[0].bucket = 'pending' }, 'must name ci-pending'],
  ['a cycle inside its window must be named', 'collection-late-finding', (doc) => {
    doc.payload.finder_cycles = [{ finder: 'coderabbit-cloud', head: doc.head, cycle: 1, attempt: 1, exit_code: 11 }]
  }, 'must name review-pending'],
  ['an owed reply must be named', 'collection-late-finding', (doc) => { collection(doc).incomplete = ['activity-moved'] }, 'must name replies-owed'],
  ['a missing snapshot value must be named', 'collection-late-finding', (doc) => { delete collection(doc).snapshot.activity }, 'must name read-failed'],
  ['a complete collection cannot lack a snapshot value', 'collection-clean-stable-head', (doc) => { delete collection(doc).snapshot.head }, 'must name read-failed'],
  ['head-moved over an unmoved head is a contradiction', 'collection-head-moved', (doc) => { collection(doc).snapshot.head = doc.head }, 'names head-moved, but snapshot.head equals the envelope head'],
  ['a retry is attempt 1 of the one bounded retry', 'collection-activity-moved', (doc) => { collection(doc).next_action.attempt = 2 },
    'a retry is the one bounded retry (attempt 1 of max_attempts 2)'],
  ['a failed read must wait', 'collection-read-failed', (doc) => {
    collection(doc).next_action = { kind: 'retry', retry_key: 'integrator-collection', attempt: 1, max_attempts: 2 }
  }, 'must be "wait" when a pending result names ci-pending, review-pending or read-failed'],
  ['a failed read beside moved activity must still wait', 'collection-activity-moved', (doc) => { collection(doc).incomplete.push('read-failed') },
    'must be "wait" when a pending result names ci-pending, review-pending or read-failed'],
  ['a pending review beside moved activity must wait', 'collection-activity-moved', (doc) => {
    doc.payload.finder_cycles = [{ finder: 'coderabbit-cloud', head: doc.head, cycle: 1, attempt: 1, exit_code: 11 }]
    collection(doc).incomplete.push('review-pending')
  }, 'must be "wait" when a pending result names ci-pending, review-pending or read-failed'],
  ['a blocked result is never a complete collection', 'collection-blocked-findings', (doc) => {
    Object.assign(collection(doc), { complete: true, incomplete: [] })
    collection(doc).snapshot.activity = 'a'.repeat(64)
  }, 'complete: must be false when the envelope status is blocked'],
  ['a findings result that names a failed read keeps its own action', 'collection-late-finding', (doc) => {
    doc.payload.finder_cycles = [{ finder: 'coderabbit-cloud', head: doc.head, cycle: 1, attempt: 1, exit_code: 16 }]
    collection(doc).incomplete.push('read-failed')
  }, null],
  ['a findings result that is not blocked asks for judgment', 'collection-late-finding', (doc) => {
    collection(doc).next_action = { kind: 'stop', reason: 'stopped' }
  }, 'must be "request-judgment" for a findings verdict that is not blocked'],
  ['a cycle that returned findings still demands them', 'collection-clean-stable-head', (doc) => {
    doc.payload.codex_cycle.exit_code = 10; doc.payload.verdict = 'pending'; delete doc.payload.applied_dispositions
    Object.assign(collection(doc), { complete: false, incomplete: ['activity-moved'],
      next_action: { kind: 'retry', retry_key: 'integrator-collection', attempt: 1, max_attempts: 2 } })
  }, 'must be "findings" when codex_cycle.exit_code is 10'],
  ['next_action keeps the stage-outcome shape', 'collection-clean-stable-head', (doc) => { delete collection(doc).next_action.stage }, 'next_action: must match exactly one schema in oneOf'],
  ['an escalation cannot continue', 'collection-head-moved', (doc) => { collection(doc).next_action = { kind: 'continue', stage: 'integration' } }, 'next_action.kind: must equal "stop"'],
  ['complete forbids a named predicate', 'collection-late-finding', (doc) => { collection(doc).complete = true }, 'incomplete: must contain at most 0 item(s)'],
  ['activity that moved beside a finding is accepted', 'collection-late-finding', (doc) => { collection(doc).incomplete.push('activity-moved') }, null],
  ['an unbound snapshot beside a clean cycle is pending', 'collection-clean-stable-head', (doc) => {
    doc.payload.verdict = 'pending'
    Object.assign(collection(doc), { complete: false, incomplete: ['activity-moved'],
      next_action: { kind: 'retry', retry_key: 'integrator-collection', attempt: 1, max_attempts: 2 } })
  }, null],
  ['a clean cycle is still never pending without that record', 'collection-clean-stable-head', (doc) => {
    doc.payload.verdict = 'pending'
    delete doc.payload.collection
  }, 'must not be "pending" when codex_cycle.exit_code is 0'],
  ['a result without the record still validates', 'collection-clean-stable-head', (doc) => { delete doc.payload.collection }, null],
]
for (const [label, base, mutate, expected] of rows) {
  const doc = JSON.parse(readFileSync(`${valid}/${base}.json`, 'utf8'))
  mutate(doc)
  const file = `${process.env.TEST_TMP}/collection-case.json`
  writeFileSync(file, JSON.stringify(doc))
  const result = spawnSync(process.execPath, [validator, 'integrator', file], { encoding: 'utf8' })
  const output = `${result.stdout}${result.stderr}`
  if (expected === null) assert.equal(result.status, 0, `${label}: ${output}`)
  else {
    assert.notEqual(result.status, 0, `${label}: expected a rejection`)
    assert.ok(output.includes(expected), `${label}: rejected for the wrong reason: ${output}`)
  }
}
console.log(`PASS: the finite-collection record holds its ${rows.length} rule rows (harmon-devkit#1897)`)

// #2482: Codex CLI read-only integrator evidence validates cleanly (producer,
// required checks, review threads, captured verdict) and fails closed on
// failing required checks or unanswered review threads.
const codexSnapshotPath = `${valid}/codex-cli-readonly-snapshot.json`
const codexSnapshot = JSON.parse(readFileSync(codexSnapshotPath, 'utf8'))
assert.deepEqual(codexSnapshot.producer, { harness: 'codex-cli', model: 'gpt-6-luna', tier: 'economy' })
const emptyKnownIds = `${process.env.TEST_TMP}/codex-known-ids.json`
writeFileSync(emptyKnownIds, '[]\n')
for (const kind of ['envelope', 'integrator']) {
  const ok = spawnSync(
    process.execPath,
    [validator, kind, codexSnapshotPath, '--run-id', codexSnapshot.run.run_id, '--initiated-by', codexSnapshot.run.initiated_by, '--known-ids', emptyKnownIds],
    { encoding: 'utf8' }
  )
  assert.equal(ok.status, 0, `codex-cli ${kind} clean snapshot rejected: ${ok.stdout}${ok.stderr}`)
}
const codexCases = [
  ['findings with unanswered review thread roots', (doc) => {
    doc.payload.codex_cycle.exit_code = 10
    doc.payload.finder_cycles[0].exit_code = 10
    doc.payload.verdict = 'findings'
    delete doc.payload.applied_dispositions
    doc.payload.unanswered_thread_roots = ['88001']
    doc.payload.findings = [{ id: 'integration-r1-codex-cloud-1', body: 'P1 check failure on edge input', source_id: '88001' }]
    doc.payload.collection = {
      ...doc.payload.collection,
      complete: false,
      incomplete: ['replies-owed'],
      next_action: { kind: 'request-judgment', question: 'Integration findings need adjudication', responsible: 'orchestrator' },
    }
  }, null],
  ['clean verdict rejects failing required check', (doc) => {
    doc.payload.checks[0].bucket = 'fail'
  }, 'is required but has bucket "fail", incompatible with verdict clean'],
  ['clean verdict rejects unanswered review thread', (doc) => {
    doc.payload.unanswered_thread_roots = ['88001']
  }, 'unanswered_thread_roots: must be empty when verdict is clean'],
]
for (const [label, mutate, expected] of codexCases) {
  const doc = structuredClone(codexSnapshot)
  mutate(doc)
  const file = `${process.env.TEST_TMP}/codex-cli-integrator-case.json`
  writeFileSync(file, JSON.stringify(doc))
  const result = spawnSync(
    process.execPath,
    [validator, 'envelope', file, '--run-id', doc.run.run_id, '--initiated-by', doc.run.initiated_by, '--known-ids', emptyKnownIds],
    { encoding: 'utf8' }
  )
  const output = `${result.stdout}${result.stderr}`
  if (expected === null) assert.equal(result.status, 0, `${label}: ${output}`)
  else {
    assert.notEqual(result.status, 0, `${label}: expected rejection`)
    assert.ok(output.includes(expected), `${label}: wrong rejection: ${output}`)
  }
}
console.log('PASS: Codex CLI read-only integrator evidence validates and fails closed (harmon-devkit#2482)')
NODE
