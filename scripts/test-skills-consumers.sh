#!/usr/bin/env bash
# Exercise real consumer sync engines against an unpublished candidate.
set -euo pipefail
unset GH_TOKEN GITHUB_TOKEN GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/skills-consumers.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
# Never let fixture identity override a nested GitHub App identity test.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
fixture_commit() {
    # These disposable repositories have a synthetic author and no personal
    # signing identity. Keep the caller's global config out of fixture commits.
    GIT_CONFIG_GLOBAL="$work/fixture.gitconfig" git -C "$1" -c user.name='Consumer fixture' -c user.email=fixture@example.invalid commit -qm "$2"
}
printf '{}\n' >"$work/copier.yml"
export COPIER_SETTINGS_PATH="$work/copier.yml"

# A temporary branch with a stable version shape exercises the numeric
# compatibility floors without creating a release or a tag.
git init -q -b v0.9999.0 "$work/source"
git ls-files -z -- ai/skills ai/agents ai/schemas | tar -cf - --null -T - | tar -xf - -C "$work/source"
git -C "$work/source" add ai
fixture_commit "$work/source" 'test: candidate skills'
export CANDIDATE="file://$work/source"

# Keep the previous formatter private to the consumer tests.
mkdir "$work/bin"
if [ -n "${CONSUMER_SHFMT:-}" ]; then
    ln -s "$CONSUMER_SHFMT" "$work/bin/shfmt"
else
    case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) platform=linux_amd64 digest=76e77641faa025814b77f153b29796b8e6fa2fca03e0c76a691608b86c7ea7bf ;;
    Linux-aarch64) platform=linux_arm64 digest=5f2db09dae91fca848f7adbdd014632e921a383863a2ad7e0450ad3aba0c6489 ;;
    Darwin-x86_64) platform=darwin_amd64 digest=d33eee0da0f92835b3562e9767a05cee7e4eaeef47daa03bfd09da17b4b590a6 ;;
    Darwin-arm64) platform=darwin_arm64 digest=b7c872db63553ccffc7253aba3ed7d4885a27d83f1ba567b1138c6315a5847e5 ;;
    *)
        echo 'Set CONSUMER_SHFMT to shfmt 3.14.1' >&2; exit 1
        ;;
    esac
    curl -fsSL --retry 3 -o "$work/bin/shfmt" \
        "https://github.com/mvdan/sh/releases/download/v3.14.1/shfmt_v3.14.1_${platform}"
    (cd "$work/bin" && printf '%s  shfmt\n' "$digest" | shasum -a 256 -c -)
    chmod 700 "$work/bin/shfmt"
fi
export PATH="$work/bin:$PATH"
version="$(shfmt --version)"
[ "${version#v}" = 3.14.1 ] || {
    echo "Expected consumer shfmt 3.14.1, found $version" >&2; exit 1
}
shfmt -d ai/skills

git init -q "$work/init"
render_release() {
    local pin="$1" sha="$2" source="${HARMON_INIT_CHECKOUT:-$work/init}"
    echo "Rendering harmon-init $pin ($sha)"
    mkdir "$work/$pin"
    if [ -z "${HARMON_INIT_CHECKOUT:-}" ]; then
        git -C "$source" fetch -q --depth=1 https://github.com/evanharmon1/harmon-init.git "$sha"
    fi
    git -C "$source" archive "$sha" | tar -xf - -C "$work/$pin"
}

exercise() (
    local pin="$1" profile="$2" agents="$3" dest="$work/$1-$2"
    echo "Testing harmon-init $pin / $profile / shared agents $agents"
    copier copy --quiet --defaults --skip-tasks -d project_name="Skills consumer" \
        -d project_type="$profile" -d use_skills_sync=true -d use_shared_agents="$agents" \
        -d github_remote_create=false -d github_release_init=false -d run_task_install=false \
        "$work/$pin" "$dest"
    cd "$dest"
    if [ "$profile" = iac ]; then
        # Lock the fixture before its baseline commit. The template allows
        # multiple Black releases, but this one caught the v0.80.0 regression.
        uv lock --upgrade-package 'black==26.10.1'
        export UV_LOCKED=1
    fi
    git init -q -b main
    git add -A
    fixture_commit . 'test: rendered consumer'
    # This fixture has its own base. An outer Actions pull request points at
    # DevKit history, which cannot prove anything about the generated pins.
    export PIN_PAIRS_BASE
    PIN_PAIRS_BASE="$(git rev-parse HEAD)"
    grep -Fq 'SHFMT_VERSION=3.14.1 ' .github/actions/setup/action.yml
    yq -i '.source.repo = strenv(CANDIDATE) | .source.ref = "v0.9999.0"' .skills-sync.yaml
    task sync:skills
    [ -f .claude/skills/claim/SKILL.md ]
    if [ "$agents" = true ]; then
        [ -f .claude/agents/implementer.md ]
    else
        [ ! -e .claude/agents/.AGENTS_PROVENANCE ]
    fi
    # Like the release helper, refresh the schemas already shipped here.
    for schema in ai/schemas/*.schema.json; do
        bundled=".claude/skills/dev-flow-support/assets/schemas/${schema##*/}"
        if [ -f "$bundled" ]; then
            cp "$bundled" "$schema"
        fi
    done
    git add -A
    git ls-files --error-unmatch .claude/skills/claim/assets/claim-transaction.sh >/dev/null
    fixture_commit . "test: sync candidate into consumer"
    task verify:skills
    if [ "$profile" = iac ]; then
        git ls-files --error-unmatch .claude/skills/repo-audit/assets/validate-report.py >/dev/null
        # Check both views of the synced tree. A bare render also contains
        # Init-owned hooks outside the skills release with independent drift.
        task lint:python -- .claude/skills .agents/skills
    fi
    if [ "$profile" = general ]; then
        # Includes check, schema tests and the cleanup contract. The other
        # profiles need application dependencies absent from a bare render.
        TASK_CONCURRENCY=4 task verify
    else
        task test:skills-template-compatibility
        task test:result-schemas
        task lint:shell
    fi
    task sync:skills
    git diff --exit-code
    test -z "$(git ls-files --others --exclude-standard)"
)

render_release v5.22.5 dd792bfe7da6657563f8a07bd0462e2bd36d8174
exercise v5.22.5 iac true
exercise v5.22.5 general false
exercise v5.22.5 web-astro true
# v5.22.4 is the deployed template immediately before the ShellCheck bump.
# Its lint wrapper verifies the version before it checks any files.
if [ -n "${CONSUMER_SHELLCHECK:-}" ]; then
    ln -s "$CONSUMER_SHELLCHECK" "$work/bin/shellcheck"
else
    case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) platform=linux.x86_64 digest=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 ;;
    Linux-aarch64) platform=linux.aarch64 digest=12b331c1d2db6b9eb13cfca64306b1b157a86eb69db83023e261eaa7e7c14588 ;;
    Darwin-x86_64) platform=darwin.x86_64 digest=3c89db4edcab7cf1c27bff178882e0f6f27f7afdf54e859fa041fca10febe4c6 ;;
    Darwin-arm64) platform=darwin.aarch64 digest=56affdd8de5527894dca6dc3d7e0a99a873b0f004d7aabc30ae407d3f48b0a79 ;;
    *)
        echo 'Set CONSUMER_SHELLCHECK to ShellCheck 0.11.0' >&2; exit 1
        ;;
    esac
    curl -fsSL --retry 3 -o "$work/shellcheck.tar.xz" \
        "https://github.com/koalaman/shellcheck/releases/download/v0.11.0/shellcheck-v0.11.0.$platform.tar.xz"
    (cd "$work" && printf '%s  shellcheck.tar.xz\n' "$digest" | shasum -a 256 -c -)
    tar -xJf "$work/shellcheck.tar.xz" -C "$work" shellcheck-v0.11.0/shellcheck
    export PATH="$work/shellcheck-v0.11.0:$PATH"
fi
render_release v5.22.4 8e0616af17cd18a61edd944b6f7b68c47183781f
exercise v5.22.4 web-app true
