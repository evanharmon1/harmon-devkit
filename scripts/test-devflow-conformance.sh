#!/usr/bin/env bash
# test-devflow-conformance.sh — run harmon-init's portable `.devflow.toml` v2
# conformance corpus against the policy reader this repository vendors as a
# skill asset (ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs).
#
# Why (harmon-devkit#1248): the vendored reader and harmon-init's
# scripts/devflow-policy.mjs are sibling forks — devkit keeps per-run finder
# selection, the vendored-layout --closure probe, and the pin audit's
# migration message, which harmon-init's reader lacks — so the two FILES are
# not byte-identical (convergence is tracked by evanharmon1/harmon-init#1484).
# What IS shared, byte for byte, is the corpus and the runner that drives it.
# Passing that corpus is the contract that the tier resolution (the derived
# Tier, the pin, the `adaptive` retirement, the absent-policy fallback)
# answers here exactly as it does in harmon-init.
#
# The vendored inputs, all from harmon-init SOURCE_REV below:
#   ai/skills/universal/dev-flow-support/assets/.devflow-conformance-v2.json
#                                         ← .devflow-conformance-v2.json
#   scripts/test-devflow-conformance.py   ← scripts/test-devflow-conformance.py
#   ai/schemas/fixtures/devflow-conformance/corpus-policy.toml
#                                         ← .devflow.toml (the corpus's base
#                                           policy; its replacements are
#                                           written against these exact bytes)
#   ai/schemas/fixtures/devflow-conformance/corpus-registry.json
#                                         ← agent-registry.json
# Each is checked against its recorded git blob id first, so a hand edit to
# any of them fails here instead of quietly redefining the contract. To
# re-vendor, copy the four files from a newer harmon-init revision and update
# SOURCE_REV and the blob ids together. Only the corpus run and its mutation
# control read the last two. To confirm a harmon-init RELEASE still carries
# these bytes (the human follow-up on harmon-init#1464):
#   for p in .devflow-conformance-v2.json scripts/test-devflow-conformance.py \
#       .devflow.toml agent-registry.json; do
#       git -C <harmon-init checkout> rev-parse "<tag>:$p"; done
# and compare with the ids below.
#
# policy.toml and agent-registry.json beside them are NOT vendored: they are
# this repository's own test data (an earlier harmon-init copy), read by the
# tests below and by other suites, and carry no blob pin.
#
# The fixture task-targets.json is devkit's own: the runner resolves with
# --taskfile-dir, and the corpus's base policy names these gate and local
# finder targets. They are stubbed in a scratch Taskfile so the result never
# depends on this repository's real Taskfile.
#
# A mutation control runs last: a copy of the reader that ignores an honored
# pin must make the corpus FAIL, proving the runner actually exercises the
# tier rungs rather than passing on output it never inspects.
#
# After it, devkit's own schema-fixture corpus
# (ai/schemas/fixtures/devflow-conformance/v3/, harmon-devkit#2260) checks
# .devflow.schema.json. It holds a valid and an invalid case for each
# schema v3 table, the v2/v3 mixing rejections, and a v2 regression set,
# and it has its own stdlib validator. It is not vendored from harmon-init and
# has no blob pin.
#
# Run via `task test:devflow-conformance`. Needs node, python3, and task.
set -euo pipefail

SOURCE_REV="a29c55c7bc6c648c57affb2596d83201d86be983"
CORPUS_BLOB="cebe2b67a13229b422120386fa04208d36da9821"
RUNNER_BLOB="f86cc2d43ad22f64234ceeedc89f6336fce4a70f"
POLICY_BLOB="7102362331bf856ba23f7b3d036d0476fb80bf3f"
REGISTRY_BLOB="acb6eef7cf520bcee7628b80eeed4f2f7f909fd6"

# Resolved from this script's own location, not the caller's directory.
repo_root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
support="$repo_root/ai/skills/universal/dev-flow-support/assets"
fixtures="$repo_root/ai/schemas/fixtures/devflow-conformance"
corpus="$support/.devflow-conformance-v2.json"
runner="$repo_root/scripts/test-devflow-conformance.py"

fail=0
err() {
    echo "  ✗ $*" >&2
    fail=1
}

for tool in node python3 task; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "test-devflow-conformance: $tool is required" >&2
        exit 1
    }
done

echo "==> vendored inputs match harmon-init ${SOURCE_REV:0:8}"
check_blob() {
    local file="$1" want="$2" got
    if [ ! -f "$file" ]; then
        err "${file#"$repo_root"/} is missing"
        return 0
    fi
    got="$(git hash-object -- "$file")"
    if [ "$got" = "$want" ]; then
        echo "  ✓ ${file#"$repo_root"/}"
    else
        err "${file#"$repo_root"/} is blob $got, expected $want (harmon-init ${SOURCE_REV:0:8}) — re-vendor it, never hand-edit it"
    fi
    return 0
}
check_blob "$corpus" "$CORPUS_BLOB"
check_blob "$runner" "$RUNNER_BLOB"
check_blob "$fixtures/corpus-policy.toml" "$POLICY_BLOB"
check_blob "$fixtures/corpus-registry.json" "$REGISTRY_BLOB"
[ "$fail" -eq 0 ] || exit 1

scratch="$(mktemp -d "${TMPDIR:-/tmp}/devflow-conformance.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

# make_repo DIR READER [POLICY REGISTRY] — the layout the runner expects: the
# reader at scripts/devflow-policy.mjs beside its lib/, the base policy, the
# registry, and a Taskfile declaring exactly the fixture's target names.
make_repo() {
    local dir="$1" reader="$2" policy="${3:-$fixtures/policy.toml}" registry="${4:-$fixtures/agent-registry.json}"
    mkdir -p "$dir/scripts/lib"
    cp "$reader" "$dir/scripts/devflow-policy.mjs"
    cp "$support/lib/toml-lite.mjs" "$dir/scripts/lib/toml-lite.mjs"
    cp "$policy" "$dir/.devflow.toml"
    cp "$registry" "$dir/agent-registry.json"
    node -e '
const targets = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const lines = ["version: \"3\"", "", "tasks:"];
for (const t of targets) lines.push(`  "${t}":`, "    desc: conformance stub", "    cmds: [\"true\"]");
process.stdout.write(lines.join("\n") + "\n");
' "$fixtures/task-targets.json" >"$dir/Taskfile.yml"
}

echo "==> named run profiles bundle policy choices from explicit operator input"
make_repo "$scratch/run-profile" "$support/devflow-policy.mjs"
cat >>"$scratch/run-profile/.devflow.toml" <<'TOML'

[run.lane-test]
rigor = "thorough"
breadth = "forensic"
strategy = "orchestrate"

[run.lane-test.gates]
round_code = "check"

[run.default-test]
rigor = "standard"
breadth = "standard"
strategy = "plan"

[run.standardize-repo]
rigor = "standard"
breadth = "standard"
strategy = "plan"
TOML
cp "$scratch/run-profile/.devflow.toml" "$scratch/run-profile/identical-merge-base.toml"
set +e
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run lane-test \
    >"$scratch/run-profile.txt" 2>"$scratch/run-profile-text.err")
run_profile_text_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run does-not-exist --json \
    >"$scratch/run-unknown.json" 2>"$scratch/run-unknown.err")
unknown_run_status=$?
set -e

run_axis_conflict() {
    local axis="$1" scalar="$2" file="$scratch/run-conflict-$1.err" status=0
    shift 2
    (cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
        --registry agent-registry.json --taskfile-dir . --run lane-test "$@" --json \
        >"$scratch/run-conflict-$axis.json" 2>"$file") || status=$?
    if [ "$status" -eq 1 ] && grep -Fq \
        "run profile \"lane-test\" conflicts with explicit operator $axis \"$scalar\"; profile selects \"" "$file"; then
        echo "  ✓ --run refuses conflicting operator $axis"
    else
        err "--run did not refuse conflicting operator $axis (exit $status): $(head -2 "$file")"
    fi
}
run_axis_conflict rigor standard --rigor standard
run_axis_conflict breadth cursory --breadth cursory
run_axis_conflict strategy plan --strategy plan

set +e
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run lane-test \
    --rigor thorough --breadth forensic --strategy orchestrate --json \
    >"$scratch/run-profile-equal.json" 2>"$scratch/run-profile-equal.err")
run_profile_equal_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run lane-test \
    --rigor standard --rigor-source label --json \
    >"$scratch/run-profile-label.json" 2>"$scratch/run-profile-label.err")
run_profile_label_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run lane-test --json \
    >"$scratch/run-profile-default.json" 2>"$scratch/run-profile-default.err")
run_profile_default_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run lane-test \
    --rigor thorough --rigor-source label --json \
    >"$scratch/run-profile-label-equal.json" 2>"$scratch/run-profile-label-equal.err")
run_profile_label_equal_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run default-test --json \
    >"$scratch/run-profile-default-equal.json" 2>"$scratch/run-profile-default-equal.err")
run_profile_default_equal_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --merge-base-policy identical-merge-base.toml \
    --merge-base-registry agent-registry.json --taskfile-dir . --run standardize-repo \
    --rigor deep --rigor-source label --json \
    >"$scratch/run-profile-merge-base-label.json" 2>"$scratch/run-profile-merge-base-label.err")
run_profile_merge_base_label_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run standardize-repo \
    --risk low --complexity xs --json \
    >"$scratch/run-profile-risk.json" 2>"$scratch/run-profile-risk.err")
run_profile_risk_status=$?
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --registry agent-registry.json --taskfile-dir . --run standardize-repo \
    --rigor standard --json \
    >"$scratch/run-profile-standard.json" 2>"$scratch/run-profile-standard.err")
run_profile_standard_status=$?
set -e
if [ "$run_profile_equal_status" -eq 0 ] && node - "$scratch/run-profile-equal.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.equal(result.run.name, "lane-test");
assert.equal(result.run.source, "operator");
assert.equal(result.rigor.level, "thorough");
assert.equal(result.rigor.chosen_by, "operator");
assert.equal(result.breadth.policy, "forensic");
assert.equal(result.breadth.chosen_by, "operator");
assert.equal(result.strategy.name, "orchestrate");
assert.equal(result.strategy.chosen_by, "operator");
assert.equal(result.gates.round_code, "check");
assert.ok(!result.warnings.some((w) => w.code === "run-profile-override"));
JS
then
    echo "  ✓ --run accepts equal operator scalars"
else
    err "equal operator scalars did not resolve through the named profile (exit $run_profile_equal_status): $(head -2 "$scratch/run-profile-equal.err")"
fi
if [ "$run_profile_label_status" -eq 0 ] && node - "$scratch/run-profile-label.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.equal(result.rigor.level, "thorough");
assert.equal(result.rigor.chosen_by, "operator");
assert.ok(result.warnings.some((w) => w.code === "run-profile-override" &&
  w.message.includes('run profile "lane-test" overrides rigor "standard" from label with "thorough"')));
JS
then
    echo "  ✓ --run overrides a conflicting label scalar with a source warning"
else
    err "label scalar was not overridden with its source (exit $run_profile_label_status): $(head -2 "$scratch/run-profile-label.err")"
fi
if [ "$run_profile_default_status" -eq 0 ] && node - "$scratch/run-profile-default.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.ok(!result.warnings.some((w) => w.code === "run-profile-override"));
JS
then
    echo "  ✓ --run replaces differing defaults without treating them as overrides"
else
    err "default values were reported as run-profile overrides (exit $run_profile_default_status): $(head -2 "$scratch/run-profile-default.err")"
fi
if [ "$run_profile_label_equal_status" -eq 0 ] && node - "$scratch/run-profile-label-equal.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.equal(result.rigor.chosen_by, "operator");
assert.equal(result.breadth.chosen_by, "operator");
assert.equal(result.strategy.chosen_by, "operator");
assert.ok(!result.warnings.some((w) => w.code === "run-profile-override" && w.message.includes("overrides rigor")));
JS
then
    echo "  ✓ a run profile reports equal label values as operator-chosen"
else
    err "an equal rigor label was not attributed to the run profile (exit $run_profile_label_equal_status): $(head -2 "$scratch/run-profile-label-equal.err")"
fi
if [ "$run_profile_default_equal_status" -eq 0 ] && node - "$scratch/run-profile-default-equal.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.equal(result.rigor.chosen_by, "operator");
assert.equal(result.breadth.chosen_by, "operator");
assert.equal(result.strategy.chosen_by, "operator");
assert.ok(!result.warnings.some((w) => w.code === "run-profile-override"));
JS
then
    echo "  ✓ a run profile marks all default-equal axes as operator-chosen"
else
    err "default-equal axes were not attributed to the selected run (exit $run_profile_default_equal_status): $(head -2 "$scratch/run-profile-default-equal.err")"
fi
if [ "$run_profile_merge_base_label_status" -eq 0 ] && [ ! -s "$scratch/run-profile-merge-base-label.err" ] && node - "$scratch/run-profile-merge-base-label.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.equal(result.run.name, "standardize-repo");
assert.equal(result.rigor.level, "standard");
assert.equal(result.rigor.chosen_by, "operator");
assert.equal(result.breadth.chosen_by, "operator");
assert.equal(result.strategy.chosen_by, "operator");
assert.equal(result.warnings.filter((w) => w.code === "run-profile-override").length, 1);
assert.match(result.warnings[0].message, /overrides rigor "deep" from label with "standard"/);
JS
then
    echo "  ✓ merge-base branch validation preserves label source and emits one clean override warning"
else
    err "merge-base run-profile resolution failed or lost label provenance (exit $run_profile_merge_base_label_status): $(head -2 "$scratch/run-profile-merge-base-label.err")"
fi
if [ "$run_profile_risk_status" -eq 0 ] && [ "$run_profile_standard_status" -eq 0 ] && node \
    - "$scratch/run-profile-risk.json" "$scratch/run-profile-standard.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const [risk, standard] = process.argv.slice(2).map((file) => JSON.parse(readFileSync(file, "utf8")));
assert.equal(risk.rigor.chosen_by, "operator");
assert.equal(standard.roles.implementer.tier, "standard");
assert.equal(standard.roles.implementer.source, "rigor-profile");
assert.equal(risk.roles.implementer.tier, "local");
assert.equal(risk.roles.implementer.source, "derived");
assert.equal(risk.roles.implementer.profile_tier, standard.roles.implementer.tier);
JS
then
    echo "  ✓ --run leaves the derived issue Tier in charge of the implementer"
else
    err "run profile displaced the issue's derived implementer tier (risk exit $run_profile_risk_status, standard exit $run_profile_standard_status)"
fi
if [ "$run_profile_text_status" -eq 0 ] && grep -Fxq 'run: lane-test (source: operator)' "$scratch/run-profile.txt"; then
    echo "  ✓ text output announces the named run and its operator source"
else
    err "text output omitted the run-profile announcement (exit $run_profile_text_status): $(head -2 "$scratch/run-profile-text.err")"
fi
if [ "$unknown_run_status" -eq 1 ] && grep -Fq 'run profile "does-not-exist" has no [run.does-not-exist] table' "$scratch/run-unknown.err"; then
    echo "  ✓ unknown run names are refused"
else
    err "unknown run profile was not refused (exit $unknown_run_status): $(head -2 "$scratch/run-unknown.err")"
fi

if node --input-type=module - "$support/devflow-policy.mjs" "$support/lib/toml-lite.mjs" \
    "$scratch/run-profile/.devflow.toml" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const { resolvePolicy, validateResolvedPolicy, PolicyError } = await import(pathToFileURL(process.argv[2]));
const { parseToml } = await import(pathToFileURL(process.argv[3]));
const base = parseToml(readFileSync(process.argv[4], "utf8"));
const resolved = resolvePolicy(base, {
    run: "lane-test", rigor: "thorough", breadth: "forensic", strategy: "orchestrate",
});
assert.doesNotThrow(() => validateResolvedPolicy(resolved));
assert.equal(resolved.rigor.chosen_by, "operator");
for (const [field, value] of [
    ["rigor", "missing-rigor"],
    ["breadth", "missing-breadth"],
    ["strategy", "missing-strategy"],
]) {
    const invalid = structuredClone(base);
    invalid.run.invalid = { ...invalid.run["lane-test"], [field]: value };
    assert.throws(() => resolvePolicy(invalid), PolicyError, `invalid ${field} reference was accepted`);
}
const invalidGate = structuredClone(base);
invalidGate.run.invalid = { ...invalidGate.run["lane-test"], gates: { unknown_gate: "check" } };
assert.throws(() => resolvePolicy(invalidGate), /does not name a key in \[gates\]/);
JS
then
    echo "  ✓ library projection validates and every profile axis/key must reference its policy table"
else
    err "run-profile reference or retained-projection validation failed"
fi

sed 's/round_code = "check"/round_code = "missing-target"/' \
    "$scratch/run-profile/.devflow.toml" >"$scratch/run-profile-invalid-gate.toml"
set +e
(cd "$scratch/run-profile" && node scripts/devflow-policy.mjs resolve \
    --policy "$scratch/run-profile-invalid-gate.toml" --registry agent-registry.json \
    --taskfile-dir . --run lane-test --json >"$scratch/run-invalid-gate.json" 2>"$scratch/run-invalid-gate.err")
invalid_gate_status=$?
set -e
if [ "$invalid_gate_status" -eq 1 ] && node - "$scratch/run-invalid-gate.json" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const result = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.ok(result.cross_validation.errors.includes(
    '[run.lane-test].gates.round_code = "missing-target" is not an existing Taskfile target',
));
JS
then
    echo "  ✓ selected gate targets are checked against the Taskfile"
else
    err "a run-profile gate target absent from the Taskfile was not refused (exit $invalid_gate_status)"
fi

mkdir -p "$scratch/old-run-closure"
printf '%s\n' 'process.stdout.write("OLD-RUN-READER-RAN\\n");' >"$scratch/old-run-closure/devflow-policy.mjs"
set +e
node "$support/devflow-policy.mjs" resolve --closure "$scratch/old-run-closure" \
    --policy "$fixtures/policy.toml" --run lane-test --json \
    >"$scratch/old-run-closure.out" 2>"$scratch/old-run-closure.err"
old_run_closure_status=$?
set -e
if [ "$old_run_closure_status" -eq 1 ] && grep -Fq 'predates named run profiles' "$scratch/old-run-closure.err" &&
    ! grep -Fq 'OLD-RUN-READER-RAN' "$scratch/old-run-closure.out"; then
    echo "  ✓ --closure refuses readers that would drop --run"
else
    err "--closure delegated --run to a reader without named-profile support (exit $old_run_closure_status)"
fi

# The corpus drives the CLI, whose usage pre-check runs before the library.
# Keep the canonical library invariant covered for non-CLI consumers too.
echo "==> absent merge-base policy requires a branch policy in the library"
if node --input-type=module - "$support/devflow-policy.mjs" <<'JS'
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
const { resolvePolicy, PolicyError } = await import(pathToFileURL(process.argv[2]));
for (const doc of [null, undefined]) {
    assert.throws(() => resolvePolicy(doc, { mergeBasePolicyAbsent: true }), PolicyError);
}
JS
then
    echo "  ✓ library refuses an absent branch policy"
else
    err "resolvePolicy accepted an absent merge-base policy without a branch policy"
fi

# With the absent-base flag the candidate is validated under the requested
# selections, as on the present-base path: a broken selected table is an
# ordinary invalid-policy exit 1 with a reader diagnostic, never an uncaught
# exception (review round 1, harmon-devkit#1264 port).
echo "==> absent merge-base policy validates the candidate under the requested rigor"
make_repo "$scratch/absent" "$support/devflow-policy.mjs"
# The built-in fallback accepts only rigor "standard", so the candidate's
# default must differ from it for the selected table to go unchecked.
sed -e 's/^default_rigor    = "standard"$/default_rigor    = "thorough"/' \
    -e 's/^rounds            = "standard"$/rounds            = "no-such-rounds"/' \
    "$fixtures/policy.toml" >"$scratch/absent/.devflow.toml"
set +e
(cd "$scratch/absent" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --merge-base-policy-absent --merge-base-registry agent-registry.json \
    --registry agent-registry.json \
    --taskfile-dir . --rigor standard --json >/dev/null 2>"$scratch/absent.err")
status=$?
set -e
if [ "$status" -eq 1 ] && grep -q '^devflow-policy: ' "$scratch/absent.err" &&
    ! grep -q '^    at ' "$scratch/absent.err"; then
    echo "  ✓ broken selected table is an invalid-policy exit 1"
else
    err "absent-base resolve with a broken selected table exited $status: $(head -2 "$scratch/absent.err")"
fi

# Under the absent-base flag only --merge-base-registry governs: the branch's
# own --registry must never satisfy governance cross-validation (Codex cloud
# review cycle 1 on #1343, finding 4).
echo "==> absent merge-base policy routes governance to --merge-base-registry only"
make_repo "$scratch/route" "$support/devflow-policy.mjs"
set +e
(cd "$scratch/route" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --merge-base-policy-absent --registry agent-registry.json --taskfile-dir . --json \
    >"$scratch/route-branch.json" 2>/dev/null)
branch_only=$?
(cd "$scratch/route" && node scripts/devflow-policy.mjs resolve --policy .devflow.toml \
    --merge-base-policy-absent --registry agent-registry.json \
    --merge-base-registry agent-registry.json --taskfile-dir . --json \
    >/dev/null 2>/dev/null)
with_base=$?
set -e
if [ "$branch_only" -eq 3 ] && grep -q 'no registry was supplied' "$scratch/route-branch.json" &&
    [ "$with_base" -eq 0 ]; then
    echo "  ✓ the branch registry never satisfies governance cross-validation"
else
    err "registry routing under the absent flag: branch-only exit $branch_only, with merge-base registry exit $with_base"
fi

# A --closure reader written before the flag (one that accepts any option)
# would drop it and let the branch policy govern; delegation must refuse
# instead (Codex cloud review cycle 1 on #1343, finding 1).
echo "==> --closure refuses a reader that predates --merge-base-policy-absent"
mkdir -p "$scratch/oldclosure"
printf '%s\n' 'process.stdout.write("OLD-READER-RAN\n");' >"$scratch/oldclosure/devflow-policy.mjs"
set +e
node "$support/devflow-policy.mjs" resolve --closure "$scratch/oldclosure" --policy "$fixtures/policy.toml" \
    --merge-base-policy-absent --json >"$scratch/oldclosure.out" 2>"$scratch/oldclosure.err"
old_status=$?
set -e
if [ "$old_status" -eq 1 ] && grep -Fq 'predates --merge-base-policy-absent' "$scratch/oldclosure.err" &&
    ! grep -Fq 'OLD-READER-RAN' "$scratch/oldclosure.out"; then
    echo "  ✓ delegation refuses a reader that would drop the flag"
else
    err "--closure delegated --merge-base-policy-absent to a reader that predates it (exit $old_status)"
fi

# The merge-base argument checks run BEFORE --closure delegation in both
# entrypoints (harmon-devkit#1345, review round 1): an older closure would skip
# them, so an empty --merge-base-policy must be refused before it can run. The
# stub closures accept anything and announce themselves if they run.
echo "==> merge-base argument checks run before --closure delegation"
mkdir -p "$scratch/anyclosure"
printf '%s\n' 'process.stdout.write("STUB-CLOSURE-RAN\n");' >"$scratch/anyclosure/devflow-policy.mjs"
printf '%s\n' 'process.stdout.write("STUB-CLOSURE-RAN\n");' >"$scratch/anyclosure/dev-flow-exit.mjs"
set +e
node "$support/devflow-policy.mjs" resolve --closure "$scratch/anyclosure" --policy "$fixtures/policy.toml" \
    --merge-base-policy "" --json >"$scratch/early-reader.out" 2>"$scratch/early-reader.err"
reader_status=$?
node "$support/dev-flow-exit.mjs" --closure "$scratch/anyclosure" --run "$scratch" --stage review \
    --policy "$fixtures/policy.toml" --merge-base-policy "" --json >"$scratch/early-exit.out" 2>"$scratch/early-exit.err"
exit_status=$?
set -e
if [ "$reader_status" -eq 2 ] && grep -Fq -- '--merge-base-policy must be a non-empty file path' "$scratch/early-reader.err" &&
    ! grep -Fq STUB-CLOSURE-RAN "$scratch/early-reader.out"; then
    echo "  ✓ the reader refuses an empty --merge-base-policy before delegating"
else
    err "the reader delegated an empty --merge-base-policy to its --closure (exit $reader_status)"
fi
if [ "$exit_status" -eq 1 ] && grep -Fq -- '--merge-base-policy must be a non-empty file path' "$scratch/early-exit.err" &&
    ! grep -Fq STUB-CLOSURE-RAN "$scratch/early-exit.out"; then
    echo "  ✓ the exit engine refuses an empty --merge-base-policy before delegating"
else
    err "the exit engine delegated an empty --merge-base-policy to its --closure (exit $exit_status)"
fi
for spelling in --merge-base-policy= --merge-base-policy-absent=; do
    set +e
    node "$support/devflow-policy.mjs" resolve --closure "$scratch/anyclosure" --policy "$fixtures/policy.toml" \
        "$spelling" --json >"$scratch/early-eq.out" 2>"$scratch/early-eq.err"
    eq_status=$?
    set -e
    if [ "$eq_status" -eq 2 ] && grep -Fq -- "\"${spelling}…\" is not accepted" "$scratch/early-eq.err" &&
        ! grep -Fq STUB-CLOSURE-RAN "$scratch/early-eq.out"; then
        echo "  ✓ the reader refuses $spelling before delegating"
    else
        err "the reader delegated $spelling to its --closure (exit $eq_status)"
    fi
done

# The library refuses an absent merge base that also supplies a merge-base
# document, with otherwise valid v2 documents (finding 6).
echo "==> library refuses an absent merge base together with mergeBaseDoc"
if node --input-type=module - "$support/devflow-policy.mjs" "$support/lib/toml-lite.mjs" "$fixtures/policy.toml" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const { resolvePolicy, PolicyError } = await import(pathToFileURL(process.argv[2]));
const { parseToml } = await import(pathToFileURL(process.argv[3]));
const doc = parseToml(readFileSync(process.argv[4], "utf8"));
assert.doesNotThrow(() => resolvePolicy(doc, { mergeBasePolicyAbsent: true }));
assert.throws(() => resolvePolicy(doc, { mergeBasePolicyAbsent: true, mergeBaseDoc: doc }), PolicyError);
JS
then
    echo "  ✓ library refuses mergeBasePolicyAbsent with mergeBaseDoc"
else
    err "resolvePolicy accepted mergeBasePolicyAbsent together with a mergeBaseDoc"
fi

# A trusted caller that runs a merge-base reader DIRECTLY (dev-flow-support's
# step 0, /integrate's merge-base recipe) never goes through --closure, so the
# reader's own probe cannot see it. Both recipes decide the governing argument
# with lib/merge-base-policy.sh (harmon-devkit#1345, criteria 1, 2 and 4); the
# caller below mirrors their code exactly: the merge base's helper (a stop
# when the merge base predates it), then the one-word answer turned into an
# argument array, then the reader.
echo "==> trusted callers carry an absent merge-base policy"
helper="$support/lib/merge-base-policy.sh"
mbrepo="$scratch/mbrepo"
make_repo "$mbrepo" "$support/devflow-policy.mjs"
# The branch policy differs from the built-in fallback (review cap 3), so a
# resolution governed by the branch is visible in the output.
sed -e '/^\[rounds\.standard\]$/,/^$/ s/^review         = 3$/review         = 1/' \
    "$fixtures/policy.toml" >"$mbrepo/.devflow.toml"
cmp -s "$fixtures/policy.toml" "$mbrepo/.devflow.toml" &&
    err "the branch-policy edit changed nothing — update the sed alongside policy.toml"
(
    export GIT_CONFIG_GLOBAL="$scratch/gitconfig" GIT_CONFIG_NOSYSTEM=1
    git config --global user.name conformance
    git config --global user.email conformance@example.invalid
    cd "$mbrepo"
    git init -q
    git add scripts agent-registry.json Taskfile.yml
    git commit -q -m "chore: merge base without the helper or a policy"
    git tag prehelper
    cp "$helper" scripts/lib/merge-base-policy.sh
    git add scripts/lib/merge-base-policy.sh
    git commit -q -m "chore: merge base without a policy"
    git tag base
    git add .devflow.toml
    git commit -q -m "feat: the branch adds the policy"
    git tag branch
    printf '%s\n' '#!/usr/bin/env bash' 'echo absent' >scripts/lib/merge-base-policy.sh
    git commit -q -am "fix: a branch that rewrites the helper to answer absent"
    git tag rogue
    git checkout -q -b no-policy-anywhere base
    printf '\n' >>agent-registry.json
    git commit -q -am "fix: a governing change on a repository with no policy anywhere"
    git tag nopolicy
    git checkout -q branch
) >/dev/null 2>&1 || err "could not build the merge-base scratch repository"

# trusted_copy is the First adoption rule's one implementation. Step 0
# defines it, and /integrate's recipe carries a byte-identical copy so it runs
# in a fresh shell (harmon-devkit#1345, thread 4245138786); both mirrors below
# run it verbatim, and the two definitions may never drift.
step0_recipe="$repo_root/ai/skills/universal/dev-flow-support/SKILL.md"
int_recipe="$repo_root/ai/skills/universal/integrate/SKILL.md"
trusted_copy_src="$(sed -n '/^ *trusted_copy() {$/,/^ *}$/p' "$step0_recipe" | sed 's/^     //')"
int_trusted_copy_src="$(sed -n '/^trusted_copy() {$/,/^}$/p' "$int_recipe")"
[ -n "$trusted_copy_src" ] || err "dev-flow-support/SKILL.md defines no trusted_copy"
eval "$trusted_copy_src"
if [ -n "$int_trusted_copy_src" ] && [ "$trusted_copy_src" = "$int_trusted_copy_src" ] &&
    [ "$(grep -c '^ *trusted_copy() {$' "$step0_recipe")" -eq 1 ] &&
    [ "$(grep -c '^trusted_copy() {$' "$int_recipe")" -eq 1 ]; then
    echo "  ✓ step 0 and /integrate define trusted_copy once each, byte for byte identical"
else
    err "trusted_copy in integrate/SKILL.md is missing or differs from dev-flow-support step 0's"
fi

# run_caller BASE READER — the recipes' caller; prints the reader's stdout.
# The helper is a governing file: trusted_copy qualifies the merge base's copy,
# and without one the caller stops as indeterminate (2).
run_caller() {
    local base="$1" reader="$2" rel=scripts/lib/merge-base-policy.sh mb_helper mb_state
    rm -f "$scratch/mb-devflow.toml" "$scratch/mb-closure/$rel"
    mkdir -p "$scratch/mb-closure/scripts/lib"
    git show "${base}:${rel}" >"$scratch/mb-closure/$rel" 2>/dev/null || rm -f "$scratch/mb-closure/$rel"
    mb_helper="$(trusted_copy "$scratch/mb-closure/$rel")"
    [ -n "$mb_helper" ] || {
        echo "merge-base helper: the merge base's copy does not declare the capability — indeterminate" >&2
        return 2
    }
    mb_state="$(bash "$mb_helper" "$base" "$reader" "$scratch/mb-devflow.toml" .devflow.toml)" || return 1
    case "$mb_state" in
    present) mb_policy=(--merge-base-policy "$scratch/mb-devflow.toml") ;;
    absent) mb_policy=(--merge-base-policy-absent) ;;
    none) mb_policy=() ;;
    *) return 1 ;;
    esac
    node "$reader" resolve --policy .devflow.toml ${mb_policy[@]+"${mb_policy[@]}"} \
        --merge-base-registry agent-registry.json --registry agent-registry.json \
        --taskfile-dir . --json
}

set +e
state="$(cd "$mbrepo" && bash "$helper" base "$mbrepo/scripts/devflow-policy.mjs" "$scratch/mb-absent.toml" .devflow.toml)"
st=$?
set -e
if [ "$st" -eq 0 ] && [ "$state" = "absent" ] && [ ! -e "$scratch/mb-absent.toml" ]; then
    echo "  ✓ a merge base without .devflow.toml answers absent and writes nothing"
else
    err "absent merge base: exit $st, answer '$state'"
fi

set +e
(cd "$mbrepo" && run_caller base "$mbrepo/scripts/devflow-policy.mjs") >"$scratch/caller-absent.json" 2>"$scratch/caller-absent.err"
st=$?
set -e
if [ "$st" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.exit(r.source === "built-in-fallback" && r.rounds.review === 3 ? 0 : 1);
' "$scratch/caller-absent.json"; then
    echo "  ✓ a branch that adds the policy resolves under the built-in fallback, not its own policy"
else
    err "branch-adds-policy caller exited $st: $(head -2 "$scratch/caller-absent.err")"
fi

set +e
state="$(cd "$mbrepo" && bash "$helper" branch "$mbrepo/scripts/devflow-policy.mjs" "$scratch/mb-present.toml" .devflow.toml)"
st=$?
set -e
if [ "$st" -eq 0 ] && [ "$state" = "present" ] && cmp -s "$scratch/mb-present.toml" "$mbrepo/.devflow.toml"; then
    echo "  ✓ a merge base with .devflow.toml answers present and materializes its bytes"
else
    err "present merge base: exit $st, answer '$state'"
fi

set +e
(cd "$mbrepo" && bash "$helper" no-such-rev "$mbrepo/scripts/devflow-policy.mjs" "$scratch/mb-bad.toml" .devflow.toml) >"$scratch/bad.out" 2>/dev/null
bad=$?
(cd "$mbrepo" && bash "$helper" "" "$mbrepo/scripts/devflow-policy.mjs" "$scratch/mb-bad.toml" .devflow.toml) >"$scratch/empty.out" 2>/dev/null
empty=$?
set -e
if [ "$bad" -eq 2 ] && [ "$empty" -eq 2 ] && [ ! -s "$scratch/bad.out" ] && [ ! -s "$scratch/empty.out" ]; then
    echo "  ✓ an unresolvable or empty merge base is indeterminate, never absent"
else
    err "bad merge base: exit $bad / empty merge base: exit $empty (want 2 and 2, no answer)"
fi

# Criterion 4: an older reader that accepts any option would ignore the flag
# and let the branch policy govern. The caller must stop before running it.
printf '%s\n' 'process.stdout.write("OLD-READER-RAN\n");' >"$scratch/old-reader.mjs"
set +e
(cd "$mbrepo" && run_caller base "$scratch/old-reader.mjs") >"$scratch/caller-old.out" 2>"$scratch/caller-old.err"
st=$?
set -e
if [ "$st" -ne 0 ] && grep -Fq 'predates --merge-base-policy-absent' "$scratch/caller-old.err" &&
    ! grep -Fq 'OLD-READER-RAN' "$scratch/caller-old.out"; then
    echo "  ✓ the caller stops rather than hand the flag to a reader that predates it"
else
    err "the caller ran a reader that predates --merge-base-policy-absent (exit $st)"
fi

# The helper governs too (harmon-devkit#1345, disposition 1): a branch that
# rewrites it to answer "absent" must not swap the merge-base policy for the
# built-in fallback. The branch copy really does lie (the control below), so
# only running the merge base's copy keeps the merge-base policy (review 1).
set +e
state="$(cd "$mbrepo" && git checkout -q rogue && bash scripts/lib/merge-base-policy.sh branch x y)"
(cd "$mbrepo" && run_caller branch "$mbrepo/scripts/devflow-policy.mjs") >"$scratch/caller-rogue.json" 2>"$scratch/caller-rogue.err"
st=$?
set -e
if [ "$state" = "absent" ] && [ "$st" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.exit(r.source !== "built-in-fallback" && r.rounds.review === 1 ? 0 : 1);
' "$scratch/caller-rogue.json"; then
    echo "  ✓ a branch that rewrites the helper to answer absent still resolves the merge-base policy"
else
    err "rogue helper: control answered '$state', caller exited $st: $(head -2 "$scratch/caller-rogue.err")"
fi

# First adoption: a merge base that predates the helper stops as
# indeterminate, never running the branch's copy.
set +e
(cd "$mbrepo" && run_caller prehelper "$mbrepo/scripts/devflow-policy.mjs") >"$scratch/caller-prehelper.out" 2>"$scratch/caller-prehelper.err"
st=$?
set -e
(cd "$mbrepo" && git checkout -q branch) || err "could not restore the scratch checkout"
if [ "$st" -eq 2 ] && [ ! -s "$scratch/caller-prehelper.out" ] && grep -Fq 'indeterminate' "$scratch/caller-prehelper.err"; then
    echo "  ✓ a merge base that predates the helper stops as indeterminate"
else
    err "first adoption exited $st (want 2, no output)"
fi

# Neither side has a policy (challenge round 1): step 0 fired on another
# governing file, so the helper answers "none" and each recipe passes NEITHER
# merge-base flag; the reader refuses --merge-base-policy-absent without an
# existing --policy file. run_recipe mirrors each recipe's own invocation:
# step 0 resolves the closure's reader with --taskfile-dir <closure>;
# /integrate re-execs through --closure with --taskfile-dir . It records the
# merge-base arguments it passed in $scratch/recipe-args.
run_recipe() {
    local mode="$1" base="$2" dir="$scratch/recipe-$1" mb_state
    rm -rf "$dir"
    mkdir -p "$dir/scripts/lib"
    git show "${base}:scripts/devflow-policy.mjs" >"$dir/scripts/devflow-policy.mjs" &&
        git show "${base}:scripts/lib/toml-lite.mjs" >"$dir/scripts/lib/toml-lite.mjs" &&
        git show "${base}:scripts/lib/merge-base-policy.sh" >"$dir/scripts/lib/merge-base-policy.sh" &&
        git show "${base}:agent-registry.json" >"$dir/agent-registry.json" &&
        git show "${base}:Taskfile.yml" >"$dir/Taskfile.yml" || return 2
    mb_state="$(bash "$dir/scripts/lib/merge-base-policy.sh" "$base" "$dir/scripts/devflow-policy.mjs" \
        "$dir/devflow.toml" .devflow.toml)" || return 1
    case "$mb_state" in
    present) mb_policy=(--merge-base-policy "$dir/devflow.toml") ;;
    absent) mb_policy=(--merge-base-policy-absent) ;;
    none) mb_policy=() ;;
    *) return 1 ;;
    esac
    printf '%s|%s\n' "$mb_state" "${mb_policy[*]-}" >"$scratch/recipe-args"
    case "$mode" in
    step0)
        node "$dir/scripts/devflow-policy.mjs" resolve --policy .devflow.toml ${mb_policy[@]+"${mb_policy[@]}"} \
            --merge-base-registry "$dir/agent-registry.json" --registry agent-registry.json \
            --taskfile-dir "$dir" --json
        ;;
    integrate)
        node "$dir/scripts/devflow-policy.mjs" resolve \
            --policy .devflow.toml ${mb_policy[@]+"${mb_policy[@]}"} \
            --merge-base-registry "$dir/agent-registry.json" \
            --registry agent-registry.json --taskfile-dir . --json
        ;;
    esac
}

for mode in step0 integrate; do
    for case_ in "nopolicy base none built-in-fallback" "branch base absent built-in-fallback"; do
        read -r head mbase answer source_ <<<"$case_"
        set +e
        (cd "$mbrepo" && git checkout -q "$head" && run_recipe "$mode" "$mbase") \
            >"$scratch/recipe.json" 2>"$scratch/recipe.err"
        st=$?
        set -e
        want_flag=""
        [ "$answer" = absent ] && want_flag="--merge-base-policy-absent"
        if [ "$st" -eq 0 ] && [ "$(cat "$scratch/recipe-args")" = "$answer|$want_flag" ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.exit(r.source === process.argv[2] ? 0 : 1);
' "$scratch/recipe.json" "$source_"; then
            echo "  ✓ $mode recipe, head $head: answers $answer, passes '${want_flag:-no flag}', resolves $source_"
        else
            err "$mode recipe, head $head: exit $st, args '$(cat "$scratch/recipe-args" 2>/dev/null)': $(head -2 "$scratch/recipe.err")"
        fi
    done
done
(cd "$mbrepo" && git checkout -q branch) || err "could not restore the scratch checkout"

# The integration chain — integrate's merge-base recipe, then its integration
# exit — resolves ONE governing policy in every merge-base state, and
# trusted_copy picks each governing copy by its capability marker alone
# (harmon-devkit#1345, challenge rounds 2-3, review round 3).
echo "==> the integration chain resolves one governing policy"
exrepo="$scratch/exrepo"
exfix="$repo_root/ai/schemas/fixtures/exit/integration-cap-reached-with-p1-capped"
assets_rel=ai/skills/universal/dev-flow-support/assets
mkdir -p "$exrepo/$assets_rel"
cp -R "$support/." "$exrepo/$assets_rel/"
# The fixture policy caps integration at 2, which its two gating cycles reach
# (capped); the built-in fallback caps it at 4 (continue). A branch copy at
# cap 5 makes a branch-governed resolution visible too.
sed -e 's/^integration = 2$/integration = 5/' "$exfix/policy.toml" >"$scratch/branch-cap5.toml"
cmp -s "$exfix/policy.toml" "$scratch/branch-cap5.toml" &&
    err "the cap-5 edit changed nothing — update the sed alongside the fixture policy"
# Stale copies name every flag the recipe passes but lack the marker, so a
# selector that judged by flag names would pick them. Each announces itself.
node -e '
const fs = require("fs");
const lines = fs.readFileSync(process.argv[1], "utf8").split("\n")
  .filter((l) => !l.includes("dev-flow-capability: merge-base-absent-v1"));
lines.splice(1, 0, "process.stderr.write(\"STALE-ENGINE-RAN\\n\");");
fs.writeFileSync(process.argv[2], lines.join("\n"));
' "$support/dev-flow-exit.mjs" "$scratch/stale-engine.mjs"
# The stale reader is the current one without the marker; it announces itself
# only when run as the entry point, since the engine imports it as a sibling.
node -e '
const fs = require("fs");
const lines = fs.readFileSync(process.argv[1], "utf8").split("\n")
  .filter((l) => !l.includes("dev-flow-capability: merge-base-absent-v1"));
lines.splice(1, 0, "if (process.argv[1]?.endsWith(\"devflow-policy.mjs\")) process.stderr.write(\"STALE-READER-RAN\\n\");");
fs.writeFileSync(process.argv[2], lines.join("\n"));
' "$support/devflow-policy.mjs" "$scratch/stale-reader.mjs"
mkdir -p "$scratch/lib"
cp "$support/lib/integration-finder-requirements.mjs" "$scratch/lib/integration-finder-requirements.mjs"
stale_out="$(node "$scratch/stale-engine.mjs" 2>&1 || true)"
if grep -Fq -- '--merge-base-policy-absent' "$scratch/stale-engine.mjs" &&
    ! grep -Fq 'dev-flow-capability: merge-base-absent-v1' "$scratch/stale-engine.mjs" &&
    grep -Fq STALE-ENGINE-RAN <<<"$stale_out"; then
    echo "  ✓ the stale engine names every flag, lacks the marker, and announces itself"
else
    err "could not build the stale engine control"
fi
(
    export GIT_CONFIG_GLOBAL="$scratch/gitconfig" GIT_CONFIG_NOSYSTEM=1
    cd "$exrepo"
    git init -q
    git add -A
    git commit -q -m "chore: merge base without a policy"
    git tag mbnone
    git checkout -q -b stale-none
    cp "$scratch/stale-engine.mjs" "$assets_rel/dev-flow-exit.mjs"
    git commit -q -am "chore: merge base whose engine lacks the capability"
    git tag stalenone
    git checkout -q mbnone
    git checkout -q -b stale-reader
    cp "$scratch/stale-reader.mjs" "$assets_rel/devflow-policy.mjs"
    git commit -q -am "chore: merge base whose reader lacks the capability"
    git tag stalereader
    git checkout -q mbnone
    cp "$exfix/policy.toml" .devflow.toml
    git add .devflow.toml
    git commit -q -m "chore: merge base with a policy"
    git tag mbpresent
    git checkout -q -b stale-present
    cp "$scratch/stale-engine.mjs" "$assets_rel/dev-flow-exit.mjs"
    git commit -q -am "chore: merge base with a policy and an engine lacking the capability"
    git tag stalepresent
    git checkout -q mbpresent
    printf '%s\n' 'process.stdout.write(JSON.stringify({ outcome: "converged" }) + "\n");' \
        'process.exitCode = 20;' >"$assets_rel/dev-flow-exit.mjs"
    git commit -q -am "fix: a branch whose engine always converges"
    git tag rogue
) >/dev/null 2>&1 || err "could not build the integration-chain scratch repository"

# at REV [POLICY] — check out REV and make POLICY the branch's .devflow.toml
# ("-" removes it), as an uncommitted edit.
at() {
    git checkout -q -f "$1" && git clean -qfd || return 1
    case "${2:-}" in
    "") ;;
    -) rm -f .devflow.toml ;;
    *) cp "$2" .devflow.toml ;;
    esac
}

# mb_args is lifted verbatim from integrate/SKILL.md: it recomputes the
# governing arguments for the current head before each invocation.
mb_args_src="$(sed -n '/^mb_args() {$/,/^}$/p' "$int_recipe")"
[ -n "$mb_args_src" ] || err "integrate/SKILL.md defines no mb_args"
eval "$mb_args_src"

# run_integrate_chain BASE [THEN] — the reader's JSON lands in
# chain-reader.json, the engine's in chain-exit.json; returns the engine's
# status, or 90 on a stop. THEN, when given, changes the branch policy between
# the resolution and the exit, as a remediation push would ("-" removes it).
run_integrate_chain() {
    local base="$1" then="${2:-}" reader_dir="$assets_rel" mb_dir="$scratch/chain-mb" mb_reader mb_helper mb_engine
    local -a exit_args
    rm -rf "$mb_dir" "$scratch/chain-reader.json" "$scratch/chain-reader.err" "$scratch/chain-exit.json"
    mkdir -p "$mb_dir"
    git archive --format=tar "$base" -- "$reader_dir" | tar -x -C "$mb_dir" || return 90
    mb_reader="$(trusted_copy "$mb_dir/${reader_dir}/devflow-policy.mjs")"
    [ -n "$mb_reader" ] || return 90
    mb_helper="$(trusted_copy "$mb_dir/${reader_dir}/lib/merge-base-policy.sh")"
    [ -n "$mb_helper" ] || return 90
    mb_args || return 90
    # No registry here: the reader then exits 3 (unchecked references) but
    # still prints the resolution, and only its governing caps are compared.
    node "$mb_reader" resolve \
        --policy .devflow.toml ${mb_policy[@]+"${mb_policy[@]}"} --json >"$scratch/chain-reader.json" 2>"$scratch/chain-reader.err"
    case "$then" in
    "") ;;
    -) rm -f .devflow.toml ;;
    *) cp "$then" .devflow.toml ;;
    esac
    mb_args || return 90
    exit_args=(--run "$exfix/run" --stage integration --policy .devflow.toml
        ${mb_policy[@]+"${mb_policy[@]}"} --json)
    mb_engine="$(trusted_copy "$mb_dir/${reader_dir}/dev-flow-exit.mjs")"
    [ -n "$mb_engine" ] || return 90
    node "$mb_engine" "${exit_args[@]}" >"$scratch/chain-exit.json"
}

# json_field FILE EXPR — EXPR evaluated against the parsed FILE as `r`.
json_field() {
    node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.stdout.write(String(eval(process.argv[2])));
' "$1" "$2" 2>/dev/null || true
}

# The table: case, merge base (checkout), branch policy ("-" none), the
# branch policy a push leaves before the exit ("=" unchanged, "-" removed),
# the cap the reader resolves for the first head, and the verdict the engine
# must reach for the head it runs on ("stop": indeterminate, and no engine
# runs). A stale merge-base copy never runs: the stage stops instead.
while read -r name rev policy then cap verdict; do
    [ "$then" = "=" ] && then=""
    set +e
    (cd "$exrepo" && at "$rev" "$policy" && run_integrate_chain "$rev" "$then") 2>"$scratch/chain.err"
    st=$?
    set -e
    got_cap="$(json_field "$scratch/chain-reader.json" r.rounds.integration)"
    got_verdict="$(json_field "$scratch/chain-exit.json" r.outcome)"
    ran_stale=no
    grep -Fqs -e STALE-ENGINE-RAN -e STALE-READER-RAN \
        "$scratch/chain.err" "$scratch/chain-reader.err" "$scratch/chain-exit.json" && ran_stale=yes
    if [ "$verdict" = stop ]; then
        if [ "$st" -eq 90 ] && [ ! -e "$scratch/chain-exit.json" ] && [ "$ran_stale" = no ]; then
            echo "  ✓ $name: stops as indeterminate, and no engine runs"
        else
            err "$name: exit $st (want 90), stale ran: $ran_stale"
        fi
    elif [ "$got_cap" = "$cap" ] && [ "$got_verdict" = "$verdict" ] && [ "$ran_stale" = no ]; then
        echo "  ✓ $name: the reader resolves integration cap $cap and the engine decides under it ($verdict)"
    else
        err "$name: reader cap '$got_cap' (want $cap), engine '$got_verdict' exit $st (want $verdict), stale ran: $ran_stale: $(head -2 "$scratch/chain.err")"
    fi
done <<EOF
present mbpresent $scratch/branch-cap5.toml = 2 capped
absent mbnone $exfix/policy.toml = 4 continue
none mbnone - = 4 continue
branch-deletes-policy mbpresent - = 2 capped
absent-then-push-removes-policy mbnone $exfix/policy.toml - 4 continue
none-then-push-adds-policy mbnone - $exfix/policy.toml 4 continue
stale-engine-absent stalenone $exfix/policy.toml = - stop
stale-engine-none stalenone - = - stop
stale-engine-branch-deletes-policy stalepresent - = - stop
stale-reader-absent stalereader $exfix/policy.toml = - stop
EOF

# A branch engine that always converges must not change the verdict.
set +e
(cd "$exrepo" && at rogue && node "$assets_rel/dev-flow-exit.mjs") >"$scratch/exit-ctl.json" 2>/dev/null
ctl=$?
(cd "$exrepo" && at rogue && run_integrate_chain mbpresent) 2>"$scratch/chain.err"
st=$?
set -e
if [ "$ctl" -eq 20 ] && [ "$(json_field "$scratch/exit-ctl.json" r.outcome)" = converged ] &&
    [ "$st" -eq 22 ] && [ "$(json_field "$scratch/chain-exit.json" r.outcome)" = capped ]; then
    echo "  ✓ a branch engine that always converges does not change the verdict (capped)"
else
    err "rogue engine: control exit $ctl, chain exit $st: $(head -2 "$scratch/chain.err")"
fi
(cd "$exrepo" && at mbpresent) || err "could not restore the chain scratch checkout"

if grep -Fq 'node "$mb_engine"' "$int_recipe" &&
    grep -Fq 'git archive --format=tar "$base" -- "$reader_dir"' "$int_recipe" &&
    grep -Fq 'mb_engine="$(trusted_copy "$mb_dir/${reader_dir}/dev-flow-exit.mjs")"' "$int_recipe" &&
    [ "$(grep -c '^mb_args || exit 1$' "$int_recipe")" -eq 2 ] &&
    grep -Fq 'lib/merge-base-policy.sh`, and the exit engine `dev-flow-exit.mjs`' "$int_recipe"; then
    echo "  ✓ integrate/SKILL.md runs the merge-base engine and routes engine edits to it"
else
    err "integrate/SKILL.md does not run the merge-base dev-flow-exit.mjs on the merge-base path"
fi

# Both recipes call the helper and pass its answer, never a bare
# `git show "${base}:.devflow.toml"` or an unconditional --merge-base-policy.
for recipe in "$repo_root/ai/skills/universal/dev-flow-support/SKILL.md" \
    "$repo_root/ai/skills/universal/integrate/SKILL.md"; do
    if grep -Fq 'lib/merge-base-policy.sh' "$recipe" && grep -Fq '${mb_policy[@]+"${mb_policy[@]}"}' "$recipe" &&
        grep -Fq 'none) mb_policy=()' "$recipe" && grep -Fq 'devflow.toml" .devflow.toml)' "$recipe" &&
        grep -Fq 'bash "$mb_helper"' "$recipe" && ! grep -Fq 'pinned_mb_' "$recipe" &&
        ! grep -Fq '$support_dir/lib/merge-base-policy.sh' "$recipe" &&
        ! grep -Fq 'git show "${base}:.devflow.toml"' "$recipe"; then
        echo "  ✓ ${recipe#"$repo_root"/} carries the absent-base state"
    else
        err "${recipe#"$repo_root"/} does not decide its merge-base argument through lib/merge-base-policy.sh"
    fi
done

echo "==> conformance corpus against the vendored reader"
make_repo "$scratch/repo" "$support/devflow-policy.mjs" "$fixtures/corpus-policy.toml" "$fixtures/corpus-registry.json"
if (cd "$scratch/repo" && python3 "$runner" --repo "$scratch/repo" --fixture "$corpus" --config "$scratch/repo/.devflow.toml"); then
    echo "  ✓ corpus passes"
else
    err "the vendored reader fails harmon-init's conformance corpus (output above)"
fi

echo "==> mutation control: a reader that ignores an honored pin must fail the corpus"
mutant="$scratch/mutant-devflow-policy.mjs"
# The one statement that applies an honored pin to the implementer. Any
# leading indentation is accepted and kept (the replacement reuses the
# captured whitespace), so a reformat of the reader does not silently
# disarm the control; an absent anchor, or a sed that changed nothing,
# still fails loudly.
anchor_re='^[[:space:]]*tier = pin\.tier;$'
if ! grep -Eq "$anchor_re" "$support/devflow-policy.mjs"; then
    err "mutation anchor 'tier = pin.tier;' not found — update the control alongside the reader"
elif ! sed -E 's/^([[:space:]]*)tier = pin\.tier;$/\1tier = profileTier;/' "$support/devflow-policy.mjs" >"$mutant" ||
    cmp -s "$support/devflow-policy.mjs" "$mutant"; then
    err "the mutation did not change the reader — the anchor matched but the substitution did not apply"
else
    make_repo "$scratch/mutant" "$mutant" "$fixtures/corpus-policy.toml" "$fixtures/corpus-registry.json"
    if (cd "$scratch/mutant" && python3 "$runner" --repo "$scratch/mutant" --fixture "$corpus" --config "$scratch/mutant/.devflow.toml") >"$scratch/mutant.log" 2>&1; then
        err "the corpus PASSED a reader that ignores pins — the runner is not exercising the tier rungs"
    elif grep -q 'pin' "$scratch/mutant.log"; then
        echo "  ✓ mutant rejected ($(grep -c '^FAIL:' "$scratch/mutant.log") failing case(s))"
    else
        err "the mutant failed, but not on a pin case — inspect: $(head -3 "$scratch/mutant.log")"
    fi
fi

# harmon-devkit#734: malformed v2 input is refused, never silently accepted.
# Each row mutates this repository's fixture base policy (the file itself is
# never edited) and names the gap it pins. Controls beside the table prove
# the refusals are no wider than the gaps.
echo "==> malformed v2 policy input is refused (harmon-devkit#734)"
if node --input-type=module - "$support/devflow-policy.mjs" "$fixtures/policy.toml" \
    "$fixtures/agent-registry.json" >"$scratch/malformed.log" 2>&1 <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const { readBranchPolicy, resolvePolicy, validateResolvedPolicy, crossValidate, PolicyError } = await import(pathToFileURL(process.argv[2]));
const base = readBranchPolicy(process.argv[3]);
const registry = JSON.parse(readFileSync(process.argv[4], "utf8"));
const floorBreak = (role) => (d) => {
    for (const r of ["orchestrator", "implementer", "challenger", "reviewer"]) d.rigor.standard[`${r}_tier`] = "frontier";
    d.rigor.standard[`${role}_tier`] = "standard";
};
const refused = [
    ["1 absent default_strategy", (d) => { delete d.default_strategy; }, /policy has no default_strategy/],
    ["2 orchestrator below implementer", floorBreak("orchestrator"), /role "orchestrator" tier "standard" is below the implementer tier "frontier"/],
    ["2 challenger below implementer", floorBreak("challenger"), /role "challenger" tier "standard" is below the implementer tier "frontier"/],
    ["2 reviewer below implementer", floorBreak("reviewer"), /role "reviewer" tier "standard" is below the implementer tier "frontier"/],
    ["3 scalar families", (d) => { d.role.reviewer.families = "gpt"; }, /\[role\.reviewer\]\.families must be an array/],
    ["3 scalar harnesses", (d) => { d.role.reviewer.harnesses = "codex-cli"; }, /\[role\.reviewer\]\.harnesses must be an array/],
    ["4 scalar convergence override", (d) => { d.rigor.standard.convergence = "stricter"; }, /\[rigor\.standard\]\.convergence must be a table/],
    ["5 composition sibling key", (d) => { d.convergence.converged.require_finder = "codex"; }, /accepts only "all", not require_finder/],
    ["5 nested composition sibling key", (d) => {
        d.convergence.diverging.any.push({ all: [{ predicate: "no_gating_findings" }], note: "x" });
    }, /accepts only "all", not note/],
    ["7 selected profile's own breadth is missing under a --breadth override", (d) => { d.rigor.standard.breadth = "missing"; },
        /\[breadth\.missing\] is missing \(pointed to by \[rigor\.standard\]\)/, { breadth: "light" }],
    ["forensic with a confidence stage enabled and min_rounds below 2", (d) => {
        d.rounds.forensic.review = 0;
        d.rounds.forensic.min_rounds = 1;
    }, /\[rounds\.forensic\]: forensic rigor requires min_rounds >= 2 \(got 1\)/, { rigor: "forensic" }],
    ["2 an authored profile_tier on a role table does not lift the floor", (d) => {
        delete d.rigor.standard.reviewer_tier;
        d.role.reviewer.tier = "local";
        d.role.reviewer.profile_tier = "apex";
    }, /role "reviewer" tier "local" is below the implementer tier/],
    // harmon-devkit#733: a present spend pointer that is not a table name.
    ["#733 numeric spend pointer", (d) => { d.rigor.standard.spend = 123; },
        /\[rigor\.standard\]: "spend" must be a string naming an existing \[spend\.\*\] table, got 123$/],
    ["#733 boolean spend pointer", (d) => { d.rigor.standard.spend = true; },
        /\[rigor\.standard\]: "spend" must be a string naming an existing \[spend\.\*\] table, got true$/],
    // Falsy pointers pin presence, not truthiness: a `!profile.spend` or
    // `== null` absence test would silently accept these as "no policy".
    ["#733 empty spend pointer", (d) => { d.rigor.standard.spend = ""; },
        /\[rigor\.standard\]: "spend" must be a string naming an existing \[spend\.\*\] table, got ""$/],
    ["#733 null spend pointer", (d) => { d.rigor.standard.spend = null; },
        /\[rigor\.standard\]: "spend" must be a string naming an existing \[spend\.\*\] table, got null$/],
];
for (const [name, mutate, message, opts = {}] of refused) {
    const doc = structuredClone(base);
    mutate(doc);
    assert.throws(() => resolvePolicy(doc, opts), (e) => e instanceof PolicyError && message.test(e.message), name);
    console.log(`  ✓ gap ${name} is refused`);
}

// Gap 6: a stage pool harness must be registered for that stage's role.
const poolErrors = (pool, reg = registry) => {
    const doc = structuredClone(base);
    doc.stage.review.pool = pool;
    return crossValidate(resolvePolicy(doc), reg, null, {}).filter((e) => e.includes(".pool"));
};
assert.deepEqual(poolErrors(["copilot-cli"]), [
    '[stage.review].pool includes "copilot-cli", whose registry entry permits only role(s) implementer, not reviewer',
]);
console.log("  ✓ gap 6 a pool harness without the stage's role is refused");
const scalarRoles = structuredClone(registry);
scalarRoles.harnesses.find((h) => h.slug === "copilot-cli").roles = "implementer";
assert.deepEqual(poolErrors(["copilot-cli"], scalarRoles), [
    '[stage.review].pool includes "copilot-cli", whose registry roles field is not an array',
]);
console.log("  ✓ gap 6 a pool harness whose roles field is not an array is refused");
// codex-cli is in [role.reviewer].harnesses, so it is otherwise eligible.
assert.deepEqual(poolErrors(["codex-cli"]), []);
const rolesless = structuredClone(registry);
delete rolesless.harnesses.find((h) => h.slug === "codex-cli").roles;
assert.deepEqual(poolErrors(["codex-cli"], rolesless), []);
console.log("  ✓ gap 6 control: a fit harness, or one with no roles field, is accepted");

for (const strategy of ["council", "panel"]) {
    const doc = structuredClone(base);
    doc.strategy[strategy] = doc.strategy.council;
    doc.stage.implement.pool = ["codex-cli"];
    const errors = crossValidate(resolvePolicy(doc, { strategy }), registry, null);
    assert.ok(errors.includes(`[strategy.${strategy}].distinct_families requires 2 distinct eligible families in the implement-stage pool, ` +
        "but only 1 (gpt) are available from fixed-family harnesses"));
}
console.log("  ✓ independent proposals require distinct families under either table name");

// Controls: the refusals are no wider than the gaps.
// #733: an absent spend pointer still means no spend policy, and a pointer
// naming a present [spend.*] table still resolves.
assert.ok(!Object.hasOwn(base.rigor.standard, "spend"), "the fixture base must leave [rigor.standard].spend absent");
assert.deepEqual(resolvePolicy(base).spend, { policy: null, max_tokens: null, max_usd: null, status: "UNENFORCED" });
const namedSpend = structuredClone(base);
namedSpend.spend = { capped: { max_tokens: 100 } };
namedSpend.rigor.standard.spend = "capped";
assert.deepEqual(resolvePolicy(namedSpend).spend, { policy: "capped", max_tokens: 100, max_usd: null, status: "UNENFORCED" });
console.log("  ✓ #733 control: an absent spend pointer stays UNENFORCED and a named one resolves");
// harmon-init renders this [rounds.forensic] when use_codex_review is false:
// with every reviewed stage off, the forensic two-round minimum does not apply.
const zeroCapForensic = structuredClone(base);
Object.assign(zeroCapForensic.rounds.forensic, { challenge: 0, review: 0, integration: 0, min_rounds: 0 });
assert.doesNotThrow(() => resolvePolicy(zeroCapForensic, { rigor: "forensic" }));
// Integration still enabled: the forensic floor applies.
const integrationOnlyForensic = structuredClone(base);
Object.assign(integrationOnlyForensic.rounds.forensic, { challenge: 0, review: 0, integration: 8, min_rounds: 0 });
assert.throws(() => resolvePolicy(integrationOnlyForensic, { rigor: "forensic" }),
    /\[rounds\.forensic\]: forensic rigor requires min_rounds >= 2 \(got 0\)/);
console.log("  ✓ forensic: the two-round floor is waived only with every reviewed stage off");
const runtime = resolvePolicy(base, { tierOverrides: { implementer: "apex" } });
assert.ok(runtime.disclosures.some((d) => d.code === "role-tier-floor"));
// The retained projection replays: the floor is checked on authored tiers.
assert.doesNotThrow(() => validateResolvedPolicy(JSON.parse(JSON.stringify(runtime))));
console.log("  ✓ control: a runtime override stays a disclosure and replays");
JS
then
    cat "$scratch/malformed.log"
else
    err "malformed-input refusals failed; output:"
    sed 's/^/    /' "$scratch/malformed.log" >&2
fi

# Gap 8: a malformed --task-targets file is the same indeterminate result as
# a failed --taskfile-dir (exit 3, structured JSON), never an exception.
printf '[' >"$scratch/targets-truncated.json"
printf '{"not":"an array"}' >"$scratch/targets-object.json"
printf '[1]' >"$scratch/targets-numbers.json"
for shape in truncated object numbers; do
    set +e
    node "$support/devflow-policy.mjs" resolve --policy "$fixtures/policy.toml" \
        --registry "$fixtures/agent-registry.json" \
        --task-targets "$scratch/targets-$shape.json" --json \
        >"$scratch/targets-$shape.out" 2>"$scratch/targets-$shape.err"
    targets_status=$?
    set -e
    if [ "$targets_status" -eq 3 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
if (!r.cross_validation.indeterminate.some((e) => e.startsWith("indeterminate: no Taskfile target list"))) process.exit(1);
' "$scratch/targets-$shape.out"; then
        echo "  ✓ gap 8 a $shape --task-targets file resolves indeterminate"
    else
        err "a $shape --task-targets file did not resolve indeterminate (exit $targets_status): $(head -2 "$scratch/targets-$shape.err")"
    fi
done
# A --task-targets with no path, or an empty one, is a usage error (exit 2).
for shape in valueless empty; do
    if [ "$shape" = valueless ]; then path_arg=(); else path_arg=(""); fi
    set +e
    node "$support/devflow-policy.mjs" resolve --policy "$fixtures/policy.toml" \
        --registry "$fixtures/agent-registry.json" --task-targets ${path_arg[@]+"${path_arg[@]}"} --json \
        >"$scratch/targets-$shape.out" 2>"$scratch/targets-$shape.err"
    targets_status=$?
    set -e
    if [ "$targets_status" -eq 2 ] && grep -Fq 'option --task-targets requires a file path' "$scratch/targets-$shape.err"; then
        echo "  ✓ gap 8 a --task-targets with an $shape path is a usage error"
    else
        err "an $shape --task-targets did not exit 2 as a usage error (exit $targets_status): $(head -2 "$scratch/targets-$shape.err")"
    fi
done

# harmon-devkit#2406: the malformed-input and replay gaps left after #734. Every
# row runs and reports on its own, so one failure does not hide the next.
echo "==> remaining malformed-input and replay gaps (harmon-devkit#2406)"
if node --input-type=module - "$support/devflow-policy.mjs" "$fixtures" "$scratch" \
    "$repo_root/docs/guides/skills-pin-policy.md" >"$scratch/gaps-2406.log" 2>&1 <<'JS'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const [readerPath, fixtures, scratch, guidePath] = process.argv.slice(2);
const { readBranchPolicy, resolvePolicy, validateResolvedPolicy, crossValidate, PolicyError } = await import(pathToFileURL(readerPath));
const base = readBranchPolicy(path.join(fixtures, "policy.toml"));
const registry = JSON.parse(readFileSync(path.join(fixtures, "agent-registry.json"), "utf8"));
let failed = 0;
const row = (name, check) => {
    try {
        check();
        console.log(`  ✓ ${name}`);
    } catch (e) {
        failed += 1;
        console.log(`  ✗ ${name}: ${e.message.split("\n").slice(0, 3).join(" | ")}`);
    }
};
const edited = (edit, source = base) => {
    const copy = structuredClone(source);
    edit(copy);
    return copy;
};
const refuses = (fn, message) => assert.throws(fn, (e) => e instanceof PolicyError && message.test(e.message));

// Replay. A recorded projection is edited the way each record shape differs.
const record = JSON.parse(JSON.stringify(resolvePolicy(structuredClone(base))));
const replays = (value) => validateResolvedPolicy(JSON.parse(JSON.stringify(value)));
const contradicts = (name, edit, message) => row(name, () => refuses(() => replays(edited(edit, record)), message));
const legitimate = (name, make) => row(`replay accepts ${name}`, () => assert.doesNotThrow(() => replays(make())));
const code = (role, tier, profile_tier, source) => ({ code: "off-profile-tier", role, tier, profile_tier, source });
const sentence = (text) => ({ kind: "off-profile-tier", detail: text });
const raise = (r) => Object.assign(r.roles.implementer, { tier: "frontier", source: "operator" });

contradicts("replay refuses an unknown profile_tier", (r) => { r.roles.implementer.profile_tier = "standrad"; },
    /roles\.implementer\.profile_tier "standrad" is not in tier_order/);
contradicts("replay refuses a raised tier with no runtime source", (r) => {
    r.roles.implementer.tier = "apex";
    r.disclosures = [code("implementer", "apex", "standard", "rigor-profile")];
}, /roles\.implementer\.tier "apex" differs from profile_tier "standard" but its source "rigor-profile" is not a runtime source/);
contradicts("replay refuses a raised tier with no disclosure", (r) => { raise(r); r.disclosures = []; },
    /roles\.implementer\.tier "frontier" differs from profile_tier "standard" with no matching off-profile-tier disclosure/);
for (const [name, disclosure] of [
    ["another tier", code("implementer", "apex", "standard", "operator")],
    ["another profile tier", code("implementer", "frontier", "economy", "operator")],
    ["another role", code("reviewer", "frontier", "standard", "operator")],
    ["another source", code("implementer", "frontier", "standard", "label")],
    ["another tier, in the older sentence", sentence("implementer tier apex (profile standard), source operator: pin")],
    ["another role, in the older sentence", sentence("reviewer tier frontier (profile standard), source operator: pin")],
]) {
    contradicts(`replay refuses a disclosure that names ${name}`, (r) => { raise(r); r.disclosures = [disclosure]; },
        /with no matching off-profile-tier disclosure/);
}

contradicts("replay refuses a record where only some roles lack profile_tier", (r) => { delete r.roles.reviewer.profile_tier; },
    /roles\.reviewer\.profile_tier is missing/);
contradicts("replay refuses a record where only the implementer lacks profile_tier", (r) => { delete r.roles.implementer.profile_tier; },
    /roles\.implementer\.profile_tier is missing/);
for (const role of ["orchestrator", "implementer", "challenger", "reviewer", "integrator"]) {
    contradicts(`replay refuses a raised ${role} tier with no disclosure`, (r) => {
        Object.assign(r.roles[role], { tier: "apex", source: "operator" });
        r.disclosures = [];
    }, new RegExp(`roles\\.${role}\\.tier "apex" differs from profile_tier "[a-z]+" with no matching off-profile-tier disclosure`));
}
for (const source of ["pinned", "derived"]) {
    contradicts(`replay refuses the source ${source} on a role other than the implementer`, (r) => {
        Object.assign(r.roles.reviewer, { tier: "frontier", source });
        r.disclosures = [code("reviewer", "frontier", "standard", source)];
    }, /roles\.reviewer\.tier "frontier" differs from profile_tier "standard" but its source "(pinned|derived)" is not a runtime source/);
}
contradicts("replay refuses an older sentence that runs on after the source", (r) => {
    raise(r);
    r.disclosures = [sentence("implementer tier frontier (profile standard), source operator-ish: a pin")];
}, /with no matching off-profile-tier disclosure/);
contradicts("replay refuses an older sentence with a colon and no space after the source", (r) => {
    raise(r);
    r.disclosures = [sentence("implementer tier frontier (profile standard), source operator:a pin")];
}, /with no matching off-profile-tier disclosure/);
contradicts("replay refuses a code entry that also carries a null kind", (r) => {
    raise(r);
    r.disclosures = [{ kind: null, ...code("implementer", "frontier", "standard", "operator") }];
}, /with no matching off-profile-tier disclosure/);
contradicts("replay refuses a code entry that also carries a kind", (r) => {
    raise(r);
    r.disclosures = [{ kind: "note", detail: "a pin", ...code("implementer", "frontier", "standard", "operator") }];
}, /with no matching off-profile-tier disclosure/);
legitimate("the older sentence that ends at the source", () => edited((r) => { raise(r); r.disclosures = [sentence("implementer tier frontier (profile standard), source operator")]; }, record));

legitimate("the code disclosure shape", () => edited((r) => { raise(r); r.disclosures = [code("implementer", "frontier", "standard", "operator")]; }, record));
legitimate("the older disclosure sentence", () => edited((r) => { raise(r); r.disclosures = [sentence("implementer tier frontier (profile standard), source operator: a pin")]; }, record));
legitimate("a record without profile_tier", () => edited((r) => { for (const role of Object.values(r.roles)) delete role.profile_tier; }, record));
row("replay accepts a recorded empty harnesses list", () => {
    assert.deepEqual(record.roles.orchestrator.harnesses, [], "the fixture record must carry an omitted list as []");
    assert.doesNotThrow(() => replays(record));
});
for (const role of ["orchestrator", "implementer", "challenger", "reviewer", "integrator"]) {
    legitimate(`a recorded empty harnesses list for the ${role}`, () => edited((r) => { r.roles[role].harnesses = []; }, record));
}
legitimate("an operator lowering", () => resolvePolicy(structuredClone(base), { tierOverrides: { implementer: "economy" } }));
legitimate("a label tier", () => resolvePolicy(structuredClone(base), { tierLabels: { reviewer: "apex" } }));
legitimate("a pinned tier", () => resolvePolicy(structuredClone(base), { pinnedTier: { tier: "apex", markerTrusted: true, valueTrusted: true } }));
legitimate("a derived tier", () => resolvePolicy(structuredClone(base), { issueTier: { risk: "critical", complexity: "m" } }));
legitimate("a record from before the floor", () => edited((r) => {
    Object.assign(r.roles.reviewer, { tier: "economy", profile_tier: "economy" });
}, record));
row("an authored floor break is still refused at load", () => refuses(
    () => resolvePolicy(edited((d) => { d.rigor.standard.reviewer_tier = "economy"; })),
    /role "reviewer" tier "economy" is below the implementer tier/));

// A convergence override table.
const override = (value) => () => resolvePolicy(edited((d) => { d.rigor.standard.convergence = value; }));
for (const [name, value, message] of [
    ["false expression", { converged: false }, /\[rigor\.standard\.convergence\]\.converged must be an object/],
    ["zero expression", { diverging: 0 }, /\[rigor\.standard\.convergence\]\.diverging must be an object/],
    ["empty-string expression", { diverging: "" }, /\[rigor\.standard\.convergence\]\.diverging must be an object/],
    ["empty table", {}, /\[rigor\.standard\]\.convergence must name at least one of converged, diverging/],
    ["misspelled key", { convergd: { all: [] } }, /\[rigor\.standard\]\.convergence has invalid keys; unsupported: convergd/],
]) {
    row(`convergence override with a ${name} is refused`, () => refuses(override(value), message));
}
row("a convergence override that loosens converged is refused", () => refuses(
    override({ converged: { any: structuredClone(base.convergence.converged.all) } }),
    /\[rigor\.standard\.convergence\]: rigor override changes composition from "all" to "any"/));
row("control: a tightening convergence override resolves", () =>
    assert.equal(override({ converged: structuredClone(base.convergence.converged) })().convergence.overridden, true));

// Role preference lists.
const preference = (key, value) => () => resolvePolicy(edited((d) => { d.role.reviewer[key] = value; }));
for (const [name, key, value, index] of [
    ["a table in harnesses", "harnesses", [{ slug: "codex-cli" }], 0],
    ["a table in families", "families", ["gpt", Object.assign(Object.create(null), { slug: "claude" })], 1],
    ["a number in harnesses", "harnesses", ["codex-cli", 1], 1],
    ["an empty string in families", "families", [""], 0],
]) {
    row(`${name} is refused by field and index`, () =>
        refuses(preference(key, value), new RegExp(`^\\[role\\.reviewer\\]\\.${key}\\[${index}\\] must be a nonempty string`)));
}
for (const role of ["orchestrator", "implementer", "challenger", "reviewer", "integrator"]) {
    row(`an authored empty harnesses list is refused for the ${role}`, () => refuses(
        () => resolvePolicy(edited((d) => { d.role[role].harnesses = []; })),
        new RegExp(`^\\[role\\.${role}\\]\\.harnesses is empty`)));
}
row("control: an omitted harnesses list resolves", () =>
    assert.deepEqual(resolvePolicy(edited((d) => { delete d.role.reviewer.harnesses; })).roles.reviewer.harnesses, []));

// Stage pools and the registry's harness roles.
const validated = (edit, reg = registry) => crossValidate(resolvePolicy(edited(edit)), reg, null, {}).filter((e) => !e.startsWith("indeterminate:"));
const poolError = /^\[stage\.review\]\.pool \(codex-cli\) has no harness that can run the reviewer at tier "standard"$/;
const onlyPoolError = (errors) => {
    assert.equal(errors.length, 1, JSON.stringify(errors));
    assert.match(errors[0], poolError);
};
// A role's harnesses and families are preferences (.devflow.toml): a pool is asked
// only for a harness that can run the role at the authored tier. claude-code-action
// is in no role's harnesses; claude-code-qwen is also of no role's families.
const stages = [["implement", "implementer"], ["challenge", "challenger"], ["review", "reviewer"], ["integration", "integrator"]];
for (const [stage, role] of stages) {
    for (const [what, harness] of [["harnesses", "claude-code-action"], ["families", "claude-code-qwen"]]) {
        row(`the ${stage} pool outside the ${role}'s ${what} resolves`, () =>
            assert.deepEqual(validated((d) => { d.stage[stage].pool = [harness]; }), []));
    }
    row(`the ${stage} pool whose only harness has no model at the ${role}'s tier is refused`, () => {
        const tier = resolvePolicy(structuredClone(base)).roles[role].tier;
        const noModel = structuredClone(registry);
        const qwen = noModel.families.find((f) => f.slug === "qwen");
        qwen.models = qwen.models.filter((m) => m.tier !== tier);
        assert.deepEqual(validated((d) => { d.stage[stage].pool = ["claude-code-qwen"]; }, noModel),
            [`[stage.${stage}].pool (claude-code-qwen) has no harness that can run the ${role} at tier "${tier}"`]);
    });
}
row("a review pool of the finder's harness resolves beside another reviewer preference", () =>
    assert.deepEqual(validated((d) => {
        assert.deepEqual(d.stage.review.finders, ["codex-verification"], "the fixture must pin the harness through its finder");
        d.role.reviewer.harnesses = ["claude-code"];
        d.stage.review.pool = ["codex-cli"];
    }), []));
row("a pool with no model at the authored tier is refused", () => {
    const noModel = structuredClone(registry);
    const gpt = noModel.families.find((f) => f.slug === "gpt");
    gpt.models = gpt.models.filter((m) => m.tier !== "standard");
    onlyPoolError(validated((d) => { d.stage.review.pool = ["codex-cli"]; }, noModel));
});
row("a pool that raised another error gets no second message", () => {
    const errors = validated((d) => { d.stage.review.pool = ["copilot-cli"]; });
    assert.equal(errors.length, 1, JSON.stringify(errors));
    assert.match(errors[0], /permits only role\(s\) implementer/);
});
// One able harness is enough, wherever it stands in the pool.
const withoutStandard = (...slugs) => {
    const reg = structuredClone(registry);
    for (const family of reg.families.filter((f) => slugs.includes(f.slug))) {
        family.models = family.models.filter((m) => m.tier !== "standard");
    }
    return reg;
};
for (const pool of [["claude-code-qwen", "codex-cli"], ["codex-cli", "claude-code-qwen"]]) {
    row(`control: a pool of ${pool.join(" then ")} is accepted when only codex-cli is able`, () =>
        assert.deepEqual(validated((d) => { d.stage.review.pool = pool; }, withoutStandard("qwen")), []));
}
row("a pool of two unable harnesses is refused and names both", () =>
    assert.deepEqual(validated((d) => { d.stage.review.pool = ["claude-code-qwen", "claude-code-deepseek"]; }, withoutStandard("qwen", "deepseek")),
        ['[stage.review].pool (claude-code-qwen, claude-code-deepseek) has no harness that can run the reviewer at tier "standard"']));
row("control: a family without a models list restricts nothing", () => {
    const reg = structuredClone(registry);
    delete reg.families.find((f) => f.slug === "qwen").models;
    assert.deepEqual(validated((d) => { d.stage.review.pool = ["claude-code-qwen"]; }, reg), []);
});
row("an empty pool gives only its own message", () => {
    const errors = validated((d) => { d.stage.review.pool = []; });
    assert.equal(errors.length, 1, JSON.stringify(errors));
    assert.match(errors[0], /^\[stage\.review\]\.pool is present but empty/);
});
row("control: the pool is judged at the authored tier, not an input-driven one", () => {
    const resolved = resolvePolicy(edited((d) => { d.stage.implement.pool = ["antigravity"]; }), { tierOverrides: { implementer: "micro" } });
    assert.deepEqual(crossValidate(resolved, registry, null, {}).filter((e) => e.includes(".pool")), []);
});
for (const [name, value] of [["a string", "reviewer"], ["null", null], ["a table", {}]]) {
    row(`a registry roles field that is ${name} is refused from role preferences`, () => {
        const bad = structuredClone(registry);
        bad.harnesses.find((h) => h.slug === "codex-cli").roles = value;
        assert.ok(validated(() => {}, bad).includes('[role.reviewer].harnesses includes "codex-cli", whose registry roles field is not an array'));
    });
}

// --task-targets: the path and one of three causes, in both schema versions,
// beside the no-list entry, which stays byte for byte.
// The v2 registry does not know the v3 fixture's finders, so a v3 policy is read without one.
const v2Registry = path.join(fixtures, "agent-registry.json");
const reader = (args) => {
    const run = spawnSync(process.execPath, [readerPath, "resolve", "--json", ...args], { encoding: "utf8" });
    assert.ifError(run.error);
    assert.ok(run.stdout, run.stderr);
    return { status: run.status, output: JSON.parse(run.stdout) };
};
const lists = [
    ["missing", null, "could not be read"],
    ["truncated", "[", "did not parse as JSON"],
    ["object", '{"tasks":[]}', "is not a JSON array of target names"],
    ["numbers", "[1]", "is not a JSON array of target names"],
];
const noList = "indeterminate: no Taskfile target list was supplied — gate slugs could not be checked";
const shown = (list, cause) => `indeterminate: --task-targets ${JSON.stringify(list)} ${cause}`;
const carries = (entries, list, cause) => {
    assert.ok(entries.includes(noList), JSON.stringify(entries));
    assert.ok(entries.includes(shown(list, cause)), JSON.stringify(entries));
};
const v3 = path.join(fixtures, "v3", "base.toml");
for (const [shape, body, cause] of lists) {
    const list = path.join(scratch, `gaps-targets-${shape}.json`);
    if (body !== null) writeFileSync(list, body);
    row(`a ${shape} --task-targets file is named with its cause (v2)`, () => {
        const { status, output } = reader(["--policy", path.join(fixtures, "policy.toml"), "--registry", v2Registry, "--task-targets", list]);
        assert.equal(status, 3);
        carries(output.cross_validation.indeterminate, list, cause);
    });
    row(`a ${shape} --task-targets file is named with its cause (v3)`, () => {
        const { status, output } = reader(["--policy", v3, "--task-targets", list]);
        assert.equal(status, 3, JSON.stringify(output.cross_validation.errors));
        carries(output.cross_validation.indeterminate, list, cause);
    });
}
row("a version 3 branch copy under a version 2 base reports the cause too", () => {
    const list = path.join(scratch, "gaps-targets-truncated.json");
    const { status, output } = reader(["--policy", v3, "--merge-base-policy", path.join(fixtures, "policy.toml"),
        "--merge-base-registry", v2Registry, "--task-targets", list]);
    assert.equal(status, 3);
    carries(output.branch_cross_validation.indeterminate, list, "did not parse as JSON");
});

row("the skills-pin guide says to check the policy on the branch that advances the pin", () => {
    const guide = readFileSync(guidePath, "utf8").split("\n## Check the policy with the target reader\n")[1]?.split("\n## ")[0] ?? "";
    for (const needed of [".skills-sync.yaml", "task sync:skills", "task test:devflow-policy"]) {
        assert.ok(guide.includes(needed), `the guide section does not carry ${needed}`);
    }
});
process.exit(failed ? 1 : 0);
JS
then
    cat "$scratch/gaps-2406.log"
else
    err "malformed-input and replay gaps (#2406) failed; output:"
    sed 's/^/    /' "$scratch/gaps-2406.log" >&2
fi

# A branch whose only difference is an empty [stage.review].finders still
# resolves under the merge-base policy (exit 0); the gap is reported in
# branch_cross_validation, not raised while reading the candidate.
sed 's/^finders = \["codex-verification"\]$/finders = []/' "$fixtures/policy.toml" >"$scratch/branch-nofinders.toml"
printf '%s\n' '["check","verify","security","security:secrets","challenge:codex","review:codex"]' >"$scratch/targets-mb.json"
set +e
node "$support/devflow-policy.mjs" resolve --policy "$scratch/branch-nofinders.toml" \
    --merge-base-policy "$fixtures/policy.toml" --registry "$fixtures/agent-registry.json" \
    --merge-base-registry "$fixtures/agent-registry.json" --task-targets "$scratch/targets-mb.json" --json \
    >"$scratch/mb-nofinders.out" 2>"$scratch/mb-nofinders.err"
mb_status=$?
set -e
if [ "$mb_status" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
if (r.source !== "merge-base") process.exit(1);
if (!r.branch_cross_validation.errors.includes("[stage.review] has no finders configured but [rounds.standard].review is 3 (> 0)")) process.exit(1);
' "$scratch/mb-nofinders.out"; then
    echo "  ✓ a branch-only empty review finder list resolves under the merge base and is reported"
else
    err "merge-base resolve of a branch with no review finders (exit $mb_status): $(head -2 "$scratch/mb-nofinders.err")"
fi

# harmon-devkit#730: a registry whose top level, collection, or collection
# entry is the wrong shape resolves indeterminate (exit 3, structured JSON),
# never an uncaught TypeError. Each row: name | mutation of the fixture
# registry `r` | expected exit | report field | entry the field's
# indeterminate list must hold (empty: no shape diagnostic at all) | entry its
# errors list must hold (empty: unchecked) | policy (fixture, or
# empty-implement-pool) | extra resolve arguments. The branch row puts the
# malformed registry on the candidate side of a merge-base resolve, which
# reports it without gating. A malformed registry never hides the checks that
# read only the policy (empty-pool-malformed-registry), and a supplied falsy
# top level is refused as not an object, never reported as absent.
echo "==> malformed registry collections resolve indeterminate (harmon-devkit#730)"
node -e '
const fs = require("fs");
const s = fs.readFileSync(process.argv[1], "utf8");
if (!s.includes("[stage.implement]\n")) process.exit(1);
fs.writeFileSync(process.argv[2], s.replace("[stage.implement]\n", "[stage.implement]\npool = []\n"));
' "$fixtures/policy.toml" "$scratch/registry-empty-implement-pool.toml"
registry_rows=(
    'families-object|r.families = {}|3|cross_validation|registry families is not an array||fixture|'
    'harnesses-object|r.harnesses = {}|3|cross_validation|registry harnesses is not an array||fixture|'
    'finders-object|r.finders = {}|3|cross_validation|registry finders is not an array||fixture|'
    'families-scalar|r.families = "claude"|3|cross_validation|registry families is not an array||fixture|'
    'families-null-entry|r.families.unshift(null)|3|cross_validation|registry families[0] is not an object||fixture|'
    'family-models-null-entry|r.families[0].models.unshift(null)|3|cross_validation|registry families[0].models[0] is not an object||fixture|'
    'harnesses-string-entry|r.harnesses.push("codex-cli")|3|cross_validation|is not an object||fixture|'
    'finders-array-entry|r.finders.unshift([])|3|cross_validation|registry finders[0] is not an object||fixture|'
    'top-level-array|r = []|3|cross_validation|the registry is not a JSON object||fixture|'
    'top-level-null|r = null|3|cross_validation|the registry is not a JSON object||fixture|'
    'top-level-false|r = false|3|cross_validation|the registry is not a JSON object||fixture|'
    'top-level-zero|r = 0|3|cross_validation|the registry is not a JSON object||fixture|'
    'top-level-empty-string|r = ""|3|cross_validation|the registry is not a JSON object||fixture|'
    'empty-pool-malformed-registry|r.families.push("stray")|1|cross_validation|is not an object|[stage.implement].pool is present but empty|empty-implement-pool|'
    'added-finder|r.finders = {}|3|cross_validation|per-run finder additions could not be checked||fixture|--add-finder review:codex-adversarial'
    'branch-registry|r.families = {}|0|branch_cross_validation|registry families is not an array||fixture|--merge-base-policy BASE_POLICY --merge-base-registry BASE_REGISTRY'
    'absent-collection-control|delete r.families|1|cross_validation||references unknown family|fixture|'
)
for row in "${registry_rows[@]}"; do
    IFS='|' read -r name mutation want_status field needle error_needle policy extra <<<"$row"
    node -e '
const fs = require("fs");
const r = new Function("r", `${process.argv[2]}; return r;`)(JSON.parse(fs.readFileSync(process.argv[1], "utf8")));
fs.writeFileSync(process.argv[3], JSON.stringify(r));
' "$fixtures/agent-registry.json" "$mutation" "$scratch/registry-$name.json"
    policy_file="$fixtures/policy.toml"
    [ "$policy" = empty-implement-pool ] && policy_file="$scratch/registry-empty-implement-pool.toml"
    extra_args=()
    for word in $extra; do
        case "$word" in
        BASE_POLICY) extra_args+=("$fixtures/policy.toml") ;;
        BASE_REGISTRY) extra_args+=("$fixtures/agent-registry.json") ;;
        *) extra_args+=("$word") ;;
        esac
    done
    set +e
    node "$support/devflow-policy.mjs" resolve --policy "$policy_file" \
        --registry "$scratch/registry-$name.json" --task-targets "$fixtures/task-targets.json" \
        ${extra_args[@]+"${extra_args[@]}"} --json \
        >"$scratch/registry-$name.out" 2>"$scratch/registry-$name.err"
    registry_status=$?
    set -e
    if [ "$registry_status" -eq "$want_status" ] && node -e '
const fs = require("fs");
const [out, errFile, field, needle, errorNeedle] = process.argv.slice(1);
if (/TypeError/.test(fs.readFileSync(errFile, "utf8"))) process.exit(1);
const report = JSON.parse(fs.readFileSync(out, "utf8"))[field];
const entries = report.indeterminate;
const shape = entries.filter((e) => / is not an (array|object)/.test(e));
if (needle === "" ? shape.length > 0 : !entries.some((e) => e.includes(needle))) process.exit(1);
if (entries.some((e) => e.includes("no registry was supplied"))) process.exit(1);
if (errorNeedle !== "" && !report.errors.some((e) => e.includes(errorNeedle))) process.exit(1);
' "$scratch/registry-$name.out" "$scratch/registry-$name.err" "$field" "$needle" "$error_needle"; then
        echo "  ✓ registry $name resolves as expected (exit $registry_status)"
    else
        err "registry $name (exit $registry_status, want $want_status): $(head -3 "$scratch/registry-$name.err")"
    fi
done
# The text report shows a malformed branch registry too, without gating on
# it: the merge base governs the exit.
set +e
node "$support/devflow-policy.mjs" resolve --policy "$fixtures/policy.toml" \
    --registry "$scratch/registry-branch-registry.json" --task-targets "$fixtures/task-targets.json" \
    --merge-base-policy "$fixtures/policy.toml" --merge-base-registry "$fixtures/agent-registry.json" \
    >"$scratch/registry-branch-text.out" 2>"$scratch/registry-branch-text.err"
registry_status=$?
set -e
if [ "$registry_status" -eq 0 ] &&
    grep -qF 'branch cross-validation indeterminate' "$scratch/registry-branch-text.out" &&
    grep -qF 'registry families is not an array' "$scratch/registry-branch-text.out"; then
    echo "  ✓ registry branch-registry-text reports the branch registry in the text report (exit 0)"
else
    err "registry branch-registry-text (exit $registry_status, want 0 with the branch indeterminate entry printed): $(head -3 "$scratch/registry-branch-text.err")"
fi

# harmon-devkit#2261: the reader resolves a schema v3 file into its
# orchestration and run scopes. One table of library cases over the v3 base
# fixture (each mutates a copy and states the expected answer or refusal),
# then the CLI contract: exit 3 for every v3 resolution, the v3-only options,
# and --closure delegation ahead of any v3 code.
echo "==> schema v3 resolves into the orchestration and run scopes (harmon-devkit#2261)"
v3_base="$fixtures/v3/base.toml"
if node --input-type=module - "$support/devflow-policy.mjs" "$v3_base" "$fixtures/policy.toml" "$repo_root/.devflow.schema.json" \
    >"$scratch/v3-library.log" 2>&1 <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const { readBranchPolicy, resolvePolicy, crossValidate, detectShape, requireStageResolution, validateResolvedPolicy, V3_SOURCES, TOPOLOGY_FIELDS } = await import(pathToFileURL(process.argv[2]));
const v3 = readBranchPolicy(process.argv[3]);
const v2 = readBranchPolicy(process.argv[4]);
const copy = (doc, edit = () => {}) => { const d = structuredClone(doc); edit(d); return d; };
// A library caller opts in to the v3 projection; the CLI always does.
const V3 = { acceptSchemaV3: true };
const resolve = (edit, opts = {}) => resolvePolicy(copy(v3, edit), { ...V3, ...opts });
// The spec's sketch lists no cost class for its secret scan, so every
// resolution of this base carries the one gate-cost-default warning (#2265,
// asserted in its own section). These rows assert every other warning.
const warned = (r) => r.warnings.filter((w) => w.code !== "gate-cost-default");
// Every value in both blocks is { value, source } with a source from the
// closed set, and an override names what it replaced.
const entries = (r) => [
  ...Object.entries(r.orchestration).map(([k, e]) => [`orchestration.${k}`, e]),
  ["run.rigor", r.run.rigor], ["run.strategy", r.run.strategy],
  ...["rounds", "breadth", "gates", "roles"].flatMap((b) => Object.entries(r.run[b]).map(([k, e]) => [`run.${b}.${k}`, e])),
];
const checkEntries = (r) => {
  for (const [name, e] of entries(r)) {
    assert.ok(e && Object.hasOwn(e, "value") && V3_SOURCES.includes(e.source), `${name} names no valid source: ${JSON.stringify(e)}`);
    if (e.overrides) assert.ok(V3_SOURCES.includes(e.overrides.source), `${name} override names no valid source`);
  }
  return r;
};
const at = (r, name) => entries(r).find(([n]) => n === name)?.[1];
const answers = [
  // [case, edit, opts, { entry name: [value, source, overridden value?, overridden source?] }]
  ["defaults", null, {}, {
    "orchestration.tier": ["frontier", "default"], "orchestration.lanes": ["auto", "default"],
    "orchestration.profile": [null, "default"], "orchestration.max_filling_batches": [1, "default"],
    "run.rigor": ["standard", "default"], "run.strategy": ["plan", "default"],
    "run.rounds.table": ["standard", "derived"], "run.rounds.fix_pushes": [4, "derived"],
    "run.breadth.challenge_finders": [1, "derived"], "run.gates.every_push": ["security:secrets", "derived"],
    "run.roles.challenger_tier": ["implementer+1", "derived"],
  }],
  ["operator rigor", null, { rigor: "deep" }, {
    "run.rigor": ["deep", "operator", "standard", "default"], "run.rounds.fix_pushes": [6, "derived"],
    "run.breadth.table": ["deep", "derived"],
  }],
  ["label rigor", null, { rigor: "light", rigorSource: "label" }, { "run.rigor": ["light", "label", "standard", "default"] }],
  ["operator breadth", null, { breadth: "forensic" }, {
    "run.breadth.table": ["forensic", "operator", "standard", "derived"], "run.breadth.review_finders": [3, "operator"],
  }],
  ["profile selects orchestration and run settings", null, { profile: "fleet" }, {
    "orchestration.profile": ["fleet", "operator"], "orchestration.tier": ["frontier", "profile"],
    "orchestration.lanes": [3, "profile"], "orchestration.max_lanes": [3, "profile"],
    "orchestration.max_in_flight": [9, "profile"], "run.rigor": ["standard", "profile"],
    "run.strategy": ["orchestrate", "profile"], "run.gates.table": ["default", "profile"],
  }],
  ["an operator rigor overrides the profile", null, { profile: "fleet", rigor: "deep" }, {
    "run.rigor": ["deep", "operator", "standard", "profile"],
  }],
  ["operator lanes and in-flight override [orchestration]", null, { lanes: 8, maxInFlight: 20 }, {
    "orchestration.lanes": [8, "operator", "auto", "default"],
    "orchestration.max_in_flight": [20, "operator", 15, "default"],
    "orchestration.max_lanes": [8, "operator", 5, "default"],
  }],
  ["operator lanes and in-flight override the profile", null, { profile: "fleet", lanes: 8, maxInFlight: 20 }, {
    "orchestration.lanes": [8, "operator", 3, "profile"],
    "orchestration.max_in_flight": [20, "operator", 9, "profile"],
  }],
  ["an operator lane count within max_lanes leaves it", null, { lanes: 4 }, {
    "orchestration.lanes": [4, "operator", "auto", "default"], "orchestration.max_lanes": [5, "default"],
  }],
];
for (const [name, edit, opts, want] of answers) {
  const r = checkEntries(resolve(edit ?? undefined, opts));
  assert.equal(r.policy_schema_version, 3, name);
  assert.equal(r.source, "operating", name);
  assert.match(r.indeterminate[0], /not resolved yet/, `${name}: a v3 resolution is always indeterminate`);
  for (const [entry, [value, source, overValue, overSource]] of Object.entries(want)) {
    const e = at(r, entry);
    assert.deepEqual([e?.value, e?.source], [value, source], `${name}: ${entry}`);
    if (overSource === undefined) assert.equal(e.overrides, undefined, `${name}: ${entry} reports no override`);
    else assert.deepEqual(e.overrides, { value: overValue, source: overSource }, `${name}: ${entry} override`);
  }
  console.log(`  ✓ ${name}`);
}
// #2659: numeric choices replace just the requested limits, after profile selection.
const standard = copy(v2, d => { d.run = { example: { rigor: "standard", breadth: "deep", strategy: "plan" } }; });
for (const selection of [{}, { breadth: "standard" }, { run: "example" }]) {
  const [lanes, runs] = selection.run ? [4, 20] : [3, 6];
  const limits = opts => {
    const { max_parallel_agents, max_in_flight, max_agent_runs } = resolvePolicy(standard, { ...selection, ...opts }).breadth;
    return [max_parallel_agents, max_in_flight, max_agent_runs];
  };
  assert.deepEqual(limits({}), [lanes, lanes, runs]);
  assert.deepEqual(limits({ lanes: 2 }), [2, lanes, runs]);
  assert.deepEqual(limits({ maxInFlight: 6 }), [lanes, 6, runs]);
  assert.deepEqual(limits({ maxAgentRuns: 1 }), [lanes, lanes, 1]);
  assert.deepEqual(limits({ lanes: 2, maxInFlight: 6, maxAgentRuns: 101 }), [2, 6, 101]);
}
for (const policy of [v2, null]) {
  assert.throws(() => resolvePolicy(policy, { lanes: "auto" }), /--lanes auto requires schema_version = 3/);
}
assert.throws(() => resolvePolicy(v2, { lanes: 4 }), /in-flight 3.*parallel-lanes 4.*in-flight.*4.*parallel-lanes.*3/);
assert.throws(() => resolve(undefined, { lanes: 6, maxInFlight: 2 }), /in-flight 2.*parallel-lanes 6.*in-flight.*6.*parallel-lanes.*2/);
for (const key of ["lanes", "maxInFlight", "maxAgentRuns"]) for (const value of [0, -1, 1.5, 2 ** 53, "3", null]) {
  assert.throws(() => resolvePolicy(v2, { [key]: value }), /integer/);
  assert.throws(() => resolve(undefined, { [key]: value }), /integer/);
}
for (const selection of [{}, { profile: "fleet" }, { breadth: "deep" }]) {
  const baseline = resolve(undefined, selection);
  const only = resolve(undefined, { ...selection, maxAgentRuns: 101 });
  assert.deepEqual(only.orchestration, baseline.orchestration);
  assert.deepEqual(only.run.breadth.max_agent_runs, { value: 101, source: "operator", overrides: baseline.run.breadth.max_agent_runs });
  const all = resolve(undefined, { ...selection, lanes: 2, maxInFlight: 6, maxAgentRuns: 9 });
  assert.deepEqual([all.orchestration.lanes.value, all.orchestration.max_in_flight.value, all.run.breadth.max_agent_runs.value], [2, 6, 9]);
  assert.deepEqual(all.run.breadth.max_parallel_agents, baseline.run.breadth.max_parallel_agents);
}
assert.throws(() => resolvePolicy(v2, { strategy: "council", maxAgentRuns: 2 }), /max_agent_runs=2.*no smaller.*max_agent_runs >= 3/);
assert.throws(() => resolvePolicy(v2, { strategy: "orchestrate", lanes: 1, maxInFlight: 1 }), /max_parallel_agents >= 2.*max_in_flight >= 2/);
const team = d => { d.strategy.orchestrate.min_agents = 4; };
assert.throws(() => resolve(team, { strategy: "orchestrate", maxAgentRuns: 2 }), /min_agents.*3.*max_agent_runs >= 3/);
assert.equal(resolve(team, { strategy: "orchestrate", maxAgentRuns: 3 }).run.breadth.max_agent_runs.value, 3);
const governedLimits = resolvePolicy(copy(v2, d => { d.breadth.standard.max_agent_runs = 99; }), { mergeBaseDoc: v2, lanes: 2 });
assert.equal(governedLimits.breadth.max_agent_runs, 6);
assert.equal(governedLimits.breadth.max_parallel_agents, 2);
const smallBranch = copy(v2, d => { d.breadth.standard.max_parallel_agents = 2; });
assert.equal(resolvePolicy(smallBranch, { mergeBaseDoc: v2, lanes: 3 }).breadth.max_parallel_agents, 3);
const four = copy(v2, team);
const parallelFour = (lanes, maxInFlight) => resolvePolicy(four, { strategy: "orchestrate", lanes, maxInFlight });
assert.throws(() => parallelFour(2, 1), /raise in-flight to 4 and parallel-lanes to 4/);
assert.equal(parallelFour(4, 4).breadth.max_in_flight, 4);
assert.throws(() => parallelFour(3, 4), /max_parallel_agents >= 4/);
assert.throws(() => parallelFour(4, 3), /raise in-flight to 4/);
assert.throws(() => parallelFour(5, 2), /raise in-flight to 5/);
for (const [policy, required] of [[opts => resolvePolicy(v2, opts), 2], [opts => resolve(team, opts), 3]]) {
  const limits = (maxInFlight, maxAgentRuns) => policy({ strategy: "orchestrate", lanes: 4, maxInFlight, maxAgentRuns });
  assert.throws(() => limits(3, 1), new RegExp(`raise in-flight to 4.*max_agent_runs >= ${required}`));
  assert.doesNotThrow(() => limits(4, required));
  assert.throws(() => limits(4, required - 1), /max_agent_runs >=/);
  assert.throws(() => limits(3, required), /raise in-flight to 4/);
}
const oversubscribed = d => Object.assign(d.orchestration, { lanes: 8, max_lanes: 8, max_in_flight: 5 });
assert.equal(resolve(oversubscribed).orchestration.lanes.value, 8);
assert.throws(() => resolve(oversubscribed, { maxAgentRuns: 7 }), /in-flight 5.*parallel-lanes 8/);
for (const opts of [{ lanes: 2 }, { maxInFlight: 4 }, { maxAgentRuns: 1 }, { lanes: 2, maxInFlight: 6, maxAgentRuns: 9 }]) {
  const b = resolvePolicy(null, opts).breadth;
  assert.deepEqual([b.max_parallel_agents, b.max_in_flight, b.max_agent_runs], [opts.lanes ?? 3, opts.maxInFlight ?? 9, opts.maxAgentRuns ?? 6]);
}
assert.throws(() => resolvePolicy(null, { lanes: 10 }), /in-flight 9.*parallel-lanes 10/);
console.log("  ✓ independent session limits, strategy minima and merge-base defaults");
// #2467: the same topology has the same cost under any table name.
// Cursory allows two runs and one concurrent agent in both fixtures.
for (const [name, topology, min_agents, parallel, synthesis, v2Needs, v3Needs] of [
  ["orchestrate", "lead-and-workers", 2, true, false, "max_parallel_agents >= 2", null],
  ["team", "lead-and-workers", 2, true, false, "max_parallel_agents >= 2", null],
  ["team", "lead-and-workers", 3, true, false, "max_agent_runs >= 3 and max_parallel_agents >= 3", "max_parallel_agents >= 2"],
  ["team", "lead-and-workers", 3, false, false, "max_agent_runs >= 3", null],
  ["team", "lead-and-workers", 4, false, false, "max_agent_runs >= 4", "max_agent_runs >= 3"],
  ["panel", "independent-proposals", 2, false, false, null, null],
  ["panel", "independent-proposals", 2, true, false, "max_parallel_agents >= 2", "max_parallel_agents >= 2"],
  ["panel", "independent-proposals", 2, false, true, "max_agent_runs >= 3", "max_agent_runs >= 3"],
]) {
  const edit = (d) => {
    d.strategy[name] = { topology, min_agents, ...(parallel && { coordination: "parallel-when-independent" }),
      ...(topology === "independent-proposals" && { synthesis }) };
  };
  const options = { strategy: name, breadth: "cursory" };
  const result = resolvePolicy(copy(v2, edit), options);
  const errors = crossValidate(result, null, null).filter((e) => e.startsWith(`strategy "${name}"`));
  assert.deepEqual(errors.map((e) => e.split(": needs ")[1]), v2Needs ? [v2Needs] : []);
  if (v3Needs) assert.throws(() => resolve(edit, options), (e) => e.message.endsWith(`: needs ${v3Needs}`));
  else assert.equal(resolve(edit, options).run.strategy.value, name);
}
console.log("  ✓ renamed strategies retain their topology costs and only v3 excludes the lead");
for (const [name, topology] of [["orchestrate", "lead-and-worker"], ["council", undefined], ["team", "workers"]]) {
  const edit = (d) => { d.strategy[name] = { min_agents: 20, ...(topology !== undefined && { topology }) }; };
  const options = { strategy: name, breadth: "cursory" };
  const diagnostic = `[strategy.${name}].topology`;
  assert.ok(crossValidate(resolvePolicy(copy(v2, edit), options), null, null).some((e) => e.includes(diagnostic)));
  assert.throws(() => resolve(edit, options), (e) => e.message.includes(diagnostic));
}
console.log("  ✓ v2 and v3 refuse missing and unknown strategy topologies under any name");
for (const [name, topology, overrides, fields] of [
  ["council", "single-agent", {}, ["selection", "synthesis", "min_agents", "distinct_families"]],
  ["orchestrate", "single-agent", { min_agents: 20 }, ["coordination", "min_agents"]],
  ["human-led", "human-directed", { synthesis: false }, ["synthesis"]],
  ["council", "lead-and-workers", {}, ["selection", "synthesis", "distinct_families"]],
  ["orchestrate", "lead-and-workers", { synthesis: true }, ["synthesis"]],
]) {
  const edit = (d) => { d.strategy[name] = { ...v2.strategy[name], topology, ...overrides }; };
  const options = { strategy: name, breadth: "cursory" };
  const expected = fields.map((field) => `[strategy.${name}].${field} is not allowed with topology ${topology}`);
  const errors = crossValidate(resolvePolicy(copy(v2, edit), options), null, null);
  assert.deepEqual(errors.filter((e) => e.startsWith(`[strategy.${name}]`)), expected);
  assert.throws(() => resolve(edit, options), (e) => e.message === expected.join("; "));
}
for (const strategy of ["oneshot", "plan", "plan-approved", "human-led", "council", "orchestrate"]) {
  const errors = crossValidate(resolvePolicy(v2, { strategy }), null, null);
  assert.ok(!errors.some((e) => e.startsWith(`[strategy.${strategy}]`) || e.startsWith(`strategy "${strategy}"`)));
  assert.equal(resolve((d) => { d.strategy[strategy] = v2.strategy[strategy]; }, { strategy }).run.strategy.value, strategy);
}
console.log("  ✓ v2 and v3 reject contradictory fields and accept all six shipped strategies");
// Derive each topology's optional fields independently from the schema.
const profile = JSON.parse(readFileSync(process.argv[5], "utf8")).$defs.strategy_profile;
const optional = Object.keys(profile.properties).filter((field) => !profile.required.includes(field));
const schemaFields = Object.fromEntries(profile.properties.topology.enum.map((topology) => {
  const forbidden = new Set();
  for (const rule of profile.allOf) {
    const match = rule.if.properties.topology;
    if (!(match.enum ?? [match.const]).includes(topology)) continue;
    for (const { required } of rule.then.not?.anyOf ?? []) {
      assert.equal(required.length, 1);
      forbidden.add(required[0]);
    }
  }
  return [topology, optional.filter((field) => !forbidden.has(field))];
}));
assert.deepEqual(TOPOLOGY_FIELDS, schemaFields);
console.log("  ✓ reader topology fields match the strategy_profile schema");
// #2264: static warnings include unselected levels. A usable shortfall is
// separate and depends on the caller's evidence for the governing list.
const finderEvidence = { implementer_family: "gpt", available: {
  "codex-adversarial": "gpt", "gemini-challenger": "gemini", "codex-verification": "gpt",
} };
const narrow = resolve((d) => { d.stage.challenge.finders.pop(); }, { finderEvidence });
assert.deepEqual(warned(narrow).map((w) => [w.code, w.stage, w.breadth, w.configured, w.requested]),
  [["finder-list-short", "challenge", "forensic", 2, 3]]);
assert.deepEqual(narrow.run.breadth.challenge_selected.value, ["gemini-challenger"]);
assert.ok(!narrow.indeterminate.some((e) => e.includes("breadth") || e.includes("finder availability")));
assert.match(narrow.indeterminate[0], /registry cross-validation and tier offsets are not resolved yet \(harmon-devkit#2263\)$/);
const wide = checkEntries(resolve(undefined, { breadth: "forensic", finderEvidence }));
assert.deepEqual(wide.run.breadth.max_parallel_agents, { value: 6, source: "operator" });
assert.deepEqual(wide.run.breadth.max_agent_runs, { value: 30, source: "operator" });
assert.match(wide.run.breadth.budget_scope.value, /sub-agents.*lane's own work.*excluding flow-dispatched passes/);
assert.deepEqual(wide.exceptions.filter((e) => e.code === "finder-shortfall").map((e) => e.stage), ["challenge", "review"]);
assert.equal(warned(wide).length, 0);
const governed = resolve((d) => { d.stage.challenge.finders = ["replacement"]; }, { mergeBaseDoc: v3, finderEvidence });
assert.deepEqual(governed.run.breadth, narrow.run.breadth);
assert.deepEqual(warned(governed), []);
assert.deepEqual(governed.branch_cross_validation.warnings.filter((w) => w.code === "finder-list-short").map((w) => w.breadth).sort(),
  ["deep", "forensic", "thorough"]);
assert.ok(governed.branch_cross_validation.indeterminate.some((e) => e.includes("candidate finder references were not checked")));
for (const [key, value] of [["challenge_finders", 0], ["review_finders", 1.5], ["max_parallel_agents", -1], ["max_agent_runs", "6"]]) {
  assert.throws(() => resolve((d) => { d.breadth.standard[key] = value; }), /must be a positive integer/);
}
assert.throws(() => resolve((d) => { d.breadth.on_shortfall = "skip"; }), /on_shortfall/);
assert.throws(() => resolve((d) => { d.stage.challenge.finders = []; }), /stage.challenge.*finder unavailable/);
console.log("  ✓ v3 warns across levels, selects from the governing policy and explains lane-only sub-agent limits");
// Runtime substitutes keep policy order, independent of primary family ranking.
{
  const policy = copy(v3, (d) => {
    d.stage.challenge = { finders: ["codex-adversarial"], finder_fallbacks: ["backup-z", "offline", "backup-a"] };
    d.stage.review = { finders: ["codex-verification"], finder_fallbacks: ["backup-r"] };
  });
  const registryDoc = { finders: [
    ...["codex-adversarial", "backup-z", "offline", "backup-a"].map((slug) => ({ slug, kind: "cli", role: "challenger" })),
    ...["codex-verification", "backup-r"].map((slug) => ({ slug, kind: "cli", role: "reviewer" })),
  ] };
  const options = { ...V3, registryDoc, breadth: "deep", finderEvidence: {
    ...finderEvidence, available: { ...finderEvidence.available, "backup-z": "gpt", "backup-a": "claude", "backup-r": "gemini" },
  } };
  const projected = resolvePolicy(policy, options);
  assert.deepEqual(projected.cross_validation.errors, []);
  assert.deepEqual(projected.stages.challenge.finder_fallbacks, ["backup-z", "backup-a"]);
  assert.deepEqual(projected.stages.review.finder_fallbacks, ["backup-r"]);
  const repeated = copy(policy, (d) => {
    d.stage.challenge.finder_fallbacks = ["codex-adversarial", "backup-z", "offline", "backup-a", "backup-z"];
    d.stage.review.finder_fallbacks = ["backup-r", "codex-verification", "backup-r"];
  });
  const unique = resolvePolicy(repeated, options);
  assert.deepEqual(unique.stages, projected.stages);
  assert.deepEqual(unique.run.breadth, projected.run.breadth);
  assert.deepEqual(projected.run.breadth.challenge_selected.value, ["codex-adversarial"]);
  assert.deepEqual(projected.run.breadth.review_selected.value, ["codex-verification"]);
  assert.deepEqual(projected.exceptions.filter((e) => e.code === "finder-shortfall").map((e) => e.stage), ["challenge", "review"]);
  const candidate = copy(policy, (d) => { d.stage.challenge.finder_fallbacks.reverse(); });
  const governed = resolvePolicy(candidate, { ...options, mergeBaseDoc: policy, mergeBaseRegistryDoc: registryDoc });
  assert.deepEqual(governed.stages.challenge.finder_fallbacks, ["backup-z", "backup-a"]);
  const wrongRole = copy(policy, (d) => { d.stage.challenge.finder_fallbacks.push("backup-r"); });
  const rejected = resolvePolicy(wrongRole, options);
  assert.match(rejected.cross_validation.errors.join(), /backup-r.*cannot run here/);
  assert.deepEqual(rejected.stages.challenge.finder_fallbacks, ["backup-z", "backup-a"]);
  assert.deepEqual(rejected.stages.review.finder_fallbacks, ["backup-r"]);
  const pending = resolvePolicy(policy, V3);
  assert.equal(pending.stages?.challenge, undefined);
  assert.throws(() => requireStageResolution(pending), /stage cannot operate.*#2263/);
  console.log("  ✓ v3 keeps eligible runtime fallbacks in governing order without filling primary slots");
}
// A label the profile replaces is warned about, never silently dropped.
const labelled = resolve(undefined, { profile: "fleet", rigor: "deep", rigorSource: "label" });
assert.deepEqual([labelled.run.rigor.value, labelled.run.rigor.source], ["standard", "profile"]);
assert.equal(labelled.warnings[0]?.code, "profile-override");
console.log("  ✓ a profile replacing a label rigor warns");
// fix_pushes is the cap's one name: remediation appears nowhere.
assert.ok(!JSON.stringify(resolve()).includes("remediation"), "a v3 resolution reports no remediation key");
console.log("  ✓ the fix_pushes cap is reported under one name");
const tiers = resolve(undefined, { issueTier: { risk: "low", complexity: "s" } });
assert.match(tiers.indeterminate.at(-1), /tier inputs \(--complexity\/--stored-tier\) are not applied to a schema v3 policy until harmon-devkit#2263$/);
assert.equal(resolve(undefined, { issueTier: { risk: "low" } }).indeterminate.some((e) => /tier inputs/.test(e)), false,
  "--risk alone is applied to the rigor, not reported as an unapplied tier input");
console.log("  ✓ the implementer's tier inputs are reported as not applied; --risk is applied");

// harmon-devkit#2262: rigor follows the issue's Risk as of the orchestration's
// start. One row per case: the inputs, then the resolved rigor [value, source,
// operator scope], the effective Risk [value, source] that landing alone and
// the ultrareview recommendation read, and the exception codes the
// announcement and the exceptions report list.
const byRisk = v3.rigor.by_risk;
const at0 = (value) => ({ value, actor: "octocat", trusted: true });
const riskRows = [
  ...Object.entries(byRisk).map(([risk, level]) => [`no instruction: Risk ${risk} derives ${level}`,
    { issueTier: { risk }, startRisk: at0(risk) }, [level, "derived"], [risk, "start"], risk === "trivial" ? ["rigor-below-default"] : []]),
  ["no Risk and no instruction: default_rigor", { startRisk: at0("none") }, ["standard", "default"], [null, "start"], []],
  ["a lowered Risk does not lower the level", { issueTier: { risk: "low" }, startRisk: at0("critical") },
    ["forensic", "derived"], ["critical", "start"], ["risk-decrease-ignored"]],
  ["a removed Risk is a decrease", { startRisk: at0("high") }, ["deep", "derived"], ["high", "start"], ["risk-decrease-ignored"]],
  // A first Risk is a raise by rank; only the rigor holds at default_rigor
  // when the Risk derives less (challenge round 1, finding 4).
  ["a first Risk below default_rigor holds the rigor there", { issueTier: { risk: "trivial" }, startRisk: at0("none") },
    ["standard", "default"], ["trivial", "current"], ["rigor-held-at-default"]],
  ["a first Risk under a forensic default_rigor is a raise, with the rigor held", { issueTier: { risk: "high" }, startRisk: at0("none") },
    ["forensic", "default"], ["high", "current"], ["rigor-held-at-default"], (d) => { d.default_rigor = "forensic"; }],
  ["a confirmed first Risk releases the hold", { issueTier: { risk: "trivial" }, startRisk: at0("none"), riskDecreaseConfirmed: "trivial" },
    ["light", "derived"], ["trivial", "current"], ["rigor-below-default"]],
  // Nothing is held when an operator level wins (challenge round 2, finding 5).
  ["an operator level over a first Risk holds nothing", { rigor: "deep", issueTier: { risk: "trivial" }, startRisk: at0("none") },
    ["deep", "operator", "issue"], ["trivial", "current"], ["rigor-off-default"]],
  // The accepted Risk: the high-water of raises already applied (finding 1).
  ["a fall below an applied raise is a decrease", { issueTier: { risk: "high" }, startRisk: at0("low"), riskAccepted: "critical" },
    ["forensic", "derived"], ["critical", "accepted"], ["risk-decrease-ignored"]],
  ["the current Risk at the accepted Risk keeps it", { issueTier: { risk: "critical" }, startRisk: at0("low"), riskAccepted: "critical" },
    ["forensic", "derived"], ["critical", "accepted"], []],
  ["an accepted Risk below the start changes nothing", { issueTier: { risk: "high" }, startRisk: at0("high"), riskAccepted: "low" },
    ["deep", "derived"], ["high", "start"], []],
  ["a confirmation of another value confirms nothing", { issueTier: { risk: "low" }, startRisk: at0("critical"), riskDecreaseConfirmed: "medium" },
    ["forensic", "derived"], ["critical", "start"], ["risk-decrease-ignored"]],
  ["a confirmed decrease applies", { issueTier: { risk: "low" }, startRisk: at0("critical"), riskDecreaseConfirmed: "low" },
    ["standard", "derived"], ["low", "confirmed"], []],
  ["a raised Risk applies at once", { issueTier: { risk: "high" }, startRisk: at0("low") }, ["deep", "derived"], ["high", "current"], []],
  ["a first Risk at or above default_rigor applies", { issueTier: { risk: "medium" }, startRisk: at0("none") },
    ["thorough", "derived"], ["medium", "current"], []],
  ["no start value: the current Risk governs, reported", { issueTier: { risk: "high" } }, ["deep", "derived"], ["high", "current"], ["risk-start-missing"]],
  ["an off-scale current Risk keeps the start value", { issueTier: { risk: "conflict" }, startRisk: at0("high") }, ["deep", "derived"], ["high", "start"], []],
  ["an issue instruction below the derived level", { rigor: "light", issueTier: { risk: "critical" }, startRisk: at0("critical") },
    ["light", "operator", "issue"], ["critical", "start"], ["rigor-off-default", "rigor-below-default"]],
  ["an issue instruction above the derived level", { rigor: "forensic", issueTier: { risk: "low" }, startRisk: at0("low") },
    ["forensic", "operator", "issue"], ["low", "start"], ["rigor-off-default"]],
  ["an instruction at the derived level is not off-default", { rigor: "standard", issueTier: { risk: "low" }, startRisk: at0("low") },
    ["standard", "operator", "issue"], ["low", "start"], []],
  ["an orchestration instruction below the derived level", { orchestrationRigor: "deep", issueTier: { risk: "critical" }, startRisk: at0("critical") },
    ["deep", "operator", "orchestration"], ["critical", "start"], ["rigor-off-default"]],
  ["the issue instruction outranks the orchestration's", { rigor: "thorough", orchestrationRigor: "deep", startRisk: at0("none") },
    ["thorough", "operator", "issue"], [null, "start"], ["rigor-off-default"]],
  ["the orchestration instruction outranks the profile", { profile: "fleet", orchestrationRigor: "light", startRisk: at0("none") },
    ["light", "operator", "orchestration"], [null, "start"], ["rigor-off-default", "rigor-below-default"]],
  ["a trusted label applies below the instructions", { rigor: "thorough", rigorSource: "label", issueTier: { risk: "low" }, startRisk: at0("low") },
    ["thorough", "label"], ["low", "start"], ["rigor-off-default"]],
];
for (const [name, opts, [level, source, scope], [riskValue, riskSource], codes, edit] of riskRows) {
  const r = checkEntries(resolve(edit, opts));
  assert.deepEqual([r.run.rigor.value, r.run.rigor.source, r.run.rigor.scope], [level, source, scope], `${name}: rigor`);
  assert.deepEqual([r.run.risk.effective.value, r.run.risk.effective.source], [riskValue, riskSource], `${name}: effective Risk`);
  assert.deepEqual(r.exceptions.map((e) => e.code).sort(), [...codes].sort(), `${name}: exceptions`);
  assert.deepEqual(r.run.risk.governs, ["rigor", "alone_at_risk", "recommend_ultrareview_at_risk"], `${name}: the effective Risk governs all three safeguards`);
  console.log(`  ✓ ${name}`);
}
// The details each exception carries for its reader.
const lowered = resolve(undefined, { issueTier: { risk: "low" }, startRisk: at0("critical") });
assert.deepEqual(lowered.run.risk.ignored_decrease, { from: "critical", to: "low" });
assert.match(lowered.exceptions[0].message, /critical when the orchestration started \(set by octocat\) and is now low; the decrease is ignored/);
assert.deepEqual(lowered.run.risk.start, { value: "critical", actor: "octocat", trusted: true });
console.log("  ✓ an ignored decrease names both values and the actor that set the start Risk");
const below = resolve(undefined, { rigor: "light", issueTier: { risk: "critical" }, startRisk: at0("critical") });
assert.deepEqual(below.exceptions.find((e) => e.code === "rigor-off-default"),
  { code: "rigor-off-default", source: "operator", scope: "issue", level: "light", derived_level: "forensic", direction: "below",
    message: "rigor light, from an operator instruction for the issue, is below the derived level forensic ([rigor.by_risk].critical)" });
assert.equal(below.exceptions.find((e) => e.code === "rigor-below-default").default_rigor, "standard");
console.log("  ✓ an off-default instruction names its direction, scope and derived level");
const missing = resolve(undefined, { issueTier: { risk: "high" } });
assert.ok(missing.indeterminate.some((e) => /Risk at the orchestration's start was not supplied/.test(e)), "a missing start value is indeterminate");
const offScale = resolve(undefined, { issueTier: { risk: "conflict" }, startRisk: at0("high") });
assert.ok(offScale.indeterminate.some((e) => /current Risk "conflict" is not one of/.test(e)), "an off-scale current Risk is indeterminate");
console.log("  ✓ a missing start value and an off-scale current Risk are reported indeterminate");
const confirmedRow = resolve(undefined, { issueTier: { risk: "low" }, startRisk: at0("critical"), riskDecreaseConfirmed: "low" });
assert.deepEqual([confirmedRow.run.risk.confirmed_decrease, warned(confirmedRow).map((w) => w.code)], [{ from: "critical", to: "low" }, ["risk-decrease-confirmed"]]);
const unused = resolve(undefined, { issueTier: { risk: "high" }, startRisk: at0("high"), riskDecreaseConfirmed: "low" });
assert.deepEqual(warned(unused).map((w) => w.code), ["risk-confirmation-unused"]);
console.log("  ✓ a confirmed decrease is disclosed, and an unused confirmation is warned about");
const afterRaise = resolve(undefined, { issueTier: { risk: "high" }, startRisk: at0("low"), riskAccepted: "critical" });
assert.deepEqual([afterRaise.run.risk.accepted, afterRaise.run.risk.ignored_decrease], ["critical", { from: "critical", to: "high" }]);
assert.match(afterRaise.exceptions[0].message, /^Risk was raised to critical during the orchestration and is now high; the decrease is ignored/);
assert.equal(resolve(undefined, { issueTier: { risk: "high" }, startRisk: at0("low") }).run.risk.accepted, null, "no accepted Risk behaves as before");
const held = resolve(undefined, { issueTier: { risk: "trivial" }, startRisk: at0("none") });
assert.deepEqual(held.run.risk.held_at_default, { risk: "trivial", level: "light", default_rigor: "standard" });
const released = resolve(undefined, { issueTier: { risk: "trivial" }, startRisk: at0("none"), riskDecreaseConfirmed: "trivial" });
assert.deepEqual([released.run.risk.held_at_default, warned(released).map((w) => w.code)], [null, ["rigor-hold-released"]]);
assert.equal(resolve(undefined, { rigor: "deep", issueTier: { risk: "trivial" }, startRisk: at0("none") }).run.risk.held_at_default, null,
  "an operator level leaves nothing held");
// The off-scale diagnostic names the base it actually kept (challenge round 2, finding 7).
const offScaleAccepted = resolve(undefined, { issueTier: { risk: "conflict" }, startRisk: at0("low"), riskAccepted: "critical" });
assert.ok(offScaleAccepted.indeterminate.some((e) => /the accepted Risk critical, raised during the orchestration, governs/.test(e)), "names the accepted base");
assert.equal(offScaleAccepted.run.risk.effective.value, "critical");
assert.ok(offScale.indeterminate.some((e) => /the Risk at the orchestration's start, high, governs/.test(e)), "names the start base");
console.log("  ✓ the accepted Risk and the default_rigor hold are reported with their values");
assert.equal(detectShape(v3).shape, "v3", "detectShape reports a v3 file as v3 (#2268)");
// A scalar [rigor] entry is malformed, never a shape marker: detection does not
// throw, and resolution refuses it with a policy error, never a TypeError.
for (const [label, doc, opts] of [["v3", v3, V3], ["v2", v2, {}]]) {
  const scalar = copy(doc, (d) => { d.rigor.standard = "standard"; });
  assert.doesNotThrow(() => detectShape(scalar), `detectShape on a scalar ${label} rigor entry`);
  assert.throws(() => resolvePolicy(scalar, { ...opts, rigor: "standard" }),
    (e) => e.constructor.name === "PolicyError", `a scalar ${label} rigor entry is a policy error`);
}
console.log("  ✓ a scalar [rigor] entry is a policy error in v2 and v3, never a TypeError");
assert.equal(detectShape(copy(v3, (d) => { d.default_method = "plan"; })).shape, "mixed", "a v3 file with a legacy marker is mixed");
console.log("  ✓ detectShape reports a v3 file as v3, and as mixed with an older marker");

const refused = [
  ["[run.*] in a v3 file names [profile.*]", (d) => { d.run = { lane: { rigor: "standard" } }; }, {},
    /\[run\.\*\] is not a schema v3 table: v3 names its profiles \[profile\.\*\]/],
  ["--run against a v3 file names [profile.*]", null, { run: "fleet" }, /a schema v3 policy names its profiles \[profile\.\*\]/],
  ["an unknown profile", null, { profile: "nope" }, /profile "nope" has no \[profile\.nope\] table/],
  ["a profile key outside the v3 set", (d) => { d.profile.fleet.round_code = "check"; }, { profile: "fleet" },
    /\[profile\.fleet\] has unknown key "round_code"/],
  ["a profile lane count that is not a count", (d) => { d.profile.fleet.lanes = 0; }, { profile: "fleet" },
    /\[profile\.fleet\]\.lanes must be "auto" or an integer >= 1/],
  ["an unknown top-level table", (d) => { d.bogus = {}; }, {}, /schema v3 policy has unknown key "bogus"/],
  // A legacy [method] table makes the file mixed: refused before resolution,
  // naming the stray key (harmon-devkit#2268).
  ["a legacy [method] table", (d) => { d.method = {}; }, {}, /mixes shapes: it declares schema_version 3 .*\[method\] — remove those keys/],
  ["no [orchestration]", (d) => { delete d.orchestration; }, {}, /no \[orchestration\] table/],
  ["[orchestration] without tier", (d) => { delete d.orchestration.tier; }, {}, /\[orchestration\] is missing "tier"/],
  ["[orchestration].lanes not a count", (d) => { d.orchestration.lanes = "many"; }, {}, /\[orchestration\]\.lanes must be "auto" or an integer >= 1/],
  ["an [orchestration] tier off the ladder", (d) => { d.orchestration.tier = "mythic"; }, {}, /\[orchestration\]\.tier must be a tier in tier_order/],
  ["an operator lane count that is not a count", null, { lanes: 0 }, /operator\.lanes must be "auto" or an integer >= 1/],
  ["a v2 orchestrator_tier names [orchestration].tier", (d) => { d.rigor.standard.orchestrator_tier = "apex"; }, {},
    /orchestrator_tier moved to \[orchestration\]\.tier/],
  ["a v2 implementer_tier is refused", (d) => { d.rigor.standard.implementer_tier = "frontier"; }, {},
    /implementer_tier is not a schema v3 rigor key/],
  ["a v2 remediation cap names fix_pushes", (d) => { d.rounds.standard.remediation = 4; }, {}, /remediation is renamed fix_pushes/],
  ["a rounds table without fix_pushes", (d) => { delete d.rounds.standard.fix_pushes; }, {}, /missing numeric "fix_pushes"/],
  ["forensic below two rounds", (d) => { d.rounds.forensic.min_rounds = 1; }, { rigor: "forensic" }, /forensic rigor requires min_rounds >= 2/],
  ["a missing breadth table", (d) => { d.rigor.standard.breadth = "missing"; }, {}, /\[breadth\.missing\] is missing/],
  ["a gates pointer at a settings table", (d) => { d.rigor.standard.gates = "cost"; }, {}, /\[gates\.cost\] is missing/],
  ["v3 options against a v2 policy", "v2", { profile: "fleet" }, /--profile select schema v3 orchestration settings/],
  // harmon-devkit#2262: [rigor.by_risk] is checked on every resolution, and
  // the rigor inputs are v3-only and validated.
  ["no [rigor.by_risk]", (d) => { delete d.rigor.by_risk; }, {}, /schema v3 policy has no \[rigor\.by_risk\] table/],
  ["a [rigor.by_risk] without every Risk", (d) => { delete d.rigor.by_risk.critical; }, {}, /\[rigor\.by_risk\] must have exactly \[trivial, low, medium, high, critical\]; missing: critical/],
  ["a [rigor.by_risk] value off rigor_order", (d) => { d.rigor.by_risk.low = "severe"; }, {}, /\[rigor\.by_risk\]\.low must name a level on rigor_order/],
  ["a [rigor.by_risk] level without its table", (d) => { delete d.rigor.cursory; d.rigor.by_risk.trivial = "cursory"; }, {},
    /\[rigor\.by_risk\]\.trivial names "cursory", which has no \[rigor\.cursory\] table/],
  ["an orchestration rigor that names no level", null, { orchestrationRigor: "heavy" }, /rigor level "heavy" is not in rigor_order/],
  ["an empty orchestration rigor", null, { orchestrationRigor: "" }, /orchestration rigor selection must be a non-empty name/],
  ["a start Risk off the scale", null, { startRisk: { value: "severe" } }, /the Risk at the orchestration's start must be one of \[trivial, low, medium, high, critical, none\]/],
  ["a start Risk with an unknown key", null, { startRisk: { value: "low", by: "x" } }, /startRisk has unknown key\(s\) by/],
  ["a start Risk trust that is not a boolean", null, { startRisk: { value: "low", trusted: "yes" } }, /must be a boolean/],
  ["a confirmed decrease off the scale", null, { riskDecreaseConfirmed: "lower" }, /the confirmed Risk decrease must be one of/],
  ["an accepted Risk off the scale", null, { startRisk: { value: "low" }, riskAccepted: "none" }, /the accepted Risk must be one of \[trivial, low, medium, high, critical\]/],
  ["an accepted Risk without a start Risk", null, { riskAccepted: "high" }, /the accepted Risk needs the Risk at the orchestration's start/],
  ["v3 rigor inputs against a v2 policy", "v2", { orchestrationRigor: "deep", startRisk: { value: "low" }, riskDecreaseConfirmed: "low" },
    /--orchestration-rigor, --risk-at-start, --risk-decrease-confirmed select schema v3 orchestration settings/],
  ["an explicitly empty rigor", null, { rigor: "" }, /rigor selection must be a non-empty name, got ""/],
  ["an explicitly empty strategy", null, { strategy: "" }, /strategy selection must be a non-empty name, got ""/],
  ["a lane count past the safe integers", null, { lanes: 2 ** 53 }, /operator\.lanes must be "auto" or an integer >= 1/],
  ["an in-flight count past the safe integers", null, { maxInFlight: 2 ** 53 + 2 }, /operator\.max_in_flight must be an integer >= 1/],
];
for (const [name, edit, opts, pattern] of refused) {
  const doc = edit === "v2" ? copy(v2) : copy(v3, edit ?? undefined);
  assert.throws(() => resolvePolicy(doc, { ...V3, ...opts }), pattern, name);
  console.log(`  ✓ refused: ${name}`);
}

// Both schemas use one promotion projection. An untrusted branch cannot widen it.
{
  const notice = { actor_id: 42, surface: "review", body: "通知\n[Demo] *paused*" };
  const finder = { id: "codex-cloud", completion: { kind: "review", actor_id: 42 }, gates: false };
  const activity = { notices: [notice] };
  const policy = (base, stage, table, entry = finder) => copy(base, d => {
    d.stage[stage] = { ...d.stage[stage], expected_activity: table, finder: [entry] };
  });
  const projected = p => p.stages?.integration?.expected_activity;
  const workflow = ".github/workflows/ready.yml";
  const v2Table = policy(v2, "integration", activity);
  const v3Table = policy(v3, "lane_pr", { workflows: [workflow] });
  for (const [base, stage] of [[v2, "integration"], [v3, "lane_pr"]]) {
    assert.equal(projected(resolvePolicy(base, V3)), undefined);
    assert.deepEqual(projected(resolvePolicy(policy(base, stage, activity), V3)), { ...activity, workflows: [] });
    const authored = (a, f) => resolvePolicy(policy(base, stage, a, f), V3);
    for (const gates of [true, undefined]) assert.throws(() => authored(activity, { ...finder, gates }), /finder that gates/);
    assert.throws(() => authored({}, finder), /requires notices or workflows/);
    assert.throws(() => authored({ notices: [notice, { body: notice.body, ...notice }] }), /duplicate entries/);
    assert.throws(() => authored({ notices: Array(17).fill(notice) }), /at most 16/);
    assert.throws(() => authored({ workflows: [workflow, workflow] }), /duplicate entries/);
    assert.throws(() => authored({ workflows: [".github/workflows/sub/file.yml"] }), /must match/);
    assert.throws(() => authored({ notices: [{ ...notice, actor_id: 2 ** 53 }] }), /positive safe integer/);
    assert.throws(() => authored({ notices: [{ ...notice, surface: "inline" }] }), /review or comment/);
    for (const body of ["\u2800", "a\r", "ab\u202e", "😀".repeat(2049)]) {
      assert.throws(() => authored({ notices: [{ ...notice, body }] }), /visible text/);
    }
    authored({ notices: [{ ...notice, body: "😀".repeat(2048) }] });
  }
  for (const stage of ["integration", "batch_pr", "review"]) {
    assert.throws(() => resolvePolicy(policy(v3, stage, activity), V3), /expected_activity belongs under/);
  }
  const governed = (branch, base) => resolvePolicy(branch, { ...V3, mergeBaseDoc: base });
  assert.deepEqual(projected(governed(v2Table, v3Table)), { notices: [], workflows: [workflow] });
  assert.deepEqual(projected(governed(v3Table, v2Table)), { ...activity, workflows: [] });
  assert.equal(projected(governed(v3Table, v2)), undefined);
  assert.equal(projected(resolvePolicy(v3Table, { ...V3, mergeBasePolicyAbsent: true })), undefined);
  assert.throws(() => requireStageResolution(resolvePolicy(v3Table, V3)), /stage cannot operate/);
  // An override can introduce a conflict by changing either gates or the actor.
  const override = (doc, fields) => resolvePolicy(doc, {
    runId: "run-1", finderOverrides: { run_id: "run-1", instruction: "update reviewer", finders: [{ id: finder.id, ...fields }] },
  });
  assert.throws(() => override(v2Table, { gates: true }), /finder that gates/);
  const other = { ...finder, gates: true, completion: { kind: "review", actor_id: 43 } };
  const distinct = policy(v2, "integration", activity, other);
  assert.throws(() => override(distinct, { completion: finder.completion }), /finder that gates/);
  const retained = JSON.parse(JSON.stringify(override(distinct, { gates: false })));
  validateResolvedPolicy(retained);
  retained.finder_repository[0].completion.actor_id = notice.actor_id;
  retained.stages.integration.finder[0].completion.actor_id = notice.actor_id;
  assert.throws(() => validateResolvedPolicy(retained), /finder that gates/);
  console.log("  ✓ expected activity refuses conflicting finder overrides and replays a valid override");
}

// The merge-base rule holds for v3 unchanged: the branch is validated under
// its own shape and the merge base governs, whichever shape each is.
const poisoned = copy(v3, (d) => { d.orchestration.max_in_flight = 999; });
const mbV2 = resolvePolicy(poisoned, { ...V3, mergeBaseDoc: copy(v2) });
assert.equal(mbV2.source, "merge-base");
assert.equal(mbV2.policy_schema_version, undefined, "a v2 merge base governs with its v2 resolution");
console.log("  ✓ a v3 branch over a v2 merge base is governed by the merge base");
assert.throws(() => resolvePolicy(copy(v3, (d) => { d.run = {}; }), { ...V3, mergeBaseDoc: copy(v2) }), /\[profile\.\*\]/);
console.log("  ✓ a malformed v3 branch is refused even when a merge base governs");
const mbV3 = resolvePolicy(copy(v2), { ...V3, mergeBaseDoc: copy(v3) });
assert.deepEqual([mbV3.policy_schema_version, mbV3.source], [3, "merge-base"]);
console.log("  ✓ a v3 merge base governs a branch");
const v3OverV3 = resolvePolicy(poisoned, { ...V3, mergeBaseDoc: copy(v3) });
assert.equal(v3OverV3.orchestration.max_in_flight.value, 15, "the branch's own value never governs");
console.log("  ✓ a v3 branch edit does not govern its own resolution");
const deleted = resolvePolicy(null, { ...V3, mergeBaseDoc: copy(v3) });
assert.deepEqual([deleted.policy_schema_version, deleted.source], [3, "merge-base"]);
console.log("  ✓ a branch that deletes a v3 policy is governed by the merge base");
const absent = resolvePolicy(copy(v3), { ...V3, mergeBasePolicyAbsent: true });
assert.equal(absent.policy_schema_version, undefined, "an absent merge base governs with the built-in fallback");
assert.throws(() => resolvePolicy(copy(v3, (d) => { delete d.orchestration; }), { ...V3, mergeBasePolicyAbsent: true }), /\[orchestration\]/);
assert.equal(resolvePolicy(copy(v3), { ...V3, mergeBasePolicyAbsent: true, lanes: 4 }).breadth.max_parallel_agents, 4);
console.log("  ✓ an added v3 policy is validated and governed by the built-in fallback");
// A candidate of the other shape is validated with no operator selections;
// the governing base receives them all.
const v2WithRun = copy(v2, (d) => { d.run = { "standardize-repo": { rigor: "standard", breadth: "standard", strategy: "plan" } }; });
const runOverV3Candidate = resolvePolicy(copy(v3), { ...V3, mergeBaseDoc: v2WithRun, run: "standardize-repo" });
assert.deepEqual([runOverV3Candidate.source, runOverV3Candidate.run?.name], ["merge-base", "standardize-repo"]);
console.log("  ✓ --run reaches a v2 base while the v3 candidate is validated without it");
const v2WithFleetBreadth = copy(v2, (d) => { d.breadth.fleet = structuredClone(d.breadth.standard); });
const breadthOverV3Candidate = resolvePolicy(copy(v3), { ...V3, mergeBaseDoc: v2WithFleetBreadth, breadth: "fleet" });
assert.deepEqual([breadthOverV3Candidate.source, breadthOverV3Candidate.breadth.policy], ["merge-base", "fleet"]);
console.log("  ✓ --breadth naming a table only the v2 base has resolves from the base, not the v3 candidate");
const profileOverV2Candidate = resolvePolicy(copy(v2), { ...V3, mergeBaseDoc: copy(v3), profile: "fleet", lanes: 4 });
assert.deepEqual([profileOverV2Candidate.source, profileOverV2Candidate.orchestration.profile.value, profileOverV2Candidate.orchestration.lanes.value],
  ["merge-base", "fleet", 4]);
console.log("  ✓ --profile and --lanes reach a v3 base while the v2 candidate is validated without them");
assert.throws(() => resolvePolicy(copy(v3), { ...V3, mergeBaseDoc: copy(v2), profile: "fleet" }), /--profile select schema v3/);
const v2WithFleet = copy(v2, (d) => { d.run = { fleet: { rigor: "standard", breadth: "standard", strategy: "plan" } }; });
assert.throws(() => resolvePolicy(v2WithFleet, { ...V3, mergeBaseDoc: copy(v3), run: "fleet" }), /\[profile\.\*\]/);
console.log("  ✓ an option the governing base's shape does not take is still refused");
// Without the opt-in, a library caller gets the v2 reader's refusal unchanged.
assert.throws(() => resolvePolicy(copy(v3)), /is not schema_version 2 .* cannot operate a newer policy/);
assert.throws(() => resolvePolicy(copy(v2), { mergeBaseDoc: copy(v3) }), /cannot be decoded: the merge-base \.devflow\.toml is not schema_version 2/);
console.log("  ✓ a library caller that has not opted in keeps the v2 refusal of a v3 file");
JS
then
    cat "$scratch/v3-library.log"
else
    err "schema v3 library cases failed:"
    sed 's/^/    /' "$scratch/v3-library.log" >&2
fi

# v3_cli NAME WANT_STATUS PATTERN STREAM ARGS... — one resolve against the v3
# base; PATTERN must appear in STREAM (out or err).
v3_cli() {
    local name="$1" want="$2" pattern="$3" stream="$4" status
    shift 4
    set +e
    node "$support/devflow-policy.mjs" resolve "$@" >"$scratch/v3-cli.out" 2>"$scratch/v3-cli.err"
    status=$?
    set -e
    if [ "$status" -eq "$want" ] && grep -Fq -- "$pattern" "$scratch/v3-cli.$stream"; then
        echo "  ✓ $name (exit $status)"
    else
        err "$name (exit $status, want $want with '$pattern' on std$stream): $(head -3 "$scratch/v3-cli.err")"
    fi
}
v3_cli "resolve on a v3 file reports both scopes and exits 3" 3 '"orchestration": {' out --policy "$v3_base" --json
v3_cli "the JSON output carries the run scope" 3 '"fix_pushes": {' out --policy "$v3_base" --json
v3_cli "the text report names an operator override" 3 'lanes=8 (operator; overrides "auto" from default)' out \
    --policy "$v3_base" --lanes 8 --max-in-flight 20
v3_cli "--profile selects a profile" 3 'tier="frontier" (profile)' out --policy "$v3_base" --profile fleet
v3_cli "v2 numeric limits" 0 'max_agent_runs=9 max_parallel_agents=2 max_in_flight=6' out \
    --policy "$fixtures/policy.toml" --registry "$fixtures/agent-registry.json" --task-targets "$fixtures/task-targets.json" --breadth standard --lanes 2 --max-in-flight=6 --max-agent-runs 9
v3_cli "v3 run override" 3 'max_agent_runs=9 (operator' out --policy "$v3_base" --profile fleet --max-agent-runs=9
v3_cli "reject a repeated limit" 2 'only once' err --policy "$v3_base" --max-agent-runs 1 --max-agent-runs=2
v3_cli "missing count" 2 'requires a value' err --policy "$v3_base" --max-agent-runs
v3_cli "fractional count" 2 'integer >= 1' err --policy "$v3_base" --max-agent-runs 2.5
v3_cli "old closure cannot drop runs" 1 'predates --max-agent-runs' err --closure "$scratch/anyclosure" --policy "$v3_base" --max-agent-runs=7
v3_cli "--run against a v3 file names [profile.*]" 1 '[profile.*]' err --policy "$v3_base" --run fleet
v3_cli "--profile against a v2 file is refused" 1 'select schema v3 orchestration settings' err \
    --policy "$fixtures/policy.toml" --registry "$fixtures/agent-registry.json" --profile fleet
v3_cli "--lanes must be auto or a count" 2 '--lanes must be "auto" or an integer >= 1' err --policy "$v3_base" --lanes many
v3_cli "--max-in-flight must be a count" 2 '--max-in-flight must be an integer >= 1' err --policy "$v3_base" --max-in-flight 0
v3_cli "--lanes past the safe integers is a usage error" 2 '--lanes must be "auto" or an integer >= 1' err \
    --policy "$v3_base" --lanes 9007199254740993
v3_cli "an explicitly empty --rigor is refused" 1 'rigor selection must be a non-empty name' err --policy "$v3_base" --rigor ""
v3_cli "a supplied --registry that cannot be read exits 2" 2 'could not read/parse --registry' err \
    --policy "$v3_base" --registry "$scratch/no-such-registry.json"
v3_cli "a supplied --merge-base-registry that cannot be read exits 2" 2 'could not read/parse --registry' err \
    --policy "$v3_base" --merge-base-policy "$v3_base" --merge-base-registry "$scratch/no-such-registry.json"
v3_cli "per-run finder selection is refused for v3" 2 'not supported for a schema v3 policy yet' err \
    --policy "$v3_base" --add-finder review:codex-verification
evidence="$scratch/finder-evidence.json"
printf '%s\n' '{"implementer_family":"gpt","available":{"codex-adversarial":"gpt","gemini-challenger":"gemini","codex-verification":"gpt"}}' >"$evidence"
v3_cli "family preference in the text report" 3 'challenge_selected=["gemini-challenger"]' out \
    --policy "$v3_base" --finder-evidence "$evidence"
v3_cli "a shortfall reaches the JSON exceptions report" 3 '"code": "finder-shortfall"' out \
    --policy "$v3_base" --breadth deep --finder-evidence="$evidence" --json
v3_cli "v2 refuses v3 finder evidence" 1 '--finder-evidence select schema v3' err \
    --policy "$fixtures/policy.toml" --finder-evidence "$evidence"
v3_cli "an old closure cannot ignore finder evidence" 1 'predates --finder-evidence' err \
    --closure "$scratch/anyclosure" --policy "$v3_base" --finder-evidence="$evidence"
v3_cli "unreadable finder evidence is a usage error" 2 'could not read/parse --finder-evidence' err \
    --policy "$v3_base" --finder-evidence "$scratch/missing-evidence"
sed -e 's/^on_shortfall = "disclose"/on_shortfall = "refuse"/' -e 's/^review_finders  *= 3$/review_finders = 4/' \
    "$v3_base" >"$scratch/refuse-short.toml"
v3_cli "a configured shortfall under refuse fails even without finder evidence" 1 '[stage.review] finder shortfall: 3 configured of 4 requested' err \
    --policy "$scratch/refuse-short.toml" --breadth forensic
# harmon-devkit#2262: the rigor inputs on the CLI.
v3_cli "the text report lists an ignored Risk decrease" 3 'exception: [risk-decrease-ignored] Risk was critical when the orchestration started (set by octocat)' out \
    --policy "$v3_base" --risk low --risk-at-start critical --risk-at-start-actor octocat --risk-at-start-trusted
v3_cli "the text report names the effective Risk and its start" 3 'risk: effective="critical" (start) current="low" start="critical" by octocat (trusted)' out \
    --policy "$v3_base" --risk low --risk-at-start critical --risk-at-start-actor octocat --risk-at-start-trusted
v3_cli "the text report names a run below default_rigor" 3 'exception: [rigor-below-default] rigor light (derived) is below default_rigor standard' out \
    --policy "$v3_base" --risk trivial --risk-at-start trivial
v3_cli "an orchestration rigor is reported with its scope" 3 'rigor="deep" (operator for the orchestration; overrides "forensic" from derived)' out \
    --policy "$v3_base" --risk critical --risk-at-start=critical --orchestration-rigor=deep
v3_cli "a missing start value is reported" 3 'exception: [risk-start-missing]' out --policy "$v3_base" --risk high
v3_cli "the JSON output carries the effective Risk" 3 '"source": "confirmed"' out \
    --policy "$v3_base" --risk low --risk-at-start critical --risk-decrease-confirmed low --json
v3_cli "--risk-at-start must be a Risk or none" 2 '--risk-at-start must be one of [trivial, low, medium, high, critical, none]' err \
    --policy "$v3_base" --risk-at-start severe
v3_cli "--risk-decrease-confirmed must be a Risk or none" 2 '--risk-decrease-confirmed must be one of' err \
    --policy "$v3_base" --risk-decrease-confirmed lower
v3_cli "--risk-at-start-actor requires --risk-at-start" 2 'require --risk-at-start' err --policy "$v3_base" --risk-at-start-actor octocat
v3_cli "--risk-accepted requires --risk-at-start" 2 'require --risk-at-start' err --policy "$v3_base" --risk-accepted high
v3_cli "--risk-accepted must be a Risk" 2 '--risk-accepted must be one of [trivial, low, medium, high, critical]' err \
    --policy "$v3_base" --risk-at-start low --risk-accepted none
v3_cli "the text report names the accepted Risk" 3 'risk: effective="critical" (accepted) current="high" start="low" accepted="critical"' out \
    --policy "$v3_base" --risk high --risk-at-start low --risk-accepted critical
v3_cli "--risk-at-start-trusted takes no value" 2 'boolean option --risk-at-start-trusted does not take a value' err \
    --policy "$v3_base" --risk-at-start low --risk-at-start-trusted yes
v3_cli "--risk-at-start is once-only" 2 'option --risk-at-start may be supplied only once' err \
    --policy "$v3_base" --risk-at-start low --risk-at-start high
v3_cli "--orchestration-rigor against a v2 file is refused" 1 '--orchestration-rigor select schema v3 orchestration settings' err \
    --policy "$fixtures/policy.toml" --registry "$fixtures/agent-registry.json" --orchestration-rigor deep
v3_cli "a v3 merge base governs" 3 '"source": "merge-base"' out \
    --policy "$fixtures/policy.toml" --merge-base-policy "$v3_base" --json
v3_cli "a v3 branch over a v2 merge base resolves the merge base's v2 values" 0 '"source": "merge-base"' out \
    --policy "$v3_base" --merge-base-policy "$fixtures/policy.toml" --merge-base-registry "$fixtures/agent-registry.json" \
    --registry "$fixtures/agent-registry.json" --task-targets "$fixtures/task-targets.json" --json
v3_cli "the v3 branch is reported advisory-indeterminate" 0 'the branch policy is schema v3' out \
    --policy "$v3_base" --merge-base-policy "$fixtures/policy.toml" --merge-base-registry "$fixtures/agent-registry.json" \
    --registry "$fixtures/agent-registry.json" --task-targets "$fixtures/task-targets.json" --json
# --closure hands a v3 resolution to the trusted reader before any of this
# file's v3 code runs (the stub from the closure checks above). The v3 options
# cross only into a reader carrying their capability marker.
v3_cli "--closure delegates a v3 resolution to the trusted reader" 0 'STUB-CLOSURE-RAN' out \
    --closure "$scratch/anyclosure" --policy "$v3_base" --json
v3_cli "--closure refuses --profile for a reader that predates it" 1 'predates --profile/--lanes/--max-in-flight' err \
    --closure "$scratch/anyclosure" --policy "$v3_base" --profile fleet --json
v3_cli "--closure refuses --max-in-flight= for a reader that predates it" 1 'predates --profile/--lanes/--max-in-flight' err \
    --closure "$scratch/anyclosure" --policy "$v3_base" --max-in-flight=9 --json
mkdir -p "$scratch/v3closure"
printf '%s\n' '// devflow-schema-v3-scopes-v1' 'process.stdout.write(`V3-CLOSURE-RAN ${process.argv.slice(2).join(" ")}\n`);' \
    >"$scratch/v3closure/devflow-policy.mjs"
v3_cli "--closure passes the v3 options to a capable reader" 0 '--profile fleet --lanes 4' out \
    --closure "$scratch/v3closure" --policy "$v3_base" --profile fleet --lanes 4 --json
# The rigor inputs cross only into a reader carrying their own marker: one
# that predates them would resolve a lowered Risk as the governing one.
v3_cli "--closure refuses --risk-at-start for a reader that predates it" 1 'predates --orchestration-rigor/--risk-at-start/--risk-decrease-confirmed' err \
    --closure "$scratch/v3closure" --policy "$v3_base" --risk-at-start=critical --json
v3_cli "--closure refuses --orchestration-rigor for a reader that predates it" 1 'predates --orchestration-rigor/--risk-at-start/--risk-decrease-confirmed' err \
    --closure "$scratch/v3closure" --policy "$v3_base" --orchestration-rigor deep --json
mkdir -p "$scratch/riskclosure"
printf '%s\n' '// devflow-rigor-by-risk-v1' 'process.stdout.write(`RISK-CLOSURE-RAN ${process.argv.slice(2).join(" ")}\n`);' \
    >"$scratch/riskclosure/devflow-policy.mjs"
v3_cli "--closure passes the rigor inputs to a capable reader" 0 '--risk-at-start=critical --risk-decrease-confirmed low' out \
    --closure "$scratch/riskclosure" --policy "$v3_base" --risk-at-start=critical --risk-decrease-confirmed low --json
# harmon-devkit#2268: a stage entry point accepts a v3 policy and stops it as
# indeterminate (dev-flow-exit exit 2), refuses a mixed file with the reader's
# message (exit 1), and still resolves v2; never a TypeError.
v3_moved="$scratch/v3-moved.toml"
sed 's/^fix_pushes     = 4$/remediation    = 4/' "$v3_base" >"$v3_moved"
v3_mixed="$scratch/v3-mixed.toml"
{
    printf 'default_method = "plan"\n'
    cat "$v3_base"
} >"$v3_mixed"
for row in "v3|$v3_base|2|schema v3 policy accepted" \
    "v3 moved key|$v3_moved|1|remediation is renamed fix_pushes" \
    "v2 mixed|$repo_root/ai/schemas/fixtures/exit/shape-refusal-mixed/policy.toml|1|detected shape: mixed"; do
    label="${row%%|*}"
    rest="${row#*|}"
    file="${rest%%|*}"
    rest="${rest#*|}"
    want="${rest%%|*}"
    needle="${rest#*|}"
    set +e
    node "$support/dev-flow-exit.mjs" --run "$scratch" --stage review --policy "$file" --json \
        >"$scratch/v3-exit.out" 2>"$scratch/v3-exit.err"
    v3_exit_status=$?
    set -e
    if [ "$v3_exit_status" -eq "$want" ] && grep -Fq "$needle" "$scratch/v3-exit.err" &&
        ! grep -Eq 'TypeError|at .*\.mjs:' "$scratch/v3-exit.err"; then
        echo "  ✓ dev-flow-exit.mjs on a $label policy: exit $want with the reader's message"
    else
        err "dev-flow-exit.mjs on a $label policy (exit $v3_exit_status, want $want with '$needle'): $(head -3 "$scratch/v3-exit.err")"
    fi
done
set +e
node "$support/dev-flow-exit.mjs" --run "$scratch" --stage review --policy "$v3_base" --json \
    >"$scratch/v3-exit-json.out" 2>/dev/null
set -e
if grep -Fq '"code": "policy-v3-indeterminate"' "$scratch/v3-exit-json.out"; then
    echo "  ✓ the v3 indeterminate outcome carries its code under --json"
else
    err "dev-flow-exit.mjs --json on a v3 policy did not report code policy-v3-indeterminate"
fi
set +e
node "$support/devflow-policy.mjs" detect --policy "$v3_base" --json >"$scratch/v3-detect.out" 2>/dev/null
v3_detect_status=$?
node "$support/devflow-policy.mjs" detect --policy "$v3_mixed" --json >"$scratch/v3-mixed-detect.out" 2>/dev/null
v3_mixed_detect_status=$?
set -e
if [ "$v3_detect_status" -eq 0 ] && grep -Fq '"policy_schema_version":3' "$scratch/v3-detect.out" &&
    grep -Fq '"shape":"v3"' "$scratch/v3-detect.out" && grep -Fq '"migration":null' "$scratch/v3-detect.out"; then
    echo "  ✓ detect accepts a v3 file (exit 0, shape v3, version 3)"
else
    err "detect on a v3 file (exit $v3_detect_status): $(cat "$scratch/v3-detect.out")"
fi
if [ "$v3_mixed_detect_status" -eq 1 ] && grep -Fq '"shape":"mixed"' "$scratch/v3-mixed-detect.out"; then
    echo "  ✓ detect refuses a v3 file with an older-shape marker as mixed (exit 1)"
else
    err "detect on a mixed v3 file (exit $v3_mixed_detect_status): $(cat "$scratch/v3-mixed-detect.out")"
fi

# harmon-devkit#2265: the reader resolves the schema v3 gate tables. It emits
# the gate for each of the four moments as a code list and a docs list (it
# sees no diff), the secret scan as owed on every push, one cost class per
# gate and the reuse list, and it checks every named target against the
# Taskfile list. Every cadence table is validated, not only the selected one.
echo "==> schema v3 resolves the gate cadence, cost and reuse tables (harmon-devkit#2265)"
mkdir -p "$scratch/v3-gates"
if node --input-type=module - "$support/devflow-policy.mjs" "$v3_base" "$fixtures/policy.toml" "$fixtures/task-targets.json" \
    "$scratch/v3-gates" "$fixtures/agent-registry.json" >"$scratch/v3-gates.log" 2>&1 <<'JS'
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import path from "node:path";
const [readerPath, v3Path, v2Path, targetsPath, scratch, registryPath] = process.argv.slice(2);
const { readBranchPolicy, resolvePolicy, V3_SOURCES } = await import(pathToFileURL(readerPath));
const v3 = readBranchPolicy(v3Path);
const targets = new Set(JSON.parse(readFileSync(targetsPath, "utf8")));
const doc = (edit = () => {}) => { const d = structuredClone(v3); edit(d); return d; };
const resolve = (edit, opts = {}) => resolvePolicy(doc(edit), { acceptSchemaV3: true, taskTargets: targets, ...opts });
// A second cadence. No level selects it unless a case points one at it.
const strict = {
  after_implement: "verify", after_fix: "verify", targeted_tests: true, fix_proof: "fail-then-pass",
  before_pr: ["verify", "security"], after_pr: "verify", every_push: "security:secrets", docs_only: "review:codex",
  docs_only_paths: ["docs/**"],
};
const withStrict = (edit = () => {}) => (d) => { d.gates.strict = structuredClone(strict); edit(d); };
const selectStrict = withStrict((d) => { d.rigor.standard.gates = "strict"; });

// Criterion 1: the four moments from the level's table, each a code list.
const base = resolve();
const gates = base.run.gates;
for (const [key, entry] of Object.entries(gates)) {
  assert.ok(Object.hasOwn(entry, "value") && V3_SOURCES.includes(entry.source), `run.gates.${key} is a { value, source } pair`);
}
assert.deepEqual(gates.moments, { source: "derived", value: {
  after_implement: { code: ["verify"], docs: ["check"] }, after_fix: { code: ["check"], docs: ["check"] },
  before_pr: { code: ["verify", "security"], docs: ["check"] }, after_pr: { code: ["check"], docs: ["check"] },
} });
assert.deepEqual(base.cross_validation.errors, []);
assert.equal(base.indeterminate.some((e) => e.includes("Taskfile")), false, "a supplied list leaves no Taskfile entry");
const strictRun = resolve(selectStrict).run.gates;
assert.deepEqual(strictRun.moments.value.after_fix, { code: ["verify"], docs: ["review:codex"] });
assert.deepEqual(strictRun.table, { value: "strict", source: "derived" });
const profiled = resolve(withStrict((d) => { d.profile.fleet.gates = "strict"; }), { profile: "fleet" }).run.gates;
assert.deepEqual([profiled.table.source, profiled.moments.source, profiled.full_gate.source], ["profile", "profile", "profile"]);
console.log("  ✓ the four moments resolve from the selected cadence, by level and by profile");

// Criterion 2: a docs-only diff owes the docs gate at every moment, in every table.
for (const [label, run, docsGate] of [["default", gates, "check"], ["strict", strictRun, "review:codex"]]) {
  assert.deepEqual(Object.keys(run.moments.value), ["after_implement", "after_fix", "before_pr", "after_pr"], label);
  for (const [moment, lists] of Object.entries(run.moments.value)) {
    assert.deepEqual(lists.docs, [docsGate], `${label}: ${moment} owes the docs gate alone for a docs-only diff`);
  }
}
assert.deepEqual(gates.docs_only_paths, { value: [], source: "default" }, "without docs_only_paths no diff is docs-only");
assert.deepEqual(strictRun.docs_only_paths, { value: ["docs/**"], source: "derived" });
console.log("  ✓ the docs list is the docs gate at all four moments under every table");

// Criterion 3: one cost class per gate; an unlisted gate is heavy, with one warning.
assert.deepEqual(gates.cost, { source: "default", value: { "security:secrets": "heavy", check: "light", verify: "heavy", security: "medium" } });
assert.deepEqual(base.warnings.filter((w) => w.code === "gate-cost-default").map((w) => w.gates), [["security:secrets"]]);
const twoUnlisted = resolve((d) => { delete d.gates.cost.check; });
assert.deepEqual(twoUnlisted.warnings.filter((w) => w.code === "gate-cost-default").map((w) => w.gates), [["check", "security:secrets"]],
  "one warning names every unlisted gate");
assert.equal(twoUnlisted.run.gates.cost.value.check, "heavy");
assert.equal(resolve((d) => { d.gates.cost["security:secrets"] = "light"; }).warnings.some((w) => w.code === "gate-cost-default"), false);
assert.throws(() => resolve((d) => { d.gates.cost.verify = "huge"; }), /\[gates\.cost\]\.verify = "huge" is not a cost class \(light, medium, heavy\)/);
assert.throws(() => resolve((d) => { d.gates.cost["a b"] = "light"; }), /\[gates\.cost\] key = "a b" is not a bare Taskfile target slug/);
assert.throws(() => resolve((d) => { delete d.gates.cost; }), /schema v3 policy has no \[gates\.cost\] table/);
// The full gate is the after_implement target, whatever the cost classes say.
const recosted = resolve((d) => { d.gates.cost.verify = "light"; d.gates.cost.security = "heavy"; }).run.gates;
assert.deepEqual([gates.full_gate, recosted.full_gate], [{ value: "verify", source: "derived" }, { value: "verify", source: "derived" }]);
console.log("  ✓ cost classes resolve per gate, an unlisted gate is heavy with one warning, and an unknown class is refused");

// Criterion 4: reuse is empty by default; the secret scan and security can never be listed.
assert.deepEqual(gates.reuse, { value: [], source: "default" });
assert.deepEqual(resolve((d) => { delete d.gates.reuse; }).run.gates.reuse, { value: [], source: "default" });
assert.deepEqual(resolve((d) => { d.gates.reuse = { verify: true, check: false }; }).run.gates.reuse.value, ["verify"]);
for (const [name, edit, pattern] of [
  ["the secret scan", (d) => { d.gates.reuse["security:secrets"] = true; }, /lists "security:secrets", the secret scan \[gates\.default\]\.every_push names/],
  ["the secret scan set false", (d) => { d.gates.reuse["security:secrets"] = false; }, /the secret scan \[gates\.default\]\.every_push names/],
  ["a secret scan under another name", (d) => { d.gates.default.every_push = "check"; d.gates.reuse.check = true; }, /lists "check", the secret scan \[gates\.default\]\.every_push names/],
  ["the secret scan of an unselected cadence", withStrict((d) => { d.gates.strict.every_push = "challenge:codex"; d.gates.reuse["challenge:codex"] = true; }),
    /lists "challenge:codex", the secret scan \[gates\.strict\]\.every_push names/],
  ["security", (d) => { d.gates.reuse.security = true; }, /lists "security": security and every security: target are never reused/],
  ["a security: target", (d) => { d.gates.reuse["security:sast"] = false; }, /lists "security:sast": security and every security: target are never reused/],
  ["a value that is not a boolean", (d) => { d.gates.reuse.verify = "yes"; }, /\[gates\.reuse\]\.verify must be a boolean/],
  ["a reuse entry that is not a table", (d) => { d.gates.reuse = true; }, /\[gates\.reuse\] must be a table/],
]) {
  assert.throws(() => resolve(edit), pattern, `reuse refuses ${name}`);
}
console.log("  ✓ reuse is empty by default and refuses the secret scan and security, naming the rule");

// Criterion 5: the secret scan is owed on every push under every table.
assert.deepEqual(gates.owed_every_push, { value: ["security:secrets"], source: "derived" });
assert.deepEqual(resolve(withStrict((d) => { d.gates.strict.every_push = "challenge:codex"; d.rigor.standard.gates = "strict"; })).run.gates.owed_every_push.value, ["challenge:codex"]);
assert.throws(() => resolve(withStrict((d) => { delete d.gates.strict.every_push; })), /\[gates\.strict\] is missing "every_push"/);
console.log("  ✓ the secret scan is owed under every table, and a table without one is refused unselected");

// Every key of a cadence table, with its refusal. Each is refused in a table
// no level selects too: structure is checked in every table.
const refusals = [
  ...["after_implement", "after_fix", "after_pr", "every_push", "docs_only", "before_pr", "targeted_tests", "fix_proof"]
    .map((key) => [`a missing ${key}`, (t) => { delete t[key]; }, `is missing "${key}"`]),
  ...["after_implement", "after_fix", "after_pr", "every_push", "docs_only"].flatMap((key) => [
    [`${key} with arguments`, (t) => { t[key] = "verify --fast"; }, `.${key} = "verify --fast" is not a bare Taskfile target slug`],
    [`${key} that is not a string`, (t) => { t[key] = 7; }, `.${key} = 7 is not a bare Taskfile target slug`],
  ]),
  ["an empty before_pr", (t) => { t.before_pr = []; }, ".before_pr must be a non-empty array of distinct Taskfile targets"],
  ["a before_pr that is not a list", (t) => { t.before_pr = "verify"; }, ".before_pr must be a non-empty array of distinct Taskfile targets"],
  ["a repeated before_pr entry", (t) => { t.before_pr = ["verify", "verify"]; }, ".before_pr must be a non-empty array of distinct Taskfile targets"],
  ["a before_pr entry with a path", (t) => { t.before_pr = ["verify", "scripts/x.sh"]; }, '.before_pr[1] = "scripts/x.sh" is not a bare Taskfile target slug'],
  ["targeted_tests that is not a boolean", (t) => { t.targeted_tests = "yes"; }, ".targeted_tests must be a boolean"],
  ["an unknown fix_proof", (t) => { t.fix_proof = "fail-then-pas"; }, '.fix_proof must be "fail-then-pass", got "fail-then-pas"'],
  // docs_only_paths may be absent; a present list is held to the schema.
  ...[["that is not a list", "docs/**"], ["with an empty entry", [""]], ["that is empty", []], ["with a repeated entry", ["docs/**", "docs/**"]]]
    .map(([what, value]) => [`docs_only_paths ${what}`, (t) => { t.docs_only_paths = value; },
      ".docs_only_paths must be a non-empty array of distinct non-empty strings when present"]),
  ["an unknown key", (t) => { t.round_code = "verify"; }, ' has unknown key "round_code"'],
];
for (const [name, edit, needle] of refusals) {
  for (const table of ["default", "strict"]) {
    assert.throws(() => resolve(withStrict((d) => { edit(d.gates[table]); })),
      (e) => e.message.includes(`[gates.${table}]`) && e.message.includes(needle), `[gates.${table}] refuses ${name}`);
  }
}
assert.throws(() => resolve((d) => { d.gates.round_code = "verify"; }), /\[gates\]\.round_code is not a schema v3 gate table/);
// #2502's scalar sits beside the tables and is never read as a cadence.
const scalar = resolve((d) => { d.gates.max_concurrent_full_gates = 2; });
assert.deepEqual(scalar.orchestration.max_concurrent_full_gates, { value: 2, source: "default" });
assert.deepEqual(scalar.run.gates, gates);
assert.throws(() => resolve((d) => { d.gates.max_concurrent_full_gates = 2; d.rigor.standard.gates = "max_concurrent_full_gates"; }), /\[gates\.max_concurrent_full_gates\] is missing/);
console.log(`  ✓ ${refusals.length} cadence refusals hold in the selected and in an unselected table`);

// A cadence table's name is free, as the schema leaves it, and every name
// goes through the same checks. The one name that would escape them as a key
// of a plain object, __proto__, is refused as a table and as a pointer.
const named = (name, edit = () => {}) => (d) => {
  const table = structuredClone(strict);
  edit(table);
  Object.defineProperty(d.gates, name, { value: table, enumerable: true, writable: true, configurable: true });
};
for (const name of ["my_cadence", "Strict", "constructor", "two-words"]) {
  assert.deepEqual(resolve((d) => { named(name)(d); d.rigor.standard.gates = name; }).run.gates.table.value, name, `a cadence named ${name} is selected`);
  assert.throws(() => resolve(named(name, (t) => { delete t.every_push; })), (e) => e.message === `[gates.${name}] is missing "every_push"`,
    `[gates.${name}] is checked while no level selects it`);
  assert.throws(() => resolve((d) => { named(name, (t) => { t.every_push = "challenge:codex"; })(d); d.gates.reuse["challenge:codex"] = true; }),
    (e) => e.message.includes(`the secret scan [gates.${name}].every_push names`), `the secret scan of [gates.${name}] is never reused`);
}
assert.throws(() => resolve(named("__proto__")), (e) => e.message === "[gates.__proto__] is not a cadence name: a cadence table cannot be named __proto__");
assert.throws(() => resolve((d) => { d.rigor.standard.gates = "__proto__"; }), /gates = "__proto__" is not a cadence name \(selected by \[rigor\.standard\]\)/);
assert.throws(() => resolve((d) => { d.profile.fleet.gates = "__proto__"; }, { profile: "fleet" }), /gates = "__proto__" is not a cadence name \(selected by profile\)/);
console.log("  ✓ a cadence name is free as in the schema; __proto__ is refused as a table and as a pointer");

// A gate that only the reuse table names has a class too, set or not: the
// cost lookup answers for every gate the gate tables name.
const reuseOnly = resolve((d) => { d.gates.reuse = { "challenge:codex": true, "review:codex": false }; });
assert.deepEqual([reuseOnly.run.gates.cost.value["challenge:codex"], reuseOnly.run.gates.cost.value["review:codex"]], ["heavy", "heavy"]);
assert.deepEqual(reuseOnly.warnings.filter((w) => w.code === "gate-cost-default").map((w) => w.gates), [["security:secrets", "challenge:codex", "review:codex"]]);
assert.deepEqual(reuseOnly.run.gates.reuse.value, ["challenge:codex"]);
console.log("  ✓ a gate named only in the reuse table resolves heavy, in the one warning");

// Every named target is checked against the Taskfile list.
const wrong = resolve((d) => { d.gates.default.after_fix = "lint:nope"; d.gates.default.before_pr = ["verify", "nope"]; });
assert.deepEqual(wrong.cross_validation.errors, [
  '[gates.default].after_fix = "lint:nope" is not an existing Taskfile target',
  '[gates.default].before_pr[1] = "nope" is not an existing Taskfile target',
]);
const dormant = resolve(withStrict((d) => { d.gates.strict.after_pr = "nope"; d.gates.cost.gone = "light"; d.gates.reuse.missing = true; }));
assert.deepEqual(dormant.cross_validation.errors, [], "an unknown target outside the selected cadence never stops the run");
assert.deepEqual(dormant.warnings.filter((w) => w.code === "gate-target-unknown").map((w) => w.subject),
  ["[gates.strict].after_pr", "[gates.cost].gone", "[gates.reuse].missing"]);
assert.deepEqual(resolve(withStrict((d) => { d.gates.strict.after_pr = "nope"; d.rigor.standard.gates = "strict"; })).cross_validation.errors,
  ['[gates.strict].after_pr = "nope" is not an existing Taskfile target']);
const noList = resolvePolicy(doc(), { acceptSchemaV3: true });
assert.ok(noList.indeterminate.includes("indeterminate: no Taskfile target list was supplied — gate slugs could not be checked"));
assert.deepEqual(noList.cross_validation.errors, []);
assert.deepEqual(noList.run.gates, gates, "the values resolve the same with or without a list");
// The merge base governs: a branch's unknown target is advisory.
const governed = resolve((d) => { d.gates.default.after_fix = "nope"; }, { mergeBaseDoc: doc() });
assert.deepEqual(governed.cross_validation.errors, []);
assert.deepEqual(governed.run.gates.after_fix.value, "check");
assert.ok(governed.branch_cross_validation.errors.includes('[gates.default].after_fix = "nope" is not an existing Taskfile target'));
// A branch's own v3 policy is checked whatever governs: a v3 base, a v2 base
// or none. Its findings are advisory and never reach the governing result.
const noListEntry = "indeterminate: no Taskfile target list was supplied — gate slugs could not be checked";
const costDefaults = (warnings) => (warnings ?? []).filter((w) => w.code === "gate-cost-default").map((w) => w.gates);
const gateWarnings = (r) => r.branch_cross_validation.warnings.filter((w) => w.code === "gate-target-unknown").map((w) => w.subject);
for (const [label, opts, governingCostDefaults] of [["a v3 base", { mergeBaseDoc: doc() }, [["security:secrets"]]],
  ["a v2 base", { mergeBaseDoc: readBranchPolicy(v2Path) }, []], ["an absent base", { mergeBasePolicyAbsent: true }, []]]) {
  const typo = resolve((d) => { d.gates.default.after_fix = "chekc"; }, opts);
  assert.deepEqual(typo.branch_cross_validation.errors, ['[gates.default].after_fix = "chekc" is not an existing Taskfile target'], label);
  const elsewhere = resolve(withStrict((d) => { d.gates.strict.after_pr = "nope"; d.gates.cost.gone = "light"; d.gates.reuse.missing = false; }), opts);
  assert.deepEqual([elsewhere.branch_cross_validation.errors, gateWarnings(elsewhere)],
    [[], ["[gates.strict].after_pr", "[gates.cost].gone", "[gates.reuse].missing"]], label);
  const unchecked = resolvePolicy(doc(), { acceptSchemaV3: true, ...opts });
  assert.ok(unchecked.branch_cross_validation.indeterminate.includes(noListEntry), `${label}: an unchecked branch says so`);
  const clean = resolve(undefined, opts);
  assert.deepEqual([clean.branch_cross_validation.errors, gateWarnings(clean), clean.branch_cross_validation.indeterminate.includes(noListEntry)],
    [[], [], false], `${label}: a branch that names only known targets reports no target finding`);
  // The branch report says which gates the branch will treat as heavy once
  // it lands. The governing warnings stay the governing policy's own.
  const uncosted = resolve((d) => { delete d.gates.cost.verify; }, opts);
  assert.deepEqual([costDefaults(clean.branch_cross_validation.warnings), costDefaults(uncosted.branch_cross_validation.warnings), costDefaults(uncosted.warnings)],
    [[["security:secrets"]], [["verify", "security:secrets"]], governingCostDefaults], label);
}
// A refusal reads the same under a merge base as under none: no label claims
// which copy a table or a command-line option belongs to.
assert.throws(() => resolve(undefined, { mergeBaseDoc: doc(withStrict((d) => { delete d.gates.strict.every_push; })) }),
  (e) => e.message === '[gates.strict] is missing "every_push"');
for (const option of [{ profile: "nope" }, { run: "fleet" }, { breadth: "nope" }, { rigor: "nope" }]) {
  // A v2 branch is validated without the selections, so the v3 base is what refuses them.
  assert.throws(() => resolvePolicy(readBranchPolicy(v2Path), { acceptSchemaV3: true, taskTargets: targets, mergeBaseDoc: doc(), ...option }),
    (e) => !e.message.includes("merge-base copy"), `a refused ${Object.keys(option)[0]} option carries no copy label`);
}
console.log("  ✓ a branch's v3 policy gets its own target check under a v3, a v2 and an absent base");
// The level's own pointer is checked under a profile that overrides it.
assert.throws(() => resolve((d) => { d.rigor.standard.gates = "gone"; }, { profile: "fleet" }), /\[gates\.gone\] is missing \(selected by \[rigor\.standard\]\)/);
console.log("  ✓ an unknown target is an error in the selected cadence and a warning elsewhere; no list is indeterminate");

// The two lookups a gate runner makes, with no knowledge of the cadence tables.
const reused = resolve((d) => { d.gates.reuse.verify = true; }).run.gates;
assert.equal(reused.cost.value.verify, "heavy");
assert.equal(reused.reuse.value.includes("verify"), true);
assert.equal(reused.reuse.value.includes("security:secrets"), false);
console.log("  ✓ the cost class of a gate and its reuse are one lookup each");

// Still indeterminate, naming what is left.
assert.match(base.indeterminate[0], /full registry cross-validation and tier offsets are not resolved yet \(harmon-devkit#2263\)$/);
assert.equal(base.indeterminate.some((e) => /2265|gate semantics/.test(e)), false);

// Schema v2 and the built-in fallback carry none of this, with or without a list.
const v2 = readBranchPolicy(v2Path);
const v2Keys = ["docs_only_paths", "max_concurrent_full_gates", "pre_pr", "round_code", "round_docs", "secret_scan", "source"];
assert.deepEqual(Object.keys(resolvePolicy(structuredClone(v2)).gates).sort(), v2Keys);
assert.deepEqual(resolvePolicy(structuredClone(v2), { taskTargets: targets }), resolvePolicy(structuredClone(v2)));
assert.deepEqual(Object.keys(resolvePolicy(null).gates).sort(), v2Keys);
console.log("  ✓ a schema v2 policy and the built-in fallback resolve their gates as before");

// The command line: an included Taskfile's target is found under its
// namespace, an unknown target exits 1, and no list stays exit 3.
const repo = path.join(scratch, "repo");
const stub = (name) => [`  "${name}":`, "    desc: conformance stub", '    cmds: ["true"]'];
mkdirSync(repo, { recursive: true });
writeFileSync(path.join(repo, "Taskfile.yml"), ['version: "3"', "", "includes:", "  inc: ./inc.yml", "", "tasks:",
  ...["check", "verify", "security", "security:secrets"].flatMap(stub)].join("\n") + "\n");
writeFileSync(path.join(repo, "inc.yml"), ['version: "3"', "", "tasks:", ...stub("gate")].join("\n") + "\n");
const text = readFileSync(v3Path, "utf8");
const cli = (label, afterPr, extra, wantStatus, needle) => {
  const file = path.join(scratch, `${label}.toml`);
  const edited = text.replace('after_pr        = "check"', `after_pr        = "${afterPr}"`);
  assert.equal(edited.includes(`after_pr        = "${afterPr}"`), true, `${label}: the fixture edit applied`);
  writeFileSync(file, edited);
  const run = spawnSync(process.execPath, [readerPath, "resolve", "--policy", file, ...extra], { encoding: "utf8" });
  assert.equal(run.status, wantStatus, `${label}: exit ${run.status}, want ${wantStatus}: ${run.stderr}`);
  assert.ok(run.stdout.includes(needle), `${label}: stdout lacks ${JSON.stringify(needle)}: ${run.stdout}`);
};
cli("included", "inc:gate", ["--taskfile-dir", repo], 3, 'after_pr="inc:gate" (derived)');
cli("unknown", "inc:missing", ["--taskfile-dir", repo], 1, '[gates.default].after_pr = "inc:missing" is not an existing Taskfile target');
cli("unknown-json", "inc:missing", ["--taskfile-dir", repo, "--json"], 1, 'is not an existing Taskfile target');
cli("no-list", "check", [], 3, "cross-validation indeterminate: no Taskfile target list was supplied — gate slugs could not be checked");
cli("unreadable-list", "check", ["--task-targets", path.join(scratch, "absent.json")], 3, "no Taskfile target list was supplied");
cli("listed", "check", ["--task-targets", targetsPath], 3, 'full_gate="verify" (derived)');
console.log("  ✓ the command line checks an included target, exits 1 on an unknown one and stays exit 3 otherwise");

// The command line reads the list before either side resolves, so a branch's
// v3 policy is checked under a v2 base and under none. The exit is the
// governing policy's alone.
const variant = (label, from, to) => {
  const edited = text.replace(from, to);
  assert.notEqual(edited, text, `${label}: the fixture edit applied`);
  const file = path.join(scratch, `${label}.toml`);
  writeFileSync(file, edited);
  return file;
};
const branchReport = (label, args, wantStatus) => {
  const run = spawnSync(process.execPath, [readerPath, "resolve", ...args, "--json"], { encoding: "utf8" });
  assert.equal(run.status, wantStatus, `${label}: exit ${run.status}, want ${wantStatus}: ${run.stderr}`);
  return JSON.parse(run.stdout).branch_cross_validation;
};
const typoFile = variant("branch-typo", 'after_fix       = "check"', 'after_fix       = "chekc"');
const typoError = '[gates.default].after_fix = "chekc" is not an existing Taskfile target';
const overV2 = ["--policy", typoFile, "--merge-base-policy", v2Path, "--merge-base-registry", registryPath];
const listed = ["--task-targets", targetsPath];
assert.deepEqual(branchReport("a typo over a v2 base", [...overV2, ...listed], 0).errors, [typoError]);
assert.ok(branchReport("a typo over a v2 base, no list", overV2, 3).indeterminate.includes(noListEntry));
assert.ok(branchReport("a typo over a v2 base, unreadable list", [...overV2, "--task-targets", path.join(scratch, "absent.json")], 3)
  .indeterminate.includes(noListEntry));
assert.deepEqual(branchReport("a typo over an absent base", ["--policy", typoFile, "--merge-base-policy-absent", ...listed], 3).errors, [typoError]);
const dormantFile = variant("branch-dormant", 'security = "medium"', 'security = "medium"\ngone     = "light"');
for (const [label, base, wantStatus] of [["a v3 base", ["--merge-base-policy", v3Path], 3],
  ["a v2 base", ["--merge-base-policy", v2Path, "--merge-base-registry", registryPath], 0]]) {
  const report = branchReport(`a dormant entry over ${label}`, ["--policy", dormantFile, ...base, ...listed], wantStatus);
  assert.deepEqual([report.errors, report.warnings.filter((w) => w.code === "gate-target-unknown").map((w) => w.subject)], [[], ["[gates.cost].gone"]], label);
  const cleanReport = branchReport(`a clean branch over ${label}`, ["--policy", v3Path, ...base, ...listed], wantStatus);
  assert.deepEqual([cleanReport.errors, cleanReport.warnings.filter((w) => w.code === "gate-target-unknown"), costDefaults(cleanReport.warnings),
    cleanReport.indeterminate.includes(noListEntry)], [[], [], [["security:secrets"]], false], label);
}
// A cadence table named __proto__, as the TOML parser hands it over.
const protoFile = path.join(scratch, "proto.toml");
writeFileSync(protoFile, `${text}\n[gates.__proto__]\n${Object.entries(strict).map(([k, v]) => `${k} = ${JSON.stringify(v)}`).join("\n")}\n`);
const proto = spawnSync(process.execPath, [readerPath, "resolve", "--policy", protoFile, ...listed], { encoding: "utf8" });
assert.equal(proto.status, 1, `a __proto__ cadence table: exit ${proto.status}: ${proto.stderr}`);
assert.ok(proto.stderr.includes("[gates.__proto__] is not a cadence name"), proto.stderr);
console.log("  ✓ the command line checks a branch's v3 policy under a v2 base and under none, and refuses a __proto__ table");
JS
then
    cat "$scratch/v3-gates.log"
else
    err "schema v3 gate table cases failed:"
    sed 's/^/    /' "$scratch/v3-gates.log" >&2
fi

# harmon-devkit#2266: [batch] and [stage.batch_pr] resolve with a source and the
# spec's default, a bad value or a target above its hard cap is refused, and
# the schema fixtures' batch cases get the schema's verdict from the reader too.
echo "==> schema v3 batch limits (harmon-devkit#2266)"
if node --input-type=module - "$support/devflow-policy.mjs" "$v3_base" "$fixtures/v3/cases.json" "$scratch" \
    >"$scratch/v3-batch.log" 2>&1 <<'JS'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const [readerPath, v3Path, casesPath, scratch] = process.argv.slice(2);
const { readBranchPolicy, resolvePolicy, PolicyError } = await import(pathToFileURL(readerPath));
const v3 = readBranchPolicy(v3Path);
const resolve = (edit = () => {}) => {
  const doc = structuredClone(v3);
  edit(doc);
  return resolvePolicy(doc, { acceptSchemaV3: true });
};
const check = (name, body) => {
  try {
    body();
    console.log(`  ✓ ${name}`);
  } catch (error) {
    console.log(`  ✗ ${name}: ${error.message.split("\n")[0]}`);
    process.exitCode = 1;
  }
};
const refused = (edit, message) => assert.throws(() => resolve(edit), (error) => error instanceof PolicyError && error.message === message, message);
const values = (block) => Object.fromEntries(Object.entries(block).map(([key, entry]) => [key, entry.value]));
const sources = (block) => [...new Set(Object.values(block).map((entry) => entry.source))];
const DEFAULTS = {
  target_issues: 5, target_hours: 24, max_issues: 15, max_hours: 72, max_fix_prs: 3,
  alone_at_risk: "critical", single_issue: "direct", tip_ci: "build",
};
const PR_DEFAULTS = { min_other_families: 1, on_no_other_family: "disclose" };
const LANDING = "every issue lands through its own pull request";

check("every [batch] and batch PR key is reported with its source", () => {
  const out = resolve();
  assert.deepEqual([values(out.batch), sources(out.batch)], [DEFAULTS, ["default"]]);
  assert.deepEqual([values(out.batch_pr), sources(out.batch_pr)], [PR_DEFAULTS, ["default"]]);
});
check("a repository's own values are the ones reported", () => {
  const own = {
    target_issues: 2, target_hours: 6, max_issues: 4, max_hours: 8, max_fix_prs: 0,
    alone_at_risk: "high", single_issue: "direct", tip_ci: "full",
  };
  const out = resolve((d) => {
    d.batch = own;
    d.stage.batch_pr = { min_other_families: 0, on_no_other_family: "refuse", recommend_ultrareview_at_risk: "high" };
  });
  assert.deepEqual(values(out.batch), own);
  assert.deepEqual(values(out.batch_pr), { min_other_families: 0, on_no_other_family: "refuse" });
});
// The reader takes the spec's default when any of these is absent, whatever
// the schema requires.
for (const [key, edit] of [
  ["batch", (d) => { delete d.batch; }],
  ["batch_pr", (d) => { delete d.stage.batch_pr; }],
  ["min_other_families", (d) => { delete d.stage.batch_pr.min_other_families; }],
  ["recommend_ultrareview_at_risk", (d) => { delete d.stage.batch_pr.recommend_ultrareview_at_risk; }],
]) {
  check(`an absent ${key} takes the spec's default`, () => {
    const out = resolve(edit);
    assert.deepEqual([values(out.batch), values(out.batch_pr)], [DEFAULTS, PR_DEFAULTS]);
  });
}
check("an empty or partial [batch] is filled with the spec's defaults", () => {
  assert.deepEqual(values(resolve((d) => { d.batch = {}; }).batch), DEFAULTS);
  assert.deepEqual(values(resolve((d) => { d.batch = { tip_ci: "none" }; }).batch), { ...DEFAULTS, tip_ci: "none" });
});

for (const [target, cap] of [["target_issues", "max_issues"], ["target_hours", "max_hours"]]) {
  const at = (table) => (d) => { d.batch = table; };
  const above = (targetValue, capValue) => `[batch].${target} = ${targetValue} is above its hard cap [batch].${cap} = ${capValue}`;
  const fallback = " (the spec's default)";
  check(`${target} may equal ${cap} and may not pass it`, () => {
    resolve(at({ [target]: 7, [cap]: 7 }));
    refused(at({ [target]: 8, [cap]: 7 }), above(8, 7));
    resolve(at({ [target]: 2, [cap]: 3 }));
  });
  check(`${target} and ${cap} are compared after defaults, and the defaulted side is named`, () => {
    resolve(at({ [cap]: DEFAULTS[target] }));
    refused(at({ [cap]: DEFAULTS[target] - 1 }), above(`${DEFAULTS[target]}${fallback}`, DEFAULTS[target] - 1));
    resolve(at({ [target]: DEFAULTS[cap] }));
    refused(at({ [target]: DEFAULTS[cap] + 1 }), above(DEFAULTS[cap] + 1, `${DEFAULTS[cap]}${fallback}`));
  });
}

const RISKS = "one of trivial, low, medium, high, critical";
for (const [table, key, want, bad] of [
  ["batch", "target_issues", "an integer >= 1", [0, -1, 1.5, "5", true]],
  ["batch", "target_hours", "an integer >= 1", [0, -1, 1.5, "24"]],
  ["batch", "max_issues", "an integer >= 1", [0, -1, 15.5, "15"]],
  ["batch", "max_hours", "an integer >= 1", [0, -1, 72.5, "72"]],
  ["batch", "max_fix_prs", "an integer >= 0", [-1, 0.5, "3"]],
  ["batch", "alone_at_risk", RISKS, ["severe", "none", 3]],
  ["batch", "single_issue", "one of direct", ["driect", "", ["direct"]]],
  ["batch", "tip_ci", "one of none, build, full", ["always", "Build", ""]],
  ["stage.batch_pr", "min_other_families", "an integer >= 0", [-1, 1.5, "1"]],
  ["stage.batch_pr", "on_no_other_family", "one of disclose, refuse", ["ask", ""]],
  ["stage.batch_pr", "recommend_ultrareview_at_risk", RISKS, ["severe", "none"]],
]) {
  check(`[${table}].${key} refuses ${bad.map((value) => JSON.stringify(value)).join(", ")}`, () => {
    for (const value of bad) {
      refused((d) => { (table === "batch" ? d.batch : d.stage.batch_pr)[key] = value; },
        `[${table}].${key} must be ${want}, got ${JSON.stringify(value)}`);
    }
  });
}
check("an unknown key and a table that is no table are refused", () => {
  refused((d) => { d.batch.max_files = 100; }, '[batch] has unknown key "max_files"');
  refused((d) => { d.stage.batch_pr.max_files = 1; }, '[stage.batch_pr] has unknown key "max_files"');
  for (const value of [5, "batch", [], [{}]]) {
    refused((d) => { d.batch = value; }, "[batch] must be a table");
    refused((d) => { d.stage.batch_pr = value; }, "[stage.batch_pr] must be a table");
  }
});

check("one issue per batch with direct landing is stated, and only then", () => {
  const one = resolve((d) => { d.batch.target_issues = 1; d.batch.single_issue = "direct"; });
  assert.deepEqual(one.batch.landing, { value: LANDING, source: "derived" });
  assert.deepEqual(one.cross_validation.errors, []);
  assert.deepEqual(resolve((d) => { d.batch = { target_issues: 1 }; }).batch.landing, { value: LANDING, source: "derived" });
  for (const out of [resolve(), resolve((d) => { d.batch.target_issues = 2; })]) assert.equal(out.batch.landing, undefined);
});

// The corpus is read, never copied, so a new batch case is held to both.
const { cases } = JSON.parse(readFileSync(casesPath, "utf8"));
const TABLES = ["batch", "stage.batch_pr"];
const batchCases = cases.filter((c) => c.tables?.some((table) => TABLES.includes(table)));
const locate = (doc, pointer) => {
  const parts = pointer.slice(1).split("/");
  const last = parts.pop();
  return [parts.reduce((node, part) => node[part], doc), last];
};
check("the corpus holds a valid and an invalid case for each batch table", () => {
  for (const table of TABLES) {
    for (const expect of ["valid", "invalid"]) assert.ok(batchCases.some((c) => c.tables.includes(table) && c.expect === expect), `${table} ${expect}`);
  }
});
for (const c of batchCases) {
  check(`schema fixture, ${c.expect}: ${c.name}`, () => {
    const unread = Object.keys(c).filter((key) => !["name", "base", "expect", "tables", "set", "delete", "error"].includes(key));
    assert.deepEqual([unread, c.base], [[], "v3"], "the case uses something this test does not apply");
    const edit = (doc) => {
      for (const [pointer, value] of Object.entries(c.set ?? {})) { const [node, key] = locate(doc, pointer); node[key] = structuredClone(value); }
      for (const pointer of c.delete ?? []) { const [node, key] = locate(doc, pointer); delete node[key]; }
    };
    if (c.expect === "valid") resolve(edit);
    else assert.throws(() => resolve(edit), (error) => error instanceof PolicyError && /\[(batch|stage\.batch_pr|orchestration)\]/.test(error.message));
  });
}

// The command line, on TOML text: a refusal exits as a broken gate table does,
// never with the 3 every version 3 resolution ends on.
const text = readFileSync(v3Path, "utf8");
const cli = (label, from, to, extra = []) => {
  const edited = text.replace(from, to);
  assert.notEqual(edited, text, `${label}: the fixture edit applied`);
  const file = path.join(scratch, `batch-${label}.toml`);
  writeFileSync(file, edited);
  return spawnSync(process.execPath, [readerPath, "resolve", "--policy", file, ...extra], { encoding: "utf8" });
};
check("the command line prints both blocks and the landing statement", () => {
  const out = cli("direct", "target_issues    = 5", "target_issues    = 1");
  assert.equal(out.status, 3, out.stderr);
  assert.match(out.stdout, /^batch: target_issues=1 \(default\) target_hours=24 \(default\)/m);
  assert.ok(out.stdout.includes(`landing="${LANDING}" (derived)`), out.stdout);
  assert.match(out.stdout, /^batch_pr: min_other_families=1 \(default\) on_no_other_family="disclose" \(default\)$/m);
  const json = JSON.parse(cli("json", "target_issues    = 5", "target_issues    = 1", ["--json"]).stdout);
  assert.deepEqual([json.batch.landing.value, json.batch.tip_ci.value, json.batch_pr.min_other_families.value], [LANDING, "build", 1]);
});
check("the command line exits on a refused batch value as on a broken gate table", () => {
  const gate = cli("gate-table", 'fix_proof       = "fail-then-pass"', 'fix_proof       = "trust"');
  assert.equal(gate.status, 1, gate.stderr);
  for (const [label, from, to, needle] of [
    ["above-cap", "target_issues    = 5", "target_issues    = 99", "[batch].target_issues = 99 is above its hard cap [batch].max_issues = 15"],
    ["tip-ci", 'tip_ci           = "build"', 'tip_ci           = "always"', '[batch].tip_ci must be one of none, build, full, got "always"'],
    // Keys a plain object would take for its own machinery.
    ["proto", "[batch]", "[batch]\n__proto__ = { max_issues = 99 }", '[batch] has unknown key "__proto__"'],
    ["constructor", "[batch]", "[batch]\nconstructor = 1", '[batch] has unknown key "constructor"'],
    ["pr-proto", "[stage.batch_pr]", "[stage.batch_pr]\n__proto__ = 1", '[stage.batch_pr] has unknown key "__proto__"'],
  ]) {
    const out = cli(label, from, to);
    assert.equal(out.status, gate.status, `${label}: exit ${out.status}: ${out.stderr}`);
    assert.ok(out.stderr.includes(needle), `${label}: ${out.stderr}`);
  }
});
JS
then
    cat "$scratch/v3-batch.log"
else
    err "schema v3 batch limit cases failed:"
    sed 's/^/    /' "$scratch/v3-batch.log" >&2
fi

# harmon-devkit#2260: devkit's own schema-fixture corpus. It checks the schema
# shapes (v3 tables, v2/v3 mixing, the v2 regression set) against
# .devflow.schema.json. No reader resolves these files, and the
# blob-pinned harmon-init inputs above stay untouched.
echo "==> .devflow.schema.json against the v2 and v3 schema fixtures"
schema_runner="$fixtures/v3/validate-schema-fixtures.py"
if python3 "$schema_runner" --repo "$repo_root" >"$scratch/schema-fixtures.log" 2>&1; then
    echo "  ✓ $(tail -1 "$scratch/schema-fixtures.log")"
else
    # Print the whole runner log: a traceback has no FAIL: line, and the exit
    # trap deletes the log.
    err "schema fixtures failed; runner output:"
    sed 's/^/    /' "$scratch/schema-fixtures.log" >&2
fi

# harmon-devkit#2511: devkit's own session-defaults fixture corpus and
# merge-base governance checks against devflow-policy.mjs. No blob-pinned
# harmon-init file is touched.
echo "==> [session_defaults] policy reader fixtures and merge-base rule"
session_fixtures="$repo_root/ai/schemas/fixtures/devflow-session-defaults/cases.json"
if node --input-type=module - "$support/devflow-policy.mjs" "$fixtures/policy.toml" "$v3_base" "$session_fixtures" "$scratch" \
    >"$scratch/session-defaults.log" 2>&1 <<'JS'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [readerPath, v2BasePath, v3BasePath, casesPath, scratchDir] = process.argv.slice(2);
const reader = await import(pathToFileURL(readerPath));
const {
  DEFAULT_SESSION_DEFAULTS,
  PolicyError,
  SESSION_DEFAULT_BOUNDS,
  SESSION_DEFAULT_ENUMS,
  SESSION_DEFAULT_MANDATORY_ALWAYS_ASK,
  SESSION_DEFAULT_TEARDOWN_KEYS,
  decodeHistoricalPolicy,
  detectShape,
  resolveAbsentPolicy,
  resolvePolicy,
  resolveSessionDefaults,
  validateResolvedPolicy,
} = reader;
const { parseToml } = await import(pathToFileURL(path.join(path.dirname(readerPath), "lib/toml-lite.mjs")));

const v2BaseText = readFileSync(v2BasePath, "utf8");
const v3BaseText = readFileSync(v3BasePath, "utf8");
const corpus = JSON.parse(readFileSync(casesPath, "utf8"));

assert.ok(corpus.valid.length >= 8, "expected at least 8 valid session_defaults fixture cases");
assert.ok(corpus.invalid.length >= 40, "expected comprehensive invalid, cross-field, and gate-bypass fixture cases");

const REMOVED_END_KEYS = ["end_condition", "end_merge_ready_count", "end_wall_clock_minutes"];
const assertNoRemovedKeys = (obj, label) => {
  for (const removed of REMOVED_END_KEYS) {
    assert.equal(Object.hasOwn(obj, removed), false, `${label} must not contain removed key ${removed}`);
  }
};

const baseTextFor = (schema) => (schema === "v3" ? v3BaseText : v2BaseText);
const composeToml = (schema, snippet, position = "bottom") => (
  position === "top" ? `${snippet}\n${baseTextFor(schema)}\n` : `${baseTextFor(schema)}\n${snippet}\n`
);
const parseWithSnippet = (schema, snippet, position = "bottom") => parseToml(composeToml(schema, snippet, position));

// 1. Valid cases (v2, v3, absent table, empty table, partial overrides, all on_usage_limit values, full table, subtable syntax).
const seenUsageLimitValues = new Set();
for (const tc of corpus.valid) {
  const doc = parseWithSnippet(tc.schema, tc.toml, tc.position);
  const resolved = resolvePolicy(doc, tc.schema === "v3" ? { acceptSchemaV3: true } : {});
  assertNoRemovedKeys(resolved.session_defaults, tc.name);
  if (tc.schema === "v3") {
    for (const [key, expectedVal] of Object.entries(tc.expect)) {
      assert.deepEqual(
        resolved.session_defaults[key],
        { value: expectedVal, source: "default" },
        `${tc.name}: v3 session_defaults.${key}`,
      );
    }
    assert.deepEqual(
      Object.keys(resolved.session_defaults).sort(),
      Object.keys(tc.expect).sort(),
      `${tc.name}: v3 keys exact`,
    );
    seenUsageLimitValues.add(resolved.session_defaults.on_usage_limit.value);
  } else {
    assert.deepEqual(resolved.session_defaults, tc.expect, `${tc.name}: v2 session_defaults`);
    validateResolvedPolicy(resolved);
    seenUsageLimitValues.add(resolved.session_defaults.on_usage_limit);
  }
}
assert.deepEqual(
  [...seenUsageLimitValues].sort(),
  ["pause-until-reset", "switch-family", "wrap-up"],
  "valid fixtures must cover all three on_usage_limit values",
);
const cliText = spawnSync(process.execPath, [readerPath, "resolve", "--policy", v2BasePath], { encoding: "utf8" });
assert.ok([0, 3].includes(cliText.status), `CLI text resolve unexpected exit ${cliText.status}: ${cliText.stderr}`);
const sdTextLine = cliText.stdout.split("\n").find((line) => line.startsWith("session_defaults:"));
assert.ok(sdTextLine, "CLI text output must include session_defaults line");
for (const removed of REMOVED_END_KEYS) {
  assert.equal(sdTextLine.includes(removed), false, `CLI text line must omit removed key ${removed}`);
}
assert.ok(sdTextLine.includes("on_usage_limit=pause-until-reset"), "CLI text line must include on_usage_limit default");
console.log(`  ✓ ${corpus.valid.length} valid [session_defaults] fixture cases resolved as expected`);

// 2. Absent policy fallback and historical decode always resolve to documented defaults.
const absentResolved = resolveAbsentPolicy();
assert.deepEqual(absentResolved.session_defaults, DEFAULT_SESSION_DEFAULTS, "absent policy resolves documented defaults");
assertNoRemovedKeys(absentResolved.session_defaults, "absentResolved.session_defaults");
const legacyDoc = parseToml(`
default_rigor = "standard"
default_method = "plan"
[rigor.standard]
challenge = 2
review = 2
shepherd = 2
min_rounds = 1
[method.plan]
description = "legacy"
[session_defaults]
status_board_cadence_minutes = 5
`);
const legacyDetection = detectShape(legacyDoc);
assert.equal(legacyDetection.shape, "legacy");
const historicalResolved = decodeHistoricalPolicy(legacyDoc, legacyDetection);
assert.deepEqual(
  historicalResolved.session_defaults,
  DEFAULT_SESSION_DEFAULTS,
  "historical decode ignores any branch/legacy session_defaults and uses built-in defaults",
);
assertNoRemovedKeys(historicalResolved.session_defaults, "historicalResolved.session_defaults");
// Direct resolveSessionDefaults mutability isolation check.
const directDefaults = resolveSessionDefaults(null);
directDefaults.always_ask.push("family-fallback");
directDefaults.teardown_after_merge.tabs = false;
assert.deepEqual(resolveSessionDefaults(null), DEFAULT_SESSION_DEFAULTS, "defaults are not mutated across calls");
console.log("  ✓ absent-policy fallback, historical decode, and default isolation verified");

// 3. Invalid cases: unknown keys (including removed end-condition keys and escaped newlines), out-of-range values, wrong types, cross-field rules, and gate/approval bypass attempts.
const categoryCounts = new Map();
const seenInvalidNames = new Set();
for (const tc of corpus.invalid) {
  categoryCounts.set(tc.category, (categoryCounts.get(tc.category) ?? 0) + 1);
  seenInvalidNames.add(tc.name);
  const doc = parseWithSnippet(tc.schema, tc.toml, tc.position);
  let thrown = null;
  assert.throws(
    () => resolvePolicy(doc, tc.schema === "v3" ? { acceptSchemaV3: true } : {}),
    (err) => {
      thrown = err;
      return err instanceof PolicyError && err.message.includes(tc.error_match);
    },
    `${tc.name}: expected PolicyError matching ${JSON.stringify(tc.error_match)}`,
  );
  // Also verify CLI exits 1 on refusal.
  const tmpFile = path.join(scratchDir, `sd-invalid-${tc.name}.toml`);
  writeFileSync(tmpFile, composeToml(tc.schema, tc.toml, tc.position));
  const cli = spawnSync(process.execPath, [readerPath, "resolve", "--policy", tmpFile, "--json"], { encoding: "utf8" });
  assert.equal(cli.status, 1, `${tc.name}: CLI must exit 1, got ${cli.status} (${cli.stderr})`);
  assert.ok(cli.stderr.includes(tc.error_match), `${tc.name}: CLI stderr missing ${JSON.stringify(tc.error_match)}: ${cli.stderr}`);
  if (tc.name.includes("escaped-newline")) {
    assert.equal(thrown.message.includes("\n"), false, `${tc.name}: PolicyError message must stay single-line`);
    assert.equal(cli.stderr.trimEnd().includes("\n"), false, `${tc.name}: CLI stderr diagnostic must stay single-line`);
  }
}
// Verify every code point outside printable ASCII (0x20 to 0x7E) in an unknown key
// (including 0x85, 0x2028, 0x2029, and astral 0x1F600) yields a single-line printable-ASCII
// diagnostic on both [session_defaults] and teardown_after_merge.
const PRINTABLE_ASCII_LINE = /^[\x20-\x7E]+$/;
for (const codePoint of [0x85, 0x2028, 0x2029, 0x1f600]) {
  const ch = String.fromCodePoint(codePoint);
  const hexLabel = codePoint.toString(16);
  const tomlEsc =
    codePoint > 0xffff
      ? `${String.fromCharCode(0x5c)}U${hexLabel.padStart(8, "0")}`
      : `${String.fromCharCode(0x5c)}u${hexLabel.padStart(4, "0")}`;
  const cases = [
    {
      label: `session_defaults-0x${hexLabel}`,
      key: `bad${ch}key`,
      toml: `[session_defaults]\n"bad${tomlEsc}key" = true\n`,
      directDoc: { session_defaults: { [`bad${ch}key`]: true } },
      prefix: "unknown key(s): ",
    },
    {
      label: `teardown-0x${hexLabel}`,
      key: `bad${ch}sub`,
      toml: `[session_defaults]\nteardown_after_merge = { "bad${tomlEsc}sub" = true }\n`,
      directDoc: { session_defaults: { teardown_after_merge: { [`bad${ch}sub`]: true } } },
      prefix: "teardown_after_merge contains unknown key(s): ",
    },
  ];
  for (const uc of cases) {
    let thrown = null;
    assert.throws(
      () => resolveSessionDefaults(uc.directDoc),
      (err) => {
        thrown = err;
        return err instanceof PolicyError && err.message.includes(uc.prefix);
      },
      `${uc.label}: expected PolicyError with ${uc.prefix}`,
    );
    assert.match(thrown.message, PRINTABLE_ASCII_LINE, `${uc.label}: PolicyError must be one printable-ASCII line`);
    const escapedStart = thrown.message.indexOf(uc.prefix) + uc.prefix.length;
    const escapedToken = thrown.message.slice(escapedStart, thrown.message.indexOf("; allowed keys", escapedStart));
    assert.equal(JSON.parse(escapedToken), uc.key, `${uc.label}: escaped unknown key must round-trip via JSON.parse`);

    const tmpFile = path.join(scratchDir, `sd-invalid-${uc.label}.toml`);
    writeFileSync(tmpFile, composeToml("v2", uc.toml));
    const cli = spawnSync(process.execPath, [readerPath, "resolve", "--policy", tmpFile, "--json"], { encoding: "utf8" });
    assert.equal(cli.status, 1, `${uc.label}: CLI must exit 1, got ${cli.status} (${cli.stderr})`);
    const stderrBody = cli.stderr.trimEnd();
    assert.match(stderrBody, PRINTABLE_ASCII_LINE, `${uc.label}: CLI stderr must be one printable-ASCII line`);
    assert.ok(stderrBody.includes(escapedToken), `${uc.label}: CLI stderr missing ${escapedToken}: ${cli.stderr}`);
  }
}
for (const requiredName of [
  "unknown-key-removed-end-condition",
  "unknown-key-removed-end-merge-ready-count",
  "unknown-key-removed-end-wall-clock-minutes",
  "unknown-key-escaped-newline",
  "unknown-teardown-key-escaped-newline",
]) {
  assert.ok(seenInvalidNames.has(requiredName), `missing required invalid fixture ${requiredName}`);
}
assert.ok((categoryCounts.get("unknown-key") ?? 0) >= 9, "must test unknown keys including removed end-condition keys and escaped newlines");
assert.ok((categoryCounts.get("out-of-range") ?? 0) >= 10, "must test out-of-range values");
assert.ok((categoryCounts.get("cross-field") ?? 0) >= 2, "must test teardown cross-field rules");
assert.ok((categoryCounts.get("gate-or-approval-bypass") ?? 0) >= 15, "must test gate/handoff/approval bypass refusals");
console.log(
  `  ✓ ${corpus.invalid.length} invalid [session_defaults] cases refused ` +
    `(unknown-key=${categoryCounts.get("unknown-key")}, out-of-range=${categoryCounts.get("out-of-range")}, ` +
    `wrong-type=${categoryCounts.get("wrong-type")}, cross-field=${categoryCounts.get("cross-field")}, ` +
    `gate-or-approval-bypass=${categoryCounts.get("gate-or-approval-bypass")})`,
);

// 4. New reader on both sides (library API + CLI): v2, v3, and absent merge-base policy.
const mbDefaultFile = path.join(scratchDir, "sd-mb-default.toml");
const mbCustomFile = path.join(scratchDir, "sd-mb-custom.toml");
const branchEditedFile = path.join(scratchDir, "sd-branch-edited.toml");
const branchBadFile = path.join(scratchDir, "sd-branch-bad.toml");
writeFileSync(mbDefaultFile, v2BaseText);
writeFileSync(
  mbCustomFile,
  `${v2BaseText}\n[session_defaults]\ndispatch_order = "largest"\nstatus_board_cadence_minutes = 45\nstatus_board_style = "cards-only"\n`,
);
writeFileSync(
  branchEditedFile,
  `${v2BaseText}\n[session_defaults]\ndispatch_order = "smallest"\nstatus_board_cadence_minutes = 5\nstatus_board_style = "table-only"\nrun_retro = false\n`,
);
writeFileSync(
  branchBadFile,
  `${v2BaseText}\n[session_defaults]\nlane_permission_prompts = "always-allow"\n`,
);

// 4a. New reader on both sides: merge base omits [session_defaults], branch adds valid edits -> defaults govern.
const mbAbsentTable = resolvePolicy(parseToml(readFileSync(branchEditedFile, "utf8")), {
  mergeBaseDoc: parseToml(readFileSync(mbDefaultFile, "utf8")),
});
assert.equal(mbAbsentTable.source, "merge-base");
assert.deepEqual(mbAbsentTable.session_defaults, DEFAULT_SESSION_DEFAULTS, "merge base without table governs with defaults");

// 4b. New reader on both sides: merge base has custom [session_defaults], branch edits them -> merge-base custom values govern.
const mbCustom = resolvePolicy(parseToml(readFileSync(branchEditedFile, "utf8")), {
  mergeBaseDoc: parseToml(readFileSync(mbCustomFile, "utf8")),
});
assert.equal(mbCustom.source, "merge-base");
assert.equal(mbCustom.session_defaults.dispatch_order, "largest");
assert.equal(mbCustom.session_defaults.status_board_cadence_minutes, 45);
assert.equal(mbCustom.session_defaults.status_board_style, "cards-only");
assert.equal(mbCustom.session_defaults.run_retro, true);

// 4c. New reader on both sides: CLI merge-base governance check.
const cliMb = spawnSync(
  process.execPath,
  [readerPath, "resolve", "--policy", branchEditedFile, "--merge-base-policy", mbCustomFile, "--json"],
  { encoding: "utf8" },
);
assert.ok([0, 3].includes(cliMb.status), `CLI merge-base resolve unexpected exit ${cliMb.status}: ${cliMb.stderr}`);
const cliMbJson = JSON.parse(cliMb.stdout);
assert.equal(cliMbJson.source, "merge-base");
assert.equal(cliMbJson.session_defaults.dispatch_order, "largest");
assert.equal(cliMbJson.session_defaults.status_board_cadence_minutes, 45);
assert.equal(cliMbJson.session_defaults.status_board_style, "cards-only");

// 4d. New reader on both sides: invalid branch edit under a valid merge base is refused.
assert.throws(
  () => resolvePolicy(parseToml(readFileSync(branchBadFile, "utf8")), {
    mergeBaseDoc: parseToml(readFileSync(mbCustomFile, "utf8")),
  }),
  (err) => err instanceof PolicyError && err.message.includes("lane_permission_prompts"),
);

// 4e. New reader on both sides: --merge-base-policy-absent governs with built-in defaults while validating the branch copy.
const mbPolicyAbsent = resolvePolicy(parseToml(readFileSync(branchEditedFile, "utf8")), {
  mergeBasePolicyAbsent: true,
});
assert.deepEqual(mbPolicyAbsent.session_defaults, DEFAULT_SESSION_DEFAULTS, "absent merge-base policy uses built-in defaults");

// 4f. New reader on both sides: schema v3 merge-base governance covers [session_defaults] as well.
const v3Mb = parseToml(`${v3BaseText}\n[session_defaults]\nstatus_board_cadence_minutes = 60\n`);
const v3Branch = parseToml(`${v3BaseText}\n[session_defaults]\nstatus_board_cadence_minutes = 10\n`);
const v3MbResolved = resolvePolicy(v3Branch, { acceptSchemaV3: true, mergeBaseDoc: v3Mb });
assert.equal(v3MbResolved.source, "merge-base");
assert.deepEqual(v3MbResolved.session_defaults.status_board_cadence_minutes, { value: 60, source: "default" });
console.log("  ✓ new-reader-on-both-sides checks passed across v2, v3, absent-base, and CLI paths");

// 5. validateResolvedPolicy backward compatibility (including 0834c35e retired keys) and tamper refusal.
const olderProjection = structuredClone(resolvePolicy(parseToml(v2BaseText)));
delete olderProjection.session_defaults;
validateResolvedPolicy(olderProjection);

// Resolved policy shaped like the 0834c35e reader's output (carrying the three retired
// end-condition keys) must be accepted with those three keys ignored and absent from the return value.
const prevReaderDefault = structuredClone(resolvePolicy(parseToml(v2BaseText)));
prevReaderDefault.session_defaults.end_condition = "slate-done";
prevReaderDefault.session_defaults.end_merge_ready_count = null;
prevReaderDefault.session_defaults.end_wall_clock_minutes = null;
const validatedPrevDefault = validateResolvedPolicy(prevReaderDefault);
assertNoRemovedKeys(validatedPrevDefault.session_defaults, "validatedPrevDefault.session_defaults");
assert.deepEqual(validatedPrevDefault.session_defaults, DEFAULT_SESSION_DEFAULTS);
assert.equal(prevReaderDefault.session_defaults.end_condition, "slate-done", "validator must not mutate caller input");

const prevReaderNonDefault = structuredClone(
  resolvePolicy(parseToml(`${v2BaseText}\n[session_defaults]\non_usage_limit = "switch-family"\n`)),
);
prevReaderNonDefault.session_defaults.end_condition = "wall-clock";
prevReaderNonDefault.session_defaults.end_merge_ready_count = null;
prevReaderNonDefault.session_defaults.end_wall_clock_minutes = 240;
const validatedPrevNonDefault = validateResolvedPolicy(prevReaderNonDefault);
assertNoRemovedKeys(validatedPrevNonDefault.session_defaults, "validatedPrevNonDefault.session_defaults");
assert.equal(validatedPrevNonDefault.session_defaults.on_usage_limit, "switch-family");

const tamperedUnknownKey = structuredClone(prevReaderDefault);
tamperedUnknownKey.session_defaults.unknown_extra = true;
assert.throws(
  () => validateResolvedPolicy(tamperedUnknownKey),
  (err) => err instanceof PolicyError && err.message.includes('unknown key(s): "unknown_extra"'),
);

const tamperedPrevMissingCurrent = structuredClone(prevReaderDefault);
delete tamperedPrevMissingCurrent.session_defaults.status_board_cadence_minutes;
assert.throws(
  () => validateResolvedPolicy(tamperedPrevMissingCurrent),
  (err) => err instanceof PolicyError && err.message.includes("session_defaults is incomplete or noncanonical"),
);

const tamperedMissingKey = structuredClone(resolvePolicy(parseToml(v2BaseText)));
delete tamperedMissingKey.session_defaults.status_board_cadence_minutes;
assert.throws(
  () => validateResolvedPolicy(tamperedMissingKey),
  (err) => err instanceof PolicyError && err.message.includes("session_defaults is incomplete or noncanonical"),
);

const tamperedTeardownBranchWithoutWorktree = structuredClone(resolvePolicy(parseToml(v2BaseText)));
tamperedTeardownBranchWithoutWorktree.session_defaults.teardown_after_merge.worktrees = false;
assert.throws(
  () => validateResolvedPolicy(tamperedTeardownBranchWithoutWorktree),
  (err) => err instanceof PolicyError && err.message.includes("branches = true when worktrees = false"),
);

const tamperedMissingTeardown = structuredClone(resolvePolicy(parseToml(v2BaseText)));
delete tamperedMissingTeardown.session_defaults.teardown_after_merge.tabs;
assert.throws(
  () => validateResolvedPolicy(tamperedMissingTeardown),
  (err) => err instanceof PolicyError && err.message.includes("session_defaults is incomplete or noncanonical"),
);

// Verify exported metadata matches DEFAULT_SESSION_DEFAULTS and omits removed keys.
assertNoRemovedKeys(DEFAULT_SESSION_DEFAULTS, "DEFAULT_SESSION_DEFAULTS");
assertNoRemovedKeys(SESSION_DEFAULT_ENUMS, "SESSION_DEFAULT_ENUMS");
assertNoRemovedKeys(SESSION_DEFAULT_BOUNDS, "SESSION_DEFAULT_BOUNDS");
assert.equal(DEFAULT_SESSION_DEFAULTS.on_usage_limit, "pause-until-reset");
assert.deepEqual(SESSION_DEFAULT_ENUMS.on_usage_limit, ["pause-until-reset", "switch-family", "wrap-up"]);
assert.equal(SESSION_DEFAULT_BOUNDS.status_board_cadence_minutes.min, 1);
assert.equal(SESSION_DEFAULT_BOUNDS.status_board_cadence_minutes.max, 1440);
assert.deepEqual(SESSION_DEFAULT_MANDATORY_ALWAYS_ASK, ["scope-changes", "cap-overrides"]);
assert.deepEqual(SESSION_DEFAULT_TEARDOWN_KEYS, ["branches", "worktrees", "tabs"]);
assert.ok(SESSION_DEFAULT_ENUMS.status_board_style.includes("combined"));
console.log("  ✓ validateResolvedPolicy compatibility, tamper checks, and exported metadata passed");
JS
then
    cat "$scratch/session-defaults.log"
else
    err "session_defaults conformance failed:"
    sed 's/^/    /' "$scratch/session-defaults.log" >&2
fi

# Merge-base reader behavior checks for [session_defaults] (harmon-devkit#2511,
# harmon-devkit#2524).
# Scope limit: this test selects and invokes the materialized merge-base reader
# itself via `git show`. It proves what the older (Part A) and table-aware
# (Part B) merge-base readers actually do with `[session_defaults]` when
# invoked against branch edits; it does NOT prove that the shipped skill
# recipes select the merge-base reader rather than the branch copy.
echo "==> [session_defaults] merge-base reader behavior (pre-table and post-rollout)"

# Part A: Real pre-table merge-base reader (commit 00533ffe, v0.82.1) from
# repository history. Proves what the older reader does with [session_defaults]
# (as documented in docs/guides/devflow.md: v2 ignores it even on a misspelled
# key, v3 refuses it as unknown), while the new reader run directly on that
# branch policy refuses the typo with exit 1. Does not prove shipped recipes
# select the merge-base reader.
pretable_commit="00533ffee41305e454a3c318fb790958892b52ce"
pretable_asset_dir="ai/skills/universal/dev-flow-support/assets"
if git -C "$repo_root" cat-file -e "${pretable_commit}^{commit}" 2>/dev/null; then
    pretable_dir="$scratch/sd-mb-pretable"
    rm -rf "$pretable_dir"
    mkdir -p "$pretable_dir/lib"
    git -C "$repo_root" show "${pretable_commit}:${pretable_asset_dir}/devflow-policy.mjs" \
        >"$pretable_dir/devflow-policy.mjs"
    while IFS= read -r lib_rel; do
        [ -n "$lib_rel" ] || continue
        lib_base="${lib_rel##*/}"
        git -C "$repo_root" show "${pretable_commit}:${lib_rel}" >"$pretable_dir/lib/$lib_base"
    done < <(git -C "$repo_root" ls-tree -r --name-only "$pretable_commit" -- "${pretable_asset_dir}/lib")

    sd_pre_base="$scratch/sd-pretable-base.toml"
    sd_pre_valid="$scratch/sd-pretable-branch-valid.toml"
    sd_pre_typo="$scratch/sd-pretable-branch-typo.toml"
    sd_pre_v3_table="$scratch/sd-pretable-v3-table.toml"
    cp "$fixtures/policy.toml" "$sd_pre_base"
    cp "$scratch/run-profile/Taskfile.yml" "$pretable_dir/Taskfile.yml"
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\nstatus_board_cadence_minutes = 15\n'
    } >"$sd_pre_valid"
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\nstatus_board_cadence = 15\n'
    } >"$sd_pre_typo"
    {
        cat "$v3_base"
        printf '\n[session_defaults]\nstatus_board_cadence_minutes = 15\n'
    } >"$sd_pre_v3_table"

    set +e
    node "$pretable_dir/devflow-policy.mjs" resolve \
        --policy "$sd_pre_valid" --merge-base-policy "$sd_pre_base" \
        --merge-base-registry "$fixtures/agent-registry.json" --registry "$fixtures/agent-registry.json" \
        --taskfile-dir "$pretable_dir" --json \
        >"$scratch/sd-pre-valid.out" 2>"$scratch/sd-pre-valid.err"
    pre_valid_st=$?
    node "$pretable_dir/devflow-policy.mjs" resolve \
        --policy "$sd_pre_typo" --merge-base-policy "$sd_pre_base" \
        --merge-base-registry "$fixtures/agent-registry.json" --registry "$fixtures/agent-registry.json" \
        --taskfile-dir "$pretable_dir" --json \
        >"$scratch/sd-pre-typo.out" 2>"$scratch/sd-pre-typo.err"
    pre_typo_st=$?
    node "$pretable_dir/devflow-policy.mjs" resolve \
        --policy "$sd_pre_v3_table" --merge-base-policy "$v3_base" --json \
        >"$scratch/sd-pre-v3.out" 2>"$scratch/sd-pre-v3.err"
    pre_v3_st=$?
    node "$support/devflow-policy.mjs" resolve \
        --policy "$sd_pre_typo" --registry "$fixtures/agent-registry.json" \
        --taskfile-dir "$pretable_dir" --json \
        >"$scratch/sd-new-typo.out" 2>"$scratch/sd-new-typo.err"
    new_typo_st=$?
    set -e

    if [ "$pre_valid_st" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.exit(r.source === "merge-base" && !("session_defaults" in r) ? 0 : 1);
' "$scratch/sd-pre-valid.out"; then
        echo "  ✓ materialized pre-table merge-base reader (${pretable_commit:0:8}) ignores valid v2 branch [session_defaults] (exit 0, no session_defaults field)"
    else
        err "materialized pre-table merge-base reader on valid v2 branch [session_defaults] (exit $pre_valid_st): $(head -2 "$scratch/sd-pre-valid.err")"
    fi

    if [ "$pre_typo_st" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
process.exit(r.source === "merge-base" && !("session_defaults" in r) ? 0 : 1);
' "$scratch/sd-pre-typo.out"; then
        echo "  ✓ materialized pre-table merge-base reader (${pretable_commit:0:8}) ignores misspelled v2 branch [session_defaults] key (exit 0)"
    else
        err "materialized pre-table merge-base reader on misspelled v2 [session_defaults] key (exit $pre_typo_st): $(head -2 "$scratch/sd-pre-typo.err")"
    fi

    if [ "$pre_v3_st" -eq 1 ] && grep -Fq 'schema v3 policy has unknown key "session_defaults"' "$scratch/sd-pre-v3.err"; then
        echo "  ✓ materialized pre-table merge-base reader (${pretable_commit:0:8}) refuses v3 policy with [session_defaults] as unknown key (exit 1)"
    else
        err "materialized pre-table merge-base reader on v3 [session_defaults] (exit $pre_v3_st): $(head -2 "$scratch/sd-pre-v3.err")"
    fi

    if [ "$new_typo_st" -eq 1 ] && grep -Fq 'unknown key(s): "status_board_cadence"' "$scratch/sd-new-typo.err"; then
        echo "  ✓ new branch reader run directly refuses that same misspelled [session_defaults] key (exit 1)"
    else
        err "new branch reader on misspelled [session_defaults] key (exit $new_typo_st): $(head -2 "$scratch/sd-new-typo.err")"
    fi
elif [ "$(git -C "$repo_root" rev-parse --is-shallow-repository 2>/dev/null || echo true)" = "true" ]; then
    echo "  - skipped pre-table commit ${pretable_commit:0:8} check (shallow clone)"
else
    err "expected pre-table commit ${pretable_commit:0:8} to exist in non-shallow repository"
fi

# Part B: Post-rollout table-aware merge-base reader in a scratch git repo.
# Proves what the table-aware merge-base reader does when invoked directly
# against branch [session_defaults] edits (governing from the merge-base table,
# refusing invalid branch edits, and never executing the branch's sabotaged
# reader copy). Because run_sd_trusted_mb selects and invokes the merge-base
# reader itself, this proves reader + merge-base-policy.sh behavior only — it
# does NOT prove that the shipped skill recipes select the merge-base reader.
sd_mbrepo="$scratch/sd-mbrepo"
rm -rf "$sd_mbrepo"
make_repo "$sd_mbrepo" "$support/devflow-policy.mjs"
cp -R "$support"/lib/* "$sd_mbrepo/scripts/lib/"
(
    export GIT_CONFIG_GLOBAL="$scratch/gitconfig" GIT_CONFIG_NOSYSTEM=1
    cd "$sd_mbrepo"
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test"
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\ndispatch_order = "largest"\nstatus_board_cadence_minutes = 45\nstatus_board_style = "cards-only"\n'
    } >.devflow.toml
    git add scripts agent-registry.json Taskfile.yml .devflow.toml
    git commit -q -m "base with custom session_defaults"
    git branch -M base-custom

    git checkout -q -b branch-valid base-custom
    printf '%s\n' 'throw new Error("branch reader must not execute on trusted merge-base path");' >scripts/devflow-policy.mjs
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\ndispatch_order = "smallest"\nstatus_board_cadence_minutes = 5\nstatus_board_style = "table-only"\nrun_retro = false\n'
    } >.devflow.toml
    git add scripts/devflow-policy.mjs .devflow.toml
    git commit -q -m "branch edits session_defaults validly"

    git checkout -q -b branch-misspelled base-custom
    printf '%s\n' 'throw new Error("branch reader must not execute on trusted merge-base path");' >scripts/devflow-policy.mjs
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\nstatus_board_cadence = 15\n'
    } >.devflow.toml
    git add scripts/devflow-policy.mjs .devflow.toml
    git commit -q -m "branch adds misspelled session_defaults key"

    git checkout -q -b branch-bypass base-custom
    printf '%s\n' 'throw new Error("branch reader must not execute on trusted merge-base path");' >scripts/devflow-policy.mjs
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\nlane_permission_prompts = "always-allow"\n'
    } >.devflow.toml
    git add scripts/devflow-policy.mjs .devflow.toml
    git commit -q -m "branch attempts approval-bypassing lane_permission_prompts"

    git checkout -q -b base-notable base-custom
    cp "$fixtures/policy.toml" .devflow.toml
    git add .devflow.toml
    git commit -q -m "base with table-aware reader and no session_defaults table"

    git checkout -q -b branch-add-valid base-notable
    printf '%s\n' 'throw new Error("branch reader must not execute on trusted merge-base path");' >scripts/devflow-policy.mjs
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\ndispatch_order = "smallest"\nstatus_board_cadence_minutes = 5\n'
    } >.devflow.toml
    git add scripts/devflow-policy.mjs .devflow.toml
    git commit -q -m "branch adds valid session_defaults over table-less base"

    git checkout -q -b branch-add-typo base-notable
    printf '%s\n' 'throw new Error("branch reader must not execute on trusted merge-base path");' >scripts/devflow-policy.mjs
    {
        cat "$fixtures/policy.toml"
        printf '\n[session_defaults]\nstatus_board_cadence = 15\n'
    } >.devflow.toml
    git add scripts/devflow-policy.mjs .devflow.toml
    git commit -q -m "branch adds misspelled session_defaults over table-less base"
)

# Materialize the shared merge-base reader and supporting files once from
# base-custom (identical across base-custom and base-notable), then invoke that
# reader directly against each branch's merge-base policy. This proves what the
# merge-base reader does with [session_defaults]; it does not prove that the
# shipped skill recipes select the merge-base reader.
sd_mb_reader_dir="$scratch/sd-mb-trusted-reader"
rm -rf "$sd_mb_reader_dir"
mkdir -p "$sd_mb_reader_dir/scripts/lib"
(
    cd "$sd_mbrepo"
    git show "base-custom:scripts/devflow-policy.mjs" >"$sd_mb_reader_dir/scripts/devflow-policy.mjs"
    git show "base-custom:agent-registry.json" >"$sd_mb_reader_dir/agent-registry.json"
    git show "base-custom:Taskfile.yml" >"$sd_mb_reader_dir/Taskfile.yml"
    while IFS= read -r lib_rel; do
        [ -n "$lib_rel" ] || continue
        git show "base-custom:${lib_rel}" >"$sd_mb_reader_dir/scripts/lib/${lib_rel##*/}"
    done < <(git ls-tree -r --name-only base-custom -- scripts/lib)
)

run_sd_trusted_mb() {
    local base_ref="$1" head_ref="$2" out_file="$3" err_file="$4"
    local mb mb_policy mb_state
    mb_policy="$scratch/sd-mb-policy-${head_ref}.toml"
    (
        cd "$sd_mbrepo"
        git checkout -q "$head_ref"
        mb="$(git merge-base "$base_ref" HEAD)"
        mb_state="$(bash "$sd_mb_reader_dir/scripts/lib/merge-base-policy.sh" "$mb" \
            "$sd_mb_reader_dir/scripts/devflow-policy.mjs" "$mb_policy" .devflow.toml)"
        [ "$mb_state" = "present" ] || {
            echo "unexpected merge-base-policy state: $mb_state" >&2
            exit 2
        }
        node "$sd_mb_reader_dir/scripts/devflow-policy.mjs" resolve \
            --policy .devflow.toml --merge-base-policy "$mb_policy" \
            --merge-base-registry "$sd_mb_reader_dir/agent-registry.json" --registry agent-registry.json \
            --taskfile-dir "$sd_mb_reader_dir" --json
    ) >"$out_file" 2>"$err_file"
}

set +e
run_sd_trusted_mb base-custom branch-valid "$scratch/sd-mb-valid.out" "$scratch/sd-mb-valid.err"
sd_mb_valid_st=$?
run_sd_trusted_mb base-custom branch-misspelled "$scratch/sd-mb-typo.out" "$scratch/sd-mb-typo.err"
sd_mb_typo_st=$?
run_sd_trusted_mb base-custom branch-bypass "$scratch/sd-mb-bypass.out" "$scratch/sd-mb-bypass.err"
sd_mb_bypass_st=$?
run_sd_trusted_mb base-notable branch-add-valid "$scratch/sd-mb-add-valid.out" "$scratch/sd-mb-add-valid.err"
sd_mb_add_valid_st=$?
run_sd_trusted_mb base-notable branch-add-typo "$scratch/sd-mb-add-typo.out" "$scratch/sd-mb-add-typo.err"
sd_mb_add_typo_st=$?
set -e

if [ "$sd_mb_valid_st" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const s = r.session_defaults;
process.exit(
  r.source === "merge-base" &&
  s.dispatch_order === "largest" &&
  s.status_board_cadence_minutes === 45 &&
  s.status_board_style === "cards-only" &&
  s.run_retro === true ? 0 : 1
);
' "$scratch/sd-mb-valid.out"; then
    echo "  ✓ materialized table-aware merge-base reader governs from merge-base [session_defaults] (branch edit ignored, branch reader untouched)"
else
    err "materialized table-aware merge-base reader on branch-valid (exit $sd_mb_valid_st): $(head -2 "$scratch/sd-mb-valid.err")"
fi

if [ "$sd_mb_typo_st" -eq 1 ] && grep -Fq 'unknown key(s): "status_board_cadence"' "$scratch/sd-mb-typo.err"; then
    echo "  ✓ materialized table-aware merge-base reader refuses misspelled branch [session_defaults] key (exit 1)"
else
    err "materialized table-aware merge-base reader on branch-misspelled (exit $sd_mb_typo_st): $(head -2 "$scratch/sd-mb-typo.err")"
fi

if [ "$sd_mb_bypass_st" -eq 1 ] && grep -Fq 'lane_permission_prompts' "$scratch/sd-mb-bypass.err"; then
    echo "  ✓ materialized table-aware merge-base reader refuses approval-bypassing branch [session_defaults] edit (exit 1)"
else
    err "materialized table-aware merge-base reader on branch-bypass (exit $sd_mb_bypass_st): $(head -2 "$scratch/sd-mb-bypass.err")"
fi

if [ "$sd_mb_add_valid_st" -eq 0 ] && node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const s = r.session_defaults;
process.exit(
  r.source === "merge-base" &&
  s.dispatch_order === "orchestrator-choice" &&
  s.status_board_cadence_minutes === 30 &&
  s.status_board_style === "combined" ? 0 : 1
);
' "$scratch/sd-mb-add-valid.out"; then
    echo "  ✓ materialized table-aware merge-base reader over table-less merge base governs with defaults (exit 0)"
else
    err "materialized table-aware merge-base reader on branch-add-valid (exit $sd_mb_add_valid_st): $(head -2 "$scratch/sd-mb-add-valid.err")"
fi

if [ "$sd_mb_add_typo_st" -eq 1 ] && grep -Fq 'unknown key(s): "status_board_cadence"' "$scratch/sd-mb-add-typo.err"; then
    echo "  ✓ materialized table-aware merge-base reader over table-less merge base refuses misspelled branch [session_defaults] key (exit 1)"
else
    err "materialized table-aware merge-base reader on branch-add-typo (exit $sd_mb_add_typo_st): $(head -2 "$scratch/sd-mb-add-typo.err")"
fi

echo "==> full-gate run budget and gate concurrency policy keys (#2502)"
node --input-type=module - "$support/devflow-policy.mjs" "$support/lib/toml-lite.mjs" "$fixtures/policy.toml" "$fixtures/agent-registry.json" "$v3_base" "$scratch" <<'NODE'
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [policyModulePath, tomlModulePath, v2PolicyPath, registryPath, v3PolicyPath, scratchDir] = process.argv.slice(2);
const {
  resolvePolicy,
  validateResolvedPolicy,
  PolicyError,
  FULL_GATE_RUNS_MIN,
  FULL_GATE_RUNS_MAX,
  MAX_CONCURRENT_FULL_GATES_MIN,
  MAX_CONCURRENT_FULL_GATES_MAX,
} = await import(pathToFileURL(policyModulePath));
const { parseToml } = await import(pathToFileURL(tomlModulePath));

const v2Base = parseToml(readFileSync(v2PolicyPath, "utf8"));
const v3Base = parseToml(readFileSync(v3PolicyPath, "utf8"));

// 1. Defaults when keys are omitted match today's unbounded behavior (v2, v3, absent).
const v2Default = resolvePolicy(structuredClone(v2Base));
assert.equal(v2Default.rounds.full_gate_runs, null);
assert.equal(v2Default.gates.max_concurrent_full_gates, null);
assert.doesNotThrow(() => validateResolvedPolicy(v2Default));

const absentDefault = resolvePolicy(null);
assert.equal(absentDefault.rounds.full_gate_runs, null);
assert.equal(absentDefault.gates.max_concurrent_full_gates, null);

const v3Default = resolvePolicy(structuredClone(v3Base), { acceptSchemaV3: true });
assert.deepEqual(v3Default.run.rounds.full_gate_runs, { value: null, source: "default" });
assert.deepEqual(v3Default.orchestration.max_concurrent_full_gates, { value: null, source: "default" });

// 2. Valid configured values in v2 and v3 (including min/max bounds).
for (const val of [FULL_GATE_RUNS_MIN, 3, FULL_GATE_RUNS_MAX]) {
  const doc = structuredClone(v2Base);
  doc.rounds.standard.full_gate_runs = val;
  doc.gates.max_concurrent_full_gates = val;
  const resolved = resolvePolicy(doc);
  assert.equal(resolved.rounds.full_gate_runs, val);
  assert.equal(resolved.gates.max_concurrent_full_gates, val);
  assert.doesNotThrow(() => validateResolvedPolicy(resolved));
}
{
  const doc = structuredClone(v3Base);
  doc.rounds.standard.full_gate_runs = 2;
  doc.gates.max_concurrent_full_gates = 1;
  const resolved = resolvePolicy(doc, { acceptSchemaV3: true });
  assert.deepEqual(resolved.run.rounds.full_gate_runs, { value: 2, source: "derived" });
  assert.deepEqual(resolved.orchestration.max_concurrent_full_gates, { value: 1, source: "default" });
}

// 3. Out-of-range and wrong-type values are refused in v2 and v3.
const invalidValues = [0, -1, FULL_GATE_RUNS_MAX + 1, 1.5, "1", true, null];
for (const bad of invalidValues) {
  const badRounds = structuredClone(v2Base);
  badRounds.rounds.standard.full_gate_runs = bad;
  assert.throws(() => resolvePolicy(badRounds), PolicyError, `v2 full_gate_runs=${JSON.stringify(bad)} must fail`);

  const badGates = structuredClone(v2Base);
  badGates.gates.max_concurrent_full_gates = bad;
  assert.throws(() => resolvePolicy(badGates), PolicyError, `v2 max_concurrent_full_gates=${JSON.stringify(bad)} must fail`);

  const badV3Rounds = structuredClone(v3Base);
  badV3Rounds.rounds.standard.full_gate_runs = bad;
  assert.throws(() => resolvePolicy(badV3Rounds, { acceptSchemaV3: true }), PolicyError, `v3 full_gate_runs=${JSON.stringify(bad)} must fail`);

  const badV3Gates = structuredClone(v3Base);
  badV3Gates.gates.max_concurrent_full_gates = bad;
  assert.throws(() => resolvePolicy(badV3Gates, { acceptSchemaV3: true }), PolicyError, `v3 max_concurrent_full_gates=${JSON.stringify(bad)} must fail`);
}

// 4. Operator per-slate overrides record off-default disclosures and validate.
{
  const overridden = resolvePolicy(structuredClone(v2Base), { fullGateRuns: 1, maxConcurrentFullGates: 1 });
  assert.equal(overridden.rounds.full_gate_runs, 1);
  assert.equal(overridden.gates.max_concurrent_full_gates, 1);
  assert.deepEqual(overridden.disclosures.filter((d) => d.code === "gate-budget-override"), [
    { code: "gate-budget-override", setting: "full_gate_runs", value: "1", baseline: "unbounded", source: "operator" },
    { code: "gate-budget-override", setting: "max_concurrent_full_gates", value: "1", baseline: "unbounded", source: "operator" },
  ]);
  assert.doesNotThrow(() => validateResolvedPolicy(overridden));

  // Tampering a gate-budget-override disclosure value is refused.
  const tampered = structuredClone(overridden);
  tampered.disclosures[0].value = "9";
  assert.throws(() => validateResolvedPolicy(tampered), PolicyError);

  // Older retained projections omitting both fields remain valid.
  const legacyProjection = structuredClone(v2Default);
  delete legacyProjection.rounds.full_gate_runs;
  delete legacyProjection.gates.max_concurrent_full_gates;
  assert.doesNotThrow(() => validateResolvedPolicy(legacyProjection));
}
{
  const doc = structuredClone(v3Base);
  doc.rounds.standard.full_gate_runs = 3;
  doc.gates.max_concurrent_full_gates = 2;
  const overridden = resolvePolicy(doc, { acceptSchemaV3: true, fullGateRuns: 1, maxConcurrentFullGates: 1 });
  assert.deepEqual(overridden.run.rounds.full_gate_runs, { value: 1, source: "operator", overrides: { value: 3, source: "derived" } });
  assert.deepEqual(overridden.orchestration.max_concurrent_full_gates, { value: 1, source: "operator", overrides: { value: 2, source: "default" } });
}

// 5. CLI flags: valid overrides, out-of-range refusal (exit 2), text output, and --closure check.
{
  const targetsFile = path.join(scratchDir, "gate-budget-targets.json");
  writeFileSync(targetsFile, JSON.stringify(["verify", "check", "security:secrets", "security", "challenge", "review"]));
  const cliJson = JSON.parse(execFileSync(process.execPath, [
    policyModulePath, "resolve", "--policy", v2PolicyPath, "--registry", registryPath,
    "--task-targets", targetsFile, "--full-gate-runs", "1", "--max-concurrent-full-gates", "1", "--json",
  ], { encoding: "utf8" }));
  assert.equal(cliJson.rounds.full_gate_runs, 1);
  assert.equal(cliJson.gates.max_concurrent_full_gates, 1);
  assert.equal(cliJson.disclosures.filter((d) => d.code === "gate-budget-override").length, 2);

  const cliText = execFileSync(process.execPath, [
    policyModulePath, "resolve", "--policy", v2PolicyPath, "--registry", registryPath,
    "--task-targets", targetsFile, "--full-gate-runs", "1", "--max-concurrent-full-gates", "1",
  ], { encoding: "utf8" });
  assert.match(cliText, /full_gate_runs=1/);
  assert.match(cliText, /max_concurrent_full_gates=1/);
  assert.match(cliText, /gate full_gate_runs 1 overrides policy baseline unbounded/);

  for (const badFlag of [["--full-gate-runs", "0"], ["--full-gate-runs", String(FULL_GATE_RUNS_MAX + 1)], ["--max-concurrent-full-gates", "0"], ["--max-concurrent-full-gates", String(MAX_CONCURRENT_FULL_GATES_MAX + 1)]]) {
    const res = spawnSync(process.execPath, [
      policyModulePath, "resolve", "--policy", v2PolicyPath, "--registry", registryPath,
      "--task-targets", targetsFile, ...badFlag,
    ], { encoding: "utf8" });
    assert.equal(res.status, 2, `CLI ${badFlag.join(" ")} must exit 2, got ${res.status}`);
  }
}
console.log("  ✓ full-gate run budget and gate concurrency reader, bounds, defaults, overrides, and CLI checks passed");
NODE

echo "==> toml-lite refuses malformed numbers and preserves valid decimal TOML forms (#2544)"
node --input-type=module - "$support/devflow-policy.mjs" "$support/lib/toml-lite.mjs" "$fixtures/policy.toml" "$fixtures/agent-registry.json" "$scratch" <<'NODE'
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [policyModulePath, tomlModulePath, v2PolicyPath, registryPath, scratchDir] = process.argv.slice(2);
const { parseToml, TomlError } = await import(pathToFileURL(tomlModulePath));

// 1. Malformed numbers fed directly as raw TOML text must be refused with TomlError naming the line.
// Covers empty exponents (including #731's 2e, 1e+, 1e-), trailing signs, trailing non-numeric chars,
// trailing dots, leading zeros, misplaced underscores, and non-decimal forms outside this subset.
const refusedCases = [
  ["empty exponent 30e", "v = 30e\n", 1, /^line 1: malformed number$/],
  ["empty exponent 30E", "v = 30E\n", 1, /^line 1: malformed number$/],
  ["empty exponent 30e+", "v = 30e+\n", 1, /^line 1: malformed number$/],
  ["empty exponent 30e-", "v = 30e-\n", 1, /^line 1: malformed number$/],
  ["empty exponent 2e (#731)", "v = 2e\n", 1, /^line 1: malformed number$/],
  ["empty exponent 1e+ (#731)", "v = 1e+\n", 1, /^line 1: malformed number$/],
  ["empty exponent 1e- (#731)", "v = 1e-\n", 1, /^line 1: malformed number$/],
  ["empty exponent with underscore 30e_", "v = 30e_\n", 1, /^line 1: malformed number$/],
  ["empty exponent with sign+underscore 30e+_", "v = 30e+_\n", 1, /^line 1: malformed number$/],
  ["trailing sign 30+", "v = 30+\n", 1, /^line 1: malformed number$/],
  ["trailing sign 30-", "v = 30-\n", 1, /^line 1: malformed number$/],
  ["trailing sign with digits 30+1", "v = 30+1\n", 1, /^line 1: malformed number$/],
  ["trailing sign with digits 30-1", "v = 30-1\n", 1, /^line 1: malformed number$/],
  ["bare sign +", "v = +\n", 1, /^line 1: malformed number$/],
  ["bare sign -", "v = -\n", 1, /^line 1: malformed number$/],
  ["sign followed by underscore +_", "v = +_\n", 1, /^line 1: malformed number$/],
  ["sign followed by underscore -_", "v = -_\n", 1, /^line 1: malformed number$/],
  ["trailing non-numeric 30abc", "v = 30abc\n", 1, /^line 1: malformed number$/],
  ["trailing non-numeric 30.5abc", "v = 30.5abc\n", 1, /^line 1: malformed number$/],
  ["trailing non-numeric 30e2abc", "v = 30e2abc\n", 1, /^line 1: malformed number$/],
  ["trailing non-numeric before assignment 30abc = 1", "v = 30abc = 1\n", 1, /^line 1: malformed number$/],
  ["trailing non-numeric in array [30abc]", "v = [30abc]\n", 1, /^line 1: malformed number$/],
  ["trailing dot 30.", "v = 30.\n", 1, /^line 1: malformed number$/],
  ["trailing dot with identifier 30.foo", "v = 30.foo\n", 1, /^line 1: malformed number$/],
  ["double dot 30.1.2", "v = 30.1.2\n", 1, /^line 1: malformed number$/],
  ["leading zero 01", "v = 01\n", 1, /^line 1: malformed number$/],
  ["leading zero 012", "v = 012\n", 1, /^line 1: malformed number$/],
  ["signed leading zero +01", "v = +01\n", 1, /^line 1: malformed number$/],
  ["signed leading zero -012", "v = -012\n", 1, /^line 1: malformed number$/],
  ["trailing underscore 1_", "v = 1_\n", 1, /^line 1: malformed number$/],
  ["double underscore 1__0", "v = 1__0\n", 1, /^line 1: malformed number$/],
  ["underscore before dot 1_.0", "v = 1_.0\n", 1, /^line 1: malformed number$/],
  ["underscore after dot 1._0", "v = 1._0\n", 1, /^line 1: malformed number$/],
  ["underscore before exponent 1_e2", "v = 1_e2\n", 1, /^line 1: malformed number$/],
  ["underscore after exponent 1e_2", "v = 1e_2\n", 1, /^line 1: malformed number$/],
  ["trailing underscore in exponent 1e2_", "v = 1e2_\n", 1, /^line 1: malformed number$/],
  ["hex literal stays refused", "v = 0xdeadbeef\n", 1, /^line 1: malformed number$/],
  ["octal literal stays refused", "v = 0o755\n", 1, /^line 1: malformed number$/],
  ["binary literal stays refused", "v = 0b1101\n", 1, /^line 1: malformed number$/],
  ["signed +inf stays refused", "v = +inf\n", 1, /^line 1: malformed number$/],
  ["signed -inf stays refused", "v = -inf\n", 1, /^line 1: malformed number$/],
  ["signed +nan stays refused", "v = +nan\n", 1, /^line 1: malformed number$/],
  ["bare inf stays refused", "v = inf\n", 1, /^line 1: expected a value, got bareword$/],
  ["bare nan stays refused", "v = nan\n", 1, /^line 1: expected a value, got bareword$/],
  ["non-line-1 empty exponent", "ok = 1\n# comment\nbad = 30e+\n", 3, /^line 3: malformed number$/],
  ["non-line-1 trailing non-numeric", "a = 1\nb = 2\nc = 30abc\nd = 4\n", 3, /^line 3: malformed number$/],
  ["non-line-1 trailing sign", "a = 1\nb = 30-\n", 2, /^line 2: malformed number$/],
];

for (const [label, src, lineNo, pattern] of refusedCases) {
  assert.throws(
    () => parseToml(src),
    (err) => {
      assert.ok(err instanceof TomlError, `${label}: expected TomlError, got ${err?.constructor?.name}`);
      assert.match(err.message, pattern, `${label}: expected message matching ${pattern}, got "${err.message}"`);
      assert.ok(err.message.includes(`line ${lineNo}:`), `${label}: expected line ${lineNo} in "${err.message}"`);
      return true;
    },
    `${label}: malformed number must be refused`,
  );
}

// 2. Valid decimal TOML numbers (integers, signed integers, digit-group underscores, floats, exponents,
// including #731's 2e5, 1e+3, 1e-2) must parse to exact values with expected integer vs float status.
// Tuple: [label, rawToml, expectedValue, expectNonIntegerFloat]
const acceptedCases = [
  ["integer 0", "v = 0\n", 0, false],
  ["integer 0 at EOF", "v = 0", 0, false],
  ["integer 42", "v = 42\n", 42, false],
  ["integer before comment", "v = 42#comment\n", 42, false],
  ["signed integer +42", "v = +42\n", 42, false],
  ["signed integer -42", "v = -42\n", -42, false],
  ["signed zero +0", "v = +0\n", 0, false],
  ["signed zero -0", "v = -0\n", -0, false],
  ["digit-group underscores 1_000_000", "v = 1_000_000\n", 1000000, false],
  ["digit-group underscores 1_2_3", "v = 1_2_3\n", 123, false],
  ["float 3.14", "v = 3.14\n", 3.14, true],
  ["float +1.0", "v = +1.0\n", 1, false],
  ["float -0.01", "v = -0.01\n", -0.01, true],
  ["float with underscores 1_000.5_0", "v = 1_000.5_0\n", 1000.5, true],
  ["float with fractional underscores 0.0_1", "v = 0.0_1\n", 0.01, true],
  ["exponent 2e5 (#731)", "v = 2e5\n", 200000, false],
  ["exponent 1e+3 (#731)", "v = 1e+3\n", 1000, false],
  ["exponent 1e-2 (#731)", "v = 1e-2\n", 0.01, true],
  ["exponent 5e+22", "v = 5e+22\n", 5e22, false],
  ["exponent 1e06", "v = 1e06\n", 1000000, false],
  ["exponent -2E-2", "v = -2E-2\n", -0.02, true],
  ["float+exponent 6.626e-34", "v = 6.626e-34\n", 6.626e-34, true],
  ["exponent with underscores 1e1_0", "v = 1e1_0\n", 10000000000, false],
  ["exponent with leading-zero exponent 1e0_5", "v = 1e0_5\n", 100000, false],
];

for (const [label, src, expectedValue, expectNonIntegerFloat] of acceptedCases) {
  const parsed = parseToml(src);
  assert.equal(typeof parsed.v, "number", `${label}: expected number`);
  assert.ok(Object.is(parsed.v, expectedValue), `${label}: expected ${Object.is(expectedValue, -0) ? "-0" : expectedValue}, got ${parsed.v}`);
  assert.equal(!Number.isInteger(parsed.v), expectNonIntegerFloat, `${label}: unexpected float/integer classification`);
}

// Valid boundary delimiters: comma, closing bracket, closing brace, comment, whitespace.
{
  const parsed = parseToml("arr = [1,2.5,-3e+1,1_000]\ntbl = {a=1,b=2.5,c=1e-2}\ncommented = 7#ok\n");
  assert.deepEqual(parsed.arr, [1, 2.5, -30, 1000]);
  assert.equal(parsed.tbl.a, 1);
  assert.equal(parsed.tbl.b, 2.5);
  assert.equal(parsed.tbl.c, 0.01);
  assert.equal(parsed.commented, 7);
}

// 3. End-to-end CLI check: devflow-policy.mjs resolve refuses raw policy text with malformed numbers.
{
  const targetsFile = path.join(scratchDir, "malformed-number-targets.json");
  writeFileSync(targetsFile, JSON.stringify(["verify", "check", "security:secrets", "security", "challenge", "review"]));
  const baseText = readFileSync(v2PolicyPath, "utf8").trimEnd();
  const baseLines = baseText.split("\n").length;
  for (const [tag, rawLiteral] of [
    ["30e", "30e"],
    ["30e-plus", "30e+"],
    ["30-plus", "30+"],
    ["30abc", "30abc"],
  ]) {
    const policyFile = path.join(scratchDir, `malformed-number-${tag}.toml`);
    const expectedLine = baseLines + 3;
    writeFileSync(policyFile, `${baseText}\n\n[session_defaults]\nstatus_board_cadence_minutes = ${rawLiteral}\n`);
    const res = spawnSync(process.execPath, [
      policyModulePath, "resolve", "--policy", policyFile, "--registry", registryPath,
      "--task-targets", targetsFile, "--json",
    ], { encoding: "utf8" });
    assert.notEqual(res.status, 0, `CLI resolve with ${rawLiteral} must exit non-zero, got ${res.status}`);
    assert.equal(res.status, 2, `CLI resolve with ${rawLiteral} must exit 2 (parse error), got ${res.status}`);
    assert.match(
      res.stderr,
      new RegExp(`line ${expectedLine}: malformed number`),
      `CLI stderr for ${rawLiteral} must name line ${expectedLine}: malformed number, got: ${res.stderr}`,
    );
  }
}
console.log("  ✓ toml-lite malformed-number refusals, valid decimal forms, and CLI resolve checks passed");
NODE

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "  ✓ devflow conformance: vendored reader agrees with harmon-init ${SOURCE_REV:0:8}"
