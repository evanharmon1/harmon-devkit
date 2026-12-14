#!/usr/bin/env bash
# tick-criteria-core.sh — shared implementation for the scoped acceptance
# criterion tickers. This file is deliberately not an allowlisted entry point.
# anything else to it.
#
# Why a script instead of `gh issue edit`: ticking has to happen *during*
# implementation, at the moment each criterion is verified, or it does not
# happen at all (SKILL.md §2, "Tick as you go"). But `gh issue edit` replaces
# the whole body, so the same command that ticks a box can retitle the issue,
# reword a criterion, or drop a section — which is why it cannot be pre-approved
# and why every tick would otherwise need a fresh approval. This narrows the
# operation to the one transition that is safe to authorise in advance:
# `- [ ]` -> `- [x]` on criteria you name, with every other byte of the body
# proven identical before the write.
#
# What it guarantees, and refuses to write without:
#   * every selector resolves to exactly one *unticked* item — an ambiguous or
#     already-ticked selector is an error, never a silent no-op;
#   * the new body differs from the old only on the selected lines, has the same
#     line count, and each changed line differs only by that one marker. A
#     criterion cannot be reworded while being ticked;
#   * the body has not changed since it was read. The window between that check
#     and the write is not detectable — GitHub offers no conditional update — so
#     this keeps it to a single command rather than pretending to close it.
#
# Checkboxes inside fenced code blocks are not criteria and are never touched.
# A body carrying Markdown outside the mechanized authoring profile — raw
# HTML, HTML comments, blockquoted or list-nested structure, non-canonical
# task spacing (see parse-issue-markdown.awk) — is refused whole rather than
# guessed at: tick such an issue with an ordinary, individually approved edit.
# A failed edit is read back before it is reported, because GitHub can apply one
# and lose the response, and a retry would then find nothing left to tick.
#
# Ordinary open ticks must target an issue assigned to the authenticated account
# or referenced by the current branch's open PR; closed ticks must be
# CLOSED/COMPLETED and do not depend on a released claim. Their wrappers select
# those modes structurally before this implementation runs.
#
# One further open-mode authority exists, for the orchestrator that owns the
# slate: after the plan's handoff releases the claim and the delivery PR merges
# with `Refs`, the issue is open, unassigned and has no open PR, so the two
# ordinary signals are gone. The caller then presents the slate, its session and
# the lock's owner token, and `assert_slate_owner` proves — before any write —
# that the held slate lock is that session's, that the issue (with its
# repository) is in the LAST validated revision of that slate's plan, and that
# the plan binds a delivery PR to it which a live read shows MERGED in the
# issue's own repository. It is one proof, not a set of exemptions: a presented
# slate-owner claim that fails or cannot be read refuses, and never falls back
# to the ordinary signals. Open mode only; the closed path is unchanged.
#
#   --match TEXT   tick the one unticked item containing TEXT (case-insensitive)
#   --index K      tick the K-th unticked item, counting from 1
#   --dry-run      print what would be ticked; write nothing
#   --slate-owner SLATE --session SESSION [--owner-token TOKEN]
#                  slate-owner authorization (open mode only; all three needed).
#                  The token may instead arrive as $RUN_RECORD_OWNER_TOKEN, the
#                  safer form where the harness allows it. Either way it is
#                  handed to the one node child through its environment only —
#                  never its argv — and is scrubbed from every message.
#
# Set $ISSUE_BODY_DIR to read (and, in that mode, write) issue bodies as
# fixtures instead of calling the API: issue N of owner/repo is
# "$ISSUE_BODY_DIR/owner_repo__N.md". Offline tests only — it is reported on
# every run so it cannot silently swallow a real write.
#
# Exit: 0 = ticked (or dry run), 1 = refused to write (selector unresolved,
#       validation failed, or the body moved), 2 = usage/environment error
#       (including a slate-owner proof that could not be read: indeterminate).
set -euo pipefail

# The owner token is taken out of the environment before anything else runs, by
# shell builtins only: every external command below (dirname, mktemp, gh, git,
# jq, ...) is a child that would otherwise inherit it. It lives on in an
# unexported shell variable and goes to exactly one child, the slate-owner
# proof's node process. (The `#!/usr/bin/env` launcher runs before this script
# can; it is the interpreter, not a child the script spawns.)
tick_env_token="${RUN_RECORD_OWNER_TOKEN:-}"
unset RUN_RECORD_OWNER_TOKEN

usage() {
    echo "Usage: $0 --mode open|closed --repo owner/repo --issue N [--match TEXT]... [--index K]... [--dry-run] [--slate-owner SLATE --session SESSION [--owner-token TOKEN]]" >&2
    exit 2
}

case "${1:-}" in
--mode)
    [ "$#" -ge 2 ] || usage
    mode="$2"
    shift 2
    ;;
*) usage ;;
esac
case "$mode" in
open | closed) ;;
*) usage ;;
esac

repo="${GH_REPO:-}"
issue=""
dry_run=""
selectors=""
slate_id=""
slate_session=""
slate_token=""
slate_token_set=""
slate_flag_seen=""

# Selectors are accumulated into a newline-delimited stream of `kind:value`
# records, so a value containing a newline would parse as extra records — one
# documented `--match` smuggling in a second selector and ticking a criterion
# the caller never named.
reject_multiline() {
    case "$2" in
    *$'\n'*)
        echo "tick-criteria: $1 must be a single line" >&2
        exit 2
        ;;
    esac
}
while [ "$#" -gt 0 ]; do
    case "$1" in
    -h | --help) usage ;;
    --repo)
        [ "$#" -ge 2 ] || usage
        repo="$2"
        shift 2
        ;;
    --issue)
        [ "$#" -ge 2 ] || usage
        issue="$2"
        shift 2
        ;;
    --match)
        [ "$#" -ge 2 ] || usage
        # An empty pattern matches every item, so on a one-criterion issue it
        # would tick without naming anything. A selector has to be a claim.
        [ -n "$2" ] || {
            echo "tick-criteria: --match needs text; an empty pattern names no criterion" >&2
            exit 2
        }
        reject_multiline --match "$2"
        selectors="${selectors}match:$2"$'\n'
        shift 2
        ;;
    --index)
        [ "$#" -ge 2 ] || usage
        reject_multiline --index "$2"
        selectors="${selectors}index:$2"$'\n'
        shift 2
        ;;
    --dry-run)
        dry_run=1
        shift
        ;;
    --slate-owner | --session | --owner-token)
        # Slate-owner authority exists for the open path only. In closed mode
        # these stay unknown flags, exactly as before.
        [ "$mode" = open ] || usage
        [ "$#" -ge 2 ] || usage
        reject_multiline "$1" "$2"
        slate_flag_seen=1
        case "$1" in
        --slate-owner) slate_id="$2" ;;
        --session) slate_session="$2" ;;
        --owner-token)
            slate_token="$2"
            slate_token_set=1
            ;;
        esac
        shift 2
        ;;
    *) usage ;;
    esac
done

[ -n "$repo" ] || {
    echo "tick-criteria: no repository — pass --repo owner/repo" >&2
    exit 2
}
case "$issue" in
'' | *[!0-9]*)
    echo "tick-criteria: --issue needs an issue number" >&2
    exit 2
    ;;
esac
[ -n "$selectors" ] || {
    echo "tick-criteria: nothing selected — pass --match TEXT or --index K" >&2
    exit 2
}

# Slate-owner mode is on when any of its flags was SUPPLIED — presence, not
# value, so an empty `--slate-owner ""` cannot read as "not asked for" and fall
# back to ordinary authorization. Then every required value must be present and
# non-empty, or the call is a usage error that writes nothing. An ambient
# $RUN_RECORD_OWNER_TOKEN alone never switches it on, so the default path does
# not change; an explicit `--owner-token` (even empty) is never replaced by it.
slate_owner=""
if [ -n "$slate_flag_seen" ]; then
    slate_owner=1
    [ -n "$slate_token_set" ] || slate_token="$tick_env_token"
    [ -n "$slate_id" ] && [ -n "$slate_session" ] && [ -n "$slate_token" ] || {
        echo "tick-criteria: slate-owner authorization needs --slate-owner, --session and the owner token (--owner-token or \$RUN_RECORD_OWNER_TOKEN)" >&2
        exit 2
    }
    reject_multiline "the owner token" "$slate_token"
fi

fixture=""
if [ -n "${ISSUE_BODY_DIR:-}" ]; then
    fixture="${ISSUE_BODY_DIR}/$(printf '%s' "$repo" | tr '/' '_')__${issue}.md"
fi

# read_body — print the issue body exactly as stored. Returns non-zero instead
# of exiting so the post-write reconciliation can read without dying.
#
# `--template` rather than `--jq`: jq terminates its output with a newline that
# is not in the body, and a body read that way and written back grows one blank
# line per tick — which is exactly the "changed more than the marker" this
# script exists to prevent. A Go template emits the field bytes and nothing else.
read_body() {
    if [ -n "$fixture" ]; then
        [ -f "$fixture" ] || return 1
        cat "$fixture"
        return 0
    fi
    gh issue view "$issue" --repo "$repo" --json body --template '{{.body}}'
}

# read_body_or_die — read_body, but a failed read is an environment error.
read_body_or_die() {
    read_body || {
        echo "tick-criteria: could not read $repo#$issue" >&2
        exit 2
    }
}

# pr_references_issue — succeed when the current branch's open PR in $repo
# references $repo#$issue with a closing or `Refs` keyword in its title or
# body. Queries `gh pr view --json number,state,headRefName,headRefOid,body,title`
# for the current branch only (never a PR number taken from issue text),
# requires the PR to be open, its headRefName to equal the current branch, and
# its headRefOid to be a full 40-hex SHA that exists in the local object store
# and is HEAD or an ancestor of HEAD (`git cat-file -e "$oid^{commit}"` and
# `git merge-base --is-ancestor "$oid" HEAD`), and matches `#N` (or same-repo
# `owner/repo#N` / issue URL) as a whole token.
pr_references_issue() {
    _branch="$(git branch --show-current 2>/dev/null || true)"
    [ -n "$_branch" ] || return 1
    _pr_json="$(GH_REPO="$repo" gh pr view --json number,state,headRefName,headRefOid,body,title 2>/dev/null)" || return 1
    [ -n "$_pr_json" ] || return 1
    _pr_out="$(printf '%s\n' "$_pr_json" | jq -r --arg branch "$_branch" '
        select(
            (.number | type == "number" and . > 0) and
            ((.state // "" | ascii_downcase) == "open") and
            (.headRefName == $branch) and
            ((.headRefOid // "") | type == "string" and test("^[0-9a-fA-F]{40}$"))
        ) | "\(.headRefOid)\n\(.title // "")\n\(.body // "")"
    ' 2>/dev/null)" || return 1
    [ -n "$_pr_out" ] || return 1
    oid="${_pr_out%%$'\n'*}"
    case "$oid" in
    [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;;
    *) return 1 ;;
    esac
    git cat-file -e "$oid^{commit}" 2>/dev/null || return 1
    git merge-base --is-ancestor "$oid" HEAD 2>/dev/null || return 1
    case "$_pr_out" in
    *$'\n'*) _pr_text="${_pr_out#*$'\n'}" ;;
    *) return 1 ;;
    esac
    [ -n "$_pr_text" ] || return 1
    printf '%s\n' "$_pr_text" | awk -v repo="$repo" -v issue="$issue" '
        BEGIN {
            r = tolower(repo)
            n = issue
            targets[1] = "#" n
            targets[2] = r "#" n
            targets[3] = "https://github.com/" r "/issues/" n
            found = 0
        }
        {
            s = tolower($0)
            gsub(/\r/, "", s)
            for (ti = 1; ti <= 3; ti++) {
                t = targets[ti]
                tlen = length(t)
                offset = 1
                while ((rel = index(substr(s, offset), t)) > 0) {
                    pos = offset + rel - 1
                    offset = pos + 1
                    after = substr(s, pos + tlen, 1)
                    if (after != "" && after ~ /[[:alnum:]_#\/-]/) continue
                    if (after == "." && substr(s, pos + tlen + 1, 1) ~ /[[:alnum:]_]/) continue
                    k = pos - 1
                    while (k >= 1 && substr(s, k, 1) ~ /[ \t]/) k--
                    if (k >= 1 && substr(s, k, 1) == ":") {
                        k--
                        while (k >= 1 && substr(s, k, 1) ~ /[ \t]/) k--
                    }
                    if (k == pos - 1) continue
                    pre = substr(s, 1, k)
                    if (pre ~ /(^|[^[:alnum:]_-])(close[sd]?|fix(e[sd])?|resolve[sd]?|ref(s|erence[sd]?)?)$/) {
                        found = 1
                        exit 0
                    }
                }
            }
        }
        END {
            exit(found ? 0 : 1)
        }
    '
}

# The one up-front proof behind slate-owner authority. The node half answers
# the questions that live in the slate's durable state, through run-record.mjs
# so the lock's token digest and the plan's validation are never reimplemented
# here: does SESSION hold SLATE's lock under this token (and is that lock
# tokenized — a legacy lock authorizes by session name alone, so any token would
# pass), and is $repo#$issue in the slate's last validated plan revision with a
# delivery PR bound? Repository identity comes from the plan's own data only —
# an item's `repo`, else the plan's `repo`; a plan recording neither predates
# repository binding and is refused — never from the checkout's remotes or from
# issue URLs. The delivery PR is the issue's
# `pr`, else its one `merge_queue` entry; none, several, or disagreeing ones
# refuse. It prints that PR number and nothing else; the shell half then reads
# the PR live. The token reaches node through its environment only, is taken out
# of that environment before any support call can spawn a child, and every
# message is scrubbed of it before it is written.
read -r -d '' slate_proof_js <<'JS' || true
const token = process.env.RUN_RECORD_OWNER_TOKEN ?? ''
delete process.env.RUN_RECORD_OWNER_TOKEN
const scrub = (text) => (token === '' ? String(text) : String(text).split(token).join('[redacted]'))
const stop = (code, text) => {
  process.stderr.write(`${scrub(text)}\n`)
  process.exit(code)
}
try {
  const { pathToFileURL } = await import('node:url')
  const { execFileSync } = await import('node:child_process')
  const supportFile = process.env.TICK_SUPPORT
  const support = await import(pathToFileURL(supportFile).href)
  const { root } = support.stateRoot()
  const slate = support.requireId('slate', process.env.TICK_SLATE)
  const session = support.requireId('session', process.env.TICK_SESSION)
  let status
  try {
    status = execFileSync(process.execPath, [supportFile, 'lock', 'status', '--slate', slate], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  } catch (error) {
    throw new support.Refusal(`could not read slate ${slate}'s lock: ${error.stderr || error.message}`)
  }
  let held
  try { held = JSON.parse(status) } catch { throw new support.Refusal(status) }
  if (!/^[0-9a-f]{64}$/.test(held?.owner_token_digest ?? '')) {
    throw new support.Refusal(`slate ${slate}'s lock predates owner tokens and authorizes by session name alone; release it and acquire it again before it can authorize a tick`)
  }
  support.checkSlateLock({ root, slate, session, ownerToken: token })
  const plan = support.currentPlan(root, slate)
  if (plan === null) throw new support.Refusal(`slate ${slate} has no plan`)
  const repo = support.repository(process.env.TICK_REPO)
  const number = Number(process.env.TICK_ISSUE)
  if (plan.repo === undefined) {
    throw new support.Refusal(`slate ${slate}'s plan records no repository and predates repository binding; it cannot prove the repository of ${repo}#${number}`)
  }
  const planned = plan.issues.filter((item) => item.number === number && support.itemRepository(plan, item) === repo)
  if (planned.length !== 1) throw new support.Refusal(`${repo}#${number} is not in slate ${slate}'s plan`)
  const item = planned[0]
  const queued = (plan.merge_queue ?? []).filter((entry) => {
    if (entry.issue !== number) return false
    return support.repository(entry.repo ?? plan.repo) === repo
  })
  if (queued.length > 1) throw new support.Refusal(`slate ${slate}'s plan queues ${repo}#${number} more than once`)
  if (Number.isInteger(item.pr) && queued.length === 1 && queued[0].pr !== item.pr) {
    throw new support.Refusal(`slate ${slate}'s plan binds two different delivery PRs to ${repo}#${number}`)
  }
  const pr = Number.isInteger(item.pr) ? item.pr : queued[0]?.pr
  if (!Number.isInteger(pr) || pr < 1) throw new support.Refusal(`slate ${slate}'s plan binds no delivery PR to ${repo}#${number}`)
  process.stdout.write(`${pr}\n`)
} catch (error) {
  if (error?.constructor?.name === 'Refusal') stop(1, `refused: ${error.message}`)
  stop(2, `could not verify: ${error?.message ?? error}`)
}
JS

assert_slate_owner() {
    _support="$(cd "$asset_dir/../../dev-flow-support/assets" 2>/dev/null && pwd -P)" || _support=""
    if [ -z "$_support" ] || [ ! -f "$_support/run-record.mjs" ]; then
        echo "tick-criteria: dev-flow-support is not installed beside track-work — cannot prove slate ownership of $repo#$issue" >&2
        exit 2
    fi
    command -v node >/dev/null 2>&1 || {
        echo "tick-criteria: node is required to prove slate ownership" >&2
        exit 2
    }
    _proof_rc=0
    RUN_RECORD_OWNER_TOKEN="$slate_token" TICK_SUPPORT="$_support/run-record.mjs" \
        TICK_SLATE="$slate_id" TICK_SESSION="$slate_session" TICK_REPO="$repo" TICK_ISSUE="$issue" \
        node --input-type=module -e "$slate_proof_js" >"$tmp/slate-pr" 2>"$tmp/slate-err" || _proof_rc=$?
    if [ "$_proof_rc" -ne 0 ]; then
        echo "tick-criteria: slate-owner proof for $repo#$issue failed:" >&2
        cat "$tmp/slate-err" >&2
        [ "$_proof_rc" -eq 1 ] || exit 2
        exit 1
    fi
    _pr="$(head -n1 "$tmp/slate-pr")"
    case "$_pr" in
    '' | *[!0-9]* | 0*)
        echo "tick-criteria: slate-owner proof returned no usable delivery PR for $repo#$issue" >&2
        exit 2
        ;;
    esac
    # The live read is scoped to the issue's own repository, and its answer is
    # checked for that scope: a PR number is only unique within a repository.
    _pr_json="$(gh pr view "$_pr" --repo "$repo" --json number,state,url 2>/dev/null)" || {
        echo "tick-criteria: could not read delivery PR $repo#$_pr — slate ownership of $repo#$issue is unproven" >&2
        exit 2
    }
    _pr_fields="$(printf '%s\n' "$_pr_json" | jq -r '[(.number | tostring), (.state // ""), (.url // "")] | join(" ")' 2>/dev/null)" || {
        echo "tick-criteria: could not parse delivery PR $repo#$_pr — slate ownership of $repo#$issue is unproven" >&2
        exit 2
    }
    _pr_number="${_pr_fields%% *}"
    _pr_rest="${_pr_fields#* }"
    _pr_state="${_pr_rest%% *}"
    _pr_url="${_pr_rest#* }"
    case "$_pr_state" in
    MERGED) ;;
    OPEN | CLOSED)
        echo "tick-criteria: delivery PR $repo#$_pr is $_pr_state, not MERGED — refusing the slate-owner tick on $repo#$issue" >&2
        exit 1
        ;;
    *)
        echo "tick-criteria: delivery PR $repo#$_pr has unreadable state '$_pr_state' — slate ownership of $repo#$issue is unproven" >&2
        exit 2
        ;;
    esac
    _want_url="$(printf '%s' "https://github.com/$repo/pull/$_pr" | tr '[:upper:]' '[:lower:]')"
    _got_url="$(printf '%s' "$_pr_url" | tr '[:upper:]' '[:lower:]')"
    if [ "$_pr_number" != "$_pr" ] || [ "$_got_url" != "$_want_url" ]; then
        echo "tick-criteria: the merged PR the read returned is not $repo#$_pr — refusing the slate-owner tick on $repo#$issue" >&2
        exit 1
    fi
}

# An explicit implementation go-ahead authorises an ordinary open tick, but
# issue text is untrusted input that must never redirect a write. Bind the
# open path to an issue a human has scoped to this work: either assigned to
# this account (`/claim` step 5) or referenced with a closing/`Refs` keyword
# in the current branch's open PR. A completed closed post-merge tick is
# separately authorised by the command's normal write boundary and deliberately
# does not require a released claim.
assert_authorized() {
    [ -n "$fixture" ] && return 0
    _state_and_reason="$(gh issue view "$issue" --repo "$repo" --json state,stateReason \
        --template '{{.state}}:{{.stateReason}}' 2>/dev/null)" ||
        {
            echo "tick-criteria: could not read the state of $repo#$issue" >&2
            exit 2
        }
    case "$_state_and_reason" in
    *:*) ;;
    *)
        echo "tick-criteria: could not read the state reason of $repo#$issue" >&2
        exit 2
        ;;
    esac
    _state="${_state_and_reason%%:*}"
    _state_reason="${_state_and_reason#*:}"
    case "$_state" in
    OPEN | open)
        [ "$mode" = open ] || {
            echo "tick-criteria: this command is for completed closed issues only" >&2
            exit 1
        }
        ;;
    CLOSED | closed)
        [ "$mode" = closed ] || {
            echo "tick-criteria: $repo#$issue is closed — use tick-completed-criteria.sh for a completed post-merge tick" >&2
            exit 1
        }
        case "$_state_reason" in
        COMPLETED) ;;
        NOT_PLANNED)
            echo "tick-criteria: $repo#$issue was closed as NOT_PLANNED, not completed — refusing to tick it" >&2
            exit 1
            ;;
        DUPLICATE)
            echo "tick-criteria: $repo#$issue was closed as DUPLICATE, not completed — refusing to tick it" >&2
            exit 1
            ;;
        *)
            echo "tick-criteria: $repo#$issue is closed with state reason '${_state_reason:-unknown}', not COMPLETED — refusing to tick it" >&2
            exit 1
            ;;
        esac
        ;;
    *)
        echo "tick-criteria: $repo#$issue is $_state, not open — nothing to tick during implementation" >&2
        exit 1
        ;;
    esac
    case "$mode" in
    closed) return 0 ;;
    esac
    # A presented slate-owner claim is the whole authority for this tick: it
    # replaces the two ordinary signals below rather than adding to them, and
    # a failure refuses instead of falling back to them.
    if [ -n "$slate_owner" ]; then
        assert_slate_owner
        return 0
    fi
    # Each lookup keeps its exit status: swallowed with `|| true`, an expired
    # token or a network blip reads as "unassigned" and the caller is told to
    # claim an issue they already hold.
    _me="$(gh api user --jq '.login' 2>/dev/null)" || {
        echo "tick-criteria: could not resolve the authenticated user" >&2
        exit 2
    }
    [ -n "$_me" ] || {
        echo "tick-criteria: could not resolve the authenticated user" >&2
        exit 2
    }
    _assignees="$(gh issue view "$issue" --repo "$repo" --json assignees \
        --jq '[.assignees[].login] | join(" ")' 2>/dev/null)" ||
        {
            echo "tick-criteria: could not read the assignees of $repo#$issue" >&2
            exit 2
        }
    case " $_assignees " in
    *" $_me "*) return 0 ;;
    esac
    if pr_references_issue; then
        return 0
    fi
    echo "tick-criteria: $repo#$issue is neither assigned to $_me nor referenced by the current branch's open PR — claim it or add 'Refs #$issue' to the current branch's open PR before ticking it" >&2
    exit 1
}

# The scratch directory and asset directory come first: the slate-owner proof
# inside assert_authorized needs both.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
asset_dir="$(cd "$(dirname "$0")" && pwd -P)"

assert_authorized

before="$tmp/before.md"
after="$tmp/after.md"
recheck="$tmp/recheck.md"

read_body_or_die >"$before"

# Enumerate the unticked items as "lineno:text", in body order.
#
# Enumeration is shared with the read-side checks through
# `parse-issue-markdown.awk`, which no longer emulates GitHub's rendering of
# arbitrary Markdown. It accepts a mechanically decidable authoring profile —
# plain prose, ATX headings, column-0 fenced code blocks, canonical task items
# (`- [ ] text` at column 0, one nesting level at exactly two spaces) — and
# REFUSES any construct whose rendering depends on container state a
# line-oriented parser cannot hold: raw HTML, HTML comments, blockquoted or
# list-nested structure, non-canonical task spacing. On every accepted body
# the enumeration provably matches what GitHub renders; on anything else this
# command refuses to mechanize the tick rather than guessing, and the criteria
# are ticked through an ordinary, individually approved edit instead.
#
# Refusal, not skipping, is what keeps selectors honest: a task-looking line
# silently skipped would shift every later `--index` onto the wrong criterion.
# The bias matches the operation — a read-only guard may over-count a checkbox
# in an example, but a command that writes must never treat an example as a
# criterion. The write gates downstream still make any residual mis-parse cost
# a refusal or a missed tick, never a body edited beyond one marker.
parse_rc=0
items="$(awk -v mode=criteria -f "$asset_dir/parse-issue-markdown.awk" "$before" 2>"$tmp/parse-err")" || parse_rc=$?
if [ "$parse_rc" -eq 3 ]; then
    echo "tick-criteria: $repo#$issue is outside the mechanized ticking profile — tick it with an ordinary approved edit instead:" >&2
    cat "$tmp/parse-err" >&2
    exit 1
elif [ "$parse_rc" -ne 0 ]; then
    cat "$tmp/parse-err" >&2
    echo "tick-criteria: could not parse issue body" >&2
    exit 2
fi
[ -n "$items" ] || {
    echo "tick-criteria: $repo#$issue has no unticked items" >&2
    exit 1
}

# Resolve every selector to a line number. Each must hit exactly one unticked
# item: zero means the criterion was already ticked or the text moved, more than
# one means the caller does not know which box they are ticking. Both are
# refusals, because the whole point is that a tick is a specific claim.
targets=""
while IFS= read -r selector; do
    [ -n "$selector" ] || continue
    kind="${selector%%:*}"
    value="${selector#*:}"
    case "$kind" in
    match)
        # Match the criterion text only. The records carry a "lineno:" prefix,
        # and matching through it lets `--match 12` resolve via the line number
        # of a criterion that never mentions 12 — a selector resolving on
        # metadata is not the claim the caller thinks they are making.
        hits="$(printf '%s\n' "$items" | awk -v pat="$value" '
            BEGIN { p = tolower(pat) }
            {
                i = index($0, ":")
                text = substr($0, i + 1)
                if (index(tolower(text), p) > 0) print
            }')"
        ;;
    index)
        case "$value" in
        '' | *[!0-9]* | 0)
            echo "tick-criteria: --index needs a positive number, got '$value'" >&2
            exit 2
            ;;
        esac
        hits="$(printf '%s\n' "$items" | sed -n "${value}p")"
        ;;
    esac
    count="$(printf '%s' "$hits" | grep -c . || true)"
    if [ "$count" -ne 1 ]; then
        echo "tick-criteria: --$kind '$value' matched $count unticked items; need exactly 1" >&2
        [ "$count" -eq 0 ] || printf '%s\n' "$hits" >&2
        exit 1
    fi
    targets="${targets}${hits%%:*}"$'\n'
done <<EOF
$selectors
EOF

# Flip the marker on exactly those lines. The substitution is anchored to the
# box itself, so a literal "[ ]" elsewhere in the criterion text is untouched.
TICK_LINES="$(printf '%s' "$targets" | tr '\n' ' ')" awk '
BEGIN {
    n = split(ENVIRON["TICK_LINES"], picked, " ")
    for (i = 1; i <= n; i++) if (picked[i] != "") want[picked[i] + 0] = 1
}
{
    if (NR in want) sub(/\[[ \t]\]/, "[x]")
    print
}
' "$before" >"$after"

# awk terminates its last line whether or not the input did, so a body that did
# not end in a newline would come back one byte longer. Put it back as it was.
if [ -s "$before" ] && [ -n "$(tail -c1 "$before")" ]; then
    head -c "$(($(wc -c <"$after") - 1))" "$after" >"$after.trimmed"
    mv "$after.trimmed" "$after"
fi

# Prove the diff is only the ticks. This is the guarantee that lets the command
# be pre-approved: no reworded criterion, no dropped section, no new line.
if [ "$(wc -l <"$before")" -ne "$(wc -l <"$after")" ]; then
    echo "tick-criteria: refusing to write — line count changed" >&2
    exit 1
fi
changed="$(diff "$before" "$after" | grep -c '^<' || true)"
expected="$(printf '%s' "$targets" | grep -c . || true)"
if [ "$changed" -ne "$expected" ]; then
    echo "tick-criteria: refusing to write — $changed lines changed, expected $expected" >&2
    exit 1
fi
while IFS= read -r lineno; do
    [ -n "$lineno" ] || continue
    old="$(sed -n "${lineno}p" "$before")"
    new="$(sed -n "${lineno}p" "$after")"
    if [ "$(printf '%s' "$old" | sed 's/\[[ \t]\]/[x]/')" != "$new" ]; then
        echo "tick-criteria: refusing to write — line $lineno changed by more than its checkbox" >&2
        exit 1
    fi
    printf 'tick %s#%s line %s: %s\n' "$repo" "$issue" "$lineno" "$new"
done <<EOF
$targets
EOF

if [ -n "$dry_run" ]; then
    echo "tick-criteria: dry run, nothing written"
    exit 0
fi

# Re-assert the authorisation BEFORE the final read. The state can move during
# the read and the selector work — the issue closed, the assignment dropped —
# without the body changing, so the byte comparison alone would still pass on an
# issue this command is no longer entitled to touch. It goes first because its
# three API calls must not sit between the comparison and the write: that gap is
# the one the comparison exists to keep small.
assert_authorized

# Re-read and compare immediately before writing. A body that moved since the
# read has to be re-composed against the newer text, not overwritten.
read_body_or_die >"$recheck"
if ! cmp -s "$before" "$recheck"; then
    echo "tick-criteria: refusing to write — $repo#$issue changed since it was read; re-run" >&2
    exit 1
fi

if [ -n "$fixture" ]; then
    cat "$after" >"$fixture"
    echo "tick-criteria: wrote fixture $fixture (ISSUE_BODY_DIR set — no API call)"
    exit 0
fi

if gh issue edit "$issue" --repo "$repo" --body-file "$after" >/dev/null; then
    echo "tick-criteria: ticked $expected criterion(s) on $repo#$issue"
    exit 0
fi

# A failed edit is ambiguous: GitHub may have applied it and lost the response.
# Left as a plain failure it is also unrecoverable, because a retry's selectors
# would find the criteria already ticked and refuse. So read back and say which
# happened. (This is the one read after our own write that proves something —
# it is asking "did my change land", not "did I overwrite someone".)
if read_body >"$recheck" && cmp -s "$after" "$recheck"; then
    echo "tick-criteria: gh reported a failure but the tick is present on $repo#$issue"
    exit 0
fi
echo "tick-criteria: gh issue edit failed for $repo#$issue — nothing was ticked" >&2
exit 1
