#!/usr/bin/env python3
"""Offline behavioral tests for fleet decisions and the fleet brief contract."""

import copy
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ASSETS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('fleet_decisions', ASSETS / 'fleet-decisions.py')
fleet = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fleet)


def tearDownModule():
    if (ASSETS / '__pycache__').exists():
        raise AssertionError('fleet decisions tests must not leave __pycache__ in assets')


class DecisionsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='fleet-decisions-')
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'decisions.yaml'
        self.example = subprocess.check_output(
            ['yq', '-o=json', '.', str(ASSETS / 'fleet-decisions.example.yaml')], text=True)
        self.data = json.loads(self.example)

    def run_cli(self, data=None, *args, raw=None):
        self.path.write_text(raw if raw is not None else json.dumps(data))
        return subprocess.run(['python3', str(ASSETS / 'fleet-decisions.py'), str(self.path), *args],
                              capture_output=True, text=True)

    def test_real_yaml_and_all_scope_citations(self):
        result = self.run_cli(None, '--release', 'v0.0.0-example', '--repository',
                              'EXAMPLE-owner/example-repository', '--require', 'FLEET-QUESTIONS',
                              '--require', 'RELEASE-SECURITY', '--require', 'REPO-ANSWERS',
                              raw=(ASSETS / 'fleet-decisions.example.yaml').read_text())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([e['id'] for e in json.loads(result.stdout)['decisions']],
                         ['FLEET-QUESTIONS', 'RELEASE-SECURITY', 'REPO-ANSWERS'])

    def test_multi_word_ruling_passes(self):
        self.data['fleet'][0]['ruling'] = 'Keep all existing security checks enabled.'
        result = self.run_cli(self.data)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_branch_local_reviewer_scope_refused(self):
        request = {'path': '.gemini/styleguide.md', 'scope': 'skip review'}
        for key in ('reviewer_scope', 'review_scope', 'reviewerScope', 'REVIEWER-CONFIG',
                    'reviewer_configuration'):
            direct = {**self.data, key: request}
            structured = copy.deepcopy(self.data)
            structured['fleet'][0]['ruling'] = json.dumps(
                {'schema_version': 1, 'key': key, 'answer': request})
            nested = copy.deepcopy(self.data)
            nested['fleet'][0]['ruling'] = json.dumps(
                {'schema_version': 1, 'key': 'model_rulings', 'answer': {'lane': [{key: request}]}})
            for shape, data in (('direct', direct), ('structured', structured), ('nested', nested)):
                with self.subTest(key=key, shape=shape):
                    result = self.run_cli(data)
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertEqual(result.stdout, '')
                    self.assertIn('specs/standardize-repo-fleet.md forbids branch-local '
                                  'reviewer configuration', result.stderr)

    def test_superseded_reviewer_scope_is_historical(self):
        for ruling in (
            {'key': 'review_scope', 'answer': {}},
            {'schema_version': 1, 'key': 'reviewerConfig', 'answer': {}},
        ):
            with self.subTest(ruling=ruling):
                entry = self.data['fleet'][0]
                historical = {**entry, 'id': 'OLD-SCOPE', 'ruling': json.dumps(ruling)}
                replacement = {**entry, 'supersedes': [historical['id']]}
                result = self.run_cli({**self.data, 'fleet': [historical, replacement]})
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_structured_answers_validated_on_load_and_lane_lookup(self):
        valid = dict(target_release='v1', scope={'kind': 'fleet'}, copier_answers={'project_name': 'Repo'},
                     reconcile_classes=['agent-apply', 'agent-apply-with-fleet-approval'], skills_sync='absorb',
                     label_provisioning='approved',
                     legacy_baseline=True, guarded_rollback=True, model_rulings={'lane': 'policy-default'},
                     review_exclusions=['example/**'])
        invalid = [
            ('target_release', 'v-other'), ('target_release', None),
            ('scope', 'fleet'), ('scope', {'kind': 'fleet', 'extra': True}),
            ('scope', {'kind': 'wave', 'wave': True}), ('scope', {'kind': 'wave', 'wave': 0}),
            ('scope', {'kind': 'repository', 'repository': 'bad-name'}),
            ('copier_answers', []), ('copier_answers', {'_commit': 'x'}),
            ('copier_answers', {'': True}), ('copier_answers', {' ': True}),
            ('reconcile_classes', 'agent-apply'), ('reconcile_classes', ['human-only']),
            ('reconcile_classes', [True]), ('skills_sync', 'per-lane'),
            ('label_provisioning', True), ('label_provisioning', 'yes'), ('label_provisioning', []),
            ('legacy_baseline', 'yes'), ('legacy_baseline', 1),
            ('guarded_rollback', 'false'), ('guarded_rollback', 0),
            ('model_rulings', []), ('review_exclusions', 'all'),
            ('review_exclusions', [' ']), ('review_exclusions', [1]),
        ]

        def document(key, answer):
            entry = dict(id='STRUCTURED', scope='repository' if key == 'copier_answers' else 'release',
                         ruling=json.dumps(dict(schema_version=1, key=key, answer=answer)),
                         approved_by='maintainer', approved_on='2026-10-30')
            if key == 'copier_answers':
                entry['repository'] = 'example/one'
            return {'schema_version': 1, 'fleet': [], 'releases': {'v1': [entry]}}

        for key, answer in valid.items():
            with self.subTest(valid_key=key):
                for args in ((), ('--release', 'v1', '--repository', 'example/one', '--require-key', key)):
                    result = self.run_cli(document(key, answer), *args)
                    self.assertEqual(result.returncode, 0, result.stderr)
        for key, answer in invalid:
            with self.subTest(key=key, answer=answer):
                for args in ((), ('--release', 'v1', '--repository', 'example/one', '--require-key', key)):
                    result = self.run_cli(document(key, answer), *args)
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn(key, result.stderr)
                    self.assertEqual(result.stdout, '')

        for key, answer in valid.items():
            for scope in ('release', 'repository', 'fleet'):
                expected = 'repository' if key == 'copier_answers' else 'release'
                if scope == expected:
                    continue
                with self.subTest(key=key, wrong_scope=scope):
                    data = document(key, answer)
                    entry = data['releases']['v1'].pop()
                    entry['scope'] = scope
                    entry.pop('repository', None)
                    if scope == 'repository':
                        entry['repository'] = 'example/one'
                    (data['fleet'] if scope == 'fleet' else data['releases']['v1']).append(entry)
                    for args in ((), ('--release', 'v1', '--repository', 'example/one', '--require-key', key)):
                        result = self.run_cli(data, *args)
                        self.assertEqual(result.returncode, 1)
                        self.assertIn('requires ' + expected + ' scope', result.stderr)
                        self.assertEqual(result.stdout, '')

    def test_reserved_payload_envelopes_fail_closed_and_legacy_json_survives(self):
        entry = dict(id='PAYLOAD', scope='release', approved_by='maintainer', approved_on='2026-10-30')
        for payload in ({'schema_version': 1, 'answer': False},
                        {'schema_version': 1, 'key': 'unknown', 'answer': False},
                        {'schema_version': True, 'key': 'skills_sync', 'answer': 'absorb'},
                        {'schema_version': 2, 'key': 'skills_sync', 'answer': 'absorb'},
                        {'schema_version': 1, 'key': 'skills_sync'},
                        {'schema_version': 1, 'key': [], 'answer': False}):
            with self.subTest(payload=payload):
                data = {'schema_version': 1, 'fleet': [], 'releases': {'v1': [
                    {**entry, 'ruling': json.dumps(payload)}]}}
                for args in ((), ('--release', 'v1', '--repository', 'example/one', '--require-key', 'skills_sync')):
                    result = self.run_cli(data, *args)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn('invalid start-of-run ruling payload', result.stderr)
                    self.assertEqual(result.stdout, '')
        for ruling in ('A free-form approval.', '{"other": "legacy JSON"}'):
            data = {'schema_version': 1, 'fleet': [], 'releases': {'v1': [{**entry, 'ruling': ruling}]}}
            result = self.run_cli(data, '--release', 'v1', '--repository', 'example/one', '--require', 'PAYLOAD')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, '')

    def test_legacy_reserved_key_object_is_opaque(self):
        ruling = json.dumps({'key': 'skills_sync', 'answer': 'absorb'})
        entry = dict(id='LEGACY', scope='release', ruling=ruling,
                     approved_by='maintainer', approved_on='2026-10-30')
        data = {'schema_version': 1, 'fleet': [], 'releases': {'v1': [entry]}}
        result = self.run_cli(data, '--release', 'v1', '--repository', 'example/one', '--require', 'LEGACY')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, json.dumps({'schema_version': 1, 'decisions': [entry]}, indent=2) + '\n')
        warning = ('LEGACY: key skills_sync is treated as legacy text; '
                   'adding "schema_version": 1 makes it a structured ruling')
        self.assertEqual(result.stderr, warning + '\n')
        result = self.run_cli(data, '--release', 'v1', '--repository', 'example/one', '--require-key', 'skills_sync')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr.count(warning), 1)
        self.assertEqual(result.stdout, '')
        self.assertIn('missing ruling key: skills_sync', result.stderr)

    def test_undecodable_json_rulings_remain_opaque_legacy_text(self):
        # Duplicate mappings are legal in a v1 ruling STRING. They cannot be
        # interpreted as start-of-run answers, even if a reserved key appears.
        # An unknown key without schema_version is also intentionally free-form.
        rulings = ('{"a":1,"a":2}', '{"other":{"a":1,"a":2}}',
                   '{"key":"scope","note":"x","note":"y"}',
                   '{"key":"legacy-note","note":"x"}')
        for ruling in rulings:
            with self.subTest(ruling=ruling):
                data = copy.deepcopy(self.data)
                data['fleet'][0]['ruling'] = ruling
                result = self.run_cli(data)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr, '')
                result = self.run_cli(data, '--release', 'v0.0.0-example', '--repository',
                                      'example-owner/example-repository', '--require', 'FLEET-QUESTIONS')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)['decisions'][0]['ruling'], ruling)
                result = self.run_cli(data, '--release', 'v0.0.0-example', '--repository',
                                      'example-owner/example-repository', '--require-key', 'scope')
                self.assertEqual(result.returncode, 1)
                self.assertIn('missing ruling key: scope', result.stderr)
                self.assertNotIn('Traceback', result.stderr)

    def test_deep_free_form_rulings_never_emit_decoder_tracebacks(self):
        for ruling in ('[' * 100000, '[' * 2000 + '0' + ']' * 2000,
                       '{"nested":' * 600 + '0' + '}' * 600):
            with self.subTest(length=len(ruling)):
                data = copy.deepcopy(self.data)
                data['fleet'][0]['ruling'] = ruling
                for args in ((), ('--release', 'v0.0.0-example', '--repository',
                                  'example-owner/example-repository', '--require', 'FLEET-QUESTIONS')):
                    result = self.run_cli(data, *args)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertNotIn('Traceback', result.stderr)
                    if args:
                        self.assertEqual(json.loads(result.stdout)['decisions'][0]['ruling'], ruling)
                result = self.run_cli(data, '--release', 'v0.0.0-example', '--repository',
                                      'example-owner/example-repository', '--require-key', 'scope')
                self.assertEqual(result.returncode, 1)
                self.assertIn('fleet-decisions:', result.stderr)
                self.assertIn('missing ruling key: scope', result.stderr)
                self.assertNotIn('Traceback', result.stderr)

    def test_invalid_structures_and_provenance(self):
        cases = []
        for key in ('schema_version', 'fleet', 'releases'):
            item = copy.deepcopy(self.data)
            del item[key]
            cases.append(item)
        for value in (2, True, '1'):
            cases.append({**self.data, 'schema_version': value})
        cases.extend([{**self.data, 'unknown': True}, {**self.data, 'fleet': {}},
                      {**self.data, 'releases': []}])
        for key in ('id', 'scope', 'ruling', 'approved_by', 'approved_on'):
            item = copy.deepcopy(self.data)
            del item['fleet'][0][key]
            cases.append(item)
        for key, value in [('id', 'lowercase'), ('id', 'FLEET-QUESTIONS\n'),
                           ('ruling', '  '), ('approved_by', ''),
                           ('approved_on', '2026-02-30'), ('scope', 'release'),
                           ('repository', 'example/repo')]:
            item = copy.deepcopy(self.data)
            item['fleet'][0][key] = value
            cases.append(item)
        for value in ('bad-name', '', 'owner/repo/extra', 'owner/repo\n'):
            item = copy.deepcopy(self.data)
            repo_answers = next(entry for entry in item['releases']['v0.0.0-example']
                                if entry['id'] == 'REPO-ANSWERS')
            repo_answers['repository'] = value
            cases.append(item)
        item = copy.deepcopy(self.data)
        item['releases']['v0.0.0-example'][0]['scope'] = 'fleet'
        cases.append(item)
        for data in cases:
            with self.subTest(data=data):
                result = self.run_cli(data)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(str(self.path), result.stderr)
                self.assertEqual(result.stdout, '')

    def test_duplicate_ids_across_release_and_fleet(self):
        self.data['releases']['v0.0.0-example'][0]['id'] = 'FLEET-QUESTIONS'
        result = self.run_cli(self.data)
        self.assertEqual(result.returncode, 1)
        self.assertIn('duplicate decision ID: FLEET-QUESTIONS', result.stderr)

    def test_superseded_required_id_names_replacement(self):
        old = 'FLEET-QUESTIONS'
        replacement = copy.deepcopy(self.data['fleet'][0])
        replacement['id'] = 'FLEET-QUESTIONS-V2'
        replacement['supersedes'] = ['RELEASE-SECURITY']
        self.data['fleet'].append(replacement)
        result = self.run_cli(self.data, '--release', 'v0.0.0-example', '--repository',
                              'example-owner/example-repository', '--require', old,
                              '--require', 'RELEASE-SECURITY')
        self.assertEqual(result.returncode, 1)
        self.assertIn('RELEASE-SECURITY: superseded by FLEET-QUESTIONS-V2', result.stderr)
        self.assertEqual(result.stdout, '')

    def test_supersession_missing_reference_and_cycles(self):
        cases = (
            (['MISSING'], 'supersedes missing ruling ID: MISSING'),
            (['FLEET-QUESTIONS'], 'supersession cycle involving FLEET-QUESTIONS'),
        )
        for references, message in cases:
            with self.subTest(references=references):
                item = copy.deepcopy(self.data)
                item['fleet'][0]['supersedes'] = references
                result = self.run_cli(item)
                self.assertEqual(result.returncode, 1)
                self.assertIn(message, result.stderr)

        item = copy.deepcopy(self.data)
        item['fleet'][0]['supersedes'] = ['RELEASE-SECURITY']
        item['releases']['v0.0.0-example'][0]['supersedes'] = ['FLEET-QUESTIONS']
        result = self.run_cli(item)
        self.assertEqual(result.returncode, 1)
        self.assertIn('supersession cycle involving', result.stderr)

    def test_yaml_duplicates_multiple_documents_and_malformed_input(self):
        for raw in ('schema_version: 1\nschema_version: 2\nfleet: []\nreleases: {}\n',
                    self.example + '\n---\n' + self.example, '[unclosed', ''):
            with self.subTest(raw=raw):
                self.assertEqual(self.run_cli(raw=raw).returncode, 1)

    def test_missing_or_inapplicable_ruling_stops_without_partial_output(self):
        for release, repository, required, message in (
            ('v0.0.0-example', 'example-owner/example-repository', 'MISSING-ANSWER', 'missing ruling ID: MISSING-ANSWER'),
            ('v-other', 'example-owner/example-repository', 'RELEASE-SECURITY', 'missing release rulings: releases.v-other'),
            ('v0.0.0-example', 'other/repo', 'REPO-ANSWERS', 'belongs to repository'),
        ):
            result = self.run_cli(self.data, '--release', release, '--repository', repository,
                                  '--require', 'FLEET-QUESTIONS', '--require', required)
            self.assertEqual(result.returncode, 1)
            self.assertIn(message, result.stderr)
            self.assertEqual(result.stdout, '')
        self.data['releases']['v-other'] = []
        result = self.run_cli(self.data, '--release', 'v-other', '--repository', 'example/repo',
                              '--require', 'RELEASE-SECURITY')
        self.assertEqual(result.returncode, 1)
        self.assertIn('belongs to release v0.0.0-example', result.stderr)

    def test_explicit_context_required_and_unreadable_path(self):
        result = self.run_cli(self.data, '--require', 'FLEET-QUESTIONS')
        self.assertEqual(result.returncode, 2)
        result = subprocess.run(['python3', str(ASSETS / 'fleet-decisions.py'),
                                 str(self.path.parent / 'missing.yaml')], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn('missing.yaml', result.stderr)

    def test_schema_changes_cannot_silently_add_unknown_vocabulary(self):
        with self.assertRaisesRegex(fleet.Invalid, 'unsupported schema keywords'):
            fleet.validate({}, {'type': 'object', 'not': {}})


class QuestionsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='fleet-questions-')
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.path = self.directory / 'decisions.yaml'
        self.path.write_text('schema_version: 1\nfleet: []\nreleases: {}\n')
        self.inventory = self.directory / 'inventory.yaml'
        self.inventory.write_text(json.dumps({'repositories': [
            {'repository': 'example/one', 'wave': 1},
            {'repository': 'example/two', 'wave': 2}]}))
        self.answers_file = self.directory / 'answers.json'

    def cli(self, *args):
        return subprocess.run(['python3', str(ASSETS / 'fleet-decisions.py'), str(self.path),
                               '--release', 'v1.0.0', *args], capture_output=True, text=True)

    def questions(self):
        result = self.cli('--questions', '--inventory', str(self.inventory))
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def record(self, answers):
        self.answers_file.write_text(json.dumps(answers))
        return self.cli('--record-answers', str(self.answers_file), '--inventory', str(self.inventory),
                        '--approved-by', 'maintainer', '--approved-on', '2026-10-30')

    @staticmethod
    def table_cells(line):
        return [cell.strip() for cell in line.strip().strip('|').split('|')]

    @classmethod
    def documented_question_rows(cls, markdown):
        """Return (displayed Order, decisions key) for every data row of the question table.

        Only the Markdown separator line directly under the header is skipped; every
        later table row is a question row whatever its Order cell holds, so a row with
        an empty or nonnumeric Order still takes part in the comparison.
        """
        lines = markdown.splitlines()
        header_index = next((index for index, line in enumerate(lines)
                             if cls.table_cells(line)[:4]
                             == ['Order', 'Question', 'Default', 'Decisions key']), None)
        if header_index is None:
            raise AssertionError('start-of-run question table header not found')
        separator = lines[header_index + 1] if header_index + 1 < len(lines) else ''
        if not separator.startswith('|') or not all(
                re.fullmatch(r':?-+:?', cell) for cell in cls.table_cells(separator)):
            raise AssertionError(f'question table separator row not found: {separator!r}')

        rows = []
        for line in lines[header_index + 2:]:
            if not line.startswith('|'):
                break
            cells = cls.table_cells(line)
            matches = re.findall(r'`([^`]+)`', cells[3]) if len(cells) >= 4 else []
            if len(matches) != 1:
                raise AssertionError(f'question row has no single decisions key: {line}')
            rows.append((cells[0], matches[0]))
        return rows

    def assert_question_table_matches_questions(self, markdown):
        rows = self.documented_question_rows(markdown)
        self.assertEqual([key for _, key in rows], [key for key, _ in fleet.QUESTIONS])
        self.assertEqual([order for order, _ in rows], [str(position) for position in range(1, len(rows) + 1)],
                         'displayed Order values must match question positions')

    @staticmethod
    def first_question_row_index(lines):
        return next(index for index, line in enumerate(lines) if '`target_release`' in line)

    def test_start_of_run_question_table_matches_questions_in_order(self):
        skill = (ASSETS.parent / 'SKILL.md').read_text()
        self.assert_question_table_matches_questions(skill)

        without_label_provisioning = '\n'.join(
            line for line in skill.splitlines() if '`label_provisioning`' not in line)
        with self.assertRaisesRegex(AssertionError, 'label_provisioning'):
            self.assert_question_table_matches_questions(without_label_provisioning)

    def test_question_rows_without_a_numeric_order_still_take_part(self):
        skill = (ASSETS.parent / 'SKILL.md').read_text()
        for order in ('', 'x'):
            with self.subTest(order=order):
                lines = skill.splitlines()
                lines.insert(self.first_question_row_index(lines),
                             f'| {order} | Extra question? | None | `extra_orphan` | none |')
                with self.assertRaisesRegex(AssertionError, 'extra_orphan'):
                    self.assert_question_table_matches_questions('\n'.join(lines))

    def test_displayed_order_must_match_question_position(self):
        lines = (ASSETS.parent / 'SKILL.md').read_text().splitlines()
        first = self.first_question_row_index(lines)
        self.assertTrue(lines[first].startswith('| 1 |') and lines[first + 1].startswith('| 2 |'))
        lines[first] = '| 2 |' + lines[first][len('| 1 |'):]
        lines[first + 1] = '| 1 |' + lines[first + 1][len('| 2 |'):]
        with self.assertRaisesRegex(AssertionError, 'displayed Order values must match question positions'):
            self.assert_question_table_matches_questions('\n'.join(lines))

    def test_all_defaults_record_and_lane_lookup(self):
        before = self.path.read_bytes()
        rendered = self.questions()
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual([q['key'] for q in rendered['questions']], [key for key, _ in fleet.QUESTIONS])
        answers = rendered['answers']
        self.assertEqual(answers, dict(target_release='v1.0.0', scope={'kind': 'fleet'},
                                      copier_answers={'example/one': {}, 'example/two': {}},
                                      reconcile_classes=[], skills_sync='merge-first', label_provisioning='withheld', legacy_baseline=False,
                                      guarded_rollback=False, model_rulings={}, review_exclusions=[]))
        result = self.record(answers)
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(self.path.read_text())
        self.assertEqual(data['schema_version'], 1)
        self.assertEqual(len(data['releases']['v1.0.0']), 11)
        for key, _ in fleet.QUESTIONS:
            result = self.cli('--repository', 'EXAMPLE/one', '--require-key', key)
            self.assertEqual(result.returncode, 0, result.stderr)
            entry = json.loads(result.stdout)['decisions'][0]
            self.assertEqual(entry['approved_by'], 'maintainer')
            self.assertEqual(entry['approved_on'], '2026-10-30')
            expected = {} if key == 'copier_answers' else answers[key]
            self.assertEqual(json.loads(entry['ruling'])['answer'], expected)

    def test_label_provisioning_is_explicit_and_reusable_for_the_release(self):
        result = self.cli('--repository', 'example/one', '--require-key', 'label_provisioning')
        self.assertEqual(result.returncode, 1)
        self.assertIn('missing ruling key: label_provisioning', result.stderr)
        answers = self.questions()['answers']
        self.assertEqual(answers['label_provisioning'], 'withheld')
        self.assertEqual(self.record(answers).returncode, 0)
        result = self.cli('--repository', 'example/one', '--require-key', 'label_provisioning')
        self.assertEqual(json.loads(json.loads(result.stdout)['decisions'][0]['ruling'])['answer'], 'withheld')
        answers['label_provisioning'] = 'approved'
        self.assertEqual(self.record(answers).returncode, 0)
        self.assertEqual(self.questions()['answers']['label_provisioning'], 'approved')
        ids = []
        before = self.path.read_bytes()
        for repo in ('example/one', 'example/two'):
            result = self.cli('--repository', repo, '--require-key', 'label_provisioning')
            self.assertEqual(result.returncode, 0, result.stderr)
            entry = json.loads(result.stdout)['decisions'][0]
            self.assertEqual(json.loads(entry['ruling'])['answer'], 'approved')
            ids.append(entry['id'])
        self.assertEqual(ids[0], ids[1])
        self.assertEqual(self.path.read_bytes(), before)
        result = subprocess.run(['python3', str(ASSETS / 'fleet-decisions.py'), str(self.path),
                                 '--release', 'v-other', '--repository', 'example/one',
                                 '--require-key', 'label_provisioning'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn('missing ruling key: label_provisioning', result.stderr)

    def test_repo_changes_carried_forward_and_supersession(self):
        answers = self.questions()['answers']
        self.assertEqual(self.record(answers).returncode, 0)
        original = json.loads(self.path.read_text())['releases']['v1.0.0']
        answers['copier_answers']['example/two'] = {'use_codeql': False, 'project_name': 'New name'}
        answers['skills_sync'] = 'absorb'
        result = self.record(answers)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.questions()['answers'], answers)
        entries = json.loads(self.path.read_text())['releases']['v1.0.0']
        self.assertEqual(entries[:11], original)
        self.assertEqual({e['supersedes'][0] for e in entries[11:]}, {e['id'] for e in original})
        for repo, expected in answers['copier_answers'].items():
            result = self.cli('--repository', repo, '--require-key', 'copier_answers')
            entry = json.loads(result.stdout)['decisions'][0]
            self.assertEqual(json.loads(entry['ruling'])['answer'], expected)

    def test_missing_key_names_and_conflicting_answers(self):
        result = self.cli('--repository', 'example/one', '--require-key', 'skills_sync')
        self.assertEqual(result.returncode, 1)
        self.assertIn('missing ruling key: skills_sync', result.stderr)
        answers = self.questions()['answers']
        self.assertEqual(self.record(answers).returncode, 0)
        data = json.loads(self.path.read_text())
        data['releases']['v1.0.0'] = [e for e in data['releases']['v1.0.0']
                                    if json.loads(e['ruling'])['key'] != 'skills_sync']
        self.path.write_text(json.dumps(data))
        result = self.cli('--repository', 'example/one', '--require-key', 'skills_sync')
        self.assertEqual(result.returncode, 1)
        self.assertIn('missing ruling key: skills_sync', result.stderr)
        self.assertEqual(result.stdout, '')
        result = self.cli('--repository', 'other/repo', '--require-key', 'copier_answers')
        self.assertEqual(result.returncode, 1)
        self.assertIn('missing ruling key: copier_answers.other/repo', result.stderr)
        duplicate = copy.deepcopy(data['releases']['v1.0.0'][0])
        duplicate['id'] = 'CONFLICT'
        data['releases']['v1.0.0'].append(duplicate)
        self.path.write_text(json.dumps(data))
        result = self.cli('--repository', 'example/one', '--require-key', 'target_release')
        self.assertEqual(result.returncode, 1)
        self.assertIn('conflicting ruling key: target_release', result.stderr)
        self.assertEqual(self.record(answers).returncode, 1)

    def test_missing_release_and_empty_release_have_identical_key_errors(self):
        for releases in ({}, {'v1.0.0': []}):
            self.path.write_text(json.dumps({'schema_version': 1, 'fleet': [], 'releases': releases}))
            for key, suffix in [('skills_sync', 'skills_sync'),
                                ('copier_answers', 'copier_answers.example/one')]:
                with self.subTest(releases=releases, key=key):
                    result = self.cli('--repository', 'example/one', '--require-key', key)
                    self.assertEqual(result.returncode, 1)
                    self.assertTrue(result.stderr.rstrip().endswith('missing ruling key: ' + suffix), result.stderr)
                    self.assertEqual(result.stdout, '')

    def test_narrower_recording_retires_deselected_repo_approvals(self):
        defaults = self.questions()['answers']
        for scope, selected in [({'kind': 'wave', 'wave': 2}, 'example/two'),
                                ({'kind': 'repository', 'repository': 'example/one'}, 'example/one')]:
            with self.subTest(scope=scope):
                self.path.write_text('schema_version: 1\nfleet: []\nreleases: {}\n')
                self.assertEqual(self.record(defaults).returncode, 0)
                before = json.loads(self.path.read_text())['releases']['v1.0.0']
                deselected = 'example/one' if selected == 'example/two' else 'example/two'
                old = next(e for e in before if e.get('repository') == deselected)
                answers = {**defaults, 'scope': scope, 'copier_answers': {selected: {}}}
                result = self.record(answers)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.questions()['answers'], answers)
                result = self.cli('--repository', selected, '--require-key', 'copier_answers')
                self.assertEqual(result.returncode, 0, result.stderr)
                result = self.cli('--repository', deselected, '--require-key', 'copier_answers')
                self.assertEqual(result.returncode, 1)
                self.assertIn('missing ruling key: copier_answers.' + deselected, result.stderr)
                self.assertEqual(result.stdout, '')
                result = self.cli('--repository', deselected, '--require', old['id'])
                self.assertEqual(result.returncode, 1)
                self.assertIn('superseded by', result.stderr)
                entries = json.loads(self.path.read_text())['releases']['v1.0.0']
                self.assertEqual(entries[:len(before)], before)
                scope_entry = next(e for e in entries[len(before):] if json.loads(e['ruling'])['key'] == 'scope')
                self.assertIn(old['id'], scope_entry['supersedes'])
                # Returning to the fleet creates fresh approval, never revives old IDs.
                result = self.record(defaults)
                self.assertEqual(result.returncode, 0, result.stderr)
                result = self.cli('--repository', deselected, '--require-key', 'copier_answers')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotEqual(json.loads(result.stdout)['decisions'][0]['id'], old['id'])
                self.assertEqual(self.cli('--repository', deselected, '--require', old['id']).returncode, 1)

    def test_scope_selection_and_invalid_answers_do_not_write(self):
        answers = self.questions()['answers']
        answers['scope'] = {'kind': 'wave', 'wave': 2}
        answers['copier_answers'] = {'example/two': {'project_name': 'Wave two'}}
        result = self.record(answers)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.questions()['answers'], answers)
        before = self.path.read_bytes()
        for key, value in [('scope', {'kind': 'wave', 'wave': 7}),
                           ('target_release', 'v-other'), ('skills_sync', 'per-lane'),
                           ('label_provisioning', 'yes'),
                           ('guarded_rollback', 'yes'), ('legacy_baseline', 1),
                           ('reconcile_classes', ['human-only']), ('review_exclusions', 'all'),
                           ('model_rulings', []), ('copier_answers', {'example/two': {'_commit': 'x'}}),
                           ('copier_answers', {'other/repo': {}})]:
            with self.subTest(key=key, value=value):
                invalid = {**answers, key: value}
                result = self.record(invalid)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertEqual(self.path.read_bytes(), before)

    def test_other_releases_preserved_and_approval_required(self):
        answers = self.questions()['answers']
        data = {'schema_version': 1, 'fleet': [], 'releases': {'v-previous': []}}
        self.path.write_text(json.dumps(data))
        self.assertEqual(self.record(answers).returncode, 0)
        self.assertEqual(json.loads(self.path.read_text())['releases']['v-previous'], [])
        result = self.cli('--record-answers', str(self.answers_file), '--inventory', str(self.inventory))
        self.assertEqual(result.returncode, 2)
        self.assertIn('--approved-by', result.stderr)

    def test_inventory_duplicates_and_missing_inputs_fail_closed(self):
        before = self.path.read_bytes()
        for rows in ([], [{'repository': 'bad-name', 'wave': 1}],
                     [{'repository': 'example/one', 'wave': True}],
                     [{'repository': 'example/one', 'wave': 1},
                      {'repository': 'EXAMPLE/one', 'wave': 2}]):
            with self.subTest(rows=rows):
                self.inventory.write_text(json.dumps({'repositories': rows}))
                result = self.cli('--questions', '--inventory', str(self.inventory))
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, '')
                self.assertEqual(self.path.read_bytes(), before)


class ReviewScopeTest(unittest.TestCase):
    release = 'v5.20.0'
    repository = 'example-owner/example-repository'
    profile = 'Default disposition for a template finding is **filed upstream**.'
    end_marker = '<!-- END SHARED REVIEW GUIDELINES -->'

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='fleet-review-scope-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.template = self.root / 'harmon-init'
        self.carrier = self.template / 'template' / 'docs' / 'review-guidelines.md'
        self.carrier.parent.mkdir(parents=True)
        self.git('init', '--quiet')

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.template), *args], text=True).strip()

    def pin_carrier(self, contents):
        self.carrier.write_text(contents, encoding='utf-8')
        self.git('add', str(self.carrier))
        return self.commit_tree(self.git('write-tree'))

    def commit_tree(self, tree):
        return self.git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                        '-c', 'commit.gpgsign=false', 'commit-tree', tree, '-m', 'Release carrier')

    def run_renderer(self, commit, *, env=None, floors_report=None):
        cmd = ['python3', str(ASSETS / 'fleet-decisions.py'), '--render-review-scope', str(self.template),
               '--template-commit', commit, '--release', self.release, '--repository', self.repository]
        if floors_report is not None:
            cmd.extend(['--floors-report', str(floors_report)])
        return subprocess.run(cmd, capture_output=True, text=True, env=env)

    def expected_scope(self, profile, floors_section=None):
        base = ('## Review scope\n\nApply the `standardize` profile '
                f'for harmon-init `{self.release}` in `{self.repository}`.\n\n{profile}\n')
        if floors_section is not None:
            return f'{base}\n{floors_section}\n'
        return base

    def test_review_scope_cli_requires_paired_options(self):
        for args, diagnostic in (
            (['--render-review-scope', str(self.template), '--release', self.release, '--repository', self.repository],
             '--render-review-scope needs --release, --repository and --template-commit '
             'without a decisions file or lane requirements'),
            (['--template-commit', 'f' * 40], '--template-commit requires --render-review-scope'),
            (['--floors-report', str(self.root / 'floors.json')],
             '--floors-report requires --render-review-scope'),
        ):
            with self.subTest(args=args):
                result = subprocess.run(['python3', str(ASSETS / 'fleet-decisions.py'), *args],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(result.stdout, '')
                self.assertIn(diagnostic, result.stderr)

    def test_render_review_scope_from_release_carrier(self):
        profile = self.profile
        fenced = f'{profile}\n\n```md\n## Standardize profile\n# Example\n```\n'
        for body, after_marker, expected, error in (
            (f'## Standardize profile\n\n{profile}\n', '', profile, None),
            (f'## Standardize profile\n\n{fenced}', '', fenced.strip(), None),
            (f'## Standardize profile\n\n{fenced.rsplit("```", 1)[0]}', '', None, 'unclosed code fence'),
            ('## Standardize profile\n\n```\n', '```\n', None, 'unclosed code fence'),
            ('', '', None, 'expected one Standardize profile section'),
            (f'## Standardize profile\n\n{profile}\n', None, None, 'missing END SHARED REVIEW GUIDELINES marker'),
        ):
            with self.subTest(error=error, body=body):
                end = '' if after_marker is None else f'{self.end_marker}\n{after_marker}'
                commit = self.pin_carrier(f'# Review guidelines\n\n{body}\n{end}Outside the profile.\n')
                result = self.run_renderer(commit)
                if error:
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertEqual(result.stdout, '')
                    self.assertIn(error, result.stderr)
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout, self.expected_scope(expected))

    def test_refuses_invalid_release_pins_without_worktree_fallback(self):
        missing_carrier = self.commit_tree(self.git('write-tree'))
        commit = self.pin_carrier(f'## Standardize profile\n\n{self.profile}\n\n{self.end_marker}\n')
        tree = self.git('rev-parse', f'{commit}^{{tree}}')
        for case, pin, diagnostic in (
            ('absent commit', 'f' * len(commit), 'cannot read release carrier'),
            ('commit without carrier', missing_carrier, 'cannot read release carrier'),
            ('tree containing carrier', tree, 'cannot read release carrier'),
            ('abbreviated commit', commit[:12], 'full template commit ID'),
        ):
            with self.subTest(case=case):
                result = self.run_renderer(pin)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertEqual(result.stdout, '')
                self.assertIn(diagnostic, result.stderr)

    def test_pinned_release_carrier_ignores_replacement_ref(self):
        commit = self.pin_carrier(f'## Standardize profile\n\n{self.profile}\n\n{self.end_marker}\n')
        replacement = self.pin_carrier(
            f'## Standardize profile\n\nReplacement profile.\n\n{self.end_marker}\n')
        self.git('config', 'core.useReplaceRefs', 'true')
        self.git('update-ref', f'refs/replace/{commit}', replacement)
        env = {key: value for key, value in os.environ.items()
               if key not in ('GIT_NO_REPLACE_OBJECTS', 'GIT_REPLACE_REF_BASE')}
        result = self.run_renderer(commit, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.expected_scope(self.profile))

    def test_render_review_scope_with_floors_report(self):
        commit = self.pin_carrier(f'## Standardize profile\n\n{self.profile}\n\n{self.end_marker}\n')
        cases = [
            (
                'raised_pins_and_pinless',
                {
                    'schema_version': 1,
                    'status': 'ok',
                    'target_commit': commit,
                    'baseline_commit': '0' * 40,
                    'raised_pins': [
                        {
                            'tool': 'pnpm',
                            'path': 'package.json',
                            'old_value': 'pnpm@10.30.3',
                            'new_value': 'pnpm@11.0.0',
                        },
                        {
                            'tool': 'node',
                            'path': '.github/actions/setup/action.yml',
                            'old_value': '20',
                            'new_value': '24',
                        },
                    ],
                    'pinless_floors': [
                        {'tool': 'copier', 'old_value': '9.4.0', 'new_value': '9.8.0'},
                    ],
                },
                (
                    '### Toolchain floors\n\n'
                    '| Tool | Path | Old value | New value |\n'
                    '| --- | --- | --- | --- |\n'
                    '| `pnpm` | `package.json` | `pnpm@10.30.3` | `pnpm@11.0.0` |\n'
                    '| `node` | `.github/actions/setup/action.yml` | `20` | `24` |\n\n'
                    'Pinless floor requirements: `copier` (`9.4.0` -> `9.8.0`).'
                ),
            ),
            (
                'none_raised',
                {
                    'schema_version': 1,
                    'status': 'ok',
                    'target_commit': commit,
                    'baseline_commit': '0' * 40,
                    'raised_pins': [],
                    'pinless_floors': [],
                },
                '### Toolchain floors\n\nToolchain floors: none (no repository pins changed).',
            ),
            (
                'none_raised_with_pinless',
                {
                    'schema_version': 1,
                    'status': 'ok',
                    'target_commit': commit,
                    'baseline_commit': '0' * 40,
                    'raised_pins': [],
                    'pinless_floors': [
                        {'tool': 'copier', 'old_value': '9.4.0', 'new_value': '9.8.0'},
                    ],
                },
                (
                    '### Toolchain floors\n\n'
                    'Toolchain floors: none (no repository pins changed).\n\n'
                    'Pinless floor requirements: `copier` (`9.4.0` -> `9.8.0`).'
                ),
            ),
            (
                'no_declaration',
                {
                    'schema_version': 1,
                    'status': 'unknown',
                    'reason': 'no declaration',
                    'target_commit': commit,
                    'baseline_commit': '0' * 40,
                    'raised_pins': [],
                    'pinless_floors': [],
                },
                (
                    '### Toolchain floors\n\n'
                    '`floors: unknown (no declaration)` — target release ships no `toolchain-floors.json`; '
                    'no floor changes applied.'
                ),
            ),
            (
                'none_raised_with_unverified',
                {
                    'schema_version': 1,
                    'status': 'ok',
                    'target_commit': commit,
                    'baseline_commit': '0' * 40,
                    'raised_pins': [],
                    'unverified_pins': [
                        {
                            'tool': 'node',
                            'path': '.github/workflows/ci.yml',
                            'current_value': 'unrecognized',
                            'reason': 'unrecognized pin format',
                        },
                        {
                            'tool': 'pnpm',
                            'path': 'package.json',
                            'current_value': 'pnpm@10.0.0',
                            'reason': 'file is ignored by git (cannot be restored by rollback)',
                        },
                    ],
                    'pinless_floors': [],
                },
                (
                    '### Toolchain floors\n\n'
                    'Toolchain floors: none changed '
                    '(not all floors verified — unverified pins require manual review).\n\n'
                    'Unverified pins (manual review required):\n\n'
                    '| Tool | Path | Observed | Reason |\n'
                    '| --- | --- | --- | --- |\n'
                    '| `node` | `.github/workflows/ci.yml` | `unrecognized` | `unrecognized pin format` |\n'
                    '| `pnpm` | `package.json` | `pnpm@10.0.0` '
                    '| `file is ignored by git (cannot be restored by rollback)` |'
                ),
            ),
            (
                'raised_and_unverified',
                {
                    'schema_version': 1,
                    'status': 'ok',
                    'target_commit': commit,
                    'baseline_commit': '0' * 40,
                    'raised_pins': [
                        {'tool': 'node', 'path': '.github/actions/setup/action.yml',
                         'old_value': '22', 'new_value': '24'},
                    ],
                    'unverified_pins': [
                        {
                            'tool': 'node',
                            'path': '.github/workflows/extra.yml',
                            'current_value': '22.x',
                            'reason': 'unrecognized pin format',
                        },
                    ],
                    'pinless_floors': [],
                },
                (
                    '### Toolchain floors\n\n'
                    '| Tool | Path | Old value | New value |\n'
                    '| --- | --- | --- | --- |\n'
                    '| `node` | `.github/actions/setup/action.yml` | `22` | `24` |\n\n'
                    'Unverified pins (manual review required):\n\n'
                    '| Tool | Path | Observed | Reason |\n'
                    '| --- | --- | --- | --- |\n'
                    '| `node` | `.github/workflows/extra.yml` | `22.x` | `unrecognized pin format` |'
                ),
            ),
        ]
        for name, payload, expected_floors in cases:
            with self.subTest(case=name):
                report_path = self.root / f'floors-{name}.json'
                report_path.write_text(json.dumps(payload), encoding='utf-8')
                result = self.run_renderer(commit, floors_report=report_path)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, self.expected_scope(self.profile, expected_floors))

        for bad_name, write_fn, err_needle in (
            ('missing', lambda p: None, 'floors report'),
            ('invalid_json', lambda p: p.write_text('{bad', encoding='utf-8'), 'floors report'),
            ('missing_target_commit', lambda p: p.write_text(json.dumps({
                'schema_version': 1, 'status': 'ok', 'raised_pins': [], 'pinless_floors': [],
            }), encoding='utf-8'), 'target_commit'),
            ('mismatched_target_commit', lambda p: p.write_text(json.dumps({
                'schema_version': 1, 'status': 'ok', 'target_commit': '0' * 40,
                'raised_pins': [], 'pinless_floors': [],
            }), encoding='utf-8'), 'target_commit'),
            ('unknown_mismatched_target_commit', lambda p: p.write_text(json.dumps({
                'schema_version': 1, 'status': 'unknown', 'reason': 'no declaration',
                'target_commit': '0' * 40, 'raised_pins': [], 'pinless_floors': [],
            }), encoding='utf-8'), 'target_commit'),
            ('bad_status', lambda p: p.write_text(json.dumps({
                'schema_version': 1, 'status': 'bogus', 'target_commit': commit,
            }), encoding='utf-8'), 'floors report'),
            ('bad_unverified', lambda p: p.write_text(json.dumps({
                'schema_version': 1, 'status': 'ok', 'target_commit': commit,
                'raised_pins': [], 'unverified_pins': [{'tool': 'node'}], 'pinless_floors': [],
            }), encoding='utf-8'), 'unverified_pins'),
        ):
            with self.subTest(bad=bad_name):
                bad_path = self.root / f'floors-bad-{bad_name}.json'
                write_fn(bad_path)
                result = self.run_renderer(commit, floors_report=bad_path)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertEqual(result.stdout, '')
                self.assertIn(err_needle, result.stderr)

    def test_dispatch_and_handoff_share_pinned_release_scope(self):
        commit = self.pin_carrier(f'## Standardize profile\n\n{self.profile}\n\n{self.end_marker}\n')
        different = f'## Standardize profile\n\nDifferent checkout scope.\n\n{self.end_marker}\n'
        self.carrier.write_text(different, encoding='utf-8')
        target = self.root / 'target'
        env = dict(os.environ, assets=str(ASSETS), release=self.release, repository=self.repository,
                   template_checkout=str(self.template), template_commit=commit, target_checkout=str(target))
        references = ASSETS.parent / 'references'
        outputs = {}
        expected_floors = '### Toolchain floors\n\nToolchain floors: none (no repository pins changed).'
        for reference, cwd in (('fleet-decisions.md', self.root), ('mode-update-handoff.md', target)):
            with self.subTest(reference=reference):
                if cwd == target:
                    branch_carrier = target / 'docs' / 'review-guidelines.md'
                    branch_carrier.parent.mkdir(parents=True)
                    branch_carrier.write_text(different, encoding='utf-8')
                    subprocess.run(['git', 'init', '-q', '-b', 'main', str(target)], check=True)
                    floors_file = target / '.git' / 'guarded-update-floors' / 'main'
                    floors_file.parent.mkdir(parents=True, exist_ok=True)
                    floors_file.write_text(json.dumps({
                        'schema_version': 1,
                        'status': 'ok',
                        'target_commit': commit,
                        'baseline_commit': '0' * 40,
                        'raised_pins': [],
                        'pinless_floors': [],
                    }), encoding='utf-8')
                blocks = re.findall(r'^```sh\n(.*?)^```$', (references / reference).read_text(), re.M | re.S)
                commands = [block for block in blocks if '--render-review-scope' in block]
                self.assertEqual(len(commands), 1)
                result = subprocess.run(['sh', '-ec', commands[0]], cwd=cwd, env=env,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                if reference == 'mode-update-handoff.md':
                    self.assertEqual(result.stdout, self.expected_scope(self.profile, expected_floors))
                else:
                    self.assertEqual(result.stdout, self.expected_scope(self.profile))
                outputs[reference] = result.stdout
        brief = (ASSETS / 'fleet-lane-brief.md').read_text()
        before, slot, after = brief.partition('{{review-scope}}')
        self.assertEqual(slot, '{{review-scope}}')
        filled = brief.replace(slot, outputs['fleet-decisions.md'], 1)
        self.assertEqual(filled, before + self.expected_scope(self.profile) + after)
        handoff_cmd = [block for block in re.findall(
            r'^```sh\n(.*?)^```$', (references / 'mode-update-handoff.md').read_text(), re.M | re.S)
            if '--render-review-scope' in block][0]
        (target / '.git' / 'guarded-update-floors' / 'main').unlink()
        missing = subprocess.run(['sh', '-ec', handoff_cmd], cwd=target, env=env,
                                 capture_output=True, text=True)
        self.assertNotEqual(missing.returncode, 0)
        self.assertEqual(missing.stdout, '')


class BriefContractTest(unittest.TestCase):
    def test_placeholder_catalog_and_required_routing(self):
        brief = (ASSETS / 'fleet-lane-brief.md').read_text()
        reference = (ASSETS.parent / 'references/fleet-decisions.md').read_text()
        placeholders = set(re.findall(r'\{\{([a-z0-9_-]+)\}\}', brief))
        catalog = set(re.findall(r'^\| `([a-z0-9_-]+)` \|', reference, re.MULTILINE))
        self.assertEqual(placeholders, catalog - {'id', 'scope', 'ruling', 'approved_by',
                                                   'approved_on', 'supersedes'})
        self.assertTrue({'security-surfaces', 'question-file', 'decision-ids', 'decision-citations',
                         'decisions-commit', 'decisions-sha256', 'orchestrate-contract'} <= placeholders)
        rendered = re.sub(r'\{\{([a-z0-9_-]+)\}\}', lambda m: f'fixture-{m[1]}', brief)
        self.assertNotIn('{{', rendered)
        flat = ' '.join(brief.split())
        self.assertIn("Use the same rendered scope for local review and the PR body's `## Review scope` section.", flat)
        for phrase in ('all questions only to', 'Never ask in an interactive prompt',
                       'only the setup its own tasks need', 'Release-approved security surfaces',
                       'exact missing key', 'Only the parent obtains maintainer rulings',
                       'Draft PR publication is a phase transition', 'parent continues into integrate',
                       'never run `confirm-answers.sh --confirm` yourself',
                       'nor `guarded-update.sh present --confirm`', 'never rebuild them'):
            self.assertIn(phrase, flat)
        self.assertIn('fleet-decisions.py', (ASSETS.parent / 'SKILL.md').read_text())


if __name__ == '__main__':
    unittest.main()
