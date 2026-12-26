#!/usr/bin/env bash
# Post-apply regressions, isolated from unrelated gates.
set -euo pipefail
assets="$(cd "$(dirname "$0")" && pwd)"
python3 -B - "$assets/verify-applied.sh" "$@" <<'PY_TEST'
from pathlib import Path
import subprocess
import json
import os
import shutil
import shlex
import sys
import tempfile
import unittest

verifier = Path(sys.argv.pop(1))
source = verifier.read_text()
scan = source.split('# ── 4. No unrendered template markers', 1)[1]
scan = scan.split('# ── 5. No secrets', 1)[0]
scan = '# ── 4. No unrendered template markers' + scan


class Markers(unittest.TestCase):
    def test_posix_mode_parse(self):
        # POSIX mode exercises the older command-substitution parsing rules.
        result = subprocess.run(['bash', '--posix', '-n'], input=source,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def run_scan(self, expected, git=False):
        if git:
            subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        result = subprocess.run(['bash', '-c', 'set -euo pipefail\nfail=0\n'
                                 'err() { echo "FAIL: $*" >&2; fail=1; }\n'
                                 + scan + '\nexit "$fail"\n'],
                                cwd=self.root, text=True, capture_output=True)
        self.assertEqual(result.returncode, int(bool(expected)), result.stderr)
        for name in expected:
            self.assertIn('    ' + name + '\n', result.stderr)
        if not expected:
            self.assertEqual(result.stderr, '')
        return result

    def test_consumer_fixture_paths_and_generator_literals(self):
        self.write('scripts/test-agent-profile.sh', '''#!/bin/bash
profile="template/[% if devcontainer %].devcontainer[% endif %]/profile"
''')
        self.write('scripts/test-devcontainer-git-ownership.sh', '''#!/bin/bash
template_common="template/[% if devcontainer %].devcontainer[% endif %]/scripts/post-create-common.sh"
''')
        self.write('scripts/test-hooks.sh', '''#!/bin/bash
for hook in "template/.claude/hooks/[% if use_codex_review %]gate[% endif %]"; do :; done
''')
        self.write('scripts/test-label-registry.sh', '''#!/bin/bash
template_doc="template/docs/[% if project_management == 'github' %]project-management.md[% endif %].jinja"
''')
        self.write('scripts/test-sync-devkit-release.sh', '''#!/bin/bash
# Template names ([% if … %]…[% endif %]) are data here.
HELPER="$SCRIPT_DIR/[% if use_skills_sync %]sync-devkit-release.sh[% endif %]"
''')
        self.write('scripts/test-skills.sh', '''#!/bin/bash
mkdir -p "$AGG_TARGET/template/[% if include_terraform %]terraform[% endif %]"
cat <<'YAML'
  when: "{{ use_codex_review }}"
YAML
''')
        self.write('scripts/label-registry-render.mjs', '''
if (openGate !== null) lines.push('[% endif %]')
if (next !== null) lines.push(`[% if ${GATE_ANSWER[next]} %]`)
''')
        self.run_scan([], git=True)
        # The same rules apply before git init.
        import shutil
        shutil.rmtree(self.root / '.git')
        self.run_scan([])

    def test_real_leaks_in_rendered_files_even_inside_quotes(self):
        for name, text in {
            'README.md': 'Name: [[ project_name ]]\n',
            'config.yml': 'name: "{{ project_name }}"\n',
            '.github/workflows/build.yml': '[% if use_codeql %]\n',
            'scripts/install.sh': 'echo "[[ project_name ]]"\n',
            'scripts/render.mjs': 'const name = "[[ project_name ]]"\n',
            'scripts/render-nested-answer.mjs': '''const block = "[% if name == '[[ project_name ]]' %]";\n''',
            'scripts/render-nested-legacy-answer.mjs': '''const block = "[% if name == '{{ project_name }}' %]";\n''',
            'scripts/render-apostrophe.mjs': "const label = 'can\\'t'; [% if use_codeql %] run('ok');\n",
            'scripts/render-comment-quote.mjs': "/* don't enable by default */ [% if use_codeql %] run('ok');\n",
            'scripts/render-regex-quote.mjs': "const regex = /'/; [% if use_codeql %] run('ok');\n",
            'scripts/test-unclosed.sh': 'echo "[% if use_codeql %]\n',
            'scripts/test-executable.sh': '[% if use_codex_review %]\n',
            'scripts/test-command.sh': 'echo `[[ project_name ]]`\n',
            'scripts/test-substitution.sh': 'echo "$([% if use_codeql %])"\n',
            'scripts/test-quoted-command.sh': 'echo "`[% if use_codeql %]`"\n',
            'scripts/test-nested-command.sh': 'echo "$(echo "x"; [% if use_codeql %])"\n',
            'scripts/render-comment-string.mjs': 'const value = `\n// [[ project_name ]]\n`;\n',
            'scripts/render-expression.mjs': 'const value = `${[% if use_codeql %]}`\n',
            'scripts/render-later-expression.mjs': 'const value = `[% if ${[% if use_codeql %]} %]`\n',
        }.items():
            with self.subTest(name=name):
                self.write(name, text)
                self.run_scan([name], git=True)
                (self.root / name).unlink()

    def test_quoted_fixture_does_not_hide_a_leak_on_the_same_line(self):
        name = 'scripts/test-mixed.sh'
        self.write(name, 'path="template/[% if use_codeql %]x[% endif %]"; [[ project_name ]]\n')
        self.run_scan([name])

    def test_quoted_cat_heredoc_is_fixture_data(self):
        self.write('scripts/test-rows.sh', '''cat >"$rows" <<'ROWS'
named|scripts/example.py|  - template/[% if devcontainer %]x[% endif %]
unquoted|template/[% if use_foreman %]taskfiles[% endif %]/x.yml|no waiver
ROWS
''')
        self.write('scripts/test-tabs.sh', "cat <<-'ROWS'\n\t[[ project_name ]]\n\tROWS\n")
        self.run_scan([])
        self.write('scripts/test-rows.sh', (self.root / 'scripts/test-rows.sh').read_text()
                   + '[[ project_name ]]\n')
        self.run_scan(['scripts/test-rows.sh'])

    def test_heredoc_masking_rejects_executable_or_ambiguous_payloads(self):
        name = 'scripts/test-heredoc.sh'
        for opening, closing in [
            ("cat <<ROWS", 'ROWS'), ("bash <<'ROWS'", 'ROWS'),
            ("cat <<'ROWS' | bash", 'ROWS'), ("cat <<'ROWS' |& bash", 'ROWS'),
            ("cat <<'ROWS'; true", 'ROWS'), ("cat <<'ROWS'", 'NOT_ROWS'),
            ('echo "cat <<\'ROWS\'"', 'ROWS'),
        ]:
            with self.subTest(opening=opening, closing=closing):
                self.write(name, opening + '\n[[ project_name ]]\n' + closing + '\n')
                self.run_scan([name])
        self.write('scripts/install.sh', "cat <<'ROWS'\n[[ project_name ]]\nROWS\n")
        (self.root / name).unlink()
        self.run_scan(['scripts/install.sh'])

    def test_quoted_template_path_argument_inside_substitution(self):
        self.write('scripts/test-path.sh', '''[ "$(key "template/scripts/[% if a == 'b' and c != d %]test-x.sh[% endif %]")" = scripts/test-x.sh ] || exit 1
''')
        self.run_scan([])

    def test_substitution_literal_does_not_mask_executable_leaks(self):
        name = 'scripts/test-substitution-path.sh'
        good = '$(key "template/[% if devcontainer %]x[% endif %]")'
        for text in [
            good + '; [[ project_name ]]',
            'echo "$(key template/[% if devcontainer %]x[% endif %])"',
            'echo "$(key "template/[[ project_name ]].yml")"',
            good + '; echo "$([% if use_codeql %])"',
            'echo "$(echo "x"; [% if use_codeql %])"',
            'echo "$(key "template/[% if use_codeql %]x[% endif %]"; [% if use_codeql %])"',
            'echo "' + good,  # Unclosed outer quote.
        ]:
            with self.subTest(text=text):
                self.write(name, text + '\n')
                self.run_scan([name])

    def test_quoted_jinja_paths_in_non_test_scripts(self):
        self.write('scripts/lint-hygiene.sh', '''#!/bin/bash
case "$f" in
.github/workflows/claude-*.yml | template/.github/workflows/claude-*.yml.jinja | \\
    'template/.github/workflows/[% if use_claude_review %]claude-review.yml[% endif %].jinja' | \\
    "template/[[ project_slug ]].code-workspace.jinja" | \\
    "template/[% if devcontainer %].devcontainer[% endif %]/post-create.sh.jinja") ;;
esac
''')
        self.run_scan([], git=True)
        shutil.rmtree(self.root / '.git')
        self.run_scan([])

    def test_quoted_jinja_path_exemption_still_rejects_leaks(self):
        jinja_path = "'template/.github/workflows/[% if use_claude_review %]claude-review.yml[% endif %].jinja'"
        for name, text in {
            'scripts/install.sh': 'echo "template/[% if use_codeql %]x[% endif %]"\n',
            'scripts/legacy.sh': 'echo "template/{{ project_name }}.yml.jinja"\n',
            'scripts/nested-legacy.sh': 'echo "template/[% if project_name == \'{{ project_name }}\' %]config[% endif %].jinja"\n',
            'scripts/nested-legacy2.sh': 'echo "template/[% if {{ project_name }} %]x.jinja"\n',
            'scripts/prose-jinja.sh': 'echo "see [[ project_name ]] in template/x.jinja"\n',
            'scripts/bare-jinja.sh': 'echo "[[ project_name ]].jinja"\n',
            'scripts/empty-stem-jinja.sh': 'echo "template/[[ project_name ]].jinja"\n',
            'scripts/malformed-jinja.sh': 'echo "template/[% if use_codeql .jinja"\n',
            'scripts/lint-hygiene.sh': jinja_path + '; [[ project_name ]]\n',
            'scripts/subst-jinja.sh': 'echo "$([% if use_codeql %])" ' + jinja_path + '\n',
            'scripts/comment-leak.sh': '# [% if use_codeql %]\n',
            'scripts/leak.mjs': "const p = 'template/[[ project_name ]]-config.jinja';\n",
            'scripts/leak-template.mjs': 'const p = `[[ project_name ]]/${a}/y.jinja`;\n',
            'scripts/template-interp.mjs': 'const p = `template/${[% if use_codeql %]}/x.jinja`;\n',
            'config.yml': 'path: ' + jinja_path + '\n',
            'README.md': 'See `' + jinja_path[1:-1] + '`\n',
        }.items():
            with self.subTest(name=name):
                self.write(name, text)
                self.run_scan([name], git=True)
                (self.root / name).unlink()

    def test_ansi_c_quotes_do_not_hide_a_leak(self):
        name = 'scripts/test-ansi.sh'
        for text in [
            r"printf '%s\n' $'can\'t'; [% if use_codeql %] echo 'ok'",
            r"printf '%s\n' $'backslash\\'; [% if use_codeql %] echo 'ok'",
        ]:
            with self.subTest(text=text):
                self.write(name, text + '\n')
                self.run_scan([name])
        self.write(name, r"printf '%s\n' $'can\'t [% if use_codeql %]'" + '\n')
        self.run_scan([])

    def test_preserves_ignores_and_handles_spaces(self):
        self.write('.gitignore', 'cache/\n')
        self.write('cache/leak.txt', '[[ project_name ]]\n')
        self.write('assets/sample.jinja', '[[ project_name ]]\n')
        self.write('assets/sample.j2', '{{ project_name }}\n')
        self.write('ai/skills/example/reference.md', '[[ project_name ]]\n')
        self.write('normal.sh', '[[ true ]]\n[[ -n "$value" ]]\n')
        self.run_scan([], git=True)
        self.write('file with spaces.yml', '[%- if use_codeql %]\n')
        self.run_scan(['file with spaces.yml'])
        # A tracked ignored file must still be scanned.
        subprocess.run(['git', 'add', '-f', 'cache/leak.txt'], cwd=self.root, check=True)
        self.run_scan(['cache/leak.txt', 'file with spaces.yml'])

    def test_non_git_dependency_exclusions(self):
        for directory in ['node_modules', '.venv', '.terraform', '.task', '.worktrees', 'dist']:
            self.write(directory + '/example.txt', '[[ project_name ]]\n')
        self.run_scan([])

    def test_binary_and_symlink_are_not_followed(self):
        (self.root / 'binary').write_bytes(b'\0[[ project_name ]]')
        (self.root / 'outside').symlink_to('/nonexistent')
        self.run_scan([])

    def test_live_symlink_target_is_not_followed(self):
        with tempfile.TemporaryDirectory() as outside:
            target = Path(outside) / 'leak.txt'
            target.write_text('[[ project_name ]]\n')
            (self.root / 'linked.txt').symlink_to(target)
            self.run_scan([])
            self.run_scan([], git=True)


provenance_scan = source.split('# ── 3a. Skills-sync', 1)[1]
provenance_scan = provenance_scan.split('# ── 3b.', 1)[0]
# Discard the heading tail; the implementation begins at the manifest binding.
provenance_scan = provenance_scan[provenance_scan.index('skills_sync_manifest='):]


# Exercise the production contract recognizer without invoking the full gate.
docs_functions = '    native_docs_helper_is_safe() {' + source.split(
    '    native_docs_helper_is_safe() {', 1)[1].split('    required_results_helper=', 1)[0]
NATIVE_DOCS_HELPER = r"""#!/usr/bin/env bash
# Verify that every named CI leaf has the one result the caller expects.
#
# Usage:
#   EXPECTED_RESULT=success ./scripts/verify-ci-results.sh check=success security=success
#
# Fork aggregates deliberately do not invoke this repository-controlled file;
# they perform the equivalent skipped-only check inline in the trusted workflow.
set -euo pipefail

expected="${EXPECTED_RESULT:-success}"
case "$expected" in
success | skipped) ;;
*)
    echo "Invalid expected CI result: ${expected}" >&2
    exit 2
    ;;
esac

if [ "$#" -eq 0 ]; then
    echo "At least one name=result pair is required." >&2
    exit 2
fi

# Only the workflow identifies skip-eligible jobs; check/repo-guards/security
# remain ordinary required pairs. Classification must itself have succeeded.
docs_skip=false
if [ "${DOCS_ONLY:-}" = true ] && [ "${CHANGES_RESULT:-}" = success ] &&
    [ "${CI_EVENT_NAME:-}" = pull_request ]; then
    docs_skip=true
fi

failed=0
for pair in "$@"; do
    case "$pair" in
    *=*) ;;
    *)
        echo "Invalid CI result argument (expected name=result): ${pair}" >&2
        failed=1
        continue
        ;;
    esac

    name="${pair%%=*}"
    result="${pair#*=}"
    if [ -z "$name" ] || [ -z "$result" ]; then
        echo "Invalid CI result argument (name and result are required): ${pair}" >&2
        failed=1
    elif [ "$expected" = success ] && [ "$result" = skipped ] &&
        [ "$docs_skip" = true ] && [[ " ${DOCS_ONLY_JOBS:-} " == *" $name "* ]]; then
        echo "Job ${name} deliberately skipped: docs-only"
    elif [ "$result" != "$expected" ]; then
        echo "Job ${name} result: ${result} (expected ${expected})" >&2
        failed=1
    fi
done

if [ "$failed" -ne 0 ]; then
    echo "One or more required jobs did not have the expected result." >&2
    exit 1
fi

echo "All required jobs satisfied their expected result (${expected}); deliberate docs-only skips are listed above."
"""


class DocsAggregate(unittest.TestCase):
    workflow = """name: fixture
defaults:
  run:
    shell: bash
jobs:
  changes:
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
  check:
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
  security:
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
  devcontainer-permissions:
    if: >-
      !cancelled() &&
      (github.event_name != 'pull_request' ||
       (github.event.pull_request.head.repo.full_name == github.repository &&
        (needs.changes.result != 'success' || needs.changes.outputs.docs_only != 'true')))
  verify:
    if: always()
    needs: [changes, check, security, devcontainer-permissions]
    runs-on: ubuntu-latest
    env:
      CI_EVENT_NAME: @{{ github.event_name }}
      CHANGES_RESULT: @{{ needs.changes.result }}
      DEVCONTAINER_PERMISSIONS_RESULT: @{{ needs.devcontainer-permissions.result }}
      DOCS_ONLY: @{{ needs.changes.outputs.docs_only }}
      IS_FORK: @{{ github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository }}
    steps:
      - name: Verify deliberate skips at the untrusted-fork boundary
        if: env.IS_FORK == 'true'
        env:
          CHECK_RESULT: @{{ needs.check.result }}
          SECURITY_RESULT: @{{ needs.security.result }}
        run: |
          fail=0
          check_skipped() {
            if [ "$2" != "skipped" ]; then
              echo "Job $1 result: $2 (expected skipped for an untrusted fork)"
              fail=1
            fi
          }
          check_skipped changes "$CHANGES_RESULT"
          check_skipped devcontainer-permissions "$DEVCONTAINER_PERMISSIONS_RESULT"
          check_skipped check "$CHECK_RESULT"
          check_skipped security "$SECURITY_RESULT"
          if [ "$fail" -ne 0 ]; then
            exit 1
          fi
          echo "Untrusted fork trust boundary enforced: all repository-controlled jobs were deliberately skipped."
      - if: env.IS_FORK != 'true'
        uses: actions/checkout@fixture
      - name: Verify required jobs succeeded
        if: env.IS_FORK != 'true'
        env:
          EXPECTED_RESULT: success
          CHECK_RESULT: @{{ needs.check.result }}
          SECURITY_RESULT: @{{ needs.security.result }}
          DOCS_ONLY_JOBS: "devcontainer-permissions"
        run: ./scripts/verify-ci-results.sh "changes=$CHANGES_RESULT" "devcontainer-permissions=$DEVCONTAINER_PERMISSIONS_RESULT" "check=$CHECK_RESULT" "security=$SECURITY_RESULT"
"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / '.github/workflows').mkdir(parents=True)
        (self.root / 'scripts').mkdir()
        self.helper = self.root / 'scripts/verify-ci-results.sh'
        self.helper.write_text(NATIVE_DOCS_HELPER)
        self.helper.chmod(0o755)

    def run_contract(self, workflow=None, success=True):
        (self.root / '.github/workflows/build.yml').write_text(
            (workflow or self.workflow).replace('@{{', chr(36) + '{{'))
        result = subprocess.run(['bash', '-c', 'set -euo pipefail\n' + docs_functions + """
aggregate_job_contract_is_safe .github/workflows/build.yml verify > leaves || exit 1
while IFS= read -r leaf; do
    workflow_job_has_fork_guard .github/workflows/build.yml "$leaf" || exit 1
done < leaves
"""], cwd=self.root, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0 if success else 1,
                         result.stdout + result.stderr)
        return result

    def test_native_docs_contract_and_each_fork_leaf(self):
        self.run_contract()
        self.assertEqual(set((self.root / 'leaves').read_text().splitlines()),
                         {'changes', 'check', 'security', 'devcontainer-permissions'})

    def test_docs_contract_rejects_forged_bindings_and_skips(self):
        mutations = [
            ('DOCS_ONLY: @{{ needs.changes.outputs.docs_only }}', 'DOCS_ONLY: true'),
            ('CHANGES_RESULT: @{{ needs.changes.result }}',
             'CHANGES_RESULT: @{{ needs.check.result }}'),
            ('CI_EVENT_NAME: @{{ github.event_name }}', 'CI_EVENT_NAME: pull_request'),
            ('DOCS_ONLY_JOBS: "devcontainer-permissions"', 'DOCS_ONLY_JOBS: "security"'),
            ('EXPECTED_RESULT: success', 'EXPECTED_RESULT: skipped'),
            ('CHECK_RESULT: @{{ needs.check.result }}', 'CHECK_RESULT: skipped'),
            ('"security=$SECURITY_RESULT"', '"devcontainer-permissions=$SECURITY_RESULT"'),
            ('"devcontainer-permissions=$DEVCONTAINER_PERMISSIONS_RESULT"',
             '"security=$DEVCONTAINER_PERMISSIONS_RESULT"'),
            ('DEVCONTAINER_PERMISSIONS_RESULT: @{{ needs.devcontainer-permissions.result }}',
             'DEVCONTAINER_PERMISSIONS_RESULT: @{{ needs.security.result }}'),
            ("needs.changes.outputs.docs_only != 'true'", "false"),
            ('check_skipped check "$CHECK_RESULT"',
             'check_skipped check "$DEVCONTAINER_PERMISSIONS_RESULT"'),
            ("      - if: env.IS_FORK != 'true'\n        uses:",
             '      - uses:'),
            ('          EXPECTED_RESULT: success',
             '          DOCS_ONLY: true\n          EXPECTED_RESULT: success'),
        ]
        for before, after in mutations:
            with self.subTest(before=before):
                self.assertIn(before, self.workflow)
                self.run_contract(self.workflow.replace(before, after), success=False)

    def test_changed_docs_helper_cannot_claim_the_native_proof(self):
        self.helper.write_text(NATIVE_DOCS_HELPER.replace(
            '[ "$docs_skip" = true ]', 'true'))
        self.run_contract(success=False)

    def test_normal_consumer_contract_still_works(self):
        workflow = self.workflow
        start = workflow.index('    if: >-')
        end = workflow.index('  verify:', start)
        workflow = (workflow[:start] + "    if: github.event_name != 'pull_request' || "
                    "github.event.pull_request.head.repo.full_name == github.repository\n"
                    + workflow[end:])
        workflow = workflow.replace('      DOCS_ONLY: @{{ needs.changes.outputs.docs_only }}\n', '')
        workflow = workflow.replace('          DOCS_ONLY_JOBS: "devcontainer-permissions"\n', '')
        self.run_contract(workflow)

    def test_pinned_helper_requires_all_docs_skip_predicates(self):
        valid = dict(os.environ, EXPECTED_RESULT='success', DOCS_ONLY='true',
                     CHANGES_RESULT='success', CI_EVENT_NAME='pull_request',
                     DOCS_ONLY_JOBS='devcontainer-permissions')
        cases = [
            ({}, ['changes=success', 'check=success', 'security=success',
                  'devcontainer-permissions=skipped'], 0),
            ({'DOCS_ONLY': 'false'}, ['devcontainer-permissions=skipped'], 1),
            ({'CHANGES_RESULT': 'failure'}, ['devcontainer-permissions=skipped'], 1),
            ({'CI_EVENT_NAME': 'push'}, ['devcontainer-permissions=skipped'], 1),
            ({}, ['check=skipped'], 1),
            ({}, ['security=skipped'], 1),
            ({}, ['changes=failure', 'devcontainer-permissions=skipped'], 1),
        ]
        for overrides, args, expected in cases:
            with self.subTest(overrides=overrides, args=args):
                result = subprocess.run([str(self.helper), *args],
                                        env=dict(valid, **overrides),
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)


class SkillsProvenance(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def stamp(self, dest, kind='SKILLS', managed=True):
        path = self.root / dest
        path.mkdir(parents=True, exist_ok=True)
        text = '# ref: v1.2.3\n'
        if managed:
            text += '# managed: example\n'
        (path / ('.' + kind + '_PROVENANCE')).write_text(text)

    def run_provenance(self, manifest, yq=True):
        if manifest is not None:
            (self.root / '.skills-sync.yaml').write_text(manifest)
        have = ('have() { command -v "$1" >/dev/null 2>&1; }' if yq
                else 'have() { [ "$1" != yq ] && command -v "$1" >/dev/null 2>&1; }')
        result = subprocess.run(['bash', '-c', 'set -euo pipefail\n' + have
                                 + '\n' + provenance_scan], cwd=self.root,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stderr

    def test_quoted_destination_with_spaces(self):
        if not shutil.which('yq'):
            self.fail('yq is required for YAML provenance regressions')
        manifest = 'dest: "vendored skills"\n'
        self.assertIn('skills have no # managed:', self.run_provenance(manifest))
        self.stamp('vendored skills')
        self.assertEqual(self.run_provenance(manifest), '')

    def test_inline_agents_mapping(self):
        manifest = 'dest: skills\nagents: {names: [implementer], dest: "vendored agents"}\n'
        self.stamp('skills')
        self.assertIn('agents have no # managed:', self.run_provenance(manifest))
        self.stamp('vendored agents', 'AGENTS')
        self.assertEqual(self.run_provenance(manifest), '')

    def test_no_agents_manifest(self):
        self.stamp('skills')
        self.assertEqual(self.run_provenance('dest: skills\n'), '')

    def test_markerless_stamp_preserves_current_contract(self):
        # Legacy-state migration belongs to harmon-init#2103; here prove the
        # current advisory stays visible and does not rewrite the old stamp.
        self.stamp('skills', managed=False)
        before = (self.root / 'skills/.SKILLS_PROVENANCE').read_bytes()
        self.assertIn('skills have no # managed:', self.run_provenance('dest: skills\n'))
        self.assertEqual((self.root / 'skills/.SKILLS_PROVENANCE').read_bytes(), before)

    def test_no_yq_is_unknown_even_with_managed_stamps(self):
        for managed in (False, True):
            with self.subTest(managed=managed):
                self.stamp('vendored skills', managed=managed)
                output = self.run_provenance('dest: "vendored skills"\n', yq=False)
                self.assertIn('cannot assess provenance', output)
                self.assertIn('install yq', output)
                self.assertNotIn('never vendored', output)

    def test_absent_manifest_needs_no_yq_advisory(self):
        self.assertEqual(self.run_provenance(None, yq=False), '')


renovate_scan = source.split('# ── 5a. Renovate config', 1)[1]
renovate_scan = renovate_scan.split('# ── 6. Template-owned', 1)[0]
renovate_scan = '# ── 5a. Renovate config' + renovate_scan


class Renovate(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.real_git = shutil.which('git')
        self.template = self.root / 'prepared-template'
        self.template.mkdir()
        (self.template / 'copier.yml').write_text('project_name: demo\n')
        (self.template / 'renovate.json').write_text('{}')
        self.git('init', '-q', '-b', 'main')
        self.git('add', '.')
        self.git('commit', '-qm', 'baseline')
        self.commit = self.git('rev-parse', 'HEAD').strip()
        self.git('tag', 'v1.2.3')
        self.git('tag', 'v3.0.0')
        (self.root / 'expected-ref').write_text(self.commit)
        self.env = {key: value for key, value in os.environ.items()
                    if key not in ('HARMON_INIT', 'HARMON_INIT_RECORDED_COMMIT',
                                   'ACCEPT_LEGACY_BASELINE')}
        self.env['HARMON_INIT'] = str(self.template)
        self.expected = {'customManagers': [{'managerFilePatterns': ['x']}],
                         'schedule': ['before 4am'], 'enabled': True}
        (self.root / 'expected.json').write_text(json.dumps(self.expected))
        (self.root / 'renovate.json').write_text(json.dumps(self.expected))
        (self.root / '.copier-answers.yml').write_text(
            '_commit: v1.2.3\nproject_name: demo\nskill_categories: [repo, universal]\n')
        self.stub('copier', '''#!/usr/bin/env python3
import json, os, pathlib, subprocess, sys
args = sys.argv[1:]
assert args[0] == 'copy'
assert '--vcs-ref=' + pathlib.Path('expected-ref').read_text() in args
assert '--skip-tasks' in args
for key in ['git_init', 'github_remote_create', 'github_release_init',
            'run_task_install', 'bunch_add', 'obsidian_project_add']:
    assert any(args[i:i+2] == ['--data', key+'=false'] for i in range(len(args)-1))
if 'HARMON_INIT' not in os.environ:
    assert not subprocess.check_output(['git', '-C', args[1], 'remote']).strip()
    assert pathlib.Path(args[1]).stat().st_mode & 0o222 == 0
    assert not pathlib.Path(args[1], '.gitmodules').exists()
    assert subprocess.check_output(['git', '-C', args[1], 'rev-parse', 'HEAD'],
                                   text=True).strip() == pathlib.Path('expected-ref').read_text()
assert 'skill_categories' in pathlib.Path(args[args.index('--data-file')+1]).read_text()
pathlib.Path('copier-args.json').write_text(json.dumps(args))
pathlib.Path(args[2]).mkdir()
pathlib.Path(args[2], 'renovate.json').write_text(pathlib.Path('expected.json').read_text())
''')
        self.stub('renovate-config-validator', '''#!/bin/sh
[ "$*" = "--strict renovate.json" ] || exit 9
echo called >validator-called
''')

    def git(self, *args):
        return subprocess.check_output([self.real_git, '-C', str(self.template),
                                        '-c', 'user.name=Fixture',
                                        '-c', 'user.email=fixture@example.test', *args],
                                       text=True, stderr=subprocess.PIPE)

    def canonical_audit(self, ref=None, source='https://github.com/evanharmon1/harmon-init'):
        self.env.pop('HARMON_INIT', None)
        (self.root / '.copier-answers.yml').write_text(
            '_commit: ' + (ref or self.commit) + '\n_src_path: ' + source +
            '\nproject_name: demo\nskill_categories: [repo, universal]\n')
        self.stub('git', '#!/usr/bin/env python3\n' +
                  'REAL = ' + repr(self.real_git) + '\n' +
                  'SOURCE = ' + repr(str(self.template)) + '\n' +
                  'LOG = ' + repr(str(self.root / 'git-calls')) + '\n' + '''
import json, os, pathlib, subprocess, sys
args = sys.argv[1:]
with pathlib.Path(LOG).open('a') as f:
    f.write(json.dumps(args)+'\\n')
canonical = 'https://github.com/evanharmon1/harmon-init'
if args[0] in ('clone', 'ls-remote') and canonical in args:
    if args[0] == 'ls-remote' and os.environ.get('TEST_TAG_OBJECT'):
        print(os.environ['TEST_TAG_OBJECT']+'\\t'+args[-1])
        sys.exit(0)
    if args[0] == 'clone' and os.environ.get('TEST_CLONE_FAIL'):
        sys.exit(1)
    args = [SOURCE if item == canonical else item for item in args]
assert not any(item.startswith(('http://', 'https://', 'ssh://', 'git@', 'gh:')) for item in args)
sys.exit(subprocess.run([REAL, *args]).returncode)
''')

    def stub(self, name, text):
        path = self.bin / name
        path.write_text(text)
        path.chmod(0o755)

    def run_audit(self, success, validator_expected=True):
        env = dict(self.env, PATH=str(self.bin)+os.pathsep+self.env['PATH'])
        result = subprocess.run(['bash', '-c', 'set -euo pipefail\nfail=0\n'
                                 'have() { command -v "$1" >/dev/null 2>&1; }\n'
                                 'err() { echo "FAIL: $*" >&2; fail=1; }\n'
                                 + renovate_scan + '\nexit "$fail"'],
                                cwd=self.root, env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        self.assertEqual((self.root / 'validator-called').exists(), validator_expected,
                         result.stderr)
        return result

    def test_canonical_snapshot_is_frozen_checked_out_and_has_no_remote(self):
        self.canonical_audit()
        self.run_audit(True)
        calls = [json.loads(line) for line in (self.root / 'git-calls').read_text().splitlines()]
        self.assertTrue(any(call[:2] == ['clone', '--no-checkout'] for call in calls))
        self.assertTrue(any('checkout' in call and '--detach' in call for call in calls))
        self.assertTrue(any(call[-3:] == ['remote', 'remove', 'origin'] for call in calls))

    def test_real_copier_accepts_the_read_only_guarded_snapshot(self):
        copier = shutil.which('copier')
        self.assertIsNotNone(copier)
        self.stub('copier', '#!/bin/sh\nexec ' + shlex.quote(copier) + ' "$@"\n')
        (self.root / 'renovate.json').write_text('{}')
        self.canonical_audit()
        self.run_audit(True)

    def test_all_canonical_source_spellings_are_accepted(self):
        for source in ['https://github.com/evanharmon1/harmon-init',
                       'https://github.com/evanharmon1/harmon-init.git',
                       'gh:evanharmon1/harmon-init']:
            with self.subTest(source=source):
                self.canonical_audit(source=source)
                self.run_audit(True)

    def test_noncanonical_source_refuses_before_clone_or_copier(self):
        self.canonical_audit(source='https://example.test/untrusted/template')
        self.assertIn('_src_path is not canonical', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'git-calls').exists())
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_legacy_tag_needs_approval_then_freezes_its_object(self):
        self.canonical_audit(ref='v1.2.3')
        self.assertIn('ACCEPT_LEGACY_BASELINE=true', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'git-calls').exists())
        self.assertFalse((self.root / 'copier-args.json').exists())
        self.env['ACCEPT_LEGACY_BASELINE'] = 'true'
        self.run_audit(True)
        self.assertIn('ls-remote', (self.root / 'git-calls').read_text())

    def test_tag_move_between_lookup_and_clone_refuses(self):
        self.canonical_audit(ref='v1.2.3')
        self.env.update(ACCEPT_LEGACY_BASELINE='true', TEST_TAG_OBJECT='f'*40)
        self.assertIn('tag changed', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_abbreviated_and_head_baselines_are_refused(self):
        for ref, message in [(self.commit[:12], 'abbreviated'), ('HEAD', 'must not be HEAD')]:
            with self.subTest(ref=ref):
                self.canonical_audit(ref=ref)
                self.env['ACCEPT_LEGACY_BASELINE'] = 'true'
                self.assertIn(message, self.run_audit(False).stderr)
                self.assertFalse((self.root / 'copier-args.json').exists())

    def test_missing_tag_and_clone_failure_refuse(self):
        self.canonical_audit(ref='missing-tag')
        self.env['ACCEPT_LEGACY_BASELINE'] = 'true'
        self.assertIn('tag is not present', self.run_audit(False).stderr)
        self.canonical_audit()
        self.env['TEST_CLONE_FAIL'] = 'true'
        self.assertIn('cannot snapshot', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_missing_commit_refuses_before_copier(self):
        self.canonical_audit(ref='f'*40)
        self.assertIn('baseline is not a commit', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_baseline_must_be_on_main(self):
        self.git('checkout', '-q', '--orphan', 'outside-main')
        self.git('commit', '-qm', 'unrelated history')
        outside = self.git('rev-parse', 'HEAD').strip()
        self.canonical_audit(ref=outside)
        self.assertIn('not on canonical origin/main', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_baseline_must_not_predate_v3(self):
        (self.template / 'later.txt').write_text('v3 boundary')
        self.git('add', '.')
        self.git('commit', '-qm', 'newer boundary')
        self.git('tag', '-f', 'v3.0.0')
        self.canonical_audit()
        self.assertIn('predates v3', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_missing_v3_boundary_refuses(self):
        self.git('tag', '-d', 'v3.0.0')
        self.canonical_audit()
        self.assertIn('cannot resolve the v3', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_submodule_declaration_refuses_before_copier(self):
        (self.template / '.gitmodules').write_text('[submodule "other"]\npath = other\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'submodule declaration')
        self.canonical_audit(ref=self.git('rev-parse', 'HEAD').strip())
        self.assertIn('.gitmodules', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_prepared_and_remote_pins_override_legacy_answer_without_approval(self):
        self.env['HARMON_INIT_RECORDED_COMMIT'] = self.commit
        answers = self.root / '.copier-answers.yml'
        answers.write_text(answers.read_text().replace('v1.2.3', 'missing-tag'))
        self.run_audit(True)
        self.canonical_audit(ref='missing-tag')
        self.run_audit(True)
        args = json.loads((self.root / 'copier-args.json').read_text())
        self.assertIn('--vcs-ref=' + self.commit, args)

    def test_invalid_or_missing_prepared_pin_refuses(self):
        for pin in ['abcd', 'g'*40, '0'*40]:
            with self.subTest(pin=pin):
                self.env['HARMON_INIT_RECORDED_COMMIT'] = pin
                result = self.run_audit(False)
                self.assertIn('commit', result.stderr)
                self.assertFalse((self.root / 'copier-args.json').exists())

    def test_symlinked_and_dangling_configs_are_structural_failures(self):
        original = (self.root / 'renovate.json').read_text()
        (self.root / 'external.json').write_text(original)
        (self.root / 'renovate.json').unlink()
        for target in ['external.json', 'nonexistent.json']:
            with self.subTest(target=target):
                config = self.root / 'renovate.json'
                config.symlink_to(target)
                self.assertIn('structural failure',
                              self.run_audit(False, validator_expected=False).stderr)
                self.assertFalse((self.root / 'copier-args.json').exists())
                config.unlink()
        self.assertEqual((self.root / 'external.json').read_text(), original)

    def test_answers_must_be_a_yaml_mapping(self):
        for text in ['null\n', 'false\n', 'a string\n', '- value\n', 'broken: [\n']:
            with self.subTest(text=text):
                (self.root / '.copier-answers.yml').write_text(text)
                self.assertIn('must parse as a YAML mapping', self.run_audit(False).stderr)
                self.assertFalse((self.root / 'copier-args.json').exists())
        (self.root / 'renovate.json').unlink()
        (self.root / 'validator-called').unlink()
        (self.root / '.copier-answers.yml').write_text('- value\n')
        self.assertIn('must parse as a YAML mapping',
                      self.run_audit(False, validator_expected=False).stderr)

    def test_render_overrides_all_side_effect_answers(self):
        with (self.root / '.copier-answers.yml').open('a') as answers:
            for key in ['git_init', 'github_remote_create', 'github_release_init',
                        'run_task_install', 'bunch_add', 'obsidian_project_add']:
                answers.write(key + ': true\n')
        self.run_audit(True)  # Copier spy asserts each --data key=false override.

    def test_clean_and_reordered_keys(self):
        (self.root / 'renovate.json').write_text(json.dumps(
            dict(reversed(list(self.expected.items()))), indent=4))
        self.run_audit(True)

    def skills_source_fixture(self, only_self_manager=False):
        consumer_note = ('After approving this update, run `task sync:skills` and push '
                         'the refreshed `.claude/skills/` as a separate commit; do not '
                         "amend Renovate's commit.")
        source_note = ('This repository is the skills source and uses source dogfood '
                       'links. Keep those links intact; do not self-vendor. A consumer '
                       'pin-and-sync refresh does not apply here.')
        manager = {'managerFilePatterns': [r'/\.skills-sync\.ya?ml/'],
                   'matchStrings': ['preserve the canonical manager contents']}
        if only_self_manager:
            self.expected['customManagers'] = [manager]
        else:
            self.expected['customManagers'].append(manager)
        self.expected['packageRules'] = [
            {'matchManagers': ['custom.regex'], 'matchPackageNames': ['example/source'],
             'groupName': 'skills', 'prBodyNotes': [consumer_note]},
            {'matchPackageNames': ['other/package'], 'prBodyNotes': ['keep me']}]
        (self.root / 'expected.json').write_text(json.dumps(self.expected))
        actual = json.loads(json.dumps(self.expected))
        if only_self_manager:
            del actual['customManagers']
        else:
            actual['customManagers'].pop()
        actual['packageRules'][0]['prBodyNotes'] = [source_note]
        (self.root / 'renovate.json').write_text(json.dumps(actual))
        with (self.root / '.copier-answers.yml').open('a') as answers:
            answers.write('github_org: example\nproject_slug: source\n')
        (self.root / '.skills-sync.yaml').write_text(
            'source:\n  repo: https://github.com/example/source.git\ndest: skills\n')
        native = self.root / 'ai/skills/universal/demo'
        native.mkdir(parents=True)
        (native / 'SKILL.md').write_text('fixture skill\n')
        (self.root / 'skills').mkdir()
        (self.root / 'skills/demo').symlink_to(native, target_is_directory=True)
        return actual

    def renovate_only(self):
        env = dict(self.env, PATH=str(self.bin) + os.pathsep + self.env['PATH'])
        return subprocess.run(['bash', str(verifier), '--renovate-only', str(self.root)],
                              env=env, text=True, capture_output=True)

    def test_skills_source_exact_overrides_pass_renovate_only(self):
        self.skills_source_fixture()
        result = self.renovate_only()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_skills_source_only_manager_drops_empty_key(self):
        self.skills_source_fixture(only_self_manager=True)
        self.run_audit(True)

    def test_skills_source_unexpected_drift_still_names_key(self):
        actual = self.skills_source_fixture()
        actual['packageRules'][1]['prBodyNotes'] = ['unexpected']
        (self.root / 'renovate.json').write_text(json.dumps(actual))
        result = self.renovate_only()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('["packageRules",1,"prBodyNotes",0]', result.stderr)

    def test_consumer_missing_self_manager_still_fails(self):
        actual = self.skills_source_fixture()
        (self.root / '.skills-sync.yaml').write_text(
            'source:\n  repo: https://github.com/other/source.git\ndest: skills\n')
        actual['packageRules'] = self.expected['packageRules']
        (self.root / 'renovate.json').write_text(json.dumps(actual))
        result = self.renovate_only()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('customManagers', result.stderr)

    def test_skills_source_requires_links_and_no_vendored_stamp(self):
        self.skills_source_fixture()
        link = self.root / 'skills/demo'
        link.unlink()
        link.mkdir()
        (link / 'SKILL.md').write_text('a copy is not a source link\n')
        self.assertIn('customManagers', self.run_audit(False).stderr)
        (link / 'SKILL.md').unlink()
        link.rmdir()
        link.symlink_to(self.root / 'ai/skills/universal/demo', target_is_directory=True)
        for content in ['# managed: demo\n', 'legacy provenance\n']:
            with self.subTest(content=content):
                (self.root / 'skills/.SKILLS_PROVENANCE').write_text(content)
                self.assertIn('customManagers', self.run_audit(False).stderr)

    def test_skills_source_rejects_foreign_origin(self):
        self.skills_source_fixture()
        subprocess.run([self.real_git, 'init', '-q', str(self.root)], check=True)
        subprocess.run([self.real_git, '-C', str(self.root), 'remote', 'add',
                        'origin', 'git@github.com:other/source.git'], check=True)
        self.assertIn('customManagers', self.run_audit(False).stderr)

    def test_skills_source_native_destination_passes(self):
        self.skills_source_fixture()
        manifest = self.root / '.skills-sync.yaml'
        manifest.write_text(manifest.read_text().replace('dest: skills', 'dest: ai/skills'))
        self.run_audit(True)

    def test_stale_file_match_and_each_differing_key(self):
        stale = dict(self.expected, customManagers=[{'fileMatch': ['x']}],
                     schedule=['at any time'])
        (self.root / 'renovate.json').write_text(json.dumps(stale))
        result = self.run_audit(False)
        for key in ['renovate.json', 'fileMatch', 'managerFilePatterns', 'schedule']:
            self.assertIn(key, result.stderr)

    def test_missing_null_and_empty_values_are_drift(self):
        for value in [None, {}, []]:
            with self.subTest(value=value):
                (self.root / 'renovate.json').write_text(json.dumps(
                    dict(self.expected, extra=value)))
                self.assertIn('extra', self.run_audit(False).stderr)

    def test_container_type_and_array_order_are_significant(self):
        (self.root / 'renovate.json').write_text(json.dumps(
            dict(self.expected, customManagers='invalid')))
        self.assertIn('customManagers', self.run_audit(False).stderr)
        self.expected['schedule'] = ['a', 'b']
        (self.root / 'expected.json').write_text(json.dumps(self.expected))
        (self.root / 'renovate.json').write_text(json.dumps(
            dict(self.expected, schedule=['b', 'a'])))
        self.assertIn('schedule', self.run_audit(False).stderr)

    def test_strict_migration_fails_even_when_template_matches(self):
        self.stub('renovate-config-validator', '#!/bin/sh\necho called >validator-called\n'
                  'echo "Config migration necessary" >&2\nexit 1\n')
        result = self.run_audit(False)
        self.assertIn('migration-needed drift', result.stderr)
        self.assertIn('Config migration necessary', result.stderr)

    def test_missing_commit_is_not_replaced_by_head(self):
        (self.root / '.copier-answers.yml').write_text('project_name: demo\n')
        self.assertIn('has no _commit', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_present_config_requires_answers_file(self):
        (self.root / '.copier-answers.yml').unlink()
        self.assertIn('_commit is required', self.run_audit(False).stderr)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_minimal_non_renovate_fixture_needs_no_baseline(self):
        (self.root / 'renovate.json').unlink()
        (self.root / '.copier-answers.yml').write_text('use_codeql: false\n')
        self.run_audit(True, validator_expected=False)
        self.assertFalse((self.root / 'copier-args.json').exists())

    def test_recorded_baseline_detects_missing_config(self):
        (self.root / 'renovate.json').unlink()
        self.assertIn('invalid JSON', self.run_audit(False, validator_expected=False).stderr)

    def test_npx_fallback_passes_strict_and_file(self):
        (self.bin / 'renovate-config-validator').unlink()
        self.stub('npx', '#!/bin/sh\n'
                  '[ "$*" = "--yes --package renovate -- renovate-config-validator --strict renovate.json" ] || exit 9\n'
                  'echo called >validator-called\n')
        self.run_audit(True)

    def test_real_copier_renders_recorded_version_without_tasks(self):
        copier = shutil.which('copier')
        self.assertIsNotNone(copier, 'Copier is required for this render fixture')
        template = self.root / 'template-source'
        template.mkdir()
        marker = self.root / 'template-task-ran'
        (template / 'copier.yml').write_text(json.dumps({
            'project_name': {'type': 'str'},
            'skill_categories': {'type': 'json'},
            '_tasks': ['touch ' + shlex.quote(str(marker))]}))
        (template / 'renovate.json').write_text(json.dumps(self.expected))
        def git(*args):
            subprocess.run(['git', '-C', str(template), '-c', 'user.name=Fixture',
                            '-c', 'user.email=fixture@example.test', *args],
                           check=True, capture_output=True)
        git('init', '-q')
        git('add', '.')
        git('commit', '-qm', 'baseline')
        git('tag', 'v1.2.3')
        (template / 'renovate.json').write_text('{}')
        git('commit', '-qam', 'newer template')
        self.stub('copier', '#!/bin/sh\nexec ' + shlex.quote(copier) + ' "$@"\n')
        self.env['HARMON_INIT'] = str(template)
        self.run_audit(True)
        self.assertFalse(marker.exists(), 'audit must not execute template tasks')

    def test_prepared_template_is_used(self):
        self.env['HARMON_INIT'] = str(self.template)
        self.run_audit(True)
        args = json.loads((self.root / 'copier-args.json').read_text())
        self.assertEqual(args[1], str(self.root / 'prepared-template'))

    def test_render_failure_still_runs_strict_validation(self):
        self.stub('copier', '#!/bin/sh\nexit 1\n')
        self.assertIn('template render failed', self.run_audit(False).stderr)

    def test_malformed_json_and_missing_render_fail(self):
        (self.root / 'renovate.json').write_text('{')
        self.assertIn('invalid JSON', self.run_audit(False).stderr)
        (self.root / 'renovate.json').write_text(json.dumps(self.expected))
        self.stub('copier', '#!/bin/sh\nmkdir "$3"\n')
        self.assertIn('lacks a valid config', self.run_audit(False).stderr)

    def test_renovate_only_distinguishes_match_drift_and_unknown(self):
        env = dict(self.env, PATH=str(self.bin) + os.pathsep + self.env['PATH'])
        res = subprocess.run(['bash', str(verifier), '--renovate-only', str(self.root)],
                             env=env, text=True, capture_output=True)
        self.assertEqual(res.returncode, 0, res.stderr)

        (self.root / 'renovate.json').write_text(json.dumps(dict(self.expected, schedule=['later'])))
        res = subprocess.run(['bash', str(verifier), '--renovate-only', str(self.root)],
                             env=env, text=True, capture_output=True)
        self.assertEqual(res.returncode, 1, res.stderr)
        self.assertIn('schedule', res.stderr)

        (self.root / 'renovate.json').unlink()
        (self.root / '.copier-answers.yml').write_text('project_name: demo\n')
        res = subprocess.run(['bash', str(verifier), '--renovate-only', str(self.root)],
                             env=env, text=True, capture_output=True)
        self.assertEqual(res.returncode, 2, res.stderr)

# Run the production advisory section with real go-task so its wrapper exit
# semantics, target cwd, included tasks and diff output are part of the fixture.
ruleset_scan = source.split('# ── 3r. Live ruleset drift', 1)[1]
ruleset_scan = '# ── 3r. Live ruleset drift' + ruleset_scan.split('# ── 3a. Skills-sync', 1)[0]


class RulesetAudit(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.task = shutil.which('task')
        self.assertIsNotNone(self.task, 'go-task is required for ruleset fixtures')

    def run_audit(self, task_available=True, reconcile_output=''):
        env = os.environ.copy()
        if not task_available:
            empty_bin = self.root / 'empty-bin'
            empty_bin.mkdir()
            for name in ('bash', 'python3'):
                (empty_bin / name).symlink_to(shutil.which(name))
            env['PATH'] = str(empty_bin)
        result = subprocess.run([shutil.which('bash'), '-c', 'set -euo pipefail\n'
                                 'reconcile_probe="$1"\n'
                                 'reconcile_output="$2"\n' + ruleset_scan,
                                 'verify-applied', verifier.with_name('reconcile-probe.sh'), reconcile_output],
                                cwd=self.root, env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def fixture(self, status, output):
        # An included task exercises Task's own resolution, rather than
        # grepping one root YAML file.
        (self.root / 'Taskfile.yml').write_text(
            "version: '3'\nincludes:\n  audit: ./audit.yml\n")
        (self.root / 'audit.yml').write_text(
            "version: '3'\ntasks:\n  ruleset:\n    cmds:\n      - sh ./audit.sh\n")
        (self.root / 'audit.sh').write_text(
            "test -f audit.yml || exit 9\nprintf '%s\\n' " + shlex.quote(output)
            + '\nexit ' + str(status) + '\n')

    def test_identical(self):
        self.fixture(0, 'RULESET AUDIT CLEAN: Protect Main')
        output = self.run_audit()
        self.assertIn('OK: ruleset audit', output)
        self.assertNotIn('WARN:', output)

    def test_drift_is_advisory_with_diff(self):
        diff = '--- checked-in\n+++ live\n@@ -1 +1 @@\n-expected\n+actual'
        self.fixture(1, 'RULESET AUDIT DRIFT: Protect Main\n' + diff)
        output = self.run_audit()
        self.assertIn('WARN: ruleset audit drift (advisory)', output)
        self.assertIn(diff, output)
        self.assertNotIn('not checked', output)

    def test_report_rows_share_the_advisory_run(self):
        diff = '  --- old\n  +++ live\n  @@ -1,2 +1,2 @@\n  -expected\n  +actual\n   +context'
        self.fixture(1, 'RULESET AUDIT DRIFT: Protect Main\n' + diff)
        script = self.root / 'audit.sh'
        script.write_text('printf "run\\n" >> ruleset-calls\n' + script.read_text())
        rows_path = self.root / 'reconcile.json'
        output = self.run_audit(reconcile_output=str(rows_path))
        self.assertIn('WARN: ruleset audit drift (advisory)', output)
        self.assertIn(diff, output)
        self.assertEqual((self.root / 'ruleset-calls').read_text(), 'run\n')
        ruleset = [row for row in json.loads(rows_path.read_text()) if row['item'] == 'audit:ruleset']
        self.assertEqual(len(ruleset), 1)
        self.assertEqual(ruleset[0]['probe'], 'drift: Protect Main (+1/-1 diff lines)')

    def test_alias_only_task_reports_its_result(self):
        self.fixture(0, 'RULESET AUDIT CLEAN: Protect Main')
        (self.root / 'Taskfile.yml').write_text(
            "version: '3'\ntasks:\n  compare:\n    aliases: ['audit:ruleset']\n"
            "    cmds: ['sh ./audit.sh']\n")
        output = self.run_audit()
        self.assertIn('OK: ruleset audit', output)
        self.assertNotIn('SKIP:', output)

    def test_duplicate_audit_alias_is_not_checked(self):
        (self.root / 'Taskfile.yml').write_text(
            "version: '3'\ntasks:\n"
            "  first:\n    aliases: ['audit:ruleset']\n    cmds: ['touch unexpected']\n"
            "  second:\n    aliases: ['audit:ruleset']\n    cmds: ['touch unexpected']\n")
        output = self.run_audit()
        self.assertIn('INFO: ruleset audit not checked — task --summary exited 203', output)
        self.assertNotIn('SKIP:', output)
        self.assertFalse((self.root / 'unexpected').exists())

    def test_summary_failure_retains_diagnostic(self):
        # A non-200 discovery failure keeps Task's own diagnostic beside the
        # not-checked line, so the gap report says why discovery failed.
        (self.root / 'Taskfile.yml').write_text(
            "version: '3'\ntasks:\n"
            "  first:\n    aliases: ['audit:ruleset']\n    cmds: ['true']\n"
            "  second:\n    aliases: ['audit:ruleset']\n    cmds: ['true']\n")
        output = self.run_audit()
        self.assertIn('INFO: ruleset audit not checked — task --summary exited 203', output)
        self.assertIn('Found multiple tasks (first, second) that match "audit:ruleset"', output)
        self.assertNotIn('SKIP:', output)

    def test_prefixed_output_reports_drift(self):
        self.fixture(1, 'RULESET AUDIT DRIFT: Protect Main')
        taskfile = self.root / 'Taskfile.yml'
        taskfile.write_text(taskfile.read_text() + 'output: prefixed\n')
        output = self.run_audit()
        self.assertIn('WARN: ruleset audit drift (advisory)', output)
        self.assertNotIn('without its result marker', output)

    def test_error_only_grouped_output_reports_clean(self):
        self.fixture(0, 'RULESET AUDIT CLEAN: Protect Main')
        taskfile = self.root / 'Taskfile.yml'
        taskfile.write_text(taskfile.read_text()
                            + 'output:\n  group:\n    error_only: true\n')
        output = self.run_audit()
        self.assertIn('OK: ruleset audit', output)
        self.assertNotIn('without its result marker', output)

    def test_all_supported_taskfile_names(self):
        self.fixture(0, 'RULESET AUDIT CLEAN: Protect Main')
        original = self.root / 'Taskfile.yml'
        for name in ['Taskfile.yml', 'Taskfile.yaml', 'taskfile.yml', 'taskfile.yaml',
                     'Taskfile.dist.yml', 'Taskfile.dist.yaml',
                     'taskfile.dist.yml', 'taskfile.dist.yaml']:
            with self.subTest(name=name):
                target = self.root / name
                original.rename(target)
                output = self.run_audit()
                self.assertIn('OK: ruleset audit', output)
                self.assertNotIn('SKIP:', output)
                target.rename(original)

    def test_unavailable_is_not_drift(self):
        self.fixture(2, 'RULESET AUDIT UNAVAILABLE: gh cannot read rulesets')
        output = self.run_audit()
        self.assertIn('ruleset audit not checked', output)
        self.assertIn('gh cannot read rulesets', output)
        self.assertNotIn('WARN:', output)

    def test_task_absent_does_not_run_other_tasks(self):
        (self.root / 'Taskfile.yml').write_text(
            "version: '3'\ntasks:\n  default:\n    cmds: ['touch unexpected']\n"
            "  audit:ruleset-extra:\n    cmds: ['touch unexpected']\n")
        self.assertIn('SKIP: ruleset audit', self.run_audit())
        self.assertFalse((self.root / 'unexpected').exists())

    def test_unexpected_failure_is_not_drift(self):
        self.fixture(7, 'unexpected runtime error')
        output = self.run_audit()
        self.assertIn('not checked — task exited 7 without its result marker', output)
        self.assertNotIn('WARN:', output)

    def test_exit_without_result_marker_is_not_checked(self):
        for status in (0, 1, 2):
            with self.subTest(status=status):
                self.fixture(status, 'operational diagnostic')
                output = self.run_audit()
                self.assertIn(
                    f'not checked — task exited {status} without its result marker', output)
                self.assertIn('operational diagnostic', output)
                self.assertNotIn('WARN:', output)
                self.assertNotIn('OK: ruleset audit', output)

    def test_mismatched_status_and_marker_is_not_checked(self):
        markers = ['RULESET AUDIT CLEAN:', 'RULESET AUDIT DRIFT:',
                   'RULESET AUDIT UNAVAILABLE:']
        for status in (0, 1, 2):
            for marker_status, marker in enumerate(markers):
                if status == marker_status:
                    continue
                with self.subTest(status=status, marker=marker):
                    self.fixture(status, marker + ' Protect Main')
                    output = self.run_audit()
                    self.assertIn('without its result marker', output)
                    self.assertIn(marker, output)
                    self.assertNotIn('WARN:', output)
                    self.assertNotIn('OK: ruleset audit', output)

    def test_taskfile_present_but_task_unavailable_is_not_checked(self):
        self.fixture(0, 'RULESET AUDIT CLEAN: Protect Main')
        output = self.run_audit(task_available=False)
        self.assertIn('INFO: ruleset audit not checked — task unavailable', output)
        self.assertNotIn('SKIP:', output)
        self.assertNotIn('OK: ruleset audit', output)

    def test_broken_taskfile_is_not_task_absent(self):
        (self.root / 'Taskfile.yml').write_text('invalid: [')
        output = self.run_audit()
        self.assertIn('not checked — could not list target tasks', output)
        self.assertNotIn('SKIP:', output)

    def test_no_taskfile_skips(self):
        self.assertIn('SKIP: ruleset audit', self.run_audit())


# The repository's own gate is a heavy one. Where the dev-flow skills' gate
# runner travels beside this skill, the gate starts through it; elsewhere it
# starts directly (harmon-devkit#2541). The section runs as written, against a
# stand-in `task` and a stand-in runner that record how they were called.
gate_start = source.split("# ── 1. The repo's own gate", 1)[1]
gate_start = "# ── 1. The repo's own gate" + gate_start.split('# ── 2. AGENTS.md is canonical', 1)[0]


class GateStart(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.target = self.root / 'target'
        self.target.mkdir()
        (self.target / 'Taskfile.yml').write_text("version: '3'\n")
        self.calls = self.root / 'calls'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        task = self.bin / 'task'
        task.write_text('#!/bin/sh\necho "task $*" >>"$CALLS"\nexit "${TASK_EXIT:-0}"\n')
        task.chmod(0o755)

    def skill(self, layout):
        # The path of a file beside verify-applied.sh, in one of three layouts:
        # vendored (skills/<skill>/assets), source (skills/<category>/<skill>/assets,
        # the runner under skills/universal) or none (no runner anywhere).
        skills = self.root / layout
        assets = skills.joinpath(*(['repo'] if layout == 'source' else []), 'standardize-repo', 'assets')
        assets.mkdir(parents=True)
        if layout != 'none':
            runner = skills.joinpath(*(['universal'] if layout == 'source' else []),
                                     'dev-flow-support', 'assets', 'gate-runner.mjs')
            runner.parent.mkdir(parents=True)
            runner.write_text('import { appendFileSync } from "node:fs";\n'
                              'appendFileSync(process.env.CALLS, `runner ${process.argv.slice(2).join(" ")} in ${process.cwd()}\\n`);\n'
                              'process.exit(Number(process.env.RUNNER_EXIT ?? 0));\n')
        return assets / 'reconcile-probe.sh'

    def run_gate(self, probe, node=True, **extra):
        if node:
            path = str(self.bin) + os.pathsep + os.environ['PATH']
        else:
            # A PATH without node: the stand-in task and what the section itself calls.
            for name in ('bash', 'dirname'):
                (self.bin / name).symlink_to(shutil.which(name))
            path = str(self.bin)
        env = dict(os.environ, PATH=path, CALLS=str(self.calls), **extra)
        result = subprocess.run([shutil.which('bash'), '-c', 'set -euo pipefail\nfail=0\n'
                                 'reconcile_probe="$1"\n'
                                 'have() { command -v "$1" >/dev/null 2>&1; }\n'
                                 'err() { echo "FAIL: $*" >&2; fail=1; }\n'
                                 + gate_start + '\nexit "$fail"\n', 'verify-applied', str(probe)],
                                cwd=self.target, env=env, text=True, capture_output=True)
        calls = self.calls.read_text() if self.calls.exists() else ''
        return result, calls

    def test_a_runner_beside_the_skill_starts_the_gate(self):
        for layout in ('vendored', 'source'):
            with self.subTest(layout=layout):
                self.calls.unlink(missing_ok=True)
                result, calls = self.run_gate(self.skill(layout))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls, f'runner run verify in {self.target.resolve()}\n')

    def test_a_linked_skill_directory_finds_the_runner_beside_the_real_one(self):
        # A consumer reaches the skill through a link, as the source repository's
        # own .claude/skills does. Beside the link there is no runner; beside
        # the real directory there is. Node would look beside the link.
        probe = self.skill('source')
        linked = self.root / 'linked' / 'standardize-repo'
        linked.parent.mkdir()
        linked.symlink_to(probe.parent.parent, target_is_directory=True)
        result, calls = self.run_gate(linked / 'assets' / 'reconcile-probe.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, f'runner run verify in {self.target.resolve()}\n')

    def test_a_failing_gate_through_the_runner_fails_the_check(self):
        result, calls = self.run_gate(self.skill('vendored'), RUNNER_EXIT='3')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("FAIL: 'task verify' failed (started through the gate runner", result.stderr)
        self.assertEqual(calls, f'runner run verify in {self.target.resolve()}\n')

    def test_without_a_runner_the_gate_starts_directly(self):
        probe = self.skill('none')
        result, calls = self.run_gate(probe)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, 'task verify\n')
        result, calls = self.run_gate(probe, TASK_EXIT='1')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("FAIL: 'task verify' failed\n", result.stderr)

    def test_without_node_the_gate_starts_directly(self):
        result, calls = self.run_gate(self.skill('vendored'), node=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, 'task verify\n')


unittest.main()
PY_TEST
