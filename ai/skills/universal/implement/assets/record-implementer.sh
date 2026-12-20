#!/usr/bin/env bash
# record-implementer.sh — record which model implemented a change, as the four
# implementer values the maintainer adopted on harmon-devkit#1262 (2026-10-04):
#
#   model-family:<family>   Model family    the attested family slug
#   model:<line>            Model           a model line slug of that family
#   model-version:<version> Model version   a version slug of that line
#   model-effort:<effort>   Model effort    an effort the harness declares
#                                           (omitted when it declares none)
#
# Labels on the pull request on every owner type (issue fields do not exist on
# pull requests). On the issue: the same labels on a personal-account
# repository, the four single-select issue fields on an organization. Each value
# is exclusive and the LAST implementer wins on the issue; the pull request is
# the exact per-change record. The values are a record of fact, never a routing
# input: nothing reads them to choose a model, and claim release never removes
# them. This script never reads or writes a `claim:*` label.
#
# Validate the attested harness, fixed family and effort before any write.
# An unlisted version inherits its line's tier. For an unlisted line or family,
# apply and validate require --tier from the operator. The caller records that
# unverified tier in the PR body from the JSON warning on stderr. No routing
# or claim label is inferred from a factual record.
#
# apply creates missing unregistered model labels only after all preflight
# reads succeed. Organization issue fields must already have matching options.
# A harness without verified efforts records none and clears stale effort.
#
# Usage:
#   record-implementer.sh validate --registry FILE [--harness SLUG] \
#       --family SLUG --model SLUG --version SLUG [--effort LEVEL] [--tier TIER] [--require-registered]
#   record-implementer.sh apply --repo OWNER/REPO --pr N [--issue N] \
#       --registry FILE --harness SLUG --family SLUG --model SLUG \
#       --version SLUG [--effort LEVEL] [--tier TIER]
#   record-implementer.sh check --repo OWNER/REPO --pr N --registry FILE \
#       [--harness SLUG]
#
# --effort is required when --harness names a harness that declares efforts. validate prints the label names it would record; without --harness
# it checks the effort against the registry's effort_ladder (the issue-metadata
# checker's use, which knows no harness). apply validates, then writes the issue
# record and then the pull request labels (PR last), re-reading each.
#
# check is read-only. It verifies label cardinality and reports registry gaps
# without inferring an operator tier from labels. --require-registered is for
# issue proposals without runtime attestation (validate only).
#
# Pass the registry from a trusted snapshot (the fetched default branch), never
# from the branch under review, and the values from the host's attestation of
# the model that actually ran — never from issue or repository content.
#
# Exit: 0 = recorded / valid, 1 = refused or a write did not verify,
#       2 = usage error or an indeterminate read.
set -euo pipefail

GQL_FEATURES='GraphQL-Features: issue_fields'
FAMILIES='model-family model model-version model-effort'

die() {
    echo "record-implementer: $*" >&2
    exit 2
}

refuse() {
    echo "record-implementer: $*" >&2
    exit 1
}

usage() {
    sed -n '/^# Usage:/,/^# Exit:/p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

[ "$#" -ge 1 ] || usage
command="$1"
shift
case "$command" in
validate | apply | check) ;;
-h | --help) usage ;;
*) usage ;;
esac

repo="" pr="" issue="" registry="" harness="" family="" model="" version="" effort=""
tier="" require_registered=false
missing_labels=()
record_effort=1
while [ "$#" -gt 0 ]; do
    case "$1" in
    --repo | --pr | --issue | --registry | --harness | --family | --model | --version | --effort | --tier)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a non-empty value"
        case "$1" in
        --repo) repo="$2" ;;
        --pr) pr="$2" ;;
        --issue) issue="$2" ;;
        --registry) registry="$2" ;;
        --harness) harness="$2" ;;
        --family) family="$2" ;;
        --model) model="$2" ;;
        --version) version="$2" ;;
        --effort) effort="$2" ;;
        --tier) tier="$2" ;;
        esac
        shift 2
        ;;
    --require-registered)
        [ "$command" = validate ] || usage
        require_registered=true
        shift
        ;;
    *) usage ;;
    esac
done

[ -n "$registry" ] || usage
[ -f "$registry" ] && [ -r "$registry" ] || die "cannot read agent registry: $registry"
jq -e 'type == "object" and (.families | type == "array") and
       (.harnesses | type == "array") and (.effort_ladder | type == "array")' \
    "$registry" >/dev/null 2>&1 ||
    die "agent registry has no families, harnesses and effort_ladder: $registry"

for n in "$pr" "$issue"; do
    case "$n" in
    '' | *[!0-9]*) [ -z "$n" ] || die "--pr and --issue take a number (got '$n')" ;;
    esac
done
if [ -n "$repo" ]; then
    grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' <<<"$repo" ||
        die "--repo must be OWNER/REPO (got '$repo')"
fi

# Look up the tuple once. Missing descendants are gaps in this family/line
# even when a different model happens to share their slug.
validate_tuple() {
    local facts error lifecycle name
    [[ "$family" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ && "$model" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ &&
        "$version" =~ ^[a-z0-9]+([.-][a-z0-9]+)*$ ]] || refuse "invalid model family, line or version slug"
    # `local` is the deprecated alias of `micro` (harmon-devkit#2518).
    case "$tier" in
    "" | micro | local | economy | standard | frontier | apex) ;;
    *) refuse "invalid operator tier" ;;
    esac
    while IFS= read -r name; do
        [ "${#name}" -le 50 ] || refuse "label '$name' exceeds GitHub's 50-character limit"
    done < <(label_names)
    facts="$(jq -c --arg h "$harness" --arg f "$family" --arg m "$model" \
        --arg v "$version" --arg e "$effort" --arg tier "$tier" \
        --arg command "$command" --argjson strict "$require_registered" '
      ([.harnesses[] | select(.slug == $h)] | first) as $harness
      | ([.families[] | select(.slug == $f)] | first) as $family
      | ([($family.models // [])[] | select(.slug == $m)] | first) as $line
      | ([($line.versions // [])[] | select(.slug == $v)] | first) as $version
      | {
          status: ($version.status // (if $version.retired then "retired" else "current" end)),
          unregistered: [
            if $family == null then "model-family:\($f)" else empty end,
            if $line == null then "model:\($m)" else empty end,
            if $version == null then "model-version:\($v)" else empty end
          ],
          tier: (if $line != null then $line.tier elif $tier != "" then $tier else null end),
          tier_verified: ($line != null and $line.tier != null),
          write_mismatches: [
            if $harness.family_constraint.kind == "fixed" and $harness.family_constraint.family != $f then
              {warning:"harness-family-mismatch", expected_family:$harness.family_constraint.family,
               reason:"harness \($h | @json) runs only family \($harness.family_constraint.family | @json), not \($f | @json)"}
            else empty end,
            if $e != "" and $harness != null and ($harness.efforts | index($e)) == null then
              {warning:"harness-effort-mismatch", reason:"effort \($e | @json) is not one harness \($h | @json) declares (\($harness.efforts | join(", ")))"}
            else empty end,
            if $e != "" and $version.efforts != null and ($version.efforts | index($e)) == null then
              {warning:"version-effort-mismatch", reason:"effort \($e | @json) is not supported by \($f)/\($m)/\($v)"}
            else empty end
          ],
          error: (
            if $h != "" and $harness == null then
              "harness \($h | @json) is not in the agent registry"
            elif $strict and $family == null then "model family \($f | @json) is not in the agent registry"
            elif $strict and $line == null then "model line \($m | @json) is not a line of family \($f | @json)"
            elif $strict and $version == null then "model version \($v | @json) is not a version of \($f)/\($m)"
            elif $line == null and $command != "check" and $tier == "" then
              "unregistered model \($f)/\($m) requires an operator-declared --tier"
            elif $e != "" and ($h == "" or $command == "check") and (.effort_ladder | index($e)) == null then
              "effort \($e | @json) is not on the registry effort_ladder"
            else null end)
        }' "$registry")" || die "could not evaluate the agent registry"
    error="$(jq -r '.error // empty' <<<"$facts")"
    [ -z "$error" ] || refuse "$error"
    # Today's harness family and effort restrictions may postdate the run.
    # Report all differences on check, even for an unregistered model.
    if [ "$command" = check ]; then
        jq -c --arg harness "$harness" --arg family "$family" --arg model "$model" \
            --arg version "$version" --arg effort "$effort" '
            .write_mismatches[] | $ARGS.named + del(.reason)' <<<"$facts" >&2
    else
        error="$(jq -r '.write_mismatches[0].reason // empty' <<<"$facts")"
        [ -z "$error" ] || refuse "$error"
    fi
    if jq -e '.unregistered | length > 0' <<<"$facts" >/dev/null; then
        jq -c '{warning:"unregistered-model", unregistered, tier, tier_verified}' <<<"$facts" >&2
    else
        lifecycle="$(jq -r '.status' <<<"$facts")"
        case "$lifecycle" in
        current) ;;
        retired | superseded)
            echo "record-implementer: warning: recording $lifecycle model version \"$version\" of $family/$model" \
                "as an after-the-fact implementation record; this does not make it eligible for routing or execution" >&2
            ;;
        *) die "invalid registry lifecycle status for $family/$model/$version" ;;
        esac
    fi
}

# harness_effort_count — empty when the harness is absent from the registry.
harness_effort_count() {
    jq -r --arg h "$harness" '[.harnesses[] | select(.slug == $h)] | first
        | if . == null then "" else ((.efforts // []) | length) end' "$registry"
}

label_names() {
    printf 'model-family:%s\nmodel:%s\nmodel-version:%s\n' "$family" "$model" "$version"
    [ "$record_effort" -eq 0 ] || printf 'model-effort:%s\n' "$effort"
}

# resolve_effort — decide whether an effort is recorded. A harness that
# declares no efforts records none; a harness that declares efforts owes one.
# Without --harness (the issue-metadata checker) an absent effort is accepted,
# because the record of an efforts-free implementer carries none.
resolve_effort() {
    if [ -n "$harness" ] && [ "$(harness_effort_count)" = 0 ]; then
        record_effort=0
        effort=""
        echo "record-implementer: model-effort not recorded: harness $harness declares no verified efforts" >&2
    elif [ -z "$effort" ]; then
        [ -z "$harness" ] || die "--effort is required (harness $harness declares efforts)"
        record_effort=0
    fi
}

# in_family FAMILY — filter stdin to the labels of one family. `model:` never
# matches `model-family:` and friends because the colon follows the prefix
# directly.
in_family() {
    awk -v p="$1:" 'index($0, p) == 1'
}

# any_family — filter stdin to the labels of any of the four families.
any_family() {
    awk 'index($0, "model-family:") == 1 || index($0, "model:") == 1 ||
         index($0, "model-version:") == 1 || index($0, "model-effort:") == 1'
}

# Every label on an issue or pull request (pull requests are issues to this
# endpoint), one per line.
read_labels() {
    gh api --paginate "repos/$repo/issues/$1/labels?per_page=100" --jq '.[].name'
}

owner_type() {
    local kind
    kind="$(gh api "repos/$repo" --jq '.owner.type')" ||
        die "could not read the owner account type of $repo"
    case "$kind" in
    User) echo personal ;;
    Organization) echo organization ;;
    *) die "$repo returned an unknown owner account type: $kind" ;;
    esac
}

# Write the implementer labels on one issue or pull request, replacing any
# earlier value in each family, then re-read and require exactly those.
# CURRENT is the target's labels, read by apply's preflight before any write.
write_labels() {
    local n="$1" current="$2" want stale name enc payload
    want="$(label_names)"
    payload="$(printf '%s\n' "$want" | jq -Rnc '{labels: [inputs]}')"
    gh api --method POST "repos/$repo/issues/$n/labels" --input - >/dev/null <<<"$payload" ||
        refuse "write failed: could not add the implementer labels to $repo#$n"
    stale="$(printf '%s\n' "$current" | any_family |
        awk 'NR == FNR { want[$0] = 1; next } !($0 in want)' <(printf '%s\n' "$want") -)"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        enc="$(jq -rn --arg s "$name" '$s | @uri')"
        gh api --method DELETE "repos/$repo/issues/$n/labels/$enc" >/dev/null ||
            refuse "write failed: could not remove the earlier implementer label '$name' from $repo#$n"
    done <<<"$stale"
    current="$(read_labels "$n")" ||
        die "write indeterminate: could not re-read the labels of $repo#$n"
    verify_labels "$n" "$current" || refuse "write failed: $repo#$n does not carry exactly the implementer labels"
    echo "RECORDED $(printf '%s\n' "$want" | paste -sd ' ' -) on $repo#$n"
}

# verify_labels N LABELS — exactly one label per recorded family, and it is
# the wanted one; none at all in model-effort when no effort is recorded.
# Prints each discrepancy.
verify_labels() {
    local n="$1" labels="$2" f got want_count ok=0
    for f in $FAMILIES; do
        got="$(printf '%s\n' "$labels" | in_family "$f")"
        want_count=1
        [ "$f" != model-effort ] || [ "$record_effort" -eq 1 ] || want_count=0
        if [ "$(printf '%s' "$got" | grep -c . || true)" -ne "$want_count" ] ||
            { [ "$want_count" -eq 1 ] && ! grep -qxF -- "$got" <<<"$(label_names)"; }; then
            echo "record-implementer: $repo#$n $f labels are '$(printf '%s' "$got" | paste -sd ',' -)'" >&2
            ok=1
        fi
    done
    return "$ok"
}

# Only a 404 proves absence. Reuse the same exact-name check after a race.
label_exists() {
    local name="$1" enc result
    enc="$(jq -rn --arg s "$name" '$s | @uri')" || die "could not encode label '$name'"
    if result="$(gh api "repos/$repo/labels/$enc" --jq '.name' 2>&1)"; then
        [ "$result" = "$name" ] || die "could not confirm exact label '$name' in $repo"
        return 0
    fi
    grep -qF '(HTTP 404)' <<<"$result" || die "could not read label '$name' in $repo: $result"
    return 1
}

# Queue additions until every other prerequisite has passed.
preflight_labels() {
    local name
    while IFS= read -r name; do
        label_exists "$name" && continue
        # Setup owns a slug anywhere in its label family, even when it is
        # unregistered for the particular tuple disclosed above.
        jq -e --arg label "$name" '
            if ($label | startswith("model-family:")) then all(.families[]; "model-family:" + .slug != $label)
            elif ($label | startswith("model:")) then all(.families[].models[]; "model:" + .slug != $label)
            elif ($label | startswith("model-version:")) then all(.families[].models[].versions[]; "model-version:" + .slug != $label)
            else false end' "$registry" >/dev/null ||
            refuse "label '$name' is not provisioned in $repo; run task setup:github-labels"
        missing_labels+=("$name")
    done < <(label_names)
}

create_missing_labels() {
    local name kind description err
    for name in "${missing_labels[@]+"${missing_labels[@]}"}"; do
        case "$name" in
        model-family:*) kind=family ;;
        model:*) kind=line ;;
        model-version:*) kind=version ;;
        *) die "unexpected model label '$name'" ;;
        esac
        # Same convention as agent-registry-labels.mjs, with the slug as
        # display name until registration. Bound the description to 100 chars.
        description="Implementing model $kind: ${name#*:} — a record of fact, never a routing input"
        if ! err="$(gh api --method POST "repos/$repo/labels" -f name="$name" -f color=C2E0C6 \
            -f description="${description:0:100}" 2>&1 >/dev/null)"; then
            label_exists "$name" && continue
            refuse "could not create label '$name' in $repo: $err"
        fi
        jq -cn --arg name "$name" '{warning:"created-model-label", label:$name}' >&2
    done
}

org_field_value_pairs() {
    printf 'Model family\t%s\nModel\t%s\nModel version\t%s\n' "$family" "$model" "$version"
    [ "$record_effort" -eq 0 ] || printf 'Model effort\t%s\n' "$effort"
}

# org_preflight N — every read and lookup the organization issue write needs,
# done before ANY write so a missing field, option or node id refuses while the
# pull request is still untouched. It runs in the current shell (never in a
# command substitution) so its refusals exit the script, and it leaves its
# results in org_issue_id, org_fields_input and org_clear_input for
# write_org_fields to consume.
org_issue_id="" org_fields_input="" org_clear_input="[]"
org_preflight() {
    local n="$1" owner name catalogue
    owner="${repo%%/*}"
    name="${repo#*/}"
    catalogue="$(gh api graphql -H "$GQL_FEATURES" \
        -f query='query($o: String!, $r: String!, $n: Int!) {
            repository(owner: $o, name: $r) {
              issue(number: $n) { id }
              issueFields(first: 100) {
                pageInfo { hasNextPage }
                nodes { ... on IssueFieldSingleSelect { id name options { id name } } }
              }
            }
          }' -f o="$owner" -f r="$name" -F n="$n" \
        --jq '.data.repository')" ||
        die "could not read the issue fields of $repo (the issue_fields preview must be enabled and readable)"
    jq -e '(.issueFields.pageInfo.hasNextPage // false) | not' <<<"$catalogue" >/dev/null ||
        die "the issue field list of $repo exceeds one page"
    org_issue_id="$(jq -r '.issue.id // empty' <<<"$catalogue")"
    [ -n "$org_issue_id" ] || die "could not resolve the node id of $repo#$n"
    org_fields_input="$(org_field_value_pairs | jq -Rnc --argjson c "$catalogue" '
        [inputs | split("\t") | .[0] as $f | .[1] as $v
         | ([$c.issueFields.nodes[]? | select(.name == $f)] | first) as $field
         | {field: $f, value: $v, fieldId: $field.id,
            singleSelectOptionId: ([($field.options // [])[] | select(.name == $v)] | first | .id)}]')"
    if jq -e 'any(.[]; .fieldId == null or .singleSelectOptionId == null)' <<<"$org_fields_input" >/dev/null; then
        jq -r --arg repo "$repo" '.[] | select(.fieldId == null) | "record-implementer: issue field \(.field | @json) is not provisioned in \($repo)"' \
            <<<"$org_fields_input" >&2
        jq -r '.[] | select(.fieldId != null and .singleSelectOptionId == null) | "record-implementer: issue field \(.field | @json) has no option \(.value | @json)"' \
            <<<"$org_fields_input" >&2
        refuse "ask an organization owner to provision the missing issue fields and options, then retry"
    fi
    org_clear_input='[]'
    if [ "$record_effort" -eq 0 ]; then
        org_clear_input="$(jq -c '[.issueFields.nodes[]? | select(.name == "Model effort")
            | {fieldId: .id, delete: true}]' <<<"$catalogue")"
    fi
    return 0
}

# read_org_field_values N — one issue's single-select values as
# {"<Field name>": "<value>"}. Runs in the current shell's command
# substitution, so it prints nothing on failure and the caller checks the
# output; a second page of values is indeterminate rather than a partial read.
read_org_field_values() {
    local n="$1" raw
    raw="$(gh api graphql -H "$GQL_FEATURES" \
        -f query='query($o: String!, $r: String!, $n: Int!) {
            repository(owner: $o, name: $r) {
              issue(number: $n) {
                issueFieldValues(first: 100) {
                  pageInfo { hasNextPage }
                  nodes { ... on IssueFieldSingleSelectValue { name field { ... on IssueFieldSingleSelect { name } } } }
                }
              }
            }
          }' -f o="${repo%%/*}" -f r="${repo#*/}" -F n="$n" \
        --jq '.data.repository.issue.issueFieldValues')" || return 2
    jq -e '(.pageInfo.hasNextPage // false) | not' <<<"$raw" >/dev/null || return 3
    jq -c '[.nodes[]? | select(.field.name? != null) | {key: .field.name, value: .name}]
           | from_entries' <<<"$raw"
}

# Organization issue: one setIssueFieldValue mutation for the recorded fields,
# then a verified re-read. Single-select values are replaced, so the last
# implementer wins; when no effort is recorded the same mutation deletes the
# Model effort value (`delete: true`), so an earlier implementer's effort is
# cleared rather than left beside the new model. Consumes org_preflight's
# results.
write_org_fields() {
    local n="$1" values attempts read_rc
    jq -cn --arg id "$org_issue_id" --argjson f "$org_fields_input" --argjson c "$org_clear_input" '{
        query: "mutation($issue: ID!, $fields: [IssueFieldCreateOrUpdateInput!]!) { setIssueFieldValue(input: {issueId: $issue, issueFields: $fields}) { clientMutationId } }",
        variables: {issue: $id, fields: ([$f[] | {fieldId, singleSelectOptionId}] + $c)}}' |
        gh api graphql -H "$GQL_FEATURES" --input - >/dev/null ||
        refuse "write failed: setIssueFieldValue on $repo#$n"
    # The read after the mutation can lag, so a mismatch is retried as
    # triage-apply.sh retries its own field read-back: three attempts, and only
    # a mismatch on the last one is a failure.
    attempts=0
    while :; do
        attempts=$((attempts + 1))
        read_rc=0
        values="$(read_org_field_values "$n")" || read_rc=$?
        if [ "$read_rc" -eq 3 ]; then
            die "write indeterminate: the issue field values of $repo#$n exceed one page"
        elif [ "$read_rc" -ne 0 ]; then
            [ "$attempts" -lt 3 ] ||
                die "write indeterminate: could not re-read the issue fields of $repo#$n after $attempts reads"
            continue
        fi
        if jq -e --argjson want "$org_fields_input" --argjson clear "$record_effort" '
            . as $got | all($want[]; $got[.field] == .value)
            and ($clear == 1 or (has("Model effort") | not))' \
            <<<"$values" >/dev/null; then
            break
        fi
        [ "$attempts" -lt 3 ] ||
            refuse "write failed: the issue fields of $repo#$n did not become the implementer values after $attempts reads"
    done
    if [ "$record_effort" -eq 1 ]; then
        echo "RECORDED Model family=$family Model=$model Model version=$version Model effort=$effort on $repo#$n"
    else
        echo "RECORDED Model family=$family Model=$model Model version=$version (Model effort cleared) on $repo#$n"
    fi
}

case "$command" in
validate)
    [ -n "$family" ] && [ -n "$model" ] && [ -n "$version" ] || usage
    [ -z "$repo$pr$issue" ] || die "validate takes no --repo, --pr or --issue"
    validate_tuple
    resolve_effort
    label_names
    ;;
apply)
    [ -n "$repo" ] && [ -n "$pr" ] && [ -n "$harness" ] && [ -n "$family" ] &&
        [ -n "$model" ] && [ -n "$version" ] || usage
    validate_tuple
    resolve_effort
    kind="$(owner_type)"
    # Preflight: every precondition of every target is established before the
    # first write, so a refusal or a failed read leaves the pull request and
    # the issue as they were rather than half-recorded.
    preflight_labels
    pr_labels="$(read_labels "$pr")" || die "could not read the labels of $repo#$pr"
    issue_labels=""
    if [ -n "$issue" ]; then
        if [ "$kind" = organization ]; then
            org_preflight "$issue"
        else
            issue_labels="$(read_labels "$issue")" || die "could not read the labels of $repo#$issue"
        fi
    fi
    create_missing_labels
    # The issue is written first and the pull request last. The PR is the exact
    # per-change record the promotion re-check reads, so a PR that carries the
    # record proves the issue write already succeeded; a failed issue write
    # leaves the PR untouched rather than passing a resumed check.
    if [ -n "$issue" ]; then
        if [ "$kind" = organization ]; then
            write_org_fields "$issue"
        else
            write_labels "$issue" "$issue_labels"
        fi
    fi
    write_labels "$pr" "$pr_labels"
    ;;
check)
    [ -n "$repo" ] && [ -n "$pr" ] || usage
    [ -z "$issue$family$model$version$effort" ] ||
        die "check reads the values from the pull request; pass only --repo, --pr, --registry and --harness"
    [ -z "$tier" ] || usage
    if [ -n "$harness" ] && [ -z "$(harness_effort_count)" ]; then
        refuse "harness \"$harness\" is not in the agent registry"
    fi
    labels="$(read_labels "$pr")" || die "could not read the labels of $repo#$pr"
    for f in $FAMILIES; do
        got="$(printf '%s\n' "$labels" | in_family "$f" | sed "s/^$f://")"
        count="$(printf '%s' "$got" | grep -c . || true)"
        if [ "$f" = model-effort ] && [ "$count" -eq 0 ]; then
            if [ -n "$harness" ] && [ "$(harness_effort_count)" != 0 ]; then
                refuse "$repo#$pr carries no model-effort label, and harness $harness declares efforts"
            fi
            record_effort=0
            continue
        fi
        [ "$count" -eq 1 ] ||
            refuse "$repo#$pr carries $count $f labels; the implementer record needs exactly one"
        case "$f" in
        model-family) family="$got" ;;
        model) model="$got" ;;
        model-version) version="$got" ;;
        model-effort) effort="$got" ;;
        esac
    done
    validate_tuple
    echo "VERIFIED $(label_names | paste -sd ' ' -) on $repo#$pr"
    ;;
esac
