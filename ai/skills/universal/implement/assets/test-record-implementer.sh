#!/usr/bin/env bash
# test-record-implementer.sh — offline tests for record-implementer.sh against a
# stubbed `gh`: registry gaps are disclosed, and the four values land
# as labels on the pull request on every owner type and as labels or issue
# fields on the issue by owner type, a second implementer replaces the first on
# the issue while each pull request keeps its own record, `claim:*` is never
# touched, and `check` gates promotion on a complete, valid record.
set -euo pipefail

asset_dir="$(cd "$(dirname "$0")" && pwd -P)"
script="$asset_dir/record-implementer.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
    # shell-robustness: ok — always exits, so its status is never read
    echo "TEST FAIL: $*" >&2
    exit 1
}

pass_count=0
ok() {
    pass_count=$((pass_count + 1))
    return 0
}

registry="$tmp/agent-registry.json"
cat >"$registry" <<'EOF'
{
  "effort_ladder": ["minimal", "low", "medium", "high", "xhigh", "max"],
  "families": [
    {"slug": "claude", "models": [
      {"slug": "opus", "versions": [{"slug": "5.5", "retired": false}]},
      {"slug": "sonnet", "versions": [{"slug": "5.5", "retired": false}]}]},
    {"slug": "gpt", "models": [
      {"slug": "sol", "tier": "standard", "versions": [{"slug": "6.1", "retired": false},
                                     {"slug": "5.6", "retired": true}]},
      {"slug": "luna", "versions": [{"slug": "6", "retired": false}]}]},
    {"slug": "glm", "models": [
      {"slug": "glm", "versions": [{"slug": "5.3", "retired": false},
                                      {"slug": "5.2", "retired": true}]}]},
    {"slug": "gemini", "models": [
      {"slug": "hydrogen", "versions": [{"slug": "4", "retired": false}]},
      {"slug": "flash", "versions": [{"slug": "3.8", "retired": false},
                                      {"slug": "3.7", "retired": true}]}]}
  ],
  "harnesses": [
    {"slug": "claude-code", "family_constraint": {"kind": "fixed", "family": "claude"},
     "efforts": ["low", "medium", "high", "xhigh", "max"]},
    {"slug": "codex-cli", "family_constraint": {"kind": "fixed", "family": "gpt"},
     "efforts": ["minimal", "low", "medium", "high", "xhigh", "max"]},
    {"slug": "claude-code-glm", "family_constraint": {"kind": "fixed", "family": "glm"},
     "efforts": []},
    {"slug": "antigravity", "family_constraint": {"kind": "fixed", "family": "gemini"},
     "efforts": ["low", "medium", "high", "xhigh"]},
    {"slug": "opencode", "family_constraint": {"kind": "broker"},
     "efforts": ["low", "medium", "high"]}
  ]
}
EOF

# The stub keeps per-repository state under $GH_STATE: owner type, provisioned
# labels, one label file per issue or pull request, and one issue-field JSON
# object per organization issue. It answers the exact calls the script makes,
# applying --jq with the real jq so filters are exercised as written.
stub="$tmp/bin"
mkdir -p "$stub"
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
state="$GH_STATE"
printf '%s\n' "$*" >>"$state/calls"
[ "${1:-}" = api ] || exit 1
shift
method=GET jqf="" input=0 path="" fields=()
while [ "$#" -gt 0 ]; do
    case "$1" in
    --paginate) shift ;;
    --method | -X) method="$2"; shift 2 ;;
    --jq | -q) jqf="$2"; shift 2 ;;
    --input) input=1; shift 2 ;;
    -H) shift 2 ;;
    -f | -F) fields+=("$2"); shift 2 ;;
    *) path="$1"; shift ;;
    esac
done
out() {
    if [ -n "$jqf" ]; then jq -r "$jqf"; else cat; fi
}
field() {
    local kv
    for kv in "${fields[@]+"${fields[@]}"}"; do
        case "$kv" in "$1="*) printf '%s\n' "${kv#*=}" ;; esac
    done
}
path="${path%%\?*}"
case "$path" in
graphql)
    query="$(field query)"
    n="$(field n)"
    if [ "$input" -eq 1 ]; then
        [ ! -e "$state/fail-mutation" ] || exit 1
        body="$(cat)"
        issue="$(jq -r '.variables.issue' <<<"$body")"
        n="${issue#ISSUE_}"
        f="$state/fields-$n.json"
        [ -e "$f" ] || echo '{}' >"$f"
        jq --argjson b "$body" --slurpfile cat "$state/catalogue.json" '
          reduce $b.variables.fields[] as $w (.;
            ($cat[0][] | select(.id == $w.fieldId)) as $field
            | if ($w.delete // false) then del(.[$field.name])
              else .[$field.name] = ($field.options[] | select(.id == $w.singleSelectOptionId) | .name)
              end)
        ' "$f" >"$f.new" && mv "$f.new" "$f"
        echo '{"data":{}}'
    elif grep -q issueFieldValues <<<"$query"; then
        f="$state/fields-$n.json"
        [ -e "$f" ] || echo '{}' >"$f"
        # stale-reads: that many read-backs still return the pre-write values
        # (an empty set), as a lagging replica would.
        stale=0
        [ ! -e "$state/stale-reads" ] || stale="$(cat "$state/stale-reads")"
        if [ "$stale" -gt 0 ]; then
            echo $((stale - 1)) >"$state/stale-reads"
            f="$state/empty.json"
            echo '{}' >"$f"
        fi
        next=false
        [ ! -e "$state/values-next-page" ] || next=true
        jq --argjson next "$next" '{data: {repository: {issue: {issueFieldValues: {
              pageInfo: {hasNextPage: $next},
              nodes: [to_entries[] | {name: .value, field: {name: .key}}]}}}}}' "$f" | out
    else
        jq --arg id "ISSUE_$n" '{data: {repository: {issue: {id: $id},
              issueFields: {pageInfo: {hasNextPage: false}, nodes: .}}}}' \
            "$state/catalogue.json" | out
    fi
    ;;
repos/*/*/issues/*/labels)
    n="${path#repos/*/*/issues/}"
    n="${n%/labels}"
    f="$state/labels-$n"
    if [ "$method" = GET ] && [ -e "$state/fail-read-$n" ]; then
        echo 'gh: Server Error (HTTP 502)' >&2
        exit 1
    fi
    touch "$f"
    if [ "$method" = POST ]; then
        [ ! -e "$state/fail-add" ] || exit 1
        jq -r '.labels[]' | cat "$f" - | awk '!seen[$0]++' >"$f.new" && mv "$f.new" "$f"
        echo '[]'
    else
        jq -Rn '[inputs | {name: .}]' "$f" | out
    fi
    ;;
repos/*/*/issues/*/labels/*)
    [ "$method" = DELETE ] || exit 1
    n="${path#repos/*/*/issues/}"
    name="$(printf '%s' "${n#*/labels/}" | sed 's/%3A/:/g')"
    n="${n%%/*}"
    f="$state/labels-$n"
    grep -vxF -- "$name" "$f" >"$f.new" || true
    mv "$f.new" "$f"
    ;;
repos/*/*/labels)
    [ "$method" = POST ] || exit 1
    name="$(field name)"
    [ "$(field color)" = C2E0C6 ] || exit 1
    case "$name" in
    model-family:*) kind=family ;;
    model:*) kind=line ;;
    model-version:*) kind=version ;;
    *) exit 1 ;;
    esac
    [ "$(field description)" = "Implementing model $kind: ${name#*:} — a record of fact, never a routing input" ] || exit 1
    if grep -qxF -- "$name" "$state/provisioned" || [ -e "$state/fail-create" ]; then exit 1; fi
    echo "$name" >>"$state/provisioned"
    # A concurrent writer won the race after our GET returned 404.
    if [ -e "$state/concurrent-create" ]; then exit 1; fi
    ;;
repos/*/*/labels/*)
    name="$(printf '%s' "${path#repos/*/*/labels/}" | sed 's/%3A/:/g')"
    if [ -e "$state/fail-label-read" ]; then
        echo "gh: $(cat "$state/fail-label-read")" >&2
        exit 1
    fi
    grep -qxF -- "$name" "$state/provisioned" || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
    jq -n --arg n "$name" '{name: $n}' | out
    ;;
repos/*/*)
    jq -n --arg t "$(cat "$state/owner")" '{owner: {type: $t}}' | out
    ;;
*) exit 1 ;;
esac
STUB
chmod +x "$stub/gh"

provision() {
    {
        for f in claude gpt glm gemini; do echo "model-family:$f"; done
        for m in opus sonnet sol glm hydrogen flash; do echo "model:$m"; done
        for v in 5.5 6.1 5.6 5.3 5.2 4 3.8 3.7; do echo "model-version:$v"; done
        for e in minimal low medium high xhigh max; do echo "model-effort:$e"; done
        echo claim:claude
    } >"$GH_STATE/provisioned"
    jq -n '
      def opts($xs): [$xs[] as $x | {id: "OPT_\($x)", name: $x}];
      [{id: "F_family", name: "Model family", options: opts(["claude","gpt","glm","gemini"])},
       {id: "F_model", name: "Model", options: opts(["opus","sonnet","sol","glm","hydrogen","flash"])},
       {id: "F_version", name: "Model version", options: opts(["5.5","6.1","5.6","5.3","5.2","4","3.8","3.7"])},
       {id: "F_effort", name: "Model effort", options: opts(["minimal","low","medium","high","xhigh","max"])}]
    ' >"$GH_STATE/catalogue.json"
}

new_state() {
    GH_STATE="$tmp/state-$1"
    rm -rf "$GH_STATE"
    mkdir -p "$GH_STATE"
    printf '%s\n' "$2" >"$GH_STATE/owner"
    : >"$GH_STATE/calls"
    export GH_STATE
    provision
}

run() {
    PATH="$stub:$PATH" "$script" "$@"
}

expect_refused() {
    local label="$1" pattern="$2" rc=0 err
    shift 2
    err="$(run "$@" 2>&1 >/dev/null)" || rc=$?
    [ "$rc" -eq 1 ] || fail "$label: expected exit 1, got $rc ($err)"
    grep -qF -- "$pattern" <<<"$err" || fail "$label: expected '$pattern' in: $err"
    ok
}

labels_of() {
    LC_ALL=C sort "$GH_STATE/labels-$1" 2>/dev/null | paste -sd ' ' -
}

claude_opus=(--harness claude-code --family claude --model opus --version 5.5 --effort medium)
gpt_sol=(--harness codex-cli --family gpt --model sol --version 6.1 --effort high)
gpt_sol_legacy=(--harness codex-cli --family gpt --model sol --version 5.6 --effort xhigh)
gpt_luna_max=(--harness codex-cli --family gpt --model luna --version 6 --effort max)

# --- validate -----------------------------------------------------------------
out="$(run validate --registry "$registry" "${claude_opus[@]}")" || fail "valid tuple refused"
[ "$out" = "$(printf 'model-family:claude\nmodel:opus\nmodel-version:5.5\nmodel-effort:medium')" ] ||
    fail "validate printed: $out"
ok
out="$(run validate --registry "$registry" "${gpt_luna_max[@]}")" || fail "Codex CLI max tuple refused"
[ "$out" = "$(printf 'model-family:gpt\nmodel:luna\nmodel-version:6\nmodel-effort:max')" ] ||
    fail "Codex CLI max tuple printed: $out"
ok
run validate --registry "$registry" --harness opencode --family gpt --model sol \
    --version 6.1 --effort low >/dev/null || fail "a broker harness must admit any family"
ok

v=(validate --registry "$registry")
expect_refused "unknown family without tier" 'requires an operator-declared --tier' "${v[@]}" --harness opencode \
    --family mistral --model opus --version 5.5 --effort low
expect_refused "unlisted line without tier" 'requires an operator-declared --tier' \
    "${v[@]}" --harness claude-code --family claude --model sol --version 6.1 --effort low
expect_refused "unattested proposal" 'model version "9.9"' "${v[@]}" --require-registered \
    --family gpt --model sol --version 9.9 --effort low
err="$(run validate --registry "$registry" "${gpt_sol_legacy[@]}" 2>&1 >"$tmp/validate.out")" ||
    fail "a retired version must remain recordable as fact: $err"
[ "$(cat "$tmp/validate.out")" = "$(printf 'model-family:gpt\nmodel:sol\nmodel-version:5.6\nmodel-effort:xhigh')" ] ||
    fail "a retired version printed the wrong labels: $(cat "$tmp/validate.out")"
grep -qF 'recording retired model version "5.6" of gpt/sol as an after-the-fact implementation record' <<<"$err" ||
    fail "a retired version must emit the factual-record warning: $err"
ok
expect_refused "fixed harness family" 'runs only family "claude"' "${v[@]}" \
    --harness claude-code --family gpt --model sol --version 6.1 --effort low
expect_refused "unknown harness" 'harness "nope"' "${v[@]}" --harness nope --family claude \
    --model opus --version 5.5 --effort low
expect_refused "undeclared effort" 'effort "minimal" is not one harness "claude-code" declares' \
    "${v[@]}" --harness claude-code --family claude --model opus --version 5.5 --effort minimal

# A harness that declares no efforts records the other three values and no
# effort, saying why (maintainer ruling on #1269, 2026-10-11).
err="$(run validate --registry "$registry" --harness claude-code-glm --family glm --model glm \
    --version 5.3 2>&1 >"$tmp/validate.out")" || fail "an efforts-free harness must validate: $err"
[ "$(cat "$tmp/validate.out")" = "$(printf 'model-family:glm\nmodel:glm\nmodel-version:5.3')" ] ||
    fail "an efforts-free harness must record no effort: $(cat "$tmp/validate.out")"
grep -qF 'model-effort not recorded: harness claude-code-glm declares no verified efforts' <<<"$err" ||
    fail "the omitted effort must be explained: $err"
ok
err="$(run validate --registry "$registry" --harness claude-code-glm --family glm --model glm \
    --version 5.2 2>&1 >"$tmp/validate.out")" ||
    fail "an efforts-free harness must record an existing retired version: $err"
grep -qF 'recording retired model version "5.2" of glm/glm as an after-the-fact implementation record' <<<"$err" ||
    fail "an efforts-free retired version must emit the factual-record warning: $err"
grep -qF 'model-effort not recorded' <<<"$err" ||
    fail "the efforts-free warning must still be emitted: $err"
ok
rc=0
run validate --registry "$registry" --harness claude-code --family claude --model opus \
    --version 5.5 >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "a harness that declares efforts must still require one (exit 2), got $rc"
ok

# Antigravity declares its four-rung efforts ladder, so it records model-effort
# and refuses an omitted --effort (#1954).
out="$(run validate --registry "$registry" --harness antigravity --family gemini --model hydrogen \
    --version 4 --effort xhigh 2>"$tmp/validate.err")" ||
    fail "antigravity with declared effort must validate: $(cat "$tmp/validate.err")"
[ "$out" = "$(printf 'model-family:gemini\nmodel:hydrogen\nmodel-version:4\nmodel-effort:xhigh')" ] ||
    fail "antigravity must record model-effort: $out"
ok
rc=0
err="$(run validate --registry "$registry" --harness antigravity --family gemini --model hydrogen \
    --version 4 2>&1 >/dev/null)" || rc=$?
[ "$rc" -eq 2 ] || fail "omitting --effort for antigravity must fail (exit 2), got $rc"
grep -qF -- '--effort is required (harness antigravity declares efforts)' <<<"$err" ||
    fail "omitting --effort for antigravity must explain why: $err"
ok

# The repository's own registry names the Fable versions Claude Code runs:
# 5.2 is current, and 5.1 stays recordable as a superseded version (#2023).
repo_registry="$asset_dir/../../../../../agent-registry.json"
for case in '5.2 current' '5.1 superseded'; do
    read -r version state <<<"$case"
    err="$(run validate --registry "$repo_registry" --harness claude-code --family claude \
        --model fable --version "$version" --effort high 2>&1 >"$tmp/validate.out")" ||
        fail "the repository registry must accept claude/fable/$version: $err"
    [ "$(cat "$tmp/validate.out")" = "$(printf 'model-family:claude\nmodel:fable\nmodel-version:%s\nmodel-effort:high' "$version")" ] ||
        fail "claude/fable/$version printed: $(cat "$tmp/validate.out")"
    if [ "$state" = superseded ]; then
        grep -qF "recording superseded model version \"$version\" of claude/fable" <<<"$err" ||
            fail "claude/fable/$version must be recorded as superseded: $err"
    else
        [ -z "$err" ] || fail "claude/fable/$version must be current, got: $err"
    fi
    ok
done

rc=0
run validate --registry "$tmp/missing.json" "${claude_opus[@]}" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "an unreadable registry must be indeterminate (exit 2), got $rc"
ok

# --- personal account: PR and issue labels, last implementer wins -------------
new_state personal User
printf 'claim:claude\nbug\n' >"$GH_STATE/labels-7"
run apply --repo me/proj --pr 10 --issue 7 --registry "$registry" "${claude_opus[@]}" >/dev/null ||
    fail "personal apply failed"
[ "$(labels_of 10)" = "model-effort:medium model-family:claude model-version:5.5 model:opus" ] ||
    fail "personal PR labels: $(labels_of 10)"
[ "$(labels_of 7)" = "bug claim:claude model-effort:medium model-family:claude model-version:5.5 model:opus" ] ||
    fail "personal issue labels: $(labels_of 7)"
ok

# A second implementer opens its own PR for the same issue: the issue's values
# are replaced; the first PR keeps its record; claim:* stays.
run apply --repo me/proj --pr 11 --issue 7 --registry "$registry" "${gpt_sol[@]}" >/dev/null ||
    fail "second personal apply failed"
[ "$(labels_of 7)" = "bug claim:claude model-effort:high model-family:gpt model-version:6.1 model:sol" ] ||
    fail "second implementer did not replace the first on the issue: $(labels_of 7)"
[ "$(labels_of 10)" = "model-effort:medium model-family:claude model-version:5.5 model:opus" ] ||
    fail "the first PR lost its record: $(labels_of 10)"
[ "$(labels_of 11)" = "model-effort:high model-family:gpt model-version:6.1 model:sol" ] ||
    fail "second PR labels: $(labels_of 11)"
! grep -q 'labels/claim' "$GH_STATE/calls" || fail "a claim label was touched"
ok

# A third implementer on a harness that declares no efforts: three values
# replace the second's, and its effort is cleared rather than left behind.
run apply --repo me/proj --pr 12 --issue 7 --registry "$registry" --harness claude-code-glm \
    --family glm --model glm --version 5.3 >/dev/null 2>"$tmp/apply.err" ||
    fail "an efforts-free personal apply failed: $(cat "$tmp/apply.err")"
grep -qF 'model-effort not recorded' "$tmp/apply.err" || fail "the omitted effort must be explained"
[ "$(labels_of 7)" = "bug claim:claude model-family:glm model-version:5.3 model:glm" ] ||
    fail "an efforts-free implementer must clear the earlier effort on the issue: $(labels_of 7)"
[ "$(labels_of 12)" = "model-family:glm model-version:5.3 model:glm" ] ||
    fail "an efforts-free PR must carry three labels: $(labels_of 12)"
ok

# Antigravity records all four labels including model-effort on apply (#1954).
run apply --repo me/proj --pr 18 --issue 7 --registry "$registry" --harness antigravity \
    --family gemini --model hydrogen --version 4 --effort xhigh >/dev/null 2>"$tmp/apply.err" ||
    fail "antigravity personal apply failed: $(cat "$tmp/apply.err")"
[ "$(labels_of 18)" = "model-effort:xhigh model-family:gemini model-version:4 model:hydrogen" ] ||
    fail "antigravity PR must record model-effort: $(labels_of 18)"
ok
rc=0
err="$(run apply --repo me/proj --pr 18 --issue 7 --registry "$registry" --harness antigravity \
    --family gemini --model hydrogen --version 4 2>&1 >/dev/null)" || rc=$?
[ "$rc" -eq 2 ] || fail "apply omitting --effort for antigravity must fail (exit 2), got $rc ($err)"
grep -qF -- '--effort is required (harness antigravity declares efforts)' <<<"$err" ||
    fail "apply omitting --effort for antigravity must explain why: $err"
ok

# An actual retired implementation is recorded with a warning. The issue takes
# the last implementer's fact and the PR keeps the exact historical version.
run apply --repo me/proj --pr 14 --issue 7 --registry "$registry" "${gpt_sol_legacy[@]}" \
    >/dev/null 2>"$tmp/apply.err" || fail "a retired factual apply failed: $(cat "$tmp/apply.err")"
grep -qF 'recording retired model version "5.6" of gpt/sol as an after-the-fact implementation record' \
    "$tmp/apply.err" || fail "a retired factual apply must warn: $(cat "$tmp/apply.err")"
[ "$(labels_of 14)" = "model-effort:xhigh model-family:gpt model-version:5.6 model:sol" ] ||
    fail "retired-version PR labels: $(labels_of 14)"
[ "$(labels_of 7)" = "bug claim:claude model-effort:xhigh model-family:gpt model-version:5.6 model:sol" ] ||
    fail "retired-version issue labels: $(labels_of 7)"
ok

# The registered line supplies its tier. Otherwise only the operator can
# declare it. The PR body holds that declaration, never a routing label.
for scenario in version line family; do
    new_state "$scenario" User
    args=(--harness opencode --version 9.9 --effort low)
    case "$scenario" in
    version)
        args+=(--family gpt --model sol)
        gaps='["model-version:9.9"]'
        tier=standard verified=true
        ;;
    line)
        args+=(--family gpt --model new-line --tier frontier)
        gaps='["model:new-line","model-version:9.9"]'
        tier=frontier verified=false
        ;;
    family)
        args+=(--family new-family --model new-line --tier economy)
        gaps='["model-family:new-family","model:new-line","model-version:9.9"]'
        tier=economy verified=false
        ;;
    esac
    for mode in validate apply repeat check; do
        case "$mode" in
        validate) action=(validate "${args[@]}") ;;
        apply | repeat) action=(apply --repo me/proj --pr 40 --issue 7 "${args[@]}") ;;
        check) action=(check --repo me/proj --pr 40 --harness opencode) ;;
        esac
        : >"$GH_STATE/calls"
        run "${action[@]}" --registry "$registry" >"$tmp/out" 2>"$tmp/warnings" ||
            fail "$scenario $mode: $(cat "$tmp/warnings")"
        jq -se --argjson gaps "$gaps" --arg tier "$tier" --argjson verified "$verified" --arg mode "$mode" '
            (map(select(.warning=="unregistered-model")) == [{
                warning:"unregistered-model", unregistered:$gaps, tier_verified:$verified,
                tier:(if $mode=="check" and ($verified|not) then null else $tier end)}])
            and (map(select(.warning=="created-model-label").label) ==
                (if $mode=="apply" then $gaps else [] end))' "$tmp/warnings" >/dev/null ||
            fail "$scenario $mode: wrong disclosure: $(cat "$tmp/warnings")"
        case "$mode" in
        validate) [ ! -s "$GH_STATE/calls" ] || fail "validate reached GitHub" ;;
        check) ! grep -q -- '--method' "$GH_STATE/calls" || fail "check wrote to GitHub" ;;
        *)
            [ "$(labels_of 40)" = "$(labels_of 7)" ] || fail "$scenario: issue and PR differ"
            jq -Re --argjson gaps "$gaps" -s 'split("\n") | contains($gaps)' "$GH_STATE/labels-40" >/dev/null ||
                fail "$scenario: unlisted labels missing"
            ;;
        esac
        ok
    done
done

new_state refusal User
apply=(apply --repo me/proj --pr 14 --issue 7 --registry "$registry" --family gpt --version 9.9)
expect_refused "unknown harness" 'harness "nope"' "${apply[@]}" --harness nope --model sol --effort low
expect_refused "unsupported effort" 'effort "max"' "${apply[@]}" --harness opencode --model sol --effort max
expect_refused "tier required" 'requires an operator-declared --tier' "${apply[@]}" --harness opencode --model new --effort low
expect_refused "bad tier" 'invalid operator tier' "${apply[@]}" --harness opencode --model new --tier other --effort low
# Both spellings of the bottom rung are operator tiers: `micro`, and `local`,
# its deprecated alias (harmon-devkit#2518).
for bottom in micro local; do
    run validate --registry "$registry" --harness opencode --family gpt --model new-line \
        --version 9.9 --effort low --tier "$bottom" >/dev/null 2>&1 ||
        fail "operator tier $bottom refused"
    ok
done
expect_refused "label injection" 'invalid model' "${apply[@]}" --harness opencode --model $'new\nbug' --tier local --effort low
printf -v boundary '%036d' 1
args=(--registry "$registry" --family gpt --model sol --harness codex-cli --effort low)
run validate "${args[@]}" --version "$boundary" >/dev/null 2>&1 || fail "50-character label refused"
for mode in validate apply; do
    action=("$mode")
    if [ "$mode" = apply ]; then action+=(--repo me/proj --pr 14); fi
    expect_refused "$mode oversized label" '50-character limit' "${action[@]}" "${args[@]}" --version "${boundary}1"
done
[ ! -s "$GH_STATE/calls" ] || fail "a refused tuple reached GitHub"
: >"$GH_STATE/fail-create"
expect_refused "label creation" 'could not create label' "${apply[@]}" --harness opencode --model sol --effort low
[ ! -s "$GH_STATE/labels-14" ] && [ ! -s "$GH_STATE/labels-7" ] || fail "failed creation wrote a record"

new_state concurrent User
: >"$GH_STATE/concurrent-create"
run "${apply[@]}" --harness opencode --model sol --effort low >/dev/null 2>"$tmp/warnings" ||
    fail "concurrently created label refused: $(cat "$tmp/warnings")"
[ "$(grep -cF 'repos/me/proj/labels/model-version%3A9.9' "$GH_STATE/calls")" -eq 2 ] ||
    fail "failed create did not re-read the exact label"
! grep -qF 'created-model-label' "$tmp/warnings" || fail "claimed another writer's label creation"
grep -qxF 'model-version:9.9' "$GH_STATE/labels-14" || fail "concurrent label was not applied"
ok

# The draft above recorded low while 9.9 was unlisted. Current restrictions
# govern new writes, but the historical tuple stays valid.
for limits in harness version both family; do
    jq --arg limits "$limits" '
        if $limits == "family" then (.harnesses[] | select(.slug=="opencode").family_constraint) =
            {kind:"fixed", family:"claude"}
        elif $limits != "version" then (.harnesses[] | select(.slug=="opencode").efforts) = ["high"] else . end
        | if $limits == "version" or $limits == "both" then .families[1].models[0].versions +=
            [{slug:"9.9", status:"current", efforts:["high"]}] else . end
    ' "$registry" >"$tmp/updated.json"
    reason='effort "low"'
    case "$limits" in
    harness) expected='["harness-effort-mismatch","unregistered-model"]' ;;
    version) expected='["version-effort-mismatch"]' ;;
    both) expected='["harness-effort-mismatch","version-effort-mismatch"]' ;;
    family)
        expected='["harness-family-mismatch","unregistered-model"]'
        reason='runs only family "claude", not "gpt"'
        ;;
    esac
    : >"$GH_STATE/calls"
    args=(--registry "$tmp/updated.json" --family gpt --model sol --version 9.9 --harness opencode --effort low)
    expect_refused "validate $limits" "$reason" validate "${args[@]}"
    expect_refused "apply $limits" "$reason" apply --repo me/proj --pr 15 "${args[@]}"
    [ ! -s "$GH_STATE/calls" ] || fail "$limits: refused tuple reached GitHub"
    run check --repo me/proj --pr 14 --registry "$tmp/updated.json" --harness opencode >/dev/null 2>"$tmp/warnings" ||
        fail "$limits: registry update invalidated an existing record: $(cat "$tmp/warnings")"
    jq -se --argjson expected "$expected" '
        (map(.warning) | sort) == $expected and
        all(.[] | select(.warning == "harness-family-mismatch"); .expected_family=="claude") and
        all(.[] | select(.warning != "unregistered-model");
            .harness=="opencode" and .family=="gpt" and .model=="sol" and .version=="9.9" and .effort=="low")
    ' "$tmp/warnings" >/dev/null || fail "$limits: wrong disclosure: $(cat "$tmp/warnings")"
    ! grep -q -- '--method' "$GH_STATE/calls" || fail "$limits: historical check wrote to GitHub"
    ok
done

# The tuple is unlisted, but shared label slugs belong to normal setup.
for label in model-version:5.6 model:sol; do
    new_state shared User
    case "$label" in
    model-version:*) args=(--model opus --version 5.6) ;;
    model:*) args=(--model sol --version 9.9 --tier standard) ;;
    esac
    args+=(--registry "$registry" --harness claude-code --family claude --effort low)
    run validate "${args[@]}" >/dev/null 2>"$tmp/warnings" || fail "$label: validation failed"
    jq -e --arg label "$label" '.unregistered | index($label) != null' "$tmp/warnings" >/dev/null ||
        fail "$label: missing tuple disclosure"
    grep -vxF "$label" "$GH_STATE/provisioned" >"$tmp/labels" && mv "$tmp/labels" "$GH_STATE/provisioned"
    expect_refused "$label belongs to setup" "label '$label' is not provisioned in me/proj; run task setup:github-labels" \
        apply --repo me/proj --pr 16 "${args[@]}"
    ! grep -q -- '--method' "$GH_STATE/calls" || fail "$label: missing registered label still wrote"
done
new_state org-gap Organization
expect_refused "owner must add option" 'organization owner' apply --repo org/proj --pr 14 --issue 7 \
    --registry "$registry" --harness codex-cli --family gpt --model sol --version 9.9 --effort high
! grep -Eq -- '--method|--input' "$GH_STATE/calls" || fail "organization option refusal still wrote"

# The new registry uses status and may narrow a harness's efforts.
new_state lifecycle User
for lifecycle in current superseded retired; do
    jq --arg status "$lifecycle" '.families[1].models[0].versions[0] =
        {slug:"6.1", status:$status, efforts:["high"]}' "$registry" >"$tmp/status.json"
    for mode in apply check; do
        if [ "$mode" = apply ]; then action=("${gpt_sol[@]}"); else action=(--harness codex-cli); fi
        run "$mode" --repo me/proj --pr 50 --registry "$tmp/status.json" "${action[@]}" \
            >/dev/null 2>"$tmp/warnings" || fail "$mode $lifecycle: $(cat "$tmp/warnings")"
        if [ "$lifecycle" = current ]; then
            [ ! -s "$tmp/warnings" ] || fail "current version warned"
        else
            grep -qF "recording $lifecycle model version" "$tmp/warnings" || fail "$mode missed $lifecycle"
        fi
        ok
    done
done
new_state personal-failures User
# A failed read of the personal-account issue's labels stops before any write:
# the pull request is left unchanged.
: >"$GH_STATE/fail-read-7"
rc=0
run apply --repo me/proj --pr 15 --issue 7 --registry "$registry" "${claude_opus[@]}" \
    >/dev/null 2>"$tmp/apply.err" || rc=$?
[ "$rc" -eq 2 ] || fail "a failed issue-label read must be indeterminate (exit 2), got $rc: $(cat "$tmp/apply.err")"
grep -qF 'could not read the labels of me/proj#7' "$tmp/apply.err" ||
    fail "the failed read must be named: $(cat "$tmp/apply.err")"
! grep -E -- '--method (POST|DELETE) repos/me/proj/issues/15/' "$GH_STATE/calls" >/dev/null ||
    fail "PR 15 was written before the issue-label read failed"
[ ! -s "$GH_STATE/labels-15" ] || fail "PR 15 carries labels after a failed preflight: $(labels_of 15)"
rm "$GH_STATE/fail-read-7"
ok

# The issue is written before the PR: a failed issue-label write leaves the
# PR untouched and fails the run.
: >"$GH_STATE/fail-add"
rc=0
run apply --repo me/proj --pr 16 --issue 7 --registry "$registry" "${claude_opus[@]}" \
    >/dev/null 2>"$tmp/apply.err" || rc=$?
[ "$rc" -ne 0 ] || fail "a failed issue-label write must fail apply"
grep -qF 'could not add the implementer labels to me/proj#7' "$tmp/apply.err" ||
    fail "the issue write must be the one that failed: $(cat "$tmp/apply.err")"
! grep -E -- '--method (POST|DELETE) repos/me/proj/issues/16/' "$GH_STATE/calls" >/dev/null ||
    fail "PR 16 was written although the issue write failed"
rm "$GH_STATE/fail-add"
ok

# A failed provisioning read that is not a 404 is indeterminate (exit 2), and
# writes nothing.
for failure in 'Server Error (HTTP 500)' 'Forbidden (HTTP 403)'; do
    printf '%s\n' "$failure" >"$GH_STATE/fail-label-read"
    before="$(wc -l <"$GH_STATE/calls")"
    rc=0
    run apply --repo me/proj --pr 17 --issue 7 --registry "$registry" "${claude_opus[@]}" \
        >/dev/null 2>"$tmp/apply.err" || rc=$?
    [ "$rc" -eq 2 ] || fail "'$failure' on a provisioning read must be exit 2, got $rc: $(cat "$tmp/apply.err")"
    ! tail -n +"$((before + 1))" "$GH_STATE/calls" | grep -E -- '--method (POST|DELETE)' >/dev/null ||
        fail "'$failure' on a provisioning read still wrote"
    ok
done
rm "$GH_STATE/fail-label-read"

# An unprovisioned label (a real 404) is refused (exit 1) rather than created
# by the add endpoint.
grep -vxF 'model-version:6.1' "$GH_STATE/provisioned" >"$GH_STATE/p" && mv "$GH_STATE/p" "$GH_STATE/provisioned"
before="$(wc -l <"$GH_STATE/calls")"
expect_refused "unprovisioned label" "label 'model-version:6.1' is not provisioned" apply \
    --repo me/proj --pr 13 --issue 7 --registry "$registry" "${gpt_sol[@]}"
[ ! -e "$GH_STATE/labels-13" ] || fail "an unprovisioned label was written"
! tail -n +"$((before + 1))" "$GH_STATE/calls" | grep -E -- '--method (POST|DELETE)' >/dev/null ||
    fail "an unprovisioned label still wrote"
ok

# --- organization: PR labels, issue fields, last implementer wins -------------
new_state org Organization
printf 'claim:claude\n' >"$GH_STATE/labels-7"
run apply --repo org/proj --pr 20 --issue 7 --registry "$registry" "${claude_opus[@]}" >/dev/null ||
    fail "organization apply failed"
[ "$(labels_of 20)" = "model-effort:medium model-family:claude model-version:5.5 model:opus" ] ||
    fail "organization PR labels: $(labels_of 20)"
[ "$(labels_of 7)" = "claim:claude" ] || fail "an organization issue must not get labels: $(labels_of 7)"
jq -e '. == {"Model family":"claude","Model":"opus","Model version":"5.5","Model effort":"medium"}' \
    "$GH_STATE/fields-7.json" >/dev/null || fail "organization issue fields: $(cat "$GH_STATE/fields-7.json")"
ok
run apply --repo org/proj --pr 21 --issue 7 --registry "$registry" "${gpt_sol[@]}" >/dev/null ||
    fail "second organization apply failed"
jq -e '. == {"Model family":"gpt","Model":"sol","Model version":"6.1","Model effort":"high"}' \
    "$GH_STATE/fields-7.json" >/dev/null || fail "second implementer did not replace the fields: $(cat "$GH_STATE/fields-7.json")"
[ "$(labels_of 20)" = "model-effort:medium model-family:claude model-version:5.5 model:opus" ] ||
    fail "the first organization PR lost its record: $(labels_of 20)"
ok

# An efforts-free implementer on an organization issue records three fields
# and deletes the earlier Model effort value.
run apply --repo org/proj --pr 23 --issue 7 --registry "$registry" --harness claude-code-glm \
    --family glm --model glm --version 5.3 >/dev/null 2>&1 ||
    fail "an efforts-free organization apply failed"
jq -e '. == {"Model family":"glm","Model":"glm","Model version":"5.3"}' \
    "$GH_STATE/fields-7.json" >/dev/null || fail "the earlier Model effort was not cleared: $(cat "$GH_STATE/fields-7.json")"
[ "$(labels_of 23)" = "model-family:glm model-version:5.3 model:glm" ] ||
    fail "efforts-free organization PR labels: $(labels_of 23)"
ok

# The read-back after setIssueFieldValue can lag: a stale first read is
# retried and a later matching read records the value.
echo 2 >"$GH_STATE/stale-reads"
run apply --repo org/proj --pr 24 --issue 9 --registry "$registry" "${claude_opus[@]}" \
    >/dev/null 2>"$tmp/apply.err" || fail "a lagging read-back must be retried: $(cat "$tmp/apply.err")"
[ "$(cat "$GH_STATE/stale-reads")" = 0 ] || fail "the stale reads were not consumed"
ok
# Three stale reads exhaust the retries: a failure, and the PR stays unwritten.
echo 3 >"$GH_STATE/stale-reads"
expect_refused "read-back never matches" 'did not become the implementer values after 3 reads' apply \
    --repo org/proj --pr 25 --issue 10 --registry "$registry" "${claude_opus[@]}"
! grep -E -- '--method (POST|DELETE) repos/org/proj/issues/25/' "$GH_STATE/calls" >/dev/null ||
    fail "PR 25 was written although its issue record did not verify"
rm "$GH_STATE/stale-reads"

# A second page of field values is indeterminate, never a partial read.
: >"$GH_STATE/values-next-page"
rc=0
run apply --repo org/proj --pr 26 --issue 11 --registry "$registry" "${claude_opus[@]}" \
    >/dev/null 2>"$tmp/apply.err" || rc=$?
[ "$rc" -eq 2 ] && grep -qF 'exceed one page' "$tmp/apply.err" ||
    fail "a paged read-back must be indeterminate (exit 2), got $rc: $(cat "$tmp/apply.err")"
[ ! -s "$GH_STATE/labels-26" ] || fail "PR 26 was written after an indeterminate read-back"
rm "$GH_STATE/values-next-page"
ok

# The issue is written before the PR: a failed issue mutation leaves the PR
# untouched and fails the run.
: >"$GH_STATE/fail-mutation"
rc=0
run apply --repo org/proj --pr 27 --issue 12 --registry "$registry" "${claude_opus[@]}" \
    >/dev/null 2>"$tmp/apply.err" || rc=$?
[ "$rc" -ne 0 ] || fail "a failed issue mutation must fail apply"
! grep -E -- '--method (POST|DELETE) repos/org/proj/issues/27/' "$GH_STATE/calls" >/dev/null ||
    fail "PR 27 was written although the issue mutation failed"
rm "$GH_STATE/fail-mutation"
ok

# A missing option refuses before the mutation.
jq 'map(if .name == "Model version" then .options |= map(select(.name != "6.1")) else . end)' \
    "$GH_STATE/catalogue.json" >"$GH_STATE/c" && mv "$GH_STATE/c" "$GH_STATE/catalogue.json"
expect_refused "missing field option" 'has no option "6.1"' apply --repo org/proj --pr 22 \
    --issue 8 --registry "$registry" "${gpt_sol[@]}"
[ ! -e "$GH_STATE/fields-8.json" ] || fail "a field write ran despite a missing option"
# The issue preflight runs before the first write, so the pull request is
# untouched too: no label POST or DELETE for it.
! grep -E -- '--method (POST|DELETE) repos/org/proj/issues/22/' "$GH_STATE/calls" >/dev/null ||
    fail "PR 22 was written before the issue preflight refused"
[ ! -s "$GH_STATE/labels-22" ] || fail "PR 22 carries labels after a refused apply: $(labels_of 22)"
ok

# --- check --------------------------------------------------------------------
run check --repo org/proj --pr 21 --registry "$registry" --harness codex-cli >/dev/null ||
    fail "check refused a valid record"
run check --repo org/proj --pr 21 --registry "$registry" >/dev/null ||
    fail "check without --harness refused a valid record"
ok
printf 'model-family:gpt\nmodel:sol\nmodel-version:6.1\nmodel-effort:turbo\n' >"$GH_STATE/labels-33"
expect_refused "check: effort that no longer exists" 'effort "turbo" is not on the registry effort_ladder' \
    check --repo org/proj --pr 33 --registry "$registry" --harness opencode
expect_refused "check: unknown harness" 'harness "nope" is not in the agent registry' check \
    --repo org/proj --pr 21 --registry "$registry" --harness nope
printf 'model-family:claude\nmodel:opus\nmodel-version:5.5\n' >"$GH_STATE/labels-30"
run check --repo org/proj --pr 30 --registry "$registry" >/dev/null ||
    fail "check without --harness must accept a record with no effort (an efforts-free harness writes none)"
ok
printf 'model-family:claude\nmodel:opus\nmodel-version:5.5\nmodel-effort:low\nmodel-effort:high\n' >"$GH_STATE/labels-36"
expect_refused "check: two efforts" 'carries 2 model-effort labels' check --repo org/proj \
    --pr 36 --registry "$registry"
printf 'model-family:claude\nmodel-family:gpt\nmodel:opus\nmodel-version:5.5\nmodel-effort:low\n' >"$GH_STATE/labels-31"
expect_refused "check: two families" 'carries 2 model-family labels' check --repo org/proj \
    --pr 31 --registry "$registry"
# Promotion still accepts historical releases.
printf 'model-family:gemini\nmodel:flash\nmodel-version:3.7\nmodel-effort:low\n' >"$GH_STATE/labels-32"
run check --repo org/proj --pr 32 --registry "$registry" --harness opencode >/dev/null ||
    fail "check must pass a version retired since the draft"
ok
# No effort label: passes for an efforts-free harness, blocks for one that
# declares efforts (including antigravity).
run check --repo org/proj --pr 23 --registry "$registry" --harness claude-code-glm >/dev/null ||
    fail "check must pass an efforts-free record for an efforts-free harness"
ok
expect_refused "check: effort owed" 'carries no model-effort label, and harness codex-cli declares efforts' \
    check --repo org/proj --pr 23 --registry "$registry" --harness codex-cli
expect_refused "check: antigravity effort owed" 'carries no model-effort label, and harness antigravity declares efforts' \
    check --repo org/proj --pr 23 --registry "$registry" --harness antigravity

echo "test-record-implementer: all $pass_count checks passed"
