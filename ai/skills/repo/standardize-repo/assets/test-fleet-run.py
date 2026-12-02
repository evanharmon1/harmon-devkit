#!/usr/bin/env python3
"""Offline fleet builder contracts; fake executables prohibit live GitHub calls."""
import importlib.util
import copy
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
        self.metadata['epic'] = copy.deepcopy(self.metadata['fleet/home'])
        self.metadata['epic']['labels'] += ['umbrella']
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
  labels=[a[i+1] for i,x in enumerate(a) if x=='--label']
  s['issues'].setdefault(repo,{})[str(n)]=dict(number=n,id=n+1000,body=body,title=title,state='open',labels=labels)
 else:
  n=int(a[2]); s['issues'][repo][str(n)].update(body=body,title=title)
 p.write_text(json.dumps(s)); print('https://github.com/'+(repo.title() if s.get('canonical_case') else repo)+'/issues/'+str(n)); sys.exit(0)
method=value('--method'); endpoint=next(x for x in a if x.startswith('repos/'))
parts=endpoint.split('/'); repo='/'.join(parts[1:3]); tail='/'.join(parts[3:]).split('?')[0]
def finish(value):
 p.write_text(json.dumps(s)); print(json.dumps(value)); sys.exit(0)
if tail=='issues' and method=='GET':
 rows=[] if s.get('lag') else list(s['issues'].get(repo, {}).values())
 if 'state=all' not in endpoint: rows=[i for i in rows if i['state']=='open']
 finish([rows[:1],rows[1:]] if '--paginate' in a else [rows[:1]])
if tail=='issues' and method=='POST':
 data=json.load(sys.stdin); n=s['next']; s['next']+=1
 issue=dict(number=n,id=n+1000,body=data['body'],title=data['title'],state='open',labels=data.get('labels',[]))
 s['issues'].setdefault(repo,{})[str(n)]=issue; s['creates']+=1; finish(issue)
number=parts[4]; issue=s['issues'][repo][number]
if tail.endswith('/sub_issues'):
 if method=='GET':
  s['link_reads']=s.get('link_reads',0)+1
  if s.get('concurrent_child') and s['link_reads']==2: s.setdefault('links',[]).append(dict(id=9999))
  finish([s.get('links',[])])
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
        helper_script = self.root / 'fake-helper.py'
        helper_script.write_text('''import json, os, sys
from pathlib import Path
name=Path(sys.argv[1]).name; a=sys.argv[2:]
with open(os.environ['FAKE_HELPERS'],'a') as f: f.write(name+' '+json.dumps(a)+'\\n')
if os.environ.get('FAKE_HELPER_EXIT'): sys.exit(int(os.environ['FAKE_HELPER_EXIT']))
if name=='check-issue-metadata.sh':
 labels=[a[i+1] for i,x in enumerate(a) if x in ('--label','--work-type-label')]
 if len(set(labels))!=len(labels):
  print('label is proposed more than once',file=sys.stderr); sys.exit(1)
if name=='triage-apply.sh':
 print('--execute requires TRIAGE_EXECUTE=1',file=sys.stderr); sys.exit(2)
if name=='triage-scan.sh':
 s=json.loads(Path(os.environ['FAKE_STORE']).read_text()); repo=a[a.index('--repo')+1]; rows=[]
 complete=s.get('scan_complete',False); org=repo in s.get('organizations',[])
 for i in s['issues'].get(repo,{}).values():
  if s.get('scan_omit')==i['number']: continue
  cls={k:dict(state='set' if complete or not org else 'unset',value='medium' if k=='impact' else 'low' if k=='risk' else 's') for k in ('impact','risk','complexity')}
  if s.get('scan_unknown'): cls['risk']['state']='unknown'
  cls.update(storage='field' if org else 'label',tier=['economy'] if complete else [],tier_pinned=False)
  rows.append(dict(number=i['number'],labels=i['labels'],axis_state={k:'ok' for k in ('area','layer','domain')},
                   required_missing=['impact','risk','complexity'] if org and not complete else [],
                   classification=cls,native_type_state='set' if org else 'n/a',native_type=s.get('native_type','Task') if org else None,
                   flags=[] if complete else ['tier-missing']))
 print(json.dumps(dict(repo=repo,owner_type='Organization' if org else 'User',open=rows)))
''')
        for skill, names in {'track-work': ['check-issue-metadata.sh', 'verify-issue-receipt.sh'],
                             'triage': ['triage-apply.sh', 'triage-scan.sh']}.items():
            for name in names:
                path = self.skills / skill / 'assets' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f'#!/bin/sh\nexec python3 "{helper_script}" "$0" "$@"\n')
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
        plan = self.plan()
        return self.run.publish(plan, self.root / 'output', self.skills, self.run.digest(plan), self.metadata)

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
                        and 'triage-apply.sh' not in self.helpers.read_text())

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

    def cli(self, phase, approval=True):
        source = self.root / 'inventory.json'
        source.write_text(json.dumps(self.inventory))
        metadata = self.root / 'metadata.json'
        metadata.write_text(json.dumps(self.metadata))
        args = [sys.executable, str(ASSETS / 'fleet-run.py'), phase,
                               '--inventory', str(source), '--decisions', str(self.decision_file),
                               '--metadata', str(metadata), '--fleet-repo', 'fleet/home',
                               '--release', 'v3', '--output', str(self.root / 'output'),
                               '--skills-root', str(self.skills)]
        if phase == 'publish' and approval:
            args += ['--approve-plan', self.run.digest(self.plan())]
        return subprocess.run(args, capture_output=True, text=True)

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
                                 '--output', str(self.root / 'output'),
                                 '--approve-plan', self.run.digest(self.plan())], capture_output=True, text=True)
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

    def test_personal_authoring_no_duplicate_work_type(self):
        plan = self.plan()
        self.run.authored(plan, None, self.run.issue_body(plan), '(fleet): Standardize to v3',
                          self.root, self.skills)

    def test_canonical_case_create_url(self):
        self.state(canonical_case=True)
        self.assertEqual(len(self.publish()['issues']), 2)

    def test_final_child_read_controls_handoff(self):
        self.state(concurrent_child=True)
        self.assertEqual(self.publish()['input']['kind'], 'list')

    def test_home_tracking_is_not_umbrella(self):
        self.inventory['repositories'].append(dict(owner='fleet',repo='home',managed=True,
            runner_routing_audited=False,project_type='general',wave=1,template_commit='old-h',skills_pin='v1'))
        base = {'schema_version':1,'fleet':[],'releases':{}}
        rows = [dict(repository=f"{r['owner']}/{r['repo']}",wave=r['wave'])
                for r in self.inventory['repositories'] if r['managed']]
        answers = self.run.decisions.question_answers(base,'v3',rows)
        self.run.decisions.write_answers(self.decision_file,base,'v3',answers,'maintainer','2026-12-02')
        self.decisions = json.loads(self.decision_file.read_text())
        checkout = Path(self.metadata['fleet/home']['checkout'])
        (checkout / '.copier-answers.yml').write_text('{"_commit":"old-h"}')
        (checkout / '.skills-sync.yaml').write_text('{"source":{"ref":"v1"}}')
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue','create']]
        labels = [[a[i+1] for i,x in enumerate(a) if x=='--label'] for a in creates]
        self.assertTrue('umbrella' in labels[0] and all('umbrella' not in group and 'epic' not in group
                                                     for group in labels[1:]))
        home = next(i for i in self.state()['issues']['fleet/home'].values()
                    if i['title'].startswith('(standardize)'))
        raw = dict(home, html_url=f"https://github.com/fleet/home/issues/{home['number']}",
                   repository_url='https://api.github.com/repos/fleet/home',
                   labels=[dict(name=label) for label in home['labels']])
        candidates = [ASSETS.parents[2]/'universal/orchestrate/assets/slate-input.mjs',
                      ASSETS.parents[1]/'orchestrate/assets/slate-input.mjs',
                      Path.cwd()/'ai/skills/universal/orchestrate/assets/slate-input.mjs']
        resolver = next(path for path in candidates if path.is_file())
        probe = """import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
const {resolveSlateInput}=await import(pathToFileURL(process.argv[2]).href);
const raw=JSON.parse(readFileSync(0,'utf8'));
console.log(JSON.stringify(await resolveSlateInput({repo:'fleet/home',issues:raw.html_url},{gh:async()=>raw})));
"""
        completed = subprocess.run(['node','--input-type=module','-e',probe,'fleet-test-driver',str(resolver)],
                                   input=json.dumps(raw),text=True,capture_output=True,check=True)
        resolved = json.loads(completed.stdout)
        self.assertTrue(resolved['ok'] and len(resolved['candidates']) == 1 and not resolved['excluded'])

    def test_approval_absent_refused(self):
        self.cli('plan')
        result = self.cli('publish',approval=False)
        self.assertTrue(result.returncode != 0 and self.state()['creates'] == 0)

    def test_approval_mismatch_refused(self):
        plan = self.plan()
        with self.assertRaisesRegex(ValueError,'approval'):
            self.run.publish(plan,self.root/'output',self.skills,'wrong-digest')
        self.assertEqual(self.state()['creates'],0)

    def test_listing_uses_all_states_and_pagination(self):
        self.publish()
        listings = [json.loads(line) for line in self.log.read_text().splitlines()
                    if '/issues?state=' in line]
        self.assertTrue(listings and all('state=all' in ' '.join(a) and '--paginate' in a for a in listings))

    def test_create_contains_ai_generated(self):
        self.publish()
        creates = [json.loads(line) for line in self.log.read_text().splitlines()
                   if json.loads(line)[:2] == ['issue','create']]
        self.assertTrue(creates and all('ai-generated' in [a[i+1] for i,x in enumerate(a) if x=='--label']
                                       for a in creates))

    def test_missing_ai_generated_refuses_plan(self):
        self.metadata['tools/kit']['labels'].remove('ai-generated')
        with self.assertRaisesRegex(ValueError,'ai-generated'):
            self.plan()

    def test_reused_issue_release_verified(self):
        self.publish()
        state = self.state()
        state['issues']['fleet/home']['10']['body'] = state['issues']['fleet/home']['10']['body'].replace('Release: v3','Release: v4')
        self.store.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError,'release'):
            self.publish()

    def test_null_observation_names_repository(self):
        checkout = Path(self.metadata['tools/kit']['checkout'])
        for name, value in [('.copier-answers.yml',None),('.skills-sync.yaml',None),
                            ('.skills-sync.yaml',{'source':None})]:
            path = checkout / name
            original = path.read_text()
            path.write_text(json.dumps(value))
            with self.subTest(name=name,value=value), self.assertRaisesRegex(ValueError,'tools/kit'):
                self.plan()
            path.write_text(original)

    def status(self):
        return self.run.classification_status(self.plan(),self.root/'output',self.skills,self.metadata)

    def test_personal_tier_pending_until_status(self):
        result = self.publish()
        self.assertFalse(result['dispatch_ready'])
        self.assertFalse(self.status()['dispatch_ready'])
        self.state(scan_complete=True)
        self.assertTrue(self.status()['dispatch_ready'])

    def test_org_fields_pending_until_status(self):
        self.metadata['orchard/web'].update(owner_type='organization',issue_type='Task')
        self.state(organizations=['orchard/web'])
        self.publish()
        self.assertFalse(self.status()['dispatch_ready'])
        self.state(scan_complete=True)
        self.assertTrue(self.status()['dispatch_ready'])

    def test_status_missing_row_refuses(self):
        self.publish()
        self.state(scan_omit=11)
        with self.assertRaisesRegex(ValueError,'missing.*11|11.*missing'):
            self.status()

    def test_status_unknown_rating_not_ready(self):
        self.publish()
        self.state(scan_complete=True,scan_unknown=True)
        self.assertFalse(self.status()['dispatch_ready'])

    def test_publish_never_calls_triage_or_changes_gate_environment(self):
        before = {k:os.environ.get(k) for k in ['TRIAGE_EXECUTE','TRIAGE_REPO']}
        self.publish()
        self.assertTrue('triage-apply.sh' not in self.helpers.read_text()
                        and before == {k:os.environ.get(k) for k in before})

    def test_commands_are_one_shell_quoted_line_per_repository(self):
        result = self.publish()
        self.assertTrue(len(result['classification_commands']) == 3
                        and all(isinstance(line,str) and '\n' not in line and 'triage -- --execute' in line
                                for line in result['classification_commands']))

    def test_plan_prints_approval_digest(self):
        result = self.cli('plan')
        self.assertEqual(json.loads(result.stdout)['plan_digest'],self.run.digest(self.plan()))

    def test_status_cli_refuses_missing_row(self):
        self.cli('plan')
        self.cli('publish')
        self.state(scan_omit=11)
        result = self.cli('status')
        self.assertTrue(result.returncode != 0 and '11' in result.stderr)

    def test_status_wrong_native_type_pending(self):
        self.metadata['orchard/web'].update(owner_type='organization',issue_type='Task')
        self.state(organizations=['orchard/web'],scan_complete=True,native_type='Bug')
        self.publish()
        self.assertFalse(self.status()['dispatch_ready'])

    def test_approval_for_other_plan_refused(self):
        plan = self.plan()
        old = self.run.digest(plan)
        plan['targets'][0]['metadata']['risk'] = 'high'
        with self.assertRaisesRegex(ValueError,'approval'):
            self.run.publish(plan,self.root/'output',self.skills,old)

    def test_cli_prints_plain_operator_commands(self):
        self.cli('plan')
        result = self.cli('publish')
        commands = [line for line in result.stderr.splitlines() if line.startswith('task ')]
        self.assertEqual(len(commands),3,result.stderr)

    def test_missing_epic_metadata_refused(self):
        del self.metadata['epic']
        with self.assertRaisesRegex(ValueError,'metadata'):
            self.plan()

    def test_tracking_umbrella_metadata_refused(self):
        self.metadata['tools/kit']['labels'].append('umbrella')
        with self.assertRaisesRegex(ValueError,'tracking metadata'):
            self.plan()

    def test_status_other_run_state_refused(self):
        self.publish()
        path = self.root/'output'/'run-state.json'
        state = json.loads(path.read_text()); state['key'] = 'another-run'
        path.write_text(json.dumps(state))
        with self.assertRaisesRegex(ValueError,'another plan'):
            self.status()

    def test_failed_status_invalidates_old_ready_handoff(self):
        self.publish()
        self.state(scan_complete=True)
        self.assertTrue(self.status()['dispatch_ready'])
        self.state(scan_omit=11)
        with self.assertRaisesRegex(ValueError,'missing'):
            self.status()
        handoff = json.loads((self.root/'output'/'handoff.json').read_text())
        self.assertFalse(handoff['dispatch_ready'])

    def test_routing(self):
        text = (ASSETS.parent / 'SKILL.md').read_text()
        self.assertTrue('Bare `/standardize-repo`' in text and 'references/fleet-run.md' in text
                        and '/standardize-repo <repo-or-path> audit' in text)


if __name__ == '__main__':
    import unittest.mock
    unittest.main()
