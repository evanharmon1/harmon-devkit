#!/usr/bin/env bash
# `verify` and the required Build workflow run their `test:*` targets through
# ONE aggregate Taskfile task (test:suite) and the project's own test tier
# through `task test` or its disjoint CI groups, so local and CI cannot drift
# (harmon-init#962, #1461, #1681). This is the whole guard: it fails when the
# Build workflow's repo-guards job stops calling `task ci:repo-guards`, when
# that task stops calling `test:suite`, when the project
# test jobs stop covering the project tier, when `verify` stops calling either, or
# when `verify` gains a `test:*` entry of its own that the workflow would never
# run. Plain text only — a block is the lines from its key to the next key at
# the same two-space indent; no YAML or shell is parsed, and `task` itself is
# not needed.
#
# It also holds the batch-branch contract (docs/guides/devflow.md, "Batch
# branches in CI"): the Build workflow runs for `batch/**`, its browser jobs do
# not, the aggregate accepts exactly those skips, and a batch result never
# carries the name the default branch requires.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workflow="${repo}/.github/workflows/build.yml"
taskfile="${repo}/Taskfile.yml"

fail() { # shell-robustness: ok — this reporter always exits 1
    echo "TEST FAIL: $*" >&2
    exit 1
}

# block FILE KEY — the two-space-indented `KEY:` entry's lines (a Taskfile task
# or a workflow job): up to the next line indented exactly two spaces.
block() {
    awk -v key="$2" '
        $0 ~ "^  " key ":[[:space:]]*$" { on = 1; next }
        on && /^  [^ #]/ { exit }
        on' "$1"
}

# An uncommented `run: task ci:repo-guards` step inside the `repo-guards` job (a comment
# starts with `#`, so it can never satisfy the anchor; another job cannot
# satisfy it either).
workflow_calls_repo_guards() {
    block "$1" repo-guards | grep -E '^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]+task ci:repo-guards[[:space:]]*$' >/dev/null || return 1
    block "$1" verify | grep -E '^[[:space:]]+needs:.*(\[|,)[[:space:]]*repo-guards[[:space:]]*(,|\])' >/dev/null || return 1
    block "$1" verify | grep -Ev '^[[:space:]]*#' | grep -F 'REPO_GUARDS_RESULT: ${{ needs.repo-guards.result }}' >/dev/null || return 1
    block "$1" verify | grep -E '^[[:space:]]*(-[[:space:]]+)?run:' | grep -F '"repo-guards=${REPO_GUARDS_RESULT}"' >/dev/null
}

# workflow_jobs WORKFLOW — every job id, one per line.
workflow_jobs() {
    awk '
        /^jobs:[[:space:]]*$/ { on = 1; next }
        on && /^[^ #]/ { exit }
        on && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
            sub(/^  /, "")
            sub(/:[[:space:]]*$/, "")
            print
        }' "$1"
}

# An uncommented `run: task test` step (that exact command — `task test:*`
# fails the end anchor) inside any job in the Build workflow (`build-test` in
# the template; `test`, `test-*`, `unit-tests`, or any other job name when a
# consumer names or splits the job differently). A comment starts with `#`, so
# it cannot satisfy the anchor.
workflow_calls_test() {
    local job
    while IFS= read -r job; do
        [ -n "$job" ] || continue
        if block "$1" "$job" | grep -E '^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]+task test[[:space:]]*$' >/dev/null; then
            return 0
        fi
    done < <(workflow_jobs "$1")
    return 1
}

# This repo runs the three project groups on independent runners. The shared
# group already runs in repo-guards. Require every local group in exactly one
# gated CI job and reject overlapping group members. The skills job pipes its
# one invocation through the group-timing filter (#2358) and nothing else.
skills_timing=' --verbose 2>&1 | python3 -u scripts/ci-skill-timings.py'

group_members() {
    block "$1" "$2" | awk '/^      - / { sub(/^      - (task: )?/, ""); print $1 }'
}

workflow_calls_project_groups() {
    local taskfile=$1 workflow=$2 group job target steps needs expected actual members
    expected=$(printf '%s\n' test:project:{contracts,helpers,shared,skills} | sort)
    actual=$(group_members "$taskfile" test | sort)
    [ "$actual" = "$expected" ] || return 1
    if block "$taskfile" test | grep -E '^    cmds:' >/dev/null; then return 1; fi
    group_members "$taskfile" test:suite | grep -Fx 'test:project:shared' >/dev/null || return 1
    needs=$(block "$workflow" verify | grep '^    needs:') || return 1
    for group in contracts helpers skills; do
        job=test-$group
        target=test:project:$group
        [ "$group" != skills ] || target+=$skills_timing
        steps=$(block "$workflow" "$job" | awk '/^      (- )?run: task / { sub(/^      (- )?run: task /, ""); print }')
        [ "$steps" = "$target" ] || return 1
        grep -Eq "(\[|,) *$job *(,|\])" <<<"$needs" || return 1
        block "$workflow" verify | grep -F "needs.$job.result" >/dev/null || return 1
    done
    members=$(
        group_members "$taskfile" test:suite | grep -vx 'test:project:shared'
        for group in contracts helpers shared skills; do
            group_members "$taskfile" "test:project:$group"
        done
    )
    [ -z "$(sort <<<"$members" | uniq -d)" ]
}

# The CI aggregate must call the same suite directly; checking only the
# workflow would miss deletion of the suite from the Taskfile aggregate.
repo_guards_runs_suite() {
    block "$1" ci:repo-guards | grep -E '^[[:space:]]+-[[:space:]]+task:[[:space:]]+test:suite[[:space:]]*$' >/dev/null
}

# `verify` itself lists `task: test:suite` — calling a leaf the suite also
# lists would pass a weaker check while the suite went unused.
verify_runs_suite() {
    block "$1" verify | grep -E '^[[:space:]]+-[[:space:]]+task:[[:space:]]+test:suite[[:space:]]*$' >/dev/null
}

# `verify` itself lists `task: test` (generated repos do; harmon-init's root
# Taskfile runs `task: test:template` instead).
verify_runs_test() {
    block "$1" verify | grep -E '^[[:space:]]+-[[:space:]]+task:[[:space:]]+test[[:space:]]*$' >/dev/null
}

# is_template_source_root TASKFILE — true only when TASKFILE lives in
# harmon-init's own template-source root (which carries `copier.yml` and
# `template/Taskfile.yml.jinja` beside `Taskfile.yml`), never in a generated
# consumer repository — even one that defines its own `template-test` job.
is_template_source_root() {
    local dir
    dir="$(dirname "$1")"
    [ -f "${dir}/copier.yml" ] && [ -f "${dir}/template/Taskfile.yml.jinja" ]
}

# unwired_non_node_scaffold TASKFILE — true only when `test` is still the
# unchanged non-Node scaffold stub (harmon-init#978): its body has the exact
# stub `echo` item and no other non-comment lines besides `desc:` and `cmds:`.
unwired_non_node_scaffold() {
    local stub='^[[:space:]]+-[[:space:]]+'\''echo "TODO: wire tests for this project \(see docs/architecture/tests\.md\); test files live in tests/"'\''[[:space:]]*$'
    block "$1" test | grep -E "$stub" >/dev/null || return 1
    ! block "$1" test | grep -Ev '^[[:space:]]*(#|$|desc:[[:space:]]|cmds:[[:space:]]*$)' | grep -Ev "$stub" >/dev/null
}

# project_test_tier_active TASKFILE WORKFLOW — true when the Build workflow
# must carry a `run: task test` step: every consumer repository (any repo
# outside the template-source root) except a fresh non-Node render that has no
# `build-test` job yet and whose `test` task is still the unchanged scaffold
# stub.
project_test_tier_active() {
    is_template_source_root "$1" && return 1
    grep -Eq '^  build-test:[[:space:]]*$' "$2" && return 0
    ! unwired_non_node_scaffold "$1"
}

# guard_test_tier TASKFILE WORKFLOW — enforce both halves of the project test
# tier contract (`run: task test` in the Build workflow when active, and
# `task: test` in `verify` for every consumer repository).
guard_test_tier() {
    if project_test_tier_active "$1" "$2"; then
        if [ -n "$(block "$1" test:project:shared)" ]; then
            workflow_calls_project_groups "$1" "$2" || fail "the CI project jobs must cover the local project test groups exactly once"
        else
            workflow_calls_test "$2" ||
                fail "the Build workflow no longer runs \`task test\` in a job — add an uncommented \`run: task test\` step rather than enumerating test:* targets in build.yml"
        fi
    fi
    if ! is_template_source_root "$1"; then
        verify_runs_test "$1" ||
            fail "\`verify\` no longer lists \`task: test\` itself"
    fi
}

# verify_has_no_stray_tests TASKFILE WORKFLOW — every `test:*` entry in
# `verify` must be the suite, or test:template when (and only when) the same
# build.yml defines the `template-test:` job it runs as. A repository without
# that job has no required step for test:template, so there it is stray like
# any other entry: it would run locally and in no required Build step, the
# drift this guard exists for.
verify_has_no_stray_tests() {
    local stray allowed='suite'
    if grep -Eq '^  template-test:[[:space:]]*$' "$2"; then
        allowed='(suite|template)'
    fi
    stray="$(block "$1" verify | grep -E '^[[:space:]]+-[[:space:]]+task:[[:space:]]+test:' |
        grep -Ev "task:[[:space:]]+test:${allowed}[[:space:]]*\$" || true)"
    [ -z "$stray" ] || {
        echo "$stray" >&2
        return 1
    }
}

# event_branches WORKFLOW EVENT — the event's `branches:` entries, one per line,
# from either the inline or the list form.
event_branches() {
    block "$1" "$2" | awk '
        function item(value) {
            gsub(/["\047[:space:]]/, "", value)
            if (value != "") print value
        }
        /^[[:space:]]*#/ { next }
        { sub(/[[:space:]]#.*$/, "") }
        /^    branches:/ {
            on = 1
            sub(/^    branches:/, "")
            gsub(/\[|\]/, "")
            count = split($0, items, ",")
            for (i = 1; i <= count; i++) item(items[i])
            next
        }
        on && /^[[:space:]]+-[[:space:]]/ { sub(/^[[:space:]]+-/, ""); item($0); next }
        { on = 0 }'
}

# The only expression that may select a batch run: the event's own ref fields.
batch_event="github.event_name == 'pull_request' && startsWith(github.base_ref, 'batch/') || github.event_name == 'push' && startsWith(github.ref, 'refs/heads/batch/')"
batch_clause="needs.changes.outputs.batch != 'true' &&"

# job_condition WORKFLOW JOB — the job's own `if:`, down to its next key. This
# awk and job_needs' read to the end: one that exits early can kill block with
# SIGPIPE, and pipefail then fails the check on a correct workflow.
job_condition() {
    block "$1" "$2" | awk '
        seen && /^    [^ ]/ { on = 0 }
        !seen && /^    if:/ { seen = on = 1 }
        on'
}

# job_needs WORKFLOW JOB — the job's inline `needs:` list, space-separated.
job_needs() {
    block "$1" "$2" | awk '
        !seen && /^    needs:/ { seen = 1; sub(/^    needs:/, ""); gsub(/[],[]/, " "); print }'
}

skips_on_batch() {
    job_condition "$1" "$2" | sed 's/^[[:space:]]*//' | grep -Fx "$batch_clause" >/dev/null
}

# guard_batch WORKFLOW — the Build workflow's side of the batch contract.
guard_batch() {
    local event job needs required='' accepted binding
    for event in push pull_request; do
        event_branches "$1" "$event" | grep -Fx 'batch/**' >/dev/null ||
            fail "the Build workflow no longer runs on ${event} for batch/** — a lane pull request or a broken batch tip would go untested"
        event_branches "$1" "$event" | grep -Fx 'main' >/dev/null ||
            fail "the Build workflow no longer runs on ${event} for main — its required verify would never start"
    done
    job_condition "$1" verify | grep -Fx '    if: always()' >/dev/null ||
        fail "the aggregate no longer has \`if: always()\` — it would be skipped with the browser jobs, and a skipped required check counts as passed"
    block "$1" verify | grep -Fx "    name: \${{ (${batch_event}) && 'verify-batch' || 'verify' }}" >/dev/null ||
        fail "the aggregate no longer reports a batch run as verify-batch — a batch result without browser jobs would satisfy the default branch's required verify on the same commit"
    needs="$(job_needs "$1" verify)"
    while IFS= read -r job; do
        case "$job" in
        e2e | lighthouse | render-parity | a11y)
            skips_on_batch "$1" "$job" ||
                fail "the ${job} job runs on a batch run — its \`if:\` needs the line: ${batch_clause}"
            block "$1" changes | grep -Fx "      batch: \${{ ${batch_event} }}" >/dev/null ||
                fail "the changes job's batch output is not decided by the event's own ref fields alone"
            [[ " $needs " != *" $job "* ]] || required="${required:+$required }${job}"
            ;;
        *)
            ! skips_on_batch "$1" "$job" ||
                fail "the ${job} job skips on a batch run, but only the browser jobs may"
            ;;
        esac
    done < <(workflow_jobs "$1")
    accepted="$(block "$1" verify | sed -n 's/^          BATCH_SKIP_JOBS: "\(.*\)"[[:space:]]*$/\1/p')"
    [ "$accepted" = "$required" ] ||
        fail "BATCH_SKIP_JOBS is '${accepted}', but the aggregate needs these batch-skipped jobs: '${required}'"
    [ -n "$accepted" ] || return 0
    for binding in 'CI_BASE_REF: ${{ github.base_ref }}' 'CI_REF: ${{ github.ref }}'; do
        block "$1" verify | grep -Fx "          ${binding}" >/dev/null ||
            fail "the aggregate no longer sets \`${binding}\` — the helper could not tell a batch run from any other"
    done
}

# guard_preview WORKFLOW — Preview deploys run once, on the batch pull request.
guard_preview() {
    local branches
    branches="$(event_branches "$1" pull_request)"
    [ -n "$branches" ] || fail "the Preview workflow has no pull_request branch filter, so it would deploy every lane"
    ! grep -E '^(batch|\*)' <<<"$branches" >/dev/null ||
        fail "the Preview workflow runs for pull requests into batch branches"
}

# guard_codeql WORKFLOW — CodeQL scans a lane: no pull_request branch filter, or
# one that names batch/**.
guard_codeql() {
    local branches
    grep -E '^  pull_request:' "$1" >/dev/null || fail "CodeQL no longer runs on pull requests"
    branches="$(event_branches "$1" pull_request)"
    [ -z "$branches" ] || grep -Fx 'batch/**' <<<"$branches" >/dev/null ||
        fail "CodeQL no longer runs for pull requests into batch/**"
}

[ -f "$workflow" ] || fail "${workflow} not found"
[ -f "$taskfile" ] || fail "${taskfile} not found"
workflow_calls_repo_guards "$workflow" ||
    fail "the Build workflow's repo-guards job no longer runs \`task ci:repo-guards\` in a step — add it back rather than listing test:* targets in build.yml"
repo_guards_runs_suite "$taskfile" ||
    fail "\`ci:repo-guards\` no longer lists \`task: test:suite\` itself"
guard_test_tier "$taskfile" "$workflow"
verify_runs_suite "$taskfile" ||
    fail "\`verify\` no longer lists \`task: test:suite\` itself"
verify_has_no_stray_tests "$taskfile" "$workflow" ||
    fail "\`verify\` lists the test:* entries above directly — add them to test:suite instead, or the Build workflow never runs them"

guard_batch "$workflow"
preview="${repo}/.github/workflows/deploy-preview.yml"
[ ! -f "$preview" ] || guard_preview "$preview"
codeql="${repo}/.github/workflows/codeql.yml"
[ ! -f "$codeql" ] || guard_codeql "$codeql"

# Planted cases: every check above must be able to fail.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

grep -Ev 'run:[[:space:]]+task ci:repo-guards' "$workflow" >"${scratch}/removed.yml"
! workflow_calls_repo_guards "${scratch}/removed.yml" ||
    fail "planted case: a workflow without the aggregate step still passed"
printf '%s\n' 'jobs:' '  repo-guards:' '    steps:' '      # - run: task ci:repo-guards' '  security:' '    steps:' >"${scratch}/commented.yml"
! workflow_calls_repo_guards "${scratch}/commented.yml" ||
    fail "planted case: a commented-out aggregate step still passed"
printf '%s\n' 'jobs:' '  repo-guards:' '    steps:' '      - run: task check' \
    '  security:' '    steps:' '      - run: task ci:repo-guards' >"${scratch}/moved.yml"
! workflow_calls_repo_guards "${scratch}/moved.yml" ||
    fail "planted case: the aggregate step in another job still passed"
printf '%s\n' 'jobs:' '  repo-guards:' '    steps:' '      - run: task ci:repo-guards' '  security:' '    steps:' >"${scratch}/ok.yml"
printf '%s\n' '  verify:' '    needs: [repo-guards, security]' '    steps:' \
    '      - env:' '          REPO_GUARDS_RESULT: ${{ needs.repo-guards.result }}' \
    '        run: ./scripts/verify-ci-results.sh "repo-guards=${REPO_GUARDS_RESULT}"' >>"${scratch}/ok.yml"
workflow_calls_repo_guards "${scratch}/ok.yml" ||
    fail "planted case: a repo-guards job that runs the aggregate step was rejected"

printf '%s\n' 'jobs:' '  lint:' '    steps:' '      - run: task check' \
    '  repo-guards:' '    steps:' '      - run: task ci:repo-guards' \
    '  verify:' '    needs: [lint, repo-guards, security]' '    steps:' \
    '      - env:' '          REPO_GUARDS_RESULT: ${{ needs.repo-guards.result }}' \
    '        run: ./scripts/verify-ci-results.sh "repo-guards=${REPO_GUARDS_RESULT}"' >"${scratch}/split.yml"
workflow_calls_repo_guards "${scratch}/split.yml" ||
    fail "planted case: a suite feeding the required verify aggregate was rejected"
grep -v '^    needs:' "${scratch}/split.yml" >"${scratch}/ungated.yml"
! workflow_calls_repo_guards "${scratch}/ungated.yml" ||
    fail "planted case: an ungated repo-guards job still passed"
grep -v 'REPO_GUARDS_RESULT:' "${scratch}/split.yml" >"${scratch}/missing-result.yml"
! workflow_calls_repo_guards "${scratch}/missing-result.yml" ||
    fail "planted case: a suite whose result is not captured still passed"
grep -v 'run: ./scripts/verify-ci-results.sh' "${scratch}/split.yml" >"${scratch}/unused-result.yml"
! workflow_calls_repo_guards "${scratch}/unused-result.yml" ||
    fail "planted case: a suite whose result is not checked still passed"
sed 's/REPO_GUARDS_RESULT:/# REPO_GUARDS_RESULT:/' "${scratch}/split.yml" >"${scratch}/commented-result.yml"
! workflow_calls_repo_guards "${scratch}/commented-result.yml" ||
    fail "planted case: a commented-out result capture still passed"
sed 's/run: .\/scripts\/verify-ci-results.sh/# run: .\/scripts\/verify-ci-results.sh/' "${scratch}/split.yml" >"${scratch}/commented-check.yml"
! workflow_calls_repo_guards "${scratch}/commented-check.yml" ||
    fail "planted case: a commented-out result check still passed"

if project_test_tier_active "$taskfile" "$workflow"; then
    if [ -n "$(block "$taskfile" test:project:shared)" ]; then
        sed '/run: task test:project:helpers/d' "$workflow" >"${scratch}/removed-group.yml"
        ! workflow_calls_project_groups "$taskfile" "${scratch}/removed-group.yml" ||
            fail "planted case: CI omitted a project group"
        sed '/^  test:project:helpers:/,/^  test:project:skills:/ s/^    deps:$/&\
      - test:result-schemas/' "$taskfile" >"${scratch}/overlap.Taskfile"
        ! workflow_calls_project_groups "${scratch}/overlap.Taskfile" "$workflow" ||
            fail "planted case: repo-guards and the helpers job both ran result-schemas"
        sed 's/run: task test:project:skills .*/run: task test:project:skills/' "$workflow" >"${scratch}/untimed.yml"
        ! workflow_calls_project_groups "$taskfile" "${scratch}/untimed.yml" ||
            fail "planted case: the skills job lost its group timings"
        sed 's/run: task test:project:skills .*/run: task test:project:skills --verbose | python3 -u scripts\/ci-skill-timings.py; task test:project:contracts/' \
            "$workflow" >"${scratch}/extra-skills-step.yml"
        ! workflow_calls_project_groups "$taskfile" "${scratch}/extra-skills-step.yml" ||
            fail "planted case: the skills step ran more than its group"
    fi
    grep -Ev 'run:[[:space:]]+task test([[:space:]]|$)' "$workflow" >"${scratch}/test-removed-live.yml"
    ! workflow_calls_test "${scratch}/test-removed-live.yml" ||
        fail "planted case: the live workflow without its task test step still passed"
fi
printf '%s\n' 'jobs:' '  build-test:' '    steps:' '      - run: task build' '      - run: task validate' \
    '  security:' '    steps:' >"${scratch}/test-removed.yml"
! workflow_calls_test "${scratch}/test-removed.yml" ||
    fail "planted case: a workflow without the project test step still passed"
printf '%s\n' 'jobs:' '  build-test:' '    steps:' '      # - run: task test' \
    '  security:' '    steps:' >"${scratch}/test-commented.yml"
! workflow_calls_test "${scratch}/test-commented.yml" ||
    fail "planted case: a commented-out project test step still passed"
printf '%s\n' 'jobs:' '  build-test:' '    steps:' '      - run: task test:unit' \
    '  security:' '    steps:' >"${scratch}/test-leaf.yml"
! workflow_calls_test "${scratch}/test-leaf.yml" ||
    fail "planted case: a project test job running only a test:* target instead of task test still passed"
printf '%s\n' 'jobs:' '  build-test:' '    steps:' '      - run: task test' \
    '  security:' '    steps:' >"${scratch}/test-ok.yml"
workflow_calls_test "${scratch}/test-ok.yml" ||
    fail "planted case: a build-test job that runs task test was rejected"
printf '%s\n' 'jobs:' '  unit-tests:' '    steps:' '      - run: task test' \
    '  security:' '    steps:' >"${scratch}/test-arbitrary-job-ok.yml"
workflow_calls_test "${scratch}/test-arbitrary-job-ok.yml" ||
    fail "planted case: an arbitrarily named job (unit-tests) that runs task test was rejected"

printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: check' '      - task: test:suite' '      - task: test' \
    '  test:' '    # TODO: wire tests for this project' '    cmds:' '      - ./scripts/test-unit.sh' >"${scratch}/wired-test.Taskfile"
project_test_tier_active "${scratch}/wired-test.Taskfile" "${scratch}/ok.yml" ||
    fail "planted case: a Taskfile with a wired test task was not treated as active"
verify_runs_test "${scratch}/wired-test.Taskfile" ||
    fail "planted case: a verify block that runs task: test was rejected"
printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: check' '      - task: test:suite' \
    '  test:' '    cmds:' '      - ./scripts/test-unit.sh' >"${scratch}/verify-no-test.Taskfile"
! verify_runs_test "${scratch}/verify-no-test.Taskfile" ||
    fail "planted case: a verify block without task: test still passed"
printf '%s\n' 'jobs:' '  repo-guards:' '    steps:' '      - run: task ci:repo-guards' \
    '  template-test:' '    steps:' '      - run: task test:template' >"${scratch}/consumer-template-test.yml"
project_test_tier_active "${scratch}/wired-test.Taskfile" "${scratch}/consumer-template-test.yml" ||
    fail "planted case: a consumer workflow defining template-test was misclassified as the template-source root"
! (guard_test_tier "${scratch}/wired-test.Taskfile" "${scratch}/consumer-template-test.yml") 2>/dev/null ||
    fail "planted case: a consumer with a template-test job and no task test step still passed"
printf '%s\n' 'jobs:' '  repo-guards:' '    steps:' '      - run: task ci:repo-guards' \
    '  template-test:' '    steps:' '      - run: task test:template' \
    '  unit-tests:' '    steps:' '      - run: task test' >"${scratch}/consumer-template-test-with-unit.yml"
! (guard_test_tier "${scratch}/verify-no-test.Taskfile" "${scratch}/consumer-template-test-with-unit.yml") 2>/dev/null ||
    fail "planted case: a consumer with a template-test job and verify missing task: test still passed"
! (guard_test_tier "${scratch}/verify-no-test.Taskfile" "${scratch}/consumer-template-test.yml") 2>/dev/null ||
    fail "planted case: a consumer with a template-test job missing both task test and verify task: test still passed"
printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: check' '      - task: test:suite' '      - task: test' \
    '  test:' '    cmds:' '      - '\''echo "TODO: wire tests for this project (see docs/architecture/tests.md); test files live in tests/"'\''' >"${scratch}/unwired-test.Taskfile"
! project_test_tier_active "${scratch}/unwired-test.Taskfile" "${scratch}/ok.yml" ||
    fail "planted case: an unwired non-Node scaffold Taskfile without build-test was treated as active"
project_test_tier_active "${scratch}/unwired-test.Taskfile" "${scratch}/test-removed.yml" ||
    fail "planted case: a workflow with build-test was not treated as active"

printf '%s\n' 'jobs:' '  repo-guards:' '    steps:' '      - run: task ci:repo-guards' '  template-test:' '    steps:' >"${scratch}/with-matrix.yml"
printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: check' '      - task: test:suite' '      - task: test:template' \
    '  test:suite:' '    cmds:' '      - task: test:verify-ci-parity' >"${scratch}/ok.Taskfile"
verify_runs_suite "${scratch}/ok.Taskfile" && verify_has_no_stray_tests "${scratch}/ok.Taskfile" "${scratch}/with-matrix.yml" ||
    fail "planted case: a verify that runs the suite (+ test:template, with the template-test job present) was rejected"
mkdir -p "${scratch}/template-root/template"
: >"${scratch}/template-root/copier.yml"
: >"${scratch}/template-root/template/Taskfile.yml.jinja"
cp "${scratch}/ok.Taskfile" "${scratch}/template-root/Taskfile.yml"
is_template_source_root "${scratch}/template-root/Taskfile.yml" ||
    fail "planted case: a template-source root (copier.yml + template/Taskfile.yml.jinja) was not recognized"
! project_test_tier_active "${scratch}/template-root/Taskfile.yml" "${scratch}/with-matrix.yml" ||
    fail "planted case: the template-source root was treated as a consumer project test tier"
! verify_has_no_stray_tests "${scratch}/ok.Taskfile" "${scratch}/ok.yml" 2>/dev/null ||
    fail "planted case: a direct test:template in verify passed although the workflow has no template-test job"
printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: check' '      - task: test:verify-ci-parity' \
    '  test:suite:' '    cmds:' '      - task: test:verify-ci-parity' >"${scratch}/leaf.Taskfile"
! verify_runs_suite "${scratch}/leaf.Taskfile" ||
    fail "planted case: a verify calling a suite member instead of the suite still passed"
printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: check' '      - echo no suite here' \
    '  test:suite:' '    cmds:' '      - task: test:suite-ish' >"${scratch}/drifted.Taskfile"
! verify_runs_suite "${scratch}/drifted.Taskfile" ||
    fail "planted case: a verify that does not run the suite still passed"
printf '%s\n' 'tasks:' '  verify:' '    cmds:' '      - task: test:suite' '      - task: test:renovate-config' \
    '  test:suite:' '    cmds:' '      - task: test:verify-ci-parity' >"${scratch}/stray.Taskfile"
! verify_has_no_stray_tests "${scratch}/stray.Taskfile" "${scratch}/with-matrix.yml" 2>/dev/null ||
    fail "planted case: a verify with a direct test:* entry still passed"

printf '%s\n' 'tasks:' '  ci:repo-guards:' '    cmds:' '      - task: test:suite' >"${scratch}/guards.Taskfile"
repo_guards_runs_suite "${scratch}/guards.Taskfile" || fail "planted case: CI aggregate suite call rejected"
grep -v 'task: test:suite' "${scratch}/guards.Taskfile" >"${scratch}/guards-removed.Taskfile"
! repo_guards_runs_suite "${scratch}/guards-removed.Taskfile" || fail "planted case: CI aggregate without suite call passed"

# The timing filter and its workflow wiring (pipefail, a real concurrent
# fixture with a failing task, the excluded aggregate).
python3 "${repo}/scripts/test-ci-skill-timings.py" ||
    fail "scripts/test-ci-skill-timings.py failed"
# Batch contract, on a fixture that carries every browser job: guard_batch above
# already judged the live workflow, whose layout and job names are its own.
batch_fixture() {
    local job
    printf '%s\n' 'on:' '  push:' '    branches:' '      - main' '      - "batch/**"' \
        '  pull_request:' '    branches: [main, "batch/**"] # lanes' '  workflow_dispatch:' 'jobs:' \
        '  changes:' '    outputs:' "      batch: \${{ ${batch_event} }}" \
        '  build-test:' '    if: >-' '      !cancelled()' '    steps:'
    for job in e2e lighthouse render-parity a11y; do
        printf '%s\n' "  ${job}:" '    if: >-' '      !cancelled() &&' "      ${batch_clause}" \
            "      github.event_name != 'x'" '    steps:'
    done
    printf '%s\n' '  verify:' "    name: \${{ (${batch_event}) && 'verify-batch' || 'verify' }}" \
        '    if: always()' '    needs: [changes, build-test, e2e, lighthouse, render-parity]' '    env:' \
        '          BATCH_SKIP_JOBS: "e2e lighthouse render-parity"' \
        '          CI_BASE_REF: ${{ github.base_ref }}' '          CI_REF: ${{ github.ref }}'
}
fixture="${scratch}/batch.yml"
mutant="${scratch}/batch-mutant.yml"
# rejects_batch LABEL — the mutation must have changed something and must fail.
rejects_batch() {
    ! cmp -s "$mutant" "$fixture" || fail "planted batch case changed nothing: $1"
    ! (guard_batch "$mutant") 2>/dev/null || fail "planted case: $1 still passed"
}
batch_fixture >"$fixture"
(guard_batch "$fixture") || fail "planted case: a correct batch workflow was rejected"
# A verify job longer than a pipe holds (up to 1 MiB on Linux with 64 KiB
# pages): a reader that exits early always kills the writer here, where a short
# job fails only now and then.
{
    cat "$fixture"
    awk 'BEGIN { for (i = 0; i < 24000; i++) print "      # padding so that the job does not fit in one pipe buffer" }'
} >"${scratch}/batch-long.yml"
for reader in job_condition job_needs; do
    "$reader" "${scratch}/batch-long.yml" verify >/dev/null ||
        fail "planted case: ${reader} stopped reading a long job early"
done
(guard_batch "${scratch}/batch-long.yml") || fail "planted case: a correct batch workflow with a long verify job was rejected"
for event in push pull_request; do
    awk -v event="$event" '
        /^  [^ #]/ { on = ($0 ~ "^  " event ":") }
        on && /^      - "batch/ { next }
        on { sub(/, "batch\/\*\*"/, "") }
        { print }' "$fixture" >"$mutant"
    rejects_batch "a Build workflow without the batch/** ${event} trigger"
    awk -v event="$event" '
        /^  [^ #]/ { on = ($0 ~ "^  " event ":") }
        on { sub(/^      - main$/, "      - develop"); sub(/\[main,/, "[develop,") }
        { print }' "$fixture" >"$mutant"
    rejects_batch "a Build workflow without the main ${event} trigger"
done
for job in e2e lighthouse render-parity a11y; do
    awk -v job="$job" -v clause="$batch_clause" '
        /^  [^ #]/ { on = ($0 ~ "^  " job ":") }
        on && index($0, clause) { next }
        { print }' "$fixture" >"$mutant"
    rejects_batch "a ${job} job that runs on a batch run"
done
grep -v "&& 'verify-batch' ||" "$fixture" >"$mutant"
rejects_batch "a batch run reporting as the default branch's verify"
grep -v '^    if: always()' "$fixture" >"$mutant"
rejects_batch "an aggregate that is skipped with the browser jobs"
grep -v '^      batch: ' "$fixture" >"$mutant"
rejects_batch "a missing batch output"
sed "s/startsWith(github.base_ref, 'batch\/')/contains(github.event.pull_request.title, 'batch')/" "$fixture" >"$mutant"
rejects_batch "a batch run decided by a pull request title"
sed '/BATCH_SKIP_JOBS: /s/e2e//' "$fixture" >"$mutant"
rejects_batch "an aggregate that rejects the e2e batch skip"
sed '/BATCH_SKIP_JOBS: /s/e2e/build-test e2e/' "$fixture" >"$mutant"
rejects_batch "an aggregate that accepts a skipped build-test"
sed '/^          CI_BASE_REF: /s/github\.base_ref/github.head_ref/' "$fixture" >"$mutant"
rejects_batch "an aggregate that reads the head branch as the base"
grep -v '^          CI_REF: ' "$fixture" >"$mutant"
rejects_batch "an aggregate without the pushed ref"

# batch_aggregate EVENT BASE_REF REF JOB=RESULT... — the helper's verdict.
batch_aggregate() {
    local event="$1" base="$2" ref="$3"
    shift 3
    CI_EVENT_NAME="$event" CI_BASE_REF="$base" CI_REF="$ref" EXPECTED_RESULT=success DOCS_ONLY=false \
        BATCH_SKIP_JOBS='e2e lighthouse render-parity' \
        "${repo}/scripts/verify-ci-results.sh" "$@" >/dev/null 2>&1
}
skips=(e2e=skipped lighthouse=skipped render-parity=skipped)
while read -r event base ref; do
    batch_aggregate "$event" "${base#-}" "$ref" changes=success build-test=success "${skips[@]}" ||
        fail "the aggregate rejected the deliberate skips of a batch ${event}"
    ! batch_aggregate "$event" "${base#-}" "$ref" changes=success build-test=skipped "${skips[@]}" ||
        fail "the aggregate accepted a skipped build-test on a batch ${event}"
    ! batch_aggregate "$event" "${base#-}" "$ref" changes=failure build-test=success "${skips[@]}" ||
        fail "the aggregate accepted a failed changes job behind the browser skips of a batch ${event}"
    ! batch_aggregate "$event" "${base#-}" "$ref" changes=success build-test=success e2e=failure ||
        fail "the aggregate accepted a failed e2e on a batch ${event}"
done <<'EVENTS'
pull_request batch/one refs/pull/1/merge
push - refs/heads/batch/one
EVENTS
while read -r event base ref; do
    ! batch_aggregate "$event" "${base#-}" "$ref" changes=success build-test=success e2e=skipped ||
        fail "the aggregate accepted a skipped e2e on ${event} (base '${base#-}', ref ${ref})"
done <<'EVENTS'
pull_request main refs/pull/1/merge
pull_request main refs/heads/batch/one
pull_request - refs/heads/batch/one
pull_request not-batch/one refs/pull/1/merge
pull_request batches refs/pull/1/merge
push - refs/heads/main
push - refs/tags/batch/one
push batch/one refs/heads/main
merge_group - refs/heads/gh-readonly-queue/main/pr-1
merge_group - refs/heads/batch/one
workflow_dispatch - refs/heads/batch/one
schedule - refs/heads/main
EVENTS
printf '%s\n' 'on:' '  pull_request:' '    branches:' '      - main' >"${scratch}/preview.yml"
(guard_preview "${scratch}/preview.yml") || fail "planted case: a Preview workflow for the default branch was rejected"
printf '%s\n' '      - "batch/**"' >>"${scratch}/preview.yml"
! (guard_preview "${scratch}/preview.yml") 2>/dev/null || fail "planted case: a Preview workflow for batch branches passed"
printf '%s\n' 'on:' '  pull_request:' '  push:' '    branches: [main]' >"${scratch}/codeql.yml"
(guard_codeql "${scratch}/codeql.yml") || fail "planted case: an unfiltered CodeQL workflow was rejected"
printf '%s\n' 'on:' '  pull_request:' '    branches: [main]' >"${scratch}/codeql.yml"
! (guard_codeql "${scratch}/codeql.yml") 2>/dev/null || fail "planted case: CodeQL limited to the default branch passed"

echo "test-verify-ci-parity: PASS"
