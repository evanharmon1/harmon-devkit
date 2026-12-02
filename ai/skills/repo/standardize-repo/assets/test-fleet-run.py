#!/usr/bin/env python3
"""Offline fleet builder contracts; fake executables prohibit live GitHub calls."""
import importlib.util
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

sys.dont_write_bytecode = True
ASSETS = Path(__file__).resolve().parent


class FleetRunTest(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location('fleet_run', ASSETS / 'fleet-run.py')
        self.run = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.run)
        self.tmp = tempfile.TemporaryDirectory(prefix='fleet-run-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.inventory = {'repositories': [
            dict(owner='orchard', repo='web', managed=True, runner_routing_audited=False,
                 project_type='web', wave=4, template_commit='old-a', skills_pin='v1'),
            dict(owner='tools', repo='kit', managed=True, runner_routing_audited=False,
                 project_type='general', wave=2, template_commit='old-b', skills_pin='v2'),
            dict(owner='archive', repo='relic', managed=False, runner_routing_audited=False,
                 reason='v2 test relic.'),
            dict(owner='archive', repo='retired', managed=False, runner_routing_audited=False,
                 reason='Deprecated.'),
            dict(owner='routing', repo='only', managed=False, runner_routing_audited=True,
                 reason='Not a managed target.')]
        }
        self.decisions = {'schema_version': 1, 'fleet': [], 'releases': {}}
        self.rows = [dict(repository=f'{r["owner"]}/{r["repo"]}', wave=r['wave'])
                     for r in self.inventory['repositories'] if r['managed']]
        answers = self.run.decisions.question_answers(self.decisions, 'v3', self.rows)
        self.decision_file = self.root / 'decisions.json'
        self.run.decisions.write_answers(self.decision_file, self.decisions, 'v3', answers,
                                         'maintainer', '2026-12-02')
        self.decisions = json.loads(self.decision_file.read_text())
        self.metadata = {}
        for repo in ['fleet/home', 'orchard/web', 'tools/kit']:
            checkout = self.root / repo.replace('/', '-')
            checkout.mkdir()
            self.metadata[repo] = dict(snapshot_ref='a' * 40, checkout=str(checkout), owner_type='personal',
                                       work_type='task', labels=['ai-generated', 'area:tooling',
                                       'layer:integration', 'domain:delivery'],
                                       impact='medium', risk='low', complexity='s')
        for row in self.inventory['repositories']:
            if row['managed']:
                checkout = Path(self.metadata[f"{row['owner']}/{row['repo']}"]['checkout'])
                (checkout / '.copier-answers.yml').write_text(json.dumps({'_commit': row['template_commit']}))
                (checkout / '.skills-sync.yaml').write_text(json.dumps({'source': {'ref': row['skills_pin']}}))
        self.fake_tools()

    def fake_tools(self):
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        fake = self.bin / 'gh'
        fake.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
p=Path(os.environ['FAKE_STORE']); s=json.loads(p.read_text()); a=sys.argv[1:]
with open(os.environ['FAKE_LOG'], 'a') as f: f.write(json.dumps(a)+'\\n')
def value(k): return a[a.index(k)+1]
if a[:2] in (['issue','create'], ['issue','edit']):
 repo=value('--repo'); body=Path(value('--body-file')).read_text(); title=value('--title')
 if a[1]=='create':
  n=s['next']; s['next']+=1; s['creates']+=1
  s['issues'].setdefault(repo,{})[str(n)]=dict(number=n,id=n+1000,body=body,title=title,state='open')
 else:
  n=int(a[2]); s['issues'][repo][str(n)].update(body=body,title=title)
 p.write_text(json.dumps(s)); print('https://github.com/'+repo+'/issues/'+str(n)); sys.exit(0)
method=value('--method'); endpoint=next(x for x in a if x.startswith('repos/'))
parts=endpoint.split('/'); repo='/'.join(parts[1:3]); tail='/'.join(parts[3:]).split('?')[0]
def finish(value):
 p.write_text(json.dumps(s)); print(json.dumps(value)); sys.exit(0)
if tail=='issues' and method=='GET':
 finish([[] if s.get('lag') else list(s['issues'].get(repo, {}).values())])
if tail=='issues' and method=='POST':
 data=json.load(sys.stdin); n=s['next']; s['next']+=1
 issue=dict(number=n,id=n+1000,body=data['body'],title=data['title'],state='open',labels=data.get('labels',[]))
 s['issues'].setdefault(repo,{})[str(n)]=issue; s['creates']+=1; finish(issue)
number=parts[4]; issue=s['issues'][repo][number]
if tail.endswith('/sub_issues'):
 if method=='GET': finish([s.get('links',[])])
 data=json.load(sys.stdin)
 if s.get('link_error'):
  print('HTTP '+str(s['link_error'])+' '+s.get('link_message','linking refused'),file=sys.stderr); sys.exit(1)
 s.setdefault('links',[]).append(dict(id=data['sub_issue_id'])); s['attaches']+=1; finish({})
if tail.endswith('/parent'): finish(None)
if method=='PATCH': issue.update(json.load(sys.stdin)); finish(issue)
finish(issue)
''')
        fake.chmod(0o755)
        git = self.bin / 'git'
        git.write_text("""#!/usr/bin/env python3
import sys
from pathlib import Path
a=sys.argv[1:]
root=Path(a[a.index('-C')+1])
if 'rev-parse' in a: print('a'*40)
elif 'show' in a: print((root / a[-1].split(':',1)[1]).read_text())
else: sys.exit(1)
""")
        git.chmod(0o755)
        self.log = self.root / 'calls.jsonl'
        self.store = self.root / 'store.json'
        self.store.write_text(json.dumps(dict(issues={}, next=10, creates=0, attaches=0)))
        self.skills = self.root / 'skills'
        for skill, names in {'track-work': ['check-issue-metadata.sh', 'verify-issue-receipt.sh'],
                             'triage': ['triage-apply.sh']}.items():
            for name in names:
                path = self.skills / skill / 'assets' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('#!/bin/sh\nprintf "%s\\n" "$0 $*" >> "$FAKE_HELPERS"\nexit "${FAKE_HELPER_EXIT:-0}"\n')
                path.chmod(0o755)
        self.helpers = self.root / 'helpers.log'
        self.env = dict(os.environ, PATH=str(self.bin)+os.pathsep+os.environ['PATH'],
                        FAKE_STORE=str(self.store), FAKE_LOG=str(self.log),
                        FAKE_HELPERS=str(self.helpers))
        self.patch = unittest.mock.patch.dict(os.environ, self.env)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def plan(self):
        return self.run.build_plan(self.inventory, self.decisions, self.metadata, 'fleet/home', 'v3')

    def publish(self):
        return self.run.publish(self.plan(), self.root / 'output', self.skills)

    def state(self, **updates):
        state = json.loads(self.store.read_text())
        state.update(updates)
        self.store.write_text(json.dumps(state))
        return state

    def test_inventory_exclusions(self):
        self.assertEqual([r['repository'] for r in self.run.inventory_rows(self.inventory)],
                         ['tools/kit', 'orchard/web'])

    def test_inventory_duplicates(self):
        self.inventory['repositories'].append(dict(self.inventory['repositories'][0], owner='ORCHARD'))
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            self.run.inventory_rows(self.inventory)

    def test_wave_requires_integer(self):
        self.inventory['repositories'][0]['wave'] = True
        with self.assertRaisesRegex(ValueError, 'wave'):
            self.run.inventory_rows(self.inventory)

    def test_managed_requires_snapshot(self):
        del self.inventory['repositories'][0]['template_commit']
        with self.assertRaisesRegex(ValueError, 'template_commit'):
            self.run.inventory_rows(self.inventory)

    def test_waves_are_inventory_data(self):
        self.assertEqual(self.plan()['waves'], [dict(wave=2, repositories=['tools/kit']),
                                               dict(wave=4, repositories=['orchard/web'])])

    def test_missing_decisions_refused(self):
        self.decisions['releases'] = {}
        with self.assertRaisesRegex(ValueError, 'missing ruling'):
            self.plan()

    def test_scope_filters(self):
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'wave', 'wave': 4}
                entry['ruling'] = json.dumps(payload)
        self.assertEqual([r['repo'] for r in self.plan()['targets']], ['orchard/web'])

    def test_complete_metadata_required(self):
        del self.metadata['orchard/web']['labels']
        with self.assertRaisesRegex(ValueError, 'metadata'):
            self.plan()

    def test_marker_stable(self):
        first = self.plan()
        self.inventory['repositories'].reverse()
        self.assertEqual([first['key'], *[t['key'] for t in first['targets']]],
                         [self.plan()['key'], *[t['key'] for t in self.plan()['targets']]])

    def test_tracking_body_carries_observations(self):
        body = self.run.issue_body(self.plan(), self.plan()['targets'][0], 10)
        self.assertTrue(all(value in body for value in ['v3', 'old-b', 'v2', '## Acceptance criteria',
                             'Fleet target key:', 'fleet-report:fleet/home#10:repository:begin']))

    def test_publish_idempotent(self):
        self.publish()
        self.publish()
        self.assertEqual((self.state()['creates'], self.state()['attaches']), (3, 2))

    def test_lagging_list_creates_no_duplicates(self):
        self.publish()
        self.state(lag=True)
        self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_existing_body_preserved(self):
        self.publish()
        state = self.state()
        state['issues']['tools/kit']['11']['body'] += '\nMaintainer note.\n'
        self.store.write_text(json.dumps(state))
        self.publish()
        self.assertTrue(self.state()['issues']['tools/kit']['11']['body'].endswith('Maintainer note.\n'))

    def test_duplicate_marker_refused(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['99'] = dict(state['issues']['fleet/home']['10'], number=99)
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            self.publish()

    def test_metadata_helpers_precede_create(self):
        self.publish()
        self.assertTrue('check-issue-metadata.sh' in self.helpers.read_text()
                        and 'verify-issue-receipt.sh' in self.helpers.read_text()
                        and 'triage-apply.sh' in self.helpers.read_text())

    def test_failed_preflight_writes_nothing(self):
        os.environ['FAKE_HELPER_EXIT'] = '1'
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            self.publish()
        self.assertEqual(self.state()['creates'], 0)

    def test_link_auth_failure_not_success(self):
        self.state(link_error=403)
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            self.publish()
        self.assertEqual(self.state()['attaches'], 0)

    def test_handoff_uses_existing_orchestrator(self):
        result = self.publish()
        self.assertTrue(result['profile'] == 'standardize-repo' and result['input']['kind'] == 'epic'
                        and result['issues'] == ['tools/kit#11', 'orchard/web#12'])

    def test_inventory_cli(self):
        source = self.root / 'inventory.json'
        source.write_text(json.dumps(self.inventory))
        result = subprocess.run([sys.executable, str(ASSETS / 'fleet-run.py'), 'inventory',
                                 '--inventory', str(source)], capture_output=True, text=True, check=True)
        self.assertEqual(len(json.loads(result.stdout)['repositories']), 2)

    def cli(self, phase):
        source = self.root / 'inventory.json'
        source.write_text(json.dumps(self.inventory))
        metadata = self.root / 'metadata.json'
        metadata.write_text(json.dumps(self.metadata))
        return subprocess.run([sys.executable, str(ASSETS / 'fleet-run.py'), phase,
                               '--inventory', str(source), '--decisions', str(self.decision_file),
                               '--metadata', str(metadata), '--fleet-repo', 'fleet/home',
                               '--release', 'v3', '--output', str(self.root / 'output'),
                               '--skills-root', str(self.skills)], capture_output=True, text=True)

    def test_plan_phase_offline(self):
        result = self.cli('plan')
        self.assertTrue(result.returncode == 0 and not self.log.exists(), result.stderr)

    def test_publish_phase(self):
        self.cli('plan')
        result = self.cli('publish')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_publish_without_reviewed_plan_refused(self):
        result = self.cli('publish')
        self.assertTrue(result.returncode != 0 and not self.log.exists())

    def test_stale_inventory_refused(self):
        path = Path(self.metadata['tools/kit']['checkout']) / '.skills-sync.yaml'
        path.write_text('{"source":{"ref":"v9"}}')
        with self.assertRaisesRegex(ValueError, 'stale inventory'):
            self.plan()

    def test_pending_create_refuses_retry(self):
        output = self.root / 'output'
        output.mkdir()
        (output / 'run-state.json').write_text(json.dumps(dict(key=self.plan()['key'], links=[], issues={
            self.run.identity(self.plan()): dict(repo='fleet/home', pending=True)})))
        with self.assertRaisesRegex(ValueError, 'unresolved create'):
            self.publish()
        self.assertEqual(self.state()['creates'], 0)

    def test_explicit_unsupported_link_fallback(self):
        self.state(link_error=422, link_message='Sub-issues are not supported across organizations')
        result = self.publish()
        self.assertTrue(result['input']['kind'] == 'list' and len(result['unlinked']) == 2
                        and 'Fleet target: https://github.com/tools/kit/issues/11'
                        in self.state()['issues']['fleet/home']['10']['body'])

    def test_pr_shaped_marker_ignored(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['99'] = dict(state['issues']['fleet/home']['10'], number=99,
                                                  pull_request={})
        self.store.write_text(json.dumps(state))
        self.publish()
        self.assertEqual(self.state()['creates'], 3)

    def test_flat_installation_default_helpers(self):
        installed = self.skills / 'standardize-repo' / 'assets'
        installed.mkdir(parents=True)
        for name in ['fleet-run.py', 'fleet-decisions.py', 'fleet-decisions.schema.json']:
            shutil.copyfile(ASSETS / name, installed / name)
        self.cli('plan')
        result = subprocess.run([sys.executable, str(installed / 'fleet-run.py'), 'publish',
                                 '--inventory', str(self.root / 'inventory.json'),
                                 '--decisions', str(self.decision_file),
                                 '--metadata', str(self.root / 'metadata.json'),
                                 '--fleet-repo', 'fleet/home', '--release', 'v3',
                                 '--output', str(self.root / 'output')], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_scoped_resume_does_not_dispatch_other_children(self):
        self.publish()
        for entry in self.decisions['releases']['v3']:
            payload = json.loads(entry['ruling'])
            if payload['key'] == 'scope':
                payload['answer'] = {'kind': 'wave', 'wave': 4}
                entry['ruling'] = json.dumps(payload)
        result = self.publish()
        self.assertTrue(result['input']['kind'] == 'list'
                        and result['issues'] == ['orchard/web#12']
                        and self.state()['creates'] == 3)

    def test_routing(self):
        text = (ASSETS.parent / 'SKILL.md').read_text()
        self.assertTrue('Bare `/standardize-repo`' in text and 'references/fleet-run.md' in text
                        and '/standardize-repo <repo-or-path> audit' in text)


if __name__ == '__main__':
    import unittest.mock
    unittest.main()
