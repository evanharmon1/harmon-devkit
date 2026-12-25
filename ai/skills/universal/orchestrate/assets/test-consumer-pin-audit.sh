#!/usr/bin/env bash
# ai/skills/universal/orchestrate/assets/test-consumer-pin-audit.sh — behavioral tests for the Dev flow v2 consumer
# pin contract (harmon-devkit#604, openspec/changes/dev-flow-v2 task 5.1):
#
#   * ai/skills/universal/orchestrate/assets/consumer-pin-audit.sh — does a repository's vendored-skill pin
#     agree with its .devflow.toml shape, and does it refuse both directions
#     of skew with the right instruction?
#   * ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs — is a non-version-2 policy refused with ONE
#     actionable message naming `copier update` and the harmon-init release
#     that ships the version-2 template, and does a version-2 policy resolve?
#
# Fully hermetic and offline: builds throwaway consumer repositories in temp
# dirs from the shape fixtures already in ai/schemas/fixtures/exit/, so no
# case depends on this repository's own (still legacy) .devflow.toml or on its
# .claude/skills symlinks. Run via `task test:consumer-pin-audit`.
set -euo pipefail

repo="$(git rev-parse --show-toplevel)"
AUDIT="$repo/ai/skills/universal/orchestrate/assets/consumer-pin-audit.sh"
READER="$repo/ai/skills/universal/dev-flow-support/assets/devflow-policy.mjs"
FIX="$repo/ai/schemas/fixtures/exit"

LEGACY_POLICY="$FIX/shape-refusal-legacy/policy.toml"
V1_POLICY="$FIX/shape-refusal-v1/policy.toml"
MIXED_POLICY="$FIX/shape-refusal-mixed/policy.toml"
V2_POLICY="$FIX/single-round-clean-converge/policy.toml"

for f in "$AUDIT" "$READER" "$LEGACY_POLICY" "$V1_POLICY" "$MIXED_POLICY" "$V2_POLICY"; do
    [ -e "$f" ] || {
        echo "test-consumer-pin-audit: missing required input: $f" >&2
        exit 1
    }
done

# The release name is the reader's own exported constant, not a second copy:
# when it is bumped there, these assertions follow rather than going stale in a
# way that only shows up as a confusing test failure.
# Hand the path through the environment, not argv: the reader's own
# is-main guard compares `process.argv[1]` to its own file, so passing it
# there would make this import run the CLI instead of loading the module.
V2_RELEASE="$(READER_PATH="$READER" node -e \
    'import(process.env.READER_PATH).then((m) => process.stdout.write(m.V2_TEMPLATE_RELEASE))')"
[ -n "$V2_RELEASE" ] || {
    echo "test-consumer-pin-audit: the reader exports no V2_TEMPLATE_RELEASE" >&2
    exit 1
}

# The pin-lag boundary comes from the script under test, so bumping the
# release constant there needs no edit here.
V2_BOUNDARY="$(sed -n 's/^V2_SKILLS_FIRST_RELEASE="\(.*\)"$/\1/p' "$AUDIT")"
[ -n "$V2_BOUNDARY" ] || {
    echo "test-consumer-pin-audit: could not read V2_SKILLS_FIRST_RELEASE from $AUDIT" >&2
    exit 1
}

TMPROOT="$(mktemp -d)"
trap 'rm -rf "$TMPROOT"' EXIT

pass=0
fail=0
# Both reporters end with an explicit `return 0`: without it the function's
# status is the last command's, so a closed or full stdout under `task` would
# report a PASSING assertion as a failure (#828).
ok() {
    pass=$((pass + 1))
    echo "  ✓ $*" || true
    return 0
}
bad() {
    fail=$((fail + 1))
    echo "  ✗ $*" >&2 || true
    return 0
}

# run_audit DIR [EXTRA...] — run the audit, capturing stdout+stderr in
# $out and the exit status in $status. Never let `set -e` kill the run: a
# non-zero exit is the thing under test.
out=""
status=0
run_audit() {
    local dir="$1"
    shift
    set +e
    out="$("$AUDIT" --repo-root "$dir" "$@" 2>&1)"
    status=$?
    set -e
}

# expect_status DESC WANT — assert the last run's exit status.
expect_status() {
    if [ "$status" -eq "$2" ]; then
        ok "$1 (exit $2)"
    else
        bad "$1 (expected exit $2, got $status)"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

# expect_says DESC NEEDLE — assert the last run's output contains NEEDLE. A
# refusal that fires for an unrelated reason is a passing test proving nothing.
expect_says() {
    if printf '%s' "$out" | grep -F -- "$2" >/dev/null; then
        ok "$1"
    else
        bad "$1 (output does not contain '$2')"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

expect_not_says() {
    if printf '%s' "$out" | grep -F -- "$2" >/dev/null; then
        bad "$1 (output unexpectedly contains '$2')"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    else
        ok "$1"
    fi
}

# make_consumer NAME POLICY_SRC PIN SKILL_SPEC... — build a throwaway consumer
# repository. POLICY_SRC is a fixture path, or `none` for no .devflow.toml at
# all. Each SKILL_SPEC is `<name>:v<N>` (vendored with an older, one-version
# contract declaring `policy_schema_version` N — `v2` is a pre-v3 pin, `v4` a
# FUTURE schema version), `<name>:set` (the current contract, declaring
# `policy_schema_versions` [2, 3]), `<name>:pre`
# (vendored WITHOUT one — a pre-Dev-flow-v2 skill), or
# `<name>:local` (present in dest but NOT on the provenance `# managed:`
# line, i.e. a local skill the sync never vendored). Prints the repo root.
make_consumer() {
    local name="$1" policy_src="$2" pin="$3"
    shift 3
    local root="$TMPROOT/$name"
    local dest="$root/.claude/skills"
    mkdir -p "$dest"
    cat >"$root/.skills-sync.yaml" <<YAML
source:
  repo: https://github.com/evanharmon1/harmon-devkit.git
  ref: $pin
categories: [universal]
dest: .claude/skills
YAML
    [ "$policy_src" = none ] || cp "$policy_src" "$root/.devflow.toml"

    local managed="" spec skill kind
    for spec in "$@"; do
        skill="${spec%%:*}"
        kind="${spec##*:}"
        mkdir -p "$dest/$skill"
        printf -- '---\nname: %s\ndescription: fixture\n---\n' "$skill" >"$dest/$skill/SKILL.md"
        case "$kind" in
        v[0-9])
            mkdir -p "$dest/$skill/assets"
            printf '{"skill":"%s","policy_schema_version":%s}\n' \
                "$skill" "${kind#v}" >"$dest/$skill/assets/policy-contract.json"
            ;;
        set)
            mkdir -p "$dest/$skill/assets"
            printf '{"skill":"%s","policy_schema_versions":[2,3]}\n' \
                "$skill" >"$dest/$skill/assets/policy-contract.json"
            ;;
        esac
        if [ "$kind" != local ]; then
            managed="${managed:+$managed, }$skill"
        fi
    done
    {
        echo "# VENDORED from harmon-devkit — DO NOT EDIT the managed skills here."
        echo "# source: https://github.com/evanharmon1/harmon-devkit.git"
        echo "# ref: $pin (deadbeefdeadbeefdeadbeefdeadbeefdeadbeef)"
        echo "# path: ai/skills"
        echo "# categories: universal"
        echo "# managed:${managed:+ $managed}"
    } >"$dest/.SKILLS_PROVENANCE"
    printf '%s' "$root"
}

# sed_inplace SCRIPT FILE — apply a sed SCRIPT to FILE in place via a temp
# file in the same directory. BSD sed (macOS) requires an explicit -i backup
# extension where GNU sed does not, so plain `sed -i` is not portable here.
sed_inplace() {
    local tmp
    tmp="$(mktemp "$2.XXXXXX")"
    sed "$1" "$2" >"$tmp" && mv "$tmp" "$2"
}

echo "== consumer-pin-audit: both halves still pre-v2 =="
c="$(make_consumer both-pre "$LEGACY_POLICY" v0.34.1 gauntlet:pre shepherd:pre)"
run_audit "$c"
expect_status "a pre-v2 pin over a legacy policy is the expected in-transition state" 0
expect_says "it says neither half has migrated" "neither half has migrated"
expect_says "it names the pin it read" "v0.34.1"

echo
echo "== consumer-pin-audit: v2 skills over an unmigrated policy =="
# `mixed` is deliberately NOT in this loop: it is indeterminate (exit 2), not
# an incompatible pin (exit 1), and has its own case below. A legacy or v1
# policy is a coherent older shape the operator can migrate; a mixed one is two
# shapes at once and the delta spec requires rejecting rather than resolving it.
for shape in legacy v1; do
    case "$shape" in
    legacy) src="$LEGACY_POLICY" ;;
    v1) src="$V1_POLICY" ;;
    esac
    c="$(make_consumer "v2-over-$shape" "$src" v0.41.0 review:v2 integrate:v2 kickoff:pre)"
    run_audit "$c"
    expect_status "a $shape policy under version-2 skills is refused" 1
    expect_says "the $shape refusal names copier update" "copier update"
    expect_says "the $shape refusal names the harmon-init release" "$V2_RELEASE"
    expect_says "the $shape refusal identifies the detected shape" "detected shape: $shape"
    expect_says "the $shape refusal says to hold the pin, not advance it" \
        "pinned to the last pre-v2 skills release"
    expect_says "the $shape refusal reports the policy as declaring no version" \
        "declaring schema_version 0"
done

echo
echo "== consumer-pin-audit: version-2 skills over a version-2 policy =="
c="$(make_consumer v2-over-v2 "$V2_POLICY" v0.41.0 review:v2 integrate:v2)"
run_audit "$c"
expect_status "a version-2 policy under version-2 skills is compatible" 0
expect_says "it names the requiring skills" "integrate,review"
expect_not_says "a compatible run does not tell anyone to run copier update" "copier update"

echo
echo "== consumer-pin-audit: migrated policy still on a pre-v2 pin =="
# The fixture is the REAL pre-v2 world: v0.39.0 shipped `gauntlet` and
# `shepherd` and no v2 stage skill at all (`git ls-tree --name-only v0.39.0
# ai/skills/universal/`). Review round 4, confirmed: the previous fixture used
# `integrate`/`orchestrator` at a pre-v2 pin — names that existed at no pre-v2
# tag — so it passed while the only pin that exists in the world returned
# `no-policy-consumer` exit 0 and told the operator nothing needed to change.
c="$(make_consumer pin-lag "$V2_POLICY" v0.39.0 gauntlet:pre shepherd:pre)"
run_audit "$c"
expect_status "a migrated policy on the real last pre-v2 pin is pin lag, not a pass" 3
expect_says "pin lag names the release boundary it compared against" "$V2_BOUNDARY"
expect_says "pin lag says to advance source.ref" "advance source.ref"
expect_says "pin lag says to re-sync" "task sync:skills"
expect_not_says "pin lag does not tell anyone to migrate an already-migrated policy" "copier update"

echo
echo "== consumer-pin-audit: version-2 skills with no policy file at all =="
c="$(make_consumer no-policy none v0.41.0 review:v2)"
run_audit "$c"
expect_status "version-2 skills with no .devflow.toml is refused, not passed" 1
expect_says "the missing-policy refusal names copier update" "copier update"

echo
echo "== consumer-pin-audit: a local skill never counts as vendored =="
# The local skill carries a version-2 contract but is absent from `# managed:`.
# Counting it would make an unadvanced pin look migrated and hide the skew —
# and it is exactly the shape harmon-devkit's own .claude/skills symlinks take.
c="$(make_consumer local-not-vendored "$LEGACY_POLICY" v0.34.1 gauntlet:pre my-local:local)"
mkdir -p "$c/.claude/skills/my-local/assets"
printf '{"skill":"my-local","policy_schema_version":2}\n' \
    >"$c/.claude/skills/my-local/assets/policy-contract.json"
run_audit "$c"
expect_status "an unmanaged local skill's contract does not create a requirement" 0
expect_says "the unmanaged skill is not listed as requiring anything" "requiring skills: none"

echo
echo "== consumer-pin-audit: provenance outranks an edited manifest =="
c="$(make_consumer prov-wins "$LEGACY_POLICY" v0.34.1 gauntlet:pre)"
sed_inplace 's/ref: v0.34.1/ref: v9.9.9/' "$c/.skills-sync.yaml"
run_audit "$c" --json
expect_status "an edited-but-unsynced manifest still audits the vendored ref" 0
if printf '%s' "$out" | jq -e '.pin == "v0.34.1" and .pin_source == "provenance" and .manifest_ref == "v9.9.9"' >/dev/null 2>&1; then
    ok "the audit reports the provenance ref as the pin and the manifest ref alongside it"
else
    bad "the audit did not prefer the provenance ref over the manifest ref"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

echo
echo "== consumer-pin-audit: nothing vendered at all =="
c="$(make_consumer never-synced "$V2_POLICY" v0.41.0)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "a checkout that never ran the sync is reported, not judged" 0
expect_says "it says nothing was vendored" "no skills are vendored here"

echo
echo "== consumer-pin-audit: indeterminate inputs are never a pass =="
c="$(make_consumer no-manifest "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.skills-sync.yaml"
run_audit "$c"
expect_status "a missing manifest is a usage error" 2
expect_says "the missing-manifest error names the manifest" "not found"

c="$(make_consumer bad-policy "$LEGACY_POLICY" v0.41.0 review:v2)"
printf 'this is [not valid = toml\n' >"$c/.devflow.toml"
run_audit "$c"
expect_status "an unparseable policy is indeterminate, never a pass" 2
expect_says "the unparseable-policy error says the policy could not be read" "could not be read or parsed"

echo
echo "== consumer-pin-audit: --json exit_code matches the process exit =="
c="$(make_consumer json-code "$LEGACY_POLICY" v0.41.0 review:v2)"
run_audit "$c" --json
if printf '%s' "$out" | jq -e --argjson want "$status" '.exit_code == $want and .status == "incompatible"' >/dev/null 2>&1; then
    ok "--json reports the same exit code the process returned"
else
    bad "--json exit_code did not match the process exit ($status)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

echo
echo "== consumer-pin-audit: the required version is compared, not assumed =="
# Challenge round 1: `satisfied` was set from `shape = v2` alone, so a skill
# declaring a FUTURE schema version was reported satisfied by a v2 policy.
c="$(make_consumer future-version "$V2_POLICY" v9.0.0 review:v4)"
run_audit "$c"
expect_status "a version-2 policy does not satisfy a skill declaring version 4" 1
expect_says "the refusal names the version actually required" "require schema_version 4"
expect_says "the refusal names the version the policy declares" "declaring schema_version 2"
run_audit "$c" --json
if printf '%s' "$out" | jq -e '.policy_schema_version == 2 and .required_policy_schema_version == 4 and .required_policy_schema_versions == [4] and .status == "incompatible"' >/dev/null 2>&1; then
    ok "--json reports both versions separately"
else
    bad "--json did not report the policy and required versions separately"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

echo
echo "== consumer-pin-audit: an interrupted sync is not a never-vendored checkout =="
# Challenge round 2, confirmed against sync-skills.sh's write order: it does
# `rm -f "$prov"` before its `cp -R` loop and rewrites the stamp last, so
# vendored v2 skills can sit on disk with no provenance — reported `not-vendored`
# exit 0 over a legacy policy, the exact fail-open this audit exists to catch.
c="$(make_consumer interrupted-sync "$LEGACY_POLICY" v0.41.0 review:v2 integrate:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "vendored policy-consuming skills with no stamp are indeterminate" 2
expect_says "the interrupted-sync error says the stamp is written last" "rewrites it last"
expect_says "the interrupted-sync error names the skills it found" "review"

# The counterpart that must NOT trip: local skills carry no policy contract,
# and a checkout that simply never ran the sync is a clean exit 0.
c="$(make_consumer local-only-no-stamp "$LEGACY_POLICY" v0.34.1 my-local:pre other-local:pre)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "local skills carrying no contract are not an interrupted sync" 0
expect_says "it is still reported as never vendored" "no skills are vendored here"

# Nor a source checkout whose skill entries are SYMLINKS (harmon-devkit's own
# .claude/skills shape): `cp -R` makes real directories, a symlink never.
c="$(make_consumer symlinked-source "$LEGACY_POLICY" v0.41.0)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
mkdir -p "$c/src/integrate/assets"
printf -- '---\nname: integrate\ndescription: fixture\n---\n' >"$c/src/integrate/SKILL.md"
printf '{"skill":"integrate","policy_schema_version":2}\n' >"$c/src/integrate/assets/policy-contract.json"
ln -s ../../src/integrate "$c/.claude/skills/integrate"
run_audit "$c"
expect_status "a symlinked source tree is not an interrupted sync" 0
expect_says "the symlinked source is reported as never vendored" "no skills are vendored here"

echo
echo "== consumer-pin-audit: a contract-free vendored subset is not pin lag =="
# Challenge round 2, confirmed: a manifest vendoring only categories with no
# policy-consuming skill returned pin-lag forever over a migrated policy,
# telling the operator to advance and re-sync when that could never help.
# At or past the boundary with still no contract, the consumer genuinely
# vendors no policy-consuming skill and advancing the pin cannot help.
c="$(make_consumer no-policy-consumer "$V2_POLICY" v9.0.0 some-frontend-skill:pre another:pre)"
run_audit "$c"
expect_status "a pin past the boundary with no contract is not pin lag" 0
expect_says "it says advancing the pin would not add a contract" "advancing the pin would not add one"
expect_not_says "it does not tell anyone to re-sync pointlessly" "task sync:skills"

# Below the boundary it is pin lag whatever the old skills were CALLED — the
# rule is the release boundary, not a table of retired stage names.
c="$(make_consumer real-pin-lag "$V2_POLICY" v0.34.1 gauntlet:pre shepherd:pre)"
run_audit "$c"
expect_status "a pre-boundary pin is pin lag whatever its skills were named" 3
expect_says "real pin lag still says to advance source.ref" "advance source.ref"

# #842: A pre-boundary pin vendoring only non-policy categories (e.g. `repo`)
# should NOT report pin-lag — advancing the pin while keeping those categories
# gains no policy contract, so the work is pointless. The signal is the
# provenance stamp's `# categories:` line, not a table of skill names.
c="$(make_consumer repo-only-pre-boundary "$V2_POLICY" v0.39.0 repo-tool:pre)"
sed_inplace 's/^# categories: universal$/# categories: repo/' "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#842: a pre-boundary pin vendoring only non-policy categories is not pin-lag" 0
expect_says "#842: it says the categories do not include universal" "do not include"
expect_not_says "#842: it does not tell anyone to advance a useless pin" "advance source.ref"

# #842: A LEGACY stamp (no # managed: line) with # categories: repo should also
# classify as no-policy-consumer. sync-skills.sh:419-428 reconstructs the
# managed set from categories, so they are authoritative for legacy stamps too.
c="$(make_consumer legacy-repo-only "$V2_POLICY" v0.39.0 repo-tool:pre)"
sed_inplace 's/^# categories: universal$/# categories: repo/' "$c/.claude/skills/.SKILLS_PROVENANCE"
sed_inplace '/^# managed:/d' "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#842: a legacy stamp with only repo categories is not pin-lag" 0
expect_says "#842: legacy stamp says categories do not include universal" "do not include"

# The genuine pre-boundary pin-lag case: a universal-selecting consumer SHOULD
# still report exit 3, because advancing the pin WOULD give them policy-
# consuming skills (review, integrate) in place of the old gauntlet/shepherd.
# (Already asserted at line 354, but confirm the categories are the signal.)
c="$(make_consumer universal-pin-lag "$V2_POLICY" v0.39.0 gauntlet:pre shepherd:pre)"
run_audit "$c"
expect_status "#842: a universal-selecting pre-boundary consumer is still pin-lag" 3
expect_says "#842: it still says to advance source.ref" "advance source.ref"

# A pin that cannot be ordered against the boundary is indeterminate, not a
# guess in either direction.
c="$(make_consumer unorderable-pin "$V2_POLICY" main gauntlet:pre)"
run_audit "$c"
expect_status "a non-tag pin over a migrated policy is indeterminate" 2
expect_says "the unorderable-pin error says it cannot be ordered" "cannot be ordered"

echo
echo "== consumer-pin-audit: schema versions are shapes, not capability levels =="
# Challenge round 2, confirmed: `-ge` treated a newer policy as satisfying an
# older skill. Each skill lists the versions it reads; nothing is inferred
# from order.
c="$(make_consumer newer-policy "$V2_POLICY" v0.41.0 review:v2)"
run_audit "$c"
expect_status "an exactly-matching version pair is compatible" 0

c="$(make_consumer mixed-declared "$V2_POLICY" v0.41.0 review:v2 integrate:v3)"
run_audit "$c"
expect_status "vendored skills sharing no version is indeterminate" 2
expect_says "the disjoint-set error says no version is shared" "share no policy schema version"
expect_says "the disjoint-set error names each skill's versions" "integrate=[3]"

echo
echo "== consumer-pin-audit: a malformed manifest is indeterminate, not incompatible =="
# Challenge round 3, confirmed: `var="$(yq ...)"` under `set -e` exits with
# yq's status, and yq exits 1 on bad YAML — this script's "incompatible" code,
# sending the caller to `copier update` for a damaged file.
c="$(make_consumer bad-manifest "$V2_POLICY" v0.41.0 review:v2)"
printf 'source: [this is: not valid\n  yaml\n' >"$c/.skills-sync.yaml"
run_audit "$c"
expect_status "an unparseable manifest is a usage error, not an incompatibility" 2
expect_says "the malformed-manifest error says it could not be parsed" "could not be parsed as YAML"

echo
echo "== consumer-pin-audit: a policy past this reader's version is still versioned =="
# Challenge round 3, confirmed: a version past the reader's (then 3, now 4)
# detected as `unknown`, so
# the reported version was null, the audit read it as 0, and pre-v2 skills over
# an already-migrated policy came back `compatible` — defeating the equality
# comparison the previous round introduced.
future_policy="$TMPROOT/future-policy.toml"
printf 'schema_version = 4\ndefault_rigor = "standard"\n' >"$future_policy"
c="$(make_consumer future-policy "$future_policy" v0.34.1 integrate:pre review:pre)"
run_audit "$c"
expect_status "pre-v2 skills under a version-4 policy is pin lag, not compatible" 3
expect_says "pin lag reports the version the policy actually declares" "schema_version 4"
# Review round 2: the remedy must name the version the policy declares. Telling
# the operator to install version-2 skills for a version-4 policy is advice
# exact-equality comparison can never satisfy.
expect_says "the remedy names the version the skills must declare" \
    "declare policy_schema_version 4"
expect_not_says "the remedy does not send them after version-2 skills" \
    "ships the version-2 stage skills"
expect_says "it warns that the policy is ahead of this toolchain" \
    "ahead of the toolchain"

c="$(make_consumer v2-skills-future-policy "$future_policy" v0.41.0 review:v2)"
run_audit "$c"
expect_status "version-2 skills under a version-4 policy are incompatible" 1

# #846: skills requiring a version ABOVE what this reader supports, over an
# older policy, must NOT get the schema-2 copier-update advice — that template
# can never satisfy them.
c="$(make_consumer v4-skills-over-legacy "$LEGACY_POLICY" v0.41.0 review:v4)"
run_audit "$c"
expect_status "#846: v4 skills over a legacy policy are incompatible" 1
expect_says "#846: the advice says to upgrade the policy tooling" "upgrade the policy tooling"
expect_says "#846: it says copier update cannot satisfy these skills" "which cannot satisfy these skills"
expect_says "#846: the advice names the version the skills require" "schema_version 4"

# The ordinary case (v2 skills, at the supported version) keeps its copier
# update remedy — already tested above by the v2-over-legacy cases, but assert
# the specific direction here for the regression.
c="$(make_consumer v2-skills-over-legacy-846 "$LEGACY_POLICY" v0.41.0 review:v2)"
run_audit "$c"
expect_status "#846: v2 skills over a legacy policy still get copier update" 1
expect_says "#846: the ordinary case keeps the copier update remedy" "copier update"

# stdout only: the refusal also goes to stderr, and folding the two together
# would hand jq a JSON document with a prose line appended.
set +e
out="$(node "$READER" detect --policy "$future_policy" --json 2>/dev/null)"
status=$?
set -e
expect_status "detect still refuses a version this reader cannot operate under" 1
if printf '%s' "$out" | jq -e '.policy_schema_version == 4 and .migration != null' >/dev/null 2>&1; then
    ok "detect reports the declared version while still refusing it"
else
    bad "detect did not report the declared version of an unoperatable policy"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

echo
echo "== consumer-pin-audit: THE COHERENCE INVARIANT, as a property =="
# The audit states one rule: an input the shared reader refuses, or a stamp
# inconsistent with the tree, is indeterminate — exit 2, never `compatible`.
# This is tested as a PROPERTY over every incoherent input rather than as one
# assertion per case, because the case-by-case form demonstrably regressed:
# `mixed` was closed while `unknown` stayed open, a missing managed directory
# was closed while a missing SKILL.md payload stayed open, each fix drawing the
# next review round's finding. A newly discovered incoherent input belongs in
# the table below, not in a new branch of the script.
#
# Each row builds a consumer that is incoherent in exactly one way and asserts
# BOTH halves of the invariant: exit 2, and the word `compatible` never
# appears. Rows deliberately vary the policy shape (legacy and v2) so no row
# passes merely because some other branch happened to fire first.
incoherent_policy="$TMPROOT/incoherent"
mkdir -p "$incoherent_policy"
printf 'schema_version = 2\ndefault_method = "plan"\n[method]\nrank = ["oneshot"]\n' \
    >"$incoherent_policy/mixed.toml"
printf '[rigor.standard]\nchallenge = 3\n' >"$incoherent_policy/partial.toml"

# A stamp with no `# managed:` line is deliberately NOT in this table: Codex
# cloud review confirmed it is the LEGACY stamp generation, which
# sync-skills.sh's own `managed_names` still honours, so refusing it rejected a
# valid state. Its behaviour is asserted in the round-1 regression block below.
# A stamp with no `# ref:` line stays incoherent — sync-skills.sh dies on that
# one too.
#
# name|policy fixture|skill specs|mutation applied to the built consumer
INCOHERENT_CASES="
policy-is-mixed|$incoherent_policy/mixed.toml|review:v2 integrate:v2|none
policy-is-incomplete|$incoherent_policy/partial.toml|integrate:pre|none
policy-incomplete-with-v2-skills|$incoherent_policy/partial.toml|review:v2|none
contract-version-zero|LEGACY|review:v2|zero_contract
contract-version-noninteger|LEGACY|review:v2|noninteger_contract
contract-versions-disagree|V2|review:v2 integrate:v3|none
stamp-has-no-ref-line|LEGACY|review:v2|strip_ref
managed-name-has-no-directory|LEGACY|review:v2|drop_dir
managed-name-has-no-payload|LEGACY|review:v2|drop_skill_md
managed-name-path-traversal|LEGACY|review:v2|traversal_name
managed-entry-is-symlink|V2|review:v2|symlink_entry
vendored-skills-with-no-stamp|LEGACY|review:v2 integrate:v2|drop_stamp
malformed-older-policy|LEGACY|review:v2|malformed_older_policy
duplicate-ref-lines|V2|review:v2|duplicate_ref
duplicate-managed-lines|V2|review:v2|duplicate_managed
symlinked-provenance-stamp|V2|review:v2|symlink_stamp
"

apply_mutation() {
    local root="$1" how="$2" d="$1/.claude/skills"
    case "$how" in
    none) ;;
    zero_contract) printf '{"skill":"review","policy_schema_version":0}\n' >"$d/review/assets/policy-contract.json" ;;
    noninteger_contract) printf '{"skill":"review","policy_schema_version":"two"}\n' >"$d/review/assets/policy-contract.json" ;;
    strip_ref) grep -v '^# ref:' "$d/.SKILLS_PROVENANCE" >"$root/p.tmp" && mv "$root/p.tmp" "$d/.SKILLS_PROVENANCE" ;;
    drop_dir) rm -rf "$d/review" ;;
    drop_skill_md) rm -f "$d/review/SKILL.md" ;;
    traversal_name) sed_inplace 's/^# managed:.*$/# managed: ..\/evil/' "$d/.SKILLS_PROVENANCE" ;;
    symlink_entry)
        local _t="$root/real-review"
        mv "$d/review" "$_t"
        ln -s "$_t" "$d/review"
        ;;
    drop_stamp) rm -f "$d/.SKILLS_PROVENANCE" ;;
    malformed_older_policy) printf 'schema_version = 1\n' >"$root/.devflow.toml" ;;
    duplicate_ref)
        sed_inplace 's/^\(# ref:.*\)$/\1\n# ref: v0.1.0 (aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)/' "$d/.SKILLS_PROVENANCE"
        ;;
    duplicate_managed)
        sed_inplace 's/^\(# managed:.*\)$/\1\n# managed:/' "$d/.SKILLS_PROVENANCE"
        ;;
    symlink_stamp)
        local _real="$root/real-provenance"
        mv "$d/.SKILLS_PROVENANCE" "$_real"
        ln -s "$_real" "$d/.SKILLS_PROVENANCE"
        ;;
    *)
        echo "test bug: unknown mutation '$how'" >&2
        exit 1
        ;;
    esac
}

while IFS='|' read -r case_name policy_ref skill_specs mutation; do
    [ -n "$case_name" ] || continue
    case "$policy_ref" in
    LEGACY) policy_src="$LEGACY_POLICY" ;;
    V2) policy_src="$V2_POLICY" ;;
    *) policy_src="$policy_ref" ;;
    esac
    # shellcheck disable=SC2086 # skill specs are a deliberate word-split list
    c="$(make_consumer "inv-$case_name" "$policy_src" v0.41.0 $skill_specs)"
    apply_mutation "$c" "$mutation"
    run_audit "$c"
    expect_status "invariant: $case_name is indeterminate" 2
    expect_not_says "invariant: $case_name is never reported compatible" "compatible"
done <<INCOHERENT
$INCOHERENT_CASES
INCOHERENT

# The invariant must not swallow the coherent inputs it sits beside: a legacy
# or v1 policy is a coherent older shape the audit reports on, not an
# incoherent one, and an empty `# managed:` line is a valid zero-skill answer.
c="$(make_consumer inv-coherent-legacy "$LEGACY_POLICY" v0.34.1 integrate:pre)"
run_audit "$c"
expect_status "invariant: a coherent legacy policy still gets a verdict, not exit 2" 0
c="$(make_consumer inv-coherent-v1 "$V1_POLICY" v0.34.1 integrate:pre)"
run_audit "$c"
expect_status "invariant: a coherent v1 policy still gets a verdict, not exit 2" 0
c="$(make_consumer inv-empty-managed "$LEGACY_POLICY" v0.34.1)"
run_audit "$c"
expect_status "invariant: an empty '# managed:' line is coherent, not damage" 0

# #851: a policy declaring a version AT OR BELOW the supported one whose shape
# is `unknown` is a malformed older policy — an incomplete marker set, not a
# policy ahead of the toolchain. Only versions ABOVE the supported one keep
# the coherent-but-unsupported treatment.
malformed_older="$TMPROOT/malformed-older.toml"
printf 'schema_version = 1\n' >"$malformed_older"
c="$(make_consumer inv-malformed-older "$malformed_older" v0.41.0 review:v2)"
run_audit "$c"
expect_status "#851: schema_version 1 with unknown shape is indeterminate" 2
expect_says "#851: it says the marker set is incomplete" "incomplete marker set"
expect_not_says "#851: it is never reported compatible" "compatible"

# A version ABOVE the supported one keeps the coherent-but-unsupported
# treatment — already tested by the future-policy cases above, but assert
# the coherence check explicitly.
c="$(make_consumer inv-future-coherent "$future_policy" v0.41.0 review:v2)"
run_audit "$c"
expect_status "#851: schema_version 4 with unknown shape is still coherent" 1
expect_not_says "#851: the future policy is not called indeterminate" "indeterminate"

echo
echo "== consumer-pin-audit: Codex cloud review round 1 regressions =="
# [P1] Version ordering must not depend on GNU `sort -V` (docs/conventions.md
# requires macOS bash 3.2 portability). The defect was silent: the pipeline
# fails, the comparison reads false, and pin lag degrades to a clean exit 0.
# Exercised by running the audit with a PATH whose `sort` rejects -V, the way
# BSD sort does.
bsd_sort_dir="$TMPROOT/bsd-sort-bin"
mkdir -p "$bsd_sort_dir"
cat >"$bsd_sort_dir/sort" <<'BSDSORT'
#!/bin/sh
for a in "$@"; do
    case "$a" in
    -V | --version-sort) echo "sort: illegal option -- V" >&2; exit 2 ;;
    esac
done
exec /usr/bin/sort "$@"
BSDSORT
chmod +x "$bsd_sort_dir/sort"
c="$(make_consumer bsd-sort-pin-lag "$V2_POLICY" v0.39.0 gauntlet:pre shepherd:pre)"
set +e
out="$(PATH="$bsd_sort_dir:$PATH" "$AUDIT" --repo-root "$c" 2>&1)"
status=$?
set -e
expect_status "pin lag is still detected where sort(1) has no -V" 3
expect_says "the no-GNU-sort run still names the boundary" "$V2_BOUNDARY"

# (The pre-v2 interrupted-sync pair that used to sit here asserted a verdict
# the deleted mechanism produced by guessing. Contract-free unstamped
# directories are undecidable offline and are covered above by
# `contract-free-dirs`, which asserts the stated limitation instead.)

# [P2] A legacy provenance stamp (no `# managed:` line) is a valid older
# generation that sync-skills.sh's own managed_names still honours, not damage.
c="$(make_consumer legacy-stamp "$V2_POLICY" v0.34.1 gauntlet:pre)"
printf '# ref: v0.34.1 (deadbeef)\n# categories: universal\n' \
    >"$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "a legacy stamp without '# managed:' is audited, not refused" 3
expect_says "the legacy-stamp verdict is pin lag from its recorded ref" "advance source.ref"

# [P2] A policy AHEAD of the vendored skills must never be told to migrate
# down to the skills' version.
c="$(make_consumer ahead-policy "$TMPROOT/future-policy.toml" v0.41.0 review:v2)"
run_audit "$c"
expect_status "a policy ahead of the skills is incompatible" 1
expect_says "it says the policy is ahead of these skills" "ahead of these skills"
expect_not_says "it never tells a newer policy to run copier update" "copier update"

echo
echo "== consumer-pin-audit: Codex cloud review round 2 regressions =="
# [P1] A legacy stamp must not be ASSUMED pre-boundary: an older synchronizer
# can write that format while vendoring a post-boundary ref, and an empty
# managed set then inspects no contract at all.
c="$(make_consumer legacy-stamp-post-boundary "$LEGACY_POLICY" v9.0.0 review:v2)"
printf '# ref: v9.0.0 (deadbeef)\n# categories: universal\n' \
    >"$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "a legacy stamp recording a post-boundary ref is indeterminate" 2
expect_says "it says the set cannot be assumed pre-v2" "cannot be assumed pre-v2"

# [P2] An explicitly EMPTY managed list is "vendored nothing", never pin lag.
c="$(make_consumer empty-managed-migrated "$V2_POLICY" v0.34.1)"
run_audit "$c"
expect_status "an explicitly empty managed set over a migrated policy is not pin lag" 0
expect_says "it says the consumer vendors no skills at all" "vendors no skills at all"

# [P2] A contract whose version is a JSON *string* must not pass as an integer.
c="$(make_consumer string-contract-version "$LEGACY_POLICY" v0.41.0 review:v2)"
printf '{"skill":"review","policy_schema_version":"2"}\n' \
    >"$c/.claude/skills/review/assets/policy-contract.json"
run_audit "$c"
expect_status "a string-typed contract version is indeterminate" 2
expect_says "it requires a JSON number" "JSON number"

# [P2] The residue check must not fire in a SOURCE-linked tree (symlinked
# skills beside real local ones) — this repository's own shape once #711
# migrates its policy.
c="$(make_consumer source-linked-migrated "$V2_POLICY" v0.41.0)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
mkdir -p "$c/ai/skills/universal/review" "$c/.claude/skills/openspec-local"
printf -- '---\nname: review\ndescription: f\n---\n' >"$c/ai/skills/universal/review/SKILL.md"
printf -- '---\nname: openspec-local\ndescription: f\n---\n' >"$c/.claude/skills/openspec-local/SKILL.md"
# The link must resolve into <repo>/ai/skills/ — that is the source-repo
# signature the exemption keys on, not "a symlink exists somewhere".
ln -s ../../ai/skills/universal/review "$c/.claude/skills/review"
run_audit "$c"
expect_status "a source-linked tree with real local skills is not interrupted-sync residue" 0
expect_says "it is still reported as never vendored" "no skills are vendored here"

echo
echo "== consumer-pin-audit: #847 — path traversal in managed provenance names =="
# A managed token containing a path separator or `..` would dereference a path
# outside the configured destination. The audit must reject it the same way
# sync-skills.sh's assert_sane_name does.
c="$(make_consumer traversal-dotdot "$LEGACY_POLICY" v0.34.1 gauntlet:pre)"
# Inject a path-traversal name into the provenance stamp.
sed_inplace 's/^# managed: gauntlet$/# managed: gauntlet, ..\/foo/' "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "a managed name with '..' is indeterminate" 2
expect_says "it names the offending token" "../foo"

c="$(make_consumer traversal-slash "$LEGACY_POLICY" v0.34.1 gauntlet:pre)"
sed_inplace 's/^# managed: gauntlet$/# managed: gauntlet, sub\/dir/' "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "a managed name with a path separator is indeterminate" 2
expect_says "it names the offending token" "sub/dir"

# Ordinary names continue to resolve unchanged.
c="$(make_consumer traversal-clean "$LEGACY_POLICY" v0.34.1 gauntlet:pre shepherd:pre)"
run_audit "$c"
expect_status "ordinary managed names still resolve" 0

echo
echo "== consumer-pin-audit: #849 — symlinked managed skill directory =="
# sync-skills.sh creates real directories, so a symlinked managed entry is a
# stamp/tree mismatch even when the target contains a valid SKILL.md and
# contract.
c="$(make_consumer symlink-managed "$V2_POLICY" v0.41.0 review:v2)"
# Replace the real directory with a symlink to a valid target.
target_dir="$c/real-review"
mv "$c/.claude/skills/review" "$target_dir"
ln -s "$target_dir" "$c/.claude/skills/review"
run_audit "$c"
expect_status "a symlinked managed entry is indeterminate" 2
expect_says "it names the symlinked entry" "review"
expect_says "it says sync-skills creates real directories" "real directories"

# Unstamped symlinked directories remain unaffected (already tested above in
# the source-linked-migrated case).

echo
echo "== consumer-pin-audit: #844 — malformed reader JSON =="
# A reader that exits 0 but emits invalid JSON must produce exit 2 with a
# message naming the reader, not a raw jq status (exit 5).
# The reader is invoked via `node`, so the fake must be JavaScript.
bad_reader="$TMPROOT/bad-reader.mjs"
cat >"$bad_reader" <<'READER'
process.stdout.write('{bad json');
process.exit(0);
READER
c="$(make_consumer malformed-json "$V2_POLICY" v0.41.0 review:v2)"
run_audit "$c" --reader "$bad_reader"
expect_status "a reader emitting invalid JSON is indeterminate" 2
expect_says "it names the reader" "$bad_reader"
expect_says "it says the output is not a JSON object" "not a JSON object"
# The exit must stay within the 0–3 contract: 2, not 5.
if [ "$status" -le 3 ]; then
    ok "exit code stays within the 0-3 contract"
else
    bad "exit code $status is outside the 0-3 contract"
fi

# Challenge round 1 P1: valid JSON that is NOT an object (e.g. a string or
# array) passed the jq -e . check but then made jq exit 5 on .shape lookup.
nonobj_reader="$TMPROOT/nonobj-reader.mjs"
cat >"$nonobj_reader" <<'READER'
process.stdout.write('"just a string"');
process.exit(0);
READER
c="$(make_consumer nonobj-json "$V2_POLICY" v0.41.0 review:v2)"
run_audit "$c" --reader "$nonobj_reader"
expect_status "a reader emitting non-object JSON is indeterminate" 2
expect_says "it says the output is not a JSON object" "not a JSON object"
if [ "$status" -le 3 ]; then
    ok "exit code stays within the 0-3 contract (non-object)"
else
    bad "exit code $status is outside the 0-3 contract (non-object)"
fi

echo
echo "== consumer-pin-audit: #850 — reader exit status vs shape cross-check =="
# A reader that exits 1 but emits v2-shaped JSON is a contradiction: the
# reader refused the policy but reported it as v2. The audit must not yield
# `compatible`. The reader is invoked via `node`.
v2_refuse_reader="$TMPROOT/v2-refuse-reader.mjs"
cat >"$v2_refuse_reader" <<'READER'
process.stdout.write(JSON.stringify({shape:"v2",policy_schema_version:2,migration:null}));
process.exit(1);
READER
c="$(make_consumer reader-v2-exit1 "$V2_POLICY" v0.41.0 review:v2)"
run_audit "$c" --reader "$v2_refuse_reader"
expect_status "a reader that exits 1 with v2 shape is indeterminate" 2
expect_says "it says the exit status and shape contradict" "contradict"
expect_not_says "it does not report compatibility" "compatible"

# A reader that exits 1 with a legacy shape is still accepted — that is the
# normal signal for an older shape. (Already covered by the main test cases
# above, but assert explicitly for the cross-check.)
legacy_reader="$TMPROOT/legacy-reader.mjs"
cat >"$legacy_reader" <<'READER'
process.stdout.write(JSON.stringify({shape:"legacy",policy_schema_version:0,migration:"run copier update"}));
process.exit(1);
READER
c="$(make_consumer reader-legacy-exit1 "$LEGACY_POLICY" v0.41.0 review:v2)"
run_audit "$c" --reader "$legacy_reader"
expect_status "a reader that exits 1 with legacy shape is still accepted" 1
expect_not_says "it does not flag the legacy shape as a contradiction" "contradict"

# A reader that exits 0 is required for a v2-compatible verdict — already
# exercised by the v2-over-v2 case above.

echo
echo "== devflow-policy: a policy ahead of this reader is not sent backwards =="
# [P2] detect/resolve must not tell a future policy to migrate down to 2.
ahead_policy="$TMPROOT/ahead-policy.toml"
printf 'schema_version = 9\ndefault_rigor = "standard"\n' >"$ahead_policy"
set +e
out="$(node "$READER" detect --policy "$ahead_policy" --json 2>/dev/null)"
status=$?
set -e
expect_status "detect still refuses a policy ahead of the reader" 1
if printf '%s' "$out" | jq -e '.migration | test("upgrade the tooling")' >/dev/null 2>&1 &&
    printf '%s' "$out" | jq -e '.migration | test("copier update") | not' >/dev/null 2>&1; then
    ok "an ahead policy is told to upgrade the tooling, never to copier update backwards"
else
    bad "the ahead-policy refusal still recommends migrating the policy backwards"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi
# The ordinary older-shape message must be unchanged.
set +e
out="$(node "$READER" detect --policy "$LEGACY_POLICY" --json 2>/dev/null)"
set -e
if printf '%s' "$out" | jq -e '.migration | test("copier update")' >/dev/null 2>&1; then
    ok "an older-shape policy still gets the copier update remedy"
else
    bad "the older-shape refusal lost its copier update remedy"
fi

echo
echo "== consumer-pin-audit: unstamped residue is decided ONLY by a policy contract =="
# The tree-wide "source checkout" exemption is deleted, not scoped again: it
# produced a P1 in three consecutive rounds (#845 and its predecessors) and
# existed only to undo a companion check that counted every real directory as
# residue — a question this audit cannot decide, since with no stamp
# sync-skills.sh's own rule is that nothing is managed. One provable rule
# remains: a REAL directory carrying a policy contract, with no stamp, is
# vendored v2 residue.

# Provable residue is still caught, whatever else is in the tree.
c="$(make_consumer provable-residue "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "an unstamped contract-carrying directory is indeterminate" 2
expect_says "the residue error names the skill it found" "review"

# ...including beside a symlink, which is the #845 fail-open: no tree-wide
# state exists any more, so nothing can suppress the check for a sibling.
c="$(make_consumer provable-residue-beside-link "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
mkdir -p "$c/ai/skills/universal/local"
printf -- '---\nname: local\ndescription: f\n---\n' >"$c/ai/skills/universal/local/SKILL.md"
ln -s ../../ai/skills/universal/local "$c/.claude/skills/local"
run_audit "$c"
expect_status "a source symlink cannot suppress a sibling's residue check (#845)" 2

# A symlink is skipped as an ENTRY — provably, since `cp -R` makes real
# directories — and a source checkout legitimately links to contract-carrying
# skills, which is this repository's own shape.
c="$(make_consumer symlinked-contract-skill "$V2_POLICY" v0.41.0)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
mkdir -p "$c/ai/skills/universal/review/assets"
printf -- '---\nname: review\ndescription: f\n---\n' >"$c/ai/skills/universal/review/SKILL.md"
printf '{"skill":"review","policy_schema_version":2}\n' \
    >"$c/ai/skills/universal/review/assets/policy-contract.json"
ln -s ../../ai/skills/universal/review "$c/.claude/skills/review"
run_audit "$c"
expect_status "a symlinked contract-carrying skill is not residue" 0

# Contract-FREE directories are undecidable and are no longer guessed at: the
# verdict says so and names the tool that can decide it by cloning the pin.
# This is the deliberate trade for deleting the mechanism — stated, not silent.
c="$(make_consumer contract-free-dirs "$V2_POLICY" v0.39.0 gauntlet:pre)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "contract-free unstamped directories are not guessed at" 0
expect_says "the verdict states the limitation" "cannot tell a contract-free local skill"
expect_says "and names the check that can decide it" "task verify:skills"

echo
echo "== devflow-policy: an older shape is refused with one actionable message =="
for shape in legacy v1 mixed; do
    case "$shape" in
    legacy) src="$LEGACY_POLICY" ;;
    v1) src="$V1_POLICY" ;;
    mixed) src="$MIXED_POLICY" ;;
    esac
    for mode in detect resolve; do
        set +e
        out="$(node "$READER" "$mode" --policy "$src" 2>&1)"
        status=$?
        set -e
        expect_status "$mode refuses a $shape policy" 1
        expect_says "$mode's $shape refusal names copier update" "copier update"
        expect_says "$mode's $shape refusal names the harmon-init release" "$V2_RELEASE"
        expect_says "$mode's $shape refusal names the pin to hold" \
            "pinned to the last pre-v2 skills release"
    done
done

echo
echo "== devflow-policy: the version-2 success path =="
set +e
out="$(node "$READER" detect --policy "$V2_POLICY" --json 2>&1)"
status=$?
set -e
expect_status "detect accepts a version-2 policy" 0
if printf '%s' "$out" | jq -e '.shape == "v2" and .migration == null and .policy_schema_version == 2' >/dev/null 2>&1; then
    ok "a version-2 policy carries no migration message and declares version 2"
else
    bad "detect on a version-2 policy did not report a clean v2 result"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# Supply the fixture's own registry and Taskfile target list: without them
# cross-validation is indeterminate (exit 3) and the run would not prove the
# clean success path this case exists for.
set +e
out="$(node "$READER" resolve --policy "$V2_POLICY" --json \
    --registry "$FIX/single-round-clean-converge/registry.json" \
    --task-targets "$FIX/single-round-clean-converge/task-targets.json" 2>&1)"
status=$?
set -e
expect_status "resolve accepts a version-2 policy" 0
if printf '%s' "$out" | jq -e '.rounds.challenge != null and .rounds.integration != null' >/dev/null 2>&1; then
    ok "resolve returns the version-2 round caps"
else
    bad "resolve on a version-2 policy did not return round caps"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

echo
echo "== the closure recipe validates the BRANCH policy, not only the merge base =="
# Codex cloud review final cycle, confirmed on this repository's own fixture:
# `cliResolve` selects only `--merge-base-registry` when a merge-base policy is
# in play, so a recipe that omits `--registry` leaves `branch_cross_validation`
# null and never checks the branch policy against the registry that becomes
# active after merge. A self-modifying policy change could then ship an invalid
# finder reference.
BXV="$repo/ai/schemas/fixtures/exit/merge-base-branch-cross-validation-visible"
if [ -d "$BXV" ]; then
    # `resolve` legitimately exits non-zero here (gate slugs are indeterminate
    # without a Taskfile target list), so shield both runs from `set -e`.
    set +e
    out="$(node "$READER" resolve --policy "$BXV/policy.toml" \
        --merge-base-policy "$BXV/policy.merge-base.toml" \
        --merge-base-registry "$BXV/registry.json" --json 2>/dev/null)"
    set -e
    if printf '%s' "$out" | jq -e '.branch_cross_validation == null' >/dev/null 2>&1; then
        ok "omitting --registry really does leave branch_cross_validation null (the defect)"
    else
        bad "the fixture no longer reproduces the omitted-branch-registry state"
    fi
    set +e
    out="$(node "$READER" resolve --policy "$BXV/policy.toml" \
        --merge-base-policy "$BXV/policy.merge-base.toml" \
        --merge-base-registry "$BXV/registry.json" \
        --registry "$BXV/registry.json" --json 2>/dev/null)"
    set -e
    if printf '%s' "$out" | jq -e '.branch_cross_validation.errors | length > 0' >/dev/null 2>&1; then
        ok "supplying --registry surfaces the branch policy's own errors"
    else
        bad "supplying --registry did not surface the branch policy's errors"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
else
    bad "fixture merge-base-branch-cross-validation-visible is missing"
fi

# The recipe itself must carry the flag and the obligation to settle what it
# reports — the reader deliberately keeps branch_cross_validation out of its
# exit code, so reading it is the operator's job and the skill has to say so.
INTEGRATE_MD="$repo/ai/skills/universal/integrate/SKILL.md"
if grep -q -- '--registry agent-registry.json' "$INTEGRATE_MD"; then
    ok "the closure recipe passes the branch registry"
else
    bad "the closure recipe does not pass --registry agent-registry.json"
fi
if grep -q 'branch_cross_validation.errors` entry as a finding to settle' "$INTEGRATE_MD"; then
    ok "the recipe requires branch_cross_validation errors to be settled before readiness"
else
    bad "the recipe does not require branch_cross_validation errors to be settled"
fi

echo
echo "== the successor stage skills declare the contract the audit reads =="
for skill in review integrate orchestrate; do
    contract="$repo/ai/skills/universal/$skill/assets/policy-contract.json"
    if [ -f "$contract" ] &&
        jq -e --arg s "$skill" '.policy_schema_versions == [2, 3] and (has("policy_schema_version") | not) and .skill == $s' "$contract" >/dev/null 2>&1; then
        ok "/$skill declares policy_schema_versions [2, 3]"
    else
        bad "/$skill does not declare policy_schema_versions [2, 3] in assets/policy-contract.json"
    fi
done

echo
echo "== the successor stage skills carry no legacy-shape branch =="
# The pre-v1 legacy vocabulary must not survive as an ALTERNATE RESOLUTION
# PATH in any successor skill. `shepherd` as a merge-base decoder field name
# is allowed (it is what the older file literally calls that budget), so the
# guard targets the resolution vocabulary itself.
for skill in review integrate orchestrate implement retro; do
    md="$repo/ai/skills/universal/$skill/SKILL.md"
    [ -f "$md" ] || continue
    if grep -nE 'default_tier|default_method|\[method\]|per-stage[, ]*(to the )?highest|highest cap present' "$md" >/dev/null 2>&1; then
        bad "/$skill still resolves the legacy shape"
        grep -nE 'default_tier|default_method|\[method\]|per-stage[, ]*(to the )?highest|highest cap present' "$md" | sed 's/^/      /' >&2
    else
        ok "/$skill carries no legacy-shape resolution"
    fi
done

echo "== detect is not resolve: a v2 policy the reader refuses is never compatible =="
# Codex cloud review, confirmed by execution: a file containing only
# `schema_version = 2` detects as v2 (exit 0) while `resolve` on the same file
# exits 1, so the audit approved a policy every stage refuses — the exact
# incomplete `copier update` it exists to catch, and a direct violation of its
# own banner invariant.
c="$(make_consumer detect-only-v2 none v0.41.0 review:v2)"
printf 'schema_version = 2\n' >"$c/.devflow.toml"
# The premise the regression rests on, asserted rather than assumed.
set +e
node "$READER" detect --policy "$c/.devflow.toml" --json >/dev/null 2>&1
ds=$?
node "$READER" resolve --policy "$c/.devflow.toml" >/dev/null 2>&1
rs=$?
set -e
if [ "$ds" -eq 0 ] && [ "$rs" -eq 1 ]; then
    ok "premise holds: detect exits 0 and resolve exits 1 on a bare schema_version = 2"
else
    bad "premise broken: detect exit $ds, resolve exit $rs (expected 0 and 1)"
fi
run_audit "$c"
expect_status "an incomplete v2 policy is indeterminate, not compatible" 2
expect_says "it names the reader's refusal" "the shared reader refuses to resolve it"
expect_not_says "it does not report compatibility" "compatible"

echo "== a resolvable v2 policy still passes the resolve probe =="
# The guard must not turn every v2 consumer indeterminate: the reader's
# documented exit 3 (resolved, cross-validation indeterminate) is the ORDINARY
# answer here, since the audit supplies no registry or Taskfile target list.
c="$(make_consumer resolvable-v2 "$V2_POLICY" v0.41.0 review:v2)"
run_audit "$c"
expect_status "a complete v2 policy under v2 skills is still compatible" 0

echo "== a dest edit does not silence the audit while a stamped tree survives =="
# Codex cloud review, confirmed: `dest` comes from the mutable manifest, so
# repointing it at an empty path turned "v2 skills over an unmigrated policy"
# into a clean exit 0 — a manifest edit alone hid the skew.
c="$(make_consumer moved-dest "$LEGACY_POLICY" v0.41.0 review:v2)"
run_audit "$c"
expect_status "before the edit it is the incompatibility it should be" 1
sed_inplace 's|^dest: .claude/skills$|dest: .claude/skills-moved|' "$c/.skills-sync.yaml"
mkdir -p "$c/.claude/skills-moved"
run_audit "$c"
expect_status "after the edit it is indeterminate, not not-vendored" 2
expect_says "it names the stamp it found elsewhere" ".SKILLS_PROVENANCE"
expect_not_says "it does not report the tree as never vendored" "no skills are vendored here"

echo "== a genuinely unvendored repository is still a clean exit 0 =="
# The stale-stamp search must not make every never-synced checkout
# indeterminate: with no stamp ANYWHERE, `not-vendored` remains correct.
c="$(make_consumer never-synced "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c/.claude/skills/review/assets"
run_audit "$c"
expect_status "no stamp anywhere is still not-vendored" 0
expect_says "and says so" "no skills are vendored here"

echo "== the closure recipe supplies a Taskfile target list and settles indeterminates =="
BXV="$repo/ai/schemas/fixtures/exit/merge-base-branch-cross-validation-visible"
if [ -d "$BXV" ]; then
    bogus="$TMPROOT/bogus-gate.toml"
    sed 's/^round_code = "verify"/round_code = "definitely:not:a:target"/' \
        "$BXV/policy.toml" >"$bogus"
    if grep -q 'definitely:not:a:target' "$bogus"; then
        ok "the bogus-gate fixture was actually built"
    else
        bad "the bogus-gate fixture did not substitute [gates].round_code"
    fi
    set +e
    without="$(node "$READER" resolve --policy "$bogus" \
        --merge-base-policy "$BXV/policy.merge-base.toml" \
        --merge-base-registry "$BXV/registry.json" \
        --registry "$BXV/registry.json" --json 2>/dev/null)"
    with="$(node "$READER" resolve --policy "$bogus" \
        --merge-base-policy "$BXV/policy.merge-base.toml" \
        --merge-base-registry "$BXV/registry.json" \
        --registry "$BXV/registry.json" --taskfile-dir "$repo" --json 2>/dev/null)"
    set -e
    if printf '%s' "$without" |
        jq -e '[.branch_cross_validation.errors[] | select(test("Taskfile target"))] | length == 0' >/dev/null 2>&1; then
        ok "without --taskfile-dir a nonexistent gate target raises no error"
    else
        bad "without --taskfile-dir the bogus gate target was unexpectedly reported"
    fi
    if printf '%s' "$without" |
        jq -e '(.branch_cross_validation.indeterminate | length) > 0' >/dev/null 2>&1; then
        ok "without --taskfile-dir gate checking is reported indeterminate"
    else
        bad "without --taskfile-dir gate checking was not reported indeterminate"
    fi
    if printf '%s' "$with" |
        jq -e '[.branch_cross_validation.errors[] | select(test("definitely:not:a:target"))] | length > 0' >/dev/null 2>&1; then
        ok "with --taskfile-dir the nonexistent gate target is a hard error"
    else
        bad "with --taskfile-dir the bogus gate target was not reported"
    fi
else
    bad "missing fixture for the gate-target regression: $BXV"
fi

echo "== the recipe invokes the materialized reader, not the branch task target =="
# A branch-controlled `devflow:policy` target can drop `--closure`, so routing
# the trusted resolution through it defeats the closure entirely; and a
# Taskfile-only change never entered the closure path at all.
# harmon-devkit#1345: the trusted reader is the materialized merge-base copy,
# qualified by its capability marker, and invoked by path without --closure.
# shellcheck disable=SC2016 # the literal recipe text is the assertion
if grep -Fq 'mb_reader="$(trusted_copy "$mb_dir/${reader}")"' "$INTEGRATE_MD" &&
    grep -Fq 'node "$mb_reader" resolve \' "$INTEGRATE_MD"; then
    ok "the closure recipe invokes the selected trusted reader by path"
else
    bad "the closure recipe does not invoke the selected trusted reader by path"
fi
# harmon-devkit#974: the reader's repository path differs between this source
# tree, a consumer's flattened .claude/skills/ tree, and any merge base
# predating the move, so the recipe must DISCOVER it at the merge base rather
# than hardcode one layout — and must still refuse when the base has none,
# never fall through to the branch's own copy.
if grep -Fq 'git cat-file -e "${base}:${candidate}"' "$INTEGRATE_MD"; then
    ok "the closure recipe probes the merge base for the reader's own layout"
else
    bad "the closure recipe hardcodes one reader layout instead of probing the merge base"
fi
if grep -Fq 'scripts/devflow-policy.mjs; do' "$INTEGRATE_MD"; then
    ok "the closure recipe still accepts a pre-#974 merge base"
else
    bad "the closure recipe dropped the pre-#974 layout, so an in-flight branch cannot resolve its own merge base"
fi
# The trusted block runs from the merge-base computation to its closing fence,
# comments excluded (one names the target it forbids); the ordinary-review
# path elsewhere legitimately uses the task target.
trusted_block="$(sed -n '/^base="$(git merge-base HEAD "$base_ref")"/,/^```$/p' "$INTEGRATE_MD" | grep -v '^ *#')"
if [ -z "$trusted_block" ]; then
    bad "could not find the trusted merge-base recipe block"
elif grep -Fq 'task devflow:policy' <<<"$trusted_block"; then
    bad "the closure recipe still routes through the branch task target"
else
    ok "the closure recipe no longer routes through the branch task target"
fi
for needle in 'Taskfile.yml' '--taskfile-dir .' 'branch_cross_validation.indeterminate'; do
    if grep -Fq -- "$needle" "$INTEGRATE_MD"; then
        ok "the closure section states '$needle'"
    else
        bad "the closure section does not state '$needle'"
    fi
done

echo "== the ordinary invocation does not block its own path =="
# Codex cloud review, confirmed: adding `--taskfile-dir .` to the ordinary
# invocation while simultaneously replacing "one residual indeterminate is
# expected" with "settle every indeterminate" made the normal path return
# exit 3 carrying an indeterminate the new rule forbids leaving open. Both
# flags are needed, and the assertion is behavioural rather than a grep for
# the recipe text: what matters is that the documented invocation leaves no
# indeterminate behind.
set +e
bare="$(node "$READER" resolve --policy "$V2_POLICY" --taskfile-dir "$repo" --json 2>/dev/null)"
full="$(node "$READER" resolve --policy "$V2_POLICY" --taskfile-dir "$repo" \
    --registry "$repo/agent-registry.json" --json 2>/dev/null)"
set -e
if printf '%s' "$bare" |
    jq -e '[.cross_validation.indeterminate[] | select(test("registry"))] | length > 0' >/dev/null 2>&1; then
    ok "without --registry the ordinary invocation leaves a registry indeterminate"
else
    bad "without --registry no registry indeterminate was reported (premise broken)"
fi
if printf '%s' "$full" |
    jq -e '(.cross_validation.indeterminate | length) == 0' >/dev/null 2>&1; then
    ok "with both flags the ordinary invocation leaves no indeterminate to settle"
else
    bad "with both flags an indeterminate survives the ordinary invocation"
fi
if grep -Fzq -- '--registry
agent-registry.json --taskfile-dir . --json' "$INTEGRATE_MD"; then
    ok "the ordinary invocation documents both flags"
else
    bad "the ordinary invocation does not document both flags"
fi

echo
echo "== consumer-pin-audit: #859 — destination-escape validation =="
# An absolute destination dereferences another checkout's tree; a `..`
# component escapes the repository root. sync-skills.sh rejects both.
c="$(make_consumer dest-absolute "$LEGACY_POLICY" v0.34.1 gauntlet:pre)"
sed_inplace 's|^dest: .claude/skills$|dest: /tmp/evil/skills|' "$c/.skills-sync.yaml"
run_audit "$c"
expect_status "#859: an absolute destination is indeterminate" 2
expect_says "#859: absolute dest names the manifest" "manifest"
expect_says "#859: absolute dest says it would dereference another tree" "another checkout"
expect_not_says "#859: absolute dest is never compatible" "compatible"

c="$(make_consumer dest-dotdot "$LEGACY_POLICY" v0.34.1 gauntlet:pre)"
sed_inplace 's|^dest: .claude/skills$|dest: ../other/.claude/skills|' "$c/.skills-sync.yaml"
run_audit "$c"
expect_status "#859: a ../  destination is indeterminate" 2
expect_says "#859: dotdot dest names the manifest" "manifest"
expect_says "#859: dotdot dest says it would escape the repo root" "escape the repository root"
expect_not_says "#859: dotdot dest is never compatible" "compatible"

# A destination containing '..' as part of a DIRECTORY NAME (not a path
# component) must still work — e.g. `my..dir` is fine, `../foo` is not.
c="$(make_consumer dest-dotdot-in-name "$LEGACY_POLICY" v0.34.1 gauntlet:pre)"
mkdir -p "$c/my..dir"
sed_inplace 's|^dest: .claude/skills$|dest: my..dir|' "$c/.skills-sync.yaml"
# Move the skills and stamp to the new dest for the audit to find them.
mv "$c/.claude/skills/.SKILLS_PROVENANCE" "$c/my..dir/"
mv "$c/.claude/skills/gauntlet" "$c/my..dir/"
run_audit "$c"
expect_status "#859: a dest with '..' in a name (not a component) is not rejected" 0

echo
echo "== consumer-pin-audit: #859 — .worktrees excluded from stale-provenance scan =="
# A sibling worktree's stamp under `.worktrees/<name>` must not trigger the
# stale-provenance alarm — it is a separate checkout, not evidence that this
# manifest moved its destination.
c="$(make_consumer worktree-sibling "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c/.claude/skills/review/assets"
# Create a sibling worktree's stamp.
mkdir -p "$c/.worktrees/other-branch/.claude/skills"
printf '# ref: v0.41.0 (deadbeef)\n# managed: review\n' \
    >"$c/.worktrees/other-branch/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#859: a .worktrees stamp does not trigger stale-provenance" 0
expect_says "#859: it is still reported as never vendored" "no skills are vendored here"
expect_not_says "#859: it does not mention the worktree stamp" ".worktrees"

# A stamp NOT under .worktrees still triggers the alarm.
c="$(make_consumer non-worktree-stale "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c/.claude/skills/review/assets"
mkdir -p "$c/other-dest/.claude/skills"
printf '# ref: v0.41.0 (deadbeef)\n# managed: review\n' \
    >"$c/other-dest/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#859: a stamp outside .worktrees still triggers stale-provenance" 2

# Challenge round 1 P1: when --repo-root is itself inside .worktrees/<name>,
# the glob `*/.worktrees/*` matches every path find emits and suppresses
# the entire stale scan. The exclusion must be rooted at $repo_root.
c="$(make_consumer worktree-reporoot "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c/.claude/skills/review/assets"
# Create a parent repo with .worktrees containing our consumer.
parent="$TMPROOT/parent-repo"
mkdir -p "$parent/.worktrees"
mv "$c" "$parent/.worktrees/my-wt"
c="$parent/.worktrees/my-wt"
# Place a stale stamp in a different location inside the worktree checkout.
mkdir -p "$c/old-dest/.claude/skills"
printf '# ref: v0.41.0 (deadbeef)\n# managed: review\n' \
    >"$c/old-dest/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#859: stale scan works when repo-root is inside .worktrees" 2
expect_says "#859: it finds the stale stamp despite the worktree path" ".SKILLS_PROVENANCE"

# A symlinked stale stamp elsewhere must also be found.
c2="$(make_consumer symlink-stale "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c2/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c2/.claude/skills/review/assets"
_real_stale="$TMPROOT/real-stale-stamp"
printf '# ref: v0.41.0 (deadbeef)\n# managed: review\n' >"$_real_stale"
mkdir -p "$c2/other/.claude/skills"
ln -s "$_real_stale" "$c2/other/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c2"
expect_status "#859: a symlinked stale stamp is still found" 2

echo
echo "== consumer-pin-audit: #859 — find|head SIGPIPE under pipefail =="
# A fixture with many stale stamps must not crash the audit with exit 141
# (SIGPIPE). The old `find | head -n 5` pipe hit this under `set -o pipefail`
# when `head` closed the pipe first.
c="$(make_consumer many-stale-stamps "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c/.claude/skills/review/assets"
for i in $(seq 1 200); do
    mkdir -p "$c/dir-$i/.claude/skills"
    printf '# ref: v0.41.0 (deadbeef)\n# managed: review\n' \
        >"$c/dir-$i/.claude/skills/.SKILLS_PROVENANCE"
done
run_audit "$c"
expect_status "#859: 200 stale stamps exit 2 (indeterminate), not 141 (SIGPIPE)" 2
expect_says "#859: it still names the stale stamp" ".SKILLS_PROVENANCE"
# The exit code must stay within the documented 0–3 contract.
if [ "$status" -le 3 ]; then
    ok "#859: exit code stays within the 0-3 contract under many stamps"
else
    bad "#859: exit code $status is outside the 0-3 contract (SIGPIPE?)"
fi

echo
echo "== consumer-pin-audit: #905 — find traversal failure is indeterminate =="
# If `find` cannot fully traverse the repo root (unreadable directory), the
# stale-stamp search is incomplete. The audit must return exit 2
# (indeterminate), not silently pass as though no stale stamp exists.
c="$(make_consumer traversal-fail "$V2_POLICY" v0.41.0 review:v2)"
rm -f "$c/.claude/skills/.SKILLS_PROVENANCE"
rm -rf "$c/.claude/skills/review/assets"
mkdir -p "$c/sealed-dir/.claude/skills"
printf '# ref: v0.41.0 (deadbeef)\n# managed: review\n' \
    >"$c/sealed-dir/.claude/skills/.SKILLS_PROVENANCE"
# A mode-000 directory stops `find` only for a non-root user: UID 0 reads
# straight through it, the traversal never fails, and the sealed stamp is then
# found instead — exit 2 for the stale-stamp reason, proving nothing about
# traversal. So the failure is also forced through PATH, the way the BSD-sort
# case above forces its own: this `find` emits whatever the real one can reach
# and then reports an unreadable directory, as find(1) does on a partial walk,
# whoever runs the suite. It is built before the chmod so a failure here cannot
# strand a mode-000 directory the EXIT trap cannot remove.
partial_find_dir="$TMPROOT/partial-find-bin"
mkdir -p "$partial_find_dir"
real_find="$(type -P find)"
cat >"$partial_find_dir/find" <<PARTIALFIND
#!/bin/sh
"$real_find" "\$@"
echo "find: a directory could not be read: Permission denied" >&2
exit 1
PARTIALFIND
chmod +x "$partial_find_dir/find"
chmod 000 "$c/sealed-dir"
set +e
out="$(PATH="$partial_find_dir:$PATH" "$AUDIT" --repo-root "$c" 2>&1)"
status=$?
set -e
chmod 700 "$c/sealed-dir"
expect_status "#905: find traversal failure exits 2 (indeterminate)" 2
expect_says "#905: it names the traversal failure" "traversal failed"

echo
echo "== consumer-pin-audit: #859 — resolve guards every detected-v2 policy =="
# A stamped post-boundary set with only contract-free skills plus a policy
# containing only `schema_version = 2` must NOT return exit 0
# `no-policy-consumer` — the reader's `resolve` exits 1 on that file.
c="$(make_consumer resolve-all-v2 none v0.41.0 some-skill:pre)"
printf 'schema_version = 2\n' >"$c/.devflow.toml"
run_audit "$c"
expect_status "#859: an incomplete v2 policy is caught even with no policy-consuming skill" 2
expect_says "#859: it names the reader's refusal" "the shared reader refuses to resolve it"
expect_not_says "#859: it does not return no-policy-consumer" "no-policy-consumer"

# The complete v2 policy path still works for no-policy-consumer.
c="$(make_consumer resolve-all-v2-ok "$V2_POLICY" v0.41.0 some-skill:pre)"
run_audit "$c"
expect_status "#859: a complete v2 policy with no policy-consuming skill is still exit 0" 0

echo
echo "== consumer-pin-audit: #859 — duplicate # ref: fields =="
# A stamp with two `# ref:` lines silently uses the first, and reversing them
# changes the verdict from `no-policy-consumer` to `pin-lag`.
c="$(make_consumer dup-ref "$V2_POLICY" v0.41.0 review:v2)"
printf '# ref: v0.41.0 (deadbeef)\n# ref: v0.39.0 (aabbccdd)\n# managed: review\n' \
    >"$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#859: duplicate # ref: lines are indeterminate" 2
expect_says "#859: it names the duplicate field" "2"
expect_says "#859: it says the ordering matters" "different ordering would change the verdict"
expect_not_says "#859: it is never compatible" "compatible"

echo
echo "== consumer-pin-audit: #859 — duplicate # managed: fields =="
# A stamp with `# managed:` then `# managed: review` silently uses the first
# empty line, inspects no contract, and returns exit 0 over a v2 policy.
c="$(make_consumer dup-managed "$V2_POLICY" v0.41.0 review:v2)"
printf '# ref: v0.41.0 (deadbeef)\n# managed:\n# managed: review\n' \
    >"$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#859: duplicate # managed: lines are indeterminate" 2
expect_says "#859: it names the duplicate field" "2"
expect_says "#859: it says an empty first line is the fail-open" "empty managed set"
expect_not_says "#859: it is never compatible" "compatible"

echo
echo "== consumer-pin-audit: #859 — symlinked provenance stamp =="
# A stamp replaced by a symlink to an external file lets it supply
# authoritative provenance. sync-skills.sh writes a real file.
c="$(make_consumer symlink-stamp "$V2_POLICY" v0.41.0 review:v2)"
_real="$TMPROOT/external-stamp"
mv "$c/.claude/skills/.SKILLS_PROVENANCE" "$_real"
ln -s "$_real" "$c/.claude/skills/.SKILLS_PROVENANCE"
run_audit "$c"
expect_status "#859: a symlinked stamp is indeterminate" 2
expect_says "#859: it says sync-skills writes a real file" "real file"
expect_says "#859: it says the stamp is a symlink" "symlink"
expect_not_says "#859: it is never compatible" "compatible"

echo
echo "== consumer-pin-audit: schema v3 is accepted beside v2 (harmon-devkit#2268) =="
V3_POLICY="$repo/ai/schemas/fixtures/devflow-conformance/v3/base.toml"
[ -f "$V3_POLICY" ] || bad "missing v3 policy fixture: $V3_POLICY"
c="$(make_consumer set-over-v3 "$V3_POLICY" v9.0.0 review:set integrate:set orchestrate:set)"
run_audit "$c"
expect_status "current skills (versions 2 and 3) over a v3 policy are compatible" 0
expect_says "it names both versions the skills read" "schema_version 2 or 3"
run_audit "$c" --json
if printf '%s' "$out" | jq -e '.policy_shape == "v3" and .policy_schema_version == 3 and .required_policy_schema_versions == [2, 3] and .status == "compatible"' >/dev/null 2>&1; then
    ok "--json reports the v3 shape and the version set"
else
    bad "--json did not report the v3 shape and the version set"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi
c="$(make_consumer set-over-v2 "$V2_POLICY" v9.0.0 review:set integrate:set)"
run_audit "$c"
expect_status "current skills over a v2 policy are compatible" 0

# Criterion: a v3 policy with a pre-v3 skills pin is a mismatch. A pre-v3 pin
# vendors one-version contracts declaring 2.
c="$(make_consumer pre-v3-pin-over-v3 "$V3_POLICY" v0.79.1 review:v2 integrate:v2 orchestrate:v2)"
run_audit "$c"
expect_status "a v3 policy with a pre-v3 skills pin is a mismatch" 1
expect_says "the mismatch says the policy is ahead of these skills" "ahead of these skills"
expect_not_says "the mismatch never sends a v3 policy back with copier update" "copier update"

# One skill from a pre-v3 pin beside current ones narrows the set to 2.
c="$(make_consumer narrowed-over-v2 "$V2_POLICY" v9.0.0 review:set integrate:v2)"
run_audit "$c"
expect_status "a set narrowed to version 2 still accepts a v2 policy" 0
c="$(make_consumer narrowed-over-v3 "$V3_POLICY" v9.0.0 review:set integrate:v2)"
run_audit "$c"
expect_status "a set narrowed to version 2 refuses a v3 policy" 1

# A mixed file is refused with the reader's message, never resolved.
mixed_v3="$TMPROOT/mixed-v3.toml"
# A real mixed file: a v2-era direct cap under a v3 rigor level, which only the
# shape markers reject (challenge round 1, finding 2).
awk '{ print } /^\[rigor\.light\]/ { print "challenge = 3" }' "$V3_POLICY" >"$mixed_v3"
moved_v3="$TMPROOT/moved-v3.toml"
cp "$V3_POLICY" "$moved_v3"
sed_inplace 's/^fix_pushes     = 4$/remediation    = 4/' "$moved_v3"
for row in "v2-mixed|$MIXED_POLICY|detected shape: mixed" \
    "v3-legacy-marker|$mixed_v3|[rigor.light].challenge" \
    "v3-moved-key|$moved_v3|remediation is renamed fix_pushes"; do
    name="${row%%|*}"
    rest="${row#*|}"
    src="${rest%%|*}"
    needle="${rest#*|}"
    c="$(make_consumer "set-over-$name" "$src" v9.0.0 review:set integrate:set)"
    run_audit "$c"
    expect_status "$name: a mixed policy under current skills is indeterminate" 2
    expect_says "$name: the refusal carries the reader's message" "$needle"
    expect_not_says "$name: it is never compatible" "status:          compatible"
done
set +e
out="$(node "$READER" detect --policy "$mixed_v3" --json 2>/dev/null)"
status=$?
set -e
expect_status "detect refuses a v3 file carrying an older-shape marker" 1
if printf '%s' "$out" | jq -e '.shape == "mixed" and (.markers | index("schema_version = 3")) != null' >/dev/null 2>&1; then
    ok "detect reports a v3 file with a legacy marker as mixed"
else
    bad "detect did not report a v3 file with a legacy marker as mixed"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi
set +e
out="$(node "$READER" detect --policy "$V3_POLICY" --json 2>/dev/null)"
status=$?
set -e
expect_status "detect accepts a v3 policy" 0
if printf '%s' "$out" | jq -e '.shape == "v3" and .policy_schema_version == 3 and .migration == null' >/dev/null 2>&1; then
    ok "detect reports shape v3, version 3, and no migration"
else
    bad "detect did not report a v3 policy as shape v3"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# A damaged version set is indeterminate, by the coherence invariant.
for row in 'both|{"skill":"review","policy_schema_versions":[2,3],"policy_schema_version":2}|declares both' \
    'empty|{"skill":"review","policy_schema_versions":[]}|non-empty array' \
    'string|{"skill":"review","policy_schema_versions":[2,"3"]}|non-empty array of JSON numbers' \
    'zero|{"skill":"review","policy_schema_versions":[0,3]}|must be positive'; do
    name="${row%%|*}"
    rest="${row#*|}"
    body="${rest%%|*}"
    needle="${rest#*|}"
    c="$(make_consumer "bad-set-$name" "$V2_POLICY" v9.0.0 review:set)"
    printf '%s\n' "$body" >"$c/.claude/skills/review/assets/policy-contract.json"
    run_audit "$c"
    expect_status "a $name version set is indeterminate" 2
    expect_says "the $name version set error says why" "$needle"
done

echo
echo "== consumer-pin-audit: challenge round 1 (harmon-devkit#2268) =="
# Finding 6: a mixed file gets a repair naming its stray keys, from the reader
# and from the audit, never "no usable schema version" or a tooling upgrade.
mixed_v2="$TMPROOT/mixed-v2.toml"
awk '{ print } /^\[rigor\.standard\]/ { print "shepherd = 3" }' "$V2_POLICY" >"$mixed_v2"
# A non-table review (review-r1-codex-verification-1): named as `review`, and
# the required schema_version and rigor_order are never offered for removal.
mixed_v2_review="$TMPROOT/mixed-v2-review.toml"
{
    printf 'review = ["codex"]\n'
    cat "$V2_POLICY"
} >"$mixed_v2_review"
for row in "v3|$mixed_v3|[rigor.light].challenge|schema_version 3" "v2|$mixed_v2|[rigor.standard].shepherd|schema_version 2" \
    "v2-review-array|$mixed_v2_review|older-shape (legacy or v1) keys: review —|schema_version 2"; do
    label="${row%%|*}"
    rest="${row#*|}"
    src="${rest%%|*}"
    rest="${rest#*|}"
    key="${rest%%|*}"
    version="${rest#*|}"
    c="$(make_consumer "repair-$label" "$src" v9.0.0 review:set integrate:set)"
    run_audit "$c"
    expect_status "a mixed $label policy is indeterminate" 2
    expect_says "the mixed $label refusal names the stray key" "$key"
    expect_says "the mixed $label refusal keeps the declared version" "remove those keys to keep $version"
    expect_not_says "the mixed $label refusal is not called versionless" "declares no usable schema version"
    expect_not_says "the mixed $label refusal never asks for a tooling upgrade" "upgrade the tooling"
done

# Finding 7: a reader that refuses (exit 1) while naming shape v3 is believed.
v3_refuse_reader="$TMPROOT/v3-refuse-reader.mjs"
cat >"$v3_refuse_reader" <<'READER'
if (process.argv[2] === "resolve") process.exit(3);
process.stdout.write(JSON.stringify({shape:"v3",policy_schema_version:3,migration:null}));
process.exit(1);
READER
c="$(make_consumer reader-v3-exit1 "$V3_POLICY" v9.0.0 review:set)"
run_audit "$c" --reader "$v3_refuse_reader"
expect_status "a reader that exits 1 with shape v3 is indeterminate" 2
expect_says "it says the exit status and the v3 shape contradict" "contradict"
expect_not_says "a refused v3 policy is never compatible" "status:          compatible"

# Finding 8: two concatenated objects are not one contract.
c="$(make_consumer two-docs "$V3_POLICY" v9.0.0 review:set)"
printf '{"skill":"review","policy_schema_version":2}\n{"skill":"review","policy_schema_version":3}\n' \
    >"$c/.claude/skills/review/assets/policy-contract.json"
run_audit "$c"
expect_status "a contract holding two JSON documents is indeterminate" 2
expect_says "the two-document error says one object is required" "exactly one JSON object"

# Finding 9: the published single version is the one matched, never the
# highest the skills accept.
for row in "$V2_POLICY|2" "$V3_POLICY|3"; do
    src="${row%%|*}"
    want="${row#*|}"
    c="$(make_consumer "published-$want" "$src" v9.0.0 review:set integrate:set)"
    run_audit "$c" --json
    if printf '%s' "$out" | jq -e --argjson want "$want" '.required_policy_schema_version == $want and .required_policy_schema_versions == [2, 3] and .status == "compatible"' >/dev/null 2>&1; then
        ok "a version-$want policy over current skills publishes required version $want and the set [2, 3]"
    else
        bad "a version-$want policy over current skills did not publish the matched version"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
done
c="$(make_consumer published-unmatched "$LEGACY_POLICY" v9.0.0 review:set)"
run_audit "$c" --json
if printf '%s' "$out" | jq -e '.required_policy_schema_version == null and .required_policy_schema_versions == [2, 3]' >/dev/null 2>&1; then
    ok "an unmatched policy under a two-version set publishes no single required version"
else
    bad "an unmatched policy under a two-version set published a single required version"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

echo
echo "== devflow-policy: every stage entry accepts v3 and stops it as indeterminate (harmon-devkit#2268) =="
# Criterion 1 at the one entry every stage resolves through, and criterion 4:
# the fix_pushes cap reaches the gates as `remediation`
# (readiness-gate.sh --remediation-cap). The cap is read at stageRounds, the
# one function drive-handoff.mjs takes its gate arguments from; while the reader
# still marks a v3 resolution indeterminate, requireStageResolution stops the
# stage first, so the mapping is proven here rather than through a gate run.
v3_caps="$TMPROOT/v3-caps.toml"
cp "$V3_POLICY" "$v3_caps"
# A fix_pushes value no other standard cap holds, so the mapping is proven.
sed_inplace 's/^fix_pushes     = 4$/fix_pushes     = 7/' "$v3_caps"
if READER_PATH="$READER" V3="$v3_caps" V2="$V2_POLICY" MIXED="$MIXED_POLICY" MOVED="$moved_v3" MIXED_V3="$mixed_v3" \
    node --input-type=module -e '
import { readFileSync } from "node:fs";
const m = await import(process.env.READER_PATH);
const { parseToml } = await import(new URL("./lib/toml-lite.mjs", "file://" + process.env.READER_PATH).href);
const load = (p) => parseToml(readFileSync(p, "utf8"));
const fails = [];
const check = (cond, msg) => { if (!cond) fails.push(msg); };
const v2 = m.resolveStagePolicy(load(process.env.V2));
check(v2.rounds && v2.policy_schema_version !== 3, "a v2 policy resolves for a stage");
check(m.stageRounds(v2).remediation === v2.rounds.remediation, "stageRounds keeps the v2 remediation cap");
try { m.resolveStagePolicy(load(process.env.V3)); fails.push("a v3 policy was handed to a stage"); }
catch (e) {
  check(e instanceof m.PolicyIndeterminate, "a v3 policy stops as PolicyIndeterminate, got " + e.constructor.name + ": " + e.message);
  check(/accepted/.test(e.message) && /#2263/.test(e.message) && !/#2268/.test(e.message), "the indeterminate message names the open issues only: " + e.message);
}
for (const [label, file, needle] of [["v2 mixed", process.env.MIXED, "detected shape: mixed"], ["v3 moved key", process.env.MOVED, "renamed fix_pushes"]]) {
  try { m.resolveStagePolicy(load(file)); fails.push(label + " was accepted"); }
  catch (e) {
    check(e instanceof m.PolicyError && !(e instanceof m.PolicyIndeterminate), label + " is refused, not indeterminate");
    check(e.message.includes(needle), label + " carries the reader message: " + e.message);
  }
}
// Finding 2: a mixed v3 candidate is refused before any governing resolution,
// under a v2 merge base and a v3 one alike, with the repair message.
for (const [label, base] of [["a v2 merge base", process.env.V2], ["a v3 merge base", process.env.V3], ["no merge base", null]]) {
  try {
    m.resolveStagePolicy(load(process.env.MIXED_V3), base ? { mergeBaseDoc: load(base) } : {});
    fails.push("a mixed v3 candidate under " + label + " was accepted");
  } catch (e) {
    check(e instanceof m.PolicyError && !(e instanceof m.PolicyIndeterminate), "a mixed v3 candidate under " + label + " is refused, not indeterminate: " + e.message);
    check(e.message.includes("[rigor.light].challenge") && e.message.includes("remove those keys"), "the mixed v3 refusal under " + label + " names the stray key: " + e.message);
  }
}
// Round 2, finding 5: a mixed v3 merge base is history — named with its stray
// keys, never told to change.
try { m.resolveStagePolicy(load(process.env.V2), { mergeBaseDoc: load(process.env.MIXED_V3) }); fails.push("a mixed v3 merge base was accepted"); }
catch (e) {
  check(e.message.includes("merge-base .devflow.toml mixes shapes") && e.message.includes("[rigor.light].challenge"), "a mixed v3 merge base is named with its stray key: " + e.message);
  check(!e.message.includes("remove those keys") && !e.message.includes("must be schema_version"), "a mixed v3 merge base gets no change instruction: " + e.message);
}
const v3 = m.resolvePolicy(load(process.env.V3), { acceptSchemaV3: true });
const caps = m.stageRounds(v3);
check(caps.remediation === 7 && caps.remediation === v3.run.rounds.fix_pushes.value, "fix_pushes reaches the gates as remediation, got " + JSON.stringify(caps));
check(caps.integration === v3.run.rounds.integration.value && caps.integration_exempt === caps.integration, "integration and its derived exempt cap carry over");
check(!("fix_pushes" in caps), "no stage-facing cap is named fix_pushes");
let stopped = false;
try { m.requireStageResolution(v3); } catch (e) { stopped = e instanceof m.PolicyIndeterminate; }
check(stopped, "requireStageResolution stops a v3 projection");
if (fails.length) { console.error(fails.join("\n")); process.exit(1); }
' 2>"$TMPROOT/stage-entry.err"; then
    ok "resolveStagePolicy accepts v2, stops v3 as indeterminate, refuses mixed; fix_pushes reaches the gates as remediation"
else
    bad "the stage entry point: $(cat "$TMPROOT/stage-entry.err")"
fi

echo
echo "== no skill decodes a policy table by hand (harmon-devkit#2268) =="
# The reader (devflow-policy.mjs) is the one place a .devflow.toml table is
# read. Every other skill asset hands a parsed document to it unread, reaches
# round caps through stageRounds, and never names a v3-only key or calls
# resolvePolicy itself (stages use resolveStagePolicy). A file listed here
# reads or parses the policy only to pass the document straight to the reader:
#   dev-flow-exit.mjs        -> resolveStagePolicy (branch and merge-base docs)
#   dispatch-preflight.mjs   -> resolveStagePolicy
#   record-pass.sh           -> resolveStagePolicy (readBranchPolicy docs)
#   tier-inputs.mjs          -> policyCatalog (readBranchPolicy doc)
#   intake.mjs               -> resolveStagePolicy, policyCatalog (readBranchPolicy doc)
#   gate-runner.mjs          -> isV3Policy, requireOperatingV2, resolveV2, resolveV3 (no stage: it takes only the resolved gates and costs, so not resolveStagePolicy, which stops at v3 on purpose)
#   lib/toml-lite.mjs        -> defines parseToml
POLICY_READ_ALLOWED="dev-flow-support/assets/lib/toml-lite.mjs
dev-flow-support/assets/dev-flow-exit.mjs
dev-flow-support/assets/gate-runner.mjs
orchestrate/assets/dispatch-preflight.mjs
orchestrate/assets/intake.mjs
review/assets/record-pass.sh
dev-flow-support/assets/tier-inputs.mjs"
# scan_skill_assets ROOT — scan every non-test asset under ROOT (an ai/skills
# tree) and print one line per violation: `<rule> <skill>/assets/<path>`.
# NUL-delimited, so a path with whitespace is one path.
scan_skill_assets() {
    local root="$1" abs f
    while IFS= read -r -d '' abs; do
        # <category>/<skill>/assets/... -> <skill>/assets/...
        f="${abs#"$root/"}"
        f="${f#*/}"
        [ "$f" = dev-flow-support/assets/devflow-policy.mjs ] && continue
        if grep -Eq 'parseToml\(|readBranchPolicy\(|tomllib|tomli|toml\.load' "$abs"; then
            case "
$POLICY_READ_ALLOWED
" in
            *"
$f
"*) ;;
            *) printf 'reads-policy %s\n' "$f" ;;
            esac
        fi
        if grep -Eq 'fix_pushes|acceptSchemaV3' "$abs"; then
            printf 'v3-vocabulary %s\n' "$f"
        fi
        # Any call, `reader.resolvePolicy(` included.
        if grep -Eq '(^|[^A-Za-z0-9_])resolvePolicy[[:space:]]*\(' "$abs"; then
            printf 'direct-resolve %s\n' "$f"
        fi
    done < <(find "$root" -path '*/assets/*' -type f \( -name '*.mjs' -o -name '*.js' -o -name '*.sh' -o -name '*.py' \) ! -name 'test-*' -print0)
}
# The scan must fail on a planted decoder before its silence on the real tree
# means anything: one planted file per rule, one with a space in its path.
planted="$TMPROOT/planted-skills"
mkdir -p "$planted/universal/demo/assets/with space"
printf 'const d = parseToml(text); console.log(d.rigor);\n' >"$planted/universal/demo/assets/with space/decoder.mjs"
printf 'const cap = r.run.rounds.fix_pushes.value;\n' >"$planted/universal/demo/assets/vocab.mjs"
printf 'const r = reader.resolvePolicy(doc, {});\n' >"$planted/universal/demo/assets/direct.sh"
printf 'import tomllib\npolicy = tomllib.load(open(".devflow.toml", "rb"))\n' >"$planted/universal/demo/assets/decoder.py"
planted_out="$(scan_skill_assets "$planted")"
for want in "reads-policy demo/assets/with space/decoder.mjs" "v3-vocabulary demo/assets/vocab.mjs" "direct-resolve demo/assets/direct.sh" "reads-policy demo/assets/decoder.py"; do
    case "
$planted_out
" in
    *"
$want
"*) found=yes ;;
    *) found=no ;;
    esac
    if [ "$found" = yes ]; then
        ok "the scan catches a planted violation: $want"
    else
        bad "the scan missed a planted violation: $want (scan printed: ${planted_out:-nothing})"
    fi
done
asset_count="$(find "$repo/ai/skills" -path '*/assets/*' -type f \( -name '*.mjs' -o -name '*.js' -o -name '*.sh' -o -name '*.py' \) ! -name 'test-*' | wc -l | tr -d ' ')"
[ "$asset_count" -gt 0 ] || bad "the hand-decoding scan found no skill assets at all"
real_out="$(scan_skill_assets "$repo/ai/skills")"
if [ -z "$real_out" ]; then
    ok "no skill asset outside the reader reads the policy, names v3 vocabulary, or calls resolvePolicy ($asset_count assets scanned)"
else
    bad "skill assets decode the policy outside the reader: $(printf '%s' "$real_out" | paste -sd';' -)"
fi
for f in dev-flow-support/assets/dev-flow-exit.mjs review/assets/record-pass.sh orchestrate/assets/dispatch-preflight.mjs integrate/assets/drive-handoff.mjs; do
    if grep -Eq 'resolveStagePolicy|stageRounds' "$repo/ai/skills/universal/$f"; then
        ok "$f reaches the policy through the stage entry"
    else
        bad "$f does not reach the policy through resolveStagePolicy or stageRounds"
    fi
done
if grep -Eq 'policy\??\.rounds' "$repo/ai/skills/universal/integrate/assets/drive-handoff.mjs"; then
    bad "drive-handoff.mjs reads policy.rounds itself instead of stageRounds"
else
    ok "drive-handoff.mjs reads no round cap by hand"
fi

echo
echo "consumer-pin-audit tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
