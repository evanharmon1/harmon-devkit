#!/usr/bin/env bash
# guarded-update.sh — update mode's guarded procedure as a runnable asset.
#
# harmon-devkit#420 moves the guarded update out of fenced Markdown, one step
# per PR. `prepare` and `discover` came first (#2041), `rehearse` second
# (#2042), `present` and `apply` third (#2043), and `reconcile`, `promote` and
# `rollback` last (#2044). The operator decisions between them — the §3
# conflict reconciliation and the choice to abandon an interrupted apply — and
# the post-update audits stay in references/mode-update-execution.md.
# The commands, guards, messages, state files and their order are the ones
# those references carried — moved, not redesigned.
#
# Run from the root of the repository being updated:
#
#   HARMON_INIT_REF=<release tag> assets/guarded-update.sh prepare
#   assets/guarded-update.sh discover
#   assets/guarded-update.sh rehearse
#   assets/guarded-update.sh present       # then, after human approval: present --confirm
#   assets/guarded-update.sh apply --pretend
#   assets/guarded-update.sh apply
#   assets/guarded-update.sh reconcile
#   assets/guarded-update.sh promote       # after the §3 conflict reconciliation
#   assets/guarded-update.sh rollback      # recovery only, never inferred
#   . assets/guarded-update.sh load        # bash: load into the current shell
#
# prepare   freezes the canonical source, the recorded baseline and the target
#           commit, creates the read-only offline template snapshot and the
#           guarded state directory, and prints the drift worklist. Inputs come
#           from the environment: HARMON_INIT_REF (required) and, only for a
#           legacy tag-valued _commit, ACCEPT_LEGACY_BASELINE=true — an explicit
#           maintainer recovery decision that is never defaulted.
# discover  converges the active target questions and seeds or validates the
#           reviewed answer map. It stops while any __REVIEW_REQUIRED__ value
#           stands; review the file, then rerun it. On a first run with no
#           reviewed data it starts from .copier-answers.yml, and an exported
#           USE_CODEQL / CODEQL_LANGUAGES / USE_FOREMAN / USE_CODEX_REVIEW /
#           USE_CODEX_CLOUD_REVIEW / USE_SKILLS_SYNC / USE_CODERABBIT overrides
#           the recorded answer exactly as a shell variable did in the Markdown.
# rehearse  run after discover converges: snapshots the ignored managed paths,
#           renders the baseline, runs the guarded update with --skip-tasks
#           against a scratch clone, and classifies what Copier did into
#           nonadoption-report.tsv, then freezes the ignored-path backup and
#           writes ignored-snapshot-ready. Over a state directory that already
#           holds that marker it does nothing. A failed scratch apply names the
#           scratch it leaves behind; a target declaring _migrations is not
#           rehearsed and its rows read unknown-until-apply. It refuses to start
#           unless discover converged and the reviewed data holds no
#           __REVIEW_REQUIRED__ value.
# present   run after discover converges, under the same guard as rehearse:
#           freezes the reviewed data's object ID (refusing once it changed
#           after an earlier present), extracts the target copier.yml and prints
#           the complete confirmation table through confirm-answers.sh. It
#           records nothing else. `present --confirm` passes --confirm to that
#           same call, recording the confirmation; only the operator runs it,
#           after a human approved the printed set — never an agent on its own
#           behalf, and never a parallel worker.
# apply     with --pretend, runs confirm-answers.sh --check and then the
#           guarded `copier update --pretend`. Without it, rechecks every
#           frozen binding and the ignored-path backup, refuses a run whose
#           apply-phase exists, runs --check, writes the applying phase
#           atomically, runs the real trusted `copier update` (the template's
#           _tasks included) and writes applied on a normal return. A failed
#           Copier run leaves applying in place and the run is never retried.
# reconcile run straight after apply, before §3 touches the tree: resolves every
#           rehearsed row against the real apply (non-zero on any
#           disagreement), writes the nonadoption-reconciled verdict, then
#           rechecks start-checkout and copies the report and verdict
#           atomically under this branch's key in the git directory
#           (guarded-update-nonadoption/<branch>, guarded-update-reconciled/
#           <branch>). A detached HEAD refuses.
# promote   rechecks every binding, requires the applied phase (applying is
#           never promotable), no unresolved conflict, the validated target
#           commit and every reviewed value, then replaces _src_path and
#           _commit together through a temporary file preserved on failure,
#           stages the answers and removes the guarded state.
# rollback  opt-in and destructive: rechecks the binding before touching the
#           tree, prints the four previews and refuses unless
#           APPROVE_GUARDED_ROLLBACK is exactly true. The operator sets it on a
#           second run, after the maintainer approved discarding every worktree
#           change since preparation; it is never inferred from a failed
#           validation. Restores start-head and the ignored-path backup,
#           removes Copier-created ignored paths, verifies, and removes the
#           guarded state.
# load     (sourced) defines run_guarded_copier and guarded_checkout_id and
#           restores the frozen values from the state directory (default
#           .copier-guarded-update): GUARDED_STATE, HARMON_INIT_SOURCE,
#           HARMON_INIT_COMMIT, RECORDED_COMMIT, GUARDED_TEMPLATE,
#           GUARDED_COPIER_CACHE, ORIGINAL_DATA, REVIEWED_DATA, the reviewed
#           capability answers once discover has written them, and
#           TARGET_DISCOVERY only while the latest discover run converged
#           (otherwise it leaves it unset). It is the one way the
#           Markdown audits after the update, and recovery after an
#           interruption, get those values back.
#
# Each subcommand is its own process, so it reloads what it needs from the
# guarded state directory instead of inheriting shell variables. Like the
# Markdown it replaces, it runs under errexit and nounset and deliberately not
# under pipefail (references/mode-update-basics.md, "How to run the snippets").

GUARDED_UPDATE_SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

guarded_checkout_id() {
    if GUARDED_BRANCH="$(git symbolic-ref --quiet --short HEAD)"; then
        printf 'branch:%s\n' "$GUARDED_BRANCH"
    else
        printf '%s\n' detached
    fi
}

run_guarded_copier() {
    env \
        "COPIER_CACHE_DIR=$GUARDED_COPIER_CACHE" \
        GIT_CONFIG_COUNT=2 \
        "GIT_CONFIG_KEY_0=url.$GUARDED_TEMPLATE.insteadOf" \
        "GIT_CONFIG_VALUE_0=$HARMON_INIT_SOURCE.git" \
        "GIT_CONFIG_KEY_1=url.$GUARDED_TEMPLATE.insteadOf" \
        "GIT_CONFIG_VALUE_1=$HARMON_INIT_SOURCE" \
        copier "$@"
}

# Snapshot the reviewed data before checking it; Copier reads this same file.
# The private snapshot does not defend against a process owned by this user
# that deliberately targets it. Cleanup runs on normal exit and signals.
guarded_snapshot_data() {
    GUARDED_SNAPSHOT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/guarded-answers.XXXXXXXX")" || return 1
    trap 'rm -rf -- "$GUARDED_SNAPSHOT_DIR"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    chmod 700 "$GUARDED_SNAPSHOT_DIR" || return 1
    cp -- "$1" "$GUARDED_SNAPSHOT_DIR/data.yml" || return 1
    chmod 400 "$GUARDED_SNAPSHOT_DIR/data.yml" || return 1
    GUARDED_SNAPSHOT_DATA="$GUARDED_SNAPSHOT_DIR/data.yml"
}

guarded_copy() {
    [ "$#" -eq 7 ] || {
        guarded_update_usage
        return 2
    }
    local copy_mode="$1" copy_source="$2" copy_destination="$3" copy_data="$4"
    local copy_recorded="$5" copy_commit="$6" copy_state="$7"
    case "$copy_mode" in adopt | new-repo) ;; *)
        guarded_update_usage
        return 2
        ;;
    esac
    if [ -f "$copy_destination/.copier-answers.yml" ]; then
        [ "$copy_recorded" != none ] && [ "$copy_recorded" -ef "$copy_destination/.copier-answers.yml" ] || {
            echo "recorded answers must name the destination answers file" >&2
            return 1
        }
    elif [ "$copy_recorded" != none ]; then
        echo "destination has no recorded answers file" >&2
        return 1
    fi
    guarded_snapshot_data "$copy_data" || return 1
    "$GUARDED_UPDATE_SKILL_DIR"/assets/confirm-answers.sh --check \
        --data-file "$GUARDED_SNAPSHOT_DATA" --recorded "$copy_recorded" \
        --template-commit "$copy_commit" --state-dir "$copy_state" || return 1
    if [ "$copy_mode" = adopt ]; then
        copier copy --trust "$copy_source" "$copy_destination" \
            --vcs-ref="$copy_commit" --defaults --overwrite --data-file "$GUARDED_SNAPSHOT_DATA"
    else
        copier copy "$copy_source" "$copy_destination" \
            --trust --vcs-ref="$copy_commit" --defaults --data-file "$GUARDED_SNAPSHOT_DATA"
    fi
}

# Restore the values prepare froze. Every subcommand after prepare starts here.
guarded_update_load_frozen() {
    GUARDED_STATE="${1:-.copier-guarded-update}"
    HARMON_INIT_SOURCE=https://github.com/evanharmon1/harmon-init
    for GUARDED_RECORD in target-commit recorded-commit template-path cache-path; do
        test -s "$GUARDED_STATE/$GUARDED_RECORD" ||
            {
                echo "$GUARDED_STATE/$GUARDED_RECORD is missing; run prepare first or recover the guarded run" >&2
                return 1
            }
    done
    HARMON_INIT_COMMIT="$(cat "$GUARDED_STATE/target-commit")" &&
        RECORDED_COMMIT="$(cat "$GUARDED_STATE/recorded-commit")" &&
        GUARDED_TEMPLATE="$(cat "$GUARDED_STATE/template-path")" &&
        GUARDED_COPIER_CACHE="$(cat "$GUARDED_STATE/cache-path")" ||
        {
            echo "failed to read guarded update state" >&2
            return 1
        }
}

# The documented loader: frozen values, data paths, and — once discover has
# written them — the reviewed answers and the converged target render.
guarded_update_load() {
    guarded_update_load_frozen "$@" || return 1
    ORIGINAL_DATA="$GUARDED_STATE/original-data.yml"
    if test -e "$GUARDED_STATE/reviewed-data.yml"; then
        # On recovery, load the complete map instead of recomputing defaults.
        REVIEWED_DATA="$GUARDED_STATE/reviewed-data.yml"
        USE_FOREMAN="$(yq -r '.use_foreman' "$REVIEWED_DATA")"
        USE_CODEX_REVIEW="$(yq -r '.use_codex_review' "$REVIEWED_DATA")"
        USE_CODEX_CLOUD_REVIEW="$(
            yq -r '.use_codex_cloud_review // false' "$REVIEWED_DATA"
        )"
        USE_SKILLS_SYNC="$(yq -r '.use_skills_sync' "$REVIEWED_DATA")"
        SKILL_CATEGORIES="$(
            yq -o=json -I=0 '.skill_categories // []' "$REVIEWED_DATA"
        )"
        USE_CODERABBIT="$(yq -r '.use_coderabbit' "$REVIEWED_DATA")"
        USE_CODEQL="$(yq -r '.use_codeql' "$REVIEWED_DATA")"
        CODEQL_LANGUAGES="$(
            yq -o=json -I=0 '.codeql_languages' "$REVIEWED_DATA"
        )"
    fi
    if test -s "$GUARDED_STATE/target-discovery-path"; then
        TARGET_DISCOVERY="$(cat "$GUARDED_STATE/target-discovery-path")" ||
            {
                echo "failed to read the converged target render path" >&2
                return 1
            }
    else
        unset TARGET_DISCOVERY
    fi
    REVIEWED_DATA="$GUARDED_STATE/reviewed-data.yml"
}

guarded_update_prepare() {
    : "${HARMON_INIT_REF:?set to the deliberately selected latest harmon-init release tag}"
    HARMON_INIT_SOURCE=https://github.com/evanharmon1/harmon-init
    RECORDED_SOURCE="$(yq -r '._src_path // ""' .copier-answers.yml)"
    RECORDED_REF="$(yq -r '._commit // ""' .copier-answers.yml)"
    case "$RECORDED_SOURCE" in
    "$HARMON_INIT_SOURCE" | "$HARMON_INIT_SOURCE.git") ;;
    *)
        echo "_src_path must be the canonical harmon-init URL before update" >&2
        exit 1
        ;;
    esac
    git -C ~/git/harmon-init fetch "$HARMON_INIT_SOURCE" \
        '+refs/heads/main:refs/remotes/origin/main' --tags ||
        {
            echo "failed to refresh harmon-init from origin" >&2
            exit 1
        }
    test -n "$RECORDED_REF" ||
        {
            echo "_commit must name the recorded harmon-init baseline" >&2
            exit 1
        }
    if printf '%s\n' "$RECORDED_REF" | grep -Eq '^[0-9a-fA-F]{40}$'; then # shell-robustness: ok — this asset runs under errexit without pipefail, like the Markdown it replaces
        RECORDED_COMMIT="$(git -C ~/git/harmon-init rev-parse "$RECORDED_REF^{commit}")"
    else
        # Legacy Copier answers normally contain `git describe` output (usually a
        # release tag), which is not immutable evidence of the commit originally used.
        # An agent must not accept the current mapping silently.
        : "${ACCEPT_LEGACY_BASELINE:?obtain maintainer approval for the legacy baseline recovery}"
        test "$ACCEPT_LEGACY_BASELINE" = true ||
            {
                echo "ACCEPT_LEGACY_BASELINE must be exactly true" >&2
                exit 1
            }
        # This branch needs authenticated `gh` — `gh api` requires a credential even
        # for a public repository. Probe it separately so a missing/unauthenticated
        # CLI is not misreported as a tag/release problem.
        command -v gh >/dev/null 2>&1 ||
            {
                echo "legacy baseline recovery requires the gh CLI on PATH" >&2
                exit 1
            }
        gh auth status >/dev/null 2>&1 ||
            {
                echo "legacy baseline recovery requires authenticated gh; run gh auth login" >&2
                exit 1
            }
        RELEASE_ERR="$(mktemp -t harmon-init-release-err-XXXXXX)" ||
            {
                echo "failed to allocate the release probe buffer" >&2
                exit 1
            }
        if RELEASE_TARGET="$(
            gh api "repos/evanharmon1/harmon-init/releases/tags/$RECORDED_REF" \
                --jq '.target_commitish' 2>"$RELEASE_ERR"
        )"; then
            rm -f "$RELEASE_ERR"
        elif grep -q 'HTTP 404' "$RELEASE_ERR"; then
            rm -f "$RELEASE_ERR"
            echo "recorded tag has no matching GitHub release" >&2
            exit 1
        else
            echo "cannot read the GitHub release record for $RECORDED_REF:" >&2
            cat "$RELEASE_ERR" >&2
            rm -f "$RELEASE_ERR"
            exit 1
        fi
        RECORDED_COMMIT="$(git -C ~/git/harmon-init rev-parse "$RECORDED_REF^{commit}")"
        case "$RELEASE_TARGET" in
        "$RECORDED_COMMIT") ;;
        main)
            git -C ~/git/harmon-init merge-base --is-ancestor \
                "$RECORDED_COMMIT" origin/main ||
                {
                    echo "recorded tag is not on the release target branch" >&2
                    exit 1
                }
            ;;
        *)
            echo "GitHub release target must be the recorded commit or main" >&2
            exit 1
            ;;
        esac
    fi
    git -C ~/git/harmon-init merge-base --is-ancestor "$RECORDED_COMMIT" origin/main ||
        {
            echo "recorded _commit must resolve to a commit on origin/main" >&2
            exit 1
        }
    V3_TAG_OBJECT="$(
        git -C ~/git/harmon-init ls-remote --exit-code "$HARMON_INIT_SOURCE" \
            "refs/tags/v3.0.0" |
            awk 'NR == 1 { print $1 }'
    )" ||
        {
            echo "cannot verify the v3 migration boundary on origin" >&2
            exit 1
        }
    test -n "$V3_TAG_OBJECT" &&
        test "$(git -C ~/git/harmon-init rev-parse refs/tags/v3.0.0)" = \
            "$V3_TAG_OBJECT" ||
        {
            echo "local v3.0.0 tag does not match origin" >&2
            exit 1
        }
    V3_BASELINE_COMMIT="$(git -C ~/git/harmon-init rev-parse "v3.0.0^{commit}")"
    git -C ~/git/harmon-init merge-base --is-ancestor \
        "$V3_BASELINE_COMMIT" "$RECORDED_COMMIT" ||
        {
            echo "recorded baseline predates v3; use mode-adopt-existing.md" >&2
            exit 1
        }
    REMOTE_TAG_OBJECT="$(
        git -C ~/git/harmon-init ls-remote --exit-code "$HARMON_INIT_SOURCE" \
            "refs/tags/$HARMON_INIT_REF" |
            awk 'NR == 1 { print $1 }'
    )" ||
        {
            echo "HARMON_INIT_REF is not a tag published by origin" >&2
            exit 1
        }
    test -n "$REMOTE_TAG_OBJECT" &&
        test "$(git -C ~/git/harmon-init rev-parse "refs/tags/$HARMON_INIT_REF")" = "$REMOTE_TAG_OBJECT" &&
        git -C ~/git/harmon-init merge-base --is-ancestor "$HARMON_INIT_REF^{commit}" origin/main ||
        {
            echo "HARMON_INIT_REF must exactly match a release tag on origin/main" >&2
            exit 1
        }
    HARMON_INIT_COMMIT="$(git -C ~/git/harmon-init rev-parse "$HARMON_INIT_REF^{commit}")"
    # Check the skills pin against the verified target before any Copier run.
    # A missing manifest is normal for first adoption or when skills sync is off.
    if PIN_CHECK="$("$GUARDED_UPDATE_SKILL_DIR"/assets/check-pin-minimum.sh \
        ~/git/harmon-init "$HARMON_INIT_COMMIT" .skills-sync.yaml)"; then
        PIN_STATUS=0
    else
        PIN_STATUS=$?
    fi
    case "$PIN_STATUS" in
    0) echo "$PIN_CHECK" ;;
    1)
        echo "$PIN_CHECK" >&2
        echo "Set source.ref to the reported minimum, run task sync:skills in the same PR, and rerun this check before Copier." >&2
        exit 1
        ;;
    2)
        PIN_REASON="${PIN_CHECK#*\"reason\":\"}"
        if [ "$PIN_REASON" = "$PIN_CHECK" ]; then PIN_REASON=unspecified; else
            PIN_REASON="${PIN_REASON%%\"*}"
            PIN_REASON="${PIN_REASON:-unspecified}"
        fi
        echo "skills pin compatibility unknown: $PIN_REASON"
        ;;
    *)
        echo "Skills pin minimum check failed (exit $PIN_STATUS); stop before Copier." >&2
        exit 1
        ;;
    esac
    git -C ~/git/harmon-init merge-base --is-ancestor \
        "$RECORDED_COMMIT" "$HARMON_INIT_COMMIT" ||
        {
            echo "target release must descend from the recorded baseline" >&2
            exit 1
        }
    git -C ~/git/harmon-init show "$HARMON_INIT_COMMIT":copier.yml |
        grep -q '^use_coderabbit:' || # shell-robustness: ok — this asset runs under errexit without pipefail, like the Markdown it replaces
        {
            echo "latest harmon-init release does not support the CodeRabbit choice" >&2
            exit 1
        }
    git -C ~/git/harmon-init show "$HARMON_INIT_COMMIT":copier.yml |
        grep -q '^use_codex_cloud_review:' || # shell-robustness: ok — this asset runs under errexit without pipefail, like the Markdown it replaces
        {
            echo "latest harmon-init release does not support the Codex cloud review choice" >&2
            exit 1
        }
    git -C ~/git/harmon-init diff \
        "$RECORDED_COMMIT".."$HARMON_INIT_COMMIT" -- copier.yml
    GUARDED_TEMPLATE="$(mktemp -d -t harmon-init-guarded-XXXXXX)"
    GUARDED_COPIER_CACHE="$(mktemp -d -t copier-guarded-cache-XXXXXX)"
    git clone --no-checkout "$HARMON_INIT_SOURCE" "$GUARDED_TEMPLATE" ||
        {
            echo "failed to snapshot harmon-init from the canonical remote" >&2
            exit 1
        }
    git -C "$GUARDED_TEMPLATE" remote remove origin
    test "$(git -C "$GUARDED_TEMPLATE" rev-parse "$RECORDED_COMMIT^{commit}")" = \
        "$RECORDED_COMMIT" &&
        test "$(git -C "$GUARDED_TEMPLATE" rev-parse "$HARMON_INIT_COMMIT^{commit}")" = \
            "$HARMON_INIT_COMMIT" ||
        {
            echo "guarded template does not contain the validated commits" >&2
            exit 1
        }
    test "$(git -C "$GUARDED_TEMPLATE" rev-parse "$HARMON_INIT_REF^{commit}")" = \
        "$HARMON_INIT_COMMIT" ||
        {
            echo "guarded target tag mapping changed during snapshot creation" >&2
            exit 1
        }
    if ! printf '%s\n' "$RECORDED_REF" | grep -Eq '^[0-9a-fA-F]{40}$'; then # shell-robustness: ok — this asset runs under errexit without pipefail, like the Markdown it replaces
        test "$(git -C "$GUARDED_TEMPLATE" rev-parse "$RECORDED_REF^{commit}")" = \
            "$RECORDED_COMMIT" ||
            {
                echo "guarded baseline tag mapping changed during snapshot creation" >&2
                exit 1
            }
    fi
    for GUARDED_COMMIT in "$RECORDED_COMMIT" "$HARMON_INIT_COMMIT"; do
        if git -C "$GUARDED_TEMPLATE" cat-file -e \
            "$GUARDED_COMMIT:.gitmodules" 2>/dev/null; then
            echo "guarded updates do not support template commits with submodules" >&2
            exit 1
        fi
    done
    chmod -R a-w "$GUARDED_TEMPLATE"
    GUARDED_STATE=.copier-guarded-update
    GIT_EXCLUDE="$(git rev-parse --path-format=absolute --git-path info/exclude)"
    grep -qxF "/$GUARDED_STATE/" "$GIT_EXCLUDE" ||
        printf '%s\n' "/$GUARDED_STATE/" >>"$GIT_EXCLUDE" ||
        {
            echo "failed to ignore guarded update state" >&2
            exit 1
        }
    mkdir "$GUARDED_STATE" ||
        {
            echo "$GUARDED_STATE already exists; recover or remove it before retrying" >&2
            exit 1
        }
    git rev-parse HEAD >"$GUARDED_STATE/start-head" &&
        guarded_checkout_id >"$GUARDED_STATE/start-checkout" &&
        git hash-object .copier-answers.yml >"$GUARDED_STATE/canonical-answers-oid" &&
        printf '%s\n' "$HARMON_INIT_COMMIT" >"$GUARDED_STATE/target-commit" &&
        printf '%s\n' "$RECORDED_COMMIT" >"$GUARDED_STATE/recorded-commit" &&
        printf '%s\n' "$GUARDED_TEMPLATE" >"$GUARDED_STATE/template-path" &&
        printf '%s\n' "$GUARDED_COPIER_CACHE" >"$GUARDED_STATE/cache-path" &&
        cp .copier-answers.yml "$GUARDED_STATE/original-answers.yml" ||
        {
            echo "failed to initialize guarded update state" >&2
            exit 1
        }
    git -C "$GUARDED_TEMPLATE" show "$RECORDED_COMMIT":copier.yml |
        yq -r 'keys | .[] | select(test("^_") | not)' |
        LC_ALL=C sort -u >"$GUARDED_STATE/baseline-questions" &&
        {
            git -C "$GUARDED_TEMPLATE" show "$HARMON_INIT_COMMIT":copier.yml |
                yq -r 'keys | .[] | select(test("^_") | not)' |
                LC_ALL=C sort -u >"$GUARDED_STATE/target-questions"
        } &&
        LC_ALL=C comm -13 \
            "$GUARDED_STATE/baseline-questions" \
            "$GUARDED_STATE/target-questions" \
            >"$GUARDED_STATE/new-question-candidates" ||
        {
            echo "failed to derive new question candidates" >&2
            exit 1
        }
    test -z "$(git status --porcelain)" ||
        {
            echo "guarded preparation must leave the worktree clean" >&2
            exit 1
        }
    HARMON_INIT="$GUARDED_TEMPLATE" \
        HARMON_INIT_RECORDED_COMMIT="$RECORDED_COMMIT" \
        "$GUARDED_UPDATE_SKILL_DIR"/assets/diff-template.sh .
    # add --show to print the full per-file diff
    run_guarded_copier check-update --output-format json .
}

# Evaluate any floor `when` keys absent from $TARGET_DISCOVERY/.copier-answers.yml
# (computed `when: false` answers or skipped questions with defaults) through a
# throwaway task-free Copier copy of the frozen target copier.yml.
guarded_update_probe_when_answers() { # guarded_update_probe_when_answers <copier-yml> <keys-json> <out-json>
    local target_copier="$1" keys_json="$2" out_json="$3"
    local probe_src probe_dst probe_copier v_start v_end suffix expr_parts
    probe_src="$(mktemp -d -t copier-when-probe-src-XXXXXX)" || return 1
    probe_dst="$(mktemp -d -t copier-when-probe-dst-XXXXXX)" || {
        rm -rf "$probe_src"
        return 1
    }
    probe_copier="$probe_src/copier.yml"
    if ! cp "$target_copier" "$probe_copier" ||
        ! yq -i 'del(._tasks, ._migrations, ._skip_if_exists, ._exclude, ._answers_file, ._message_before_copy, ._message_after_copy, ._message_before_update, ._message_after_update) | ._subdirectory = "t"' "$probe_copier"; then
        rm -rf "$probe_src" "$probe_dst"
        return 1
    fi
    v_start="$(yq -r '._envops.variable_start_string // "{{"' "$probe_copier")"
    v_end="$(yq -r '._envops.variable_end_string // "}}"' "$probe_copier")"
    suffix="$(yq -r '._templates_suffix // ".jinja"' "$probe_copier")"
    mkdir -p "$probe_src/t" || {
        rm -rf "$probe_src" "$probe_dst"
        return 1
    }
    expr_parts="$(
        KEYS_JSON="$keys_json" node --input-type=module - "$probe_copier" <<'NODE'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'

const [copierPath] = process.argv.slice(2)
const keys = JSON.parse(process.env.KEYS_JSON)
const yqRes = spawnSync('yq', ['-o=json', '-I=0', '.', copierPath], { encoding: 'utf8' })
if (yqRes.status !== 0) {
  console.error(yqRes.stderr || 'failed to parse target copier.yml')
  process.exit(1)
}
const cfg = JSON.parse(yqRes.stdout)
const missing = keys.filter((k) => !Object.prototype.hasOwnProperty.call(cfg, k) || k.startsWith('_'))
if (missing.length > 0) {
  console.error(`toolchain-floors: when key(s) absent from target copier.yml: ${missing.join(', ')}`)
  process.exit(1)
}
const pairs = keys.map((k) => `${JSON.stringify(k)}: (${k} if (${k} is defined) else false)`)
console.log(`{${pairs.join(', ')}} | tojson`)
NODE
    )" || {
        rm -rf "$probe_src" "$probe_dst"
        return 1
    }
    printf '%s %s %s\n' "$v_start" "$expr_parts" "$v_end" >"$probe_src/t/when.json${suffix}" || {
        rm -rf "$probe_src" "$probe_dst"
        return 1
    }
    if ! run_guarded_copier copy --trust --defaults --skip-tasks \
        --data-file="$DISCOVERY_DATA" \
        "$probe_src" "$probe_dst" >/dev/null 2>&1 ||
        ! test -f "$probe_dst/when.json"; then
        rm -rf "$probe_src" "$probe_dst"
        echo "toolchain-floors: failed to evaluate when-gate answers via Copier probe" >&2
        return 1
    fi
    cp "$probe_dst/when.json" "$out_json" || {
        rm -rf "$probe_src" "$probe_dst"
        return 1
    }
    rm -rf "$probe_src" "$probe_dst"
}

guarded_update_floors_node() {
    node --input-type=module - "$@" <<'NODE'
import { execFileSync, spawnSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

const [mode, ...args] = process.argv.slice(2)

function fail(msg) {
  console.error(msg)
  process.exit(1)
}

function compareMajor(left, right) {
  const a = Number(left)
  const b = Number(right)
  return a < b ? -1 : a > b ? 1 : 0
}

function compareVersions(left, right) {
  const a = left.split('.').map(Number)
  const b = right.split('.').map(Number)
  for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
    const diff = (a[i] ?? 0) - (b[i] ?? 0)
    if (diff !== 0) return diff < 0 ? -1 : 1
  }
  return 0
}

function gitIn(dir, gitArgs) {
  return spawnSync('git', ['--no-replace-objects', '-C', dir, ...gitArgs], { encoding: 'utf8' })
}

function objectType(gitDir, sha) {
  const res = gitIn(gitDir, ['cat-file', '-t', sha])
  return res.status === 0 ? res.stdout.trim() : null
}

function checkAncestor(gitDir, older, newer, { allowMissingCommit = false } = {}) {
  const olderType = objectType(gitDir, older)
  const newerType = objectType(gitDir, newer)
  if (olderType !== 'commit') {
    if (allowMissingCommit && olderType === null) return 'unrecognized'
    fail(`toolchain-floors: commit ${older} is ${olderType ?? 'absent'} in guarded template`)
  }
  if (newerType !== 'commit') {
    if (allowMissingCommit && newerType === null) return 'unrecognized'
    fail(`toolchain-floors: commit ${newer} is ${newerType ?? 'absent'} in guarded template`)
  }
  if (older === newer) return 0
  const res = gitIn(gitDir, ['merge-base', '--is-ancestor', older, newer])
  if (res.status === 0) return 1
  if (res.status === 1) {
    const shallow = gitIn(gitDir, ['rev-parse', '--is-shallow-repository'])
    if (shallow.stdout.trim() === 'true') {
      fail('toolchain-floors: cannot verify commit ancestry in a shallow template clone')
    }
    return -1
  }
  fail(`toolchain-floors: git merge-base failed (${res.status}): ${res.stderr.trim()}`)
}

function compareToMinimum(compare, minimum, captured, gitDir, opts = {}) {
  if (compare === 'major') {
    if (!/^[0-9]+$/.test(captured)) return 'unrecognized'
    const c = compareMajor(captured, minimum)
    return c < 0 ? 'below' : c === 0 ? 'at' : 'above'
  }
  if (compare === 'version') {
    if (!/^[0-9]+(?:\.[0-9]+)*$/.test(captured)) return 'unrecognized'
    const c = compareVersions(captured, minimum)
    return c < 0 ? 'below' : c === 0 ? 'at' : 'above'
  }
  if (compare === 'ancestor') {
    if (!/^[0-9a-f]{40}$/.test(captured)) return 'unrecognized'
    const c = checkAncestor(gitDir, minimum, captured, opts)
    if (c === 'unrecognized') return 'unrecognized'
    return c < 0 ? 'below' : c === 0 ? 'at' : 'above'
  }
  fail(`toolchain-floors: unsupported compare mode ${compare}`)
}

function validateDeclaration(rawText, commit) {
  let doc
  try {
    doc = JSON.parse(rawText)
  } catch (err) {
    fail(`toolchain-floors: invalid JSON at ${commit}: ${err.message}`)
  }
  if (!doc || typeof doc !== 'object' || Array.isArray(doc)) {
    fail(`toolchain-floors: declaration at ${commit} must be a JSON object`)
  }
  const sv = doc.schema_version
  if (sv !== 1 && sv !== 2) {
    fail(`toolchain-floors: unsupported schema_version ${JSON.stringify(sv)} at ${commit} (supported: 1, 2)`)
  }
  if (!Array.isArray(doc.floors)) {
    fail(`toolchain-floors: floors must be an array at ${commit}`)
  }
  for (const floor of doc.floors) {
    if (!floor || typeof floor !== 'object' || Array.isArray(floor)) {
      fail(`toolchain-floors: floor entry must be an object at ${commit}`)
    }
    for (const req of ['tool', 'minimum', 'compare']) {
      if (typeof floor[req] !== 'string' || !floor[req]) {
        fail(`toolchain-floors: floor missing string ${req} at ${commit}`)
      }
    }
    if (!['major', 'version', 'ancestor'].includes(floor.compare)) {
      fail(`toolchain-floors: invalid compare mode ${JSON.stringify(floor.compare)} for ${floor.tool} at ${commit}`)
    }
    if (floor.compare === 'major' && !/^[0-9]+$/.test(floor.minimum)) {
      fail(`toolchain-floors: invalid major minimum ${JSON.stringify(floor.minimum)} for ${floor.tool} at ${commit}`)
    }
    if (floor.compare === 'version' && !/^[0-9]+(?:\.[0-9]+)*$/.test(floor.minimum)) {
      fail(`toolchain-floors: invalid version minimum ${JSON.stringify(floor.minimum)} for ${floor.tool} at ${commit}`)
    }
    if (floor.compare === 'ancestor' && !/^[0-9a-f]{40}$/.test(floor.minimum)) {
      fail(`toolchain-floors: invalid ancestor minimum ${JSON.stringify(floor.minimum)} for ${floor.tool} at ${commit}`)
    }
    if (floor.when !== undefined && (typeof floor.when !== 'string' || !floor.when)) {
      fail(`toolchain-floors: invalid when gate for ${floor.tool} at ${commit}`)
    }
    if (!Array.isArray(floor.pins)) {
      fail(`toolchain-floors: pins must be an array for ${floor.tool} at ${commit}`)
    }
    for (const pin of floor.pins) {
      if (!pin || typeof pin !== 'object' || Array.isArray(pin)) {
        fail(`toolchain-floors: pin entry must be an object for ${floor.tool} at ${commit}`)
      }
      if (typeof pin.path !== 'string' || !pin.path) {
        fail(`toolchain-floors: pin missing string path for ${floor.tool} at ${commit}`)
      }
      if (pin.template_path !== null && (typeof pin.template_path !== 'string' || !pin.template_path)) {
        fail(`toolchain-floors: pin template_path must be string or null for ${floor.tool} at ${commit}`)
      }
      if (typeof pin.pattern !== 'string' || !pin.pattern) {
        fail(`toolchain-floors: pin missing string pattern for ${floor.tool} at ${commit}`)
      }
      if (pin.json_pointer !== undefined && (typeof pin.json_pointer !== 'string' || !pin.json_pointer.startsWith('/'))) {
        fail(`toolchain-floors: invalid json_pointer for ${floor.tool} ${pin.path} at ${commit}`)
      }
      if (pin.step !== undefined) {
        if (!pin.step || typeof pin.step !== 'object' || Array.isArray(pin.step) ||
            typeof pin.step.action !== 'string' || !pin.step.action ||
            typeof pin.step.input !== 'string' || !pin.step.input ||
            (pin.step.pattern_scope !== undefined && pin.step.pattern_scope !== 'value')) {
          fail(`toolchain-floors: invalid step selector for ${floor.tool} ${pin.path} at ${commit}`)
        }
      }
      try {
        new RegExp(pin.pattern, pin.step ? 'gmd' : 'gm')
      } catch (err) {
        fail(`toolchain-floors: invalid pattern for ${floor.tool} ${pin.path} at ${commit}: ${err.message}`)
      }
      const probe = new RegExp(`${pin.pattern}|`, 'm').exec('')
      if (!probe || probe.length < 2) {
        fail(`toolchain-floors: pattern has no capture group 1 for ${floor.tool} ${pin.path} at ${commit}`)
      }
    }
  }
  return doc
}

function resolveSafeRepoPath(repoRoot, relPath) {
  if (typeof relPath !== 'string' || !relPath || path.isAbsolute(relPath) || relPath.includes('\\')) {
    fail(`toolchain-floors: unsafe declared pin path: ${relPath}`)
  }
  const parts = relPath.split('/')
  if (parts.some((p) => !p || p === '.' || p === '..')) {
    fail(`toolchain-floors: unsafe declared pin path: ${relPath}`)
  }
  const rootReal = fs.realpathSync(repoRoot)
  let cur = rootReal
  for (let i = 0; i < parts.length; i += 1) {
    cur = path.join(cur, parts[i])
    let st
    try {
      st = fs.lstatSync(cur)
    } catch (err) {
      if (err.code === 'ENOENT') return { exists: false, fullPath: cur }
      throw err
    }
    if (st.isSymbolicLink()) {
      fail(`toolchain-floors: declared pin path traverses symlink: ${relPath}`)
    }
    if (i < parts.length - 1) {
      if (!st.isDirectory()) {
        fail(`toolchain-floors: declared pin parent is not a directory: ${relPath}`)
      }
    } else if (!st.isFile()) {
      fail(`toolchain-floors: declared pin path is not a regular file: ${relPath}`)
    }
  }
  const resolved = path.resolve(rootReal, relPath)
  if (!resolved.startsWith(rootReal + path.sep)) {
    fail(`toolchain-floors: declared pin path escapes repository: ${relPath}`)
  }
  return { exists: true, fullPath: resolved }
}

function findJsonPointerStringSpan(text, pointer) {
  const parts = pointer.slice(1).split('/').map((s) => s.replace(/~1/g, '/').replace(/~0/g, '~'))
  let i = 0
  const len = text.length
  const skipWs = () => {
    while (i < len && ' \t\r\n'.includes(text[i])) i += 1
  }
  const readString = () => {
    const start = i
    if (text[i] !== '"') throw new Error('expected string')
    i += 1
    let out = ''
    while (i < len) {
      const ch = text[i]
      if (ch === '"') {
        i += 1
        return { start, end: i, value: out }
      }
      if (ch === '\\') {
        i += 1
        if (i >= len) throw new Error('unterminated escape')
        const esc = text[i]
        if (esc === 'u') {
          const hex = text.slice(i + 1, i + 5)
          if (!/^[0-9a-fA-F]{4}$/.test(hex)) throw new Error('bad unicode escape')
          out += String.fromCharCode(parseInt(hex, 16))
          i += 5
        } else {
          const map = { '"': '"', '\\': '\\', '/': '/', b: '\b', f: '\f', n: '\n', r: '\r', t: '\t' }
          if (!(esc in map)) throw new Error('bad escape')
          out += map[esc]
          i += 1
        }
      } else {
        out += ch
        i += 1
      }
    }
    throw new Error('unterminated string')
  }
  const readValue = (depth) => {
    skipWs()
    if (i >= len) throw new Error('unexpected EOF')
    const ch = text[i]
    if (ch === '"') {
      const tok = readString()
      return depth === parts.length ? tok : null
    }
    if (ch === '{') {
      i += 1
      skipWs()
      let found = null
      if (text[i] === '}') {
        i += 1
        return null
      }
      while (true) {
        skipWs()
        const key = readString()
        skipWs()
        if (text[i] !== ':') throw new Error('expected :')
        i += 1
        const matchKey = depth < parts.length && key.value === parts[depth]
        const hit = readValue(matchKey ? depth + 1 : parts.length + 999)
        if (matchKey && hit) found = hit
        skipWs()
        if (text[i] === ',') {
          i += 1
          continue
        }
        if (text[i] === '}') {
          i += 1
          return found
        }
        throw new Error('expected , or }')
      }
    }
    if (ch === '[') {
      i += 1
      skipWs()
      let idx = 0
      let found = null
      if (text[i] === ']') {
        i += 1
        return null
      }
      while (true) {
        const matchIdx = depth < parts.length && parts[depth] === String(idx)
        const hit = readValue(matchIdx ? depth + 1 : parts.length + 999)
        if (matchIdx && hit) found = hit
        idx += 1
        skipWs()
        if (text[i] === ',') {
          i += 1
          continue
        }
        if (text[i] === ']') {
          i += 1
          return found
        }
        throw new Error('expected , or ]')
      }
    }
    // primitive (number, true, false, null)
    const m = /^(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)/.exec(text.slice(i))
    if (!m) throw new Error('unexpected token')
    i += m[0].length
    return null
  }
  const res = readValue(0)
  skipWs()
  if (i !== len) throw new Error('trailing tokens')
  return res
}

function readYamlSteps(source) {
  const yqQuery = `[(.runs.steps, .jobs[].steps) | select(tag == "!!seq") | .[]
    | select(tag == "!!map")
    | {"uses": .uses, "line": line, "style": style, "inputStyle": (.with | style),
       "inputs": [(.with | select(tag == "!!map") | to_entries | .[]
         | {"name": .key, "line": (.value | line), "column": (.value | column),
            "kind": (.value | kind), "style": (.value | style),
            "tag": (.value | tag), "anchor": (.value | anchor),
            "value": (.value | to_string)})]}]`
  const res = spawnSync('yq', ['-o=json', '-I=0', yqQuery, '-'], { input: source, encoding: 'utf8' })
  if (res.status !== 0) return null
  try {
    return JSON.parse(res.stdout).map((step) => ({
      ...step,
      action: typeof step.uses === 'string' ? step.uses.toLowerCase().split('@')[0].replace(/\/\.$/, '') : ''
    }))
  } catch {
    return null
  }
}

function lineOffsets(source) {
  const lines = source.split('\n')
  const starts = [0]
  for (const line of lines) starts.push(starts[starts.length - 1] + line.length + 1)
  return { lines, starts }
}

function yamlOffset(lines, starts, line, column) {
  const text = lines[line - 1] ?? ''
  const prefix = Array.from(text).slice(0, column - 1).join('')
  return starts[line - 1] + prefix.length
}

function isSingleLineYamlScalar(source, start, inp) {
  if (!inp || inp.kind !== 'scalar') return false
  if (inp.anchor !== '') return false
  if (inp.style !== '' && inp.style !== 'single' && inp.style !== 'double') return false
  if (inp.tag !== '!!str' && inp.tag !== '!!int' && inp.tag !== '!!float') return false
  if (typeof inp.value !== 'string' || inp.value.includes('\n') || inp.value.includes('\r')) return false
  if (inp.style === 'single') {
    if (source[start] !== "'") return false
    let i = start + 1
    while (i < source.length) {
      const ch = source[i]
      if (ch === '\n' || ch === '\r') return false
      if (ch === "'") {
        if (source[i + 1] === "'") {
          i += 2
          continue
        }
        return true
      }
      i += 1
    }
    return false
  }
  if (inp.style === 'double') {
    if (source[start] !== '"') return false
    let i = start + 1
    while (i < source.length) {
      const ch = source[i]
      if (ch === '\n' || ch === '\r') return false
      if (ch === '\\') {
        if (source[i + 1] === '\n' || source[i + 1] === '\r' || i + 1 >= source.length) return false
        i += 2
        continue
      }
      if (ch === '"') return true
      i += 1
    }
    return false
  }
  // Plain scalar: confirm no block/alias/tag/quote starter and single physical line matches yq value.
  if (start >= source.length || /^['"|>|&*!\[\]{},]/.test(source[start])) return false
  let end = start
  while (end < source.length && source[end] !== '\n' && source[end] !== '\r') {
    if (source[end] === '#' && end > start && /[ \t]/.test(source[end - 1])) break
    end += 1
  }
  while (end > start && /[ \t]/.test(source[end - 1])) end -= 1
  return source.slice(start, end) === inp.value
}

function findDockerImageRefSpan(lineText) {
  const m = /^([ \t]*FROM[ \t]+(?:--[^\s]+[ \t]+)*)([^\s#]+)/i.exec(lineText)
  if (!m) return null
  return {
    start: m[1].length,
    end: m[1].length + m[2].length,
    value: m[2]
  }
}

function readPinOccurrences(source, pin, compare) {
  if (pin.json_pointer !== undefined) {
    let parsed
    try {
      parsed = JSON.parse(source)
    } catch {
      return { recognized: false, occurrences: [] }
    }
    const parts = pin.json_pointer.slice(1).split('/').map((s) => s.replace(/~1/g, '/').replace(/~0/g, '~'))
    let cur = parsed
    for (const seg of parts) {
      if (!cur || typeof cur !== 'object' || !Object.prototype.hasOwnProperty.call(cur, seg)) {
        return { recognized: false, occurrences: [] }
      }
      cur = cur[seg]
    }
    if (typeof cur !== 'string') return { recognized: false, occurrences: [] }
    const m = new RegExp(pin.pattern, 'm').exec(cur)
    if (!m || m[1] === undefined) return { recognized: false, occurrences: [] }
    const span = findJsonPointerStringSpan(source, pin.json_pointer)
    if (!span) return { recognized: false, occurrences: [] }
    return {
      recognized: true,
      occurrences: [{ kind: 'json_pointer', captured: m[1], fullValue: cur, span }]
    }
  }
  if (pin.step !== undefined) {
    const steps = readYamlSteps(source)
    if (!steps) return { recognized: false, occurrences: [] }
    const covered = steps.filter((s) => s.action === pin.step.action)
    if (covered.length === 0) return { recognized: false, occurrences: [] }
    const { lines, starts } = lineOffsets(source)
    const wholeMatches = pin.step.pattern_scope === 'value'
      ? null
      : [...source.matchAll(new RegExp(pin.pattern, 'gmd'))]
    const occurrences = []
    for (const step of covered) {
      if (step.style === 'flow' || step.inputStyle === 'flow') {
        return { recognized: false, occurrences: [] }
      }
      const inputs = step.inputs.filter((inp) => inp.name === pin.step.input)
      if (inputs.length !== 1) return { recognized: false, occurrences: [] }
      const [inp] = inputs
      const { line, column, value } = inp
      const start = yamlOffset(lines, starts, line, column)
      if (!isSingleLineYamlScalar(source, start, inp)) {
        return { recognized: false, occurrences: [] }
      }
      let captures
      if (pin.step.pattern_scope === 'value') {
        captures = [...value.matchAll(new RegExp(pin.pattern, 'gm'))].map((m) => ({
          pinned: m[1]
        }))
      } else {
        const valueStart = /^["']/.test(source[start]) ? start + 1 : start
        captures = wholeMatches
          .filter((m) => m.indices?.[1]?.[0] === valueStart)
          .map((m) => ({ pinned: m[1] }))
      }
      const pinned = captures[0]?.pinned
      const matchesValue = pinned === value ||
        (compare === 'major' && pinned !== undefined && value.startsWith(pinned) &&
          /^(?:\.[0-9]+)+$/.test(value.slice(pinned.length)))
      if (captures.length !== 1 || !matchesValue) {
        return { recognized: false, occurrences: [] }
      }
      occurrences.push({ kind: 'step', captured: pinned, fullValue: value, line, column, start })
    }
    return { recognized: true, occurrences }
  }
  const matches = [...source.matchAll(new RegExp(pin.pattern, 'gmd'))]
  if (matches.length === 0) return { recognized: false, occurrences: [] }
  const occurrences = []
  for (const m of matches) {
    if (m[1] === undefined) return { recognized: false, occurrences: [] }
    const lineStart = source.lastIndexOf('\n', m.index) + 1
    let lineEnd = source.indexOf('\n', m.index)
    if (lineEnd === -1) lineEnd = source.length
    const hasCr = lineEnd > lineStart && source[lineEnd - 1] === '\r'
    const rawLineEnd = hasCr ? lineEnd - 1 : lineEnd
    const lineText = source.slice(lineStart, rawLineEnd)
    let imgSpan = null
    if (compare === 'ancestor') {
      imgSpan = findDockerImageRefSpan(lineText)
      if (!imgSpan) return { recognized: false, occurrences: [] }
    }
    occurrences.push({
      kind: 'text',
      captured: m[1],
      fullValue: compare === 'ancestor' ? imgSpan.value : m[1],
      lineSpan: { start: lineStart, end: rawLineEnd },
      imgSpan,
      capSpan: m.indices?.[1] ? { start: m.indices[1][0], end: m.indices[1][1] } : null
    })
  }
  return { recognized: true, occurrences }
}

function classifyOccurrences(occurrences, compare, minimum, gitDir) {
  if (!occurrences.length) return { status: 'unrecognized', oldValue: 'unrecognized', perOcc: [] }
  const statuses = []
  for (const occ of occurrences) {
    const s = compareToMinimum(compare, minimum, occ.captured, gitDir, { allowMissingCommit: true })
    statuses.push(s)
  }
  if (statuses.includes('unrecognized')) {
    return { status: 'unrecognized', oldValue: occurrences[0].fullValue, perOcc: statuses }
  }
  if (statuses.includes('below')) {
    const idx = statuses.indexOf('below')
    return { status: 'below', oldValue: occurrences[idx].fullValue, perOcc: statuses }
  }
  if (statuses.every((s) => s === 'above')) {
    return { status: 'above', oldValue: occurrences[0].fullValue, perOcc: statuses }
  }
  return { status: 'at', oldValue: occurrences[0].fullValue, perOcc: statuses }
}

function replaceYamlScalarAt(source, start, newValue) {
  const quote = source[start]
  if (quote === "'" || quote === '"') {
    let i = start + 1
    while (i < source.length) {
      if (quote === "'") {
        if (source[i] === "'") {
          if (source[i + 1] === "'") {
            i += 2
            continue
          }
          const escaped = newValue.replace(/'/g, "''")
          return source.slice(0, start + 1) + escaped + source.slice(i)
        }
        i += 1
      } else {
        if (source[i] === '\\') {
          i += 2
          continue
        }
        if (source[i] === '"') {
          const escaped = newValue.replace(/\\/g, '\\\\').replace(/"/g, '\\"')
          return source.slice(0, start + 1) + escaped + source.slice(i)
        }
        i += 1
      }
    }
    fail('toolchain-floors: unterminated quoted YAML scalar')
  }
  // Plain unquoted scalar: ends before newline or whitespace followed by `#`.
  let end = start
  while (end < source.length && source[end] !== '\n' && source[end] !== '\r') {
    if (source[end] === '#' && end > start && /[ \t]/.test(source[end - 1])) break
    end += 1
  }
  while (end > start && /[ \t]/.test(source[end - 1])) end -= 1
  const needsQuotes = /[:#\[\]{},&*!|>'"%@`\s]|^(?:true|false|null|yes|no|on|off|~)$/i.test(newValue)
  const formatted = needsQuotes ? `'${newValue.replace(/'/g, "''")}'` : newValue
  return source.slice(0, start) + formatted + source.slice(end)
}

function applyEditsToFile(source, pin, compare, minimum, newValue, perOcc, occurrences) {
  const edits = []
  for (let idx = 0; idx < occurrences.length; idx += 1) {
    if (perOcc[idx] !== 'below') continue
    const occ = occurrences[idx]
    if (occ.kind === 'json_pointer') {
      edits.push({ start: occ.span.start, end: occ.span.end, replacement: JSON.stringify(newValue) })
    } else if (occ.kind === 'step') {
      // Replace one step scalar using helper directly on current text (applied reverse-offset).
      edits.push({ kind: 'step', start: occ.start, replacement: newValue })
    } else if (compare === 'ancestor') {
      if (!occ.imgSpan) fail(`toolchain-floors: cannot locate Dockerfile image reference in ${pin.path}`)
      edits.push({
        start: occ.lineSpan.start + occ.imgSpan.start,
        end: occ.lineSpan.start + occ.imgSpan.end,
        replacement: newValue
      })
    } else if (occ.capSpan) {
      edits.push({ start: occ.capSpan.start, end: occ.capSpan.end, replacement: newValue })
    } else {
      fail(`toolchain-floors: cannot locate editable span for ${pin.path}`)
    }
  }
  edits.sort((a, b) => b.start - a.start)
  let updated = source
  for (const edit of edits) {
    if (edit.kind === 'step') {
      updated = replaceYamlScalarAt(updated, edit.start, edit.replacement)
    } else {
      updated = updated.slice(0, edit.start) + edit.replacement + updated.slice(edit.end)
    }
  }
  return updated
}

const utf8Decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })

function readUtf8Checked(filePath) {
  const buf = fs.readFileSync(filePath)
  try {
    return { ok: true, buf, text: utf8Decoder.decode(buf) }
  } catch (err) {
    return { ok: false, buf, reason: `invalid UTF-8: ${err.message}` }
  }
}

function isTrackedByGit(repoRoot, relPath) {
  return gitIn(repoRoot, ['ls-files', '--error-unmatch', '--', relPath]).status === 0
}

function isIgnoredByGit(repoRoot, relPath) {
  return gitIn(repoRoot, ['check-ignore', '-q', '--', relPath]).status === 0
}

function writeAtomic(filePath, content) {
  let mode = null
  try {
    mode = fs.statSync(filePath).mode & 0o7777
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err
  }
  const tmp = `${filePath}.${process.pid}.tmp`
  fs.writeFileSync(tmp, content, 'utf8')
  if (mode !== null) fs.chmodSync(tmp, mode)
  fs.renameSync(tmp, filePath)
}

if (mode === 'discover') {
  const [templateDir, baselineCommit, targetCommit, answersFile, probeFile, repoRoot, outStateFile] = args
  const targetRaw = execFileSync('git', ['--no-replace-objects', '-C', templateDir, 'show', `${targetCommit}:toolchain-floors.json`], { encoding: 'utf8' })
  const targetDecl = validateDeclaration(targetRaw, targetCommit)
  let baselineDecl = null
  const hasBase = gitIn(templateDir, ['cat-file', '-e', `${baselineCommit}:toolchain-floors.json`]).status === 0
  if (hasBase) {
    const baseRaw = execFileSync('git', ['--no-replace-objects', '-C', templateDir, 'show', `${baselineCommit}:toolchain-floors.json`], { encoding: 'utf8' })
    baselineDecl = validateDeclaration(baseRaw, baselineCommit)
  }

  const probeVals = probeFile && probeFile !== 'none' ? JSON.parse(fs.readFileSync(probeFile, 'utf8')) : {}
  const ansRes = spawnSync('yq', ['-o=json', '-I=0', '.', answersFile], { encoding: 'utf8' })
  if (ansRes.status !== 0) fail(`toolchain-floors: failed to read ${answersFile}`)
  const parsedAnswers = JSON.parse(ansRes.stdout)
  const answers = parsedAnswers && typeof parsedAnswers === 'object' && !Array.isArray(parsedAnswers) ? parsedAnswers : {}

  const baseByTool = new Map((baselineDecl?.floors ?? []).map((f) => [f.tool, f]))
  const raisedFloors = []
  const pinResults = []
  const pinlessResults = []

  for (const floor of targetDecl.floors) {
    if (floor.when !== undefined) {
      let gateVal
      if (Object.prototype.hasOwnProperty.call(answers, floor.when)) {
        gateVal = answers[floor.when]
      } else if (Object.prototype.hasOwnProperty.call(probeVals, floor.when)) {
        gateVal = probeVals[floor.when]
      } else {
        fail(`toolchain-floors: unresolved when gate ${floor.when} for ${floor.tool}`)
      }
      if (typeof gateVal !== 'boolean') {
        fail(`toolchain-floors: when gate ${floor.when} must be boolean, got ${JSON.stringify(gateVal)}`)
      }
      if (!gateVal) continue
    }

    const baseFloor = baseByTool.get(floor.tool)
    let isRaised = false
    if (!baselineDecl || !baseFloor || baseFloor.compare !== floor.compare) {
      isRaised = true
    } else if (floor.compare === 'major') {
      isRaised = compareMajor(floor.minimum, baseFloor.minimum) > 0
    } else if (floor.compare === 'version') {
      isRaised = compareVersions(floor.minimum, baseFloor.minimum) > 0
    } else if (floor.compare === 'ancestor') {
      isRaised = checkAncestor(templateDir, baseFloor.minimum, floor.minimum) > 0
    }
    if (!isRaised) continue

    raisedFloors.push({
      tool: floor.tool,
      minimum: floor.minimum,
      compare: floor.compare,
      baseline_minimum: baseFloor ? baseFloor.minimum : 'none',
      pins: floor.pins
    })

    if (floor.pins.length === 0) {
      pinlessResults.push({
        tool: floor.tool,
        old_value: baseFloor ? baseFloor.minimum : 'none',
        new_value: floor.minimum
      })
      continue
    }

    for (const pin of floor.pins) {
      const trackedAtDiscover = isTrackedByGit(repoRoot, pin.path)
      const ignoredAtDiscover = isIgnoredByGit(repoRoot, pin.path)
      const safe = resolveSafeRepoPath(repoRoot, pin.path)
      if (!safe.exists) {
        pinResults.push({
          tool: floor.tool,
          compare: floor.compare,
          minimum: floor.minimum,
          pin,
          status: 'absent',
          old_value: 'absent',
          tracked_at_discover: trackedAtDiscover,
          ignored_at_discover: ignoredAtDiscover
        })
        continue
      }
      const utf8 = readUtf8Checked(safe.fullPath)
      if (!utf8.ok) {
        pinResults.push({
          tool: floor.tool,
          compare: floor.compare,
          minimum: floor.minimum,
          pin,
          status: 'unrecognized',
          old_value: 'unrecognized',
          tracked_at_discover: trackedAtDiscover,
          ignored_at_discover: ignoredAtDiscover
        })
        continue
      }
      const { recognized, occurrences } = readPinOccurrences(utf8.text, pin, floor.compare)
      if (!recognized) {
        pinResults.push({
          tool: floor.tool,
          compare: floor.compare,
          minimum: floor.minimum,
          pin,
          status: 'unrecognized',
          old_value: 'unrecognized',
          tracked_at_discover: trackedAtDiscover,
          ignored_at_discover: ignoredAtDiscover
        })
        continue
      }
      const { status, oldValue, perOcc } = classifyOccurrences(occurrences, floor.compare, floor.minimum, templateDir)
      pinResults.push({
        tool: floor.tool,
        compare: floor.compare,
        minimum: floor.minimum,
        pin,
        status,
        old_value: oldValue,
        per_occ: perOcc,
        occ_values: occurrences.map((o) => o.fullValue),
        tracked_at_discover: trackedAtDiscover,
        ignored_at_discover: ignoredAtDiscover
      })
    }
  }

  const stateDoc = {
    schema_version: 1,
    status: 'ok',
    target_commit: targetCommit,
    baseline_commit: baselineCommit,
    raised_floors: raisedFloors,
    pins: pinResults,
    pinless_floors: pinlessResults
  }
  writeAtomic(outStateFile, `${JSON.stringify(stateDoc, null, 2)}\n`)
  if (raisedFloors.length === 0) {
    console.log('floors: none')
  } else {
    for (const p of pinResults) {
      console.log(`pin\t${p.tool}\t${p.pin.path}\t${p.status}\t${p.old_value}\t${p.minimum}`)
    }
    for (const pl of pinlessResults) {
      console.log(`pinless\t${pl.tool}\t${pl.old_value}\t${pl.new_value}`)
    }
  }
} else if (mode === 'preflight') {
  const [stateFile, templateDir, targetCommit, targetDiscoveryDir] = args
  let state
  try {
    state = JSON.parse(fs.readFileSync(stateFile, 'utf8'))
  } catch (err) {
    fail(`toolchain-floors: invalid or unreadable floors state ${stateFile}: ${err.message}`)
  }
  if (!state || state.schema_version !== 1 || state.target_commit !== targetCommit) {
    fail(`toolchain-floors: floors state ${stateFile} does not match target commit ${targetCommit}`)
  }
  const hasDecl = gitIn(templateDir, ['cat-file', '-e', `${targetCommit}:toolchain-floors.json`]).status === 0
  if (!hasDecl) {
    if (state.status !== 'unknown') {
      fail(`toolchain-floors: target commit ${targetCommit} has no declaration but state status is ${state.status}`)
    }
    process.exit(0)
  }
  const declRaw = execFileSync('git', ['--no-replace-objects', '-C', templateDir, 'show', `${targetCommit}:toolchain-floors.json`], { encoding: 'utf8' })
  validateDeclaration(declRaw, targetCommit)
  if (state.status !== 'ok' || !Array.isArray(state.pins)) {
    fail(`toolchain-floors: floors state ${stateFile} is incomplete for target commit ${targetCommit}`)
  }
  if (!targetDiscoveryDir || !fs.existsSync(path.join(targetDiscoveryDir, '.copier-answers.yml'))) {
    fail('toolchain-floors: converged target discovery render is missing')
  }
} else if (mode === 'apply' || mode === 'preview') {
  const [stateFile, templateDir, targetDiscoveryDir, repoRoot, outAppliedFile] = args
  const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'))
  if (state.status === 'unknown') {
    if (mode === 'preview') {
      console.log('floors: unknown (no declaration)')
    } else {
      writeAtomic(outAppliedFile, `${JSON.stringify({
        schema_version: 1,
        status: 'unknown',
        reason: 'no declaration',
        target_commit: state.target_commit,
        baseline_commit: state.baseline_commit,
        raised_pins: [],
        unverified_pins: [],
        pinless_floors: []
      }, null, 2)}\n`)
    }
    process.exit(0)
  }

  const conflictMarkerRe = /^(?:<{7}|>{7})(?:[ \t]|(?=\r?$))/m
  const hasPinFileConflict = (relPath, rawBuf) => {
    const unmerged = gitIn(repoRoot, ['diff', '--name-only', '--diff-filter=U', '--', relPath])
    if (unmerged.status === 0 && unmerged.stdout.trim() !== '') return true
    if (fs.existsSync(path.join(repoRoot, `${relPath}.rej`))) return true
    if (rawBuf !== null && conflictMarkerRe.test(rawBuf.toString('latin1'))) return true
    return false
  }

  const raisedPins = []
  const unverifiedPins = []
  const recordUnverified = (tool, pinPath, currentVal, minimumVal, reason) => {
    if (mode === 'preview') {
      console.log(`unverified floor pin: ${tool} ${pinPath} (${currentVal}) — ${reason}`)
    } else {
      unverifiedPins.push({
        tool,
        path: pinPath,
        current_value: currentVal,
        floor: minimumVal,
        reason
      })
    }
  }

  for (const entry of state.pins) {
    const { tool, compare, minimum, pin, old_value: oldValue } = entry
    const safe = resolveSafeRepoPath(repoRoot, pin.path)
    const rawBuf = safe.exists ? fs.readFileSync(safe.fullPath) : null

    if (hasPinFileConflict(pin.path, rawBuf)) {
      recordUnverified(tool, pin.path, oldValue, minimum, 'pin file has unresolved merge conflicts; raise it by hand')
      continue
    }

    if (entry.status !== 'below') {
      if (!safe.exists) {
        if (entry.status !== 'absent') {
          recordUnverified(tool, pin.path, 'absent', minimum, 'pin file no longer exists after update')
        }
        continue
      }
      const utf8 = readUtf8Checked(safe.fullPath)
      if (!utf8.ok) {
        recordUnverified(tool, pin.path, 'unrecognized', minimum, 'pin file is not valid UTF-8')
        continue
      }
      const parsed = readPinOccurrences(utf8.text, pin, compare)
      const current = parsed.recognized
        ? classifyOccurrences(parsed.occurrences, compare, minimum, templateDir)
        : { status: 'unrecognized', oldValue: 'unrecognized', perOcc: [] }
      if (!parsed.recognized || current.status === 'unrecognized') {
        recordUnverified(tool, pin.path, parsed.recognized ? current.oldValue : 'unrecognized', minimum, 'unrecognized pin format')
      } else if (current.status === 'below') {
        recordUnverified(tool, pin.path, current.oldValue, minimum, `pin was ${entry.status} at discover and is now below floor ${minimum}; raise it by hand`)
      }
      continue
    }

    if (!safe.exists) {
      recordUnverified(tool, pin.path, oldValue, minimum, 'pin file no longer exists after update')
      continue
    }

    const utf8 = readUtf8Checked(safe.fullPath)
    if (!utf8.ok) {
      recordUnverified(tool, pin.path, oldValue, minimum, 'pin file is not valid UTF-8')
      continue
    }

    const parsed = readPinOccurrences(utf8.text, pin, compare)
    const current = parsed.recognized
      ? classifyOccurrences(parsed.occurrences, compare, minimum, templateDir)
      : { status: 'unrecognized', oldValue: 'unrecognized', perOcc: [] }

    // Pre-update git state determines rollback coverage: if a consumer-owned pin
    // file was untracked and ignored at discover, rollback (which restores tracked
    // paths and .gitignore, and only restores pre-existing ignored managed paths)
    // cannot restore edits to it even if the template update removes its .gitignore
    // rule; tracked pin files remain restorable by git and stay editable.
    const untrackedIgnoredAtDiscover = entry.ignored_at_discover === true && entry.tracked_at_discover === false
    if (untrackedIgnoredAtDiscover || isIgnoredByGit(repoRoot, pin.path)) {
      const observedVal = parsed.recognized ? current.oldValue : 'unrecognized'
      const ignoreReason = untrackedIgnoredAtDiscover
        ? 'file was untracked and ignored by git at discover (cannot be restored by rollback)'
        : 'file is ignored by git (cannot be restored by rollback)'
      recordUnverified(tool, pin.path, observedVal, minimum, ignoreReason)
      continue
    }

    if (!parsed.recognized || current.status === 'unrecognized') {
      recordUnverified(tool, pin.path, parsed.recognized ? current.oldValue : 'unrecognized', minimum, 'unrecognized pin format')
      continue
    }

    if (!Array.isArray(entry.per_occ) || !Array.isArray(entry.occ_values) ||
        entry.per_occ.length !== parsed.occurrences.length ||
        entry.occ_values.length !== parsed.occurrences.length) {
      recordUnverified(tool, pin.path, current.oldValue, minimum, 'pin occurrence count changed after discover; raise it by hand')
      continue
    }

    const discoverBelowIndices = entry.per_occ
      .map((s, i) => (s === 'below' ? i : -1))
      .filter((i) => i >= 0)
    if (discoverBelowIndices.length === 0) {
      fail(`toolchain-floors: inconsistent discover state for below pin ${tool} ${pin.path}`)
    }
    if (parsed.occurrences.some((_, i) => entry.per_occ[i] !== 'below' && current.perOcc[i] === 'below')) {
      recordUnverified(tool, pin.path, current.oldValue, minimum, 'pin occurrences changed after discover; raise by hand')
      continue
    }
    const discoverOldDisplay = [...new Set(discoverBelowIndices.map((i) => entry.occ_values[i]))].join(', ')

    if (current.status === 'at' || current.status === 'above') {
      const finalNewDisplay = [...new Set(discoverBelowIndices.map((i) => parsed.occurrences[i].fullValue))].join(', ')
      if (mode === 'preview') {
        console.log(`floor already satisfied by template update: ${tool} ${pin.path} (${discoverOldDisplay} -> ${finalNewDisplay})`)
      } else {
        raisedPins.push({ tool, path: pin.path, old_value: discoverOldDisplay, new_value: finalNewDisplay })
      }
      continue
    }

    if (pin.json_pointer !== undefined && !(pin.json_pointer === '/packageManager' && compare === 'major')) {
      recordUnverified(tool, pin.path, current.oldValue, minimum, `json_pointer writes are restricted to /packageManager with compare=major (${pin.json_pointer})`)
      continue
    }

    // Still below floor after Copier update — determine target value.
    let targetValue = null
    if (pin.template_path !== null) {
      const renderSafe = resolveSafeRepoPath(targetDiscoveryDir, pin.path)
      if (renderSafe.exists) {
        const renderUtf8 = readUtf8Checked(renderSafe.fullPath)
        if (!renderUtf8.ok) {
          fail(`toolchain-floors: target discovery render for ${tool} ${pin.path} is not valid UTF-8`)
        }
        const renderParsed = readPinOccurrences(renderUtf8.text, pin, compare)
        if (renderParsed.recognized && renderParsed.occurrences.length > 0) {
          const vals = [...new Set(renderParsed.occurrences.map((o) => o.fullValue))]
          if (vals.length > 1) {
            fail(`toolchain-floors: target discovery render holds different values for ${tool} ${pin.path}: ${vals.join(', ')}`)
          }
          const renderCheck = classifyOccurrences(renderParsed.occurrences, compare, minimum, templateDir)
          if (renderCheck.status !== 'at' && renderCheck.status !== 'above') {
            fail(`toolchain-floors: target discovery render for ${tool} ${pin.path} (${vals[0]}) is below floor ${minimum}`)
          }
          targetValue = vals[0]
        }
      }
      if (targetValue === null) {
        if (compare === 'ancestor') {
          fail(`toolchain-floors: cannot resolve ancestor floor pin ${tool} at ${pin.path} without a rendered template pin`)
        }
        targetValue = minimum
      }
    } else {
      if (pin.json_pointer === '/packageManager' && compare === 'major') {
        targetValue = `pnpm@${minimum}.0.0`
      } else if (compare === 'major' || compare === 'version') {
        targetValue = minimum
      } else {
        fail(`toolchain-floors: cannot apply consumer-owned ancestor pin ${tool} at ${pin.path}`)
      }
    }

    if (mode === 'preview') {
      console.log(`would raise floor: ${tool} ${pin.path} (${discoverOldDisplay} -> ${targetValue})`)
      continue
    }

    const writePerOcc = parsed.occurrences.map((_, i) => (
      entry.per_occ[i] === 'below' && current.perOcc[i] === 'below' ? 'below' : 'at'
    ))
    const nextContent = applyEditsToFile(utf8.text, pin, compare, minimum, targetValue, writePerOcc, parsed.occurrences)
    writeAtomic(safe.fullPath, nextContent)

    // Verify every write using the exact same selector.
    const verifiedUtf8 = readUtf8Checked(safe.fullPath)
    if (!verifiedUtf8.ok) {
      fail(`toolchain-floors: post-write verification failed for ${tool} ${pin.path}: non-UTF-8 after write`)
    }
    const verifiedParsed = readPinOccurrences(verifiedUtf8.text, pin, compare)
    if (!verifiedParsed.recognized) {
      fail(`toolchain-floors: post-write verification failed for ${tool} ${pin.path}: unrecognized after write`)
    }
    const verifiedStatus = classifyOccurrences(verifiedParsed.occurrences, compare, minimum, templateDir)
    if (verifiedStatus.status !== 'at' && verifiedStatus.status !== 'above') {
      fail(`toolchain-floors: post-write verification failed for ${tool} ${pin.path}: status ${verifiedStatus.status} after write`)
    }
    const currentBelowIndices = current.perOcc
      .map((s, i) => (s === 'below' ? i : -1))
      .filter((i) => i >= 0)
    if (verifiedParsed.occurrences.length !== parsed.occurrences.length ||
        currentBelowIndices.some((i) => verifiedStatus.perOcc[i] !== 'at' && verifiedStatus.perOcc[i] !== 'above') ||
        discoverBelowIndices.some((i) => verifiedStatus.perOcc[i] !== 'at' && verifiedStatus.perOcc[i] !== 'above')) {
      fail(`toolchain-floors: post-write verification failed for ${tool} ${pin.path}: occurrence mismatch after write`)
    }
    const finalNewDisplay = [...new Set(discoverBelowIndices.map((i) => verifiedParsed.occurrences[i].fullValue))].join(', ')
    raisedPins.push({
      tool,
      path: pin.path,
      old_value: discoverOldDisplay,
      new_value: finalNewDisplay
    })
  }

  if (mode === 'apply') {
    writeAtomic(outAppliedFile, `${JSON.stringify({
      schema_version: 1,
      status: 'ok',
      target_commit: state.target_commit,
      baseline_commit: state.baseline_commit,
      raised_pins: raisedPins,
      unverified_pins: unverifiedPins,
      pinless_floors: state.pinless_floors ?? []
    }, null, 2)}\n`)
  }
} else {
  fail(`toolchain-floors: unknown internal mode ${mode}`)
}
NODE
}

guarded_update_discover_floors() {
    local floors_state="$GUARDED_STATE/toolchain-floors.json"
    if ! git --no-replace-objects -C "$GUARDED_TEMPLATE" cat-file -e \
        "$HARMON_INIT_COMMIT:toolchain-floors.json" 2>/dev/null; then
        printf '{\n  "schema_version": 1,\n  "status": "unknown",\n  "reason": "no declaration",\n  "target_commit": "%s",\n  "baseline_commit": "%s",\n  "raised_floors": [],\n  "pins": [],\n  "pinless_floors": []\n}\n' \
            "$HARMON_INIT_COMMIT" "$RECORDED_COMMIT" >"$floors_state" ||
            {
                echo "toolchain-floors: failed to write unknown-declaration state" >&2
                return 1
            }
        echo "floors: unknown (no declaration)"
        return 0
    fi
    command -v node >/dev/null 2>&1 ||
        {
            echo "toolchain-floors: node is required when target ships toolchain-floors.json" >&2
            return 1
        }
    local target_copier probe_keys probe_out
    target_copier="$(mktemp "$GUARDED_STATE/floors-copier.XXXXXX")" || return 1
    git --no-replace-objects -C "$GUARDED_TEMPLATE" show "$HARMON_INIT_COMMIT:copier.yml" \
        >"$target_copier" ||
        {
            rm -f "$target_copier"
            echo "toolchain-floors: failed to read target copier.yml" >&2
            return 1
        }
    probe_keys="$(
        node --input-type=module - "$GUARDED_TEMPLATE" "$HARMON_INIT_COMMIT" "$TARGET_DISCOVERY/.copier-answers.yml" <<'NODE'
import { execFileSync, spawnSync } from 'node:child_process'
import fs from 'node:fs'

const [tpl, commit, answersPath] = process.argv.slice(2)
const raw = execFileSync('git', ['--no-replace-objects', '-C', tpl, 'show', `${commit}:toolchain-floors.json`], { encoding: 'utf8' })
let decl
try {
  decl = JSON.parse(raw)
} catch {
  console.log('[]')
  process.exit(0)
}
const yqRes = spawnSync('yq', ['-o=json', '-I=0', '.', answersPath], { encoding: 'utf8' })
if (yqRes.status !== 0) process.exit(1)
const ans = JSON.parse(yqRes.stdout)
const keys = []
if ((decl?.schema_version === 1 || decl?.schema_version === 2) && Array.isArray(decl?.floors)) {
  for (const f of decl.floors) {
    if (typeof f?.when === 'string' && f.when && !Object.prototype.hasOwnProperty.call(ans, f.when)) {
      if (!keys.includes(f.when)) keys.push(f.when)
    }
  }
}
console.log(JSON.stringify(keys))
NODE
    )" || {
        rm -f "$target_copier"
        return 1
    }
    probe_out="none"
    if [ "$probe_keys" != "[]" ]; then
        probe_out="$(mktemp "$GUARDED_STATE/floors-when.XXXXXX")" || {
            rm -f "$target_copier"
            return 1
        }
        if ! guarded_update_probe_when_answers "$target_copier" "$probe_keys" "$probe_out"; then
            rm -f "$target_copier" "$probe_out"
            return 1
        fi
    fi
    if ! guarded_update_floors_node discover \
        "$GUARDED_TEMPLATE" "$RECORDED_COMMIT" "$HARMON_INIT_COMMIT" \
        "$TARGET_DISCOVERY/.copier-answers.yml" "$probe_out" "$(pwd -P)" "$floors_state"; then
        rm -f "$target_copier"
        [ "$probe_out" = none ] || rm -f "$probe_out"
        return 1
    fi
    rm -f "$target_copier"
    [ "$probe_out" = none ] || rm -f "$probe_out"
}

guarded_update_check_floors_prereqs() {
    local floors_state="$GUARDED_STATE/toolchain-floors.json"
    test -f "$floors_state" && test -r "$floors_state" ||
        {
            echo "toolchain-floors: missing or unreadable floors state $floors_state" >&2
            return 1
        }
    if git --no-replace-objects -C "$GUARDED_TEMPLATE" cat-file -e \
        "$HARMON_INIT_COMMIT:toolchain-floors.json" 2>/dev/null; then
        command -v node >/dev/null 2>&1 ||
            {
                echo "toolchain-floors: node is required to apply toolchain floors" >&2
                return 1
            }
        test -d "${TARGET_DISCOVERY:-}" && test -f "${TARGET_DISCOVERY}/.copier-answers.yml" ||
            {
                echo "toolchain-floors: converged target discovery render is missing" >&2
                return 1
            }
        guarded_update_floors_node preflight \
            "$floors_state" "$GUARDED_TEMPLATE" "$HARMON_INIT_COMMIT" "$TARGET_DISCOVERY" ||
            return 1
    else
        grep -q '"status": "unknown"' "$floors_state" ||
            {
                echo "toolchain-floors: floors state $floors_state is unreadable or inconsistent with target commit" >&2
                return 1
            }
    fi
}

guarded_update_apply_floors() {
    local mode="$1"
    local floors_state="$GUARDED_STATE/toolchain-floors.json"
    local applied_state="$GUARDED_STATE/toolchain-floors-applied.json"
    test -f "$floors_state" || return 0
    if grep -q '"status": "unknown"' "$floors_state"; then
        if [ "$mode" = apply ]; then
            cp "$floors_state" "$applied_state" || return 1
        else
            echo "floors: unknown (no declaration)"
        fi
        return 0
    fi
    command -v node >/dev/null 2>&1 ||
        {
            echo "toolchain-floors: node is required to apply toolchain floors" >&2
            return 1
        }
    test -d "${TARGET_DISCOVERY:-}" ||
        {
            echo "toolchain-floors: converged target discovery render is missing" >&2
            return 1
        }
    guarded_update_floors_node "$mode" \
        "$floors_state" "$GUARDED_TEMPLATE" "$TARGET_DISCOVERY" "$(pwd -P)" "$applied_state"
}

guarded_update_discover() {
    guarded_update_load_frozen || exit 1
    test ! -e "$GUARDED_STATE/apply-phase" ||
        {
            echo "apply already started; discover cannot overwrite frozen floors state after apply" >&2
            exit 1
        }
    # The render path is recorded only when this run converges; a run that stops
    # must not leave an earlier run's render for load to restore.
    rm -f "$GUARDED_STATE/target-discovery-path" ||
        {
            echo "failed to clear the previous converged target render" >&2
            exit 1
        }
    REVIEWED_DATA="$GUARDED_STATE/reviewed-data.yml"
    ORIGINAL_DATA="$GUARDED_STATE/original-data.yml"
    yq 'with_entries(select(.key | test("^_") | not))' \
        "$GUARDED_STATE/original-answers.yml" >"$ORIGINAL_DATA" ||
        {
            echo "failed to prepare recorded answers for discovery" >&2
            exit 1
        }
    # >>> classifier-detector >>>
    # use_codex_cloud_review's use_skills_sync / universal-category requirements are
    # a proxy for "the cloud-review classifier is installed": in a consumer repo the
    # integrate skill and its check-codex-cloud-review.sh reach the repo only via
    # skills sync of the universal category. A skills-source repo hosts that
    # classifier natively in its own tree, so it satisfies the intent directly and
    # is exempt (matching Copier's validator, which gates the option on
    # use_codex_review alone). The guards below waive both requirements only when
    # the classifier helper ($SKILLS_SOURCE_CLASSIFIER, check-codex-cloud-review.sh)
    # is a real, repo-shipped executable — proven from Git's
    # index, not the filesystem. The authoritative test is the tracked mode being
    # `100755`: `git ls-files --stage` reports it, and a `100755` blob is by
    # definition tracked, a regular file, non-symlink, and executable for every
    # fresh clone. A filesystem `[ -x ]` is the wrong test — under
    # `core.fileMode=false` or a mount that reports everything executable it passes
    # for a `100644` blob a Linux clone checks out non-runnable. Require the working
    # tree to also hold that regular file (`-f`), so a staged-but-deleted path does
    # not qualify. The requirements stay in force for every other repo.
    #
    # That tracked mode is necessary but nowhere near sufficient on its own: a
    # one-line stub committed `100755` at the right path would pass it and prove
    # nothing about the skill being usable. So "ships the classifier natively"
    # additionally requires the integrate skill's entry point and the helper's own
    # structure, and it requires them from CODE rather than from prose.
    #
    # Anchoring on the usage strings (`reserve --state`, …) was the obvious version
    # of that and is not enough: a no-op helper whose comments merely PRINT those
    # five forms satisfies every one of them, and a waived config with such a stub
    # is worse than no waiver — the integrator's `check` would read its exit 0 as clean
    # evidence and the composition fails OPEN. So the verb probes anchor on the
    # dispatch `case` arms in the helper's executable body, and are joined by two
    # pairs from the exit-code contract the integrator actually depends on: `emit pending`
    # with `exit 11`, and `emit escalate` with `exit 13`. Those two verdicts are the
    # bounded-attempt lifecycle — a helper that cannot say "still waiting" or "both
    # windows elapsed" cannot drive the stage no matter what its banner claims —
    # and 11/13 are unusual enough that nothing satisfies them incidentally.
    # `classifier_code_has` strips leading whitespace and drops every `#` line
    # first, so no comment can answer a probe.
    #
    # The `SKILL.md` probe likewise checks the frontmatter rather than the path: a
    # helper with no valid skill around it is a stripped tree, not a shipped skill.
    # It splits in two, because the two halves have genuinely different natures.
    #
    # STRUCTURE is checked statically: the file must open with `---` and the block
    # must CLOSE with a second one. These stay hand-rolled because yq does NOT fail
    # closed on either — verified against yq v4, not assumed. Under
    # `--front-matter=extract`, a file with no frontmatter at all, and an unclosed
    # block whose body happens to be valid YAML, both parse happily and resolve
    # `.name`, so a bare `name: integrate` sitting in a file's BODY would satisfy
    # the value probe. The two checks mirror `verify-skills.sh`'s `head -n 1` test
    # and its `frontmatter_is_closed`, which remains canonical for layout.
    #
    # VALUES are resolved by yq rather than re-implemented. This section already
    # hard-requires yq v4 for the guarded update, so the detector may assume it.
    # The hand-rolled grammar this replaces had to learn YAML one finding at a
    # time — quoted scalars, block-scalar headers, chomping and indentation
    # indicators in either order, the null spellings, and comments composing with
    # every one of them — and each round closed an instance while the next spelling
    # waited. A parser already knows the whole grammar, so that family of findings
    # ends here rather than being enumerated further.
    # `tag == "!!str"` is the load-bearing part: it is what makes `null`, `~`, `[]`,
    # `{ }`, numbers, and booleans fail, which is precisely the "reads like a value,
    # is not one" set the hand-written reject list was chasing.
    #
    # A yq failure — malformed YAML, or an invalid header like `|0` — answers false,
    # so no waiver. That is the safe direction, and unlike the ignore probes it is
    # deliberately NOT an exit-2 "cannot tell" condition: a SKILL.md that does not
    # parse is a definite answer, namely that this is not a valid skills source.
    # Every probe sits in the `if` condition, where a non-zero exit selects the
    # else-branch instead of tripping errexit — these are questions about the repo,
    # not failures.
    #
    # What this still CANNOT prove, plainly: runtime behavior. A read-only stage
    # must not render or execute the repo under update, so every probe above is
    # static, and a tree that passes could still hold a helper that is broken when
    # run — or one deliberately forged to match these anchors, since any static
    # shape can be reproduced by something that does nothing. Issue 336 accepts
    # that residual explicitly. What the probes buy is the accidental case they
    # were written for: a stub, a stripped tree, or a half-vendored copy no longer
    # waives three guards by looking right from a distance.
    # The asset probe set is check-codex-cloud-review.sh (the classifier's static
    # interface) and require-marker.sh (its marker dependency). Together with the
    # entry-point checks below, they identify the native source; they do not verify
    # a complete vendor or the behavior of any asset. The classifier itself sources
    # asset-freshness.sh and trusted-registry.sh; a vendor missing either cannot run
    # it, even though this probe still identifies the source. Other prescribed assets are
    # deliberately excluded because their presence is not needed for this identity
    # test. Review this list whenever the procedures prescribe a new asset:
    # BEGIN unprobed procedure assets
    # dev-flow-support/assets/dev-flow-exit.mjs — stage exit calculation
    # dev-flow-support/assets/dev-flow-exit.sh — stage exit wrapper
    # dev-flow-support/assets/devflow-policy.mjs — policy resolution
    # dev-flow-support/assets/lib/merge-base-policy.sh — merge-base policy loading
    # dev-flow-support/assets/lib/review-instructions/README.md — local finder documentation unrelated to the classifier and marker
    # dev-flow-support/assets/lib/toml-lite.mjs — policy parsing
    # dev-flow-support/assets/render-dev-flow.mjs — run record rendering
    # dev-flow-support/assets/render-dev-flow.sh — rendering wrapper
    # dev-flow-support/assets/run-record.mjs — run record management
    # dev-flow-support/assets/stage-labels.mjs — stage and activity label projection
    # dev-flow-support/assets/schemas/run.schema.json — run record schema
    # dev-flow-support/assets/settle-wait.sh — settlement polling
    # dev-flow-support/assets/validate-result-schemas.mjs — result validation
    # implement/assets/record-implementer.sh — implementer record management
    # integrate/assets/ci-failure-sightings.mjs — read-only CI failure history before a re-run
    # integrate/assets/drive-codex-cycle.sh — owner-only cycle orchestration writes
    # integrate/assets/drive-handoff.sh — owner-only handoff writes after an integrator result
    # integrate/assets/gh-ro.sh — GitHub read operations
    # integrate/assets/gh-write-broker.sh — GitHub write operations
    # integrate/assets/promote.sh — promotion procedure
    # integrate/assets/readiness-gate.sh — handoff evaluation
    # integrate/assets/trusted-registry.sh — registry validation
    # integrate/assets/update-branch.sh — branch catch-up
    # orchestrate/assets/consumer-pin-audit.sh — consumer pin audit
    # orchestrate/assets/dispatch-preflight.mjs — dispatch preflight prerequisite (not part of the classifier/marker source identity probe)
    # orchestrate/assets/settle-wait.sh — orchestrator settlement polling
    # track-work/assets/file-review-finding.sh — finding tracking
    # track-work/assets/lifecycle-labels.sh — lifecycle label transitions
    # END unprobed procedure assets
    SKILLS_SOURCE_CLASSIFIER="ai/skills/universal/integrate/assets/check-codex-cloud-review.sh"
    SKILLS_SOURCE_MARKER="ai/skills/universal/integrate/assets/require-marker.sh"
    SKILLS_SOURCE_INTEGRATE_SKILL="ai/skills/universal/integrate/SKILL.md"
    # Match a POSIX ERE against the helper's code only: leading whitespace stripped,
    # every comment line dropped. Called only after the `-f` test on
    # $SKILLS_SOURCE_CLASSIFIER in the `if` condition below passes.
    #
    # It is one awk pass over the file, deliberately NOT a pipeline. The obvious
    # `sed | grep -v | grep -qE` form is broken under `pipefail`: `grep -q` exits at
    # the first match, the upstream stages die of SIGPIPE (141), and the whole
    # pipeline then reports failure — so on a real classifier, where every anchor
    # matches early, every probe "fails" and the waiver is denied to exactly the
    # repo it exists for. This asset runs without `pipefail` (see its header), but
    # this probe is safe under it anyway because there is no pipe. awk owns the input,
    # so the early `exit` costs nothing and still runs END.
    # The pattern arrives through the environment rather than `-v`, which would
    # escape-process it and mangle the `\)` in the case-arm anchors.
    classifier_code_has() {
        CLASSIFIER_PROBE="$1" awk '
    BEGIN { pat = ENVIRON["CLASSIFIER_PROBE"] }
    { line = $0; sub(/^[[:space:]]*/, "", line) }
    line ~ /^#/ { next }
    line ~ pat { found = 1; exit }
    END { exit found ? 0 : 1 }
  ' "$SKILLS_SOURCE_CLASSIFIER"
    }
    # The entry point must be a REGULAR file, proven from the index the same way
    # the classifier path is: `git ls-files --stage` reports the tracked mode, and
    # only `100644`/`100755` are regular blobs. A `120000` is a symlink, which
    # `verify-skills.sh` also refuses by finding skills with `-type f` — a symlinked
    # SKILL.md resolves fine in this checkout and can dangle in a fresh clone, or
    # point outside the skill tree entirely. Checked before the frontmatter awk,
    # which would happily read straight through the link.
    classifier_skill_is_regular_file() {
        case "$(git ls-files --stage -- "$SKILLS_SOURCE_INTEGRATE_SKILL" 2>/dev/null | cut -c1-6)" in
        100644 | 100755) return 0 ;;
        esac
        return 1
    }
    classifier_skill_frontmatter_ok() {
        awk '
    NR == 1 && $0 != "---" { exit }
    $0 == "---" { fence++ }
    END { exit (fence >= 2) ? 0 : 1 }
  ' "$SKILLS_SOURCE_INTEGRATE_SKILL" &&
            yq --front-matter=extract -e '
      ((.name | tag) == "!!str") and (.name == "integrate") and
      ((.description | tag) == "!!str") and (.description != "")
    ' "$SKILLS_SOURCE_INTEGRATE_SKILL" >/dev/null 2>&1
    }
    if [ -f "$SKILLS_SOURCE_MARKER" ] &&
        [ "$(git ls-files --stage -- "$SKILLS_SOURCE_MARKER" 2>/dev/null | cut -c1-6)" = "100755" ] &&
        [ -f "$SKILLS_SOURCE_CLASSIFIER" ] &&
        [ "$(git ls-files --stage -- "$SKILLS_SOURCE_CLASSIFIER" 2>/dev/null | cut -c1-6)" = "100755" ] &&
        git ls-files --error-unmatch -- "$SKILLS_SOURCE_INTEGRATE_SKILL" >/dev/null 2>&1 &&
        classifier_skill_is_regular_file &&
        classifier_skill_frontmatter_ok &&
        classifier_code_has '^reserve\)' &&
        classifier_code_has '^attach\)' &&
        classifier_code_has '^check\)' &&
        classifier_code_has '^show\)' &&
        classifier_code_has '^reap\)' &&
        classifier_code_has '^emit pending ' &&
        classifier_code_has '^exit 11$' &&
        classifier_code_has '^emit escalate ' &&
        classifier_code_has '^exit 13$'; then
        SHIPS_CLASSIFIER_NATIVELY=true
    else
        SHIPS_CLASSIFIER_NATIVELY=false
    fi
    # <<< classifier-detector <<<
    # >>> guarded-render-variables >>>
    if test -e "$REVIEWED_DATA"; then
        yq -e \
            'tag == "!!map" and
     ([.[] | select(. == "__REVIEW_REQUIRED__")] | length == 0)' \
            "$REVIEWED_DATA" >/dev/null ||
            {
                echo "review every existing entry and replace all __REVIEW_REQUIRED__ values" >&2
                exit 1
            }
        USE_FOREMAN="$(yq -r '.use_foreman' "$REVIEWED_DATA")"
        USE_CODEX_REVIEW="$(yq -r '.use_codex_review' "$REVIEWED_DATA")"
        USE_CODEX_CLOUD_REVIEW="$(
            yq -r '.use_codex_cloud_review // false' "$REVIEWED_DATA"
        )"
        USE_SKILLS_SYNC="$(yq -r '.use_skills_sync' "$REVIEWED_DATA")"
        USE_CODERABBIT="$(yq -r '.use_coderabbit' "$REVIEWED_DATA")"
        USE_CODEQL="$(yq -r '.use_codeql' "$REVIEWED_DATA")"
        CODEQL_LANGUAGES="$(yq -o=json -I=0 '.codeql_languages' "$REVIEWED_DATA")"
    else
        if [ "${USE_CODEQL+x}" != x ]; then
            yq -e 'has("use_codeql") and (.use_codeql | tag == "!!bool")' \
                .copier-answers.yml >/dev/null ||
                {
                    echo "use_codeql must be a boolean in .copier-answers.yml" >&2
                    exit 1
                }
            USE_CODEQL="$(yq -r '.use_codeql' .copier-answers.yml)"
        fi
        : "${CODEQL_LANGUAGES:=$(yq -o=json -I=0 '.codeql_languages // []' .copier-answers.yml)}"
        : "${USE_FOREMAN:=$(yq -r '.use_foreman // false' .copier-answers.yml)}"
        : "${USE_CODEX_REVIEW:=$(yq -r '.use_codex_review // false' .copier-answers.yml)}"
        : "${USE_CODEX_CLOUD_REVIEW:=$(yq -r '.use_codex_cloud_review // false' .copier-answers.yml)}"
        : "${USE_SKILLS_SYNC:=$(yq -r '.use_skills_sync // false' .copier-answers.yml)}"
        : "${USE_CODERABBIT:=$(yq -r '.use_coderabbit // false' .copier-answers.yml)}"
    fi
    case "$USE_FOREMAN" in true | false) ;; *)
        echo "USE_FOREMAN must be true or false" >&2
        exit 1
        ;;
    esac
    case "$USE_CODEX_REVIEW" in true | false) ;; *)
        echo "USE_CODEX_REVIEW must be true or false" >&2
        exit 1
        ;;
    esac
    case "$USE_CODEX_CLOUD_REVIEW" in true | false) ;; *)
        echo "USE_CODEX_CLOUD_REVIEW must be true or false" >&2
        exit 1
        ;;
    esac
    case "$USE_SKILLS_SYNC" in true | false) ;; *)
        echo "USE_SKILLS_SYNC must be true or false" >&2
        exit 1
        ;;
    esac
    [ "$USE_CODEX_CLOUD_REVIEW" != "true" ] || [ "$USE_CODEX_REVIEW" = "true" ] ||
        {
            echo "use_codex_cloud_review requires use_codex_review" >&2
            exit 1
        }
    [ "$USE_CODEX_CLOUD_REVIEW" != "true" ] || [ "$USE_SKILLS_SYNC" = "true" ] ||
        [ "$SHIPS_CLASSIFIER_NATIVELY" = "true" ] ||
        {
            echo "use_codex_cloud_review requires use_skills_sync (waived when this repo ships the classifier natively at $SKILLS_SOURCE_CLASSIFIER)" >&2
            exit 1
        }
    case "$USE_CODERABBIT" in true | false) ;; *)
        echo "USE_CODERABBIT must be true or false" >&2
        exit 1
        ;;
    esac
    if [ "$USE_CODEQL" = "false" ]; then
        CODEQL_LANGUAGES='[]'
    elif [ "$USE_CODEQL" != "true" ] ||
        ! printf '%s\n' "$CODEQL_LANGUAGES" |
        yq -e '(tag == "!!seq") and (length > 0) and
      ([.[] | select(. != "javascript-typescript" and . != "python")] | length == 0)' - >/dev/null; then
        echo "CODEQL_LANGUAGES must be a nonempty YAML list of supported first-party languages" >&2
        exit 1
    fi
    CODEQL_LANGUAGES="$(
        printf '%s\n' "$CODEQL_LANGUAGES" | yq -o=json -I=0 '.'
    )"
    # <<< guarded-render-variables <<<
    # >>> active-question-discovery >>>
    DISCOVERY_DATA="$GUARDED_STATE/discovery-data.yml"
    DISCOVERY_LOG="$GUARDED_STATE/discovery-copier.log"
    DISCOVERY_ADMITTED_LOG="$GUARDED_STATE/discovery-copier-admitted.log"
    : >"$GUARDED_STATE/active-target-questions"
    if test -e "$REVIEWED_DATA"; then
        yq -r 'keys | .[]' "$REVIEWED_DATA" |
            LC_ALL=C sort -u >"$GUARDED_STATE/reviewed-data-keys" ||
            {
                echo "failed to list reviewed data keys" >&2
                exit 1
            }
    else
        : >"$GUARDED_STATE/reviewed-data-keys"
    fi
    DISCOVERY_STABLE=false
    for DISCOVERY_ROUND in 1 2 3 4 5 6 7 8 9 10; do
        # Admit every reviewed key the prior pass did not mark active, so a question
        # gated on a newly active answer renders with its reviewed value. A render is
        # accepted only when every admitted key is active in it.
        LC_ALL=C comm -23 \
            "$GUARDED_STATE/reviewed-data-keys" \
            "$GUARDED_STATE/active-target-questions" \
            >"$GUARDED_STATE/discovery-admitted-keys" ||
            {
                echo "failed to derive admitted reviewed keys" >&2
                exit 1
            }
        rm -f "$DISCOVERY_ADMITTED_LOG"
        while :; do
            LC_ALL=C sort -u \
                "$GUARDED_STATE/active-target-questions" \
                "$GUARDED_STATE/discovery-admitted-keys" \
                >"$GUARDED_STATE/discovery-seed-keys" ||
                {
                    echo "failed to derive discovery seed keys" >&2
                    exit 1
                }
            ACTIVE_REVIEWED="$GUARDED_STATE/active-reviewed-data.yml"
            printf '%s\n' '{}' >"$ACTIVE_REVIEWED" ||
                {
                    echo "failed to initialize active reviewed data" >&2
                    exit 1
                }
            if test -e "$REVIEWED_DATA"; then
                while IFS= read -r ACTIVE_KEY; do
                    if ACTIVE_KEY="$ACTIVE_KEY" \
                        yq -e 'has(strenv(ACTIVE_KEY))' "$REVIEWED_DATA" >/dev/null; then
                        ACTIVE_VALUE="$(
                            ACTIVE_KEY="$ACTIVE_KEY" \
                                yq -o=json -I=0 '.[strenv(ACTIVE_KEY)]' "$REVIEWED_DATA"
                        )" &&
                            ACTIVE_KEY="$ACTIVE_KEY" ACTIVE_VALUE="$ACTIVE_VALUE" \
                                yq -i \
                                '.[strenv(ACTIVE_KEY)] = (strenv(ACTIVE_VALUE) | from_json)' \
                                "$ACTIVE_REVIEWED" ||
                            {
                                echo "failed to select active reviewed value" >&2
                                exit 1
                            }
                    fi
                done <"$GUARDED_STATE/discovery-seed-keys"
            fi
            DISCOVERY_CANDIDATE="$(mktemp "$GUARDED_STATE/discovery-data.XXXXXX")" ||
                {
                    echo "failed to create discovery-data candidate" >&2
                    exit 1
                }
            yq eval-all \
                'select(fileIndex == 0) * select(fileIndex == 1)' \
                "$ORIGINAL_DATA" "$ACTIVE_REVIEWED" >"$DISCOVERY_CANDIDATE" ||
                {
                    rm -f "$DISCOVERY_CANDIDATE"
                    echo "failed to merge discovery answers" >&2
                    exit 1
                }
            mv "$DISCOVERY_CANDIDATE" "$DISCOVERY_DATA" ||
                {
                    rm -f "$DISCOVERY_CANDIDATE"
                    echo "failed to publish discovery answers" >&2
                    exit 1
                }
            TARGET_DISCOVERY="$(mktemp -d -t copier-target-discovery-XXXXXX)" ||
                {
                    echo "failed to create target discovery directory" >&2
                    exit 1
                }
            if ! run_guarded_copier copy --trust --defaults --skip-tasks \
                --vcs-ref="$HARMON_INIT_COMMIT" \
                --data-file="$DISCOVERY_DATA" \
                "$HARMON_INIT_SOURCE" "$TARGET_DISCOVERY" >"$DISCOVERY_LOG" 2>&1; then
                rm -rf "$TARGET_DISCOVERY"
                if test -s "$GUARDED_STATE/discovery-admitted-keys"; then
                    # Keep this render's diagnostic: it names the question the reviewed
                    # data really lacks. Then retry with only the prior pass's active keys.
                    mv "$DISCOVERY_LOG" "$DISCOVERY_ADMITTED_LOG" ||
                        {
                            echo "failed to keep the admitted discovery diagnostic" >&2
                            exit 1
                        }
                    : >"$GUARDED_STATE/discovery-admitted-keys"
                    continue
                fi
                if test -e "$DISCOVERY_ADMITTED_LOG"; then
                    echo "Copier rejected this round's answers with reviewed keys admitted (output: $DISCOVERY_ADMITTED_LOG):" >&2
                    grep -F 'Validation error for question' "$DISCOVERY_ADMITTED_LOG" >&2 ||
                        tail -n 20 "$DISCOVERY_ADMITTED_LOG" >&2
                    echo "and with only the prior round's active keys:" >&2
                fi
                grep -F 'Validation error for question' "$DISCOVERY_LOG" >&2 ||
                    tail -n 20 "$DISCOVERY_LOG" >&2
                echo "target question discovery failed in round $DISCOVERY_ROUND (Copier output: $DISCOVERY_LOG)" >&2
                echo "if a reviewed answer activates a question whose validator rejects its default, add an approved value for that question to $REVIEWED_DATA, remove keys for questions that are no longer active, then rerun discovery" >&2
                exit 1
            fi
            yq -r 'keys | .[] | select(test("^_") | not)' \
                "$TARGET_DISCOVERY/.copier-answers.yml" |
                LC_ALL=C sort -u >"$GUARDED_STATE/active-target-questions.next" ||
                {
                    echo "failed to derive active target questions" >&2
                    exit 1
                }
            LC_ALL=C comm -12 \
                "$GUARDED_STATE/discovery-admitted-keys" \
                "$GUARDED_STATE/active-target-questions.next" \
                >"$GUARDED_STATE/discovery-admitted-active" ||
                {
                    echo "failed to check admitted reviewed keys" >&2
                    exit 1
                }
            if cmp -s \
                "$GUARDED_STATE/discovery-admitted-keys" \
                "$GUARDED_STATE/discovery-admitted-active"; then
                break
            fi
            # An admitted key is inactive here: drop it and render again, so no
            # inactive question's value is passed into an accepted render.
            rm -rf "$TARGET_DISCOVERY"
            mv \
                "$GUARDED_STATE/discovery-admitted-active" \
                "$GUARDED_STATE/discovery-admitted-keys" ||
                {
                    echo "failed to narrow admitted reviewed keys" >&2
                    exit 1
                }
        done
        if cmp -s \
            "$GUARDED_STATE/active-target-questions" \
            "$GUARDED_STATE/active-target-questions.next"; then
            rm -f "$GUARDED_STATE/active-target-questions.next"
            DISCOVERY_STABLE=true
            break
        fi
        mv \
            "$GUARDED_STATE/active-target-questions.next" \
            "$GUARDED_STATE/active-target-questions" ||
            {
                echo "failed to advance active question discovery" >&2
                exit 1
            }
    done
    test "$DISCOVERY_STABLE" = true ||
        {
            echo "active question discovery did not converge in 10 rounds" >&2
            exit 1
        }
    # <<< active-question-discovery <<<
    LC_ALL=C comm -12 \
        "$GUARDED_STATE/new-question-candidates" \
        "$GUARDED_STATE/active-target-questions" \
        >"$GUARDED_STATE/active-new-questions" ||
        {
            echo "failed to derive active new questions" >&2
            exit 1
        }
    {
        cat "$GUARDED_STATE/active-new-questions"
        printf '%s\n' \
            use_foreman use_codex_review use_codex_cloud_review use_skills_sync \
            use_coderabbit use_codeql codeql_languages
        if [ "$USE_CODEX_CLOUD_REVIEW" = "true" ]; then
            printf '%s\n' skill_categories
        fi
    } |
        LC_ALL=C sort -u |
        LC_ALL=C comm -12 - "$GUARDED_STATE/active-target-questions" \
            >"$GUARDED_STATE/reviewed-keys" ||
        {
            echo "failed to derive the complete active review set" >&2
            exit 1
        }
    for CAPABILITY_KEY in \
        use_foreman use_codex_review use_skills_sync use_coderabbit use_codeql codeql_languages; do
        grep -qxF "$CAPABILITY_KEY" "$GUARDED_STATE/reviewed-keys" ||
            {
                echo "required capability question is not active: $CAPABILITY_KEY" >&2
                exit 1
            }
    done
    # skill_categories is a conditional question activated by use_skills_sync, so a
    # skills-source repo running with use_skills_sync=false (native classifier) has
    # it inactive by design. Require it active only when the sync/universal path is
    # what installs the classifier — the same carve-out the later guards apply.
    if [ "$USE_CODEX_CLOUD_REVIEW" = "true" ] && [ "$SHIPS_CLASSIFIER_NATIVELY" != "true" ]; then
        grep -qxF skill_categories "$GUARDED_STATE/reviewed-keys" ||
            {
                echo "required skill_categories question is not active" >&2
                exit 1
            }
    fi
    find "$TARGET_DISCOVERY" \( -type f -o -type l \) -print |
        sed "s#^$TARGET_DISCOVERY/##" |
        LC_ALL=C sort -u >"$GUARDED_STATE/target-managed-paths" ||
        {
            echo "failed to inventory target render paths" >&2
            exit 1
        }
    if test -e "$REVIEWED_DATA"; then
        REVIEWED_KEYSET_OID="$(
            yq -r 'keys | .[]' "$REVIEWED_DATA" |
                LC_ALL=C sort -u |
                git hash-object --stdin
        )" ||
            {
                echo "failed to hash the reviewed keyset" >&2
                exit 1
            }
    else
        REVIEWED_KEYSET_OID=""
    fi
    REQUIRED_KEYSET_OID="$(
        git hash-object "$GUARDED_STATE/reviewed-keys"
    )"
    if ! test -e "$REVIEWED_DATA" ||
        test "$REVIEWED_KEYSET_OID" != "$REQUIRED_KEYSET_OID"; then
        REVIEWED_CANDIDATE="$(mktemp "$GUARDED_STATE/reviewed-data.XXXXXX")" ||
            {
                echo "failed to create reviewed-data candidate" >&2
                exit 1
            }
        printf '%s\n' '{}' >"$REVIEWED_CANDIDATE" ||
            {
                rm -f "$REVIEWED_CANDIDATE"
                echo "failed to initialize reviewed-data candidate" >&2
                exit 1
            }
        while IFS= read -r REVIEWED_KEY; do
            if ! REVIEWED_KEY="$REVIEWED_KEY" yq -i \
                '.[strenv(REVIEWED_KEY)] = "__REVIEW_REQUIRED__"' \
                "$REVIEWED_CANDIDATE"; then
                rm -f "$REVIEWED_CANDIDATE"
                echo "failed to seed reviewed question: $REVIEWED_KEY" >&2
                exit 1
            fi
        done <"$GUARDED_STATE/reviewed-keys"
        if ! USE_FOREMAN="$USE_FOREMAN" \
            USE_CODEX_REVIEW="$USE_CODEX_REVIEW" \
            USE_CODEX_CLOUD_REVIEW="$USE_CODEX_CLOUD_REVIEW" \
            USE_SKILLS_SYNC="$USE_SKILLS_SYNC" \
            USE_CODERABBIT="$USE_CODERABBIT" \
            USE_CODEQL="$USE_CODEQL" \
            CODEQL_LANGUAGES="$CODEQL_LANGUAGES" \
            yq -i \
            '.use_foreman = (strenv(USE_FOREMAN) == "true") |
       .use_codex_review = (strenv(USE_CODEX_REVIEW) == "true") |
       .use_skills_sync = (strenv(USE_SKILLS_SYNC) == "true") |
       .use_coderabbit = (strenv(USE_CODERABBIT) == "true") |
       .use_codeql = (strenv(USE_CODEQL) == "true") |
       .codeql_languages = (strenv(CODEQL_LANGUAGES) | from_json)' \
            "$REVIEWED_CANDIDATE"; then
            rm -f "$REVIEWED_CANDIDATE"
            echo "failed to seed reviewed capability answers" >&2
            exit 1
        fi
        if grep -qxF use_codex_cloud_review "$GUARDED_STATE/reviewed-keys" &&
            ! USE_CODEX_CLOUD_REVIEW="$USE_CODEX_CLOUD_REVIEW" \
                yq -i \
                '.use_codex_cloud_review =
          (strenv(USE_CODEX_CLOUD_REVIEW) == "true")' \
                "$REVIEWED_CANDIDATE"; then
            rm -f "$REVIEWED_CANDIDATE"
            echo "failed to seed reviewed Codex cloud answer" >&2
            exit 1
        fi
        mv "$REVIEWED_CANDIDATE" "$REVIEWED_DATA" ||
            {
                rm -f "$REVIEWED_CANDIDATE"
                echo "failed to publish reviewed data" >&2
                exit 1
            }
        echo "the active question set changed; review every key in $REVIEWED_DATA, replace all __REVIEW_REQUIRED__ values, then rerun discovery" >&2
        exit 1
    fi
    while IFS= read -r REVIEWED_KEY; do
        REVIEWED_KEY="$REVIEWED_KEY" yq -e \
            'has(strenv(REVIEWED_KEY)) and
     .[strenv(REVIEWED_KEY)] != "__REVIEW_REQUIRED__"' \
            "$REVIEWED_DATA" >/dev/null ||
            {
                echo "missing explicit reviewed value for $REVIEWED_KEY" >&2
                exit 1
            }
    done <"$GUARDED_STATE/reviewed-keys"
    USE_FOREMAN="$(yq -r '.use_foreman' "$REVIEWED_DATA")"
    USE_CODEX_REVIEW="$(yq -r '.use_codex_review' "$REVIEWED_DATA")"
    USE_CODEX_CLOUD_REVIEW="$(
        yq -r '.use_codex_cloud_review // false' "$REVIEWED_DATA"
    )"
    USE_SKILLS_SYNC="$(yq -r '.use_skills_sync' "$REVIEWED_DATA")"
    SKILL_CATEGORIES="$(yq -o=json -I=0 '.skill_categories // []' "$REVIEWED_DATA")"
    USE_CODERABBIT="$(yq -r '.use_coderabbit' "$REVIEWED_DATA")"
    USE_CODEQL="$(yq -r '.use_codeql' "$REVIEWED_DATA")"
    CODEQL_LANGUAGES="$(yq -o=json -I=0 '.codeql_languages' "$REVIEWED_DATA")"
    case "$USE_FOREMAN" in true | false) ;; *)
        echo "reviewed use_foreman must be boolean" >&2
        exit 1
        ;;
    esac
    case "$USE_CODEX_REVIEW" in true | false) ;; *)
        echo "reviewed use_codex_review must be boolean" >&2
        exit 1
        ;;
    esac
    case "$USE_CODEX_CLOUD_REVIEW" in true | false) ;; *)
        echo "reviewed use_codex_cloud_review must be boolean" >&2
        exit 1
        ;;
    esac
    case "$USE_SKILLS_SYNC" in true | false) ;; *)
        echo "reviewed use_skills_sync must be boolean" >&2
        exit 1
        ;;
    esac
    [ "$USE_CODEX_CLOUD_REVIEW" != "true" ] || [ "$USE_CODEX_REVIEW" = "true" ] ||
        {
            echo "use_codex_cloud_review requires use_codex_review" >&2
            exit 1
        }
    [ "$USE_CODEX_CLOUD_REVIEW" != "true" ] || [ "$USE_SKILLS_SYNC" = "true" ] ||
        [ "$SHIPS_CLASSIFIER_NATIVELY" = "true" ] ||
        {
            echo "use_codex_cloud_review requires use_skills_sync (waived when this repo ships the classifier natively at $SKILLS_SOURCE_CLASSIFIER)" >&2
            exit 1
        }
    [ "$USE_CODEX_CLOUD_REVIEW" != "true" ] || [ "$SHIPS_CLASSIFIER_NATIVELY" = "true" ] ||
        printf '%s\n' "$SKILL_CATEGORIES" | yq -e 'contains(["universal"])' - >/dev/null ||
        {
            echo "use_codex_cloud_review requires the universal skill category (waived when this repo ships the classifier natively at $SKILLS_SOURCE_CLASSIFIER)" >&2
            exit 1
        }
    case "$USE_CODERABBIT" in true | false) ;; *)
        echo "reviewed use_coderabbit must be boolean" >&2
        exit 1
        ;;
    esac
    case "$USE_CODEQL" in true | false) ;; *)
        echo "reviewed use_codeql must be boolean" >&2
        exit 1
        ;;
    esac
    guarded_update_discover_floors || exit 1
    printf '%s\n' "$TARGET_DISCOVERY" >"$GUARDED_STATE/target-discovery-path" ||
        {
            echo "failed to record the converged target render" >&2
            exit 1
        }
}

# The one guard the rehearse and present entry points add to the moved code
# (challenge-r1-codex-adversarial-1, #2042). In the Markdown both ran in the
# shell that had just run a converged discover; as their own processes they can
# be started after a refused one. The rehearsal's first read of TARGET_DISCOVERY
# is a pipeline stage, so nounset alone does not stop it, and the scratch update
# would run on sentinel data and freeze that snapshot for every rerun. The
# recorded render must also still exist (challenge-r2-codex-adversarial-1): the
# same pipelined read swallows a missing directory and freezes an empty
# render-ignore-files. present would freeze reviewed-data-oid over the same
# unreviewed data, and every later edit would then read as a changed preview.
guarded_update_require_converged() { # guarded_update_require_converged <step>
    test -d "${TARGET_DISCOVERY:-}" ||
        {
            echo "discover has not converged; rerun assets/guarded-update.sh discover until it does, then $1" >&2
            exit 1
        }
    test -f "$REVIEWED_DATA" &&
        yq -e '[.[] | select(. == "__REVIEW_REQUIRED__")] | length == 0' \
            "$REVIEWED_DATA" >/dev/null ||
        {
            echo "$REVIEWED_DATA still holds __REVIEW_REQUIRED__ values; review them and rerun discover before $1" >&2
            exit 1
        }
}

guarded_update_rehearse() {
    guarded_update_load || exit 1
    guarded_update_require_converged rehearse
    if ! test -e "$GUARDED_STATE/ignored-snapshot-ready"; then
        BASELINE_DISCOVERY="$(mktemp -d -t copier-baseline-discovery-XXXXXX)" ||
            {
                echo "failed to create baseline discovery directory" >&2
                exit 1
            }
        run_guarded_copier copy --trust --defaults --skip-tasks \
            --vcs-ref="$RECORDED_COMMIT" \
            --data-file="$ORIGINAL_DATA" \
            "$HARMON_INIT_SOURCE" "$BASELINE_DISCOVERY" ||
            {
                echo "baseline path discovery failed" >&2
                exit 1
            }
        find "$BASELINE_DISCOVERY" \( -type f -o -type l \) -print |
            sed "s#^$BASELINE_DISCOVERY/##" |
            LC_ALL=C sort -u >"$GUARDED_STATE/baseline-managed-paths" ||
            {
                echo "failed to inventory baseline render paths" >&2
                exit 1
            }
        cat \
            "$GUARDED_STATE/baseline-managed-paths" \
            "$GUARDED_STATE/target-managed-paths" |
            LC_ALL=C sort -u >"$GUARDED_STATE/managed-paths" ||
            {
                echo "failed to inventory guarded render paths" >&2
                exit 1
            }
        : >"$GUARDED_STATE/ignored-managed-paths"
        : >"$GUARDED_STATE/ignored-existing-paths"
        : >"$GUARDED_STATE/ignored-absent-paths"
        while IFS= read -r MANAGED_PATH; do
            case "$MANAGED_PATH" in
            "" | /* | ../* | */../*)
                echo "unsafe managed path: $MANAGED_PATH" >&2
                exit 1
                ;;
            esac
            if git check-ignore -q -- "$MANAGED_PATH"; then
                printf '%s\n' "$MANAGED_PATH" \
                    >>"$GUARDED_STATE/ignored-managed-paths"
                if test -e "$MANAGED_PATH" || test -L "$MANAGED_PATH"; then
                    test ! -d "$MANAGED_PATH" || test -L "$MANAGED_PATH" ||
                        {
                            echo "ignored managed path is an unsupported directory: $MANAGED_PATH" >&2
                            exit 1
                        }
                    printf '%s\n' "$MANAGED_PATH" \
                        >>"$GUARDED_STATE/ignored-existing-paths"
                else
                    printf '%s\n' "$MANAGED_PATH" \
                        >>"$GUARDED_STATE/ignored-absent-paths"
                fi
            fi
        done <"$GUARDED_STATE/managed-paths"
        # >>> nonadoption-classify >>>
        # OBSERVE the apply; do not model it. Earlier revisions of this block
        # re-implemented copier's adoption semantics in shell — three-way-merge
        # reasoning, `_skip_if_exists` glob matching, `.yml`/`.yaml` twin rules — and
        # every single defect found in six rounds of review was the model disagreeing
        # with copier rather than the shell being wrong. A model of someone else's
        # apply has no upper bound on how many ways it can be subtly false.
        #
        # So: copy the repo, run the SAME update against the copy, and diff before
        # against after. What copier does to the scratch is what it will do here, and
        # the classification below is a recording of it rather than a prediction about
        # it. §4 then re-checks the prediction against the real apply and fails closed
        # on any divergence, which is the only remaining way this can be wrong.
        #
        # $REVIEWED_DATA is fully validated before this block: discover's seeding path
        # exits non-zero and its review loop rejects any key still holding
        # `__REVIEW_REQUIRED__`, and this entry point's guard refuses to start unless
        # discover converged and no such key stands. Reaching here means the payload
        # the real update will use is the payload this rehearsal uses.
        # `-type f -o -type l` is the file-or-symlink predicate applied wholesale: a
        # DIRECTORY at a rendered file's path simply never appears, which is the
        # correct answer to "does the repo have this file". `.git` is pruned at any
        # depth, and the guarded state directory with it.
        nonadoption_inventory() {
            (cd "$1" && find . -name .git -prune -o -path "./$GUARDED_STATE" -prune -o \
                \( -type f -o -type l \) -print) |
                sed 's#^\./##' |
                LC_ALL=C sort -u
        }
        # A previous run's report and verdict must not survive into this one. Rollback
        # deletes $GUARDED_STATE but leaves the branch-keyed files in the git dir, so a
        # rollback-then-rerun that dies before persisting would hand §4 a clean verdict
        # describing a tree that no longer exists. Clear both here, at the one moment
        # that means "a new guarded run is starting" — and only this branch's, for the
        # same reason the persistence step is branch-keyed at all.
        NONADOPT_BRANCH="$(git branch --show-current)"
        test -n "$NONADOPT_BRANCH" ||
            {
                echo "detached HEAD: the guarded update needs a branch to key its report to" >&2
                exit 1
            }
        GUARDED_STALE_FLOORS="$(
            git rev-parse --path-format=absolute \
                --git-path "guarded-update-floors/$NONADOPT_BRANCH"
        )" || {
            echo "failed to resolve guarded-update-floors for this branch" >&2
            exit 1
        }
        rm -f -- "$GUARDED_STALE_FLOORS" ||
            {
                echo "failed to clear the stale guarded-update-floors entry" >&2
                exit 1
            }
        for NONADOPT_STALE_KEY in guarded-update-nonadoption guarded-update-reconciled; do
            NONADOPT_STALE_FILE="$(
                git rev-parse --path-format=absolute \
                    --git-path "$NONADOPT_STALE_KEY/$NONADOPT_BRANCH"
            )" || {
                echo "failed to resolve $NONADOPT_STALE_KEY for this branch" >&2
                exit 1
            }
            rm -f -- "$NONADOPT_STALE_FILE" ||
                {
                    echo "failed to clear the stale $NONADOPT_STALE_KEY entry" >&2
                    exit 1
                }
        done
        # The target's own copier.yml, frozen at the pinned commit — the config the
        # real update will obey.
        git -C "$GUARDED_TEMPLATE" show "$HARMON_INIT_COMMIT":copier.yml \
            >"$GUARDED_STATE/target-copier.yml" ||
            {
                echo "failed to read the target copier.yml" >&2
                exit 1
            }
        # MIGRATIONS MAKE THE REHEARSAL UNSAFE. `--skip-tasks` suppresses `_tasks` and
        # nothing else: copier 9.17.1 guards `_execute_tasks(self.template.tasks)` with
        # `skip_tasks` and runs `migration_tasks("before"/"after")` unguarded. Verified
        # by fixture — a `_migrations` command fired during an update run with exactly
        # the flags below, while `_tasks` did not. Migrations mutate the project and
        # must run exactly once, against the real repo; a rehearsal would run them a
        # second time, against a copy, with the real one still to come. So when the
        # target declares any, the rehearsal is refused and the report degrades to
        # inventory facts. harmon-init declares no `_migrations` today, so this stays
        # a guard rather than the normal path.
        yq -r '._migrations // [] | length' "$GUARDED_STATE/target-copier.yml" \
            >"$GUARDED_STATE/target-migration-count" ||
            {
                echo "failed to read _migrations from the target copier.yml" >&2
                exit 1
            }
        NONADOPT_MIGRATIONS="$(cat "$GUARDED_STATE/target-migration-count")"
        case "$NONADOPT_MIGRATIONS" in
        '' | *[!0-9]*)
            echo "could not determine the target's _migrations count" >&2
            exit 1
            ;;
        esac
        NONADOPT_REHEARSED=0
        if test "$NONADOPT_MIGRATIONS" -gt 0; then
            echo "target declares $NONADOPT_MIGRATIONS _migrations; skipping the rehearsal (migrations must run exactly once, against the real repo)" >&2
            echo "non-adoption classes will read unknown-until-apply and are resolved by the reconciliation in §2" >&2
        else
            NONADOPT_REHEARSED=1
        fi
        if test "$NONADOPT_REHEARSED" -eq 1; then
            NONADOPT_SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/copier-nonadoption-apply-XXXXXX")" ||
                {
                    echo "failed to create the scratch apply directory" >&2
                    exit 1
                }
            # macOS exposes the same temporary directory as both /var/folders/... and
            # /private/var/folders/.... Normalize before comparing the cloned git dir to
            # its scratch parent or the lexical containment check rejects a safe clone
            # (harmon-init#847).
            NONADOPT_SCRATCH="$(cd "$NONADOPT_SCRATCH" && pwd -P)" ||
                {
                    echo "failed to normalize the scratch apply directory" >&2
                    exit 1
                }
            # ZERO shared git metadata, via `git clone`. A linked worktree's `.git` is a
            # POINTER FILE, so copying it verbatim would leave the scratch operating on the
            # real worktree's index and object store — and copier's update runs
            # `git write-tree` in the subproject, so the rehearsal would stage into the
            # tree it is meant to observe from a distance. Cloning gives the scratch its
            # own admin directory outright, and cloning the WORKTREE path (not the common
            # git dir) checks out this worktree's branch, linked or not.
            #
            # The clone also *is* the index, which is the property that matters: copier's
            # deleted-path exclusion diffs the old render's tree against the SUBPROJECT'S
            # INDEX, and a clone reproduces it exactly — tracked-but-ignored files still
            # tracked, gitlinks still mode 160000 and uninitialized, filenames that look
            # like options carried as data. Every one of those was a defect in the
            # hand-built copy-init-add-commit construction this replaces, and each was
            # found by somebody thinking of a case rather than by the design excluding it.
            # §1 has already proved the worktree clean, so HEAD is the worktree.
            test -z "$(git status --porcelain)" ||
                {
                    echo "worktree not clean; the rehearsal would not reproduce the real index" >&2
                    exit 1
                }
            git clone --no-hardlinks --quiet . "$NONADOPT_SCRATCH/repo" ||
                {
                    echo "failed to clone the worktree for the scratch apply; inspect $NONADOPT_SCRATCH" >&2
                    exit 1
                }
            # Ignored files are untracked, so the clone does not carry them; overlay the
            # ones the TEMPLATE manages and this repo has. Unmanaged ignored content
            # (`node_modules`, `.venv`, `.terraform`) is left behind deliberately: it is in
            # neither render inventory, so it is not a path copier renders, excludes or
            # skips, and it is not in the index, so it cannot appear in the tree diff that
            # decides which paths were deleted. Nothing copier does can depend on it.
            #
            # Each name is prefixed `./` before it reaches `tar -T`: GNU tar treats a
            # leading `-` in a file list as an option, and these names come from the
            # template's own render inventory rather than from anything this recipe
            # controls.
            sed 's#^#./#' "$GUARDED_STATE/ignored-existing-paths" \
                >"$GUARDED_STATE/scratch-overlay-paths" ||
                {
                    echo "failed to derive the ignored-path overlay list" >&2
                    exit 1
                }
            if test -s "$GUARDED_STATE/scratch-overlay-paths"; then
                tar -cf "$NONADOPT_SCRATCH/overlay.tar" \
                    -T "$GUARDED_STATE/scratch-overlay-paths" ||
                    {
                        echo "failed to archive the managed ignored paths" >&2
                        exit 1
                    }
                (cd "$NONADOPT_SCRATCH/repo" && tar -xf "$NONADOPT_SCRATCH/overlay.tar") ||
                    {
                        echo "failed to overlay the managed ignored paths" >&2
                        exit 1
                    }
                rm -f "$NONADOPT_SCRATCH/overlay.tar" ||
                    {
                        echo "failed to remove the overlay archive" >&2
                        exit 1
                    }
            fi
            # The isolation invariant, asserted rather than assumed: the scratch's git dir
            # must live inside the scratch. If this ever fails the rehearsal is operating
            # on somebody else's repository.
            NONADOPT_SCRATCH_GITDIR="$(
                git -C "$NONADOPT_SCRATCH/repo" rev-parse --absolute-git-dir
            )" || {
                echo "failed to resolve the scratch git directory" >&2
                exit 1
            }
            case "$NONADOPT_SCRATCH_GITDIR" in
            "$NONADOPT_SCRATCH"/*) ;;
            *)
                echo "scratch repository shares git metadata with $NONADOPT_SCRATCH_GITDIR; refusing to rehearse" >&2
                exit 1
                ;;
            esac
            # BEFORE, taken from the SCRATCH and not from the real repo. Both sides of
            # every `comm` below must describe the same universe of paths, and the scratch
            # is deliberately a SUBSET of the worktree: the clone carries tracked content
            # and the overlay adds managed ignored paths, while unmanaged ignored content
            # (`node_modules`, `.venv`, `.terraform`) is left behind on purpose. Diffing
            # the real repo against the scratch therefore reported every one of those
            # thousands of files as deleted by the apply, and reconciliation then failed
            # against a real tree that still had them. Snapshotting the scratch on both
            # sides makes the two universes identical by construction rather than by a
            # filter somebody has to keep in step.
            #
            # The real repo's inventory is no longer an input to the rehearsal diff at all.
            # It never fed the classifier's repo-presence checks either — those go through
            # `nonadoption_path_present`, a direct `test -f`/`test -L` against the path —
            # so nothing else needs rescoping.
            nonadoption_inventory "$NONADOPT_SCRATCH/repo" \
                >"$GUARDED_STATE/apply-before-paths" ||
                {
                    echo "failed to inventory the scratch before the rehearsal" >&2
                    exit 1
                }
            # §2's real invocation, verbatim, plus `--skip-tasks` and an explicit
            # destination. Those are the ONLY two differences and both are deliberate:
            # tasks are side effects a rehearsal must not run, and the destination is what
            # makes it a rehearsal. Same wrapper, same `--vcs-ref`, same `--data-file`,
            # same `--trust --defaults`. If §2's flags ever change, change these with them
            # — a rehearsal of a different command predicts nothing.
            run_guarded_copier update --trust --defaults --skip-tasks \
                --vcs-ref="$HARMON_INIT_COMMIT" \
                --data-file="$REVIEWED_DATA" \
                "$NONADOPT_SCRATCH/repo" ||
                {
                    echo "scratch apply failed; the guarded update would fail the same way — inspect $NONADOPT_SCRATCH" >&2
                    exit 1
                }
            nonadoption_inventory "$NONADOPT_SCRATCH/repo" \
                >"$GUARDED_STATE/apply-after-paths" ||
                {
                    echo "failed to inventory the scratch apply result" >&2
                    exit 1
                }
            # What the apply actually did, as two sets. Collation is pinned on both the
            # sorts above and the comms here: `comm` rejects input it thinks is unsorted,
            # and an ambient UTF-8 locale disagrees with byte order on exactly the paths a
            # template ships.
            LC_ALL=C comm -13 \
                "$GUARDED_STATE/apply-before-paths" \
                "$GUARDED_STATE/apply-after-paths" \
                >"$GUARDED_STATE/apply-created" ||
                {
                    echo "failed to derive paths the apply created" >&2
                    exit 1
                }
            LC_ALL=C comm -23 \
                "$GUARDED_STATE/apply-before-paths" \
                "$GUARDED_STATE/apply-after-paths" \
                >"$GUARDED_STATE/apply-deleted" ||
                {
                    echo "failed to derive paths the apply deleted" >&2
                    exit 1
                }
        else
            # Degraded: no rehearsal, so no before/after pair and nothing for the comms
            # to compare. The candidate set falls back to the render inventories alone.
            : >"$GUARDED_STATE/apply-created"
            : >"$GUARDED_STATE/apply-deleted"
        fi
        # Everything either render ships, plus anything the apply touched that neither
        # does. The second half is belt and braces — copier writes rendered files and
        # its own answers file — but it costs one `cat` and means a path cannot escape
        # the report by being unrendered.
        cat \
            "$GUARDED_STATE/baseline-managed-paths" \
            "$GUARDED_STATE/target-managed-paths" \
            "$GUARDED_STATE/apply-created" \
            "$GUARDED_STATE/apply-deleted" |
            LC_ALL=C sort -u >"$GUARDED_STATE/nonadoption-candidates" ||
            {
                echo "failed to derive the candidate path set" >&2
                exit 1
            }
        # The one presence predicate, used for both sides of the comparison. `-L` is
        # not redundant: `-f` calls a dangling symlink absent, and a dangling link is
        # still a path the repo has.
        nonadoption_path_present() {
            test -f "$1/$2" || test -L "$1/$2"
        }
        # `--` because these patterns are template-controlled paths: a rendered file
        # named `-x` would otherwise be read as a grep option. The same reason the
        # overlay list is `./`-prefixed before it reaches tar. The three greps in
        # `nonadoption_reconcile` and `nonadoption_verify_verdict` need no `--`: their
        # patterns are literal prefixes (`reconciled: `, `report: `, `target-commit: `)
        # that cannot begin with a dash.
        nonadoption_in_set() {
            grep -qxF -- "$2" "$GUARDED_STATE/$1"
        }
        nonadoption_add_note() {
            if test "$NONADOPT_NOTE" = -; then
                NONADOPT_NOTE="$1"
            else
                NONADOPT_NOTE="$NONADOPT_NOTE; $1"
            fi
        }
        # diff-template.sh's `repo_variant` is the canonical .yml<->.yaml mapping; this
        # is the two-branch subset a path inventory needs. Prints the twin, or nothing
        # for a path that has none.
        nonadoption_twin_of() {
            case "$1" in
            *.yml) printf '%s\n' "${1%.yml}.yaml" ;;
            *.yaml) printf '%s\n' "${1%.yaml}.yml" ;;
            esac
        }
        # The `docs/`/`specs/` PROSE branch of diff-template.sh's `is_co_owned`, and
        # ONLY that branch. Change one, change the other — including the SHAPE: the
        # nested basename case is part of the contract, not a paraphrase. A
        # non-Markdown file under those trees is a build script, a config, or a
        # generated asset that nobody rewrote, so it is not prose and its absence is
        # unexplained non-adoption.
        #
        # The rest of `is_co_owned` is deliberately absent. Co-ownership is a CONTENT
        # exemption — the repo's prose is expected to differ from the template's — and
        # absence is not content. A missing `AGENTS.md`, `LICENSE`, `SECURITY.md`, or
        # `.devcontainer/config/zshrc` is a file the repo does not have and will never
        # be offered again; reading "the repo owns its prose" as "the repo meant to
        # delete it" invents a decision nobody made, which is the exact failure this
        # report exists to end. Those paths get table rows.
        #
        # diff-template.sh's OWNED class is likewise absent, and needs even less
        # apology than the rest of `is_co_owned`. That class is derived from the
        # template's `_skip_if_exists`, which copier consults ONLY when the path
        # exists: a declared path the repo lacks is rendered fresh by the very next
        # update, so it is neither frozen nor declined and it gets an ordinary table
        # row. Nothing here needs to know the declaration exists.
        #
        # This is a NOTE, not a filter, and §5 keeps it in the disposition TABLE. It
        # once routed a row to the compact list on the grounds that a repo carries tens
        # of documentation pages — but volume is not intent, and this note is the one
        # that establishes none: co-ownership explains why a file the repo HAS may
        # differ from the template's, and an absent file differs from nothing. Only
        # `ignored-policy`, `known-false-verified` and `gitkeep` send a row to the
        # list, because each of those records a decision somebody already made.
        nonadoption_is_doc_prose() {
            case "$1" in
            docs/* | specs/*)
                case "${1##*/}" in
                *.md) return 0 ;;
                esac
                ;;
            esac
            return 1
        }
        # The two ADR shapes diff-template.sh's `has_repo_equivalent` accepts, and only
        # those: a numbered or date-named `*-record-architecture-decisions.md`, or an
        # index.md/README.md-backed log holding at least one numbered or date-named ADR.
        # "Any ADR" is broader than the
        # documented evidence — `0002-use-postgres.md` says the repo writes ADRs, not
        # that it re-recorded the decision this seed records or keeps an indexed log,
        # and accepting it filtered the seed away on the strength of an unrelated file.
        nonadoption_has_adr_log() {
            NONADOPT_ADR_PRESENT=0
            for NONADOPT_ADR in docs/decisions/[0-9][0-9][0-9][0-9]-*.md; do
                test -f "$NONADOPT_ADR" || continue
                NONADOPT_ADR_PRESENT=1
                case "${NONADOPT_ADR##*/}" in
                *-record-architecture-decisions.md) return 0 ;;
                esac
            done
            test "$NONADOPT_ADR_PRESENT" -eq 1 || return 1
            test -f docs/decisions/index.md || test -f docs/decisions/README.md
        }
        # Nested/split Terraform roots — a `*.tf` at least one directory BELOW
        # `terraform/`, which is what makes the flat seed files redundant. A flat
        # `terraform/*.tf` proves nothing: that is the seed layout itself.
        #
        # `.terraform` is pruned because `terraform init` fills
        # `.terraform/modules/**/*.tf` with vendored module sources. Those are
        # generated cache, gitignored, and nested by construction, so an unrestricted
        # walk read `terraform init` itself as evidence that the repo had outgrown the
        # seed — in a repo that still has exactly the flat layout. `-prune` before the
        # `-o` branch is the portable form (BSD and GNU find alike).
        nonadoption_has_nested_terraform() {
            test -d terraform || return 1
            find terraform -name .terraform -prune -o -type f -name '*.tf' -print \
                2>/dev/null |
                awk '{
             rel = substr($0, length("terraform/") + 1)
             if (rel ~ /\//) found = 1
           }
           END { exit(found ? 0 : 1) }'
        }
        # Prettier reads its config from any of a dozen filenames, and every one of
        # them replaces the template's `prettier.config.cjs`. Checking `.prettierrc.cjs`
        # alone invented an unverified row for every repo that picked a different
        # supported form. `prettier.config.cjs` is not in the list: it is the path being
        # classified, absent by construction, which is why we are here at all.
        nonadoption_has_prettier_config() {
            for NONADOPT_PRETTIER in \
                .prettierrc .prettierrc.json .prettierrc.yml .prettierrc.yaml \
                .prettierrc.json5 .prettierrc.toml \
                .prettierrc.js .prettierrc.cjs .prettierrc.mjs \
                .prettierrc.ts .prettierrc.mts .prettierrc.cts \
                prettier.config.js prettier.config.mjs \
                prettier.config.ts prettier.config.mts prettier.config.cts; do
                test -f "$NONADOPT_PRETTIER" || continue
                return 0
            done
            # The `prettier` key in package.json is the remaining supported location, and
            # it is PARSED, not grepped. A bare `grep '"prettier"'` matches the
            # devDependency entry too, so a repo that installed the tool and never
            # configured it certified a config that does not exist — weaker evidence than
            # the claim, which is the exact defect this whole list was tightened to stop.
            # §1 already requires `yq`, and yq v4 reads JSON natively, so the real parse
            # costs no new dependency.
            test -f package.json || return 1
            NONADOPT_PRETTIER_RC=0
            NONADOPT_PRETTIER_KEY="$(yq -r '.prettier // ""' package.json 2>/dev/null)" ||
                NONADOPT_PRETTIER_RC=$?
            if test "$NONADOPT_PRETTIER_RC" -ne 0; then
                # ADVISORY evidence about one path, unlike the ignore probes below — those
                # guarantee a withheld exemption and so are fatal. A malformed package.json
                # must not kill a guarded run that is otherwise fine, so it fails toward
                # the row and says so. The note is a fixed token rather than yq's message:
                # that text is multi-line and would corrupt the TSV row it lands in, so the
                # detail goes to stderr where it has room.
                echo "could not parse package.json for a prettier config (yq exit $NONADOPT_PRETTIER_RC); reporting prettier.config.cjs as a row" >&2
                nonadoption_add_note package-json-unparseable
                return 1
            fi
            test -n "$NONADOPT_PRETTIER_KEY"
        }
        # The known-false-`MISSING` list from mode-audit.md §3 (drift class K):
        # absences that are deliberate divergences, not gaps. Every entry there is
        # CONDITIONAL — it is a false MISSING *because the repo carries a documented
        # equivalent* — so each is verified against this repo rather than granted on
        # the strength of the path name. An unverified path falls through to a table
        # row, which is the safe direction: the reviewer sees something that may need
        # adopting, instead of the classifier certifying a replacement nobody checked
        # for. Granting the exemption unconditionally made a repo that simply never had
        # `terraform/main.tf` indistinguishable from one that outgrew it.
        #
        # Two class-K entries are deliberately NOT here, for opposite reasons.
        #
        # `.envrc`'s legitimacy is ignore policy — the template ships it gitignored —
        # so it is settled by the probe below, on the template's own declaration rather
        # than on this list's say-so.
        #
        # The root `Brewfile` is absent because the doctrine is CONTESTED and this
        # snippet is the wrong place to settle it. Class K calls a missing root
        # `Brewfile` a false MISSING in a chezmoi source repo, on the grounds that
        # chezmoi names its copy `private_Brewfile`. But mode-adopt-existing.md §4.7
        # says such a repo needs a root `Brewfile` anyway, for its OWN toolchain
        # (`task install`, `status.sh`) — `private_Brewfile` renders to `~/Brewfile`,
        # the dev-machine set, which is a different file for a different job. Both
        # documents are in the skill; they cannot both be right about this path.
        # Collapsing it into a count would pick a side silently, on exactly the kind of
        # unexamined absence this report exists to surface. So it gets a row, and the
        # note carries the reason a reviewer needs in order to settle it themselves.
        #
        # The chezmoi detection survives only to FILL that note. Both conditions still
        # matter: a marker without the twin means the Brewfile is plainly missing, and
        # the twin without a marker is an ordinary repo that happens to use the prefix.
        # Neither shape earns the annotation, and neither is filtered either way.
        nonadoption_has_chezmoi_brewfile() {
            test -f .chezmoiroot || test -f .chezmoi.toml ||
                test -f .chezmoi.yaml || test -f .chezmoi.json || return 1
            test -f private_Brewfile || test -f home/private_Brewfile
        }
        # Drift class K's entries are false `MISSING`s only *because the repo carries a
        # documented replacement*, so each is checked against this repo and the ANSWER
        # is recorded either way: `known-false-verified` when the replacement is there,
        # `unverified-equivalent` when it is not. Neither outcome decides whether the
        # path is reported — the transition class already did that. This function only
        # says what the evidence was.
        nonadoption_known_false_note() {
            case "$1" in
            docs/decisions/[0-9]*-record-architecture-decisions.md)
                if nonadoption_has_adr_log; then
                    nonadoption_add_note known-false-verified
                else
                    nonadoption_add_note unverified-equivalent
                fi
                ;;
            terraform/main.tf | terraform/variables.tf | \
                terraform/outputs.tf | terraform/tfvars.env.example)
                if nonadoption_has_nested_terraform; then
                    nonadoption_add_note known-false-verified
                else
                    nonadoption_add_note unverified-equivalent
                fi
                ;;
            prettier.config.cjs)
                if nonadoption_has_prettier_config; then
                    nonadoption_add_note known-false-verified
                else
                    nonadoption_add_note unverified-equivalent
                fi
                ;;
            esac
        }
        # Whether the TEMPLATE declares a path local-only, evaluated in a scratch repo
        # built from the .gitignore files the TARGET render ships. The repo's own rules
        # are not the authority and never were: `ignored-absent-paths` is keyed on this
        # repo's `check-ignore`, so a repo that added `.vscode/` to its own .gitignore
        # was granting itself an adoption exemption on a template artifact every other
        # clone still gets. Ignoring something is a habit a repo can acquire for its own
        # reasons; the template DECLARING a path local is a statement about the artifact
        # — the same correction diff-template.sh's IGNORED class already makes.
        #
        # The TARGET render is the right side to ask, not the baseline: the question is
        # whether the file the update is about to decline to create is one the template
        # still means to keep local, and the target render is the post-update truth.
        #
        # Two things have to be shut off or this answers "what does this MACHINE
        # ignore" — the very question it exists to stop asking. An empty `--template`
        # keeps `init.templateDir`/`~/.git-template` from seeding an info/exclude, and
        # `core.excludesFile=/dev/null` keeps the operator's personal ignore file out of
        # the answer.
        NONADOPT_IGNORE_ROOT="$(mktemp -d -t copier-nonadoption-ignore-XXXXXX)" ||
            {
                echo "failed to create the render ignore evaluator" >&2
                exit 1
            }
        NONADOPT_IGNORE_SEEDED=0
        mkdir -p "$NONADOPT_IGNORE_ROOT/empty-git-template" ||
            {
                echo "failed to prepare the render ignore evaluator" >&2
                exit 1
            }
        git init -q --template="$NONADOPT_IGNORE_ROOT/empty-git-template" \
            "$NONADOPT_IGNORE_ROOT/tree" >/dev/null 2>&1 ||
            {
                echo "failed to initialize the render ignore evaluator" >&2
                exit 1
            }
        # Every .gitignore in the render, at its own relative path: a nested one governs
        # only its own subtree, so flattening them would change what they mean.
        find "$TARGET_DISCOVERY" -type f -name .gitignore |
            LC_ALL=C sort >"$GUARDED_STATE/render-ignore-files" ||
            {
                echo "failed to inventory the target render's ignore files" >&2
                exit 1
            }
        while IFS= read -r NONADOPT_IGNORE_SRC; do
            test -n "$NONADOPT_IGNORE_SRC" || continue
            NONADOPT_IGNORE_REL="${NONADOPT_IGNORE_SRC#"$TARGET_DISCOVERY"/}"
            mkdir -p "$(dirname "$NONADOPT_IGNORE_ROOT/tree/$NONADOPT_IGNORE_REL")" &&
                cp "$NONADOPT_IGNORE_SRC" \
                    "$NONADOPT_IGNORE_ROOT/tree/$NONADOPT_IGNORE_REL" ||
                {
                    echo "failed to stage $NONADOPT_IGNORE_REL for ignore evaluation" >&2
                    exit 1
                }
            NONADOPT_IGNORE_SEEDED=1
        done <"$GUARDED_STATE/render-ignore-files"
        # `git check-ignore` is THREE-valued: 0 = matches an ignore rule, 1 = does not,
        # anything else = the probe itself failed. Folding the last two together is
        # fail-OPEN — a broken evaluator would answer "the template declares nothing
        # local" and turn every `ignored-policy` path into a table row the operator then
        # adopts back into a repo that never wanted it. There is no safe default for "I
        # could not tell", so an errored probe stops the run.
        nonadoption_is_render_ignored() {
            test "$NONADOPT_IGNORE_SEEDED" -eq 1 || return 1
            NONADOPT_IGNORE_RC=0
            NONADOPT_IGNORE_ERR="$(
                git -C "$NONADOPT_IGNORE_ROOT/tree" -c core.excludesFile=/dev/null \
                    check-ignore -q --no-index -- "$1" 2>&1
            )" || NONADOPT_IGNORE_RC=$?
            case "$NONADOPT_IGNORE_RC" in
            0) return 0 ;;
            1) return 1 ;;
            esac
            echo "failed to evaluate the target render's ignore rules for $1 (git check-ignore exit $NONADOPT_IGNORE_RC)" >&2
            test -z "$NONADOPT_IGNORE_ERR" || printf '  %s\n' "$NONADOPT_IGNORE_ERR" >&2
            exit 1
        }
        # Gather EVERY explanation that applies, in no particular order, because none
        # of them competes with any other any more. There is no precedence chain to get
        # wrong and no early return to suppress a row: each probe either has something
        # to say about this path or does not.
        #
        # Notes join with `; `. Callers reset NONADOPT_NOTE once per path, before the
        # presence test, because presence may already have something to add.
        nonadoption_collect_notes() {
            case "$1" in
            *.gitkeep) nonadoption_add_note gitkeep ;;
            esac
            if nonadoption_is_doc_prose "$1"; then
                nonadoption_add_note co-owned-prose
            fi
            # Repo-ignored, but the exemption belongs to the TEMPLATE's declaration: a
            # repo that added `.vscode/` to its own .gitignore is stating a habit, not a
            # fact about the artifact every other clone receives.
            if grep -qxF -- "$1" "$GUARDED_STATE/ignored-absent-paths"; then
                if nonadoption_is_render_ignored "$1"; then
                    nonadoption_add_note ignored-policy
                else
                    nonadoption_add_note repo-ignored-only
                fi
            fi
            nonadoption_known_false_note "$1"
            # The `.yml`/`.yaml` counterpart, as evidence and nothing more. Round 5 had
            # to reason per class about whether a twin counted as presence; the scratch
            # apply answers that by watching, so all that survives is telling the
            # reviewer the other spelling is there.
            NONADOPT_TWIN="$(nonadoption_twin_of "$1")"
            if test -n "$NONADOPT_TWIN" && nonadoption_path_present . "$NONADOPT_TWIN"; then
                nonadoption_add_note "twin-exists: $NONADOPT_TWIN"
            fi
            # The root Brewfile: class K calls its absence a false MISSING in a chezmoi
            # source repo, mode-adopt-existing.md §4.7 says the repo needs one anyway for
            # its own toolchain. Two documents in one skill disagree, so the note names
            # the argument and the reviewer settles it.
            case "$1" in
            Brewfile)
                if nonadoption_has_chezmoi_brewfile; then
                    nonadoption_add_note "chezmoi-managed — verify per mode-audit class K"
                fi
                ;;
            esac
        }
        # Did the template itself change the file across the update range? A `no` says
        # the repo is declining a file that has sat unchanged since its own baseline;
        # a `yes` says it is also missing upstream work.
        # The permission string a file STORES, read out of `ls -l` (POSIX-specified
        # first field: one type character then nine permission characters). Anything
        # else — a short field, an unreadable path — returns nonzero so the caller
        # reports `unknown` rather than inventing an answer, the same fail-closed
        # stance the rest of this recipe takes.
        nonadoption_stored_mode() {
            NONADOPT_MODE_FIELD="$(ls -ld -- "$1" 2>/dev/null |
                awk 'NR == 1 { print substr($1, 2, 9) }')" || return 1
            case "$NONADOPT_MODE_FIELD" in
            ?????????) printf '%s\n' "$NONADOPT_MODE_FIELD" ;;
            *) return 1 ;;
            esac
        }
        nonadoption_changed_in_range() {
            NONADOPT_BASE="$BASELINE_DISCOVERY/$1"
            NONADOPT_TGT="$TARGET_DISCOVERY/$1"
            if test -L "$NONADOPT_BASE" || test -L "$NONADOPT_TGT"; then
                # A symlink has no readable content of its own: `cmp` would follow it, or
                # fail outright on a dangling one. Compare link targets instead.
                if ! test -L "$NONADOPT_BASE" || ! test -L "$NONADOPT_TGT"; then
                    printf '%s\n' unknown
                    return 0
                fi
                NONADOPT_BASE_LINK="$(readlink "$NONADOPT_BASE")" &&
                    NONADOPT_TGT_LINK="$(readlink "$NONADOPT_TGT")" ||
                    {
                        printf '%s\n' unknown
                        return 0
                    }
                if test "$NONADOPT_BASE_LINK" = "$NONADOPT_TGT_LINK"; then
                    printf '%s\n' no
                else
                    printf '%s\n' yes
                fi
                return 0
            fi
            if ! test -f "$NONADOPT_BASE" || ! test -r "$NONADOPT_BASE" ||
                ! test -f "$NONADOPT_TGT" || ! test -r "$NONADOPT_TGT"; then
                printf '%s\n' unknown
                return 0
            fi
            # The exec bit is upstream work too, and `cmp` cannot see it. A template that
            # fixed a rendered script from 100644 to 100755 across the range changed the
            # file in the only way that mattered, and reporting `no` would tell the
            # reviewer the repo is declining something that has not moved. Symlinks never
            # reach here — the branch above returns — so the bit always belongs to the
            # file itself rather than to a link target.
            #
            # STORED bits, via `ls -l`, not `test -x`. `test -x` answers "may THIS
            # process execute this file HERE", which is a fact about the mount and the
            # caller, not about the render: under a `noexec` mount it is false for a
            # 100755 file, and on a filesystem with no permission bits of its own (FAT,
            # some network shares) it is true for everything. Either way a real
            # mode-only change across the range reads `no` and the disposition table
            # tells the reviewer nothing moved. The renders only ever carry git's own
            # 100644/100755, so comparing the whole permission string is the exec bit in
            # practice while staying honest about what it read.
            NONADOPT_BASE_MODE="$(nonadoption_stored_mode "$NONADOPT_BASE")" &&
                NONADOPT_TGT_MODE="$(nonadoption_stored_mode "$NONADOPT_TGT")" ||
                {
                    printf '%s\n' unknown
                    return 0
                }
            if test "$NONADOPT_BASE_MODE" != "$NONADOPT_TGT_MODE"; then
                printf '%s\n' yes
                return 0
            fi
            if cmp -s "$NONADOPT_BASE" "$NONADOPT_TGT"; then
                printf '%s\n' no
            else
                printf '%s\n' yes
            fi
        }
        # path<TAB>class<TAB>changed_in_range<TAB>baseline_membership<TAB>note
        #
        # `class` is what the scratch apply was OBSERVED to do to this path:
        #   nonadopt-both  absent before, absent after, and the target render ships it
        #                  — copier demonstrably declines to adopt it
        #   created        absent before, present after (the note says which kind)
        #   deleted        present before, absent after
        # A path present on both sides is adopted and gets no row; one absent on both
        # sides that the target does not ship is not the update's business.
        #
        # `note` is `-`, or accumulated evidence: `new-in-target` / `recreated`,
        # `co-owned-prose`, `ignored-policy`, `repo-ignored-only`,
        # `known-false-verified`, `unverified-equivalent`, `package-json-unparseable`,
        # `gitkeep`, `twin-exists: <path>`, and the chezmoi Brewfile annotation. Notes
        # annotate; they never remove a row.
        # One emitter: three call sites had to be kept in step on the column count by
        # hand, and a fifth column was once added to all of them one at a time.
        nonadoption_emit_row() {
            printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$NONADOPT_NOTE" \
                >>"$GUARDED_STATE/nonadoption-report.tsv" ||
                {
                    echo "failed to record non-adoption row: $1" >&2
                    exit 1
                }
        }
        : >"$GUARDED_STATE/nonadoption-report.tsv"
        while IFS= read -r NONADOPT_PATH; do
            test -n "$NONADOPT_PATH" || continue
            NONADOPT_NOTE=-
            NONADOPT_BEFORE=0
            nonadoption_path_present . "$NONADOPT_PATH" && NONADOPT_BEFORE=1
            NONADOPT_AFTER=0
            if test "$NONADOPT_REHEARSED" -eq 1; then
                nonadoption_path_present "$NONADOPT_SCRATCH/repo" "$NONADOPT_PATH" &&
                    NONADOPT_AFTER=1
            fi
            NONADOPT_IN_BASELINE=0
            NONADOPT_IN_TARGET=0
            nonadoption_in_set baseline-managed-paths "$NONADOPT_PATH" &&
                NONADOPT_IN_BASELINE=1
            nonadoption_in_set target-managed-paths "$NONADOPT_PATH" &&
                NONADOPT_IN_TARGET=1
            NONADOPT_CLASS=""
            if test "$NONADOPT_REHEARSED" -eq 0; then
                # Nothing was observed, so nothing is claimed: every managed path the apply
                # could touch gets a row and §2's reconciliation resolves it against the
                # real result. PRESENT paths included — the earlier shape skipped a path the
                # repo already had when the target still shipped it, on the reasoning that
                # an ordinary apply leaves it alone. Migrations are the whole reason this
                # branch exists and they run arbitrary commands, so one can delete it, and
                # skipping the row let the report call that update clean. The before-state
                # is recorded as a note because reconciliation has no other way to know it:
                # by then the tree has moved.
                #
                # Deliberately plain. harmon-init declares no `_migrations`, so this path is
                # dormant for the platform; it needs to be correct, not elaborate.
                if test "$NONADOPT_BEFORE" -eq 1; then
                    nonadoption_add_note present-before
                elif test "$NONADOPT_IN_TARGET" -eq 0; then
                    # Absent, and the target does not ship it: nothing for the apply to do.
                    continue
                fi
                NONADOPT_CLASS=unknown-until-apply
            elif test "$NONADOPT_BEFORE" -eq 0 && test "$NONADOPT_AFTER" -eq 0; then
                # Only interesting while the target render still ships it: that is a file
                # the repo could have and, as the rehearsal just showed, never will.
                test "$NONADOPT_IN_TARGET" -eq 1 || continue
                NONADOPT_CLASS=nonadopt-both
            elif test "$NONADOPT_BEFORE" -eq 0; then
                NONADOPT_CLASS=created
                if test "$NONADOPT_IN_TARGET" -eq 0; then
                    # Written by the apply but shipped by NEITHER render: a `.rej`/`.orig`
                    # left behind by a conflicted merge, not something the repo adopted.
                    # Calling it `new-in-target` put a merge failure in the adoption table.
                    nonadoption_add_note apply-artifact
                elif test "$NONADOPT_IN_BASELINE" -eq 1; then
                    # Both renders ship it and the repo lacked it, yet the apply wrote it
                    # anyway — `_skip_if_exists`, observed rather than pattern-matched.
                    nonadoption_add_note recreated
                else
                    nonadoption_add_note new-in-target
                fi
            elif test "$NONADOPT_AFTER" -eq 0; then
                NONADOPT_CLASS=deleted
            else
                continue
            fi
            if test "$NONADOPT_IN_BASELINE" -eq 1 && test "$NONADOPT_IN_TARGET" -eq 1; then
                NONADOPT_MEMBER=baseline+target
                NONADOPT_CHANGED="$(nonadoption_changed_in_range "$NONADOPT_PATH")" ||
                    {
                        echo "failed to compare rendered copies: $NONADOPT_PATH" >&2
                        exit 1
                    }
            elif test "$NONADOPT_IN_TARGET" -eq 1; then
                NONADOPT_MEMBER=target-only
                NONADOPT_CHANGED=n/a-new
            elif test "$NONADOPT_IN_BASELINE" -eq 1; then
                NONADOPT_MEMBER=baseline-only
                NONADOPT_CHANGED=n/a-removed
            else
                NONADOPT_MEMBER=unrendered
                NONADOPT_CHANGED=n/a-unrendered
            fi
            nonadoption_collect_notes "$NONADOPT_PATH"
            nonadoption_emit_row "$NONADOPT_PATH" "$NONADOPT_CLASS" \
                "$NONADOPT_CHANGED" "$NONADOPT_MEMBER"
        done <"$GUARDED_STATE/nonadoption-candidates"
        for NONADOPT_CLASS in nonadopt-both created deleted unknown-until-apply; do
            NONADOPT_COUNT="$(
                awk -F '\t' -v cls="$NONADOPT_CLASS" \
                    '$2 == cls { n++ } END { print n + 0 }' \
                    "$GUARDED_STATE/nonadoption-report.tsv"
            )" ||
                {
                    echo "failed to count non-adoption class: $NONADOPT_CLASS" >&2
                    exit 1
                }
            printf 'non-adoption %-14s %s\n' "$NONADOPT_CLASS" "$NONADOPT_COUNT"
        done
        # The rehearsal is spent. An aborted run leaves it behind ON PURPOSE, exactly
        # like the discovery renders above: when the scratch apply fails, that scratch
        # IS the diagnosis — it holds the half-applied tree and copier's own output —
        # so the error paths name its location instead of deleting the evidence. Only
        # the success path cleans up.
        if test "$NONADOPT_REHEARSED" -eq 1 && test -n "$NONADOPT_SCRATCH"; then
            rm -rf -- "$NONADOPT_SCRATCH" ||
                {
                    echo "failed to remove the scratch apply directory" >&2
                    exit 1
                }
        fi
        # Scratch, and outside the repo: nothing below reads it. A fail-closed exit
        # above leaves it behind on purpose — the guarded run is aborting, and a
        # `mktemp -d` under the system temp dir is the operator's to inspect.
        if test -n "$NONADOPT_IGNORE_ROOT"; then
            rm -rf -- "$NONADOPT_IGNORE_ROOT" ||
                {
                    echo "failed to remove the render ignore evaluator" >&2
                    exit 1
                }
        fi
        # <<< nonadoption-classify <<<
        tar -cf "$GUARDED_STATE/ignored-backup.tar" \
            -T "$GUARDED_STATE/ignored-existing-paths" ||
            {
                echo "failed to back up ignored managed paths" >&2
                exit 1
            }
        git hash-object "$GUARDED_STATE/ignored-backup.tar" \
            >"$GUARDED_STATE/ignored-backup-oid" &&
            git hash-object "$GUARDED_STATE/ignored-managed-paths" \
                >"$GUARDED_STATE/ignored-managed-paths-oid" &&
            printf '%s\n' ready >"$GUARDED_STATE/ignored-snapshot-ready" ||
            {
                echo "failed to freeze ignored-path recovery state" >&2
                exit 1
            }
    fi
}

# Freeze the reviewed data and print the complete confirmation table. With
# --confirm the same confirm-answers.sh call also records the confirmation; only
# the operator passes it, after a human approved the printed set.
guarded_update_present() {
    guarded_update_load || exit 1
    guarded_update_require_converged present
    REVIEWED_DATA_OID="$(git hash-object "$REVIEWED_DATA")"
    if test -e "$GUARDED_STATE/reviewed-data-oid"; then
        test "$(cat "$GUARDED_STATE/reviewed-data-oid")" = "$REVIEWED_DATA_OID" ||
            {
                echo "reviewed data changed after preview; explicitly restart the guarded run" >&2
                exit 1
            }
    else
        printf '%s\n' "$REVIEWED_DATA_OID" >"$GUARDED_STATE/reviewed-data-oid" ||
            {
                echo "failed to freeze reviewed data" >&2
                exit 1
            }
    fi
    git -C "$GUARDED_TEMPLATE" show "$HARMON_INIT_COMMIT":copier.yml \
        >"$GUARDED_STATE/target-copier.yml" ||
        {
            echo "failed to extract the target copier.yml" >&2
            exit 1
        }
    "$GUARDED_UPDATE_SKILL_DIR"/assets/confirm-answers.sh \
        --template-copier "$GUARDED_STATE/target-copier.yml" \
        --recorded "$GUARDED_STATE/original-answers.yml" \
        --data-file "$REVIEWED_DATA" \
        --active-keys "$GUARDED_STATE/active-target-questions" \
        --template-commit "$HARMON_INIT_COMMIT" \
        --state-dir "$GUARDED_STATE" "$@"
}

# The --pretend preview: the same confirmed answers, nothing written.
guarded_update_preview() {
    guarded_update_load || exit 1
    guarded_snapshot_data "$REVIEWED_DATA" || exit 1
    "$GUARDED_UPDATE_SKILL_DIR"/assets/confirm-answers.sh --check \
        --data-file "$GUARDED_SNAPSHOT_DATA" \
        --recorded "$GUARDED_STATE/original-answers.yml" \
        --template-commit "$HARMON_INIT_COMMIT" \
        --state-dir "$GUARDED_STATE" ||
        {
            echo "resolved answers were never confirmed; do not run Copier" >&2
            exit 1
        }
    run_guarded_copier update --trust --defaults --pretend \
        --vcs-ref="$HARMON_INIT_COMMIT" \
        --data-file="$GUARDED_SNAPSHOT_DATA"
    guarded_update_apply_floors preview
}

write_guarded_phase() {
    GUARDED_PHASE="$1"
    GUARDED_PHASE_CANDIDATE="$(
        mktemp "$GUARDED_STATE/apply-phase.XXXXXX"
    )" ||
        {
            echo "failed to create apply-phase candidate" >&2
            return 1
        }
    if printf '%s\n' "$GUARDED_PHASE" >"$GUARDED_PHASE_CANDIDATE" &&
        mv "$GUARDED_PHASE_CANDIDATE" "$GUARDED_STATE/apply-phase"; then
        return 0
    fi
    rm -f "$GUARDED_PHASE_CANDIDATE"
    echo "failed to persist guarded apply phase" >&2
    return 1
}

# The real update: every frozen binding rechecked, floor prerequisites checked,
# then the write-ahead applying phase, Copier, and non-conflicting floors.
guarded_update_apply() {
    guarded_update_load || exit 1
    test "$(cat "$GUARDED_STATE/start-head")" = "$(git rev-parse HEAD)" &&
        test "$(cat "$GUARDED_STATE/start-checkout")" = "$(guarded_checkout_id)" &&
        test "$(cat "$GUARDED_STATE/canonical-answers-oid")" = \
            "$(git hash-object .copier-answers.yml)" &&
        test "$(cat "$GUARDED_STATE/target-commit")" = "$HARMON_INIT_COMMIT" &&
        test "$(cat "$GUARDED_STATE/template-path")" = "$GUARDED_TEMPLATE" &&
        test "$(cat "$GUARDED_STATE/cache-path")" = "$GUARDED_COPIER_CACHE" &&
        test "$(cat "$GUARDED_STATE/reviewed-data-oid")" = \
            "$(git hash-object "$REVIEWED_DATA")" &&
        test "$(cat "$GUARDED_STATE/ignored-snapshot-ready")" = ready &&
        test "$(cat "$GUARDED_STATE/ignored-backup-oid")" = \
            "$(git hash-object "$GUARDED_STATE/ignored-backup.tar")" &&
        test "$(cat "$GUARDED_STATE/ignored-managed-paths-oid")" = \
            "$(git hash-object "$GUARDED_STATE/ignored-managed-paths")" &&
        test -z "$(git status --porcelain)" ||
        {
            echo "working checkout no longer matches guarded update state" >&2
            exit 1
        }
    tar -cf "$GUARDED_STATE/ignored-preapply.tar" \
        -T "$GUARDED_STATE/ignored-existing-paths" ||
        {
            echo "failed to verify ignored paths before apply" >&2
            exit 1
        }
    test "$(git hash-object "$GUARDED_STATE/ignored-preapply.tar")" = \
        "$(cat "$GUARDED_STATE/ignored-backup-oid")" ||
        {
            echo "an ignored managed path changed after preparation" >&2
            exit 1
        }
    rm -f "$GUARDED_STATE/ignored-preapply.tar"
    while IFS= read -r ABSENT_IGNORED_PATH; do
        if test -e "$ABSENT_IGNORED_PATH" || test -L "$ABSENT_IGNORED_PATH"; then
            echo "an ignored managed path appeared after preparation: $ABSENT_IGNORED_PATH" >&2
            exit 1
        fi
    done <"$GUARDED_STATE/ignored-absent-paths"
    test ! -e "$GUARDED_STATE/apply-phase" ||
        {
            echo "apply already started; do not rerun Copier—continue with applied-state validation" >&2
            exit 1
        }
    guarded_snapshot_data "$REVIEWED_DATA" || exit 1
    "$GUARDED_UPDATE_SKILL_DIR"/assets/confirm-answers.sh --check \
        --data-file "$GUARDED_SNAPSHOT_DATA" \
        --recorded "$GUARDED_STATE/original-answers.yml" \
        --template-commit "$HARMON_INIT_COMMIT" \
        --state-dir "$GUARDED_STATE" ||
        {
            echo "resolved answers were never confirmed; do not run Copier" >&2
            exit 1
        }
    guarded_update_check_floors_prereqs || exit 1
    write_guarded_phase applying ||
        {
            echo "Copier was not started" >&2
            exit 1
        }
    if run_guarded_copier update --trust --defaults \
        --vcs-ref="$HARMON_INIT_COMMIT" \
        --data-file="$GUARDED_SNAPSHOT_DATA"; then
        guarded_update_apply_floors apply ||
            {
                echo "toolchain floor application failed; preserve the applying phase and use the rollback path" >&2
                exit 1
            }
        write_guarded_phase applied ||
            {
                echo "Copier returned success but phase recording failed; validate the applied state" >&2
                exit 1
            }
    else
        echo "guarded Copier update failed; preserve the applying phase and recovery state" >&2
        exit 1
    fi
}

# Resolve every rehearsed observation against the real apply, writing
# nonadoption-resolved.tsv, replacing the report with it and freezing the
# nonadoption-reconciled verdict. Any disagreement returns non-zero.
nonadoption_reconcile() {
    RECONCILE_BAD=0
    RECONCILE_OUT="$GUARDED_STATE/nonadoption-resolved.tsv"
    : >"$RECONCILE_OUT"
    while IFS="$(printf '\t')" read -r ROW_PATH ROW_CLASS ROW_CHANGED ROW_MEMBER ROW_NOTE; do
        test -n "$ROW_PATH" || continue
        # The same file-or-symlink predicate the observation used. `-e` would call a
        # directory at a rendered file's path "present" and pass a mismatch.
        ROW_PRESENT=0
        if test -f "$ROW_PATH" || test -L "$ROW_PATH"; then
            ROW_PRESENT=1
        fi
        case "$ROW_CLASS" in
        nonadopt-both)
            test "$ROW_PRESENT" -eq 0 || {
                echo "DIVERGED  $ROW_PATH: rehearsal left it absent, the real apply created it" >&2
                RECONCILE_BAD=$((RECONCILE_BAD + 1))
            }
            ;;
        created)
            test "$ROW_PRESENT" -eq 1 || {
                echo "DIVERGED  $ROW_PATH: rehearsal created it ($ROW_NOTE), the real apply did not" >&2
                RECONCILE_BAD=$((RECONCILE_BAD + 1))
            }
            ;;
        deleted)
            test "$ROW_PRESENT" -eq 0 || {
                echo "DIVERGED  $ROW_PATH: rehearsal deleted it, the real apply left it in place" >&2
                RECONCILE_BAD=$((RECONCILE_BAD + 1))
            }
            ;;
        unknown-until-apply)
            # No prediction to confirm — the rehearsal was refused, so this resolves
            # the row into exactly the class the rehearsed path would have recorded.
            # rehearse records the before-state as a `present-before` note, because
            # nothing else here can recover it: by now the tree has moved. Reading
            # present-after alone called a surviving file `created` and a removed one
            # `nonadopt-both`, both backwards.
            case "$ROW_NOTE" in
            *present-before*)
                if test "$ROW_PRESENT" -eq 1; then
                    # Present before and after: no transition at all. The rehearsed path
                    # emits no row for this, so neither does the resolution — inventing a
                    # `retained` class would put a non-event in a report of events.
                    continue
                fi
                ROW_CLASS=deleted
                # The target render still ships it, so an ordinary apply would have left
                # it alone. Something else removed it, and on this branch that means a
                # migration — flagged as a question, not a conclusion.
                case "$ROW_MEMBER" in
                baseline-only) ;;
                *) ROW_NOTE="$ROW_NOTE; migration-effect?" ;;
                esac
                ;;
            *)
                if test "$ROW_PRESENT" -eq 1; then
                    ROW_CLASS=created
                    case "$ROW_MEMBER" in
                    baseline+target) ROW_KIND=recreated ;;
                    target-only) ROW_KIND=new-in-target ;;
                    *) ROW_KIND=apply-artifact ;;
                    esac
                    # Same note and same ordering the rehearsed path produces: the kind
                    # first, then whatever evidence rehearse already attached.
                    if test "$ROW_NOTE" = -; then
                        ROW_NOTE="$ROW_KIND"
                    else
                        ROW_NOTE="$ROW_KIND; $ROW_NOTE"
                    fi
                else
                    ROW_CLASS=nonadopt-both
                fi
                ;;
            esac
            ;;
        *)
            echo "DIVERGED  $ROW_PATH: unknown class '$ROW_CLASS' in the report" >&2
            RECONCILE_BAD=$((RECONCILE_BAD + 1))
            ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$ROW_PATH" "$ROW_CLASS" "$ROW_CHANGED" "$ROW_MEMBER" "$ROW_NOTE" \
            >>"$RECONCILE_OUT" || return 1
    done <"$GUARDED_STATE/nonadoption-report.tsv"
    test "$RECONCILE_BAD" -eq 0 || {
        echo "non-adoption reconciliation failed on $RECONCILE_BAD path(s); the applied tree does not match the rehearsal — stop and investigate before hand-off" >&2
        return 1
    }
    mv "$RECONCILE_OUT" "$GUARDED_STATE/nonadoption-report.tsv" || return 1
    # Bind the verdict to THIS run and THIS report. "clean" on its own is a claim
    # with no subject: after a rollback and a rerun that dies before persisting, an
    # old verdict still reads clean and still sits next to a report describing a
    # tree that no longer exists. §1 clears both on entry; this makes the pairing
    # checkable even if that ever fails.
    RECONCILE_REPORT_OID="$(
        git hash-object "$GUARDED_STATE/nonadoption-report.tsv"
    )" || return 1
    {
        printf 'reconciled: clean\n'
        printf 'report: %s\n' "$RECONCILE_REPORT_OID"
        printf 'target-commit: %s\n' "$(cat "$GUARDED_STATE/target-commit")"
        printf 'start-head: %s\n' "$(cat "$GUARDED_STATE/start-head")"
    } >"$GUARDED_STATE/nonadoption-reconciled" || return 1
}

# Reconcile the rehearsal against the real apply, then persist the report and
# its verdict under this branch's key in the git directory, atomically.
guarded_update_reconcile() {
    guarded_update_load || exit 1
    nonadoption_reconcile ||
        {
            echo "reconciliation failed; do not proceed to §3" >&2
            exit 1
        }
    test "$(cat "$GUARDED_STATE/start-checkout")" = "$(guarded_checkout_id)" ||
        {
            echo "checkout changed since guarded preparation; refusing to write the non-adoption report" >&2
            exit 1
        }
    GUARDED_NONADOPT_BRANCH="$(git branch --show-current)"
    test -n "$GUARDED_NONADOPT_BRANCH" ||
        {
            echo "detached HEAD: no branch to key the non-adoption report to" >&2
            exit 1
        }
    GUARDED_NONADOPT_FILE="$(
        git rev-parse --path-format=absolute \
            --git-path "guarded-update-nonadoption/$GUARDED_NONADOPT_BRANCH"
    )" ||
        {
            echo "failed to resolve the non-adoption report path" >&2
            exit 1
        }
    mkdir -p "$(dirname "$GUARDED_NONADOPT_FILE")" ||
        {
            echo "failed to create the non-adoption report directory" >&2
            exit 1
        }
    test -s "$GUARDED_STATE/nonadoption-reconciled" ||
        {
            echo "refusing to persist an unreconciled non-adoption report" >&2
            exit 1
        }
    cp "$GUARDED_STATE/nonadoption-report.tsv" "$GUARDED_NONADOPT_FILE.$$.tmp" &&
        mv "$GUARDED_NONADOPT_FILE.$$.tmp" "$GUARDED_NONADOPT_FILE" ||
        {
            echo "failed to persist the non-adoption report" >&2
            exit 1
        }
    GUARDED_VERDICT_FILE="$(
        git rev-parse --path-format=absolute \
            --git-path "guarded-update-reconciled/$GUARDED_NONADOPT_BRANCH"
    )" ||
        {
            echo "failed to resolve the reconciliation verdict path" >&2
            exit 1
        }
    mkdir -p "$(dirname "$GUARDED_VERDICT_FILE")" ||
        {
            echo "failed to create the reconciliation verdict directory" >&2
            exit 1
        }
    cp "$GUARDED_STATE/nonadoption-reconciled" "$GUARDED_VERDICT_FILE.$$.tmp" &&
        mv "$GUARDED_VERDICT_FILE.$$.tmp" "$GUARDED_VERDICT_FILE" ||
        {
            echo "failed to persist the reconciliation verdict" >&2
            exit 1
        }
}

# Prove the applied answers record the validated target with every reviewed
# value intact, then replace _src_path and _commit together and tear down the
# guarded state. Run only after the §3 conflict reconciliation.
guarded_update_promote() {
    guarded_update_load || exit 1
    test "$(cat "$GUARDED_STATE/start-head")" = "$(git rev-parse HEAD)" &&
        test "$(cat "$GUARDED_STATE/start-checkout")" = "$(guarded_checkout_id)" &&
        test "$(cat "$GUARDED_STATE/canonical-answers-oid")" = \
            "$(git hash-object "$GUARDED_STATE/original-answers.yml")" &&
        test "$(cat "$GUARDED_STATE/target-commit")" = "$HARMON_INIT_COMMIT" &&
        test "$(cat "$GUARDED_STATE/template-path")" = "$GUARDED_TEMPLATE" &&
        test "$(cat "$GUARDED_STATE/cache-path")" = "$GUARDED_COPIER_CACHE" &&
        test "$(cat "$GUARDED_STATE/reviewed-data-oid")" = \
            "$(git hash-object "$REVIEWED_DATA")" &&
        test "$(cat "$GUARDED_STATE/ignored-snapshot-ready")" = ready &&
        test "$(cat "$GUARDED_STATE/ignored-backup-oid")" = \
            "$(git hash-object "$GUARDED_STATE/ignored-backup.tar")" &&
        test "$(cat "$GUARDED_STATE/ignored-managed-paths-oid")" = \
            "$(git hash-object "$GUARDED_STATE/ignored-managed-paths")" ||
        {
            echo "working checkout no longer matches guarded update state" >&2
            exit 1
        }
    APPLY_PHASE="$(cat "$GUARDED_STATE/apply-phase")" ||
        {
            echo "guarded apply has not started" >&2
            exit 1
        }
    case "$APPLY_PHASE" in
    applied) ;;
    applying)
        echo "Copier did not record a normal return; validate for diagnosis, then use the rollback path" >&2
        exit 1
        ;;
    *)
        echo "invalid guarded apply phase" >&2
        exit 1
        ;;
    esac
    if test -f "$GUARDED_STATE/toolchain-floors.json" && ! test -f "$GUARDED_STATE/toolchain-floors-applied.json"; then
        echo "toolchain floors were discovered without an applied report; use rollback and re-run guarded update" >&2
        exit 1
    fi
    test -z "$(git diff --name-only --diff-filter=U)" ||
        {
            echo "resolve every Copier merge conflict before promotion" >&2
            exit 1
        }
    APPLIED_REF="$(yq -r '._commit // ""' .copier-answers.yml)" &&
        APPLIED_SOURCE="$(yq -r '._src_path // ""' .copier-answers.yml)" ||
        {
            echo "applied canonical answers are not valid YAML" >&2
            exit 1
        }
    APPLIED_COMMIT="$(
        git -C "$GUARDED_TEMPLATE" rev-parse "$APPLIED_REF^{commit}"
    )" ||
        {
            echo "applied answers do not record a resolvable commit" >&2
            exit 1
        }
    case "$APPLIED_SOURCE" in
    "$HARMON_INIT_SOURCE" | "$HARMON_INIT_SOURCE.git") ;;
    *)
        echo "applied answers no longer name canonical harmon-init" >&2
        exit 1
        ;;
    esac
    test "$APPLIED_COMMIT" = "$HARMON_INIT_COMMIT" ||
        {
            echo "guarded update did not apply the validated target" >&2
            exit 1
        }
    while IFS= read -r REVIEWED_KEY; do
        REVIEWED_KEY="$REVIEWED_KEY" yq -e \
            'has(strenv(REVIEWED_KEY))' .copier-answers.yml >/dev/null ||
            {
                echo "applied answers omit reviewed key: $REVIEWED_KEY" >&2
                exit 1
            }
        ACTUAL_REVIEWED_VALUE="$(
            REVIEWED_KEY="$REVIEWED_KEY" \
                yq -o=json -I=0 '.[strenv(REVIEWED_KEY)]' .copier-answers.yml
        )" &&
            EXPECTED_REVIEWED_VALUE="$(
                REVIEWED_KEY="$REVIEWED_KEY" \
                    yq -o=json -I=0 '.[strenv(REVIEWED_KEY)]' "$REVIEWED_DATA"
            )" &&
            test "$ACTUAL_REVIEWED_VALUE" = "$EXPECTED_REVIEWED_VALUE" ||
            {
                echo "applied answer differs from reviewed value: $REVIEWED_KEY" >&2
                exit 1
            }
    done <"$GUARDED_STATE/reviewed-keys"
    PROMOTED_ANSWERS="$(mktemp .copier-answers.yml.promote.XXXXXX)" ||
        {
            echo "failed to create answers promotion file" >&2
            exit 1
        }
    if cp .copier-answers.yml "$PROMOTED_ANSWERS" &&
        HARMON_INIT_SOURCE="$HARMON_INIT_SOURCE" \
            HARMON_INIT_COMMIT="$HARMON_INIT_COMMIT" \
            yq -i \
            '._src_path = strenv(HARMON_INIT_SOURCE) |
             ._commit = strenv(HARMON_INIT_COMMIT)' \
            "$PROMOTED_ANSWERS"; then
        mv "$PROMOTED_ANSWERS" .copier-answers.yml ||
            {
                echo "failed to atomically promote canonical answers" >&2
                exit 1
            }
        git add -- .copier-answers.yml ||
            {
                echo "failed to stage promoted canonical answers" >&2
                exit 1
            }
        if test -f "$GUARDED_STATE/toolchain-floors-applied.json"; then
            GUARDED_FLOORS_BRANCH="$(git branch --show-current)"
            test -n "$GUARDED_FLOORS_BRANCH" ||
                {
                    echo "detached HEAD: no branch to key the toolchain floors report to" >&2
                    exit 1
                }
            GUARDED_FLOORS_FILE="$(
                git rev-parse --path-format=absolute \
                    --git-path "guarded-update-floors/$GUARDED_FLOORS_BRANCH"
            )" ||
                {
                    echo "failed to resolve the toolchain floors report path" >&2
                    exit 1
                }
            mkdir -p "$(dirname "$GUARDED_FLOORS_FILE")" &&
                cp "$GUARDED_STATE/toolchain-floors-applied.json" "$GUARDED_FLOORS_FILE.$$.tmp" &&
                mv "$GUARDED_FLOORS_FILE.$$.tmp" "$GUARDED_FLOORS_FILE" ||
                {
                    echo "failed to persist the toolchain floors report" >&2
                    exit 1
                }
        fi
        test "$GUARDED_STATE" = .copier-guarded-update &&
            test -d "$GUARDED_STATE" &&
            test ! -L "$GUARDED_STATE" &&
            rm -rf -- "$GUARDED_STATE" ||
            {
                echo "canonical answers promoted, but guarded state cleanup failed" >&2
                exit 1
            }
    else
        echo "answers promotion failed; canonical answers and recovery state remain" >&2
        exit 1
    fi
    git diff --cached -- .copier-answers.yml # canonical URL + full HARMON_INIT_COMMIT
}

# The deterministic rollback of an interrupted or abandoned apply. Opt-in and
# destructive: it rechecks the binding before touching anything, prints the four
# previews, and refuses unless APPROVE_GUARDED_ROLLBACK is exactly true — set
# only by the operator, after the maintainer approved discarding every worktree
# change since preparation. Nothing in this asset ever invokes it.
guarded_update_rollback() {
    guarded_update_load || exit 1
    test "$(cat "$GUARDED_STATE/start-head")" = "$(git rev-parse HEAD)" &&
        test "$(cat "$GUARDED_STATE/start-checkout")" = "$(guarded_checkout_id)" &&
        test "$(cat "$GUARDED_STATE/canonical-answers-oid")" = \
            "$(git hash-object "$GUARDED_STATE/original-answers.yml")" &&
        test "$(cat "$GUARDED_STATE/ignored-snapshot-ready")" = ready &&
        test "$(cat "$GUARDED_STATE/ignored-backup-oid")" = \
            "$(git hash-object "$GUARDED_STATE/ignored-backup.tar")" &&
        test "$(cat "$GUARDED_STATE/ignored-managed-paths-oid")" = \
            "$(git hash-object "$GUARDED_STATE/ignored-managed-paths")" ||
        {
            echo "rollback context no longer matches guarded preparation" >&2
            exit 1
        }
    git diff HEAD --stat
    git clean -nd
    tar -tvf "$GUARDED_STATE/ignored-backup.tar"
    cat "$GUARDED_STATE/ignored-absent-paths"
    : "${APPROVE_GUARDED_ROLLBACK:?obtain maintainer approval after reviewing all four outputs}"
    test "$APPROVE_GUARDED_ROLLBACK" = true ||
        {
            echo "APPROVE_GUARDED_ROLLBACK must be exactly true" >&2
            exit 1
        }
    git restore \
        --source="$(cat "$GUARDED_STATE/start-head")" \
        --staged --worktree -- .
    git clean -fd
    while IFS= read -r ABSENT_IGNORED_PATH; do
        rm -f -- "$ABSENT_IGNORED_PATH" ||
            {
                echo "failed to remove new ignored path: $ABSENT_IGNORED_PATH" >&2
                exit 1
            }
    done <"$GUARDED_STATE/ignored-absent-paths"
    tar -xf "$GUARDED_STATE/ignored-backup.tar" ||
        {
            echo "failed to restore ignored managed paths" >&2
            exit 1
        }
    tar -cf "$GUARDED_STATE/ignored-verify.tar" \
        -T "$GUARDED_STATE/ignored-existing-paths" ||
        {
            echo "failed to verify ignored managed paths" >&2
            exit 1
        }
    test "$(git hash-object .copier-answers.yml)" = \
        "$(cat "$GUARDED_STATE/canonical-answers-oid")" &&
        test "$(git hash-object "$GUARDED_STATE/ignored-verify.tar")" = \
            "$(cat "$GUARDED_STATE/ignored-backup-oid")" &&
        test -z "$(git status --porcelain)" ||
        {
            echo "rollback did not restore the prepared worktree" >&2
            exit 1
        }
    while IFS= read -r ABSENT_IGNORED_PATH; do
        if test -e "$ABSENT_IGNORED_PATH" || test -L "$ABSENT_IGNORED_PATH"; then
            echo "rollback left a newly-created ignored path: $ABSENT_IGNORED_PATH" >&2
            exit 1
        fi
    done <"$GUARDED_STATE/ignored-absent-paths"
    rm -f "$GUARDED_STATE/ignored-verify.tar"
    test "$GUARDED_STATE" = .copier-guarded-update &&
        test -d "$GUARDED_STATE" &&
        test ! -L "$GUARDED_STATE" &&
        rm -rf -- "$GUARDED_STATE" ||
        {
            echo "rollback succeeded, but guarded state cleanup failed" >&2
            exit 1
        }
}

guarded_update_usage() {
    echo "usage: guarded-update.sh prepare|discover|rehearse|present [--confirm]|apply [--pretend]|reconcile|promote|rollback" >&2
    echo "       guarded-update.sh copy <adopt|new-repo> <source> <destination> <data> <recorded|none> <commit> <state-dir>" >&2
    echo "       (run from the repository root)" >&2
    echo "       . guarded-update.sh load [state-dir]  (bash; restores the frozen values)" >&2
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    case "${1:-}" in
    load)
        shift
        guarded_update_load "$@"
        ;;
    *)
        guarded_update_usage
        return 2
        ;;
    esac
else
    set -eu
    case "${1:-}" in
    copy)
        shift
        guarded_copy "$@"
        ;;
    prepare) guarded_update_prepare ;;
    discover) guarded_update_discover ;;
    rehearse) guarded_update_rehearse ;;
    present)
        if [ "$#" -eq 1 ]; then
            guarded_update_present
        elif [ "$#" -eq 2 ] && [ "$2" = --confirm ]; then
            guarded_update_present --confirm
        else
            guarded_update_usage
            exit 2
        fi
        ;;
    apply)
        if [ "$#" -eq 1 ]; then
            guarded_update_apply
        elif [ "$#" -eq 2 ] && [ "$2" = --pretend ]; then
            guarded_update_preview
        else
            guarded_update_usage
            exit 2
        fi
        ;;
    reconcile | promote | rollback)
        if [ "$#" -ne 1 ]; then
            guarded_update_usage
            exit 2
        fi
        case "$1" in
        reconcile) guarded_update_reconcile ;;
        promote) guarded_update_promote ;;
        rollback) guarded_update_rollback ;;
        esac
        ;;
    *)
        guarded_update_usage
        exit 2
        ;;
    esac
fi
