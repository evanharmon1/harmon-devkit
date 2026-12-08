#!/usr/bin/env bash
# Exercise the real parent writer, task runner, Git proofs and report publisher offline.
set -euo pipefail
asset_dir="$(cd "$(dirname "$0")" && pwd)"
reference_text="$(tr -s '[:space:]' ' ' <"$asset_dir/../references/fleet-report.md")"
if ! grep -F "parent continues from the writer's \`--output\` snapshot" <<<"$reference_text" >/dev/null; then
    echo 'fleet-report.md must state that the parent continues from the writer snapshot' >&2
    exit 1
fi
if ! grep -F 'at least harmon-init v5.20.0' <<<"$reference_text" >/dev/null; then
    echo 'fleet-report.md must state the minimum harmon-init release v5.20.0' >&2
    exit 1
fi
if ! grep -F "the writer's \`HTTPS_PROXY\`, \`https_proxy\`, \`NO_PROXY\` and \`no_proxy\`" <<<"$reference_text" >/dev/null; then
    echo 'fleet-report.md must state the forwarded proxy settings' >&2
    exit 1
fi
if ! grep -F 'Its re-probes use the same environment.' <<<"$reference_text" >/dev/null; then
    echo 'fleet-report.md must state the re-probe environment' >&2
    exit 1
fi
if ! grep -F 'retains earlier approval evidence when a resumed snapshot changes its action, including a refusal or unexpected failure' <<<"$reference_text" >/dev/null; then
    echo 'fleet-report.md must state approval evidence retention' >&2
    exit 1
fi
if ! grep -F 'the fleet summary and repository report render that field.' <<<"$reference_text" >/dev/null; then
    echo 'fleet-report.md must state where the reconcile reason is rendered' >&2
    exit 1
fi
python3 -B - "$asset_dir" "$@" <<'PY'
import copy
import importlib.util
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ASSETS = Path(sys.argv.pop(1))
spec = importlib.util.spec_from_file_location('fleet_report', ASSETS / 'fleet-report.py')
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)

GH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys, time
from pathlib import Path
root = Path(os.environ['RECONCILE_FIXTURE'])
args = sys.argv[1:]
with (root/'gh-calls').open('a') as log:
    log.write(json.dumps(args)+'\n')
if args[:2] == ['issue', 'edit'] and (root/'pause-report').exists():
    marker = root/'report-first-write'
    if marker.exists():
        subprocess.Popen([sys.executable, '-c', 'import pathlib,sys,time; time.sleep(3); pathlib.Path(sys.argv[1]).touch()',
                          str(root/'signal-child-finished')])
        (root/'signal-child-started').touch()
        time.sleep(20)
    else:
        marker.touch()
targets = json.loads((root/'targets.json').read_text())
issues = json.loads((root/'issues.json').read_text())
if args[:2] == ['repo', 'view']:
    repo = args[2]
    value = dict(nameWithOwner=repo, defaultBranchRef=dict(name='main'))
    snapshot = root/'output.json'
    if snapshot.exists() and snapshot.read_text().strip():
        with (root/'snapshots').open('a') as log:
            log.write(json.dumps(dict(repository=repo, data=json.loads(snapshot.read_text())))+'\n')
elif args[0] == 'api':
    repo = '/'.join(args[-1].split('/')[1:3])
    value = dict(object=dict(sha=targets[repo]['head']))
elif args[:2] == ['pr', 'view']:
    repo = args[args.index('--repo')+1]
    value = dict(state=targets[repo].get('pr_state', 'MERGED'), baseRefName=targets[repo].get('base', 'main'),
                 mergeCommit=dict(oid=targets[repo].get('merge', targets[repo]['head'])),
                 url=f'https://github.com/{repo}/pull/{args[2]}')
elif args[0] == 'issue':
    repo = args[args.index('--repo')+1]
    if args[1] == 'list':
        value = [v for k,v in issues.items() if k.startswith(repo+'#') and v['title'].startswith('(HUMAN):')]
    else:
        key = repo+'#'+args[2]
        if args[1] == 'edit':
            assert args[-2:] == ['--body-file', '-']
            issues[key]['body'] = sys.stdin.read()
            (root/'issues.json').write_text(json.dumps(issues))
        value = issues[key]
else:
    sys.exit(99)
print(json.dumps(value))
'''

AUDIT = r'''import json, os, subprocess, sys, time
from pathlib import Path
root = Path(os.environ['HOME'])
repo = Path.cwd().name
statefile = root/(repo+'.json')
state = json.loads(statefile.read_text())
with (root/'events').open('a') as log:
    log.write(repo+' '+sys.argv[1]+'\n')
phase = 'status' if '--issue' in sys.argv else sys.argv[1]
signal_phase = state.get('signal_phase')
selected = ((signal_phase == 'pre-probe' and phase == 'audit' and state.get('result') != 'pass')
            or (signal_phase == 'post-probe' and phase == 'audit' and state.get('result') == 'pass')
            or (signal_phase == 'write' and phase == 'apply')
            or (signal_phase in ('audit', 'pending-status') and phase == 'status'))
if selected:
    subprocess.Popen([sys.executable, '-c', 'import pathlib,sys,time; time.sleep(3); pathlib.Path(sys.argv[1]).touch()',
                      str(root/'signal-child-finished')])
    (root/'signal-child-started').touch()
    time.sleep(20)
if phase == 'apply' and state.get('spawn_child'):
    child = subprocess.Popen([sys.executable, '-c',
        'import pathlib,sys,time; time.sleep(float(sys.argv[2])); pathlib.Path(sys.argv[1]).touch()',
        str(root/(repo+'-child-finished')), '12' if state.get('escape') else '3'],
        start_new_session=state.get('escape', False))
    (root/(repo+'-child-pid')).write_text(str(child.pid))
if state.get('sleep') == phase or (state.get('sleep') == 'second-apply' and phase == 'apply'
                                  and state.get('first', False)) or (state.get('sleep') == 'post-probe' and phase == 'audit'
                                  and state.get('result') == 'pass'):
    time.sleep(10)
if state.get('binary_output') == ('status' if '--issue' in sys.argv else sys.argv[1]):
    for stream in (sys.stdout, sys.stderr):
        stream.buffer.write(b'\xff\xfe\n')
        stream.flush()
if sys.argv[1] == 'apply':
    args = sys.argv[2:]
    target = os.environ.get('NEW_TARGET_SELECTOR') or (
        args[args.index('--repo') + 1] if '--repo' in args else os.environ.get('RULESET_AUDIT_REPO', repo))
    (root/(repo+'-write.json')).write_text(json.dumps(dict(args=args, target=target,
        inherited=os.environ.get('NEW_TARGET_SELECTOR'), xdg_config=os.environ.get('XDG_CONFIG_HOME'),
        gh_repo=os.environ.get('GH_REPO'), proxies={k: os.environ.get(k) for k in
        ('HTTPS_PROXY', 'https_proxy', 'NO_PROXY', 'no_proxy')})))
    if state.get('refuse_noninteractive') and '--yes' not in args:
        print('non-interactive change requires --yes', file=sys.stderr)
        sys.exit(2)
    if state.get('reject_arguments') and args:
        sys.exit(2)
    if not state.get('contradict'):
        if state.get('first_only'):
            state['first'] = 'pass'
        else:
            state['result'] = 'pass'
        statefile.write_text(json.dumps(state))
    sys.exit(state.get('write_exit', 0))
if '--issue' in sys.argv:
    if state.get('status_invalid'):
        print('not a row', flush=True)
    if state.get('status_rows'):
        print(json.dumps({'id': 'settings', 'class': 'agent-apply', 'result': 'fail', 'reason': 'drift'}), flush=True)
    if state.get('status_crash'):
        raise RuntimeError('publication crashed')
    sys.exit(state.get('status_exit', 0))
probe_env = dict(target=os.environ.get('RULESET_AUDIT_REPO'),
                 inherited=os.environ.get('NEW_TARGET_SELECTOR'), gh_repo=os.environ.get('GH_REPO'),
                 proxies={k: os.environ.get(k) for k in ('HTTPS_PROXY', 'https_proxy', 'NO_PROXY', 'no_proxy')})
(root/(repo+'-probe-env.json')).write_text(json.dumps(probe_env))
with (root/(repo+'-probe-envs.jsonl')).open('a') as log:
    log.write(json.dumps(probe_env)+'\n')
if state.get('broken_probe'):
    print('unreadable audit output')
    sys.exit(1)
catalog = json.loads(Path('checklist-classes.json').read_text())
for entry in catalog['entries']:
    result = state.get(entry['id'], state.get('result', 'fail'))
    print(json.dumps(entry | dict(result=result, reason='observed '+entry['id']+' '+result)))
sys.exit(2 if state.get('result') == 'unknown' else 1 if state.get('result', 'fail') == 'fail' else 0)
'''


class ReconcileApply(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root/'bin'
        self.bin.mkdir()
        (self.bin/'gh').write_text(GH)
        (self.bin/'gh').chmod(0o755)
        self.env = os.environ | {'PATH': f'{self.bin}:{os.environ["PATH"]}',
                                'RECONCILE_FIXTURE': str(self.root), 'GH_HOST': 'github.com',
                                'GITHUB_ACTIONS': 'false', 'HOME': str(self.root)}
        self.data = dict(version=1, run=dict(release='v9.0.0', epic=dict(repo='demo/fleet', number=1)), repositories=[])
        self.parent = dict(role='parent', run_id='fleet-9', release='v9.0.0', epic=self.data['run']['epic'], checkouts={})
        self.targets = {}
        self.issues = {}
        self.approved = ['agent-apply', 'agent-apply-with-fleet-approval']
        self.add_repo('app')

    def git(self, checkout, *args):
        result = subprocess.run(['git', *args], cwd=checkout, capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def add_repo(self, name, state='no-change', entries=None, release='v9.0.0'):
        checkout = self.root/name
        checkout.mkdir()
        self.git(checkout, 'init', '--initial-branch=main')
        self.git(checkout, 'config', 'user.name', 'Fixture')
        self.git(checkout, 'config', 'user.email', 'fixture@example.org')
        self.git(checkout, 'config', 'commit.gpgsign', 'false')
        self.git(checkout, 'remote', 'add', 'origin', f'https://github.com/demo/{name}')
        entries = entries or [dict(id='settings', label='Settings', **{'class': 'agent-apply'}, write_task='task setup:github')]
        (checkout/'checklist-classes.json').write_text(json.dumps(dict(schema_version=1, entries=entries)))
        (checkout/'.copier-answers.yml').write_text(json.dumps(dict(_commit=release)))
        (checkout/'docs').mkdir()
        (checkout/'docs/CHECKLIST.md').write_text(''.join(f'<!-- reconcile-id: {e["id"]} -->\n' for e in entries))
        (checkout/'audit.py').write_text(AUDIT)
        (checkout/'Taskfile.yml').write_text("""version: '3'
tasks:
  setup:github:
    cmds: ['python3 audit.py apply {{.CLI_ARGS}}']
  setup:ruleset:
    cmds: ['python3 audit.py apply {{.CLI_ARGS}}']
  audit:github:
    interactive: true
    cmds: ['python3 audit.py audit {{.CLI_ARGS}}']
""")
        self.git(checkout, 'add', '.')
        self.git(checkout, 'commit', '-m', 'test: initial fixture')
        head = self.git(checkout, 'rev-parse', 'HEAD')
        repo = 'demo/'+name
        self.targets[repo] = dict(head=head)
        row = dict(repository=repo, tracking_issue=dict(repo=repo, number=2), state=state,
                   pr=3 if state == 'merged' else None, head=head,
                   reconcile=[dict(item=e['id'], probe='fail: original evidence', action='pending',
                                   **{'class': e['class']}, **({'task': e['label']} if e['class'] == 'human-only' else {}))
                              for e in entries])
        self.data['repositories'].append(row)
        self.parent['checkouts'][repo] = str(checkout)
        (self.root/(name+'.json')).write_text('{}')
        return row, checkout

    def save(self):
        for key, value in [('input', self.data), ('parent', self.parent), ('targets', self.targets)]:
            (self.root/(key+'.json')).write_text(json.dumps(value))
        entry = dict(id='RECONCILE-9', scope='release', approved_by='maintainer', approved_on='2026-12-04',
                     ruling=json.dumps(dict(schema_version=1, key='reconcile_classes', answer=self.approved)))
        (self.root/'decisions.json').write_text(json.dumps(dict(schema_version=1, fleet=[], releases={'v9.0.0': getattr(self, 'decision_entries', [entry])})))
        for kind, ref in [('fleet', self.data['run']['epic']), *[('repository', r['tracking_issue']) for r in self.data['repositories']]]:
            begin, end = report.markers(self.data['run'], kind)
            self.issues.setdefault(f'{ref["repo"]}#{ref["number"]}', dict(number=ref['number'], title='Run',
                state='OPEN', stateReason='', labels=[dict(name='epic')] if kind == 'fleet' else [],
                milestone=None, parent=None, body=f'{begin}\nold\n{end}\n'))
        self.issues['demo/fleet#10'] = dict(number=10, title='(HUMAN): Fleet follow-ups', state='OPEN', stateReason='',
            labels=[dict(name='human'), dict(name='umbrella')], milestone=None,
            parent=dict(url='https://github.com/demo/fleet/issues/1'),
            body='Collector scope: demo/fleet#1\n\n## Acceptance criteria\n')
        (self.root/'issues.json').write_text(json.dumps(self.issues))

    def run_writer(self, expected=0, parent=True, output=None, timeout=None):
        self.save()
        output = output or self.root/'output.json'
        args = [str(ASSETS/'reconcile-apply.sh'), '--input', str(self.root/'input.json'),
                '--decisions', str(self.root/'decisions.json'), '--output', str(output)]
        if parent:
            args += ['--parent-run', str(self.root/'parent.json'), '--run-id', 'fleet-9']
        if timeout is not None:
            args += ['--timeout', str(timeout)]
        result = subprocess.run(args, cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, expected, result.stderr + result.stdout)
        return json.loads(output.read_text()) if output.exists() else None

    def events(self):
        path = self.root/'events'
        return path.read_text().splitlines() if path.exists() else []

    def test_parent_identity_precedes_any_gh_call(self):
        for mode in ('missing', 'lane', 'wrong-run', 'wrong-release', 'wrong-epic'):
            with self.subTest(mode=mode):
                parent = copy.deepcopy(self.parent)
                if mode == 'lane':
                    self.parent['role'] = 'lane'
                elif mode == 'wrong-run':
                    self.parent['run_id'] = 'another'
                elif mode == 'wrong-release':
                    self.parent['release'] = 'v1.0.0'
                elif mode == 'wrong-epic':
                    self.parent['epic'] = dict(repo='demo/fleet', number=9)
                self.run_writer(2, parent=mode != 'missing')
                self.assertFalse((self.root/'gh-calls').exists())
                self.assertEqual(self.events(), [])
                self.parent = parent

    def test_catalog_and_class_refusals(self):
        cases = [('approval', 'agent-apply', 'task setup:github', 'not pre-approved'),
                 ('human', 'human-only', 'task setup:github', 'never writable'),
                 ('unknown', 'unknown-when-unprivileged', 'task setup:github', 'never writable'),
                 ('null', 'agent-apply-with-fleet-approval', None, 'write_task is null'),
                 ('injection', 'agent-apply-with-fleet-approval', 'task setup:github; touch injected', 'without arguments')]
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        self.approved = ['agent-apply-with-fleet-approval']
        for name, cls, task, _ in cases:
            self.add_repo(name, entries=[dict(id='settings', label='Settings', **{'class': cls}, write_task=task)])
        output = self.run_writer()
        for row, (_, _, _, reason) in zip(output['repositories'], cases):
            self.assertIn(reason, row['reconcile'][0]['action'])
        self.assertFalse(any(e.endswith(' apply') for e in self.events()))
        self.assertFalse((self.root/'injected').exists())
        issues = json.loads((self.root/'issues.json').read_text())
        self.assertIn('follow-ups', issues['demo/fleet#10']['body'])
        self.assertIn('original evidence', issues['demo/unknown#2']['body'])
        self.assertIn('Verify settings (item: settings; probe: fail: original evidence)',
                      issues['demo/unknown#2']['body'])
        self.assertNotIn('Restore probe access', issues['demo/unknown#2']['body'])

    def test_write_is_proven_or_contradicted_and_failed_exit_is_not_applied(self):
        for contradict, write_exit, expected, prefix in [(False, 0, 0, 'applied:'),
                (True, 0, 1, 'failed:'), (False, 1, 1, 'failed:')]:
            with self.subTest(contradict=contradict, write_exit=write_exit):
                (self.root/'app.json').write_text(json.dumps(dict(contradict=contradict, write_exit=write_exit)))
                output = self.run_writer(expected)
                item = output['repositories'][0]['reconcile'][0]
                self.assertTrue(item['action'].startswith(prefix), item)
                self.assertTrue(item['probe'].startswith('fail:' if contradict else 'pass:'), item)
                self.assertEqual(self.events()[-3:], ['app apply', 'app audit', 'app audit'])

    def test_non_utf8_task_output_keeps_reprobe_and_existing_evidence(self):
        self.data['repositories'][0]['reconcile'].append(dict(item='earlier',
            probe='pass: previous evidence', action='applied: previous task', **{'class': 'observation'}))
        for phase, write_exit, contradict in [('apply', 0, False), ('apply', 1, False),
                                              ('apply', 0, True), ('status', 0, False)]:
            with self.subTest(phase=phase, write_exit=write_exit, contradict=contradict):
                (self.root/'app.json').write_text(json.dumps(dict(binary_output=phase,
                    write_exit=write_exit, contradict=contradict)))
                before = len(self.events())
                applied = write_exit == 0 and not contradict
                output = self.run_writer(0 if applied else 1)
                rows = output['repositories'][0]['reconcile']
                self.assertTrue(rows[0]['action'].startswith('applied:' if applied else 'failed:'), rows[0])
                self.assertIn(f'exit {write_exit}; re-probed', rows[0]['action'])
                self.assertTrue(rows[0]['probe'].startswith('fail:' if contradict else 'pass:'))
                self.assertEqual(rows[1]['action'], 'applied: previous task')
                self.assertEqual(rows[-1]['action'], 'applied')
                self.assertEqual(self.events()[before:], ['app audit', 'app apply', 'app audit', 'app audit'])

    def test_snapshot_resume_preserves_applied_actions_on_pass_and_failed_release_proof(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        _, checkout = self.add_repo('resume', entries=[
            dict(id='settings', label='Settings', **{'class': 'agent-apply'}, write_task='task setup:github'),
            dict(id='unapplied', label='Unapplied', **{'class': 'agent-apply'}, write_task=None)])
        snapshot = self.run_writer()
        applied = copy.deepcopy(snapshot['repositories'][0]['reconcile'][0])
        self.assertTrue(applied['action'].startswith('applied:'))
        for failed_proof in (False, True):
            with self.subTest(failed_proof=failed_proof):
                self.data = copy.deepcopy(snapshot)
                if failed_proof:
                    (checkout/'dirty').touch()
                before = len(self.events())
                output = self.run_writer()
                rows = output['repositories'][0]['reconcile']
                self.assertEqual(rows[0], applied)
                self.assertEqual(self.events()[before:], [] if failed_proof else ['resume audit'])
                if failed_proof:
                    self.assertTrue(rows[1]['action'].startswith('pending:'), rows[1])

    def test_shared_tasks_run_once_per_repository_and_reprobe_each_item(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        entries = [dict(id=key, label=key, **{'class': 'agent-apply'}, write_task=task)
                   for key, task in [('settings-a', 'task setup:github'),
                                     ('settings-b', 'task setup:github'), ('rules', 'task setup:ruleset')]]
        for name in ('shared', 'other'):
            self.add_repo(name, entries=entries)
        for write_exit in (0, 1):
            with self.subTest(write_exit=write_exit):
                for name in ('shared', 'other'):
                    (self.root/(name+'.json')).write_text(json.dumps(dict(write_exit=write_exit)))
                before = len(self.events())
                output = self.run_writer(0 if write_exit == 0 else 1)
                events = self.events()[before:]
                for row in output['repositories']:
                    name = row['repository'].split('/')[1]
                    self.assertEqual([event for event in events if event.startswith(name+' ')],
                        [name+' '+event for event in ('audit', 'apply', 'audit', 'audit', 'audit', 'audit')])
                    for item, entry in zip(row['reconcile'], entries):
                        prefix = 'applied' if write_exit == 0 else 'failed'
                        expected = f'{prefix}: {entry["write_task"]}; exit {write_exit}; re-probed' if entry != entries[2] else 'none'
                        self.assertEqual(item['action'], expected)
                        self.assertEqual(item['probe'], f'pass: observed {entry["id"]} pass')

    def test_fleet_approval_target_isolation_and_evidence(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        self.add_repo('rules', state='merged', entries=[dict(id='rules', label='Rules',
                      **{'class': 'agent-apply-with-fleet-approval'}, write_task='task setup:ruleset')])
        (self.root/'rules.json').write_text(json.dumps(dict(refuse_noninteractive=True)))
        self.env.update(RULESET_AUDIT_REPO='other/wrong', NEW_TARGET_SELECTOR='other/wrong',
                        XDG_CONFIG_HOME=str(self.root/'xdg-config'))
        proxies = dict(HTTPS_PROXY='https://upper-proxy', https_proxy='http://lower-proxy',
                       NO_PROXY='upper.example', no_proxy='lower.example')
        self.env.update(proxies)
        output = self.run_writer()
        write = json.loads((self.root/'rules-write.json').read_text())
        self.assertEqual(write, dict(args=['--repo', 'demo/rules', '--yes'], target='demo/rules',
                                     inherited=None, xdg_config=str(self.root/'xdg-config'), gh_repo='demo/rules',
                                     proxies=proxies))
        self.assertEqual(json.loads((self.root/'rules-probe-env.json').read_text()),
                         dict(target=None, inherited=None, gh_repo='demo/rules', proxies=proxies))
        probes = [json.loads(line) for line in (self.root/'rules-probe-envs.jsonl').read_text().splitlines()]
        self.assertEqual(len(probes), 2)
        self.assertEqual(probes[0], dict(target=None, inherited=None, gh_repo='demo/rules', proxies=proxies))
        action = output['repositories'][0]['reconcile'][0]['action']
        for evidence in ('applied:', '"decision_id":"RECONCILE-9"', '"approved_by":"maintainer"',
                         '"approved_on":"2026-12-04"', '"approved_classes":["agent-apply","agent-apply-with-fleet-approval"]'):
            self.assertIn(evidence, action)
        self.assertEqual(self.events(), ['rules audit', 'rules apply', 'rules audit', 'rules audit'])

        self.approved = ['agent-apply']
        self.data['repositories'][0]['reconcile'][0]['probe'] = 'fail: original evidence'
        before = len(self.events())
        output = self.run_writer()
        self.assertIn('not pre-approved', output['repositories'][0]['reconcile'][0]['action'])
        self.assertEqual(self.events()[before:], ['rules audit'])

    def test_approval_never_leaks_to_plain_rows_and_unsupported_task_fails(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        for name, cls in [('plain', 'agent-apply'), ('unsupported', 'agent-apply-with-fleet-approval')]:
            self.add_repo(name, entries=[dict(id='rules', label='Rules', **{'class': cls}, write_task='task setup:ruleset')])
        (self.root/'unsupported.json').write_text(json.dumps(dict(reject_arguments=True)))
        output = self.run_writer(1)
        self.assertEqual(json.loads((self.root/'plain-write.json').read_text())['args'], [])
        action = output['repositories'][1]['reconcile'][0]['action']
        self.assertIn('failed: task setup:ruleset; exit 2;', action)
        self.assertIn('"decision_id":"RECONCILE-9"', action)

    def test_shared_task_different_classes_and_unproven_target(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        entries = [dict(id=cls, label=cls, **{'class': cls}, write_task='task setup:ruleset')
                   for cls in ('agent-apply', 'agent-apply-with-fleet-approval')]
        self.add_repo('shared', entries=entries)
        _, checkout = self.add_repo('unproven', entries=entries)
        self.git(checkout, 'remote', 'set-url', 'origin', 'https://github.com/other/wrong')
        output = self.run_writer()
        self.assertEqual([event for event in self.events() if event == 'shared apply'], ['shared apply'])
        self.assertEqual(json.loads((self.root/'shared-write.json').read_text())['args'],
                         [])
        self.assertFalse((self.root/'unproven-write.json').exists())
        for item in output['repositories'][1]['reconcile']:
            self.assertIn('origin does not match target', item['action'])

    def test_fleet_approval_refusals_never_run_task(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        entry = dict(id='rules', label='Rules', **{'class': 'agent-apply-with-fleet-approval'},
                     write_task='task setup:ruleset')
        for name in ('mismatch', 'unknown'):
            self.add_repo(name, entries=[entry])
        self.data['repositories'][0]['reconcile'][0]['class'] = 'agent-apply'
        self.data['repositories'][1]['reconcile'][0]['probe'] = 'unknown: no evidence'
        output = self.run_writer()
        for row, reason in zip(output['repositories'], ('item/class does not match', 'probe does not prove')):
            self.assertIn(reason, row['reconcile'][0]['action'])
            self.assertFalse((self.root/(row['repository'].split('/')[1]+'-write.json')).exists())

    def test_missing_catalog_item_is_refused(self):
        self.data['repositories'][0]['reconcile'][0]['item'] = 'ghost'
        output = self.run_writer()
        self.assertEqual(output['repositories'][0]['reconcile'][0]['action'],
                         'refused: item/class does not match target catalog')
        self.assertFalse(any(event.endswith(' apply') for event in self.events()))

    def test_unknown_only_gap_routes_with_probe_evidence(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        self.add_repo('access', entries=[dict(id='access', label='Check access',
                      **{'class': 'unknown-when-unprivileged'}, write_task=None)])
        self.data['repositories'][0]['reconcile'][0]['probe'] = 'unknown: token lacks permission'
        self.run_writer()
        issues = json.loads((self.root/'issues.json').read_text())
        self.assertIn('1 follow-up', issues['demo/fleet#10']['body'])
        self.assertIn('token lacks permission', issues['demo/access#2']['body'])
        self.assertEqual(self.events(), ['access audit'])

    def test_unavailable_same_item_reprobe_never_claims_applied(self):
        (self.root/'app.json').write_text(json.dumps(dict(broken_probe=True)))
        output = self.run_writer(1)
        item = output['repositories'][0]['reconcile'][0]
        self.assertTrue(item['action'].startswith('failed:'), item)
        self.assertEqual(item['probe'], 'fail: original evidence')
        self.assertEqual(self.events(), ['app audit', 'app audit'])

    def test_repositories_run_in_series_and_pending_does_not_block(self):
        for name, state in [('blocked', 'blocked'), ('closed', 'closed'), ('open', 'draft'), ('second', 'merged')]:
            self.add_repo(name, state)
        output = self.run_writer()
        self.assertEqual(self.events(), ['app audit', 'app apply', 'app audit', 'app audit',
                                         'second audit', 'second apply', 'second audit', 'second audit'])
        for row in output['repositories'][1:4]:
            self.assertTrue(row['reconcile'][0]['action'].startswith('pending:'))

    def test_status_publication_exits_are_reported_once(self):
        for code in (0, 1, 2, 4, 127):
            with self.subTest(code=code):
                (self.root/'app.json').write_text(json.dumps(dict(status_exit=code, status_rows=code == 1)))
                before = len(self.events())
                published = code in (0, 1)
                output = self.run_writer(0 if published else 1)
                status = output['repositories'][0]['reconcile'][-1]
                self.assertEqual(status['action'], 'applied' if published else 'failed')
                self.assertTrue(status['probe'].startswith('pass:' if published else 'fail:'))
                self.assertIn(f'exited {code}', status['probe'])
                self.assertEqual(self.events()[before:], ['app audit', 'app apply', 'app audit', 'app audit'])

    def test_status_drift_requires_rows_and_no_traceback(self):
        for options, published in [(dict(status_exit=1, status_rows=True), True),
                                   (dict(status_exit=1), False),
                                   (dict(status_exit=1, status_rows=True, status_invalid=True), False),
                                   (dict(status_rows=True, status_crash=True), False)]:
            with self.subTest(options=options):
                (self.root/'app.json').write_text(json.dumps(options))
                output = self.run_writer(0 if published else 1)
                self.assertEqual(output['repositories'][0]['reconcile'][-1]['action'],
                                 'applied' if published else 'failed')

        for key in ('NO_COLOR', 'FORCE_COLOR', 'CLICOLOR_FORCE'):
            self.env.pop(key, None)
        self.env.update(CI='true', GITHUB_ACTIONS='true')
        (self.root/'app.json').write_text(json.dumps(dict(status_exit=1, status_rows=True)))
        self.assertEqual(self.run_writer()['repositories'][0]['reconcile'][-1]['action'], 'applied')

    def test_stale_failure_is_reprobed_before_write(self):
        (self.root/'app.json').write_text(json.dumps(dict(result='pass')))
        output = self.run_writer()
        item = output['repositories'][0]['reconcile'][0]
        self.assertTrue(item['probe'].startswith('pass:'))
        self.assertEqual(item['action'], 'none')
        self.assertNotIn('app apply', self.events())

    def test_preprobe_failure_keeps_original_evidence_for_retry(self):
        for state in (dict(broken_probe=True), dict(result='unknown')):
            with self.subTest(state=state):
                (self.root/'app.json').write_text(json.dumps(state))
                output = self.run_writer(1)
                item = output['repositories'][0]['reconcile'][0]
                self.assertEqual(item['probe'], 'fail: original evidence')
                self.assertTrue(item['action'].startswith('failed: pre-write'))
                self.data = output
                (self.root/'app.json').write_text('{}')
                output = self.run_writer()
                self.assertTrue(output['repositories'][0]['reconcile'][0]['action'].startswith('applied:'))
                self.data['repositories'][0]['reconcile'][0].update(probe='fail: original evidence', action='pending')

    def test_interrupt_kills_entire_write_group_and_saves_failure(self):
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            with self.subTest(signal=signum):
                (self.root/'app.json').write_text(json.dumps(dict(sleep='apply', spawn_child=True)))
                child_pid = self.root/'app-child-pid'
                child_pid.unlink(missing_ok=True)
                self.save()
                output = self.root/'output.json'
                process = subprocess.Popen([str(ASSETS/'reconcile-apply.sh'), '--input', str(self.root/'input.json'),
                    '--decisions', str(self.root/'decisions.json'), '--parent-run', str(self.root/'parent.json'),
                    '--run-id', 'fleet-9', '--output', str(output), '--timeout', '20'],
                    cwd=self.root, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    deadline = time.monotonic() + 20
                    while not child_pid.exists() and time.monotonic() < deadline and process.poll() is None:
                        time.sleep(0.05)
                    self.assertTrue(child_pid.exists(), 'write did not start')
                    process.send_signal(signum)
                    _, stderr = process.communicate(timeout=10)
                    self.assertEqual(process.returncode, 1, stderr)
                    self.assertIn(signal.Signals(signum).name,
                                  json.loads(output.read_text())['repositories'][0]['reconcile'][0]['action'])
                    time.sleep(3.5)
                    self.assertFalse((self.root/'app-child-finished').exists())
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.communicate()

    def test_interrupt_preserves_completed_and_untouched_rows(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        entries = [dict(id=name, label=name, **{'class': cls}, write_task=task) for name, cls, task in (
            ('first', 'agent-apply-with-fleet-approval', 'task setup:github'),
            ('second', 'agent-apply-with-fleet-approval', 'task setup:ruleset'),
            ('later', 'agent-apply', 'task setup:github'))]
        self.add_repo('app2', entries=entries)
        (self.root/'app2.json').write_text(json.dumps(dict(first_only=True, sleep='second-apply')))
        self.save()
        output = self.root/'output.json'
        process = subprocess.Popen([str(ASSETS/'reconcile-apply.sh'), '--input', str(self.root/'input.json'),
            '--decisions', str(self.root/'decisions.json'), '--parent-run', str(self.root/'parent.json'),
            '--run-id', 'fleet-9', '--output', str(output), '--timeout', '20'],
            cwd=self.root, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 20
            while self.events().count('app2 apply') < 2 and time.monotonic() < deadline and process.poll() is None:
                time.sleep(0.05)
            self.assertEqual(self.events().count('app2 apply'), 2)
            process.send_signal(signal.SIGTERM)
            _, stderr = process.communicate(timeout=10)
            self.assertEqual(process.returncode, 1, stderr)
            rows = json.loads(output.read_text())['repositories'][0]['reconcile']
            self.assertTrue(rows[0]['action'].startswith('applied:'), rows)
            self.assertIn('"decision_id":"RECONCILE-9"', rows[0]['action'])
            self.assertTrue(rows[1]['action'].startswith('failed:'), rows)
            self.assertIn('SIGTERM', rows[1]['action'])
            self.assertIn('"decision_id":"RECONCILE-9"', rows[1]['action'])
            self.assertEqual(rows[2]['action'], 'pending')
            self.assertFalse(any(row['item'] == 'audit:github:status' and row['action'] == 'applied' for row in rows))
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    def test_interrupt_each_phase_preserves_snapshot_and_stops_children(self):
        for signum in (signal.SIGINT, signal.SIGHUP):
            for phase in ('pre-probe', 'write', 'post-probe', 'audit', 'pending-status', 'report'):
                selected = os.environ.get('RECONCILE_SIGNAL_CASE')
                if selected and selected != f'{signal.Signals(signum).name}:{phase}':
                    continue
                with self.subTest(signal=signum, phase=phase):
                    case = ReconcileApply()
                    case.setUp()
                    try:
                        rows = case.data['repositories'][0]['reconcile']
                        rows.insert(0, dict(item='finished', probe='pass: done', action='applied: earlier',
                                            **{'class': 'observation'}))
                        rows.append(dict(item='later', probe='unknown: waiting', action='pending',
                                         **{'class': 'observation'}))
                        if phase == 'pending-status':
                            rows[1]['probe'] = 'pass: already done'
                        (case.root/'app.json').write_text(json.dumps(dict(signal_phase=phase)))
                        if phase == 'report':
                            (case.root/'pause-report').touch()
                        case.save()
                        output = case.root/'output.json'
                        process = subprocess.Popen([str(ASSETS/'reconcile-apply.sh'), '--input', str(case.root/'input.json'),
                            '--decisions', str(case.root/'decisions.json'), '--parent-run', str(case.root/'parent.json'),
                            '--run-id', 'fleet-9', '--output', str(output), '--timeout', '30'], cwd=case.root,
                            env=case.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                        try:
                            started = case.root/'signal-child-started'
                            deadline = time.monotonic() + 30
                            while not started.exists() and time.monotonic() < deadline and process.poll() is None:
                                time.sleep(0.05)
                            self.assertTrue(started.exists(), f'{phase} did not start')
                            process.send_signal(signum)
                            _, stderr = process.communicate(timeout=10)
                            self.assertEqual(process.returncode, 1, stderr)
                            saved = json.loads(output.read_text())['repositories'][0]['reconcile']
                            self.assertEqual(saved[0]['action'], 'applied: earlier')
                            self.assertEqual(saved[2]['action'], 'pending')
                            self.assertNotIn('Traceback', stderr)
                            statuses = [row for row in saved if row['item'] == 'audit:github:status']
                            self.assertEqual(len(statuses), 1, saved)
                            status = statuses[0]
                            if phase in ('pre-probe', 'write', 'post-probe'):
                                self.assertTrue(saved[1]['action'].startswith('failed:'), saved)
                                self.assertEqual(status['action'], 'pending')
                            elif phase in ('audit', 'pending-status'):
                                self.assertTrue(status['action'].startswith('failed:'), saved)
                                if phase == 'audit':
                                    self.assertTrue(saved[1]['action'].startswith('applied:'), saved)
                            else:
                                self.assertEqual(status['action'], 'applied')
                                self.assertTrue(saved[1]['action'].startswith('applied:'), saved)
                                calls = [json.loads(line) for line in (case.root/'gh-calls').read_text().splitlines()]
                                self.assertEqual(sum(call[:2] == ['issue', 'edit'] for call in calls), 2)
                            time.sleep(3.5)
                            self.assertFalse((case.root/'signal-child-finished').exists(), phase)
                        finally:
                            if process.poll() is None:
                                process.kill()
                                process.communicate()
                    finally:
                        case.doCleanups()

    def test_signal_handlers_restore_after_return_and_exception(self):
        source = (ASSETS/'reconcile-apply.sh').read_text().split("<<'PY'\n", 1)[1].rsplit('\nsys.exit(main())', 1)[0]
        argv = sys.argv
        try:
            sys.argv = ['writer', str(ASSETS)]
            scope = {'__name__': 'writer_test'}
            exec(compile(source, 'reconcile-apply', 'exec'), scope)
        finally:
            sys.argv = argv
        signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
        before = {signum: signal.getsignal(signum) for signum in signals}
        for raises in (False, True):
            def fake_run():
                self.assertTrue(all(signal.getsignal(signum) is scope['interrupted'] for signum in signals))
                if raises:
                    raise RuntimeError('fixture')
                return 1
            scope['run'] = fake_run
            if raises:
                with self.assertRaises(RuntimeError):
                    scope['main']()
            else:
                self.assertEqual(scope['main'](), 1)
            self.assertEqual({signum: signal.getsignal(signum) for signum in signals}, before)

    def test_timeout_does_not_wait_for_escaped_pipe_holder(self):
        (self.root/'app.json').write_text(json.dumps(dict(sleep='apply', spawn_child=True, escape=True)))
        start = time.monotonic()
        try:
            output = self.run_writer(1, timeout=2)
            self.assertLess(time.monotonic() - start, 10)
            self.assertIn('timeout', output['repositories'][0]['reconcile'][0]['action'])
        finally:
            pidfile = self.root/'app-child-pid'
            if pidfile.exists():
                try:
                    os.kill(int(pidfile.read_text()), signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def test_timeouts_fail_and_continue(self):
        self.add_repo('second')
        for phase in ('apply', 'audit', 'post-probe', 'status'):
            with self.subTest(phase=phase):
                (self.root/'app.json').write_text(json.dumps(dict(sleep=phase)))
                (self.root/'second.json').write_text('{}')
                before = len(self.events())
                output = self.run_writer(1, timeout=2)
                rows = output['repositories'][0]['reconcile']
                self.assertTrue(any('timeout' in str(row) and 'fail' in str(row) for row in rows), rows)
                self.assertIn('second apply', self.events()[before:])

    def test_parent_taskfile_is_not_used(self):
        checkout = self.root/'app'
        (self.root/'Taskfile.yml').write_text((checkout/'Taskfile.yml').read_text())
        (checkout/'Taskfile.yml').unlink()
        self.git(checkout, 'add', '-u')
        self.git(checkout, 'commit', '-m', 'test: remove taskfile')
        self.targets['demo/app']['head'] = self.git(checkout, 'rev-parse', 'HEAD')
        output = self.run_writer(1)
        self.assertIn('target has no Taskfile', output['repositories'][0]['reconcile'][-1]['probe'])
        self.assertEqual(self.events(), [])
        self.data['repositories'][0]['reconcile'] = []
        output = self.run_writer(1)
        self.assertIn('target has no Taskfile', output['repositories'][0]['reconcile'][-1]['probe'])

    def test_output_inside_checkout_refused_before_creation(self):
        output = self.root/'app'/'snapshot.json'
        self.assertIsNone(self.run_writer(2, output=output))
        self.assertFalse(output.exists())
        self.assertEqual(self.events(), [])

        outside = self.root/'outside-link'
        outside.symlink_to(self.root/'app', target_is_directory=True)
        self.assertIsNone(self.run_writer(2, output=outside/'snapshot.json'))
        self.assertFalse(output.exists())

    def test_snapshot_replacement_semantics(self):
        target = self.root/'target.json'
        target.write_text('old')
        target.chmod(0o664)
        output = self.root/'link.json'
        output.symlink_to(target)
        self.run_writer(output=output)
        self.assertFalse(output.is_symlink())
        self.assertEqual(target.read_text(), 'old')
        self.assertEqual(output.stat().st_mode & 0o777, 0o600)

    def test_output_preflight_refuses_before_any_task(self):
        blocked = self.root/'blocked'
        blocked.mkdir(mode=0o500)
        try:
            for parent in (self.root/'missing', blocked):
                with self.subTest(parent=parent.name):
                    self.assertIsNone(self.run_writer(2, output=parent/'snapshot.json'))
                    self.assertEqual(self.events(), [])
                    self.assertFalse((self.root/'gh-calls').exists())
        finally:
            blocked.chmod(0o700)

    def test_failed_checkpoint_write_preserves_last_valid_snapshot(self):
        previous = self.run_writer()
        snapshot = self.root/'output.json'
        original = snapshot.read_bytes()
        self.assertGreater(len(original), 128)
        self.save()

        def limit_file_size():
            resource.setrlimit(resource.RLIMIT_FSIZE, (128, 128))

        before = set(self.root.iterdir())
        result = subprocess.run([str(ASSETS/'reconcile-apply.sh'),
            '--input', str(self.root/'input.json'), '--decisions', str(self.root/'decisions.json'),
            '--parent-run', str(self.root/'parent.json'), '--run-id', 'fleet-9', '--output', str(snapshot)],
            cwd=self.root, env=self.env, preexec_fn=limit_file_size, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn('File too large', result.stderr)
        self.assertEqual(snapshot.read_bytes(), original)
        self.assertEqual(json.loads(snapshot.read_text()), previous)
        self.assertEqual(set(self.root.iterdir()), before)

    def test_malformed_middle_repository_preserves_snapshots_and_continues(self):
        _, broken = self.add_repo('broken')
        self.add_repo('last')
        originals = {name: (broken/name).read_text() for name in ('checklist-classes.json', '.copier-answers.yml')}
        cases = [('yaml-syntax', '.copier-answers.yml', '_commit: [invalid YAML\n', 'CalledProcessError'),
                 ('catalog-list', 'checklist-classes.json', '[]', 'AttributeError'),
                 ('catalog-entry', 'checklist-classes.json', '{"schema_version":1,"entries":[1]}', 'AttributeError'),
                 ('yaml-list', '.copier-answers.yml', '- v9.0.0\n', 'AttributeError'),
                 ('yaml-scalar', '.copier-answers.yml', 'v9.0.0\n', 'AttributeError')]
        for name, filename, content, error_class in cases:
            with self.subTest(case=name):
                for target in ('app', 'last'):
                    (self.root/(target+'.json')).write_text('{}')
                for path, original in originals.items():
                    (broken/path).write_text(original)
                (broken/filename).write_text(content)
                self.git(broken, 'add', '.')
                self.git(broken, 'commit', '-m', 'test: malformed '+name+' fixture')
                self.targets['demo/broken']['head'] = self.git(broken, 'rev-parse', 'HEAD')
                for path in ('snapshots', 'output.json'):
                    (self.root/path).unlink(missing_ok=True)
                before = len(self.events())
                output = self.run_writer(1)
                rows = output['repositories']
                self.assertTrue(rows[0]['reconcile'][0]['action'].startswith('applied:'))
                failure = rows[1]['reconcile'][0]['action']
                self.assertTrue(failure.startswith(f'failed: {error_class}: '), failure)
                if error_class == 'AttributeError':
                    self.assertIn("has no attribute 'get'", failure)
                self.assertTrue(rows[2]['reconcile'][0]['action'].startswith('applied:'))
                self.assertEqual(self.events()[before:], ['app audit', 'app apply', 'app audit', 'app audit',
                                                         'last audit', 'last apply', 'last audit', 'last audit'])
                snapshots = [json.loads(line) for line in (self.root/'snapshots').read_text().splitlines()]
                self.assertEqual([item['repository'] for item in snapshots], ['demo/broken', 'demo/last'])
                self.assertTrue(snapshots[0]['data']['repositories'][0]['reconcile'][0]['action'].startswith('applied:'))
                self.assertEqual(snapshots[1]['data']['repositories'][1]['reconcile'][0]['action'], failure)
                issues = json.loads((self.root/'issues.json').read_text())
                self.assertIn(f'failed: {error_class}:', issues['demo/broken#2']['body'])
                self.assertIn('demo/broken', issues['demo/fleet#1']['body'])

    def test_empty_reconcile_release_failure_is_recorded_and_cleared_on_retry(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        checkouts = []
        for mode in ('empty', 'absent'):
            row, checkout = self.add_repo(mode)
            if mode == 'empty':
                row['reconcile'] = []
            else:
                del row['reconcile']
            (checkout/'dirty').touch()
            checkouts.append(checkout)
        output = self.run_writer()
        self.assertEqual(self.events(), [])
        for row in output['repositories']:
            self.assertEqual(row['reconcile'], [])
            self.assertEqual(row['reconcile_reason'], 'pending: default branch checkout is dirty')
            issue = json.loads((self.root/'issues.json').read_text())[row['repository']+'#2']
            self.assertIn(row['reconcile_reason'], issue['body'])
        for checkout in checkouts:
            (checkout/'dirty').unlink()
        self.data = output
        output = self.run_writer()
        for row in output['repositories']:
            self.assertNotIn('reconcile_reason', row)

    def test_release_proof_refusals_and_other_repositories_progress(self):
        for mode in ('wrong-release', 'dirty', 'stale-default', 'pr-open'):
            with self.subTest(mode=mode):
                name = mode
                row, checkout = self.add_repo(name, 'merged' if mode == 'pr-open' else 'no-change',
                                              release='v1.0.0' if mode == 'wrong-release' else 'v9.0.0')
                if mode == 'dirty':
                    (checkout/'dirty').touch()
                elif mode == 'stale-default':
                    self.targets['demo/'+name]['head'] = 'a'*40
                elif mode == 'pr-open':
                    self.targets['demo/'+name]['pr_state'] = 'OPEN'
        output = self.run_writer()
        self.assertEqual(self.events(), ['app audit', 'app apply', 'app audit', 'app audit'])
        for row in output['repositories'][1:]:
            self.assertNotIn('reconcile_reason', row)
            self.assertTrue(row['reconcile'][0]['action'].startswith('pending:'), row)

    def test_additional_release_proofs(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        for mode in ('branch', 'graft', 'base', 'ancestry', 'null-pr'):
            row, checkout = self.add_repo(mode, 'merged' if mode in ('base', 'ancestry', 'null-pr') else 'no-change')
            if mode == 'branch':
                self.git(checkout, 'checkout', '-b', 'other')
            elif mode == 'graft':
                (checkout/'.git/info/grafts').write_text('')
            elif mode == 'base':
                self.targets['demo/'+mode]['base'] = 'other'
            elif mode == 'ancestry':
                self.targets['demo/'+mode]['merge'] = 'a'*40
            else:
                row['pr'] = None
        output = self.run_writer()
        for row in output['repositories']:
            self.assertTrue(row['reconcile'][0]['action'].startswith('pending:'), row)
        self.assertFalse(any(event.endswith(' apply') for event in self.events()))

    def test_template_commit_acceptance(self):
        commit = 'a'*40
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        self.add_repo('sha', release=commit)
        self.parent['template_commit'] = commit
        output = self.run_writer()
        self.assertTrue(output['repositories'][0]['reconcile'][0]['action'].startswith('applied:'))

    def test_missing_and_conflicting_approval_refused(self):
        entry = dict(id='RECONCILE-9', scope='release', approved_by='maintainer', approved_on='2026-12-04',
                     ruling=json.dumps(dict(schema_version=1, key='reconcile_classes', answer=self.approved)))
        for entries in ([], [entry, entry | {'id': 'RECONCILE-10'}]):
            with self.subTest(count=len(entries)):
                self.decision_entries = entries
                self.run_writer(2)
                self.assertEqual(self.events(), [])

    def test_plain_task_receives_repository_and_stale_status_is_replaced(self):
        self.env['GH_REPO'] = 'wrong/repository'
        snapshot = self.run_writer()
        self.assertEqual(json.loads((self.root/'app-write.json').read_text())['gh_repo'], 'demo/app')
        self.assertEqual(json.loads((self.root/'app-probe-env.json').read_text())['gh_repo'], 'demo/app')
        self.data = snapshot
        output = self.run_writer()
        statuses = [row for row in output['repositories'][0]['reconcile'] if row['item'] == 'audit:github:status']
        self.assertEqual(len(statuses), 1)
        self.assertEqual(statuses[0]['action'], 'applied')

    def test_passing_unwritable_rows_are_not_refusals(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        for name, cls in [('human', 'human-only'), ('unapproved', 'agent-apply-with-fleet-approval')]:
            row, _ = self.add_repo(name, entries=[dict(id='settings', label='Settings', **{'class': cls}, write_task='task setup:github')])
            row['reconcile'][0]['probe'] = 'pass: already correct'
        self.approved = ['agent-apply']
        output = self.run_writer()
        for row in output['repositories']:
            self.assertEqual(row['reconcile'][0]['action'], 'none')
        self.assertFalse(any(event.endswith(' apply') for event in self.events()))

    def test_resume_preserves_applied_action_when_approval_narrows(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        self.add_repo('resume', entries=[dict(id='settings', label='Settings',
                      **{'class': 'agent-apply-with-fleet-approval'}, write_task='task setup:ruleset')])
        snapshot = self.run_writer()
        applied = snapshot['repositories'][0]['reconcile'][0]['action']
        self.assertTrue(applied.startswith('applied:'))
        self.data = snapshot
        self.approved = ['agent-apply']
        output = self.run_writer()
        self.assertEqual(output['repositories'][0]['reconcile'][0]['action'], applied)

    def test_resume_keeps_approval_evidence_when_action_changes(self):
        for name, probe, approved, prefix in (
            ('passing', 'pass: now healthy', True, 'none'),
            ('unavailable', 'unknown: no probe', True, 'refused:'),
            ('drift', 'fail: drift', False, 'refused:'),
        ):
            with self.subTest(name=name):
                self.data['repositories'] = []
                self.parent['checkouts'] = {}
                self.add_repo(name, entries=[dict(id='rules', label='Rules',
                    **{'class': 'agent-apply-with-fleet-approval'}, write_task='task setup:ruleset')])
                self.approved = ['agent-apply-with-fleet-approval']
                if name != 'drift':
                    (self.root/(name+'.json')).write_text(json.dumps(dict(write_exit=1)))
                self.data = self.run_writer(0 if name == 'drift' else 1)
                row = self.data['repositories'][0]['reconcile'][0]
                evidence = '; approval: ' + row['action'].partition('; approval: ')[2]
                self.assertIn('"decision_id":"RECONCILE-9"', evidence)
                row['probe'] = probe
                if name == 'unavailable':
                    row['action'] = 'failed: task setup:ruleset; re-probe unavailable' + evidence
                self.approved = ['agent-apply-with-fleet-approval'] if approved else ['agent-apply']
                result = self.run_writer()['repositories'][0]['reconcile'][0]['action']
                self.assertTrue(result.startswith(prefix), result)
                self.assertIn(evidence, result)

    def test_resume_deduplicates_multiple_approval_records(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        self.add_repo('repeat', entries=[dict(id='rules', label='Rules',
            **{'class': 'agent-apply-with-fleet-approval'}, write_task='task setup:ruleset')])
        self.data = self.run_writer()
        row = self.data['repositories'][0]['reconcile'][0]
        current = row['action'].split('; approval: ')[1]
        older = '{"decision_id":"older"}'
        row['action'] += '; approval: ' + older
        actions = []
        for _ in range(3):
            row['probe'] = 'fail: drift'
            (self.root/'repeat.json').write_text('{}')
            self.data = self.run_writer()
            row = self.data['repositories'][0]['reconcile'][0]
            actions.append(row['action'])
            self.assertEqual(row['action'].split('; approval: ')[1:], [current, older])
        self.assertEqual(actions[0], actions[2])

    def test_resume_keeps_approval_evidence_on_pending_release_proof(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        _, checkout = self.add_repo('pending', entries=[dict(id='rules', label='Rules',
            **{'class': 'agent-apply-with-fleet-approval'}, write_task='task setup:ruleset')])
        (self.root/'pending.json').write_text(json.dumps(dict(write_exit=1)))
        self.data = self.run_writer(1)
        evidence = self.data['repositories'][0]['reconcile'][0]['action'].partition('; approval: ')[2]
        self.assertIn('"decision_id":"RECONCILE-9"', evidence)
        (checkout/'dirty').touch()
        action = self.run_writer()['repositories'][0]['reconcile'][0]['action']
        self.assertTrue(action.startswith('pending:'), action)
        self.assertIn('; approval: ' + evidence, action)

    def test_resume_keeps_approval_evidence_on_unexpected_catalog_failure(self):
        self.data['repositories'] = []
        self.parent['checkouts'] = {}
        _, checkout = self.add_repo('badcatalog', entries=[dict(id='rules', label='Rules',
            **{'class': 'agent-apply-with-fleet-approval'}, write_task='task setup:ruleset')])
        self.data = self.run_writer()
        row = self.data['repositories'][0]
        evidence = row['reconcile'][0]['action'].partition('; approval: ')[2]
        self.assertIn('"decision_id":"RECONCILE-9"', evidence)
        (checkout/'checklist-classes.json').write_text(json.dumps(dict(schema_version=1, entries=['invalid'])))
        self.git(checkout, 'add', 'checklist-classes.json')
        self.git(checkout, 'commit', '-m', 'test: invalid catalog')
        self.targets['demo/badcatalog']['head'] = self.git(checkout, 'rev-parse', 'HEAD')
        row['head'] = self.targets['demo/badcatalog']['head']
        action = self.run_writer(1)['repositories'][0]['reconcile'][0]['action']
        self.assertTrue(action.startswith("failed: AttributeError:"), action)
        self.assertIn('; approval: ' + evidence, action)

    def test_no_change_with_merged_pr_is_accepted(self):
        self.data['repositories'][0]['pr'] = 3
        output = self.run_writer()
        self.assertTrue(output['repositories'][0]['reconcile'][0]['action'].startswith('applied:'))
        calls = [json.loads(line) for line in (self.root/'gh-calls').read_text().splitlines()]
        self.assertTrue(any(call[:3] == ['pr', 'view', '3'] for call in calls))


unittest.main()
PY
