#!/usr/bin/env bash
# Exercise the workflows' actual shell blocks against offline GitHub fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/workflow-automation.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

fail() { # shell-robustness: ok — this reporter always exits 1
    echo "FAIL: $*" >&2
    [ ! -f "$scratch/log" ] || cat "$scratch/log" >&2
    exit 1
}

extract_step() {
    awk -v step="$2" '
        index($0, "      - name: " step) == 1 { found = 1; next }
        found && /^        run: \|$/ { body = 1; next }
        body && /^          / { print substr($0, 11); next }
        body && /^$/ { print; next }
        body { exit }
    ' "$1" >"$3"
    [ -s "$3" ] || fail "missing shell step: $2"
}

if [ -f .github/workflows/project-automation.yml ]; then
    extract_step .github/workflows/project-automation.yml 'Resolve target status and update project' "$scratch/project.sh"
    mkdir "$scratch/bin"
    cat >"$scratch/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1 $2" = 'pr list' ]; then
    cat "$FIXTURES/prs.json"
    exit 0
fi
if [ "$1 $2" = 'pr view' ]; then
    echo "${REVIEW_FIXTURE:-APPROVED}"
    exit 0
fi
if [ "$1" = api ] && [[ "$2" == repos/*/actions/runs* ]]; then
    cat "$FIXTURES/runs.json"
    exit 0
fi
if [ "$1" = api ] && [[ "$*" == *" repos/owner/current/pulls/7/commits"* ]]; then
    # One JSON array per page. Only --paginate reads past the first, and a
    # failure on a later page still prints the earlier ones.
    cat "$FIXTURES/commits1.json"
    if [ "${COMMITS_FIXTURE:-}" = unreadable ]; then echo 'gh: HTTP 502' >&2; exit 1; fi
    case " $* " in *' --paginate '*) cat "$FIXTURES/commits2.json" ;; esac
    exit 0
fi
query=''
after=''
for arg in "$@"; do
    case "$arg" in
    query=*) query=${arg#query=} ;;
    after=*) after=${arg#after=} ;;
    esac
done
case "$query" in
*'items(first:100'*)
    # GraphQL only returns fields actually requested by the workflow.
    case "$query" in *'repository{nameWithOwner}'*) ;; *) echo 'Repository identity missing from query' >&2; exit 1 ;; esac
    echo "$after" >>"$FIXTURES/pages"
    if [ -n "$after" ]; then cat "$FIXTURES/page2.json"; else cat "$FIXTURES/page1.json"; fi
    ;;
*'fields(first:20)'*)
    echo read >>"$FIXTURES/status"
    cat "$FIXTURES/fields.json" ;;
*'updateProjectV2ItemFieldValue'*)
    case " $* " in *" i=${WRITE_FAILS:-none} "*) echo 'gh: HTTP 502' >&2; exit 1 ;; esac
    printf '%s\n' "$@" >>"$FIXTURES/mutations" ;;
*) echo "Unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB
    # Linux runners must catch the BSD grep failure seen on macOS too.
    # Keep ordinary grep behavior for assertions, but reject GNU PCRE flags.
    export WORKFLOW_TEST_GREP
    WORKFLOW_TEST_GREP=$(command -v grep)
    cat >"$scratch/bin/grep" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
    --) break ;;
    -*P* | --perl-regexp) echo 'grep: invalid option -- P (BSD fixture)' >&2; exit 2 ;;
    esac
done
exec "$WORKFLOW_TEST_GREP" "$@"
STUB
    chmod +x "$scratch/bin/gh" "$scratch/bin/grep"
    export PATH="$scratch/bin:$PATH" FIXTURES="$scratch"
    if printf 'x\n' | grep -P x >/dev/null 2>&1; then
        fail 'BSD grep fixture did not reject -P'
    fi
    export GITHUB_REPOSITORY=owner/current ORG_PROJECT_ID=P1
    export EVENT_NAME=pull_request ACTION=opened MERGED=false
    export BRANCH_PR=claude/issue-42 BRANCH_WF=claude/issue-42 SHA_WF=current
    export PR_BODY='' PR_NUMBER=7
    # A default branch name that no script would hard-code.
    export BASE_PR=trunk DEFAULT_BRANCH=trunk
    unset WRITE_FAILS
    cat >"$scratch/page1.json" <<'JSON'
{"data":{"node":{"items":{"pageInfo":{"hasNextPage":true,"endCursor":"next"},"nodes":[{"id":"WRONG","content":{"number":42,"repository":{"nameWithOwner":"owner/other"}}},{"id":"DRAFT","content":null}]}}}}
JSON
    cat >"$scratch/page2.json" <<'JSON'
{"data":{"node":{"items":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"RIGHT","content":{"number":42,"repository":{"nameWithOwner":"owner/current"}}}]}}}}
JSON
    cat >"$scratch/fields.json" <<'JSON'
{"data":{"node":{"fields":{"nodes":[{"id":"STATUS","name":"Status","options":[{"id":"verifying","name":"Verifying"},{"id":"review","name":"In Review"},{"id":"ready","name":"Ready to Merge"},{"id":"done","name":"Done"}]}]}}}}
JSON
    cat >"$scratch/runs.json" <<'JSON'
{"workflow_runs":[{"name":"Build & Validate","event":"pull_request","status":"completed","conclusion":"success"}]}
JSON
    live_pr() {
        jq -n --arg sha "$1" --arg state "$2" --arg review "$3" \
            '[{headRefOid:$sha,state:$state,reviewDecision:$review,body:"Closes #42",isCrossRepository:false}]' >"$scratch/prs.json"
    }
    reset_records() {
        : >"$scratch/mutations"
        : >"$scratch/pages"
        : >"$scratch/status"
    }
    run_project() {
        reset_records
        bash "$scratch/project.sh" >"$scratch/log" 2>&1 || fail 'project step failed'
        if [ "$1" = none ]; then
            [ ! -s "$scratch/mutations" ] || fail 'unexpected project mutation'
        else
            grep -qx 'i=RIGHT' "$scratch/mutations" || fail 'wrong repository issue selected'
            grep -qx "v=$1" "$scratch/mutations" || fail "expected status $1"
            [ "$(grep -c '^i=' "$scratch/mutations")" = 1 ] || fail 'ambiguous item mutation'
        fi
    }
    run_project verifying
    grep -qx next "$scratch/pages" || fail 'same-number foreign issue stopped pagination'
    cp "$scratch/page2.json" "$scratch/right-page.json"
    printf '{"data":{"node":{"items":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}\n' >"$scratch/page2.json"
    run_project none
    cp "$scratch/right-page.json" "$scratch/page2.json"
    echo 'PASS: project identity is repository-qualified across pages and missing targets skip'

    # Match the first closing reference in multiline prose, case-insensitively,
    # with or without a colon, without relying on GNU-only grep -P.
    BRANCH_PR=fix/ordinary-branch
    for closing in 'cLoSeS:' 'fIxEs' 'rEsOlVeS:'; do
        PR_BODY=$(printf 'Summary without an issue reference.\n%s\t #42\nCloses #99\n' "$closing")
        run_project verifying
    done
    PR_BODY='No closing reference here'
    run_project none
    PR_BODY='Closes #99'
    BRANCH_PR=claude/issue-42
    run_project verifying
    PR_BODY=''
    echo 'PASS: branch and mixed-case multiline body extraction work with BSD grep'

    EVENT_NAME=workflow_run
    live_pr current OPEN REVIEW_REQUIRED
    run_project review
    # Branches outside the issue-N convention must use the live PR body.
    BRANCH_WF=fix/ordinary-branch
    run_project review
    live_pr newer OPEN REVIEW_REQUIRED
    run_project none
    live_pr current MERGED APPROVED
    run_project none
    live_pr current CLOSED REVIEW_REQUIRED
    run_project none
    printf '[]\n' >"$scratch/prs.json"
    run_project none
    live_pr current OPEN APPROVED
    run_project ready
    jq '.[0].isCrossRepository = true' "$scratch/prs.json" >"$scratch/fork.json"
    mv "$scratch/fork.json" "$scratch/prs.json"
    run_project none
    live_pr current OPEN REVIEW_REQUIRED
    jq '. + .' "$scratch/prs.json" >"$scratch/ambiguous.json"
    mv "$scratch/ambiguous.json" "$scratch/prs.json"
    run_project none
    live_pr current OPEN REVIEW_REQUIRED
    jq '.workflow_runs[0].conclusion = "failure"' "$scratch/runs.json" >"$scratch/failed.json"
    mv "$scratch/failed.json" "$scratch/runs.json"
    run_project verifying
    echo 'PASS: stale, merged, closed, absent, fork and ambiguous PR completions cannot move cards'
    echo 'PASS: successful current CI preserves approval and reads the live PR issue reference'

    EVENT_NAME=pull_request ACTION=closed MERGED=true
    run_project done
    EVENT_NAME=pull_request_review REVIEW_FIXTURE=REVIEW_REQUIRED
    export REVIEW_FIXTURE
    run_project none
    REVIEW_FIXTURE=APPROVED
    run_project ready
    echo 'PASS: merge and authorized-review event behavior retained'

    # Batches: lane PRs land in batch/**, and one batch PR carries their commits
    # into the default branch.
    for wiring in 'BASE_PR: ${{ github.event.pull_request.base.ref }}' \
        'DEFAULT_BRANCH: ${{ github.event.repository.default_branch }}'; do
        grep -Fq "$wiring" .github/workflows/project-automation.yml || fail "missing event input: $wiring"
    done
    # Every issue from 42 to 64 but 44 is on the board: 43 on its first page, the
    # others on its second.
    jq '.data.node.items.nodes += [{id:"ITEM43",content:{number:43,repository:{nameWithOwner:"owner/current"}}}]' \
        "$scratch/page1.json" >"$scratch/page.json"
    mv "$scratch/page.json" "$scratch/page1.json"
    jq '.data.node.items.nodes += [range(45; 65) | {id:"ITEM\(.)",content:{number:.,repository:{nameWithOwner:"owner/current"}}}]' \
        "$scratch/page2.json" >"$scratch/page.json"
    mv "$scratch/page.json" "$scratch/page2.json"
    # The commits close 42 to 44, 46 to 54 and 62 to 64, and 43 and 44 twice, in
    # the forms that check-closing-keywords.sh accepts. Only 63 differs: the check
    # does not take its no-break spaces. They only name 45 for another repository,
    # and 55 to 58, 60 and 61 without a closing reference.
    cat >"$scratch/commits1.json" <<'JSON'
[{"commit":{"message":"feat: first lane (#12)\n\nCloses #43"}},{"commit":{"message":"fix: second lane\n\nfixes: #44\nCloses owner/other#45\nCloses https://github.com/owner/other/issues/45"}}]
JSON
    cat >"$scratch/commits2.json" <<'JSON'
[{"commit":{"message":"fix #46 at the start\n\nclose#47, closed:#48\nFIXED #49\nresolve : #50\nRESOLVES: #51\nresolved #52"}},{"commit":{"message":"docs: no closing reference\n\nThis discloses #55, prefixes #56 and auto-closes #57. What it closes\n#58 does not say.\nSee fixowner/current#60 and fixhttps://github.com/owner/current/issues/61."}},{"commit":{"message":"docs: any space on the line\n\ncloses\u2003#62\nfixes\u00a0:\u00a0#63\nresolves\r#64"}},{"commit":{"message":"fix: fourth lane\n\nCloses Owner/Current#53\nfixes https://github.com/owner/CURRENT/issues/54\n(closes #42)\n\nCloses #43\nCloses #44"}}]
JSON
    export COMMITS_FIXTURE=readable
    EVENT_NAME=pull_request ACTION=closed MERGED=true

    for BASE_PR in batch/m12 release/1.x; do
        run_project none
        grep -qx "PR merged into $BASE_PR, not the default branch trunk, skipping" "$scratch/log" ||
            fail 'merge outside the default branch not explained'
        [ "$(grep -c '' "$scratch/log")" = 1 ] || fail 'merge outside the default branch logs more than one line'
    done
    # Nor does a batch PR that merges elsewhere or closes without a merge.
    BRANCH_PR=batch/m12
    run_project none
    BASE_PR=trunk MERGED=false
    run_project none
    BRANCH_PR=claude/issue-42 MERGED=true
    echo 'PASS: only a merge into the default branch writes Done'

    # An ordinary PR still moves its one issue, whatever its commits name.
    run_project done
    BRANCH_PR=claude/issue-0042
    run_project done
    ! grep -q 'not in project' "$scratch/log" || fail 'issue number with leading zeros reported as missing'
    # A name that only begins like a batch is an ordinary branch.
    BRANCH_PR=batch-fix/ordinary PR_BODY=$(printf 'Closes #42\nCloses #43\n')
    run_project done
    # The body follows the same rules as the commits.
    PR_BODY=$(printf 'Discloses #43.\nCloses owner/other#43\nfixowner/current#43\nfix:Owner/Current#42\nCloses #43\n')
    run_project done
    echo 'PASS: an ordinary merge into the default branch moves its one issue'

    # Opening a lane PR or a batch PR moves its one issue, as for any other PR.
    ACTION=opened MERGED=false PR_BODY='Closes #42'
    BASE_PR=batch/m12 BRANCH_PR=fix/lane
    run_project verifying
    BASE_PR=trunk BRANCH_PR=batch/m12
    run_project verifying
    ACTION=closed MERGED=true
    echo 'PASS: opened lane and batch pull requests behave like any other'

    # The body of the batch PR names an issue that no commit closes.
    BRANCH_PR=batch/m12 PR_BODY='Closes #59'
    reset_records
    bash "$scratch/project.sh" >"$scratch/log" 2>&1 || fail 'project step failed for a batch merge'
    [ "$(grep '^i=' "$scratch/mutations" | sort)" = "$(printf 'i=%s\n' ITEM43 ITEM46 ITEM47 ITEM48 ITEM49 ITEM50 ITEM51 ITEM52 ITEM53 ITEM54 ITEM62 ITEM63 ITEM64 RIGHT)" ] ||
        fail 'batch merge did not move exactly the issues its commits close'
    [ "$(grep -cx 'v=done' "$scratch/mutations")" = 14 ] || fail 'batch merge wrote a status other than Done'
    [ "$(grep ' not in project, skipping$' "$scratch/log")" = 'Issue #44 not in project, skipping' ] ||
        fail 'batch merge did not report exactly the issue missing from the board'
    [ "$(grep -c '' "$scratch/pages")" = 2 ] || fail 'batch merge read the board more than once'
    [ "$(grep -c '' "$scratch/status")" = 1 ] || fail 'batch merge read the Status field more than once'
    reset_records
    if WRITE_FAILS=ITEM43 bash "$scratch/project.sh" >"$scratch/log" 2>&1; then
        fail 'a failed board write did not fail the step'
    fi
    [ "$(grep -c '^i=' "$scratch/mutations")" = 13 ] || fail 'a failed board write stopped the other issues of the batch'
    grep -qx '::error::Could not set to Done: #43' "$scratch/log" || fail 'failed board write not reported'
    COMMITS_FIXTURE=unreadable
    run_project none
    grep -q 'Could not read the commits of batch PR #7' "$scratch/log" || fail 'unreadable batch commits not reported'
    # The walk ends on the page that completes the list.
    COMMITS_FIXTURE=readable
    printf '[]\n' >"$scratch/commits2.json"
    printf '[{"commit":{"message":"Closes #43"}}]\n' >"$scratch/commits1.json"
    reset_records
    bash "$scratch/project.sh" >"$scratch/log" 2>&1 || fail 'project step failed for a batch of one'
    grep -qx 'i=ITEM43' "$scratch/mutations" || fail 'batch of one did not move its issue'
    [ "$(grep -c '' "$scratch/pages")" = 1 ] || fail 'board read past the page that completes the list'
    echo 'PASS: a batch merge moves every issue its commits close, or none when they cannot be read'

    EVENT_NAME=workflow_run BRANCH_WF=batch/m12
    live_pr current OPEN REVIEW_REQUIRED
    ci_runs() {
        jq -n '{workflow_runs: [$ARGS.positional[] | split("=")
            | {name:"Build & Validate",status:"completed",event:.[0],conclusion:.[1]}]}' --args "$@" >"$scratch/runs.json"
    }
    ci_runs push=success
    run_project none
    ci_runs workflow_dispatch=success
    run_project none
    ci_runs push=failure workflow_dispatch=success
    run_project none
    ci_runs push=success pull_request=success
    run_project review
    ci_runs push=failure pull_request=success
    run_project review
    ci_runs push=success pull_request=failure
    run_project verifying
    echo 'PASS: only the runs of the pull request itself count as its CI'
else
    echo 'SKIP: organization project workflow not enabled'
fi

if [ -f .github/workflows/deploy-preview.yml ]; then
    extract_step .github/workflows/deploy-preview.yml 'Derive preview alias from PR number' "$scratch/alias.sh"
    export GITHUB_OUTPUT="$scratch/output" MAX_ALIAS_LENGTH=40
    preview_alias() {
        : >"$GITHUB_OUTPUT"
        PR_NUMBER="$1" HEAD_REF="$2" bash "$scratch/alias.sh" || fail 'alias step failed'
        cat "$GITHUB_OUTPUT"
    }
    first=$(preview_alias 101 feature/foo)
    second=$(preview_alias 102 feature-foo)
    [ "$first" = alias=pr-101 ] && [ "$second" = alias=pr-102 ] || fail 'colliding branches share an alias'
    [ "$(preview_alias 101 renamed/branch)" = "$first" ] || fail 'PR alias changed with branch name'
    [ "$(preview_alias 103 "$(printf '%080d' 0)")" = alias=pr-103 ] || fail 'long branch changed alias'
    if PR_NUMBER='1;false' bash "$scratch/alias.sh" >/dev/null 2>&1; then fail 'invalid PR number accepted'; fi
    if PR_NUMBER=123 MAX_ALIAS_LENGTH=5 bash "$scratch/alias.sh" >/dev/null 2>&1; then fail 'overlong DNS alias accepted'; fi
    echo 'PASS: preview aliases are PR-unique, stable and DNS-budget checked'
else
    echo 'SKIP: Cloudflare preview workflow not enabled'
fi
