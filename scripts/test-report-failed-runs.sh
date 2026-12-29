#!/usr/bin/env bash
# Offline test of scripts/report-failed-runs.sh and of the workflow that runs
# it. A fake `gh` answers from one JSON file (the "world", in the shape of
# recorded GitHub API answers) and applies the writes to it, so whole sequences
# of failures and recoveries run without a network. With --workflow it checks
# only the workflow file.
# Must stay portable to bash 3.2 and BSD tools.
# shellcheck disable=SC2016 # jq programs and workflow expressions are literal
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/test-report-failed-runs.XXXXXX")"
trap 'rm -rf "$work"' EXIT
passed=0
case_name=start

fail() { # shell-robustness: ok — this reporter always exits 1
    echo "TEST FAIL: ${case_name}: $*" >&2
    [ ! -s "$work/output" ] || sed 's/^/    output: /' "$work/output" >&2
    exit 1
}

pass() {
    passed=$((passed + 1))
    return 0
}

# ── The watched list and the workflow file ───────────────────────────

# must_watch FILE — every workflow with a schedule, the build, and the
# devcontainer build, whose result is a required check.
must_watch() {
    case "${1##*/}" in
    build.yml | build.yml.jinja | *devcontainer-build.yml*) return 0 ;;
    esac
    # The key itself, in block or flow form, not in a comment.
    grep -Eq '^[^#]*[[:space:]{,"'\'']cron["'\'']?[[:space:]]*:' "$1"
}

# workflow_name FILE — a workflow without a `name:` is known by its path. This is
# no YAML parser: it takes off one pair of outer quotes. unclear_name NAME tells
# when that may not be the name that GitHub knows.
workflow_name() {
    local name
    name="$(sed -n 's/^name:[[:space:]]*//p' "$1" | sed -n '1{s/[[:space:]]*$//;s/^"\(.*\)"$/\1/;s/^'\''\(.*\)'\''$/\1/;p;}')"
    echo "${name:-.github/workflows/${1##*/}}"
}
unclear_name() {
    case "$1" in [\>\|\&\*!]* | *[\'\"\\#]*) return 0 ;; esac
    return 1
}
how_to_write="write its name in one line, without a comment behind it, without a quote, a backslash or a # in it, and not beginning with >, |, &, * or !"

# urgent_complaints TREE — in the watched list the word "urgent" may stand only in
# a name or as the exact mark behind it. Anywhere else it looks like a mark and is none.
urgent_complaints() {
    local file="$1/.github/workflows/report-failed-runs.yml" marked
    awk '
        on && /^[[:space:]]*[^[:space:]#-]/ { exit }
        /^    workflows:/ { on = 1 }
        !on { next }
        { rest = $0 }
        # The name, which may hold a # too, and then the mark.
        sub(/^ +- +("[^"]*"|\047[^\047]*\047|[^"\047#[:space:]]([^[:space:]]|[[:space:]]+[^#[:space:]])*)/, "", rest) {
            sub(/^[[:space:]]+# urgent[[:space:]]*$/, "", rest)
        }
        tolower(rest) ~ /urgent/ {
            sub(/^ +/, "")
            print $0 ": write the mark exactly as # urgent behind a name, or take it out"
        }
    ' "$file"
    marked="$("$1/scripts/report-failed-runs.sh" --urgent)"
    if [ -n "$marked" ] && ! grep -Eq '^ +NOTIFICATION_PUSHOVER: "true"$' "$file"; then
        echo "take out the mark # urgent: it does nothing without Pushover (the use_pushover answer)"
    fi
}

# complaints TREE — one line for each workflow of TREE that must be watched and
# is not, or whose name does not tell for certain which workflow it is. The report
# knows a workflow by its name, so no other file at all may have the same one.
complaints() {
    local file name watched all
    watched="$("$1/scripts/report-failed-runs.sh" --watched)"
    all="$(for file in "$1"/.github/workflows/*.y*ml; do workflow_name "$file"; done)"
    for file in "$1"/.github/workflows/*.y*ml; do
        must_watch "$file" || continue
        name="$(workflow_name "$file")"
        if unclear_name "$name"; then
            echo "${file##*/}: $how_to_write"
        elif [ "$(grep -Fxc -- "$name" <<<"$all")" -gt 1 ]; then
            echo "${file##*/}: another workflow is called $name too; rename one"
        elif ! grep -Fxq -- "$name" <<<"$watched"; then
            echo "${file##*/}: add $name to the workflows: list of report-failed-runs.yml"
        fi
    done
}

workflow="$repo/.github/workflows/report-failed-runs.yml"

case_name="every unattended workflow is watched"
found="$(complaints "$repo")"
[ -z "$found" ] || fail "$found"
pass

case_name="every urgent mark works"
found="$(urgent_complaints "$repo")"
[ -z "$found" ] || fail "$found"
pass

# Only in harmon-init, which its answers file marks: another repository may have
# a template/ too. A name in the template's list must be rendered under exactly
# the condition that renders its workflow file.
template="$repo/template/.github/workflows"
if [ -f "$repo/.dogfood-answers.yml" ]; then
    case_name="the template's list follows the conditions of its workflow files"
    checked=0
    for file in "$template"/*; do
        must_watch "$file" || continue
        base="${file##*/}"
        ! unclear_name "$(workflow_name "$file")" || fail "$base: $how_to_write"
        entry="      - \"$(workflow_name "$file")\""
        case "$base" in
        '[% if '*) expected="${base%%\%\]*}%]
$entry
[% endif %]" found="$(grep -Fx -B1 -A1 -- "$entry" "$template/report-failed-runs.yml.jinja" || true)" ;;
        *) expected="    workflows:
$entry" found="$(grep -Fx -B1 -- "$entry" "$template/report-failed-runs.yml.jinja" || true)" ;;
        esac
        [ "$found" = "$expected" ] || fail "$base needs: $expected"
        checked=$((checked + 1))
    done
    [ "$checked" -gt 1 ] || fail "it found no template workflow to compare"
    pass
fi

case_name="the workflow holds only what it needs"
permissions="$(awk '/^permissions:/ { on = 1; next } on && /^[^ #]/ { exit } on && NF { print $1 $2 }' "$workflow" | sort | tr '\n' ' ')"
[ "$permissions" = "actions:read contents:read issues:write " ] || fail "permissions are: $permissions"
[ "$(grep -c 'permissions:' "$workflow")" = 1 ] || fail "a job sets permissions of its own"
grep -Eq '^ +GH_TOKEN: \$\{\{ github\.token \}\}$' "$workflow" || fail "it does not use GITHUB_TOKEN"
pass

# sending_complaints FILE — a workflow without a channel and without Pushover has
# no stored secret, no condition and no start by hand. Any other has exactly the
# secrets of its services, and only in the step that sends and holds no token.
sending_complaints() {
    local code names="" name channel pushover sender expected before after id
    code="$(grep -Ev '^ *#' "$1")"
    sender="$(grep -Fxc '      - name: Send the message' <<<"$code" || true)"
    channel="$(sed -n 's/^          NOTIFICATION_CHANNEL: //p' <<<"$code")"
    pushover="$(sed -n 's/^          NOTIFICATION_PUSHOVER: //p' <<<"$code")"
    case "$channel" in
    '' | none) ;;
    slack) names="SLACK_WEBHOOK_URL" ;;
    telegram) names="TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID" ;;
    discord) names="DISCORD_WEBHOOK_URL" ;;
    *) echo "unknown channel: $channel" ;;
    esac
    case "$pushover" in
    '') ;;
    '"true"') names="$names PUSHOVER_APP_TOKEN PUSHOVER_USER_KEY" ;;
    *) echo "NOTIFICATION_PUSHOVER must be left out or be \"true\"" ;;
    esac
    if [ -n "$names" ]; then expected=1; else expected=0; fi
    [ "$sender" = "$expected" ] || echo "it has $sender steps that send, not $expected"

    # The watched names with their comments and the mention are plain data, where
    # the word may stand. With an expression in it, a line is not plain.
    before="$(sed -e '/^      - name: Send the message$/,$d' \
        -e '/^    workflows:/,/^ *[^ -]/{/^ *- /{/\${{/!d;};}' -e '/^ *MENTION: /{/\${{/!d;}' <<<"$code")"
    after="$(sed -n '/^      - name: Send the message$/,$p' <<<"$code")"
    ! grep -iq 'secrets' <<<"$before" || echo "a stored secret is outside of the step that sends"
    expected="$(for name in $names; do echo "          $name: \${{ secrets.$name }}"; done)"
    [ "$(grep -i 'secrets' <<<"$after" || true)" = "$expected" ] || echo "the step that sends does not have exactly these secrets: $names"
    ! grep -Eq 'GH_TOKEN|github\.token|GITHUB_TOKEN' <<<"$after" || echo "the step that sends has the token for GitHub"
    # The text and the mark come from the step that runs the report. A wrong id or
    # name in one of these lines loses messages, and no run fails for it.
    id="$(awk '
        sub(/^      - /, "        ") { id = "" }
        /^        id: / { id = $2 }
        /^        run: \.\/scripts\/report-failed-runs\.sh$/ { print id }
    ' <<<"$code")"
    expected=""
    [ "$sender" = 0 ] || expected="          MESSAGE: >-
            \${{ github.event_name == 'workflow_dispatch'
            || steps.${id:-<missing>}.outputs.message }}"
    [ -z "$pushover" ] || expected="$expected
          URGENT: \${{ inputs.urgent || steps.${id:-<missing>}.outputs.urgent }}"
    [ "$(grep -E 'MESSAGE:|URGENT:|event_name|steps\.' <<<"$after" || true)" = "$expected" ] ||
        echo "the step that sends needs exactly these lines, with the id that stands above the run line of the report: ${expected:-none}"

    expected="run: ./scripts/report-failed-runs.sh"
    [ "$sender" = 0 ] || expected="$expected
run: ./scripts/send-notification.sh"
    [ "$(grep -E '^ +(- )?run:' <<<"$code" | sed 's/^ *//')" = "$expected" ] || echo "a run step holds more than a script"
    [ "$(grep -Ec '^ +(- )?uses:' <<<"$code")" = 1 ] || echo "it uses another action than the checkout"

    # A condition may only keep a test message away from the report. A job that is
    # skipped for another reason could replace a waiting one.
    expected=""
    [ "$sender" = 0 ] || expected="        id: ${id:-<missing>}
        if: github.event_name == 'workflow_run'"
    [ "$(grep -E -B1 '^ +(- )?if:' <<<"$code" || true)" = "$expected" ] ||
        echo "the workflow needs exactly this condition, directly below the id of the step that runs the report: ${expected:-none}"
    expected=0
    [ "$sender" = 0 ] || expected=1
    [ "$(grep -Ec '^  workflow_dispatch:' <<<"$code" || true)" = "$expected" ] || echo "it can be started by hand if and only if it sends"
    # Nor may a test message replace a waiting report.
    expected="  group: report-failed-runs"
    [ "$sender" = 0 ] || expected="$expected\${{ github.event_name == 'workflow_dispatch' && '-test' || '' }}"
    [ "$(grep -E '^ +group:' <<<"$code")" = "$expected" ] || echo "two reports can write at the same time, or a test replaces one"
    # The text of a test names the repository and says what it is, and with
    # Pushover how to stop it.
    if [ "$sender" != 0 ]; then
        expected="{0}: this is a test message"
        [ -z "$pushover" ] || expected="$expected|inputs.urgent && ' Pushover repeats it for 3 hours, until you acknowledge it"
        while IFS= read -r name; do
            grep -Fq -- "$name" <<<"$after" || echo "the text to send lacks: $name"
        done <<<"$(tr '|' '\n' <<<"$expected|github.repository")"
    fi
    # The text and the other inputs reach the script through env only.
    ! grep -Eq '^ +(- )?run:.*\$\{\{' <<<"$code" || echo "a run step holds an expression"
}

case_name="the workflow sends with exactly the secrets of its services"
found="$(sending_complaints "$workflow")"
[ -z "$found" ] || fail "$found"
pass

case_name="the workflow runs trusted code on derived state"
grep -Eq '^ +ref: \$\{\{ github\.event\.repository\.default_branch \}\}$' "$workflow" || fail "the checkout is not the default branch"
grep -Eq '^    branches: \[main\]$' "$workflow" || fail "pull request branches start it"
grep -Eq '^    types: \[completed\]$' "$workflow" || fail "it does not wait for the result"
grep -Eq '^  cancel-in-progress: false$' "$workflow" || fail "a newer event can cancel a write"
grep -Eq '^ +MENTION: "[^"]+"$' "$workflow" || fail "nobody is mentioned"
grep -Eq '^ +RUN_ID: \$\{\{ github\.event\.workflow_run\.id \}\}$' "$workflow" || fail "the script does not get the triggering run"
grep -Eq '^ +DEFAULT_BRANCH: \$\{\{ github\.event\.repository\.default_branch \}\}$' "$workflow" || fail "the script does not get the default branch"
pass

if [ "${1:-}" = --workflow ]; then
    echo "report-failed-runs workflow OK: $passed checks"
    exit 0
fi

case_name="a weaker workflow is refused"
sample="$work/sample.yml"
cat >"$work/good.yml" <<'EOF'
on:
  workflow_run:
    workflows:
      - "Build & Validate"
      - "Nightly"
  workflow_dispatch:
    inputs:
      urgent:
        type: boolean
concurrency:
  group: report-failed-runs${{ github.event_name == 'workflow_dispatch' && '-test' || '' }}
jobs:
  report:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@0000
      - name: Update the rolling issue
        id: report
        if: github.event_name == 'workflow_run'
        env:
          GH_TOKEN: ${{ github.token }}
          MENTION: "owner"
        run: ./scripts/report-failed-runs.sh
      - name: Send the message
        env:
          MESSAGE: >-
            ${{ github.event_name == 'workflow_dispatch'
            && format('{0}: this is a test message.{1}', github.repository,
            inputs.urgent && ' Pushover repeats it for 3 hours, until you acknowledge it.' || '')
            || steps.report.outputs.message }}
          NOTIFICATION_CHANNEL: slack
          SLACK_WEBHOOK_URL: ${{ secrets.SLACK_WEBHOOK_URL }}
          URGENT: ${{ inputs.urgent || steps.report.outputs.urgent }}
          NOTIFICATION_PUSHOVER: "true"
          PUSHOVER_APP_TOKEN: ${{ secrets.PUSHOVER_APP_TOKEN }}
          PUSHOVER_USER_KEY: ${{ secrets.PUSHOVER_USER_KEY }}
        run: ./scripts/send-notification.sh
EOF
[ -z "$(sending_complaints "$work/good.yml")" ] || fail "false alarm: $(sending_complaints "$work/good.yml")"
refuses() {
    ! cmp -s "$sample" "$work/good.yml" || fail "this changes nothing: $1"
    [ -n "$(sending_complaints "$sample")" ] || fail "it accepts: $1"
}
while IFS= read -r change; do
    sed "$change" "$work/good.yml" >"$sample"
    refuses "$change"
done <<'EOF'
s/NOTIFICATION_CHANNEL: slack/NOTIFICATION_CHANNEL: telegram/
s/NOTIFICATION_CHANNEL: slack/NOTIFICATION_CHANNEL: none/
s/NOTIFICATION_CHANNEL: slack/NOTIFICATION_CHANNEL: email/
/NOTIFICATION_PUSHOVER/d
s/secrets.PUSHOVER_USER_KEY/secrets.CI_APP_PRIVATE_KEY/
/PUSHOVER_USER_KEY/d
s/run: .*send-notification.sh/& "${{ inputs.text }}"/
s/run: .*send-notification.sh/run: env/
s/if: .*/if: github.event.workflow_run.conclusion == 'failure'/
/^        if:/{h;d;};/- name: Send the message/G
/^        if:/d;/- uses:/{G;s/$/        if: github.event_name == 'workflow_run'/;}
s/'-test'/''/
s/this is a test message/hello/
s/github.repository/'x'/
s/ until you acknowledge it//
s/steps.report.outputs.message/inputs.text/
s/ MESSAGE:/ MESSAGES:/
/ 'workflow_dispatch'$/d
s/'workflow_dispatch'$/'workflow_run'/
/^        id:/d
s/id: report/id: other/
s/^        env:/      - env:/
s/^  workflow_dispatch:/  push:/
s/MENTION: .*/MENTION: ${{ secrets.CI_APP_PRIVATE_KEY }}/
s/- "Nightly"/- ${{ secrets.CI_APP_PRIVATE_KEY }}/
/URGENT:/d
s/URGENT: .*/URGENT: "false"/
s/inputs.urgent || //
s/ || steps.report.outputs.urgent//
/PUSHOVER/d
EOF
# A line of the good one, and what somebody adds below it.
while IFS='|' read -r place added; do
    awk -v place="$place" -v added="$added" '{ print } index($0, place) == 1 { print added }' "$work/good.yml" >"$sample"
    refuses "$added"
done <<'EOF'
          GH_TOKEN:|          ALL: ${{ toJSON(secrets) }}
          GH_TOKEN:|          SLACK_WEBHOOK_URL: ${{ secrets.SLACK_WEBHOOK_URL }}
          PUSHOVER_USER_KEY:|          GH_TOKEN: ${{ github.token }}
          PUSHOVER_USER_KEY:|          EXTRA: ${{ secrets['SNYK_TOKEN'] }}
  report:|    if: github.event_name == 'workflow_run'
      - name: Send the message|        if: always()
      - uses:|      - uses: somebody/else@0000
EOF
pass

case_name="the word secrets in plain data is no stored secret"
# The good one again, without a channel and without Pushover.
sed -e '/^  workflow_dispatch:/,/^        type:/d' -e 's/\(group: report-failed-runs\).*/\1/' -e '/^        if:/d' \
    -e '/- name: Send the message/,$d' "$work/good.yml" >"$work/silent.yml"
for file in good silent; do
    while IFS= read -r change; do
        sed "$change" "$work/$file.yml" >"$sample"
        ! cmp -s "$sample" "$work/$file.yml" || fail "this changes nothing: $change"
        found="$(sending_complaints "$sample")"
        [ -z "$found" ] || fail "false alarm in the $file one: $change: $found"
    done <<'EOF'
s/MENTION: .*/MENTION: "acme\/secrets"/
s/"Nightly"/"Rotate secrets"/
s/"Nightly"/& # rotates the secrets/
EOF
done
pass

# ── The fake GitHub ──────────────────────────────────────────────────

tree="$work/tree"
mkdir -p "$work/bin" "$tree/scripts" "$tree/.github/workflows"
cp "$repo/scripts/report-failed-runs.sh" "$tree/scripts/"
cat >"$tree/.github/workflows/report-failed-runs.yml" <<'EOF'
name: Report Failed Runs
on:
  workflow_run:
    types: [completed]
    workflows:
      # a comment, and every way to write a name
      - "Build & Validate"
      - 'Nightly' # trailing comment

      - Weekly scan # trailing comment
  workflow_dispatch:
    inputs:
      urgent:
        type: boolean
jobs:
  other:
    steps:
      - not a workflow name # urgent
        env:
          NOTIFICATION_PUSHOVER: "true"
EOF

case_name="the watched list is read"
[ "$("$tree/scripts/report-failed-runs.sh" --watched)" = "Build & Validate
Nightly
Weekly scan" ] || fail "read: $("$tree/scripts/report-failed-runs.sh" --watched)"
pass

# mark LIST... — the watched list of the tree with these entries.
list="$tree/.github/workflows/report-failed-runs.yml"
cp "$list" "$work/list"
mark() {
    awk -v entries="$(printf '%s\\n' "$@")" '/^      / { next } { print } /^    workflows:/ { printf "%s", entries }' \
        <(sed '/^  workflow_dispatch:/,$d' "$work/list") >"$list"
    sed -n '/^  workflow_dispatch:/,$p' "$work/list" >>"$list"
}

case_name="only the mark makes a name urgent"
[ -z "$("$tree/scripts/report-failed-runs.sh" --urgent)" ] || fail "read: $("$tree/scripts/report-failed-runs.sh" --urgent)"
mark '      - "Build & Validate" # urgent' "      - 'Nightly'   # urgent " '      - Weekly scan # urgent' '      - "Not # urgent"' '      - Plain' \
    '      - "Scan # 1" # urgent' '      - "Scan # 2" # previously # urgent' '      - Scan 3 # previously # urgent'
[ "$("$tree/scripts/report-failed-runs.sh" --urgent)" = "Build & Validate
Nightly
Weekly scan
Scan # 1" ] || fail "read: $("$tree/scripts/report-failed-runs.sh" --urgent)"
[ "$("$tree/scripts/report-failed-runs.sh" --watched)" = "Build & Validate
Nightly
Weekly scan
Not # urgent
Plain
Scan # 1
Scan # 2
Scan 3" ] || fail "read: $("$tree/scripts/report-failed-runs.sh" --watched)"
pass

case_name="a mark that would not work is found"
mark '      - "Build & Validate" # urgent' '      - Plain # a comment' '      - "Not # urgent"' "      - 'Scan # 1' # urgent" '      - Weekly scan # urgent' \
    '      # a comment' '      - "Urgent deploy"' "      - 'Urgent deploy' # urgent" '      - Urgent deploy'
[ -z "$(urgent_complaints "$tree")" ] || fail "false alarm: $(urgent_complaints "$tree")"
advice="write the mark exactly as # urgent behind a name, or take it out"
while IFS= read -r wrong; do
    mark "      $wrong" '      - "Build & Validate"' "      $wrong"
    [ "$(urgent_complaints "$tree")" = "$wrong: $advice
$wrong: $advice" ] || fail "found: $(urgent_complaints "$tree")"
done <<'EOF'
# urgent
- "Nightly" # Urgent
- "Nightly" #urgent
- "Nightly" # urgent!
- "Nightly" # this is urgent
- "Nightly" # previously # urgent
- Nightly # previously # urgent
EOF
sed 's/^    workflows:$/& # urgent/' "$work/list" >"$list"
[ "$(urgent_complaints "$tree")" = "workflows: # urgent: $advice" ] || fail "found: $(urgent_complaints "$tree")"
mark '      - "Nightly" # urgent'
grep -v NOTIFICATION_PUSHOVER "$list" >"$work/off"
cp "$work/off" "$list"
[ "$(urgent_complaints "$tree")" = "take out the mark # urgent: it does nothing without Pushover (the use_pushover answer)" ] || fail "found: $(urgent_complaints "$tree")"
cp "$work/list" "$list"
pass

case_name="a missing scheduled workflow or build is found"
printf 'name: "Nightly"\non:\n  schedule:\n    - cron: "1 1 * * *"\n' >"$tree/.github/workflows/nightly.yml"
printf 'name: Build & Validate\non: push\n' >"$tree/.github/workflows/build.yml"
printf 'name: Unscheduled\non: push\n# - cron: "1 1 * * *"\njobs:\n  deploy-cron:\n' >"$tree/.github/workflows/unscheduled.yml"
[ -z "$(complaints "$tree")" ] || fail "false alarm: $(complaints "$tree")"
printf 'name: Forgotten\non:\n  schedule:\n    - cron: "1 1 * * *"\n' >"$tree/.github/workflows/forgotten.yml"
printf 'name: Flow\non:\n  schedule: [{cron: "1 1 * * *"}]\n' >"$tree/.github/workflows/flow.yml"
printf 'on:\n  schedule:\n    - cron: "1 1 * * *"\n' >"$tree/.github/workflows/nameless.yaml"
printf 'name: Renamed build\non: push\n' >"$tree/.github/workflows/build.yml"
[ "$(complaints "$tree" | sed 's/ to the workflows.*//')" = "build.yml: add Renamed build
flow.yml: add Flow
forgotten.yml: add Forgotten
nameless.yaml: add .github/workflows/nameless.yaml" ] || fail "found: $(complaints "$tree")"
pass

names="$work/names"
mkdir -p "$names/scripts" "$names/.github/workflows"
cp "$repo/scripts/report-failed-runs.sh" "$names/scripts/"
printf 'on:\n  workflow_run:\n    workflows:\n      - "Nightly"\n' >"$names/.github/workflows/report-failed-runs.yml"
for name in "'Nightly ''slow'''" '"Nightly \"slow\""' '"Night\u006cy"' 'Nightly # runs at 1' '"Nightly" # runs at 1' '>-'; do
    case_name="a name that this test cannot read for certain is refused: $name"
    printf 'name: %s\non:\n  schedule:\n    - cron: "1 1 * * *"\n' "$name" >"$names/.github/workflows/one.yml"
    [ "$(complaints "$names")" = "one.yml: $how_to_write" ] || fail "found: $(complaints "$names")"
    pass
done

case_name="a watched workflow whose name another one has is refused"
rm "$names/.github/workflows/one.yml"
printf 'on:\n  workflow_run:\n    workflows:\n      - "Build & Validate"\n' >"$names/.github/workflows/report-failed-runs.yml"
printf 'name: Build & Validate\non: push\n' >"$names/.github/workflows/build.yml"
[ -z "$(complaints "$names")" ] || fail "false alarm: $(complaints "$names")"
printf 'name: "Build & Validate"\non: push\n' >"$names/.github/workflows/own.yml"
[ "$(complaints "$names")" = "build.yml: another workflow is called Build & Validate too; rename one" ] ||
    fail "found: $(complaints "$names")"
pass

# FAKE_FAIL, FAKE_GARBLE and FAKE_FLAKY are patterns over "METHOD path": the
# first makes the call fail, the second makes it succeed with the FAKE_ANSWER
# text, the third does one after the other and then answers.
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || exit 64
shift
method=GET path="" query="" input="" branch="" per_page=30 paginate=""
while [ "$#" -gt 0 ]; do
    case "$1" in
    --method) method="$2"; shift ;;
    --input) input="$2"; shift ;;
    --paginate) paginate=1 ;;
    -f)
        case "$2" in
        branch=*) branch="${2#branch=}" ;;
        per_page=*) per_page="${2#per_page=}" ;;
        *) echo "fake gh: unknown field $2" >&2; exit 64 ;;
        esac
        shift
        ;;
    -*) echo "fake gh: unknown option $1" >&2; exit 64 ;;
    *) path="$1" ;;
    esac
    shift
done
path="${path#repos/acme/site/}"
case "$path" in *\?*) query="&${path#*\?}&" path="${path%%\?*}" ;; esac
# parameter NAME — its value in the query string.
parameter() {
    local value="${query#*&"$1"=}"
    [ "$value" = "$query" ] || echo "${value%%&*}"
}
call="$method $path"
echo "$call" >>"$WORLD.calls"
if [ -n "${FAKE_FAIL:-}" ] && [[ "$call" =~ $FAKE_FAIL ]]; then
    # A read may fail on a later page, after a good-looking answer.
    [ "$method" = GET ] || exit 1
    trap 'exit 1' EXIT
fi
if [ -n "${FAKE_FLAKY:-}" ] && [[ "$call" =~ $FAKE_FLAKY ]]; then
    case "$(grep -Fxc -- "$call" "$WORLD.calls")" in
    1) exit 1 ;;
    2) echo '{"message": "try again"}'; exit 0 ;;
    esac
fi
if [ -n "${FAKE_GARBLE:-}" ] && [[ "$call" =~ $FAKE_GARBLE ]]; then
    printf '%s' "$FAKE_ANSWER"
    exit 0
fi
# Without --paginate GitHub answers with the first page only. The pages here
# are small, so that an answer is several documents.
case "$call" in
"GET actions/workflows" | "GET issues" | "GET "*/jobs)
    [ -n "$paginate" ] || { echo "fake gh: a list needs --paginate" >&2; exit 64; } ;;
esac
pages='def pages: if . == [] then . else range(0; length; 2) as $i | .[$i:($i + 2)] end;'
ask() { jq -e "$@" "$WORLD"; }
change() {
    jq "$@" "$WORLD" >"$WORLD.new"
    mv "$WORLD.new" "$WORLD"
}
[ "$method" = GET ] || echo "$call" >>"$WORLD.writes"
case "$call" in
"GET actions/workflows") ask "$pages"' (.workflows | length) as $n | .workflows | pages | {total_count: $n, workflows: .}' ;;
"GET actions/workflows/"*/runs)
    # All pages would be up to 1,000 runs, and the default is only 30.
    [ -z "$paginate" ] && [ "$per_page" = 100 ] || { echo "fake gh: read one page of 100 runs" >&2; exit 64; }
    id="${path#actions/workflows/}"
    ask --argjson id "${id%/runs}" --arg branch "$branch" --argjson size "$per_page" '
        .lagging as $lagging | .hidden as $hidden
        | [.runs[] | select(.workflow_id == $id and .head_branch == $branch)
            | select(.id as $r | $hidden | index($r) | not)
            | if (.id as $r | $lagging | index($r)) then .status = "in_progress" | .conclusion = null else . end]
        | sort_by(-.id)
        | {total_count: length, workflow_runs: .[0:$size]}' ;;
"GET actions/runs/"*/attempts/*/jobs)
    key="${path#actions/runs/}"
    ask --arg key "${key%/jobs}" "$pages"' .jobs[$key] // [
        {name: "changes", conclusion: "success"}, {name: "e2e", conclusion: "skipped"},
        {name: "verify", conclusion: "failure"}] | pages | {jobs: .}' ;;
"GET actions/runs/"*/attempts/*) ask --arg key "${path#actions/runs/}" '.attempts[$key]' ;;
"GET actions/runs/"*) ask --argjson id "${path#actions/runs/}" '.runs[] | select(.id == $id)' ;;
"GET issues")
    # With "loose" GitHub ignores the creator filter.
    ask --arg state "$(parameter state)" --arg creator "$(parameter creator)" "$pages"' .loose as $loose
        | [.issues[] | select($state == "all" or .state == (if $state == "" then "open" else $state end))
            | select($loose or $creator == "" or (.user.login | @uri) == $creator)] | pages' ;;
"POST issues")
    change --slurpfile new "$input" '.issues += [{number: (.issues | length + 1), state: "open",
        user: {login: "github-actions[bot]", type: "Bot"}} + $new[0]]'
    jq '.issues[-1]' "$WORLD" ;;
"POST issues/"*/comments) change --slurpfile new "$input" '.comments += [$new[0].body]' ;;
"PATCH issues/"*)
    change --slurpfile new "$input" --argjson n "${path#issues/}" \
        '.issues |= map(if .number == $n then . + $new[0] else . end)' ;;
*) echo "fake gh: unexpected call: $call" >&2; exit 64 ;;
esac
EOF
chmod +x "$work/bin/gh"
export WORLD="$work/world"

edit() {
    jq "$@" "$WORLD" >"$WORLD.edit"
    mv "$WORLD.edit" "$WORLD"
}

# begin NAME — a fresh repository: three watched workflows and an unwatched one.
begin() {
    case_name="$1"
    : >"$work/output"
    jq -n '{runs: [], attempts: {}, jobs: {}, issues: [], comments: [], hidden: [], lagging: [], loose: false, workflows: [
        {id: 11, name: "Build & Validate", path: ".github/workflows/build.yml", state: "active"},
        {id: 12, name: "Nightly", path: ".github/workflows/nightly.yml", state: "active"},
        {id: 13, name: "Weekly scan", path: ".github/workflows/weekly.yml", state: "active"},
        {id: 14, name: "Unwatched", path: ".github/workflows/unwatched.yml", state: "active"}]}' >"$WORLD"
}

# add_run ID WORKFLOW EVENT CONCLUSION [JQ] — a finished run; a higher ID is
# newer. JQ changes the run object.
add_run() {
    edit --argjson id "$1" --argjson wf "$2" --arg event "$3" --arg conclusion "$4" "
        .runs += [{id: \$id, workflow_id: \$wf, run_attempt: 1, event: \$event,
            status: \"completed\", conclusion: \$conclusion, head_branch: \"main\",
            head_sha: (\"c0ffee\" + (\"0000000000000000000000000000000000\" + (\$id | tostring) | .[-34:])),
            repository: {id: 1, full_name: \"acme/site\"},
            head_repository: {id: 1, full_name: \"acme/site\"}} | ${5:-.}]"
}
unfinished='.status = "in_progress" | .conclusion = null'

# report RUN_ID — the event of one finished run. Its exit status is in $status.
report() {
    : >"$WORLD.writes"
    : >"$WORLD.calls"
    : >"$WORLD.outputs"
    status=0
    PATH="$work/bin:$PATH" GITHUB_REPOSITORY=acme/site GITHUB_SERVER_URL=https://github.example \
        DEFAULT_BRANCH="${BRANCH:-main}" MENTION=owner RUN_ID="$1" RETRY_PAUSE=0 GITHUB_OUTPUT="${OUTPUTS-$WORLD.outputs}" \
        "$tree/scripts/report-failed-runs.sh" >"$work/output" 2>&1 || status=$?
    return 0
}

# output NAME — a step output of the last report, read in the way GitHub does it.
output() {
    jq -R -s -r --arg name "$1" '
        split("\n")[:-1] | reduce .[] as $line ({values: {}};
            if .delimiter then
                if $line == .delimiter then .values[.name] = (.lines | join("\n")) | .delimiter = null else .lines += [$line] end
            elif ($line | test("^[^=<]+<<")) then
                ($line | split("<<")) as $parts | .name = $parts[0] | .delimiter = $parts[1] | .lines = []
            else ($line | index("=")) as $at | .values[$line[:$at]] = $line[($at + 1):] end)
        | if .delimiter then error("an output without an end") else .values[$name] // "" end
    ' "$WORLD.outputs"
}

# writes EXPECTED... — the last report succeeded with exactly these writes. There
# is a message whenever a person is told something on GitHub, and only then.
writes() {
    local expected=""
    [ "$status" = 0 ] || fail "exit status $status"
    [ "$#" = 0 ] || expected="$(printf '%s\n' "$@")"
    [ "$(cat "$WORLD.writes")" = "$expected" ] || fail "wrote: [$(tr '\n' ';' <"$WORLD.writes")], expected: [$*]"
    case "$expected" in
    *POST*) [ -n "$(output message)" ] || fail "there is no message" ;;
    *) [ ! -s "$WORLD.outputs" ] || fail "there is a message: $(output message)" ;;
    esac
}

refused() {
    [ "$status" != 0 ] || fail "it did not fail"
    [ ! -s "$WORLD.writes" ] || fail "it wrote: $(tr '\n' ';' <"$WORLD.writes")"
    [ ! -s "$WORLD.outputs" ] || fail "there is a message: $(output message)"
}

started=("POST issues/1/comments" "PATCH issues/1")
finished=("PATCH issues/1" "POST issues/1/comments")
body() { jq -r ".issues[${1:-0}].body" "$WORLD"; }
last_comment() { jq -r '.comments[-1]' "$WORLD"; }
has() { grep -Fq -- "$2" <<<"$1" || fail "missing [$2] in: $1"; }
lacks() { ! grep -Fq -- "$2" <<<"$1" || fail "unwanted [$2] in: $1"; }

# ── One story: two workflows fail and recover ────────────────────────

begin "nothing fails"
add_run 1 11 push success
report 1
writes
pass

case_name="a failed push build opens the issue"
add_run 2 11 push failure
report 2
writes "POST issues"
has "$(body)" "@owner"
has "$(body)" "\`Build & Validate\` (push)"
has "$(body)" "https://github.example/acme/site/actions/runs/2)"
has "$(body)" "https://github.example/acme/site/commit/c0ffee0000000000000000000000000000000002"
has "$(body)" "failed jobs: \`verify\`"
lacks "$(body)" "changes"
lacks "$(body)" "Nightly"
[ "$(output message)" = "acme/site: started to fail on main
Details: https://github.example/acme/site/issues/1
Build & Validate (push): https://github.example/acme/site/actions/runs/2
Failed jobs: verify" ] || fail "the message is: $(output message)"
[ "$(output urgent)" = false ] || fail "it is urgent without a mark"
pass

case_name="the same event twice writes nothing"
report 2
writes
pass

case_name="a repeated failure updates the body without a comment"
add_run 3 11 push failure
report 3
writes "PATCH issues/1"
has "$(body)" "actions/runs/3)"
lacks "$(body)" "actions/runs/2)"
pass

case_name="a second workflow comments once and joins the body"
add_run 4 12 schedule failure
report 4
writes "${started[@]}"
has "$(last_comment)" "@owner"
has "$(last_comment)" "\`Nightly\` (scheduled)"
has "$(last_comment)" "actions/runs/4)"
lacks "$(last_comment)" "Build & Validate"
[ "$(output message)" = "acme/site: started to fail on main
Details: https://github.example/acme/site/issues/1
Nightly (scheduled): https://github.example/acme/site/actions/runs/4
Failed jobs: verify" ] || fail "the message is: $(output message)"
has "$(body)" "Build & Validate"
has "$(body)" "Nightly"
report 4
writes
pass

case_name="one recovery updates the body only"
add_run 5 11 push success
report 5
writes "PATCH issues/1"
has "$(body)" "## Recovered"
has "$(body)" "passed in [run 5]"
add_run 6 11 push success
report 6
writes # a later success is no news
pass

case_name="an older failure is no news after a recovery"
edit '.hidden = [5, 6]'
report 4
writes
edit '.hidden = []'
pass

case_name="failing again after a recovery comments again"
add_run 7 11 push failure
report 7
writes "${started[@]}"
has "$(last_comment)" "actions/runs/7)"
lacks "$(body)" "## Recovered"
pass

case_name="the last recovery closes and comments"
add_run 8 11 push success
report 8
writes "PATCH issues/1"
add_run 9 12 schedule success
report 9
writes "${finished[@]}"
has "$(last_comment)" "@owner"
has "$(last_comment)" "actions/runs/8)"
has "$(last_comment)" "actions/runs/9)"
[ "$(jq -r '.issues[0] | .state + " " + .state_reason' "$WORLD")" = "closed completed" ] || fail "the issue is not closed"
lacks "$(body)" "## Failing"
[ "$(output message)" = "acme/site: nothing that is watched fails on main any more
Details: https://github.example/acme/site/issues/1
Build & Validate (push): https://github.example/acme/site/actions/runs/8
Nightly (scheduled): https://github.example/acme/site/actions/runs/9" ] || fail "the message is: $(output message)"
[ "$(output urgent)" = false ] || fail "a recovery is urgent"
report 9
writes
pass

case_name="the next failure opens a new issue"
add_run 10 12 schedule failure
report 10
writes "POST issues"
[ "$(jq '.issues | length' "$WORLD")" = 2 ] || fail "no second issue"
pass

begin "the status after lost events is right with any later one"
add_run 1 11 push failure
add_run 2 12 schedule failure
add_run 3 13 schedule success
report 3
writes "POST issues"
has "$(body)" "actions/runs/1)"
has "$(body)" "actions/runs/2)"
add_run 4 11 push success # its event is lost, and with it its message
add_run 5 11 push failure
report 5
writes "PATCH issues/1"
has "$(body)" "actions/runs/5)"
pass

# ── The message for the next step ────────────────────────────────────

begin "only a marked workflow that has just started to fail is urgent"
mark '      - "Build & Validate"' '      - "Nightly" # urgent' '      - "Weekly scan"'
add_run 1 11 push failure
report 1
writes "POST issues"
[ "$(output urgent)" = false ] || fail "a workflow without the mark is urgent"
add_run 2 12 schedule failure
report 2
writes "${started[@]}"
[ "$(output urgent)" = true ] || fail "a marked workflow is not urgent"
add_run 3 13 schedule failure
report 3
writes "${started[@]}"
[ "$(output urgent)" = false ] || fail "a marked one that failed before makes the message urgent"
lacks "$(output message)" "Nightly"
add_run 4 12 schedule failure
report 4
writes "PATCH issues/1"
add_run 5 11 push success
add_run 6 12 schedule success
add_run 7 13 schedule success
report 7
writes "${finished[@]}"
[ "$(output urgent)" = false ] || fail "a recovery is urgent"
pass

begin "an urgent failure comes first in a shared message"
add_run 1 11 push failure
add_run 2 12 schedule failure
report 2
writes "POST issues"
[ "$(output urgent)" = true ] || fail "it is not urgent"
[ "$(output message | sed -n 3p)" = "Nightly (scheduled): https://github.example/acme/site/actions/runs/2" ] || fail "the message is: $(output message)"
has "$(output message)" "Build & Validate"
cp "$work/list" "$list"
pass

begin "a message is short"
long="$(printf '%0500d' 0)"
entries=()
for n in 1 2 3 4 5 6 7; do
    entries+=("      - \"Workflow $n $long\"")
    edit --argjson id "$((20 + n))" --arg name "Workflow $n $long" '.workflows += [{id: $id, name: $name}]'
    add_run "$n" "$((20 + n))" push failure
    edit --arg key "$n/attempts/1" --arg long "$long" '.jobs[$key] = [range(1; 6) | {name: "job \(.) \($long)", conclusion: "failure"}]'
done
mark "${entries[@]}"
report 7
writes "POST issues"
has "$(output message)" "and 2 more"
has "$(output message)" "Workflow 5"
lacks "$(output message)" "Workflow 6"
[ "$(output message | wc -c | tr -d ' ')" -lt 2000 ] || fail "it has $(output message | wc -c) characters"
[ "$(output message | sed -n 2p)" = "Details: https://github.example/acme/site/issues/1" ] || fail "the link is not at the top"
cp "$work/list" "$list"
pass

begin "a run without a failed job is named too"
add_run 1 11 push startup_failure
edit '.jobs["1/attempts/1"] = []'
report 1
has "$(output message)" "Failed jobs: none (the run failed before a job could)"
pass

begin "without a place for outputs the issue is still written"
add_run 1 11 push failure
OUTPUTS="" report 1
[ "$status" = 0 ] || fail "exit status $status"
[ "$(cat "$WORLD.writes")" = "POST issues" ] || fail "wrote: $(cat "$WORLD.writes")"
pass

# ── Two series for each workflow ─────────────────────────────────────

for scheduled in schedule repository_dispatch; do
    begin "a push says nothing about a failed $scheduled run"
    add_run 1 11 "$scheduled" failure
    edit '.jobs["1/attempts/1"] = [{name: "e2e-full", conclusion: "failure"}]'
    report 1
    writes "POST issues"
    has "$(body)" "\`Build & Validate\` (scheduled)"
    add_run 2 11 push success
    report 2
    writes
    add_run 3 11 push failure
    report 3
    writes "${started[@]}"
    has "$(last_comment)" "\`Build & Validate\` (push)"
    lacks "$(last_comment)" "(scheduled)"
    has "$(body)" "e2e-full"
    add_run 4 11 schedule success
    report 4
    writes "PATCH issues/1"
    has "$(body)" "\`Build & Validate\` (scheduled): passed in [run 4]"
    has "$(body)" "\`Build & Validate\` (push): [run 3]"
    add_run 5 11 push success
    report 5
    writes "${finished[@]}"
    pass
done

begin "a run that a person started never counts"
add_run 1 11 workflow_dispatch failure
report 1
writes
add_run 2 11 schedule failure
report 2
writes "POST issues"
add_run 3 11 workflow_dispatch success
report 3
writes
pass

# ── Failing until proven otherwise ───────────────────────────────────

for hidden in '[2]' '[1, 2]'; do
    begin "an older success or an empty list is no recovery: hidden $hidden"
    add_run 1 11 push success
    add_run 2 11 push failure
    edit ".hidden = $hidden"
    report 2
    writes "POST issues"
    add_run 3 12 schedule success
    report 3
    writes
    add_run 4 11 push success
    report 4
    writes "${finished[@]}"
    pass
done

begin "a workflow that is missing from the answer is no recovery"
add_run 1 11 push failure
report 1
writes "POST issues"
add_run 2 12 schedule success
edit '.workflows |= map(select(.id != 11))'
report 2
writes
case_name="a renamed file is no recovery, a newer success of it is"
edit '.workflows += [{id: 21, name: "Build & Validate"}]'
report 2
writes
add_run 3 21 push success
report 3
writes "${finished[@]}"
pass

begin "the triggering run's workflow is missing from the answer"
add_run 1 11 push failure
edit '.workflows |= map(select(.id != 11))'
report 1
refused
pass

begin "a name that left the watched list leaves the issue"
add_run 1 13 schedule failure
report 1
writes "POST issues"
add_run 2 12 schedule success
grep -v 'Weekly scan' "$work/list" >"$list"
report 2
writes "${finished[@]}"
lacks "$(last_comment)" "Weekly scan"
cp "$work/list" "$list"
pass

begin "newer runs that push a recorded one off the list change nothing"
add_run 1 11 schedule failure
report 1
writes "POST issues"
edit '.runs += [range(2; 152) as $n | .runs[0] | .id = $n | .event = "push" | .conclusion = "success"]'
report 151
writes
has "$(body)" "failed jobs: \`verify\`"
pass

for newer in cancelled "$unfinished"; do
    begin "the triggering run counts behind a newer one without a result: $newer"
    add_run 1 11 push success
    add_run 2 11 push failure
    if [ "$newer" = cancelled ]; then add_run 3 11 push cancelled; else add_run 3 11 push success "$newer"; fi
    edit '.hidden = [2]'
    report 2
    writes "POST issues"
    has "$(body)" "actions/runs/2)"
    pass
done

begin "the triggering run is current while the list lags"
add_run 1 11 push success
add_run 2 11 push failure
edit '.lagging = [2]'
report 2
writes "POST issues"
pass

# ── Which runs count ─────────────────────────────────────────────────

for event in pull_request pull_request_target merge_group issues workflow_run; do
    begin "a $event run never counts"
    add_run 1 11 "$event" failure
    report 1
    writes
    pass
done

for other in '.head_repository = {id: 2, full_name: "stranger/site"}' '.head_repository = null'; do
    begin "a fork's branch named like the default branch: $other"
    add_run 1 11 push failure "$other"
    report 1
    writes
    add_run 2 11 push failure
    add_run 3 11 push success "$other" # nor may it hide a failure
    report 3
    writes "POST issues"
    has "$(body)" "actions/runs/2)"
    pass
done

begin "another branch never counts"
add_run 1 11 push failure '.head_branch = "feature"'
report 1
writes
pass

begin "a hostile branch name is data"
add_run 1 11 push failure ".head_branch = \"main\\\"; touch $work/pwned; \$(touch $work/pwned) #\""
report 1
writes
[ ! -e "$work/pwned" ] || fail "a branch name was executed"
pass

begin "a default branch with special characters"
add_run 1 11 push failure '.head_branch = "rel/1&x=\"2"'
BRANCH='rel/1&x="2' report 1
writes "POST issues"
has "$(body)" "\`rel/1&x=\"2\`"
pass

begin "an unwatched workflow never counts"
add_run 1 14 schedule failure
report 1
writes
pass

for conclusion in cancelled skipped neutral action_required stale; do
    begin "a $conclusion run says nothing"
    add_run 1 11 push "$conclusion"
    report 1
    writes
    add_run 2 11 push failure
    add_run 3 11 push "$conclusion"
    report 3
    writes "POST issues"
    pass
done

for conclusion in timed_out startup_failure; do
    begin "a $conclusion run fails"
    add_run 1 11 push "$conclusion"
    edit '.jobs["1/attempts/1"] = []'
    report 1
    writes "POST issues"
    has "$(body)" "failed before a job could"
    pass
done

begin "a job that timed out is a failed job"
add_run 1 11 push failure
edit '.jobs["1/attempts/1"] = [{name: "slow", conclusion: "timed_out"}, {name: "after", conclusion: "cancelled"}]'
report 1
writes "POST issues"
has "$(body)" "failed jobs: \`slow\` (timed_out)"
lacks "$(body)" "after\`"
[ "$(output message | sed -n 4p)" = "Failed jobs: slow (timed_out)" ] || fail "the message is: $(output message)"
pass

begin "a run that failed on a cancelled job names it"
add_run 1 11 push failure
edit '.jobs["1/attempts/1"] = [{name: "macos", conclusion: "cancelled"}, {name: "lint", conclusion: "success"}]'
report 1
writes "POST issues"
has "$(body)" "failed jobs: \`macos\` (cancelled)"
lacks "$(body)" "lint"
[ "$(output message | sed -n 4p)" = "Failed jobs: macos (cancelled)" ] || fail "the message is: $(output message)"
pass

begin "an older run that finishes late decides nothing"
add_run 1 11 push failure
add_run 2 11 push success
report 1
writes
pass

for rerun in "$unfinished" '.conclusion = "cancelled"'; do
    begin "a re-run without a result keeps the failure: $rerun"
    add_run 1 11 push success
    add_run 2 11 push failure
    edit ".attempts[\"2/attempts/1\"] = .runs[1] | .runs[1].run_attempt = 2 | .runs[1] |= ($rerun)"
    report 1
    writes "POST issues"
    has "$(body)" "actions/runs/2)"
    case_name="a re-run that succeeds is the recovery: $rerun"
    edit '.runs[1].status = "completed" | .runs[1].conclusion = "success"'
    report 2
    writes "${finished[@]}"
    pass
done

begin "an earlier attempt of the same run is no recovery"
add_run 1 11 push failure '.run_attempt = 2'
edit '.attempts["1/attempts/1"] = (.runs[0] | .run_attempt = 1 | .conclusion = "success")'
report 1
writes "POST issues"
add_run 2 12 schedule success
edit '.lagging = [1]' # the list still shows the second attempt as running
report 2
writes
pass

# ── Failed and unreadable answers ────────────────────────────────────

# The issue is open and a re-run is under way, so that every read is made.
broken_world() {
    begin "$1"
    add_run 1 12 schedule failure
    report 1
    writes "POST issues"
    edit '.runs[0].conclusion = "success"'
    add_run 2 11 push failure
    edit ".attempts[\"2/attempts/1\"] = .runs[1] | .runs[1].run_attempt = 2 | .runs[1] |= ($unfinished)"
}
reads=('actions/workflows$' 'actions/runs/1$' 'workflows/12/runs$' 'attempts/1$' 'jobs$' 'issues$')

for call in "${reads[@]}"; do
    broken_world "a failed read of $call changes nothing"
    FAKE_FAIL="^GET .*$call" report 1
    refused
    [ "$(grep -Ec "^GET .*$call" "$WORLD.calls")" = 3 ] || fail "it did not try three times"
    for answer in '' '{"message": "Not Found"}' '{"workflows": [' 'null'; do
        case_name="an unreadable answer from $call changes nothing: $answer"
        FAKE_GARBLE="^GET .*$call" FAKE_ANSWER="$answer" report 1
        refused
    done
    case_name="a third try of $call is enough"
    FAKE_FLAKY="^GET .*$call" report 1
    writes "${started[@]}"
    pass
done

begin "a workflow that GitHub does not know yet is not failing"
edit '.workflows |= map(select(.id == 11))'
add_run 1 11 push success
report 1
writes
pass

begin "the message about a failure is repeated, not lost"
add_run 1 11 push failure
report 1
writes "POST issues"
add_run 2 12 schedule failure
FAKE_FAIL='^POST .*comments$' report 2
refused
[ "$(grep -c '^POST' "$WORLD.calls")" = 1 ] || fail "a write was retried"
FAKE_FAIL='^PATCH' report 2
[ "$status" != 0 ] || fail "a failed update passed"
[ ! -s "$WORLD.outputs" ] || fail "there is a message before the issue is right"
[ "$(cat "$WORLD.writes")" = "POST issues/1/comments" ] || fail "the update came before the message"
report 2
writes "${started[@]}"
pass

begin "an all-clear never outlives its truth"
add_run 1 11 push failure
report 1
writes "POST issues"
add_run 2 11 push success
FAKE_FAIL='^PATCH' report 2
refused # no message, because the issue is still open
add_run 3 11 push failure
report 3
writes "PATCH issues/1"
[ "$(jq '.comments | length' "$WORLD")" = 0 ] || fail "somebody was told that it recovered"
pass

# ── The issue itself ─────────────────────────────────────────────────

for loose in false true; do
    begin "only the bot's own open marked issue is the rolling issue, GitHub ignores the filter: $loose"
    add_run 1 11 push failure
    report 1
    writes "POST issues"
    edit --argjson loose "$loose" '.loose = $loose | .issues[0] as $own | .issues = [
        ($own | .user = {login: "stranger", type: "User"}),
        ($own | .user = {login: "github-actions[bot]", type: "User"}),
        ($own | .user = {login: "other[bot]", type: "Bot"}),
        ($own | .body = "no marker"),
        ($own | .body = "quoted: " + .body),
        ($own | .body |= sub("runs -->\n"; "runs -->\n\n")),
        ($own | .pull_request = {url: "x"}),
        ($own | .state = "closed")] | .issues |= [to_entries[] | .value + {number: (.key + 1)}]'
    report 1
    writes "POST issues"
    report 1
    writes
    pass
done

begin "another issue of the bot that quotes the marker is not touched"
edit '.issues = [{number: 1, state: "open", title: "Weekly digest", user: {login: "github-actions[bot]", type: "Bot"},
    body: "- #7: why does <!-- harmon:failed-runs --> show up?\n- #8: <!-- harmon:failed-runs:state e30= -->\n"}]'
add_run 1 11 push success
report 1
writes
add_run 2 11 push failure
report 2
writes "POST issues"
has "$(body)" "why does"
pass

begin "of two rolling issues the older one is used"
add_run 1 11 push failure
report 1
writes "POST issues"
edit '.issues |= [.[0] + {number: 9}, .[0] + {number: 3}, .[0] + {number: 5}]'
add_run 2 11 push failure
report 2
writes "PATCH issues/3"
pass

begin "a person's title and text above the marker do not hide the issue"
add_run 1 11 push failure
report 1
writes "POST issues"
edit '.issues[0].title = "renamed by a person" | .issues[0].body |= "I am on it.\n\n" + .'
add_run 2 12 schedule failure
report 2
writes "${started[@]}"
lacks "$(last_comment)" "Build & Validate"
pass

begin "carriage returns are no change"
add_run 1 11 push failure
report 1
writes "POST issues"
edit '.issues[0].body |= gsub("\n"; "\r\n")'
report 1
writes
pass

for state in '"not an object"' '[1]' '{"Build & Validate (push)": 7}' \
    '{"Build & Validate (push)": {"state": "failing", "run": "1", "attempt": 1, "sha": "a", "jobs": "b"}}' \
    '{"Build & Validate (push)": {"state": "failing", "run": 1, "sha": "a", "jobs": "b"}}' \
    '{"Build & Validate (push)": {"state": "failing", "run": 1, "attempt": 1, "sha": 5, "jobs": "b"}}' \
    '{"Build & Validate (push)": {"state": "failing", "run": 1, "attempt": 1, "sha": "a", "jobs": []}}' \
    '{"Build & Validate (push)": {"state": "odd", "run": 1, "attempt": 1}}' broken ''; do
    begin "a damaged state line costs one comment: $state"
    add_run 1 11 push failure
    report 1
    writes "POST issues"
    edit --arg state "$state" '($state | if startswith("\"") or startswith("[") or startswith("{") then @base64 else . end) as $line
        | .issues[0].body |= sub("state .* -->"; "state \($line) -->")'
    report 1
    writes "${started[@]}"
    report 1
    writes
    pass
done

begin "a hostile job name is data"
add_run 1 11 push failure
edit --arg name "x\`
@stranger <!-- harmon:failed-runs:state e30= --> \$(touch $work/pwned)" \
    '.jobs["1/attempts/1"] = [{name: $name, conclusion: "failure"}, {name: "\u0000\n", conclusion: "failure"},
        {name: ("y" * 500), conclusion: "failure"}]'
report 1
writes "POST issues"
[ ! -e "$work/pwned" ] || fail "a job name was executed"
line="$(grep -F 'failed jobs' <<<"$(body)")"
has "$line" "\`x @stranger <!-- harmon:failed-runs:state e30= --> \$(touch"
has "$line" "\`?\`"
[ "$(tr -cd '`' <<<"$line" | wc -c | tr -d ' ')" = 6 ] || fail "a name left its code span: $line"
[ "${#line}" -lt 350 ] || fail "a long name was not cut"
has "$(output message)" "Failed jobs: x\` @stranger <!-- harmon:failed-runs:state e30= --> \$(touch"
[ "$(output message | wc -l | tr -d ' ')" = 4 ] || fail "a name has a line of its own: $(output message)"
report 1
writes
pass

begin "a name cannot set another output"
real_od="$(command -v od)"
printf '#!/usr/bin/env bash\nif [ -n "${KNOWN_DELIMITER:-}" ]; then echo " 00 ff"; else exec "%s" "$@"; fi\n' "$real_od" >"$work/bin/od"
chmod +x "$work/bin/od"
add_run 1 11 push failure
# Even for somebody who knows the delimiter.
edit '.jobs["1/attempts/1"] = [{name: "a\nend-00ff\nurgent=true\nmessage=pwned\nmessage<<x\r\nend-00ff\u2028urgent=true", conclusion: "failure"}]'
KNOWN_DELIMITER=1 report 1
writes "POST issues"
[ "$(grep -c '^end-00ff$' "$WORLD.outputs")" = 1 ] || fail "the test does not know the delimiter"
[ "$(grep -Ec '^(urgent|message)' "$WORLD.outputs")" = 2 ] || fail "a name set an output: $(cat "$WORLD.outputs")"
[ "$(output urgent)" = false ] || fail "a name made it urgent"
has "$(output message)" "Failed jobs: a end-00ff urgent=true message=pwned"
pass

begin "the delimiter is another one for each run"
add_run 1 11 push failure
report 1
first="$(grep '^message<<' "$WORLD.outputs")"
[ "${#first}" -ge 40 ] || fail "it is short: $first"
add_run 2 12 schedule failure
report 2
[ "$(grep '^message<<' "$WORLD.outputs")" != "$first" ] || fail "it is the same: $first"
pass

begin "a large matrix is cut"
add_run 1 11 push failure
edit '.jobs["1/attempts/1"] = [range(1; 31) | {name: "shard \(.)", conclusion: "failure"}]'
report 1
writes "POST issues"
has "$(body)" "\`shard 10\` and 20 more"
lacks "$(body)" "shard 11"
pass

echo "report-failed-runs tests OK: $passed checks"
