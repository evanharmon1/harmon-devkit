#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"
PROJECT_NAME="$(basename "${REPO_ROOT}")"

# Section filter: empty = show all, or "git", "gh", "creds", "code", "env"
SECTION="${1:-}"

# Temp directory for parallel data collection
TMPDIR_STATUS="$(mktemp -d)"
trap 'rm -rf "${TMPDIR_STATUS}"' EXIT

# Overridable so a test can drive the deadline path without waiting on it.
NETWORK_TIMEOUT="${NETWORK_TIMEOUT:-5}"

# The required-scope list and its comparison helpers, stated once for this
# script, setup-gh-scopes.sh, and the devcontainer's gh_auth_help banner.
# A consumer repo extends it by exporting GH_REQUIRED_SCOPES — see that file.
# shellcheck source=scripts/gh-scopes.sh
. "${REPO_ROOT}/scripts/gh-scopes.sh"

# Shared presentation primitives. NO_COLOR turns off gum and ANSI, making the
# board plain, stable text for logs and scripts/test-status.sh.
# shellcheck source=scripts/lib/output.sh
. "${REPO_ROOT}/scripts/lib/output.sh"
# shellcheck source=scripts/lib/gh-rest.sh
. "${REPO_ROOT}/scripts/lib/gh-rest.sh"

# Resolve once before probes and remedies. Keep GH_REPO hostless so it cannot
# override GH_HOST, and leave port policy to the shared REST helper.
TARGET_HOST="$(gh_rest_host)"
TARGET_HOST="${TARGET_HOST:-github.com}"
TARGET_NWO="$(gh_rest_repo 2>/dev/null || true)"
export GH_HOST="$TARGET_HOST" GH_REPO="$TARGET_NWO"
if [ -n "${GH_REST_HOST-unset}" ]; then export GH_REST_HOST="$TARGET_HOST"; fi

# ── Tool detection ──────────────────────────────────────────────────────────

# Network probes below are bounded so a hung `gh` call cannot wedge the board.
# Stock macOS ships no `timeout` — it comes from coreutils, which also provides
# `gtimeout`. When it was missing, every bounded probe failed 127 into
# /dev/null and the board rendered an EMPTY PR/checks section instead of
# reporting a problem. Resolve once; if it is genuinely unavailable, run the
# probes unbounded and say so rather than silently showing nothing.
TIMEOUT_BIN=""
if command -v timeout &>/dev/null; then
    TIMEOUT_BIN=timeout
elif command -v gtimeout &>/dev/null; then
    TIMEOUT_BIN=gtimeout
else
    echo "status: no 'timeout' found (brew install coreutils) — network probes are unbounded." >&2
fi

# A deadline alone does NOT bound a probe, because every probe below is read
# through `$(...)`: a command substitution returns when the write end of its
# pipe closes, not when `timeout` exits. A probe that survives SIGTERM keeps
# that pipe open and the board hangs FOREVER while `timeout` has already
# reported 124 (harmon-init#865 — `claude auth status --json` blocks reading a
# terminal stdin, and `timeout 3` around it wedged the whole board with no
# deadline left to fire). Two guards, because they fail differently:
#
#   * `</dev/null` — no probe here reads stdin, and a CLI that waits on one
#     never starts blocking. This is the fix for the observed hang.
#   * `-k` — a hard kill after the deadline, so the pipe closes even for a
#     probe that ignores or traps SIGTERM. This is the guard for the next one.
#
# `-k` is probed rather than assumed: where `timeout` is BusyBox's, rejecting
# the flag would fail every probe and report a wholly broken board. Note the
# deadline exit code is then 137 (SIGKILL) rather than 124 — both mean "the
# deadline fired", and every reader of these codes treats them alike.
TIMEOUT_KILL_AFTER=no
if [ -n "${TIMEOUT_BIN}" ] && "${TIMEOUT_BIN}" -k 1 1 true 2>/dev/null; then
    TIMEOUT_KILL_AFTER=yes
fi

run_timeout() {
    local secs="$1" grace=""
    shift
    if [ "${TIMEOUT_KILL_AFTER}" = yes ]; then
        grace=1
    fi
    # Captured through files, not the caller's pipe: `-k` closes the probe's
    # own pipe end, but a descendant that outlasts the TERM can outlive the
    # KILL and hold the capture open (uutils `timeout` sends that KILL to the
    # direct child alone, #2014).
    bounded_run "${TIMEOUT_BIN}" "${grace}" "${secs}" "$@"
}

should_show() {
    [[ -z "${SECTION}" || "${SECTION}" == "$1" ]]
}

# has_cred FILE NAME — true if NAME appears in FILE, where FILE is the output of
# `gh secret/variable list --json name`. Only names are fetched (never values),
# and this never prints the file — it only reports presence as ✓/✗.
has_cred() {
    jq -e --arg n "$2" 'any(.[]; .name == $n)' "$1" >/dev/null 2>&1
}

# One classification for requested, repository, and organization selectors.
isolated_selector_state() {
    printf '%s\n' "$1" | jq -sr '
        if length != 1 then "unsupported" else .[0] |
            (if type == "object" then .labels else . end) |
            if (type == "string" and length > 0) or
                (type == "array" and length > 0 and all(.[]; type == "string" and length > 0))
            then (if type == "array" then . else [.] end) |
                if any(.[]; ascii_downcase == "self-hosted") then "unsafe" else "safe" end
            else "unsupported" end
        end' 2>/dev/null || printf 'unsupported\n'
}

# Organization-variable pages are repository-scoped and capped at 30 by the
# API. Publish only a complete inventory; failed or truncated walks are unknown.
collect_org_routing() {
    local repo="$1" page=1 page_size=30 max_pages payload count expected="" total=0 pages=""
    max_pages="$(gh_rest_max_pages)" || return 2
    while [ "$page" -le "$max_pages" ]; do
        payload="$(GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_api \
            "repos/${repo}/actions/organization-variables?per_page=${page_size}&page=${page}")" || return
        jq -se 'length == 1 and (.[0] |
            (.total_count | type == "number" and . >= 0 and floor == .) and
            (.variables | type == "array" and length <= 30 and all(.[];
                type == "object" and (.name | type == "string") and (.value | type == "string"))))' \
            >/dev/null 2>&1 <<<"$payload" || return 3
        count="$(jq -r '.total_count' <<<"$payload")"
        [ -z "$expected" ] && expected="$count"
        [ "$expected" = "$count" ] || return 3
        count="$(jq '.variables | length' <<<"$payload")"
        total=$((total + count))
        pages="${pages}$(jq -c '.variables' <<<"$payload")"$'\n'
        if [ "$total" -eq "$expected" ]; then
            jq -se 'add | if (unique_by(.name) | length) == length then . else error("duplicate variables") end' <<<"$pages"
            return
        fi
        [ "$count" -eq "$page_size" ] && [ "$total" -lt "$expected" ] || return 3
        page=$((page + 1))
    done
    return 4
}

# has_scope LINE NAME — true if NAME is present as a quoted scope in a
# `gh auth status` "Token scopes:" line (`… 'gist', 'project', 'repo'`).
# Matching on the quotes is what keeps `project` from also matching
# `read:project` (and vice versa) — the two are different grants and the
# caller decides which ones satisfy it.
has_scope() {
    case "$1" in
    *"'$2'"*) return 0 ;;
    *) return 1 ;;
    esac
}

# gh_target_host is defined in scripts/gh-scopes.sh, sourced above: the host and
# the required scopes are one question (whose token, carrying what), and two
# copies of the resolution would let the check and its remedy disagree about
# which credential they mean.

# ── Parallel data collection ────────────────────────────────────────────────

PID_PRS=""
PID_CHECKS=""
PID_TOKEI=""

CURRENT_BRANCH="$(git branch --show-current 2>/dev/null || echo "detached")"

# Resolve auth once and keep the output: it normally gates the GitHub
# section and is the only place the token's scopes are reported, and re-running it
# per use would spend an extra API call to learn the same thing. Captured with
# `2>&1` because gh has moved this report between stdout and stderr across
# versions, and bounded by run_timeout — the bare `gh auth status` calls it
# replaces were the section's only unbounded network probes.
GH_AUTH_FILE="${TMPDIR_STATUS}/auth.txt"
: >"${GH_AUTH_FILE}"
GH_AUTHED=false
GH_AUTH_TIMEDOUT=false
# Whether the bounded probe below actually ran. The credentials group reports the
# validated answer when it did and falls back to a network-free local read when it
# did not — see render_local_credentials. A flag rather than "is GH_AUTH_FILE
# empty", because a failed probe legitimately leaves that file empty too.
GH_AUTH_PROBED=false
# The setup section needs this too — it reports the same credential's ability to
# read the board, and used to run its own `gh auth status` to decide whether to
# render at all. One probe, two consumers.
#
# Deliberately NOT extended to `SECTION == creds`: that section's gh line is a
# LOCAL read (see render_local_credentials), and turning it into the full
# validating probe would change what that line is entitled to claim. The scope
# check issue #827 asks for is added there as its own narrowly-scoped call
# instead — see render_gh_scope_check.
# Test seam for scripts/test-status.sh only; production runs never set STATUS_AUTH_ELAPSED.
gh_auth_remaining_secs() {
    local elapsed
    if [[ "${STATUS_AUTH_ELAPSED:-}" =~ ^[0-9]+$ ]]; then
        elapsed=$((10#${STATUS_AUTH_ELAPSED}))
    else
        elapsed=$((SECONDS - gh_auth_started))
    fi
    printf '%s\n' "$((NETWORK_TIMEOUT - elapsed - 1))"
}

if should_show "gh" || [[ "${SECTION}" == "setup" ]]; then
    GH_AUTH_PROBED=true
    gh_auth_rc=0
    gh_auth_started=$SECONDS
    # Keep gh a direct child of timeout: BusyBox timeout signals only that
    # child, so a shell wrapping the probes would leave gh running afterwards.
    # `gh auth status` reports every account on every host, and the scope line
    # read below cannot tell them apart — so narrow it to one credential from
    # both directions: --active (not a second, inactive account on this host)
    # and --hostname (not an unrelated host's account, whose scopes say nothing
    # about the API calls this repo makes). The host comes from the repository,
    # not a github.com assumption — see gh_target_host.
    run_timeout "${NETWORK_TIMEOUT}" gh auth status --active \
        --hostname "${TARGET_HOST}" >"${GH_AUTH_FILE}" 2>&1 || gh_auth_rc=$?
    if [[ "${gh_auth_rc}" != 124 && "${gh_auth_rc}" != 137 ]] &&
        grep -i 'unknown flag' "${GH_AUTH_FILE}" >/dev/null 2>&1; then
        # Older gh lacks --active. Retry on the same host, within the auth
        # phase. Reserve a second because SECONDS has whole-second resolution:
        # elapsed time may otherwise be understated by almost one second.
        gh_auth_remaining="$(gh_auth_remaining_secs)"
        gh_auth_rc=124
        if [[ "${gh_auth_remaining}" -gt 0 ]]; then
            gh_auth_rc=0
            run_timeout "${gh_auth_remaining}" gh auth status \
                --hostname "${TARGET_HOST}" >"${GH_AUTH_FILE}" 2>&1 || gh_auth_rc=$?
        fi
    fi
    case "${gh_auth_rc}" in
    0) GH_AUTHED=true ;;
    124 | 137)
        # 137 is not proof the deadline fired: `timeout` also returns it for a
        # probe killed by anything else (OOM, an operator, a supervisor). Both
        # roads lead to the same verdict — UNKNOWN, never "logged out" — so
        # they share a branch, and the wording stays agnostic about the cause.
        # No REST read starts after either auth result.
        GH_AUTH_TIMEDOUT=true
        ;;
    *)
        # A proxy can reject auth status while authenticated REST reads work.
        # Give that direct, bounded read only the safe auth-phase remainder;
        # skip it when none remains, preserving the original skip wording.
        gh_auth_remaining="$(gh_auth_remaining_secs)"
        if [[ "${gh_auth_remaining}" -gt 0 ]] &&
            run_timeout "${gh_auth_remaining}" gh api user \
                --hostname "${TARGET_HOST}" >/dev/null 2>&1; then
            GH_AUTHED=true
            # REST proves access, not scopes. Discard even scope-looking text
            # from the failed report so no scope verdict/remedy relies on it.
            : >"${GH_AUTH_FILE}"
        fi
        ;;
    esac
fi

# The token's scope line, and how to give THIS credential more access. The
# remedy names the credential SOURCE, never a particular scope: the call sites
# already say which requirement is unmet, and a remedy that hardcoded "Projects"
# mis-instructed a reader whose missing scope was `workflow` — or one of a
# consumer's own GH_REQUIRED_SCOPES additions.
# Derived once, because every call site below would otherwise guess — and a
# remedy that cannot work is worse than none. `gh auth refresh` edits only the
# STORED classic credential: it cannot touch an env-provided token (which
# overrides the stored one, on github.com and Enterprise alike) and cannot add a
# fine-grained or App token's permissions, which are not OAuth scopes at all.
GH_SCOPES_LINE=""
# The stored-credential remedy names the TASK and nothing else: the task
# refuses against an env token and without a TTY, and verifies the grant
# actually landed, which a pasted `gh auth refresh` does none of (issue #596).
# The raw command rides along for a reader who is not in a checkout yet, and is
# derived from the same required-scope list — the two divergent remedy strings
# #596 reported were exactly this string drifting from the skills' hint.
#
# Profile-aware for the same reason gh_login_remedy is: in the bot profile
# every one of these remedies acts on the CURRENT login, and the gh-identity
# tripwire may be about to say that login is a personal credential which must
# be removed. Telling the reader to widen it first, on the same screen, is the
# escalation harmon-init#1236 exists to stop — worse than the login advice,
# because it grants the unsafe credential more reach. The env-token branches
# in derive_gh_scope_state below already say "reissue", which is correct in
# both profiles; only this stored-credential default needed splitting.
gh_scope_remedy_default() {
    # Three postures, three answers: the marker is "bot", "agent", or unset
    # (dev) — and agent is never read as bot, because its credential is a
    # different variable (AGENT_GH_TOKEN).
    if [ "${FOREMAN_DEVCONTAINER:-}" = "bot" ]; then
        printf '%s' "bot profile: re-provision GH_TOKEN with the required permissions — never widen the current login here"
    elif [ "${FOREMAN_DEVCONTAINER:-}" = "agent" ]; then
        printf '%s' "agent posture: re-provision AGENT_GH_TOKEN with the required permissions — never widen the current login here"
    else
        printf '%s' "run: task setup:gh-scopes"
    fi
}
GH_REMEDY_DEFAULT="$(gh_scope_remedy_default)"
GH_REMEDY="${GH_REMEDY_DEFAULT}"

# derive_gh_scope_state FILE — set GH_SCOPES_LINE and GH_REMEDY from a captured
# `gh auth status` report. A function rather than a straight-line block because
# there are two probes that can produce one: the shared one below, and the
# credentials section's own narrow one (render_gh_scope_check). Deriving it
# twice by hand is how the two remedy strings issue #596 reported came to exist.
derive_gh_scope_state() {
    local file="$1"
    GH_SCOPES_LINE=""
    GH_REMEDY="$(gh_scope_remedy_default)"
    [[ -s "${file}" ]] || return 0
    GH_SCOPES_LINE="$(grep -i 'token scopes:' "${file}" 2>/dev/null || true)"
    case "$(<"${file}")" in
    *"(GH_TOKEN)"*)
        GH_REMEDY="reissue GH_TOKEN with the missing scopes — an env token overrides gh auth refresh"
        ;;
    *"(GITHUB_TOKEN)"*)
        GH_REMEDY="reissue GITHUB_TOKEN with the missing scopes — an env token overrides gh auth refresh"
        ;;
    *"(GH_ENTERPRISE_TOKEN)"*)
        GH_REMEDY="reissue GH_ENTERPRISE_TOKEN with the missing scopes — an env token overrides gh auth refresh"
        ;;
    *"(GITHUB_ENTERPRISE_TOKEN)"*)
        GH_REMEDY="reissue GITHUB_ENTERPRISE_TOKEN with the missing scopes — an env token overrides gh auth refresh"
        ;;
    *)
        # Not an env token. A scope line with no scopes in it is a fine-grained
        # PAT or an App installation token — a permission, granted at the source.
        if [[ -n "${GH_SCOPES_LINE}" && "${GH_SCOPES_LINE}" != *"'"* ]]; then
            GH_REMEDY="grant the matching permission where the token was issued"
        fi
        ;;
    esac
}

derive_gh_scope_state "${GH_AUTH_FILE}"

# `should_show "gh"` as well as the auth flag: the auth probe above now also runs
# for the setup section, and these two lists are read only by the GitHub section.
# Without the guard, `task status:setup` would spend two network calls fetching
# data nothing displays.
if [[ "${GH_AUTHED}" == true ]] && should_show "gh"; then
    if status_repo="$(gh_rest_repo 2>/dev/null)"; then
        (GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_paginate_array \
            "repos/${status_repo}/pulls?state=open&sort=updated&direction=desc" 10 |
            jq -s 'add | map({number, title, headRefName: .head.ref})' \
                >"${TMPDIR_STATUS}/prs.json" 2>/dev/null) &
        PID_PRS=$!
    fi

    run_timeout "${NETWORK_TIMEOUT}" gh run list --branch "${CURRENT_BRANCH}" \
        --limit 5 --json status,conclusion,name,createdAt \
        >"${TMPDIR_STATUS}/checks.json" 2>/dev/null &
    PID_CHECKS=$!
fi

if should_show "code" && command -v tokei &>/dev/null; then
    tokei --output json "${REPO_ROOT}" >"${TMPDIR_STATUS}/tokei.json" 2>/dev/null &
    PID_TOKEI=$!
fi

# Wait for background jobs
for pid in $PID_PRS $PID_CHECKS $PID_TOKEI; do
    wait "$pid" 2>/dev/null || true
done

# Ensure files exist for later reads
for f in prs.json checks.json tokei.json; do
    [[ -f "${TMPDIR_STATUS}/${f}" ]] || echo "[]" >"${TMPDIR_STATUS}/${f}"
done

# ── Header ──────────────────────────────────────────────────────────────────

if [[ -z "${SECTION}" ]]; then
    styled_header=""
    if $HAS_GUM && output_is_tty &&
        styled_header="$(gum_style --bold --foreground 212 --border double \
            --border-foreground 99 --padding "0 2" --margin "1 0" \
            -- "${PROJECT_NAME}")"; then
        printf '%s\n' "${styled_header}"
    else
        echo ""
        echo "=== ${PROJECT_NAME} ==="
        echo ""
    fi
fi

# ── Git Status ──────────────────────────────────────────────────────────────

if should_show "git"; then
    section_header "Git Status"

    last_commit="$(git log -1 --format='%h %s (%cr)' 2>/dev/null || echo "no commits")"
    dirty="$(git status --porcelain 2>/dev/null)"
    if [[ -z "$dirty" ]]; then
        status_text="clean"
    else
        changed="$(echo "$dirty" | wc -l | tr -d ' ')"
        status_text="dirty (${changed} files)"
    fi

    tag="$(git describe --tags --abbrev=0 --exclude="*-probe*" 2>/dev/null || echo "none")"

    {
        kv "Branch" "$CURRENT_BRANCH"
        kv "Status" "$status_text"
        kv "Tag" "$tag"
        kv "Last commit" "$last_commit"
        echo ""
        echo "  Recent commits:"
        git log --oneline -5 --format='    %C(yellow)%h%Creset %s %C(dim)(%cr)%Creset' \
            --color=always 2>/dev/null || echo "    (no commits)"
    } | section_box
fi

# ── GitHub Status ───────────────────────────────────────────────────────────

if should_show "gh"; then
    section_header "GitHub Status"

    if [[ "${GH_AUTH_TIMEDOUT}" == true ]]; then
        echo "  (gh auth status timed out after ${NETWORK_TIMEOUT}s, or was killed -- skipping)" | section_box
    elif [[ "${GH_AUTHED}" != true ]]; then
        echo "  (gh not authenticated -- skipping)" | section_box
    else
        {
            pr_file="${TMPDIR_STATUS}/prs.json"
            pr_count="$(jq 'length' "$pr_file" 2>/dev/null || echo "0")"
            if [[ "$pr_count" -gt 0 ]]; then
                echo "  Open PRs:"
                jq -r '.[] | "    #\(.number) \(.title) (\(.headRefName))"' "$pr_file"
            else
                echo "  Open PRs: none"
            fi

            echo ""

            checks_file="${TMPDIR_STATUS}/checks.json"
            checks_count="$(jq 'length' "$checks_file" 2>/dev/null || echo "0")"
            if [[ "$checks_count" -gt 0 ]]; then
                echo "  Recent CI runs (${CURRENT_BRANCH}):"
                jq -r '.[] |
                    (if .conclusion == "success" then "pass"
                     elif .conclusion == "failure" then "FAIL"
                     elif .status == "in_progress" then " run"
                     else " -- " end) as $icon |
                    "    \($icon)  \(.name)  (\(.createdAt | split("T")[0]))"' \
                    "$checks_file"
            else
                echo "  Recent CI runs: none"
            fi

            # ── Board writes ────────────────────────────────────────────────
            # The claim lifecycle moves an issue's project `Status` (a claim
            # sets In Progress, the PR stages advance it, the hand-back
            # restores it), and that write needs a token scope `gh auth login`
            # does not grant by default. Without it every board write exits 2
            # ("could not verify") and no card moves — and each step handles
            # that correctly on its own, so nothing escalates: the agent
            # reports the issue claimed, the board says nothing was started,
            # and neither is wrong from where it stands.
            #
            # `status:setup` has always checked this. It is repeated here
            # because this section is what session-start orientation runs, and
            # a tracking surface that has silently stopped tracking has to
            # surface BEFORE a claim is made, not after a human notices the
            # board is stale. The cost is nil: the scopes come from the auth
            # probe above, not a second call.
            #
            # Reported in both directions on purpose. A check that prints only
            # on failure is indistinguishable from a check that is not running
            # — which is the very bug this one exists to catch.
            # Gated on the board tooling itself, NOT on the presence of the
            # track-work skill: `project_management: none` is the default and
            # `use_skills_sync` is on, so the universal skill set (track-work
            # included) is vendored into repos that have no board at all.
            # Keying on the skill would demand the `project` scope from every
            # one of them. setup-github-project.sh is generated only for
            # `project_management: github`, which makes it a proxy for "this
            # repo is configured to have a board".
            #
            # The accepted cost, deliberately chosen: a repo on
            # `project_management: none` whose issues someone adds to a board by
            # hand gets no session-start warning, and learns from the claim's own
            # exit 2 instead. Nothing on disk can distinguish that repo from one
            # that simply opted out — board membership is remote state — so the
            # gate can only pick which error to make. A red line in every
            # opted-out repo, every session, is the worse one: it is universal
            # rather than conditional, and a check that cries wolf everywhere
            # stops being read where it matters.
            if [[ -f scripts/setup-github-project.sh ]]; then
                echo ""
                if [[ -z "${GH_SCOPES_LINE}" ]]; then
                    checkline unknown "Project board writes" \
                        "could not read token scopes from gh auth status"
                elif [[ "${GH_SCOPES_LINE}" != *"'"* ]]; then
                    # A fine-grained PAT or App token carries permissions, not
                    # OAuth scopes, and gh reports the line with no scopes in
                    # it. Such a token may well be able to write Projects — so
                    # this is genuinely unknown rather than a failure. The
                    # generated bot credential is exactly this case.
                    checkline unknown "Project board writes" \
                        "no OAuth scopes reported (fine-grained or App token) — ${GH_REMEDY}"
                elif has_scope "${GH_SCOPES_LINE}" project; then
                    checkline ok "Project board writes" "token has 'project'"
                elif has_scope "${GH_SCOPES_LINE}" read:project; then
                    # Called out separately because it is the state most easily
                    # mistaken for working: `--show` reads the card fine, so the
                    # board looks reachable right up to the write that moves it.
                    checkline no "Project board writes" \
                        "'read:project' is read-only — claims cannot move the board; ${GH_REMEDY}"
                else
                    checkline no "Project board writes" \
                        "token lacks 'project' — claims cannot move the board; ${GH_REMEDY}"
                fi
            fi
        } | section_box
    fi
fi

# ── Codebase Stats ──────────────────────────────────────────────────────────

if should_show "code"; then
    section_header "Codebase Stats"

    tokei_file="${TMPDIR_STATUS}/tokei.json"
    if [[ -s "$tokei_file" ]] && jq -e 'keys | length > 1' "$tokei_file" &>/dev/null; then
        {
            echo "  Languages (by lines of code):"
            jq -r '
                to_entries
                | map(select(.key != "Total"))
                | sort_by(-.value.code)
                | .[:10]
                | .[]
                | "    \(.key): \(.value.code) code, \(.value.comments) comments"
            ' "$tokei_file" 2>/dev/null || echo "    (parse error)"

            echo ""

            total_code="$(jq '[to_entries[] | select(.key != "Total") | .value.code] | add // 0' "$tokei_file" 2>/dev/null || echo "?")"
            total_files="$(jq '[to_entries[] | select(.key != "Total") | .value.reports | length] | add // 0' "$tokei_file" 2>/dev/null || echo "?")"
            kv "Total code lines" "$total_code"
            kv "Total files" "$total_files"
        } | section_box
    elif command -v tokei &>/dev/null; then
        tokei "${REPO_ROOT}" --compact 2>/dev/null | section_box
    else
        echo "  (tokei not installed)" | section_box
    fi
fi

# ── Site Overview ───────────────────────────────────────────────────────────
# Shown only for Astro sites, detected at runtime (src/pages/) so this generic
# status script needs no per-project-type templating.

if should_show "site" && [[ -d src/pages ]]; then
    section_header "Site Overview"
    {
        page_count="$(find src/pages -name '*.astro' 2>/dev/null | wc -l | tr -d ' ')"
        kv "Pages (src/pages/*.astro)" "${page_count}"
        if [[ -d dist ]]; then
            html_count="$(find dist -name '*.html' 2>/dev/null | wc -l | tr -d ' ')"
            dist_size="$(du -sh dist 2>/dev/null | cut -f1)"
            kv "Built pages (dist/*.html)" "${html_count}"
            kv "Build output size" "${dist_size}"
        else
            echo "  (no dist/ yet — run 'task build' for build stats)"
        fi
    } | section_box
fi

# ── Environment ─────────────────────────────────────────────────────────────

if should_show "env"; then
    section_header "Environment"

    {
        python_ver="$(python3 --version 2>/dev/null | awk '{print $2}' || echo "not installed")"
        node_ver="$(node --version 2>/dev/null || echo "not installed")"
        docker_ver="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',' || echo "not installed")"
        task_ver="$(task --version 2>/dev/null | awk '{print $NF}' || echo "not installed")"

        kv "Python" "$python_ver"
        kv "Node.js" "$node_ver"
        kv "Docker" "$docker_ver"
        kv "Task" "$task_ver"

        echo ""

        if [[ -n "${REMOTE_CONTAINERS:-}" ]] || [[ -n "${CODESPACES:-}" ]] || [[ -n "${REMOTE_CONTAINERS_IPC:-}" ]]; then
            kv "Devcontainer" "active (VS Code)"
        elif [[ "${CODER:-}" == "true" ]]; then
            kv "Devcontainer" "active (Coder)"
        else
            kv "Devcontainer" "not detected"
        fi

        # Image staleness — silent unless this container's image-baked config
        # has drifted from the checkout's .devcontainer/config/. It belongs on
        # the board rather than only in the post-start log because the log is
        # not somewhere a human looks; the symptom (an old prompt, a retired
        # statusline) is what they see, and this is the line that explains it.
        # The helper is the single implementation — `task status:image` and
        # post-start run this same script — and it always exits 0.
        if [ -r .devcontainer/scripts/check-image-staleness.sh ]; then
            DEVCONTAINER_STALENESS_ALWAYS=1 bash .devcontainer/scripts/check-image-staleness.sh || true
        fi
    } | section_box
fi

# ── Local credentials ───────────────────────────────────────────────────────
# The logins the Dev Loop gates on, read from LOCAL state only — no API call and
# no network — so this renders in any auth state and costs nothing.
#
# It is a section of its own AND a group inside the setup audit, from this one
# function so the probes are written once. Two callers, two reasons:
#
#   * `task status:creds` — the session-start hook runs it alongside status:git
#     and status:gh, so a missing login is reported when a session opens rather
#     than only on the explicit `task status:setup` a distracted session skips.
#     That is the whole point: the audit it used to live in is network-heavy and
#     excluded from the default board, while these probes are not.
#   * `task status:setup` — rendered BEFORE the gh gate there rather than inside
#     it. That gate skips the ENTIRE remaining audit when gh is logged out, so a
#     credentials group living there would surface a missing codex login only
#     after the reader had fixed gh and re-run: two round trips to learn what one
#     run can say, which is the interruption this group exists to remove.
#
# `should_show` also puts it on the bare `task status` board, alongside every
# other local section. The setup audit stays off that board because it is
# network-heavy; this group is not, so the reason to exclude it does not apply.
#
# Every probe here is bounded by the short LOCAL bound (3s), never by
# NETWORK_TIMEOUT — the session-start path must not inherit a cost its budget
# was not derived for.
#
# ONE of them reaches the network: the gh token's SCOPES (render_gh_scope_check
# below). That is not a local fact — no file on disk records it — and issue
# #827 needs it at session start, so the section spends exactly one bounded 3s
# call for it and nothing else. It is capped at the LOCAL bound rather than
# NETWORK_TIMEOUT for the same budget reason as everything else here: the hook
# budgets this section from the sum of these bounds (13s, both hook copies),
# and a section that overruns loses ALL of its buffered output. Set
# `STATUS_NO_NETWORK=1` to drop that one probe and make the section local-only
# again. Anything else added here must stay local.
# render_gh_scope_check — one ⚠/unknown line when the authenticated token is
# missing a scope this repo's tooling needs, and NOTHING when it has them all.
#
# Silent-on-success is a deliberate exception to this script's usual
# report-both-directions rule (issue #827's acceptance criterion). The rule
# exists so a check that never runs cannot masquerade as a passing one — and
# here the caller has already printed a ✓ line for the same credential from the
# same probe, so the evidence that this ran is on screen either way. A second
# green line on every session start, in every repo, would be pure noise.
#
# Read-only and non-fatal. It compares the scope line the shared probe already
# captured where there is one; standalone (`status:creds`) it makes the single
# bounded probe described above.
render_gh_scope_check() {
    local missing rc=0 file
    if [[ "${GH_AUTH_PROBED}" != true ]]; then
        # Standalone `task status:creds` — the session-start path, and the one
        # #827 is about. Scopes are a SERVER-side property of the token: no
        # local file records them, so the one fact this check needs cannot be
        # had without asking. The rest of the section stays local-only; this is
        # a single bounded, read-only, non-fatal call, and
        # `STATUS_NO_NETWORK=1` removes even that for offline shells.
        if [[ "${STATUS_NO_NETWORK:-}" == 1 ]]; then
            return 0
        fi
        file="${TMPDIR_STATUS}/auth-creds.txt"
        : >"${file}"
        # ONE call, bounded at the section's short local bound rather than
        # NETWORK_TIMEOUT. Not because it is local — it is not — but because
        # the session-start hook budgets this section from the sum of its
        # probes, and a section that overruns loses ALL of its output
        # (status.sh buffers before printing). A scope warning that costs the
        # reader their credential lines is worse than no scope warning. For
        # the same reason there is no `--active`-unsupported retry here: on a
        # gh older than 2.40 the check simply does not run.
        run_timeout 3 gh auth status --active \
            --hostname "${TARGET_HOST}" >"${file}" 2>&1 || rc=$?
        if [[ "${rc}" -ne 0 ]] || grep -i 'unknown flag' "${file}" 2>/dev/null >/dev/null; then
            # A failed probe is NOT a missing login (issues #774, #478) and is
            # not a missing scope either — say nothing rather than send a
            # correctly-scoped operator to re-mint a working credential. The
            # gh line above has already reported the credential itself.
            return 0
        fi
        derive_gh_scope_state "${file}"
    fi
    if [[ -z "${GH_SCOPES_LINE}" ]]; then
        # The probe ran and authenticated, but reported no scope line — an
        # older gh, or an output change. Unknown, never "missing": telling
        # someone to re-mint a working credential is the worse error.
        checkline unknown "gh token scopes" \
            "could not read token scopes from gh auth status"
        return
    fi
    if [[ "${GH_SCOPES_LINE}" != *"'"* ]]; then
        # A fine-grained PAT or an App installation token: permissions, not
        # OAuth scopes. gh reports the line with nothing quoted in it. Such a
        # token may well carry everything needed, so this is unknown — and the
        # bot profile's credential is exactly this case, which is why the
        # remedy here never says "log in" (see GH_REMEDY).
        checkline unknown "gh token scopes" \
            "no OAuth scopes reported (fine-grained or App token) — ${GH_REMEDY}"
        return
    fi
    missing="$(gh_scopes_missing "${GH_SCOPES_LINE}")"
    if [[ -n "${missing}" ]]; then
        checkline no "gh token scopes" \
            "missing $(gh_scopes_human "${missing}") — ${GH_REMEDY}"
    fi
}

# The status board deliberately carries NO gh-identity probe.
#
# It had one, and it was dropped rather than hardened a fourth time. The
# tripwire's two surviving surfaces — the bot post-start warning and the
# container assert — carry the security property and have been stable since
# they landed. The board's version needed a backgrounded probe, a reaper, a
# counter hand-off, and a coupling to the session-start hook's time budget, and
# that plumbing produced three consecutive regressions, each one introduced by
# the previous round's fix: an uncounted verdict, then a reap inside a pipeline
# subshell that could never observe its own child, then a serialization that
# blew the hook budget it was written to respect. Every finding was correct and
# every fix was sound; the surface still would not converge.
#
# What remains here is the part that never churned: the two remedy derivations
# below, which stop the board advising an operator to use or widen the very
# credential the tripwire condemns. They need no probe to be right.

# The interactive-login remedy is HUMAN-profile advice. In the bot profile
# an operator `gh auth login` is the escalation harmon-init#1236 exists to
# stop, and the gh-identity tripwire banner below this section says exactly
# that — so the credential line's own remedy must not contradict it on the
# same screen. Gated by the same containerEnv marker as the tripwire.
gh_login_remedy() {
    if [ "${FOREMAN_DEVCONTAINER:-}" = "bot" ]; then
        printf '%s' "bot profile: provision GH_TOKEN — never an interactive login here"
    elif [ "${FOREMAN_DEVCONTAINER:-}" = "agent" ]; then
        printf '%s' "agent posture: provision AGENT_GH_TOKEN — never an interactive login here"
    else
        printf '%s' "gh auth login"
    fi
}

render_local_credentials() {
    # Not-installed is tested FIRST because it makes every other branch
    # meaningless: with no gh on PATH the shared probe above exits 127, which
    # lands in the same "not authenticated" bucket as a real logout and would
    # prescribe `gh auth login` — a command the reader does not have. Same
    # distinction the Codex check below draws, and the same remedy style as the
    # 1Password and direnv lines further down.
    if ! command -v gh >/dev/null 2>&1; then
        checkline no "GitHub CLI (gh)" "brew install gh"
    elif [[ "${GH_AUTH_PROBED}" == true ]]; then
        # Reuses the single bounded probe from the top of this script instead of
        # calling `gh auth status` again, and inherits its distinction between a
        # deadline and a missing login — telling an authenticated reader to run
        # `gh auth login` because GitHub was slow sends them to fix the wrong
        # thing. The setup section's skip line stays as it is: it explains the
        # absence of everything after it, which this line does not.
        if [[ "${GH_AUTH_TIMEDOUT}" == true ]]; then
            checkline unknown "GitHub CLI (gh)" \
                "auth probe timed out after ${NETWORK_TIMEOUT}s, or was killed"
        elif [[ "${GH_AUTHED}" == true ]]; then
            checkline ok "GitHub CLI (gh)" "authenticated to ${TARGET_HOST}"
            render_gh_scope_check
        else
            checkline no "GitHub CLI (gh)" "$(gh_login_remedy)"
        fi
    else
        # Standalone `status:creds`: nothing probed the API, and this section is
        # not allowed to. `gh auth token` resolves the credential gh would use
        # from local config and the environment WITHOUT calling GitHub, which
        # answers the only question this line exists to answer — is there a login
        # at all. Its validity is `status:gh`'s to report, and the wording below
        # says so rather than claiming an authentication that was never checked.
        #
        # `2>&1 >/dev/null` — in that order — captures STDERR while sending
        # stdout to /dev/null. The order is load-bearing and not interchangeable
        # with `>/dev/null 2>&1`: this command's stdout IS the token, so the
        # value must never enter a variable, and only its diagnostic goes into
        # one. Nothing captured here is ever printed either way.
        #
        # Non-zero is then classified rather than assumed to mean logged out,
        # the same distinction the Codex probe below draws: a locked keychain or
        # an unreadable hosts.yml also exits non-zero, and `gh auth login` cannot
        # repair either. Only gh's documented no-credential wording earns that
        # remedy; everything else is unknown.
        gh_token_rc=0
        gh_token_err="$(run_timeout 3 gh auth token \
            --hostname "${TARGET_HOST}" 2>&1 >/dev/null)" || gh_token_rc=$?
        case "${gh_token_rc}" in
        0)
            checkline ok "GitHub CLI (gh)" \
                "credential stored for ${TARGET_HOST} (not validated)"
            # Only once a credential is known to exist: asking GitHub about the
            # scopes of a token that is not there would spend a round trip to
            # learn what the line above already said.
            render_gh_scope_check
            ;;
        124 | 137) checkline unknown "GitHub CLI (gh)" "credential probe timed out or was killed" ;;
        *)
            case "$(printf '%s' "${gh_token_err}" | tr '[:upper:]' '[:lower:]')" in
            *"no oauth token"* | *"not logged in"*)
                checkline no "GitHub CLI (gh)" "$(gh_login_remedy)"
                ;;
            *)
                checkline unknown "GitHub CLI (gh)" \
                    "credential probe failed (exit ${gh_token_rc}) — check the gh CLI's config"
                ;;
            esac
            ;;
        esac
    fi

    # Codex gates `task challenge` and `task review` only where the repo opted
    # into second-model review, and scripts/codex-review.sh is that opt-in's
    # marker on disk — the template renders it only under `use_codex_review`.
    # Same each-script-is-its-own-marker rule the GitHub configuration checks
    # below use, and read off the filesystem rather than .copier-answers.yml:
    # nothing else in this script reads that file, and a generated repo may keep
    # it somewhere else. `codex login status` reads local credential state, so
    # the bound here is the short local one (as with `op account list`), never
    # NETWORK_TIMEOUT.
    if [ -f scripts/codex-review.sh ]; then
        if command -v codex >/dev/null 2>&1; then
            # The exit code is the primary signal, but it cannot tell "no
            # credentials" from "the CLI could not run": a malformed config.toml
            # also exits non-zero, and `codex login` cannot repair that. So keep
            # the documented logged-out phrase as the only thing that earns the
            # login remedy, and report every other failure as unknown rather than
            # sending the reader to re-authenticate a session that was never the
            # problem.
            #
            # Captured with 2>&1 because the shipped CLI writes BOTH verdicts to
            # stderr and leaves stdout empty — reading stdout alone would silently
            # demote every genuine logout to "unknown". Folding the streams also
            # picks up unrelated stderr chatter (a models-cache ERROR line appears
            # on some installs while the command still exits 0), which is exactly
            # why the match is on the phrase and the verdict on the exit code,
            # never on stderr being non-empty. The captured text is only ever
            # matched, never printed.
            codex_rc=0
            codex_out="$(run_timeout 3 codex login status 2>&1)" || codex_rc=$?
            case "${codex_rc}" in
            0) checkline ok "Codex CLI" "logged in" ;;
            124 | 137) checkline unknown "Codex CLI" "login status timed out or was killed" ;;
            *)
                case "${codex_out}" in
                *"Not logged in"*) checkline no "Codex CLI" "codex login" ;;
                *) checkline unknown "Codex CLI" \
                    "login status failed (exit ${codex_rc}) — check the codex CLI's config" ;;
                esac
                ;;
            esac
        else
            checkline no "Codex CLI" \
                "brew install --cask codex, or npm install -g @openai/codex"
        fi
    else
        checkline na "Codex CLI" "no second-model review configured"
    fi

    # Claude Code is the agent this repo's Dev Loop is written for, and a logged
    # out CLI stops it at the first `claude` invocation. `claude auth status
    # --json` reads STORED credential state: it answers identically with every
    # egress pointed at a dead port, so it belongs in this group rather than
    # behind NETWORK_TIMEOUT.
    #
    # Not-installed reads n/a rather than missing, which is the one place this
    # group departs from the gh and Codex lines above. Those two have a marker on
    # disk for "this repo expects it" — codex-review.sh is rendered only under
    # `use_codex_review`, and gh backs the whole GitHub half of the template.
    # There is no equivalent marker here: the template ships .claude/ to every
    # repo whether or not its author drives it with Claude Code, so an absent CLI
    # cannot be distinguished from a deliberate choice of a different agent, and
    # a red ✗ prescribing an install to somebody who chose Codex is noise they
    # cannot act on.
    if ! command -v claude >/dev/null 2>&1; then
        checkline na "Claude Code CLI" "claude CLI not installed"
    else
        # The verdict is the `loggedIn` field, not the exit code: a logged-out
        # CLI is a normal, successful report, and a `claude` too old for
        # `auth status` exits non-zero with no field at all — which is unknown,
        # not logged out. Whitespace is stripped so the match survives either
        # JSON formatting, and stderr is discarded because only the field is
        # read. The captured text is only ever matched, never printed.
        claude_rc=0
        claude_out="$(run_timeout 3 claude auth status --json 2>/dev/null)" ||
            claude_rc=$?
        case "$(printf '%s' "${claude_out}" | tr -d ' \n\t')" in
        *'"loggedIn":true'*) checkline ok "Claude Code CLI" "logged in" ;;
        *'"loggedIn":false'*) checkline no "Claude Code CLI" "claude auth login" ;;
        *)
            case "${claude_rc}" in
            124 | 137) checkline unknown "Claude Code CLI" "auth status timed out or was killed" ;;
            *) checkline unknown "Claude Code CLI" \
                "auth status reported nothing readable (exit ${claude_rc})" ;;
            esac
            ;;
        esac
    fi

    # Hand this group's tallies to the setup summary (see the caller there).
    # Guarded, and deliberately last: with `pipefail` set, a failed write here
    # would become the whole pipeline's status and `set -e` would take the script
    # down over a status board's bookkeeping.
    printf '%s %s %s %s\n' \
        "${SETUP_OK}" "${SETUP_NO}" "${SETUP_UNKNOWN}" "${SETUP_NA}" \
        >"${TMPDIR_STATUS}/cred-counts" 2>/dev/null || true
}

if should_show "creds"; then
    section_header "Local Credentials"
    render_local_credentials | section_box
fi

# ── Setup Completeness ──────────────────────────────────────────────────────
# Audits the repo against docs/CHECKLIST.md — which GitHub-side configuration
# the template expects has actually been applied. Network-heavy, so it is NOT
# part of the default dashboard; run it explicitly via `task status:setup`.
#
# Each check is feature-detected from local files (so this same script works in
# any generated repo) and reports one of: ✓ done · ✗ missing · ? unknown ·
# – not applicable.

if [[ "${SECTION}" == "setup" ]]; then
    section_header "Setup Completeness"

    # Checklist progress — parse the repo's docs/CHECKLIST.md task boxes and show
    # how many are ticked as a colorful bar. Pure local file parsing (no network),
    # so it renders even when gh is unauthenticated.
    {
        cl="docs/CHECKLIST.md"
        if [ -f "${cl}" ]; then
            cl_total="$(grep -cE '^[[:space:]]*- \[[ xX]\]' "${cl}" 2>/dev/null || true)"
            cl_done="$(grep -cE '^[[:space:]]*- \[[xX]\]' "${cl}" 2>/dev/null || true)"
            cl_total="${cl_total:-0}"
            cl_done="${cl_done:-0}"
            cl_pct=0
            [ "${cl_total}" -gt 0 ] && cl_pct=$((cl_done * 100 / cl_total))
            printf '  %s  %s  %s\n' "$(bar "${cl_pct}")" \
                "$(c '1' "${cl_pct}%")" "$(c '2' "(${cl_done}/${cl_total} checked)")"
            kv "Checklist" "${cl}"
        else
            printf '  %s\n' "$(c '2' "no docs/CHECKLIST.md to parse")"
        fi
    } | section_box

    # Rendered here as a group inside the audit (see render_local_credentials
    # above for why it is also its own section, and why it sits BEFORE the gh
    # gate below).
    #
    # Its own { } group means its own copy of the SETUP_* counters: checkline
    # mutates them inside the subshell that `| section_box` creates, so they
    # cannot reach the summary at the end of this section through a variable.
    # They are handed across that boundary in a file instead (written at the end
    # of the group, folded in at the summary), the same way the fan-out phase
    # below returns its results. The plumbing is worth it — a summary reading
    # "100% · 0 missing" directly under a red ✗ Codex CLI line on the same screen
    # is a worse defect than the file is.
    {
        subhead "Local credentials"
        render_local_credentials
    } | section_box

    # Reuses the single bounded probe above rather than making a second,
    # unbounded `gh auth status` call to learn the same thing. Sharing that probe
    # means sharing its distinctions too: bounding it made a slow network look
    # exactly like a missing login, and telling an authenticated user to run
    # `gh auth login` because GitHub was slow sends them to fix the wrong thing.
    if [[ "${GH_AUTH_TIMEDOUT}" == true ]]; then
        echo "  (gh auth status timed out after ${NETWORK_TIMEOUT}s, or was killed -- skipping)" | section_box
    elif [[ "${GH_AUTHED}" != true ]]; then
        # Routed through gh_login_remedy like the credential lines: in the bot
        # profile the setup audit prints the tripwire banner immediately above
        # this line, and a literal "run 'gh auth login'" underneath it would
        # contradict that banner on the same screen — re-creating the exact
        # escalation harmon-init#1236 exists to stop.
        echo "  (gh not authenticated -- $(gh_login_remedy))" | section_box
    else
        d="${TMPDIR_STATUS}"

        # Repo identity — every API call below needs owner/repo, so resolve it
        # synchronously first.
        NWO="$(gh_rest_repo 2>/dev/null || true)"
        if [ -n "${NWO}" ]; then
            GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_api "repos/${NWO}" \
                >"${d}/repo.json" 2>/dev/null || echo '{}' >"${d}/repo.json"
        else
            echo '{}' >"${d}/repo.json"
        fi

        NWO="$(jq -r '.full_name // empty' "${d}/repo.json")"

        HAS_REMOTE=true
        [ -z "${NWO}" ] && HAS_REMOTE=false

        # Toolchain audit (brew) — slow JSON-API call; fire it in the background
        # so it overlaps the GitHub lookups. Needs no remote.
        if [ -f Brewfile ] && command -v brew >/dev/null 2>&1; then
            (brew bundle check --file=Brewfile >/dev/null 2>&1 &&
                echo ok >"${d}/brew" || echo no >"${d}/brew") &
        elif [ -f Brewfile ]; then
            echo unknown >"${d}/brew"
        else
            echo na >"${d}/brew"
        fi

        if ${HAS_REMOTE}; then
            ROUTING_REPO="$NWO"
            OWNER="${NWO%%/*}"
            REPO="${NWO##*/}"
            VISIBILITY="$(jq -r '.visibility // "?"' "${d}/repo.json" | tr '[:upper:]' '[:lower:]')"
            IS_PRIVATE="$(jq -r '.private // false' "${d}/repo.json")"
            DEFAULT_BRANCH="$(jq -r '.default_branch // "?"' "${d}/repo.json")"
            OWNER_TYPE="$(GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_api "repos/${OWNER}/${REPO}" \
                --jq '.owner.type' 2>/dev/null || echo "unknown")"
            if [[ "${OWNER_TYPE}" == "Organization" ]]; then
                PKG_NS="orgs"
                APPS_PATH="orgs/${OWNER}/installations"
            else
                PKG_NS="users"
                APPS_PATH="user/installations"
            fi

            # ── Fire independent lookups in parallel ──
            (run_timeout "${NETWORK_TIMEOUT}" gh api "repos/${OWNER}/${REPO}/rulesets" \
                >"${d}/rulesets.json" 2>/dev/null || echo '[]' >"${d}/rulesets.json") &
            (run_timeout "${NETWORK_TIMEOUT}" gh api "repos/${OWNER}/${REPO}/vulnerability-alerts" \
                >/dev/null 2>&1 && echo yes >"${d}/depalerts" || echo no >"${d}/depalerts") &
            (run_timeout "${NETWORK_TIMEOUT}" gh api "repos/${OWNER}/${REPO}/private-vulnerability-reporting" \
                >"${d}/pvr.json" 2>/dev/null || echo '{}' >"${d}/pvr.json") &
            # --json name fetches ONLY names, never secret/variable values.
            (run_timeout "${NETWORK_TIMEOUT}" gh secret list --json name \
                >"${d}/secrets.json" 2>/dev/null || echo '[]' >"${d}/secrets.json") &
            (if run_timeout "${NETWORK_TIMEOUT}" gh variable list --json name --repo "$ROUTING_REPO" \
                >"${d}/vars.json" 2>/dev/null; then
                echo yes >"${d}/vars-probe"
            else
                echo '[]' >"${d}/vars.json"
                echo no >"${d}/vars-probe"
            fi) &
            # Routing variables are non-secret. Keep their values separate from
            # the names-only credential inventory, and read the org explicitly:
            # repository listings do not include inherited organization values.
            # The org endpoint lists only values shared with this repository.
            for routing_scope in repo org; do
                (
                    if [ "$routing_scope" = org ] && [ "$OWNER_TYPE" = User ]; then
                        echo '[]' >"${d}/routing-${routing_scope}.json"
                        echo na >"${d}/routing-${routing_scope}.state"
                    elif {
                        if [ "$routing_scope" = repo ]; then
                            run_timeout "${NETWORK_TIMEOUT}" gh variable list --repo "$ROUTING_REPO" \
                                --json name,value --jq '[.[] | select(.name == "CI_RUNS_ON" or .name == "MULTICORE_RUNS_ON" or .name == "BROWSER_RUNS_ON" or .name == "IMAGE_BUILD_RUNS_ON" or .name == "ISOLATED_RUNS_ON")]'
                        elif [ "$OWNER_TYPE" = Organization ]; then
                            collect_org_routing "$NWO"
                        else
                            false
                        fi
                    } >"${d}/routing-${routing_scope}.json" 2>/dev/null &&
                        jq -se 'length == 1 and (.[0] | type == "array" and all(.[]; type == "object" and (.name | type == "string") and (.value | type == "string")))' \
                            "${d}/routing-${routing_scope}.json" >/dev/null 2>&1; then
                        echo ok >"${d}/routing-${routing_scope}.state"
                    else
                        echo unknown >"${d}/routing-${routing_scope}.state"
                    fi
                ) &
            done
            # Latest release, over REST: `gh release list` is GraphQL-backed, and a
            # REST-only proxy refuses it. The read's OUTCOME is recorded beside its
            # body, because an empty result and a failed read look identical in the
            # body alone and mean opposite things: "no release exists" is an
            # observation, "the read failed" is not. A body that is not a JSON
            # array of releases (an error document, a proxy page, an array of
            # error objects) is a failed read too: every element must be an
            # object with a non-empty string tag_name, and the body must be
            # exactly one JSON document (a proxy's error document followed by
            # an empty array must not read as "none"). An empty array stays a
            # successful "none".
            (if GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_api \
                "repos/${OWNER}/${REPO}/releases?per_page=1" \
                >"${d}/release.json" 2>/dev/null &&
                jq -se 'length == 1 and (.[0] | type == "array" and all(.[]; type == "object" and (.tag_name | type == "string" and length > 0)))' \
                    "${d}/release.json" >/dev/null 2>&1; then
                echo ok >"${d}/release.state"
            else
                echo failed >"${d}/release.state"
            fi) &
            # Projects v2 has no REST read equivalent. A REST-only session must
            # say this surface is unavailable instead of failing the audit or
            # silently grading an empty response as "no project".
            echo unavailable >"${d}/projects-rest"
            # PM setup surface — audit the results of the setup:github-* tasks the
            # repo actually ships (each script is the marker it opted in).
            #
            # These three inventories are COMPLETENESS-REQUIRED: their renderers
            # below can report "not provisioned", and an absence is only ever
            # observed by seeing the whole list. gh_rest_paginate_* returns 4
            # when the GH_REST_MAX_PAGES ceiling truncates a walk, and some other
            # non-zero when the read fails outright; either way what arrived is a
            # PARTIAL list, and grading a partial list as "none" states an
            # absence nobody observed (challenge r2). So the invariant is
            # encoded once, here, rather than re-argued per call site: an
            # inventory whose reader can claim absence may claim it only after a
            # complete successful read, and a truncated or failed read is
            # unknown, never "none". Each read goes through inventory_read and
            # each renderer consults inventory_complete before it reads the data.
            #
            # inventory_read NAME READER... — run READER, keep its pages in
            # ${d}/NAME.pages, and record ${d}/NAME.state.
            inventory_read() {
                local name="$1" state=complete rc=0
                shift
                "$@" >"${d}/${name}.pages" 2>/dev/null || rc=$?
                case "${rc}" in
                0) state=complete ;;
                4) state=truncated ;;
                *) state=failed ;;
                esac
                printf '%s\n' "${state}" >"${d}/${name}.state"
            }
            # A missing state file reads as `failed`, not as complete: it means
            # the read never ran, which is the one case a default must not grade.
            inventory_state() { cat "${d}/$1.state" 2>/dev/null || echo failed; }
            inventory_complete() { [ "$(inventory_state "$1")" = complete ]; }
            # inventory_unknown NAME LABEL — the checkline an incomplete read
            # earns, in the shape the label-registry render failure already uses.
            # The reason names the truncation, so the reader can tell "nobody saw
            # the whole list" from "the list is empty".
            inventory_unknown() {
                local reason="read failed — inventory unchecked"
                [ "$(inventory_state "$1")" != truncated ] ||
                    reason="read truncated at the ${GH_REST_MAX_PAGES:-10}-page ceiling — inventory unchecked"
                checkline unknown "$2" "${reason}"
            }
            if [ -f scripts/setup-github-labels.sh ]; then
                (
                    GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" inventory_read labels \
                        gh_rest_paginate_array "repos/${OWNER}/${REPO}/labels" 0
                    jq -sr 'add | .[].name' <"${d}/labels.pages" \
                        >"${d}/labels.txt" 2>/dev/null || : >"${d}/labels.txt"
                ) &
            fi
            if [ -f scripts/setup-github-issue-types.sh ]; then
                (
                    GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" inventory_read issue-types \
                        gh_rest_paginate_array "orgs/${OWNER}/issue-types" 0
                    jq -s 'add' <"${d}/issue-types.pages" \
                        >"${d}/issue-types.json" 2>/dev/null || echo 'null' >"${d}/issue-types.json"
                ) &
            fi
            if [ -f scripts/setup-github-issue-fields.sh ]; then
                (
                    GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" inventory_read issue-fields \
                        gh_rest_paginate_key "orgs/${OWNER}/issue-fields" issue_fields \
                        -H "X-GitHub-Api-Version: 2026-03-10"
                    jq -s 'add' <"${d}/issue-fields.pages" \
                        >"${d}/issue-fields.json" 2>/dev/null || echo 'null' >"${d}/issue-fields.json"
                ) &
            fi
            # App installs — definitive when we hold admin scope, else 'null'.
            (run_timeout "${NETWORK_TIMEOUT}" gh api "${APPS_PATH}" \
                --jq '[.installations[].app_slug]' \
                >"${d}/apps.json" 2>/dev/null || echo 'null' >"${d}/apps.json") &
            # Heuristic fallback signals for the two apps. Both reads are
            # bounded to the 100 most recent items — a heuristic that walked the
            # whole PR history would spend one request per hundred PRs for a
            # yes/no answer the newest page already gives (challenge r1).
            #
            # Deliberately NOT completeness-required like the three inventories
            # above, and the asymmetry is the point: MAX_ITEMS=100 is exactly one
            # 100-item page, so each walk returns on its first page and can never
            # reach the page ceiling — there is no truncation here to tell apart
            # from emptiness. A miss is a documented heuristic negative about the
            # newest page, never a claim that the whole history holds nothing.
            (GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_paginate_array \
                "repos/${OWNER}/${REPO}/pulls?state=all&sort=updated&direction=desc" 100 |
                jq -s 'add | map(select(.user.login | test("^renovate(\\[bot\\])?$";"i"))) | .[:1] | map({number})' \
                    >"${d}/renovate-pr.json" 2>/dev/null || echo '[]' >"${d}/renovate-pr.json") &
            (GH_REST_TIMEOUT="${NETWORK_TIMEOUT}" gh_rest_paginate_array \
                "repos/${OWNER}/${REPO}/pulls/comments?sort=updated&direction=desc" 100 |
                jq -s '[add[].user.login] | map(select(test("coderabbit";"i"))) | length' \
                    >"${d}/coderabbit.txt" 2>/dev/null || echo 0 >"${d}/coderabbit.txt") &
            (
                if out="$(run_timeout "${NETWORK_TIMEOUT}" gh api \
                    "/${PKG_NS}/${OWNER}/packages/container/${REPO}-devcontainer" 2>&1)"; then
                    echo yes >"${d}/ghcr"
                elif grep '404' <<<"${out}" >/dev/null; then
                    echo no >"${d}/ghcr"
                else
                    # e.g. token lacks read:packages — don't claim "missing".
                    echo unknown >"${d}/ghcr"
                fi
            ) &
        fi
        wait

        # ── Feature applicability, detected from local files ──
        # Match both .yml and .yaml — extension is each tool's own convention.
        has_claude_wf=0
        grep . < <(find .github/workflows -maxdepth 1 \( -name 'claude-*.yml' -o -name 'claude-*.yaml' \) 2>/dev/null) >/dev/null && has_claude_wf=1
        has_release_wf=0
        grep . < <(find .github/workflows -maxdepth 1 \( -name 'release.yml' -o -name 'release.yaml' \) 2>/dev/null) >/dev/null && has_release_wf=1
        uses_ci_app=$((has_claude_wf || has_release_wf))
        has_codeql_wf=0
        grep . < <(find .github/workflows -maxdepth 1 \( -name 'codeql.yml' -o -name 'codeql.yaml' \) 2>/dev/null) >/dev/null && has_codeql_wf=1
        has_semgrep_ci=0
        grep -rE 'task[[:space:]]+security:sast([[:space:]]|$)' .github/workflows \
            >/dev/null 2>&1 && has_semgrep_ci=1
        uses_full_scan=0
        grep -r 'FULL_SECURITY_SCAN' .github/workflows >/dev/null 2>&1 && uses_full_scan=1

        {
            if ${HAS_REMOTE}; then
                checkline info "Repository" "${NWO} (${VISIBILITY}, default: ${DEFAULT_BRANCH})"
            else
                checkline info "Repository" "no GitHub remote — local checks only"
            fi

            # ── Local & hooks ──
            subhead "Local & hooks"
            if grep -rl lefthook .git/hooks 2>/dev/null >/dev/null; then
                checkline ok "Git hooks (lefthook)"
            else
                checkline no "Git hooks (lefthook)" "task install:hooks"
            fi
            if git check-ignore -q .env 2>/dev/null; then
                checkline ok ".env gitignored"
            else
                checkline no ".env gitignored" "add .env to .gitignore"
            fi

            # ── Toolchain ──
            subhead "Toolchain"
            case "$(cat "${d}/brew" 2>/dev/null)" in
            ok) checkline ok "Brewfile deps installed" ;;
            no) checkline no "Brewfile deps installed" "task install" ;;
            unknown) checkline unknown "Brewfile deps installed" "brew not found" ;;
            *) checkline na "Brewfile deps installed" "no Brewfile" ;;
            esac

            # ── Dev environment ──
            subhead "Dev environment"
            if command -v op >/dev/null 2>&1; then
                if [ -n "$(run_timeout 3 op account list 2>/dev/null)" ]; then
                    checkline ok "1Password CLI" "account configured"
                else
                    checkline unknown "1Password CLI" "installed; no account"
                fi
            else
                checkline no "1Password CLI" "brew install 1password-cli"
            fi
            if [ -f .envrc ]; then
                if command -v direnv >/dev/null 2>&1; then
                    checkline ok "direnv (.envrc)"
                else
                    checkline no "direnv (.envrc)" "brew install direnv"
                fi
            else
                checkline na "direnv (.envrc)" "no .envrc"
            fi

            # ── Devcontainer ──
            subhead "Devcontainer"
            if [ -d .devcontainer ]; then
                if [ -f .devcontainer/devcontainer.json ]; then
                    checkline ok "Bot profile (devcontainer.json)"
                else
                    checkline no "Bot profile (devcontainer.json)"
                fi
                if [ -f .devcontainer/dev/devcontainer.json ]; then
                    checkline ok "Dev profile (dev/devcontainer.json)"
                else
                    checkline no "Dev profile (dev/devcontainer.json)"
                fi
                if [ -f .devcontainer/agent/devcontainer.json ]; then
                    checkline ok "Agent posture (agent/devcontainer.json)"
                else
                    checkline no "Agent posture (agent/devcontainer.json)"
                fi
                if [ -f .devcontainer/devcontainer.env ]; then
                    checkline ok "Secrets env seeded" "devcontainer.env"
                else
                    checkline no "Secrets env seeded" "1Password Environments mount"
                fi
                if ${HAS_REMOTE}; then
                    case "$(cat "${d}/ghcr" 2>/dev/null)" in
                    yes) checkline ok "GHCR image" "${REPO}-devcontainer" ;;
                    no) checkline no "GHCR image" "built on first merge to main" ;;
                    *) checkline unknown "GHCR image" "needs read:packages scope" ;;
                    esac
                else
                    checkline unknown "GHCR image" "no remote"
                fi
            else
                checkline na "Devcontainer" "not enabled (.devcontainer absent)"
            fi

            if ${HAS_REMOTE}; then
                # ── GitHub configuration ──
                subhead "GitHub configuration"
                if ls .github/*[Rr]uleset*.json >/dev/null 2>&1; then
                    ruleset="$(jq -r '.[].name' "${d}/rulesets.json" 2>/dev/null |
                        grep -i 'protect' | sed -n '1p' || true)"
                    if [ -n "${ruleset}" ]; then
                        checkline ok "Branch ruleset" "${ruleset}"
                    else
                        checkline no "Branch ruleset" "import the ruleset JSON in .github/"
                    fi
                else
                    checkline na "Branch ruleset" "no ruleset JSON shipped"
                fi
                if [ "$(cat "${d}/depalerts" 2>/dev/null)" = "yes" ]; then
                    checkline ok "Dependabot alerts"
                else
                    checkline no "Dependabot alerts" "Settings → Advanced Security"
                fi
                if [ "${IS_PRIVATE}" = "true" ]; then
                    if [ "${has_semgrep_ci}" = 1 ] && [ "${has_codeql_wf}" = 1 ]; then
                        checkline ok "SAST route" "Semgrep CE default; paid CodeQL opt-in supported"
                    elif [ "${has_semgrep_ci}" = 1 ]; then
                        checkline ok "SAST route" "Semgrep CE (private)"
                    else
                        checkline no "SAST route" "add Semgrep CE or licensed private CodeQL"
                    fi
                elif [ "${has_codeql_wf}" = 1 ]; then
                    checkline ok "SAST route" "CodeQL (public/free)"
                elif [ "${has_semgrep_ci}" = 1 ]; then
                    checkline ok "SAST route" "Semgrep CE"
                else
                    checkline no "SAST route" "add CodeQL or Semgrep CE"
                fi
                if [ "${IS_PRIVATE}" = "true" ]; then
                    checkline na "Private vuln reporting" "private repo"
                elif [ "$(jq -r '.enabled // false' "${d}/pvr.json")" = "true" ]; then
                    checkline ok "Private vuln reporting"
                else
                    checkline no "Private vuln reporting" "Settings → Advanced Security"
                fi
                for routing_name in CI_RUNS_ON BROWSER_RUNS_ON IMAGE_BUILD_RUNS_ON ISOLATED_RUNS_ON MULTICORE_RUNS_ON; do
                    for routing_scope in repo org; do
                        routing_state="$(cat "${d}/routing-${routing_scope}.state" 2>/dev/null || echo unknown)"
                        case "$routing_state" in
                        ok)
                            routing_display="$(jq -r --arg name "$routing_name" '[.[] | select(.name == $name)] | if length == 0 then "unset" else .[0].value end' "${d}/routing-${routing_scope}.json")"
                            if [ "$routing_scope" = repo ] && [ "$VISIBILITY" = public ]; then
                                if [ "$routing_display" = '"ubuntu-latest"' ]; then
                                    checkline ok "Actions runner routing ($routing_name)" "public override is ubuntu-latest"
                                else
                                    checkline no "Actions runner routing ($routing_name)" "public override must be exact ubuntu-latest JSON — run task setup:github"
                                fi
                            fi
                            if [ "$routing_name" = ISOLATED_RUNS_ON ] &&
                                jq -e --arg name "$routing_name" 'any(.[]; .name == $name)' "${d}/routing-${routing_scope}.json" >/dev/null &&
                                [ "$(isolated_selector_state "$routing_display")" != safe ]; then
                                if [ "$routing_scope" = org ]; then
                                    if [ "$(cat "${d}/routing-repo.state")" != ok ]; then
                                        checkline unknown "$routing_name ($routing_scope)" "unsafe or unsupported organization value; repository override unreadable, inheritance unknown"
                                    elif jq -e 'any(.[]; .name == "ISOLATED_RUNS_ON")' "${d}/routing-repo.json" >/dev/null; then
                                        checkline unknown "$routing_name ($routing_scope)" "warning: unsafe or unsupported organization value shadowed by repository override"
                                    else
                                        checkline no "$routing_name ($routing_scope)" "ISOLATED_RUNS_ON invariant violated: inherited self-hosted or unsupported selector; contact the organization's routing owner (whoever manages organization Actions variables)"
                                    fi
                                else
                                    checkline no "$routing_name ($routing_scope)" "ISOLATED_RUNS_ON invariant violated: self-hosted or unsupported selector shape; repair the repository selector"
                                fi
                            else
                                checkline info "$routing_name ($routing_scope)" "$routing_display"
                            fi
                            ;;
                        na) checkline na "$routing_name ($routing_scope)" "not an organization" ;;
                        *)
                            checkline unknown "$routing_name ($routing_scope)" "unknown — variable inventory unreadable"
                            if [ "$routing_scope" = repo ] && [ "$VISIBILITY" = public ]; then
                                checkline unknown "Actions runner routing ($routing_name)" "public override unreadable"
                            fi
                            ;;
                        esac
                    done
                done
                if [ -f renovate.json ] || [ -f .github/renovate.json ]; then
                    if grep -i 'renovate' "${d}/apps.json" 2>/dev/null >/dev/null; then
                        checkline ok "Renovate app" "installed"
                    elif [ "$(jq 'length' "${d}/renovate-pr.json" 2>/dev/null || echo 0)" -gt 0 ]; then
                        checkline ok "Renovate app" "active (PRs seen)"
                    else
                        checkline unknown "Renovate app" "config present; install unconfirmed"
                    fi
                else
                    checkline na "Renovate app" "no renovate.json"
                fi
                if [ -f .coderabbit.yaml ] || [ -f .coderabbit.yml ]; then
                    if grep -i 'coderabbit' "${d}/apps.json" 2>/dev/null >/dev/null; then
                        checkline ok "CodeRabbit app" "installed"
                    elif [ "$(cat "${d}/coderabbit.txt" 2>/dev/null || echo 0)" -gt 0 ]; then
                        checkline ok "CodeRabbit app" "active (reviews seen)"
                    else
                        checkline unknown "CodeRabbit app" "config present; install unconfirmed"
                    fi
                else
                    checkline unknown "CodeRabbit app access" \
                        "no config; confirm repo is excluded from the App installation"
                fi
                checkline unknown "GitHub Project linked" \
                    "unavailable through the REST-only GitHub API"
                if [ -f scripts/setup-github-labels.sh ]; then
                    # The expected set comes from the label-registry renderer —
                    # the same rendering `task setup:github-labels` provisions
                    # (label-registry.json + the agent families it pulls from
                    # agent-registry.json) — rather than being probed with one
                    # sentinel label: a repo seeded before the set grew (a new
                    # area:/tier: value, say) has the sentinel and is missing
                    # the rest, and a single probe would call that green.
                    # Foreman-gated families are opt-in (--foreman, passed only
                    # when the repo uses foreman — the wrapper taskfile is its
                    # render-time marker), so expect them only there or a
                    # non-foreman repo reports permanently-missing labels.
                    # The WHOLE inventory now comes from the renderer, so
                    # without node or the manifest nothing can be enumerated:
                    # report unknown rather than grading an empty want-list —
                    # or a renderer failure — as complete. The HAVE side owes
                    # the same: an empty labels.txt is only evidence of an
                    # unprovisioned repo when the read that produced it finished.
                    if ! inventory_complete labels; then
                        inventory_unknown labels "Starter labels"
                    elif ! command -v node >/dev/null 2>&1; then
                        checkline unknown "Starter labels" "node unavailable — label inventory unchecked"
                    elif [ ! -f label-registry.json ] || [ ! -f scripts/label-registry-render.mjs ]; then
                        checkline unknown "Starter labels" "label-registry.json missing — label inventory unchecked"
                    else
                        foreman_flag=""
                        [ -f taskfiles/foreman.yml ] && foreman_flag="--foreman"
                        [ -f release-please-config.json ] && foreman_flag="$foreman_flag --release-please"
                        # shellcheck disable=SC2086  # foreman_flag is one optional word
                        if ! want_labels="$(node scripts/label-registry-render.mjs labels ${foreman_flag} 2>/dev/null)"; then
                            checkline unknown "Starter labels" "label-registry render failed — run node scripts/label-registry-render.mjs labels"
                        else
                            want_labels="$(printf '%s\n' "${want_labels}" | sed -n -E 's/^([^|]+)\|.*/\1/p')"
                            have_labels="$(cat "${d}/labels.txt" 2>/dev/null || true)"
                            want_count=0
                            missing_count=0
                            while IFS= read -r want; do
                                [ -z "${want}" ] && continue
                                want_count=$((want_count + 1))
                                grep -xF "${want}" <<<"${have_labels}" >/dev/null ||
                                    missing_count=$((missing_count + 1))
                            done <<<"${want_labels}"
                            if [ -z "${have_labels}" ] || [ "${want_count}" -eq 0 ]; then
                                checkline no "Starter labels" "run task setup:github-labels"
                            elif [ "${missing_count}" -eq 0 ]; then
                                checkline ok "Starter labels" "all ${want_count} seeded"
                            else
                                checkline no "Starter labels" "${missing_count}/${want_count} missing — run task setup:github-labels"
                            fi
                        fi
                    fi
                fi
                if [ -f scripts/setup-github-issue-types.sh ]; then
                    if ! inventory_complete issue-types; then
                        inventory_unknown issue-types "Org issue types"
                    else
                        type_names="$(jq -r 'if type == "array" then (map(.name) | join(",")) else "" end' "${d}/issue-types.json" 2>/dev/null || echo "")"
                        if [ -z "${type_names}" ]; then
                            checkline unknown "Org issue types" "needs admin:org"
                        elif grep 'Research' <<<"${type_names}" >/dev/null; then
                            checkline ok "Org issue types" "Bug/Feature/Task/Research"
                        else
                            checkline no "Org issue types" "run task setup:github-issue-types"
                        fi
                    fi
                fi
                if [ -f scripts/setup-github-issue-fields.sh ]; then
                    if ! inventory_complete issue-fields; then
                        inventory_unknown issue-fields "Org issue fields"
                    else
                        # One `name<TAB>data_type<TAB>options` per line, not a joined
                        # string; options are the single-select's option names in
                        # display order, joined with the ASCII unit separator (empty
                        # for any other type). Every name is stripped of control
                        # characters first, so no name — an owner may type
                        # anything, a comma included — can hold a column, line, or
                        # option boundary: one option named "minimal,low,medium"
                        # is one option, not three.
                        field_rows="$(jq -r '(if type == "object" then (.issue_fields // []) elif type == "array" then . else [] end) | .[] | "\(.name | tostring | gsub("[\u0001-\u001f]"; " "))\t\(.data_type // "")\t\([ (if (.options | type) == "array" then .options else [] end) | sort_by(.priority // 0)[] | .name | tostring | gsub("[\u0001-\u001f]"; " ") ] | join("\u001f"))"' "${d}/issue-fields.json" 2>/dev/null || echo "")"
                        unit_sep="$(printf '\037')"
                        # The want-list: `name:data_type:options`, one per line, so a
                        # name may carry spaces. Each field must be present AND of
                        # the right type (GitHub cannot change a field's data type
                        # in place, so an org that owns a wrong-typed `Impact` can
                        # never get it created — reporting it done would hide
                        # exactly what the setup script warns about) AND carry every
                        # wanted option; options an owner added on top are fine.
                        # Priority is deliberately NOT wanted: it is GitHub's
                        # built-in human priority, left as shipped. The retired
                        # Agent, Domain, Layer, and Tier fields are NOT wanted
                        # either: the setup script creates none of them, so
                        # requiring one would report a permanent false failure on
                        # every fresh org (#662, #875, ADR 2026-10-01). The four
                        # Model fields (the implementer record, #1517) are wanted by
                        # name and type only: their options come from
                        # agent-registry.json, which the setup script validates and
                        # appends from on every run. The rows must stay equal to
                        # what setup-github-issue-fields.sh provisions; its test
                        # compares the two.
                        want_fields="Product:text:
Impact:single_select:minimal,low,medium,high,massive
Risk:single_select:trivial,low,medium,high,critical
Complexity:single_select:xs,s,m,l,xl
Priority (AI):single_select:p0,p1,p2,p3,p4
Effort:single_select:1,2,3,5,8,13,20
Model family:single_select:
Model:single_select:
Model version:single_select:
Model effort:single_select:"
                        missing_fields=""
                        wrong_fields=""
                        short_fields=""
                        untyped_fields=""
                        while IFS= read -r want; do
                            [ -n "${want}" ] || continue
                            wname="${want%%:*}"
                            wrest="${want#*:}"
                            wtype="${wrest%%:*}"
                            wopts="${wrest#*:}"
                            frow="$(awk -F'\t' -v n="${wname}" '$1 == n { print; exit }' <<<"${field_rows}")"
                            htype="$(cut -f2 <<<"${frow}")"
                            hopts="$(cut -f3 <<<"${frow}")"
                            if [ -z "${frow}" ]; then
                                missing_fields="${missing_fields}${missing_fields:+, }${wname}"
                            elif [ -z "${htype}" ]; then
                                # Named but untyped: a changed or malformed preview
                                # response, not evidence the type is right.
                                untyped_fields="${untyped_fields}${untyped_fields:+, }${wname}"
                            elif [ "${htype}" != "${wtype}" ]; then
                                wrong_fields="${wrong_fields}${wrong_fields:+, }${wname} is ${htype}"
                            elif [ -n "${wopts}" ]; then
                                lacking=""
                                while IFS= read -r wopt; do
                                    case "${unit_sep}${hopts}${unit_sep}" in
                                    *"${unit_sep}${wopt}${unit_sep}"*) ;;
                                    *) lacking="${lacking}${lacking:+, }${wopt}" ;;
                                    esac
                                done < <(tr ',' '\n' <<<"${wopts}")
                                [ -z "${lacking}" ] ||
                                    short_fields="${short_fields}${short_fields:+; }${wname} lacks ${lacking}"
                            fi
                        done <<<"${want_fields}"
                        if [ -z "${field_rows}" ]; then
                            checkline unknown "Org issue fields" "needs admin:org (public preview)"
                        elif [ -n "${wrong_fields}" ]; then
                            checkline no "Org issue fields" "wrong type: ${wrong_fields} — rename/delete, then re-run task setup:github-issue-fields"
                        elif [ -n "${missing_fields}" ] || [ -n "${short_fields}" ]; then
                            field_gaps=""
                            [ -z "${missing_fields}" ] || field_gaps="missing ${missing_fields}"
                            [ -z "${short_fields}" ] || field_gaps="${field_gaps}${field_gaps:+; }${short_fields}"
                            checkline no "Org issue fields" "${field_gaps} — run task setup:github-issue-fields"
                        elif [ -n "${untyped_fields}" ]; then
                            checkline unknown "Org issue fields" "type unreadable for ${untyped_fields} — inventory unchecked"
                        else
                            checkline ok "Org issue fields" "Product, Impact, Risk, Complexity, Priority (AI), Effort, Model family, Model, Model version, Model effort"
                        fi
                    fi
                fi
                if [ "${has_release_wf}" = 1 ]; then
                    # Three outcomes, never two: a release exists, the read
                    # succeeded and found none, or the read failed. Only the
                    # middle one may recommend `task release:init`; a failed
                    # read states no absence and prescribes no remedy (the
                    # Projects line above is the same shape). A missing state
                    # file reads as failed — the read never ran.
                    if [ "$(cat "${d}/release.state" 2>/dev/null || echo failed)" != ok ]; then
                        checkline unknown "Release published" \
                            "unavailable — latest release read failed"
                    elif rel="$(jq -r '.[0].tag_name // empty' "${d}/release.json" 2>/dev/null)" &&
                        [ -n "${rel}" ]; then
                        checkline ok "Release published" "${rel}"
                    else
                        checkline no "Release published" "task release:init"
                    fi
                else
                    checkline na "Release published" "no release workflow"
                fi

                # ── Secrets & variables (names only; values never read) ──
                subhead "Secrets & variables"
                if [ "${has_claude_wf}" = 1 ]; then
                    if has_cred "${d}/secrets.json" "CLAUDE_CODE_OAUTH_TOKEN"; then
                        checkline ok "CLAUDE_CODE_OAUTH_TOKEN"
                    else
                        checkline no "CLAUDE_CODE_OAUTH_TOKEN" "gh secret set"
                    fi
                else
                    checkline na "CLAUDE_CODE_OAUTH_TOKEN" "no claude-* workflows"
                fi
                if [ "${uses_ci_app}" = 1 ]; then
                    if has_cred "${d}/vars.json" "CI_APP_CLIENT_ID"; then
                        checkline ok "CI_APP_CLIENT_ID (variable)"
                    else
                        checkline no "CI_APP_CLIENT_ID (variable)" "gh variable set"
                    fi
                    if has_cred "${d}/secrets.json" "CI_APP_PRIVATE_KEY"; then
                        checkline ok "CI_APP_PRIVATE_KEY (secret)"
                    else
                        checkline no "CI_APP_PRIVATE_KEY (secret)" "gh secret set"
                    fi
                else
                    checkline na "CI App credentials" "not used by this repo"
                fi
                if [ "${uses_full_scan}" = 1 ]; then
                    if [ "${IS_PRIVATE}" != "true" ]; then
                        checkline na "Paid CodeQL opt-in" "CodeQL is public/free"
                    elif has_cred "${d}/vars.json" "FULL_SECURITY_SCAN"; then
                        checkline unknown "Paid CodeQL opt-in" "variable present; verify =true + entitlement"
                    else
                        checkline na "Paid CodeQL opt-in" "Semgrep CE free default"
                    fi
                else
                    checkline na "Paid CodeQL opt-in" "not supported by this profile"
                fi
            fi

            # ── Code health ──
            subhead "Code health"
            todo_count="$(git grep -I -h 'TODO:' 2>/dev/null | wc -l | tr -d ' ' || true)"
            checkline info "TODO: markers" "${todo_count:-0} remaining"

            # Summary — MUST stay in this { } group so the counters are in scope
            # (the surrounding pipe to section_box runs a subshell).
            #
            # Fold in the local-credentials group first. It tallied in a
            # different subshell, so its counts arrive through a file rather than
            # through these variables. Anything other than four plain integers —
            # absent, truncated, unreadable — means "no counts to add", which
            # leaves the summary reading exactly as it did before this existed
            # rather than corrupting it with a partial read.
            cred_ok=0
            cred_no=0
            cred_unknown=0
            cred_na=0
            read -r cred_ok cred_no cred_unknown cred_na \
                <"${TMPDIR_STATUS}/cred-counts" 2>/dev/null || true
            for cred_n in "${cred_ok}" "${cred_no}" "${cred_unknown}" "${cred_na}"; do
                case "${cred_n}" in
                "" | *[!0-9]*)
                    cred_ok=0
                    cred_no=0
                    cred_unknown=0
                    cred_na=0
                    break
                    ;;
                esac
            done
            SETUP_OK=$((SETUP_OK + cred_ok))
            SETUP_NO=$((SETUP_NO + cred_no))
            SETUP_UNKNOWN=$((SETUP_UNKNOWN + cred_unknown))
            SETUP_NA=$((SETUP_NA + cred_na))

            echo ""
            setup_total=$((SETUP_OK + SETUP_NO + SETUP_UNKNOWN))
            setup_pct=0
            [ "${setup_total}" -gt 0 ] && setup_pct=$((SETUP_OK * 100 / setup_total))
            printf '  %s  %s  %s\n' "$(bar "${setup_pct}")" \
                "$(c '1' "${setup_pct}%")" "$(c '2' "(${SETUP_OK}/${setup_total})")"
            kv "Summary" "$(c '32' "${SETUP_OK} ok") · $(c '31' "${SETUP_NO} missing") · $(c '33' "${SETUP_UNKNOWN} unknown") · ${SETUP_NA} n/a"
        } | section_box
    fi
fi
