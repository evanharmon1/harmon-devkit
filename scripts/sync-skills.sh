#!/usr/bin/env bash
# sync-skills.sh — pinned, pull-based vendoring of shared agent skills from
# harmon-devkit into a consumer repo. harmon-devkit is the single source of
# truth; a consumer declares what it wants in a manifest (default
# `.skills-sync.yaml`) and this script materialises exactly those skill
# categories, FLATTENED, into a destination directory, stamped with provenance.
#
# The destination is SHARED with the repo's own local skills. The sync manages
# ONLY the skill directories it vendored — recorded on the provenance
# `# managed:` line. Any other directory in dest is a local skill: create,
# edit, and delete it like any normal `.claude/skills/<name>` — the sync and
# both verify modes never touch or report it. If a local directory's name
# collides with an incoming vendored skill, the sync dies before deleting
# anything (rename the local skill or drop the category from the manifest).
#
# Canonical home: harmon-init's template (rendered into every harmon-init repo);
# unit-tested in harmon-devkit (scripts/test-skills.sh). Change it there, not in
# a generated repo — local edits are overwritten on the next `copier update`.
#
# Usage:
#   sync-skills.sh sync            [MANIFEST]   # vendor the pinned skills
#   sync-skills.sh verify          [MANIFEST]   # authoritative drift check (clones)
#   sync-skills.sh verify-offline  [MANIFEST]   # fast offline ref check (no network)
#   sync-skills.sh status          [--offline] [MANIFEST] # report vendoring state
#
# `status` state exit codes (stdout is one machine-readable state line):
#   0  in-sync
#   10 never-vendored
#   11 pin-moved
#   12 upstream-newer
# Invalid status arguments (or another usage error) exit 2 and write usage to
# stderr; they are not vendoring states.
#
# MANIFEST defaults to .skills-sync.yaml. Depends on: git, yq, diff, awk.
#
# Manifest schema:
#   source:
#     repo: https://github.com/evanharmon1/harmon-devkit.git
#     ref: v1.2.0            # pinned tag (or branch) — NOT a bare SHA
#     path: ai/skills        # optional; where skills live in the source (default)
#   categories: [universal, backend, frontend]
#   dest: .claude/skills     # shared with local skills; sync manages only what it vendored
#   agents:                  # OPTIONAL — omit the block entirely and nothing changes
#     names: [implementer]   # explicit list, or ["*"] for every agent at the pin
#     path: ai/agents        # optional; where agents live in the source (default)
#     dest: .claude/agents   # shared with local agents, same managed-set rule
#   schemas:                 # OPTIONAL — omit the block entirely and nothing changes
#     names: ["*"]           # explicit list of schema basenames (no .schema.json), or ["*"] for every schema at the pin
#     path: ai/schemas       # optional; where schemas live in the source (default)
#     dest: .claude/schemas  # shared with local schemas, same managed-set rule
#
# Agents and schemas ride the SAME manifest and therefore the same pinned ref as
# skills. For agents that is deliberate: a shared agent is thin and defers to a
# skill by reading it (`.claude/skills/<name>/SKILL.md`), so a version skew
# between the two would leave an agent following a procedure that no longer
# exists. Schemas ride the same pin for the parallel reason: a role's result is
# only valid against the schema version an agent or skill at that pin actually
# targets, so letting schemas drift to a different pin from skills/agents would
# let a vendored skill emit a shape its own vendored schema no longer describes.
# One ref, one `task sync:skills`, all three kinds of asset.
#
# Agents are single Markdown files, flat, so the agents pass has no categories
# and no legacy-stamp migration — it is the simpler twin of the skills pass, not
# a copy of it. Schemas are single JSON files, flat, so the schemas pass is the
# same simple twin shape too — no categories, no legacy-stamp migration. All
# three passes (skills, agents, schemas) use mutually exclusive destinations
# (refused below), so each owns its own provenance file and managed set.
set -euo pipefail

MANIFEST="${2:-.skills-sync.yaml}"

STATUS_NEVER_VENDORED=10
STATUS_PIN_MOVED=11
STATUS_UPSTREAM_NEWER=12

# A synchronisation journal lives in the shared skills destination while the
# installed tree is between provenance generations. It makes interruption a
# visible state instead of letting a missing stamp look like a fresh scaffold.
JOURNAL_NAME=".SKILLS_SYNC_JOURNAL"

WORKDIR=""
STAGEDIR=""
LOCKFD=""
# Keep the trap's own exit status at 0 — when WORKDIR is unset (the
# verify-offline path) a bare `[ -n "$WORKDIR" ] && rm` would return non-zero
# and clobber the script's real exit code.
cleanup() {
    [ -n "$WORKDIR" ] && rm -rf "$WORKDIR"
    [ -n "$STAGEDIR" ] && rm -rf "$STAGEDIR"
    if [ -n "$LOCKFD" ]; then
        exec 9<&-
        LOCKFD=""
    fi
    return 0
}
trap cleanup EXIT

die() {
    echo "sync-skills: $*" >&2
    exit 1
}

manifest_get() {
    yq -r "$1" "$MANIFEST"
}

require_tools() {
    command -v git >/dev/null 2>&1 || die "git is required"
    command -v yq >/dev/null 2>&1 || die "yq is required (https://github.com/mikefarah/yq)"
    [ -f "$MANIFEST" ] || die "manifest '$MANIFEST' not found"
}

# An absent or malformed selector must never mean "remove every managed skill".
# Only an explicit empty sequence expresses that intent. Validate before any
# clone, destination write, or never-vendored verification shortcut.
assert_categories() {
    [ "$(manifest_get '.categories | type')" = '!!seq' ] ||
        die "manifest: categories must be a list (use [] to vendor none)"
    [ "$(manifest_get '[.categories[] | select(type != "!!str" or . == "" or test("[\\x00\\r\\n]"))] | length')" = 0 ] ||
        die "manifest: categories entries must be non-empty single-line strings without NUL"
}

# assert_sane_name NAME — refuse path-traversal-shaped skill names before they
# reach an rm -rf / cp. Names come from the source tree and the provenance
# file, both repo-controlled, but a corrupted line must not become `rm -rf /`.
assert_sane_name() {
    case "$1" in
    "" | "." | ".." | */* | .*) die "refusing unsafe skill name '$1'" ;;
    esac
}

# agents_enabled — 0 when the manifest carries an `agents:` block. A manifest
# without one behaves exactly as it did before agents existed.
agents_enabled() {
    _ae="$(manifest_get '.agents')"
    [ -n "$_ae" ] && [ "$_ae" != "null" ]
}

# schemas_enabled — 0 when the manifest carries a `schemas:` block. A manifest
# without one behaves exactly as it did before schemas existed.
schemas_enabled() {
    _se="$(manifest_get '.schemas')"
    [ -n "$_se" ] && [ "$_se" != "null" ]
}

# repo_has_synced — 0 when this repo has run at least one sync, proven by ANY
# of the three provenance stamps existing.
#
# The "not synced yet, skip cleanly" rule exists for a FRESH SCAFFOLD, so that a
# newly generated repo's CI and pre-push stay green before its first sync. A
# fresh scaffold has none of the stamps. Once any one exists, a missing stamp
# for an asset kind the manifest requests is drift, not newness.
#
# Asked symmetrically on purpose: guarding one direction only moves the hole
# rather than closing it. Making the agents skip conditional on the skills stamp
# (and not the reverse) left a repo that had synced both, then lost its vendored
# skills, passing every check — the agents stamp proved a sync had run, and
# nothing consulted it. Schemas are checked the same symmetric way, for the same
# reason, against the same failure mode.
repo_has_synced() {
    [ -f "$(manifest_get '.dest')/.SKILLS_PROVENANCE" ] && return 0
    if agents_enabled; then
        [ -f "$(agents_dest)/.AGENTS_PROVENANCE" ] && return 0
    fi
    if schemas_enabled; then
        [ -f "$(schemas_dest)/.SCHEMAS_PROVENANCE" ] && return 0
    fi
    return 1
}

# normalize_path PATH — the canonical spelling of a repo-relative path, for
# comparing two of them.
#
# Rebuilt from components rather than pattern-substituted, because the substring
# approach is only ever an approximation: `a/./././b` defeats a single global
# `s#/\./#/#g` (the matches overlap), and each new alias shape needs another
# rule. Component rebuild is complete by construction.
#
# NOT canonicalization — no symlink resolution, no filesystem access, and `..`
# is deliberately PRESERVED so assert_safe_dest still sees and rejects it.
# What is dropped is exactly the set that names the same directory: `.`
# components, empty components from `//`, and a trailing slash.
normalize_path() {
    _np_out=""
    _np_in="$1"
    # Preserve absolute-ness. An absolute path's leading `/` produces an EMPTY
    # first component, which the loop drops like any other — silently turning
    # `/etc/agents` into `etc/agents`, a relative path that assert_safe_dest is
    # then happy to accept. Caught by the pre-existing unsafe-dest tests.
    _np_abs=""
    case "$_np_in" in
    /*) _np_abs="/" ;;
    esac
    while [ -n "$_np_in" ]; do
        _np_seg="${_np_in%%/*}"
        case "$_np_in" in
        */*) _np_in="${_np_in#*/}" ;;
        *) _np_in="" ;;
        esac
        case "$_np_seg" in
        "" | ".") continue ;;
        esac
        _np_out="${_np_out:+$_np_out/}$_np_seg"
    done
    printf '%s' "$_np_abs$_np_out"
}

# assert_safe_dest DEST KIND — refuse a destination that could reach outside the
# repo. Both passes delete paths under their dest, so this runs before any rm.
assert_safe_dest() {
    case "$1" in
    "" | "/" | "." | "..") die "refusing to vendor $2 into unsafe dest '$1'" ;;
    /*) die "refusing absolute $2 dest '$1' — $MANIFEST dest must be repo-relative" ;;
    ../* | */../* | */..) die "refusing $2 dest with a '..' traversal component: '$1'" ;;
    esac
}

# list_agent_names DIR — names (basename minus .md) of the agent files in DIR,
# one per line, sorted. Non-files and the provenance stamp never count.
list_agent_names() {
    _lan_dir="$1"
    [ -d "$_lan_dir" ] || return 0
    for _lan_f in "$_lan_dir"/*.md; do
        [ -f "$_lan_f" ] || continue # empty dir: glob stayed literal
        basename "$_lan_f" .md
    done | sort
}

# list_schema_names DIR — names (basename minus .schema.json) of the schema
# files in DIR, one per line, sorted. Non-files never count. Unlike
# list_agent_names, this needs no README special-case: the `*.schema.json` glob
# already excludes README.md (wrong suffix) and the fixtures/ subdirectory
# (not a file), so nothing extra has to be filtered out.
list_schema_names() {
    _lsn_dir="$1"
    [ -d "$_lsn_dir" ] || return 0
    for _lsn_f in "$_lsn_dir"/*.schema.json; do
        [ -f "$_lsn_f" ] || continue # empty dir: glob stayed literal
        basename "$_lsn_f" .schema.json
    done | sort
}

# list_skill_dirs DIR — names of the skill directories in DIR, one per line,
# sorted. Non-directories (.SKILLS_PROVENANCE, .gitkeep, …) never count.
list_skill_dirs() {
    _lsd_dir="$1"
    [ -d "$_lsd_dir" ] || return 0
    for _lsd_d in "$_lsd_dir"/*/; do
        [ -d "$_lsd_d" ] || continue # empty dir: glob stayed literal
        basename "${_lsd_d%/}"
    done | sort
}

# prov_field PROV FIELD — value of a `# FIELD: …` provenance header line.
prov_field() {
    head -n 1 < <(sed -n "s/^# $2:[[:space:]]*//p" "$1")
}

# status_prov_ref PROV — the ref recorded by a provenance stamp, or empty when
# the required stamp/ref is absent. Status is read-only, so a malformed or
# incomplete stamp is reported as not fully vendored rather than repaired.
status_prov_ref() {
    [ -f "$1" ] || return 0
    grep '^# managed:' "$1" >/dev/null || return 0
    prov_field "$1" "ref" | sed 's/ (.*//'
}

# status_version_parse TAG — validate a stable v<major>.<minor>.<patch> tag and
# expose its decimal components. This mirrors sync-devkit-release.sh's
# stable-tag shape gate: suffixes and malformed extra components are not release
# tags. Non-release refs return non-zero, so status can report latest=unknown
# without guessing about a branch or other manifest ref.
status_version_parse() {
    _svp_tag="$1"
    case "$_svp_tag" in
    v*) ;;
    *) return 1 ;;
    esac
    _svp_rest="${_svp_tag#v}"
    case "$_svp_rest" in
    "" | *[!0-9.]*) return 1 ;;
    esac
    case "$_svp_rest" in
    *..*) return 1 ;;
    esac
    _svp_dots="${_svp_rest//[!.]/}"
    [ "${#_svp_dots}" -eq 2 ] || return 1
    _svp_major="${_svp_rest%%.*}"
    _svp_tail="${_svp_rest#*.}"
    _svp_minor="${_svp_tail%%.*}"
    _svp_patch="${_svp_tail#*.}"
    for _svp_part in "$_svp_major" "$_svp_minor" "$_svp_patch"; do
        case "$_svp_part" in
        "" | *[!0-9]*) return 1 ;;
        esac
    done
    STATUS_VERSION_MAJOR="$_svp_major"
    STATUS_VERSION_MINOR="$_svp_minor"
    STATUS_VERSION_PATCH="$_svp_patch"
}

# status_decimal_order LEFT RIGHT — print 1 when two non-negative decimal
# strings compare as LEFT > RIGHT, 0 when equal, and -1 when LEFT < RIGHT.
# Leading zeros are removed as strings; no version component is converted to an
# integer, so the comparison works for components of any practical size.
status_decimal_order() {
    _sdo_left="$1"
    _sdo_right="$2"
    while [ "${#_sdo_left}" -gt 1 ]; do
        case "$_sdo_left" in
        0*) _sdo_left="${_sdo_left#0}" ;;
        *) break ;;
        esac
    done
    while [ "${#_sdo_right}" -gt 1 ]; do
        case "$_sdo_right" in
        0*) _sdo_right="${_sdo_right#0}" ;;
        *) break ;;
        esac
    done
    if [ "${#_sdo_left}" -gt "${#_sdo_right}" ]; then
        printf '1\n'
    elif [ "${#_sdo_left}" -lt "${#_sdo_right}" ]; then
        printf '%s\n' '-1'
    elif [ "$_sdo_left" = "$_sdo_right" ]; then
        printf '0\n'
    elif (
        LC_ALL=C
        [[ "$_sdo_left" > "$_sdo_right" ]]
    ); then
        printf '1\n'
    else
        printf '%s\n' '-1'
    fi
}

# status_version_newer LEFT RIGHT — compare two stable release tags by their
# semantic major, minor, and patch components. Invalid tags are never newer.
status_version_newer() {
    _svn_left="$1"
    _svn_right="$2"
    status_version_parse "$_svn_left" || return 1
    _svn_left_major="$STATUS_VERSION_MAJOR"
    _svn_left_minor="$STATUS_VERSION_MINOR"
    _svn_left_patch="$STATUS_VERSION_PATCH"
    status_version_parse "$_svn_right" || return 1
    _svn_right_major="$STATUS_VERSION_MAJOR"
    _svn_right_minor="$STATUS_VERSION_MINOR"
    _svn_right_patch="$STATUS_VERSION_PATCH"

    _svn_order="$(status_decimal_order "$_svn_left_major" "$_svn_right_major")"
    case "$_svn_order" in
    1) return 0 ;;
    -1) return 1 ;;
    esac
    _svn_order="$(status_decimal_order "$_svn_left_minor" "$_svn_right_minor")"
    case "$_svn_order" in
    1) return 0 ;;
    -1) return 1 ;;
    esac
    _svn_order="$(status_decimal_order "$_svn_left_patch" "$_svn_right_patch")"
    [ "$_svn_order" = 1 ]
}

# status_latest_tag REPO — inspect the remote's release tags exactly once and
# set STATUS_LATEST_TAG. The caller decides whether it is newer than the pinned
# ref. `git ls-remote` is deliberately the only network operation in status.
status_latest_tag() {
    _slt_repo="$1"
    STATUS_LATEST_TAG=""
    # Status remains useful when the single upstream probe is unavailable: the
    # caller must not invent an upstream-newer result from an indeterminate
    # read, and the promised line reports latest=unknown instead.
    if ! _slt_tags="$(git ls-remote --tags "$_slt_repo" 2>/dev/null)"; then
        return 0
    fi
    while IFS="$(printf '\t')" read -r _slt_oid _slt_ref; do
        [ -n "$_slt_oid" ] && [ -n "$_slt_ref" ] || continue
        case "$_slt_ref" in
        refs/tags/*) _slt_tag="${_slt_ref#refs/tags/}" ;;
        *) continue ;;
        esac
        _slt_tag="${_slt_tag%\^\{\}}"
        if ! status_version_parse "$_slt_tag" 2>/dev/null; then
            continue
        fi
        if [ -z "$STATUS_LATEST_TAG" ] ||
            status_version_newer "$_slt_tag" "$STATUS_LATEST_TAG"; then
            STATUS_LATEST_TAG="$_slt_tag"
        fi
    done <<EOF
$_slt_tags
EOF
}

# prov_list PROV FIELD — a comma-separated provenance field as a sorted
# one-per-line list (empty output for a missing line).
prov_list() {
    prov_field "$1" "$2" | tr ',' '\n' |
        sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | sort || true
}

# names_equal LEFT RIGHT — compare two newline name lists as sets.
names_equal() {
    [ "$(printf '%s\n' "$1" | grep -v '^$' | sort -u)" = \
        "$(printf '%s\n' "$2" | grep -v '^$' | sort -u)" ]
}

names_csv() {
    printf '%s\n' "$1" | grep -v '^$' | sort -u | paste -sd ',' - |
        sed 's/,/, /g' || true
}

journal_path() {
    printf '%s/%s' "$1" "$JOURNAL_NAME"
}

# retire_sync_journal DEST — make completed recovery state invisible before
# deleting it. A crash during recursive cleanup then leaves only private
# discarded scratch, never a journal that blocks verify or the next sync.
retire_sync_journal() {
    _rsj_path="$(journal_path "$1")"
    _rsj_cleanup="$(mktemp -d "$1/.skills-sync-cleanup.XXXXXX")"
    mv "$_rsj_path" "$_rsj_cleanup/journal"
    rm -rf "$_rsj_cleanup"
}

journal_resolved_commit() {
    _jrc_plan="$(journal_path "$1")/plan"
    [ -f "$_jrc_plan" ] && [ ! -L "$_jrc_plan" ] ||
        die "interrupted skills sync journal '$_jrc_plan' is incomplete — inspect it before re-syncing"
    _jrc_commit="$(prov_field "$_jrc_plan" "resolved")"
    [[ "$_jrc_commit" =~ ^[0-9a-fA-F]{40}$ ]] ||
        die "interrupted skills sync journal has an invalid recorded commit — inspect it before re-syncing"
    printf '%s\n' "$_jrc_commit"
}

# checkout_recorded_commit CLONE COMMIT — a moving branch may advance while a
# ready journal waits. Fetch the exact recorded object from the same source and
# resume that generation; the following ordinary sync will pick up the move.
checkout_recorded_commit() {
    git -C "$1" fetch --quiet --depth 1 origin "$2" ||
        die "recorded interrupted-sync commit '$2' is no longer available from the manifest source"
    git -C "$1" checkout --quiet --detach "$2" ||
        die "could not check out recorded interrupted-sync commit '$2'"
    _crc_actual="$(git -C "$1" rev-parse HEAD)"
    [ "$_crc_actual" = "$2" ] ||
        die "manifest source returned a different commit while resuming interrupted sync"
}

# acquire_sync_lock DEST — prevent two writers from creating competing plans.
# The descriptor stays open in this shell, so the kernel releases the lock on
# every exit path, including SIGKILL. Linux hosts use flock(1); macOS uses
# Perl's Fcntl flock on the inherited descriptor. A host with neither refuses
# to sync rather than risking concurrent journal writers.
acquire_sync_lock() {
    exec 9<"$1"
    if command -v flock >/dev/null 2>&1; then
        flock -n 9 || die "another skills sync is already writing '$1'"
    elif command -v perl >/dev/null 2>&1; then
        perl -MFcntl=:flock -e 'flock(STDIN, LOCK_EX | LOCK_NB) or exit 1' <&9 ||
            die "another skills sync is already writing '$1'"
    else
        die "sync requires flock (Linux) or Perl with Fcntl flock (macOS) to serialize skills writes"
    fi
    LOCKFD=9
}

# Compare the installed artifact, independent of Git config or diff drivers.
# Check symlinks before their targets, and executable permission as well as
# bytes. Quoted globs preserve hidden files and names containing whitespace.
tree_equal() {
    local entry left_target right_target left_exec right_exec
    if [ -L "$1" ]; then
        [ -L "$2" ] || return 1
        # Keep trailing newlines in link targets through command substitution.
        left_target="$(readlink "$1" && printf '.')" || return 1
        right_target="$(readlink "$2" && printf '.')" || return 1
        [ "$left_target" = "$right_target" ]
    elif [ -L "$2" ]; then
        return 1
    elif [ -f "$1" ]; then
        [ -f "$2" ] || return 1
        # Git records the owner execute bit. Effective access (-x) can be
        # granted by another class's bit or an ACL, especially for root.
        left_exec="$(find "$1" -prune -perm -u+x -print)" || return 1
        right_exec="$(find "$2" -prune -perm -u+x -print)" || return 1
        if [ -n "$left_exec" ]; then
            [ -n "$right_exec" ] || return 1
        else
            [ -z "$right_exec" ] || return 1
        fi
        cmp -s "$1" "$2"
    elif [ -d "$1" ]; then
        [ -d "$2" ] || return 1
        for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            tree_equal "$entry" "$2/${entry##*/}" || return 1
        done
        for entry in "$2"/* "$2"/.[!.]* "$2"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            [ -e "$1/${entry##*/}" ] || [ -L "$1/${entry##*/}" ] || return 1
        done
    else
        return 1
    fi
}

# Journal path components are recovery authority. Do not follow a symlink from
# a destination-controlled journal into another part of the checkout while
# recovering or publishing. Payloads may legitimately contain symlinks, so
# this validates only each directory root the writer traverses.
assert_real_directory() {
    _ard_tree="$1" _ard_label="$2"
    [ -d "$_ard_tree" ] && [ ! -L "$_ard_tree" ] ||
        die "$_ard_label must be a real directory, not a symlink"
}

assert_safe_journal_tree() {
    _asjt_path="$1"
    assert_real_directory "$_asjt_path/new" "interrupted skills sync journal new tree"
    assert_real_directory "$_asjt_path/old" "interrupted skills sync journal old tree"
    [ -f "$_asjt_path/new/.SKILLS_PROVENANCE" ] && [ ! -L "$_asjt_path/new/.SKILLS_PROVENANCE" ] ||
        die "interrupted skills sync journal has unsafe new provenance"
    if [ -e "$_asjt_path/old/.SKILLS_PROVENANCE" ] || [ -L "$_asjt_path/old/.SKILLS_PROVENANCE" ]; then
        [ -f "$_asjt_path/old/.SKILLS_PROVENANCE" ] && [ ! -L "$_asjt_path/old/.SKILLS_PROVENANCE" ] ||
            die "interrupted skills sync journal has unsafe old provenance"
    fi
    for _asjt_entry in "$_asjt_path/new"/* "$_asjt_path/old"/*; do
        [ -e "$_asjt_entry" ] || [ -L "$_asjt_entry" ] || continue
        [ -d "$_asjt_entry" ] && [ ! -L "$_asjt_entry" ] ||
            die "interrupted skills sync journal contains an unsafe entry ($_asjt_entry)"
    done
}

journal_field_equals() {
    grep -Fqx -- "# $2: $3" "$1/plan" ||
        die "interrupted skills sync journal '$1' does not match the current manifest — inspect it before re-syncing"
}

assert_no_sync_journal() {
    _ansj_path="$(journal_path "$1")"
    if [ -e "$_ansj_path" ] || [ -L "$_ansj_path" ]; then
        die "interrupted skills sync detected ($_ansj_path) — re-run 'task sync:skills' with the same manifest before verifying"
    fi
}

# prepare_sync_journal DEST OLD INCOMING RESOLVED AGENTS_DEST SCHEMAS_DEST
# stages every new skill and the next provenance before touching the live tree.
# The ready journal is published by a same-directory rename, so an interrupted
# copy remains disposable scratch and never becomes recovery authority.
prepare_sync_journal() {
    _psj_dest="$1" _psj_old="$2" _psj_incoming="$3" _psj_resolved="$4"
    _psj_journal="$(journal_path "$_psj_dest")"
    [ ! -e "$_psj_journal" ] && [ ! -L "$_psj_journal" ] ||
        die "interrupted skills sync journal '$_psj_journal' already exists — inspect it before syncing"
    STAGEDIR="$(mktemp -d "$_psj_dest/.skills-sync-stage.XXXXXX")"
    _psj_stage="$STAGEDIR"
    mkdir "$_psj_stage/new" "$_psj_stage/old"
    if [ -f "$_psj_dest/.SKILLS_PROVENANCE" ]; then
        cp "$_psj_dest/.SKILLS_PROVENANCE" "$_psj_stage/old/.SKILLS_PROVENANCE"
    fi
    {
        echo "# source: $(manifest_get '.source.repo')"
        echo "# ref: $(manifest_get '.source.ref')"
        echo "# resolved: $_psj_resolved"
        echo "# dest: $_psj_dest"
        echo "# path: $(manifest_get '.source.path // "ai/skills"')"
        echo "# categories: $(manifest_get '.categories | join(", ")')"
        echo "# incoming: $(names_csv "$_psj_incoming")"
    } >"$_psj_stage/plan.tmp"
    mv "$_psj_stage/plan.tmp" "$_psj_stage/plan"
    while IFS= read -r _psj_name; do
        [ -n "$_psj_name" ] || continue
        cp -R "$WORKDIR/vendor/$_psj_name" "$_psj_stage/new/$_psj_name"
    done <<EOF
$_psj_incoming
EOF
    write_provenance "$_psj_stage/new/.SKILLS_PROVENANCE.tmp" "$_psj_incoming" \
        "$_psj_resolved" "$5" "$6"
    mv "$_psj_stage/new/.SKILLS_PROVENANCE.tmp" "$_psj_stage/new/.SKILLS_PROVENANCE"
    printf '%s\n' ready >"$_psj_stage/READY.tmp"
    mv "$_psj_stage/READY.tmp" "$_psj_stage/READY"
    mv "$_psj_stage" "$_psj_journal"
    STAGEDIR=""
    assert_safe_journal_tree "$_psj_journal"
}

# load_sync_journal DEST INCOMING RESOLVED AGENTS_DEST SCHEMAS_DEST validates
# recovery material against both the current manifest and the pinned checkout.
load_sync_journal() {
    _lsj_path="$(journal_path "$1")"
    [ -d "$_lsj_path" ] && [ ! -L "$_lsj_path" ] &&
        [ -f "$_lsj_path/READY" ] && [ ! -L "$_lsj_path/READY" ] &&
        [ -f "$_lsj_path/plan" ] && [ ! -L "$_lsj_path/plan" ] &&
        [ -d "$_lsj_path/new" ] && [ -d "$_lsj_path/old" ] ||
        die "interrupted skills sync journal '$_lsj_path' is incomplete — inspect it before re-syncing"
    assert_safe_journal_tree "$_lsj_path"
    journal_field_equals "$_lsj_path" "source" "$(manifest_get '.source.repo')"
    journal_field_equals "$_lsj_path" "ref" "$(manifest_get '.source.ref')"
    journal_field_equals "$_lsj_path" "resolved" "$3"
    journal_field_equals "$_lsj_path" "dest" "$1"
    journal_field_equals "$_lsj_path" "path" "$(manifest_get '.source.path // "ai/skills"')"
    journal_field_equals "$_lsj_path" "categories" "$(manifest_get '.categories | join(", ")')"
    names_equal "$(prov_list "$_lsj_path/plan" "incoming")" "$2" ||
        die "interrupted skills sync journal '$_lsj_path' does not match the current incoming skills — inspect it before re-syncing"
    names_equal "$(list_skill_dirs "$_lsj_path/new")" "$2" ||
        die "interrupted skills sync journal '$_lsj_path' has an unexpected staged skill set — inspect it before re-syncing"
    write_provenance "$WORKDIR/expected-provenance" "$2" "$3" "$4" "$5"
    cmp -s "$_lsj_path/new/.SKILLS_PROVENANCE" "$WORKDIR/expected-provenance" ||
        die "interrupted skills sync journal '$_lsj_path' has unexpected staged provenance — inspect it before re-syncing"
    while IFS= read -r _lsj_name; do
        [ -n "$_lsj_name" ] || continue
        assert_sane_name "$_lsj_name"
        assert_real_directory "$_lsj_path/new/$_lsj_name" "staged skill '$_lsj_name'"
        tree_equal "$_lsj_path/new/$_lsj_name" "$WORKDIR/vendor/$_lsj_name" ||
            die "interrupted skills sync journal '$_lsj_path' differs from the pinned source — inspect it before re-syncing"
    done <<EOF
$2
EOF
    # The original stamp must remain live until the final publication. It is
    # the sole authorization for any old managed directory the recovery may
    # remove; a journal list is never sufficient authority for deletion.
    _lsj_prov="$1/.SKILLS_PROVENANCE"
    if [ -e "$_lsj_path/PUBLISHED" ] || [ -L "$_lsj_path/PUBLISHED" ]; then
        [ -f "$_lsj_path/PUBLISHED" ] && [ ! -L "$_lsj_path/PUBLISHED" ] &&
            grep -Fqx published "$_lsj_path/PUBLISHED" ||
            die "interrupted skills sync journal has unsafe publication marker"
        [ ! -L "$_lsj_prov" ] ||
            die "skills provenance changed while sync was interrupted — inspect it before retrying"
        if cmp -s "$_lsj_prov" "$_lsj_path/new/.SKILLS_PROVENANCE"; then
            SYNC_JOURNAL_COMPLETE=1
            return 0
        fi
    fi
    if [ -f "$_lsj_path/old/.SKILLS_PROVENANCE" ]; then
        [ ! -L "$_lsj_prov" ] ||
            die "skills provenance changed while sync was interrupted — inspect it before retrying"
        cmp -s "$_lsj_prov" "$_lsj_path/old/.SKILLS_PROVENANCE" ||
            die "skills provenance changed while sync was interrupted — inspect it before retrying"
    elif [ -e "$_lsj_prov" ] || [ -L "$_lsj_prov" ]; then
        die "skills provenance appeared while sync was interrupted — inspect it before retrying"
    fi
}

# publish_one_skill JOURNAL DEST NAME OLD_MANAGED publishes a complete staged
# directory by rename. Only a name still authorized by the old provenance may
# be removed. A new name already present must exactly match the staged input.
publish_one_skill() {
    _pos_journal="$1" _pos_dest="$2" _pos_name="$3" _pos_old="$4"
    _pos_target="$_pos_dest/$_pos_name"
    _pos_staged="$_pos_journal/new/$_pos_name"
    assert_real_directory "$_pos_staged" "staged skill '$_pos_name'"
    if grep -Fqx "$_pos_name" <<<"$_pos_old" &&
        [ ! -e "$_pos_journal/old/$_pos_name" ] && [ ! -L "$_pos_journal/old/$_pos_name" ]; then
        if [ -e "$_pos_target" ] || [ -L "$_pos_target" ]; then
            assert_real_directory "$_pos_target" "managed skill '$_pos_name'"
            mv "$_pos_target" "$_pos_journal/old/$_pos_name"
        fi
    fi
    if [ -e "$_pos_journal/old/$_pos_name" ] || [ -L "$_pos_journal/old/$_pos_name" ]; then
        assert_real_directory "$_pos_journal/old/$_pos_name" "saved managed skill '$_pos_name'"
    fi
    if [ -e "$_pos_target" ] || [ -L "$_pos_target" ]; then
        assert_real_directory "$_pos_target" "published skill '$_pos_name'"
        tree_equal "$_pos_target" "$_pos_staged" ||
            die "local skill '$_pos_name' appeared or changed while sync was interrupted — inspect it before retrying"
        return 0
    fi
    _pos_publish="$(mktemp -d "$_pos_journal/.publish.XXXXXX")"
    cp -R "$_pos_staged" "$_pos_publish/$_pos_name"
    mv "$_pos_publish/$_pos_name" "$_pos_target"
    rmdir "$_pos_publish"
}

# apply_sync_journal DEST OLD INCOMING atomically publishes each staged skill
# and marks the journal ready for finalization. The original stamp stays live
# until cmd_sync has also de-vendored any companion destinations it authorized.
apply_sync_journal() {
    _asj_dest="$1" _asj_old="$2" _asj_incoming="$3"
    _asj_path="$(journal_path "$_asj_dest")"
    if [ "${SYNC_JOURNAL_COMPLETE:-0}" -eq 1 ]; then
        return 0
    fi
    while IFS= read -r _asj_name; do
        [ -n "$_asj_name" ] || continue
        assert_sane_name "$_asj_name"
        if ! grep -Fqx "$_asj_name" <<<"$_asj_incoming"; then
            if [ ! -e "$_asj_path/old/$_asj_name" ] && [ ! -L "$_asj_path/old/$_asj_name" ] &&
                { [ -e "$_asj_dest/$_asj_name" ] || [ -L "$_asj_dest/$_asj_name" ]; }; then
                assert_real_directory "$_asj_dest/$_asj_name" "managed skill '$_asj_name'"
                mv "$_asj_dest/$_asj_name" "$_asj_path/old/$_asj_name"
            elif [ -e "$_asj_dest/$_asj_name" ] || [ -L "$_asj_dest/$_asj_name" ]; then
                assert_real_directory "$_asj_path/old/$_asj_name" "saved managed skill '$_asj_name'"
                die "local skill '$_asj_name' appeared while sync was interrupted — inspect it before retrying"
            fi
        fi
    done <<EOF
$_asj_old
EOF
    while IFS= read -r _asj_name; do
        [ -n "$_asj_name" ] || continue
        publish_one_skill "$_asj_path" "$_asj_dest" "$_asj_name" "$_asj_old"
    done <<EOF
$_asj_incoming
EOF
    if [ -e "$_asj_path/PUBLISHED" ] || [ -L "$_asj_path/PUBLISHED" ]; then
        [ -f "$_asj_path/PUBLISHED" ] && [ ! -L "$_asj_path/PUBLISHED" ] &&
            grep -Fqx published "$_asj_path/PUBLISHED" ||
            die "interrupted skills sync journal has unsafe publication marker"
    fi
    _asj_marker="$(mktemp "$_asj_path/.PUBLISHED.XXXXXX")"
    printf '%s\n' published >"$_asj_marker"
    mv "$_asj_marker" "$_asj_path/PUBLISHED"
}

# finalize_sync_journal DEST — replace provenance only after every deletion
# authorized by the previous stamp (including optional companion assets) has
# completed. A journal left at PUBLISHED is safely retryable.
finalize_sync_journal() {
    _fsj_dest="$1" _fsj_path="$(journal_path "$1")"
    if [ "${SYNC_JOURNAL_COMPLETE:-0}" -eq 1 ]; then
        retire_sync_journal "$_fsj_dest"
        return 0
    fi
    [ -f "$_fsj_path/PUBLISHED" ] && [ ! -L "$_fsj_path/PUBLISHED" ] &&
        grep -Fqx published "$_fsj_path/PUBLISHED" ||
        die "interrupted skills sync journal is not ready to finalize — inspect it before retrying"
    _fsj_prov="$_fsj_dest/.SKILLS_PROVENANCE"
    if [ -f "$_fsj_path/old/.SKILLS_PROVENANCE" ]; then
        [ ! -L "$_fsj_prov" ] ||
            die "skills provenance changed while sync was interrupted — inspect it before retrying"
        cmp -s "$_fsj_prov" "$_fsj_path/old/.SKILLS_PROVENANCE" ||
            die "skills provenance changed while sync was interrupted — inspect it before retrying"
    elif [ -e "$_fsj_prov" ] || [ -L "$_fsj_prov" ]; then
        die "skills provenance appeared while sync was interrupted — inspect it before retrying"
    fi
    _fsj_publish="$(mktemp "$_fsj_path/.publish-provenance.XXXXXX")"
    cp "$_fsj_path/new/.SKILLS_PROVENANCE" "$_fsj_publish"
    mv "$_fsj_publish" "$_fsj_prov"
    retire_sync_journal "$_fsj_dest"
}

# clone_ref REF OUTDIR — shallow-clone the manifest source at REF into OUTDIR
# and echo the resolved commit sha.
clone_ref() {
    _cr_repo="$(manifest_get '.source.repo')"
    [ -n "$_cr_repo" ] && [ "$_cr_repo" != "null" ] || die "manifest: .source.repo is required"
    rm -rf "$2"
    # Pinned by tag -> the clone lands in detached HEAD by design; silence the
    # advice so it doesn't clutter CI logs. Materialize tracked symlinks even
    # when ambient Git configuration would replace them with target-text files.
    git -c advice.detachedHead=false -c core.symlinks=true clone --quiet --depth 1 --branch "$1" "$_cr_repo" "$2" ||
        die "git clone of $_cr_repo @ $1 failed (bad ref, or no read access?)"
    git -C "$2" rev-parse HEAD
}

# Compare the installed artifact, independent of Git config or diff drivers.
# Check symlinks before their targets, and executable permission as well as
# bytes. Quoted globs preserve hidden files and names containing whitespace.
tree_equal() {
    local entry left_target right_target left_exec right_exec
    if [ -L "$1" ]; then
        [ -L "$2" ] || return 1
        # Keep trailing newlines in link targets through command substitution.
        left_target="$(readlink "$1" && printf '.')" || return 1
        right_target="$(readlink "$2" && printf '.')" || return 1
        [ "$left_target" = "$right_target" ]
    elif [ -L "$2" ]; then
        return 1
    elif [ -f "$1" ]; then
        [ -f "$2" ] || return 1
        # Git records the owner execute bit. Effective access (-x) can be
        # granted by another class's bit or an ACL, especially for root.
        left_exec="$(find "$1" -prune -perm -u+x -print)" || return 1
        right_exec="$(find "$2" -prune -perm -u+x -print)" || return 1
        if [ -n "$left_exec" ]; then
            [ -n "$right_exec" ] || return 1
        else
            [ -z "$right_exec" ] || return 1
        fi
        cmp -s "$1" "$2"
    elif [ -d "$1" ]; then
        [ -d "$2" ] || return 1
        for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            tree_equal "$entry" "$2/${entry##*/}" || return 1
        done
        for entry in "$2"/* "$2"/.[!.]* "$2"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            [ -e "$1/${entry##*/}" ] || [ -L "$1/${entry##*/}" ] || return 1
        done
    else
        return 1
    fi
}

# vendor_categories CLONE CATEGORIES OUTDIR — materialise the named categories
# (newline list) from CLONE, flattened, into OUTDIR.
vendor_categories() {
    _vc_src="$1/$(manifest_get '.source.path // "ai/skills"')"
    [ -d "$_vc_src" ] || die "source path not found in the pinned clone ($_vc_src)"
    mkdir -p "$3"
    while IFS= read -r _vc_cat; do
        [ -n "$_vc_cat" ] || continue
        _vc_catdir="$_vc_src/$_vc_cat"
        [ -d "$_vc_catdir" ] || die "category '$_vc_cat' missing in the pinned source"
        # A category may legitimately be empty (e.g. 'universal' before it has
        # skills) — vendor whatever SKILL.md-bearing dirs it holds, if any.
        for _vc_skilldir in "$_vc_catdir"/*/; do
            [ -d "$_vc_skilldir" ] || continue           # empty category: glob stayed literal
            [ -f "${_vc_skilldir}SKILL.md" ] || continue # skip drafts/placeholders (no SKILL.md)
            _vc_name="$(basename "${_vc_skilldir%/}")"
            assert_sane_name "$_vc_name"
            [ -e "$3/$_vc_name" ] && die "duplicate skill name '$_vc_name' across categories (dest is flattened)"
            cp -R "${_vc_skilldir%/}" "$3/$_vc_name"
        done
    done <<EOF
$2
EOF
}

# managed_names PROV DEST — the vendored dir names the sync owns, one per
# line. Requires $WORKDIR/devkit to hold a clone of the CURRENT manifest ref
# (both callers clone before calling). Three provenance generations:
#   * no provenance file      -> nothing is managed (never synced)
#   * `# managed:` line       -> exactly that list
#   * legacy stamp (no line)  -> the old wholesale-managed model; everything it
#     vendored is managed. That set is "dirs in DEST that the OLD pin's
#     recorded `# categories:` shipped" — always computed from the provenance,
#     never the current manifest (whose ref AND categories may both have
#     changed since), so a local skill added AFTER a legacy sync is never
#     claimed. Unchanged ref reuses the existing clone; a moved ref costs one
#     extra shallow clone.
managed_names() {
    _mn_prov="$1" _mn_dest="$2"
    [ -f "$_mn_prov" ] || return 0
    if grep '^# managed:' "$_mn_prov" >/dev/null; then
        prov_list "$_mn_prov" "managed"
        return 0
    fi
    _mn_oldref="$(prov_field "$_mn_prov" "ref" | sed 's/ (.*//')"
    [ -n "$_mn_oldref" ] || die "provenance '$_mn_prov' has no '# ref:' line — re-run sync manually after inspecting $_mn_dest"
    if [ "$_mn_oldref" = "$(manifest_get '.source.ref')" ]; then
        _mn_oldclone="$WORKDIR/devkit" # same ref -> same content; reuse the clone
    else
        _mn_oldclone="$WORKDIR/oldref"
        clone_ref "$_mn_oldref" "$_mn_oldclone" >/dev/null
    fi
    _mn_oldvendor="$WORKDIR/oldvendor"
    vendor_categories "$_mn_oldclone" "$(prov_list "$_mn_prov" "categories")" "$_mn_oldvendor"
    _mn_oldnames="$(list_skill_dirs "$_mn_oldvendor")"
    # dirs actually present in dest ∩ what the old pin shipped
    while IFS= read -r _mn_name; do
        [ -n "$_mn_name" ] || continue
        [ -d "$_mn_dest/$_mn_name" ] && echo "$_mn_name"
    done <<EOF
$_mn_oldnames
EOF
    return 0
}

# assert_agents_names — require `.agents.names` to be a YAML SEQUENCE.
#
# This is a data-loss guard, not a tidiness check. `yq '.agents.names[]'` exits
# 0 and prints NOTHING when the key is missing or holds a scalar — so
# `names: "*"`, the natural mis-spelling of `names: ["*"]`, would resolve the
# incoming set to empty, and the pass would then delete every agent it manages,
# write an empty `# managed:` stamp, and exit 0. `verify` would agree
# afterwards, because an empty managed set really is in sync with an empty
# incoming set. The typo destroys the vendored agents and every check reports
# success.
#
# A mapping is refused for the same reason it is dangerous: `[]` over a mapping
# iterates its VALUES, so `names: {a: b}` silently means `[b]`.
#
# An explicit empty sequence is allowed — `names: []` is an unambiguous "vendor
# no agents", the same way an empty `categories` list vendors no skills. What is
# refused is a shape that *reads* as a request and *resolves* as nothing.
assert_agents_names() {
    _aan_type="$(manifest_get '.agents.names | type')"
    case "$_aan_type" in
    '!!seq') return 0 ;;
    '!!null')
        die "manifest: agents.names is required when an 'agents:' block is present (use [] to vendor none)"
        ;;
    *)
        die "manifest: agents.names must be a list, got $_aan_type — write names: [\"*\"], not names: \"*\""
        ;;
    esac
}

# assert_schemas_names — require `.schemas.names` to be a YAML SEQUENCE.
#
# The same data-loss guard as assert_agents_names, for the same reason:
# `yq '.schemas.names[]'` exits 0 and prints NOTHING when the key is missing or
# holds a scalar — so `names: "*"`, the natural mis-spelling of `names: ["*"]`,
# would resolve the incoming set to empty, and the pass would then delete every
# schema it manages, write an empty `# managed:` stamp, and exit 0. `verify`
# would agree afterwards, because an empty managed set really is in sync with
# an empty incoming set. The typo destroys the vendored schemas and every check
# reports success.
#
# A mapping is refused for the same reason it is dangerous: `[]` over a mapping
# iterates its VALUES, so `names: {a: b}` silently means `[b]`.
#
# An explicit empty sequence is allowed — `names: []` is an unambiguous "vendor
# no schemas", the same way an empty `categories` list vendors no skills. What
# is refused is a shape that *reads* as a request and *resolves* as nothing.
assert_schemas_names() {
    _asn_type="$(manifest_get '.schemas.names | type')"
    case "$_asn_type" in
    '!!seq') return 0 ;;
    '!!null')
        die "manifest: schemas.names is required when a 'schemas:' block is present (use [] to vendor none)"
        ;;
    *)
        die "manifest: schemas.names must be a list, got $_asn_type — write names: [\"*\"], not names: \"*\""
        ;;
    esac
}

# vendor_agents CLONE NAMES OUTDIR — materialise the named agents (newline
# list, or the single entry `*` meaning every agent at the pin) from CLONE,
# flat, into OUTDIR.
vendor_agents() {
    _va_src="$1/$(manifest_get '.agents.path // "ai/agents"')"
    [ -d "$_va_src" ] || die "agents path not found in the pinned clone ($_va_src)"
    mkdir -p "$3"
    # The wildcard is resolved BEFORE assert_sane_name, which rejects `*` as an
    # unsafe name — it is a manifest sentinel, never a filename.
    if grep -xF '*' <<<"$2" >/dev/null; then
        [ "$(printf '%s\n' "$2" | grep -cv '^$')" -eq 1 ] ||
            die "manifest: agents.names is either [\"*\"] (every agent) or an explicit list, not both"
        for _va_f in "$_va_src"/*.md; do
            [ -f "$_va_f" ] || continue # no agents at this ref: glob stayed literal
            _va_n="$(basename "$_va_f" .md)"
            [ "$_va_n" = "README" ] && continue # documents the dir, is not an agent
            cp "$_va_f" "$3/$_va_n.md"
        done
        return 0
    fi
    while IFS= read -r _va_name; do
        [ -n "$_va_name" ] || continue
        assert_sane_name "$_va_name"
        [ "$_va_name" = "README" ] &&
            die "'README' is the agents directory's own doc, not an agent — drop it from $MANIFEST"
        [ -f "$_va_src/$_va_name.md" ] ||
            die "agent '$_va_name' missing in the pinned source ($_va_src/$_va_name.md)"
        cp "$_va_src/$_va_name.md" "$3/$_va_name.md"
    done <<EOF
$2
EOF
}

# vendor_schemas CLONE NAMES OUTDIR — materialise the named schemas (newline
# list, or the single entry `*` meaning every schema at the pin) from CLONE,
# flat, into OUTDIR. No README special-case: `*.schema.json` never matches
# README.md in the first place.
vendor_schemas() {
    _vs_src="$1/$(manifest_get '.schemas.path // "ai/schemas"')"
    [ -d "$_vs_src" ] || die "schemas path not found in the pinned clone ($_vs_src)"
    mkdir -p "$3"
    # The wildcard is resolved BEFORE assert_sane_name, which rejects `*` as an
    # unsafe name — it is a manifest sentinel, never a filename.
    if grep -qxF '*' <<<"$2"; then
        [ "$(printf '%s\n' "$2" | grep -cv '^$')" -eq 1 ] ||
            die "manifest: schemas.names is either [\"*\"] (every schema) or an explicit list, not both"
        for _vs_f in "$_vs_src"/*.schema.json; do
            [ -f "$_vs_f" ] || continue # no schemas at this ref: glob stayed literal
            _vs_n="$(basename "$_vs_f" .schema.json)"
            cp "$_vs_f" "$3/$_vs_n.schema.json"
        done
        return 0
    fi
    while IFS= read -r _vs_name; do
        [ -n "$_vs_name" ] || continue
        assert_sane_name "$_vs_name"
        [ -f "$_vs_src/$_vs_name.schema.json" ] ||
            die "schema '$_vs_name' missing in the pinned source ($_vs_src/$_vs_name.schema.json)"
        cp "$_vs_src/$_vs_name.schema.json" "$3/$_vs_name.schema.json"
    done <<EOF
$2
EOF
}

# agents_managed_names PROV — the vendored agent names the sync owns, one per
# line. Simpler than the skills equivalent: agents shipped with the `# managed:`
# line from their first release, so there is no legacy generation to reconstruct
# from an older pin. A stamp without the line is therefore not an old format —
# it is damage, and guessing what it owned could delete a local agent.
agents_managed_names() {
    [ -f "$1" ] || return 0
    grep '^# managed:' "$1" >/dev/null ||
        die "agents provenance '$1' has no '# managed:' line — inspect it by hand before re-syncing"
    prov_list "$1" "managed"
}

# schemas_managed_names PROV — the vendored schema names the sync owns, one per
# line. Simpler than the skills equivalent: schemas shipped with the
# `# managed:` line from their first release, so there is no legacy generation
# to reconstruct from an older pin. A stamp without the line is therefore not a
# legacy format — it is damage, and guessing what it owned could delete a local
# schema.
schemas_managed_names() {
    [ -f "$1" ] || return 0
    grep -q '^# managed:' "$1" ||
        die "schemas provenance '$1' has no '# managed:' line — inspect it by hand before re-syncing"
    prov_list "$1" "managed"
}

write_agents_provenance() {
    _wap_csv="$(echo "$2" | grep -v '^$' | paste -sd ',' - | sed 's/,/, /g' || true)"
    {
        echo "# VENDORED from harmon-devkit — DO NOT EDIT the managed agents here."
        echo "# source: $(manifest_get '.source.repo')"
        echo "# ref: $(manifest_get '.source.ref') ($3)"
        echo "# path: $(manifest_get '.agents.path // "ai/agents"')"
        echo "# names: $(manifest_get '.agents.names | join(", ")')"
        echo "# managed:${_wap_csv:+ $_wap_csv}"
        echo "# update: edit $MANIFEST, then run 'task sync:skills' and commit."
        echo "# Any file NOT listed on '# managed:' is a local agent owned by this"
        echo "# repo — the sync never touches it."
    } >"$1"
}

write_schemas_provenance() {
    _wsp_csv="$(echo "$2" | grep -v '^$' | paste -sd ',' - | sed 's/,/, /g' || true)"
    {
        echo "# VENDORED from harmon-devkit — DO NOT EDIT the managed schemas here."
        echo "# source: $(manifest_get '.source.repo')"
        echo "# ref: $(manifest_get '.source.ref') ($3)"
        echo "# path: $(manifest_get '.schemas.path // "ai/schemas"')"
        echo "# names: $(manifest_get '.schemas.names | join(", ")')"
        echo "# managed:${_wsp_csv:+ $_wsp_csv}"
        echo "# update: edit $MANIFEST, then run 'task sync:skills' and commit."
        echo "# Any file NOT listed on '# managed:' is a local schema owned by this"
        echo "# repo — the sync never touches it."
    } >"$1"
}

write_provenance() {
    _wp_managed_csv="$(echo "$2" | grep -v '^$' | paste -sd ',' - | sed 's/,/, /g' || true)"
    {
        echo "# VENDORED from harmon-devkit — DO NOT EDIT the managed skills here."
        echo "# source: $(manifest_get '.source.repo')"
        echo "# ref: $(manifest_get '.source.ref') ($3)"
        echo "# path: $(manifest_get '.source.path // "ai/skills"')"
        echo "# categories: $(manifest_get '.categories | join(", ")')"
        # Breadcrumbs for de-vendoring. `agents.dest`/`schemas.dest` live INSIDE
        # their own optional blocks, so deleting either block also deletes the
        # only record of where those files went — leaving vendored files that
        # claim to be managed, with nothing able to find them. The skills stamp
        # is always findable (`dest` is top-level and required), so it carries
        # both pointers.
        echo "# agents-dest:${4:+ $4}"
        echo "# schemas-dest:${5:+ $5}"
        echo "# managed:${_wp_managed_csv:+ $_wp_managed_csv}"
        echo "# update: edit $MANIFEST, then run 'task sync:skills' and commit."
        echo "# Any directory NOT listed on '# managed:' is a local skill owned by this"
        echo "# repo — the sync never touches it."
    } >"$1"
}

# agents_dest — the validated agents destination. Also refuses sharing the
# skills dest: two independent managed sets over one directory would each have
# to reason about the other's deletions, and that is a correctness argument
# worth not having.
agents_dest() {
    _ad="$(manifest_get '.agents.dest')"
    [ -n "$_ad" ] && [ "$_ad" != "null" ] || die "manifest: agents.dest is required when an 'agents:' block is present"
    _ad="$(normalize_path "$_ad")"
    assert_safe_dest "$_ad" "agents"
    # Not just inequality — NON-OVERLAP. Either dest containing the other is the
    # same hazard as sharing one: the skills pass does `rm -rf` on a managed
    # skill directory, so an agents dest nested inside one is deleted wholesale
    # (stamp, managed agents, and any LOCAL agent parked there) on every sync,
    # and agent files inside a skill directory fail skill verification anyway.
    # Trailing slashes are stripped so `vend/skills/` and `vend/skills` cannot
    # spell the same directory two ways and slip past a string compare.
    # Normalize before comparing: `./vend/skills/x` and `vend/skills/x` name the
    # same directory, and only the second was caught by a string compare.
    _ad="$(normalize_path "$_ad")"
    _sd="$(normalize_path "$(manifest_get '.dest')")"
    case "$_ad" in
    "$_sd" | "$_sd"/*)
        die "manifest: agents.dest ('$_ad') must not be the skills dest or live inside it — each pass owns its own directory"
        ;;
    esac
    case "$_sd" in
    "$_ad"/*)
        die "manifest: the skills dest ('$_sd') lives inside agents.dest ('$_ad') — each pass owns its own directory"
        ;;
    esac
    echo "$_ad"
}

# schemas_dest — the validated schemas destination. Also refuses sharing the
# skills dest, and — when agents are enabled — the agents dest: three-way
# non-overlap, for the same reason agents_dest refuses sharing the skills dest.
# Independent managed sets over one directory would each have to reason about
# the other's deletions, and that is a correctness argument worth not having.
schemas_dest() {
    _scd_dest="$(manifest_get '.schemas.dest')"
    [ -n "$_scd_dest" ] && [ "$_scd_dest" != "null" ] || die "manifest: schemas.dest is required when a 'schemas:' block is present"
    _scd_dest="$(normalize_path "$_scd_dest")"
    assert_safe_dest "$_scd_dest" "schemas"
    # Not just inequality — NON-OVERLAP, against the skills dest first. Either
    # dest containing the other is the same hazard as sharing one: the skills
    # pass does `rm -rf` on a managed skill directory, so a schemas dest nested
    # inside one is deleted wholesale (stamp, managed schemas, and any LOCAL
    # schema parked there) on every sync. Normalize before comparing — a
    # trailing slash or a `./` alias must not spell the same directory a second
    # way past a bare string compare.
    _scd_skills="$(normalize_path "$(manifest_get '.dest')")"
    case "$_scd_dest" in
    "$_scd_skills" | "$_scd_skills"/*)
        die "manifest: schemas.dest ('$_scd_dest') must not be the skills dest or live inside it — each pass owns its own directory"
        ;;
    esac
    case "$_scd_skills" in
    "$_scd_dest"/*)
        die "manifest: the skills dest ('$_scd_skills') lives inside schemas.dest ('$_scd_dest') — each pass owns its own directory"
        ;;
    esac
    # Then against the agents dest, when agents are in play. Local temp names
    # are distinct from agents_dest's own (_ad/_sd) on purpose: agents_dest is
    # called mid-function here, and this shell has no `local` — reusing its
    # variable names would have it clobber ours out from under us.
    if agents_enabled; then
        _scd_agents="$(agents_dest)"
        case "$_scd_dest" in
        "$_scd_agents" | "$_scd_agents"/*)
            die "manifest: schemas.dest ('$_scd_dest') must not be the agents dest or live inside it — each pass owns its own directory"
            ;;
        esac
        case "$_scd_agents" in
        "$_scd_dest"/*)
            die "manifest: the agents dest ('$_scd_agents') lives inside schemas.dest ('$_scd_dest') — each pass owns its own directory"
            ;;
        esac
    fi
    echo "$_scd_dest"
}

# orphaned_agents_dest PROV — echo the agents dest recorded on a skills stamp
# whose manifest no longer requests agents, when agents are still vendored
# there. Empty when there is nothing to de-vendor.
#
# Only ever called with agents DISABLED, so the dest cannot come from the
# manifest — it comes from the stamp, which is why the breadcrumb exists. It is
# validated like any other dest before anything deletes under it: the stamp is
# committed config, but a corrupted line must not become an rm.
orphaned_agents_dest() {
    [ -f "$1" ] || return 0
    _oad="$(prov_field "$1" "agents-dest")"
    [ -n "$_oad" ] || return 0
    _oad="$(normalize_path "$_oad")"
    [ -f "$_oad/.AGENTS_PROVENANCE" ] || return 0
    echo "$_oad"
}

# orphaned_schemas_dest PROV — echo the schemas dest recorded on a skills stamp
# whose manifest no longer requests schemas, when schemas are still vendored
# there. Empty when there is nothing to de-vendor.
#
# Only ever called with schemas DISABLED, so the dest cannot come from the
# manifest — it comes from the stamp, which is why the breadcrumb exists. It is
# validated like any other dest before anything deletes under it: the stamp is
# committed config, but a corrupted line must not become an rm.
orphaned_schemas_dest() {
    [ -f "$1" ] || return 0
    _osd="$(prov_field "$1" "schemas-dest")"
    [ -n "$_osd" ] || return 0
    _osd="$(normalize_path "$_osd")"
    [ -f "$_osd/.SCHEMAS_PROVENANCE" ] || return 0
    echo "$_osd"
}

# assert_orphan_usable DEST PROV_NAME — validate a de-vendor target, in PARENT
# context. PROV_NAME is the provenance filename to look for under DEST
# (`.AGENTS_PROVENANCE` or `.SCHEMAS_PROVENANCE`) — one function shared by both
# passes, since the failure mode and the fix are identical either way, and
# PROV_NAME already names the kind in every message that quotes the path.
#
# Deliberately not inside orphaned_agents_dest/orphaned_schemas_dest, which run
# inside `$( )`. `die` there exits only the subshell: the message prints, the
# caller's `[ -n "$x" ] || return 0` reads the empty result as "nothing to do",
# and the run continues reporting success. Observed exactly that — a damaged
# orphan stamp printed its error, the sync exited 0, and the skills stamp was
# rewritten with an empty breadcrumb, leaving the orphaned files no later run
# could find.
#
# So the checks that must ABORT live here, where the shell is the parent and
# `die` means what it says, and they run before the skills pass mutates
# anything.
assert_orphan_usable() {
    assert_safe_dest "$1" "orphaned vendored files"
    _aou_prov="$1/$2"
    grep '^# managed:' "$_aou_prov" >/dev/null ||
        die "provenance '$_aou_prov' has no '# managed:' line — inspect it by hand before re-syncing"
    # Every NAME too, not just the line's presence. devendor_agents/
    # devendor_schemas validate each name before their `rm`, which is correct
    # but too late: by then the skills stamp carries an empty breadcrumb, so
    # aborting there leaves the orphan no later run can find. Validating here —
    # parent context, pre-mutation — means a stamp carrying `../bad` aborts
    # with the pointer still intact.
    while IFS= read -r _aou_n; do
        [ -n "$_aou_n" ] || continue
        assert_sane_name "$_aou_n"
    done <<EOF
$(prov_list "$_aou_prov" "managed")
EOF
}

# stale_agents_dest PROV CURRENT — the agents dest a previous sync used and this
# one no longer will, when agents are still vendored there. Empty when there is
# nothing to clean up. CURRENT is the dest this run will use, or empty when the
# manifest no longer requests agents at all.
#
# Moving `agents.dest` is the same stranding bug as deleting the block, one
# variant over: the pass would vendor into the new location, leave the old one
# untouched, and both verify modes would inspect only the new one and pass. The
# old copy stays on disk, still stamped, still loaded by the harness.
stale_agents_dest() {
    _sad="$(orphaned_agents_dest "$1")"
    [ -n "$_sad" ] || return 0
    [ "$_sad" != "$(normalize_path "$2")" ] || return 0
    echo "$_sad"
}

# stale_schemas_dest PROV CURRENT — the schemas dest a previous sync used and
# this one no longer will, when schemas are still vendored there. Empty when
# there is nothing to clean up. CURRENT is the dest this run will use, or empty
# when the manifest no longer requests schemas at all.
#
# Moving `schemas.dest` is the same stranding bug as deleting the block, one
# variant over: the pass would vendor into the new location, leave the old one
# untouched, and both verify modes would inspect only the new one and pass. The
# old copy stays on disk, still stamped, still loaded by the harness.
stale_schemas_dest() {
    _ssd="$(orphaned_schemas_dest "$1")"
    [ -n "$_ssd" ] || return 0
    [ "$_ssd" != "$(normalize_path "$2")" ] || return 0
    echo "$_ssd"
}

# devendor_agents DEST — remove the agents this sync previously managed, plus
# their stamp, after the manifest stopped requesting them.
#
# A vendoring tool needs an un-vendoring path. Without one, deleting the
# `agents:` block silently stranded every vendored agent: still on disk, still
# loaded by the harness, still stamped DO NOT EDIT, pinned to a ref nothing will
# ever bump, and invisible to both drift checks. Deletes only what the stamp's
# `# managed:` line claims — a local agent in the same directory is untouched,
# exactly as during a normal sync.
devendor_agents() {
    _dv_prov="$1/.AGENTS_PROVENANCE"
    _dv_managed="$(agents_managed_names "$_dv_prov")"
    _dv_n=0
    while IFS= read -r _dv_name; do
        [ -n "$_dv_name" ] || continue
        assert_sane_name "$_dv_name"
        rm -f "${1:?}/${_dv_name:?}.md"
        _dv_n=$((_dv_n + 1))
    done <<EOF
$_dv_managed
EOF
    rm -f "$_dv_prov"
    echo "de-vendored $_dv_n agent(s) from $1 — ${2:-the manifest no longer requests agents}"
}

# devendor_schemas DEST NOTE — remove the schemas this sync previously managed,
# plus their stamp, after the manifest stopped requesting them. Twin of
# devendor_agents; see there for the rationale.
devendor_schemas() {
    _dvs_prov="$1/.SCHEMAS_PROVENANCE"
    _dvs_managed="$(schemas_managed_names "$_dvs_prov")"
    _dvs_n=0
    while IFS= read -r _dvs_name; do
        [ -n "$_dvs_name" ] || continue
        assert_sane_name "$_dvs_name"
        rm -f "${1:?}/${_dvs_name:?}.schema.json"
        _dvs_n=$((_dvs_n + 1))
    done <<EOF
$_dvs_managed
EOF
    rm -f "$_dvs_prov"
    echo "de-vendored $_dvs_n schema(s) from $1 — ${2:-the manifest no longer requests schemas}"
}

# agents_preflight CLONE — resolve and validate everything the agents pass
# needs, WITHOUT mutating anything. Every way the pass can die lives here, so
# cmd_sync can run it before the skills pass starts deleting.
#
# Ordering matters more than it looks. Both kinds of asset are pinned to one ref
# precisely so a consumer cannot end up with skills at the new pin and agents at
# the old one; a sync that replaced skills and then died on an agent collision
# would create that exact skew, while reporting failure. Preflighting keeps the
# run all-or-nothing up to the point where only I/O can fail.
#
# Results land in _AGP_* globals for agents_apply.
agents_preflight() {
    _AGP_DEST="$(agents_dest)"
    _AGP_PROV="$_AGP_DEST/.AGENTS_PROVENANCE"
    assert_agents_names
    vendor_agents "$1" "$(manifest_get '.agents.names[]')" "$WORKDIR/vendor-agents"
    _AGP_INCOMING="$(list_agent_names "$WORKDIR/vendor-agents")"
    _AGP_MANAGED="$(agents_managed_names "$_AGP_PROV")"

    # Collision gate: a file we do not own that an incoming agent wants is local
    # work. Checked here, before ANY deletion anywhere in the run.
    while IFS= read -r _agp_name; do
        [ -n "$_agp_name" ] || continue
        if [ -e "$_AGP_DEST/$_agp_name.md" ] && ! grep -xF "$_agp_name" <<<"$_AGP_MANAGED" >/dev/null; then
            die "local agent '$_agp_name' collides with an incoming vendored agent — rename the local file or drop it from $MANIFEST"
        fi
    done <<EOF
$_AGP_INCOMING
EOF
    # Names about to be rm'd are validated here too, for the same reason.
    while IFS= read -r _agp_name; do
        [ -n "$_agp_name" ] || continue
        assert_sane_name "$_agp_name"
    done <<EOF
$_AGP_MANAGED
EOF
}

# schemas_preflight CLONE — resolve and validate everything the schemas pass
# needs, WITHOUT mutating anything. Twin of agents_preflight; see there for why
# this runs before any pass starts deleting.
#
# Results land in _SCP_* globals for schemas_apply.
schemas_preflight() {
    _SCP_DEST="$(schemas_dest)"
    _SCP_PROV="$_SCP_DEST/.SCHEMAS_PROVENANCE"
    assert_schemas_names
    vendor_schemas "$1" "$(manifest_get '.schemas.names[]')" "$WORKDIR/vendor-schemas"
    _SCP_INCOMING="$(list_schema_names "$WORKDIR/vendor-schemas")"
    _SCP_MANAGED="$(schemas_managed_names "$_SCP_PROV")"

    # Collision gate: a file we do not own that an incoming schema wants is
    # local work. Checked here, before ANY deletion anywhere in the run.
    while IFS= read -r _scp_name; do
        [ -n "$_scp_name" ] || continue
        if [ -e "$_SCP_DEST/$_scp_name.schema.json" ] && ! grep -qxF "$_scp_name" <<<"$_SCP_MANAGED"; then
            die "local schema '$_scp_name' collides with an incoming vendored schema — rename the local file or drop it from $MANIFEST"
        fi
    done <<EOF
$_SCP_INCOMING
EOF
    # Names about to be rm'd are validated here too, for the same reason.
    while IFS= read -r _scp_name; do
        [ -n "$_scp_name" ] || continue
        assert_sane_name "$_scp_name"
    done <<EOF
$_SCP_MANAGED
EOF
}

# agents_apply RESOLVED_SHA — mutate the agents dest using what
# agents_preflight resolved. Replaces only what this sync owns.
agents_apply() {
    _sa_dest="$_AGP_DEST"
    _sa_prov="$_AGP_PROV"
    _sa_incoming="$_AGP_INCOMING"
    _sa_managed="$_AGP_MANAGED"

    while IFS= read -r _sa_name; do
        [ -n "$_sa_name" ] || continue
        assert_sane_name "$_sa_name"
        rm -f "${_sa_dest:?}/${_sa_name:?}.md"
    done <<EOF
$_sa_managed
EOF
    rm -f "$_sa_prov"
    mkdir -p "$_sa_dest"
    _sa_n=0
    while IFS= read -r _sa_name; do
        [ -n "$_sa_name" ] || continue
        cp "$WORKDIR/vendor-agents/$_sa_name.md" "$_sa_dest/$_sa_name.md"
        _sa_n=$((_sa_n + 1))
    done <<EOF
$_sa_incoming
EOF
    write_agents_provenance "$_sa_prov" "$_sa_incoming" "$1"
    echo "vendored $_sa_n agent(s) → $_sa_dest @ $(manifest_get '.source.ref')"
}

# schemas_apply RESOLVED_SHA — mutate the schemas dest using what
# schemas_preflight resolved. Replaces only what this sync owns.
schemas_apply() {
    _scap_dest="$_SCP_DEST"
    _scap_prov="$_SCP_PROV"
    _scap_incoming="$_SCP_INCOMING"
    _scap_managed="$_SCP_MANAGED"

    while IFS= read -r _scap_name; do
        [ -n "$_scap_name" ] || continue
        assert_sane_name "$_scap_name"
        rm -f "${_scap_dest:?}/${_scap_name:?}.schema.json"
    done <<EOF
$_scap_managed
EOF
    rm -f "$_scap_prov"
    mkdir -p "$_scap_dest"
    _scap_n=0
    while IFS= read -r _scap_name; do
        [ -n "$_scap_name" ] || continue
        cp "$WORKDIR/vendor-schemas/$_scap_name.schema.json" "$_scap_dest/$_scap_name.schema.json"
        _scap_n=$((_scap_n + 1))
    done <<EOF
$_scap_incoming
EOF
    write_schemas_provenance "$_scap_prov" "$_scap_incoming" "$1"
    echo "vendored $_scap_n schema(s) → $_scap_dest @ $(manifest_get '.source.ref')"
}

cmd_sync() {
    require_tools
    assert_categories
    WORKDIR="$(mktemp -d)"
    dest="$(manifest_get '.dest')"
    # dest is committed config (.skills-sync.yaml), but sync deletes paths under
    # it — so refuse anything that could reach outside the repo before any rm.
    assert_safe_dest "$dest" "skills"
    mkdir -p "$dest"
    acquire_sync_lock "$dest"
    # Validate the agents and schemas dests too, before the skills pass starts
    # deleting: a manifest that would be rejected halfway through should be
    # rejected before anything is removed.
    if agents_enabled; then agents_dest >/dev/null; fi
    if schemas_enabled; then schemas_dest >/dev/null; fi
    ref="$(manifest_get '.source.ref')"
    [ -n "$ref" ] && [ "$ref" != "null" ] || die "manifest: .source.ref is required"
    prov="$dest/.SKILLS_PROVENANCE"
    journal="$(journal_path "$dest")"

    resolved="$(clone_ref "$ref" "$WORKDIR/devkit")"
    if [ -e "$journal" ] || [ -L "$journal" ]; then
        _cs_recorded="$(journal_resolved_commit "$dest")"
        if [ "$_cs_recorded" != "$resolved" ]; then
            checkout_recorded_commit "$WORKDIR/devkit" "$_cs_recorded"
            resolved="$_cs_recorded"
        fi
    fi
    vendor_categories "$WORKDIR/devkit" "$(manifest_get '.categories[]')" "$WORKDIR/vendor"
    incoming="$(list_skill_dirs "$WORKDIR/vendor")"

    if [ -f "$prov" ] && ! grep '^# managed:' "$prov" >/dev/null; then
        echo "sync-skills: legacy provenance stamp — computing the vendored set from the old pin, then upgrading the stamp"
    fi
    old_managed="$(managed_names "$prov" "$dest")"

    # Collision gate BEFORE any deletion: an existing dir that we do not own
    # and that an incoming skill wants is local work — never overwrite it.
    if [ ! -e "$journal" ] && [ ! -L "$journal" ]; then
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            if [ -e "$dest/$name" ] && ! grep -Fqx "$name" <<<"$old_managed"; then
                die "local skill '$name' collides with an incoming vendored skill — rename the local dir or drop its category from $MANIFEST"
            fi
        done <<EOF
$incoming
EOF
    fi

    # Capture the de-vendor breadcrumbs BEFORE anything rewrites the stamp. The
    # skills pass deletes and re-writes $prov further down, and the new stamp is
    # written with empty `# agents-dest:`/`# schemas-dest:` lines for whichever
    # pass is disabled on this run — so reading it afterwards would always find
    # nothing to de-vendor, and the orphaned files would survive the very run
    # meant to remove them.
    # Covers BOTH stranding cases per pass: the block removed entirely, and its
    # dest moved while the block stays. Either way the previous location is only
    # recoverable from the breadcrumb, which the skills pass is about to erase.
    if agents_enabled; then
        _cs_orphan="$(stale_agents_dest "$prov" "$(agents_dest)")"
    else
        _cs_orphan="$(stale_agents_dest "$prov" "")"
    fi
    [ -z "$_cs_orphan" ] || assert_orphan_usable "$_cs_orphan" ".AGENTS_PROVENANCE"
    if schemas_enabled; then
        _cs_sorphan="$(stale_schemas_dest "$prov" "$(schemas_dest)")"
    else
        _cs_sorphan="$(stale_schemas_dest "$prov" "")"
    fi
    [ -z "$_cs_sorphan" ] || assert_orphan_usable "$_cs_sorphan" ".SCHEMAS_PROVENANCE"

    # Preflight the agents and schemas passes while the tree is still untouched.
    # Everything that can make either die — a name absent at the pin, a corrupt
    # stamp, a collision with a local file — is resolved here, so the run cannot
    # replace skills and then fail, leaving assets skewed across pins.
    if agents_enabled; then agents_preflight "$WORKDIR/devkit"; fi
    if schemas_enabled; then schemas_preflight "$WORKDIR/devkit"; fi
    _cs_adest=""
    if agents_enabled; then _cs_adest="$(agents_dest)"; fi
    _cs_sdest=""
    if schemas_enabled; then _cs_sdest="$(schemas_dest)"; fi

    # The skills pass is transactional on its own: a ready journal contains a
    # complete staged candidate, but the previous provenance remains live until
    # the final atomic stamp replacement. Agents and schemas retain their
    # established passes below; their preflight above prevents a skewed run.
    SYNC_JOURNAL_COMPLETE=0
    if [ -e "$journal" ] || [ -L "$journal" ]; then
        load_sync_journal "$dest" "$incoming" "$resolved" "$_cs_adest" "$_cs_sdest"
    else
        prepare_sync_journal "$dest" "$old_managed" "$incoming" "$resolved" "$_cs_adest" "$_cs_sdest"
    fi
    apply_sync_journal "$dest" "$old_managed" "$incoming"

    # The old skills stamp is still live here. Its companion-destination
    # breadcrumbs authorize these removals, so complete them before replacing
    # that stamp and retiring the recovery journal.
    if [ -n "$_cs_orphan" ]; then
        if agents_enabled; then
            devendor_agents "$_cs_orphan" "agents.dest moved to $(agents_dest)"
        else
            devendor_agents "$_cs_orphan"
        fi
    fi
    if [ -n "$_cs_sorphan" ]; then
        if schemas_enabled; then
            devendor_schemas "$_cs_sorphan" "schemas.dest moved to $(schemas_dest)"
        else
            devendor_schemas "$_cs_sorphan"
        fi
    fi
    finalize_sync_journal "$dest"

    n=0
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        n=$((n + 1))
    done <<EOF
$incoming
EOF
    cats="$(manifest_get '.categories | join(", ")')"
    if [ "$n" -eq 0 ]; then
        echo "vendored [$cats] → $dest @ $ref (0 skills — categories are empty at this ref)"
    else
        echo "vendored $n skill(s) [$cats] → $dest @ $ref"
    fi

    if agents_enabled; then agents_apply "$resolved"; fi
    if schemas_enabled; then schemas_apply "$resolved"; fi
}

# verify_agents_pass CLONE — drift-check the vendored agents against the pin.
# Requires CLONE to hold a clone of the manifest ref. Dies on drift.
verify_agents_pass() {
    _vap_dest="$(agents_dest)"
    _vap_prov="$_vap_dest/.AGENTS_PROVENANCE"
    _vap_stale="$(stale_agents_dest "$(manifest_get '.dest')/.SKILLS_PROVENANCE" "$_vap_dest")"
    if [ -n "$_vap_stale" ]; then
        assert_orphan_usable "$_vap_stale" ".AGENTS_PROVENANCE"
        die "agents are still vendored in $_vap_stale but agents.dest is now $_vap_dest — run 'task sync:skills' to de-vendor the old location, and commit"
    fi
    if [ ! -f "$_vap_prov" ]; then
        # "Not synced yet" is only benign on a repo that has never synced at
        # all. Where the SKILLS stamp exists, this repo has run the sync — so a
        # missing agents stamp means the `agents:` block was added and never
        # applied, and skipping would let agent adoption pass CI with no agent
        # files committed. That is exactly the drift this feature exists to
        # catch, so it fails instead.
        if repo_has_synced; then
            die "manifest requests agents but none are vendored ($_vap_prov missing) — run 'task sync:skills' and commit"
        fi
        echo "verify:skills: agents not synced yet — skipping (run 'task sync:skills')"
        return 0
    fi
    _vap_ref="$(manifest_get '.source.ref')"
    _vap_pinned="$(prov_field "$_vap_prov" "ref" | sed 's/ (.*//')"
    [ "$_vap_pinned" = "$_vap_ref" ] ||
        die "vendored agents ref ($_vap_pinned) != manifest ref ($_vap_ref) — run 'task sync:skills' and commit"

    assert_agents_names
    vendor_agents "$1" "$(manifest_get '.agents.names[]')" "$WORKDIR/vendor-agents"
    _vap_incoming="$(list_agent_names "$WORKDIR/vendor-agents")"
    _vap_managed="$(agents_managed_names "$_vap_prov")"

    _vap_drift=0
    while IFS= read -r _vap_n; do
        [ -n "$_vap_n" ] || continue
        if ! tree_equal "$_vap_dest/$_vap_n.md" "$WORKDIR/vendor-agents/$_vap_n.md"; then
            echo "✗ vendored agent '$_vap_n' differs from the pin:" >&2
            diff "$_vap_dest/$_vap_n.md" "$WORKDIR/vendor-agents/$_vap_n.md" >&2 || true
            _vap_drift=1
        fi
    done <<EOF
$_vap_incoming
EOF
    # A managed agent no longer named by the manifest is a leftover to clean up.
    while IFS= read -r _vap_n; do
        [ -n "$_vap_n" ] || continue
        if ! grep -xF "$_vap_n" <<<"$_vap_incoming" >/dev/null; then
            echo "✗ '$_vap_n' is vendored (managed) but no longer shipped by the pin" >&2
            _vap_drift=1
        fi
    done <<EOF
$_vap_managed
EOF
    if [ "$_vap_drift" -ne 0 ]; then
        echo "" >&2
        die "run 'task sync:skills' and commit the result."
    fi
    echo "✓ vendored agents in sync with $_vap_ref (local agents untouched/ignored)"
}

# verify_schemas_pass CLONE — drift-check the vendored schemas against the pin.
# Requires CLONE to hold a clone of the manifest ref. Dies on drift. Twin of
# verify_agents_pass; see there for the rationale behind each check.
verify_schemas_pass() {
    _vsp_dest="$(schemas_dest)"
    _vsp_prov="$_vsp_dest/.SCHEMAS_PROVENANCE"
    _vsp_stale="$(stale_schemas_dest "$(manifest_get '.dest')/.SKILLS_PROVENANCE" "$_vsp_dest")"
    if [ -n "$_vsp_stale" ]; then
        assert_orphan_usable "$_vsp_stale" ".SCHEMAS_PROVENANCE"
        die "schemas are still vendored in $_vsp_stale but schemas.dest is now $_vsp_dest — run 'task sync:skills' to de-vendor the old location, and commit"
    fi
    if [ ! -f "$_vsp_prov" ]; then
        # "Not synced yet" is only benign on a repo that has never synced at
        # all. Where the SKILLS stamp exists, this repo has run the sync — so a
        # missing schemas stamp means the `schemas:` block was added and never
        # applied, and skipping would let schema adoption pass CI with no
        # schema files committed. That is exactly the drift this feature exists
        # to catch, so it fails instead.
        if repo_has_synced; then
            die "manifest requests schemas but none are vendored ($_vsp_prov missing) — run 'task sync:skills' and commit"
        fi
        echo "verify:skills: schemas not synced yet — skipping (run 'task sync:skills')"
        return 0
    fi
    _vsp_ref="$(manifest_get '.source.ref')"
    _vsp_pinned="$(prov_field "$_vsp_prov" "ref" | sed 's/ (.*//')"
    [ "$_vsp_pinned" = "$_vsp_ref" ] ||
        die "vendored schemas ref ($_vsp_pinned) != manifest ref ($_vsp_ref) — run 'task sync:skills' and commit"

    assert_schemas_names
    vendor_schemas "$1" "$(manifest_get '.schemas.names[]')" "$WORKDIR/vendor-schemas"
    _vsp_incoming="$(list_schema_names "$WORKDIR/vendor-schemas")"
    _vsp_managed="$(schemas_managed_names "$_vsp_prov")"

    _vsp_drift=0
    while IFS= read -r _vsp_n; do
        [ -n "$_vsp_n" ] || continue
        if ! tree_equal "$_vsp_dest/$_vsp_n.schema.json" "$WORKDIR/vendor-schemas/$_vsp_n.schema.json"; then
            echo "✗ vendored schema '$_vsp_n' differs from the pin:" >&2
            diff "$_vsp_dest/$_vsp_n.schema.json" "$WORKDIR/vendor-schemas/$_vsp_n.schema.json" >&2 || true
            _vsp_drift=1
        fi
    done <<EOF
$_vsp_incoming
EOF
    # A managed schema no longer named by the manifest is a leftover to clean up.
    while IFS= read -r _vsp_n; do
        [ -n "$_vsp_n" ] || continue
        if ! grep -qxF "$_vsp_n" <<<"$_vsp_incoming"; then
            echo "✗ '$_vsp_n' is vendored (managed) but no longer shipped by the pin" >&2
            _vsp_drift=1
        fi
    done <<EOF
$_vsp_managed
EOF
    if [ "$_vsp_drift" -ne 0 ]; then
        echo "" >&2
        die "run 'task sync:skills' and commit the result."
    fi
    echo "✓ vendored schemas in sync with $_vsp_ref (local schemas untouched/ignored)"
}

cmd_verify() {
    require_tools
    assert_categories
    real="$(manifest_get '.dest')"
    assert_no_sync_journal "$real"
    prov="$real/.SKILLS_PROVENANCE"
    # Fresh scaffold / not synced yet: no provenance means nothing to drift-check.
    # Skip cleanly (no clone) so a new repo's CI and pre-push stay green until the
    # first `task sync:skills`. The agents pass is still evaluated below — the
    # two are stamped independently, so "skills not synced" must not silently
    # skip an agents drift check.
    if [ ! -f "$prov" ]; then
        if repo_has_synced; then
            die "manifest requests skills but none are vendored ($prov missing) — run 'task sync:skills' and commit"
        fi
        # Nothing is stamped, so nothing can have drifted — return WITHOUT
        # cloning. The clean skip is documented as costing no network, and a
        # fresh scaffold's ref is often still a placeholder: cloning here would
        # fail verify on an unreachable source before the repo's first sync,
        # which is precisely the state the skip exists to keep green.
        echo "verify:skills: not synced yet — skipping (run 'task sync:skills')"
        return 0
    fi
    ref="$(manifest_get '.source.ref')"
    if [ "$(prov_field "$prov" "ref" | sed 's/ (.*//')" != "$ref" ]; then
        die "vendored ref ($(prov_field "$prov" "ref" | sed 's/ (.*//')) != manifest ref ($ref) — run 'task sync:skills' and commit"
    fi

    WORKDIR="$(mktemp -d)"
    clone_ref "$ref" "$WORKDIR/devkit" >/dev/null
    vendor_categories "$WORKDIR/devkit" "$(manifest_get '.categories[]')" "$WORKDIR/vendor"
    incoming="$(list_skill_dirs "$WORKDIR/vendor")"
    managed="$(managed_names "$prov" "$real")"

    drift=0
    # Every pinned skill must preserve bytes, file types, and executable bits.
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if ! tree_equal "$real/$name" "$WORKDIR/vendor/$name"; then
            echo "✗ vendored skill '$name' differs from the pin:" >&2
            echo "  file content, type, link target, or executable permission differs" >&2
            drift=1
        fi
    done <<EOF
$incoming
EOF
    # A managed dir no longer shipped by the pin is a leftover to clean up.
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if ! grep -xF "$name" <<<"$incoming" >/dev/null; then
            echo "✗ '$name' is vendored (managed) but no longer shipped by the pin" >&2
            drift=1
        fi
    done <<EOF
$managed
EOF
    # Local skills — anything in dest that is neither managed nor incoming —
    # are deliberately NOT inspected.
    if [ "$drift" -ne 0 ]; then
        echo "" >&2
        die "run 'task sync:skills' and commit the result."
    fi
    echo "✓ vendored skills in sync with $ref (local skills untouched/ignored)"

    if agents_enabled; then
        verify_agents_pass "$WORKDIR/devkit"
    else
        _cv_orphan="$(stale_agents_dest "$prov" "")"
        if [ -n "$_cv_orphan" ]; then
            assert_orphan_usable "$_cv_orphan" ".AGENTS_PROVENANCE"
            die "agents are still vendored in $_cv_orphan but the manifest no longer requests them — run 'task sync:skills' to de-vendor, and commit"
        fi
    fi

    if schemas_enabled; then
        verify_schemas_pass "$WORKDIR/devkit"
    else
        _cv_sorphan="$(stale_schemas_dest "$prov" "")"
        if [ -n "$_cv_sorphan" ]; then
            assert_orphan_usable "$_cv_sorphan" ".SCHEMAS_PROVENANCE"
            die "schemas are still vendored in $_cv_sorphan but the manifest no longer requests them — run 'task sync:skills' to de-vendor, and commit"
        fi
    fi
}

cmd_verify_offline() {
    [ -f "$MANIFEST" ] || die "manifest '$MANIFEST' not found"
    # This runs as a pre-push hook on bare hosts too — a missing yq must not
    # block a push (CI still runs the networked check with yq installed;
    # `task install` / the Brewfile provide yq locally).
    if ! command -v yq >/dev/null 2>&1; then
        echo "verify:skills:offline: yq not installed — skipping (run 'task install'; CI still enforces the drift check)"
        return 0
    fi
    assert_categories
    dest="$(manifest_get '.dest')"
    assert_no_sync_journal "$dest"
    prov="$dest/.SKILLS_PROVENANCE"
    ref="$(manifest_get '.source.ref')"
    # Not synced yet -> skip cleanly (keeps fresh scaffolds green).
    if [ ! -f "$prov" ]; then
        if repo_has_synced; then
            die "manifest requests skills but none are vendored ($prov missing) — run 'task sync:skills' and commit"
        fi
        echo "verify:skills:offline: not synced yet — skipping (run 'task sync:skills')"
    # Compare extracted values — the ref is data, not a regex ('.' in semver
    # tags would otherwise match any character).
    elif [ "$(prov_field "$prov" "ref" | sed 's/ (.*//')" = "$ref" ]; then
        echo "✓ vendored ref matches manifest ($ref) — offline check"
    else
        die "manifest ref ($ref) != vendored ref — run 'task sync:skills' and commit"
    fi

    # Stranded agents FIRST. cmd_verify checks this too, and an asymmetry
    # between the modes would have the pre-push hook wave through exactly what
    # CI then rejects. Ordered ahead of the per-dest checks below because both
    # can fire on a moved dest, and "files are stranded at the old location" is
    # the one that tells you what to do — "none are vendored here" is true but
    # says nothing about the copy still on disk.
    if agents_enabled; then
        _cvo_stale="$(stale_agents_dest "$prov" "$(agents_dest)")"
    else
        _cvo_stale="$(stale_agents_dest "$prov" "")"
    fi
    if [ -n "$_cvo_stale" ]; then
        assert_orphan_usable "$_cvo_stale" ".AGENTS_PROVENANCE"
        die "agents are still vendored in $_cvo_stale but the manifest no longer points there — run 'task sync:skills' to de-vendor, and commit"
    fi

    # Agents are stamped independently, so their ref is checked independently —
    # bumping the manifest and re-syncing only skills must not pass this hook.
    if agents_enabled; then
        _cvo_aprov="$(agents_dest)/.AGENTS_PROVENANCE"
        if [ ! -f "$_cvo_aprov" ]; then
            # Same rule as the networked check: benign only before the repo's
            # first sync, drift once the skills stamp proves it has run one.
            ! repo_has_synced ||
                die "manifest requests agents but none are vendored ($_cvo_aprov missing) — run 'task sync:skills' and commit"
            echo "verify:skills:offline: agents not synced yet — skipping (run 'task sync:skills')"
        elif [ "$(prov_field "$_cvo_aprov" "ref" | sed 's/ (.*//')" = "$ref" ]; then
            echo "✓ vendored agents ref matches manifest ($ref) — offline check"
        else
            die "manifest ref ($ref) != vendored agents ref — run 'task sync:skills' and commit"
        fi
    fi

    # Stranded schemas, same ordering rationale as stranded agents above.
    if schemas_enabled; then
        _cvo_sstale="$(stale_schemas_dest "$prov" "$(schemas_dest)")"
    else
        _cvo_sstale="$(stale_schemas_dest "$prov" "")"
    fi
    if [ -n "$_cvo_sstale" ]; then
        assert_orphan_usable "$_cvo_sstale" ".SCHEMAS_PROVENANCE"
        die "schemas are still vendored in $_cvo_sstale but the manifest no longer points there — run 'task sync:skills' to de-vendor, and commit"
    fi

    # Schemas are stamped independently, so their ref is checked independently —
    # bumping the manifest and re-syncing only skills must not pass this hook.
    if schemas_enabled; then
        _cvo_sprov="$(schemas_dest)/.SCHEMAS_PROVENANCE"
        if [ ! -f "$_cvo_sprov" ]; then
            # Same rule as the networked check: benign only before the repo's
            # first sync, drift once the skills stamp proves it has run one.
            ! repo_has_synced ||
                die "manifest requests schemas but none are vendored ($_cvo_sprov missing) — run 'task sync:skills' and commit"
            echo "verify:skills:offline: schemas not synced yet — skipping (run 'task sync:skills')"
        elif [ "$(prov_field "$_cvo_sprov" "ref" | sed 's/ (.*//')" = "$ref" ]; then
            echo "✓ vendored schemas ref matches manifest ($ref) — offline check"
        else
            die "manifest ref ($ref) != vendored schemas ref — run 'task sync:skills' and commit"
        fi
    fi

}

status_usage() {
    echo "usage: sync-skills.sh status [--offline] [MANIFEST]" >&2
}

cmd_status() {
    _cs_offline=0
    _cs_manifest=".skills-sync.yaml"
    _cs_have_manifest=0
    shift
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --offline)
            if [ "$_cs_offline" -ne 0 ]; then
                status_usage
                return 2
            fi
            _cs_offline=1
            ;;
        --)
            shift
            if [ "$#" -gt 1 ] ||
                { [ "$#" -eq 1 ] && [ "$_cs_have_manifest" -ne 0 ]; }; then
                status_usage
                return 2
            fi
            if [ "$#" -eq 1 ]; then
                _cs_manifest="$1"
                _cs_have_manifest=1
            fi
            break
            ;;
        -*)
            status_usage
            return 2
            ;;
        *)
            if [ "$_cs_have_manifest" -ne 0 ]; then
                status_usage
                return 2
            fi
            _cs_manifest="$1"
            _cs_have_manifest=1
            ;;
        esac
        shift
    done
    MANIFEST="$_cs_manifest"
    require_tools

    _cs_dest="$(manifest_get '.dest')"
    assert_safe_dest "$_cs_dest" "skills"
    _cs_pinned="$(manifest_get '.source.ref')"
    [ -n "$_cs_pinned" ] && [ "$_cs_pinned" != "null" ] ||
        die "manifest: .source.ref is required"

    _cs_skills_ref="$(status_prov_ref "$_cs_dest/.SKILLS_PROVENANCE")"
    _cs_vendored="$_cs_skills_ref"
    _cs_never=0
    [ -n "$_cs_skills_ref" ] || _cs_never=1
    _cs_agents_ref=""
    if agents_enabled; then
        _cs_agents_dest="$(agents_dest)"
        _cs_agents_ref="$(status_prov_ref "$_cs_agents_dest/.AGENTS_PROVENANCE")"
        [ -n "$_cs_agents_ref" ] || _cs_never=1
    fi
    _cs_schemas_ref=""
    if schemas_enabled; then
        _cs_schemas_dest="$(schemas_dest)"
        _cs_schemas_ref="$(status_prov_ref "$_cs_schemas_dest/.SCHEMAS_PROVENANCE")"
        [ -n "$_cs_schemas_ref" ] || _cs_never=1
    fi

    _cs_state="in-sync"
    _cs_latest="unknown"
    _cs_status=0
    if [ "$_cs_never" -ne 0 ]; then
        _cs_state="never-vendored"
        _cs_vendored="none"
        _cs_status="$STATUS_NEVER_VENDORED"
    elif [ "$_cs_skills_ref" != "$_cs_pinned" ] ||
        { agents_enabled && [ "$_cs_agents_ref" != "$_cs_pinned" ]; } ||
        { schemas_enabled && [ "$_cs_schemas_ref" != "$_cs_pinned" ]; }; then
        _cs_state="pin-moved"
        _cs_status="$STATUS_PIN_MOVED"
    elif [ "$_cs_offline" -eq 0 ] &&
        status_version_parse "$_cs_pinned" 2>/dev/null; then
        _cs_source_repo="$(manifest_get '.source.repo')"
        [ -n "$_cs_source_repo" ] && [ "$_cs_source_repo" != "null" ] ||
            die "manifest: .source.repo is required"
        status_latest_tag "$_cs_source_repo"
        [ -z "$STATUS_LATEST_TAG" ] || _cs_latest="$STATUS_LATEST_TAG"
        if [ -n "$STATUS_LATEST_TAG" ] &&
            status_version_newer "$STATUS_LATEST_TAG" "$_cs_pinned"; then
            _cs_state="upstream-newer"
            _cs_status="$STATUS_UPSTREAM_NEWER"
        fi
    fi

    printf 'state=%s pinned=%s vendored=%s latest=%s\n' \
        "$_cs_state" "$_cs_pinned" "$_cs_vendored" "$_cs_latest"
    return "$_cs_status"
}

case "${1:-}" in
sync) cmd_sync ;;
verify) cmd_verify ;;
verify-offline) cmd_verify_offline ;;
status) cmd_status "$@" ;;
*)
    echo "usage: sync-skills.sh {sync|verify|verify-offline|status} [MANIFEST]" >&2
    echo "       sync-skills.sh status [--offline] [MANIFEST]" >&2
    exit 2
    ;;
esac
