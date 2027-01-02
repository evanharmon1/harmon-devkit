# Changelog

All notable changes to Harmon DevKit are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Releases are cut manually with `task release:patch|minor|major` (never
automatically on merge).

## [0.90.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.90.0...v0.90.1) (2027-01-02)


### Bug Fixes

* account for advisory charges and clarify integration evidence recovery ([f73ec65](https://github.com/evanharmon1/harmon-devkit/commit/f73ec65ceffbae609139670e9622a472cb9a0dc1))
* account for corrected and settled integration spend ([e60e717](https://github.com/evanharmon1/harmon-devkit/commit/e60e717e97d1f5d46225e3560deb951162d2080d)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* align review dispatch limits with readiness and receipt rules ([356b3d9](https://github.com/evanharmon1/harmon-devkit/commit/356b3d991eff728cfc9e0d4422b937ffd8878beb))
* bind integration overage disclosures to admitted evidence ([f496583](https://github.com/evanharmon1/harmon-devkit/commit/f496583203d5d54726f03fb9e83eb85cd015d228)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* disclose maintainer-authorized rounds past the original cap ([288dcdd](https://github.com/evanharmon1/harmon-devkit/commit/288dcdd009cd420d1278e64fa8fac9e80e637dac)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* disclose verified spend without inferring review completion ([f01966a](https://github.com/evanharmon1/harmon-devkit/commit/f01966adbce5b2cad77c95dd05b21e4fa0cd76d4)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* enforce the Codex finder budget at reservation ([f2f45da](https://github.com/evanharmon1/harmon-devkit/commit/f2f45da86411ac9bb3d4f9ad2280a19cdf334f43)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* honor authorized integration charges at dispatch ([84b5acd](https://github.com/evanharmon1/harmon-devkit/commit/84b5acdad89a8bc5b6c0475490875946bb8bc625)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* keep solo runs open for pending cap decisions ([d994690](https://github.com/evanharmon1/harmon-devkit/commit/d994690ffaf41e9aeb9b7317de4b14609d4500ca)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* **orchestrate:** guard draft and round evidence publication ([bc5eef6](https://github.com/evanharmon1/harmon-devkit/commit/bc5eef6611673259296f5e9e47261f51a9a4fafe))
* **orchestrate:** narrow retro evidence exit guidance ([889b0de](https://github.com/evanharmon1/harmon-devkit/commit/889b0de1af0c20918214456ee0bda71fdde9abdd))
* **orchestrate:** require canonical disclosure and review evidence ([b6c9f12](https://github.com/evanharmon1/harmon-devkit/commit/b6c9f12f9e678c07c3fa5ed480f72f573f305cba))
* **orchestrate:** verify round evidence targets and routes ([2a2829d](https://github.com/evanharmon1/harmon-devkit/commit/2a2829d9a6310acf42043d9ded4fd433966ba435))
* redact cap attribution and verify receipt-only round spend ([af22840](https://github.com/evanharmon1/harmon-devkit/commit/af228402182560221a10931436e08c5871a79f5e)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* respect independent reviewer budgets at dispatch ([66eec7d](https://github.com/evanharmon1/harmon-devkit/commit/66eec7d3b2ae5a607d3792bc460580b6bc46fd4d)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)
* validate cap disclosure evidence and quote attribution literally ([c94e028](https://github.com/evanharmon1/harmon-devkit/commit/c94e028e4ca9e61f07309997e286815053985f08)), refs [#683](https://github.com/evanharmon1/harmon-devkit/issues/683)

## [0.90.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.89.0...v0.90.0) (2027-01-01)


### Features

* **orchestrate:** lease disjoint ports and sandbox identities to lanes ([4eb0fb3](https://github.com/evanharmon1/harmon-devkit/commit/4eb0fb3cef50e81b1f16f359d20bc35f5bdbeb28))
* **retro:** report escaped defects by stage and finder ([a20c77c](https://github.com/evanharmon1/harmon-devkit/commit/a20c77cd96ffc5b654efe08fbda457db16425fef))
* **review:** preserve validated findings across confidence rounds ([05e6741](https://github.com/evanharmon1/harmon-devkit/commit/05e6741134023fecc502529665f97290776f8817))


### Bug Fixes

* **dev-flow-support:** keep older merge-base pre-PR gates leased ([2fd42b6](https://github.com/evanharmon1/harmon-devkit/commit/2fd42b68da367b64920bff1d50e69b6689e6b9fc))
* **dev-flow:** align lane leases and review evidence across batch entry points ([15bbb6c](https://github.com/evanharmon1/harmon-devkit/commit/15bbb6caa617bcca9f7c163eb690c36c4f5a725a))
* **dev-flow:** check record compatibility and verify peers before admission ([7d7a028](https://github.com/evanharmon1/harmon-devkit/commit/7d7a028f2c7f5badba3f45fa39a81f5a8ba3ce6c))
* **dev-flow:** keep nested gates in the leased process group ([e090471](https://github.com/evanharmon1/harmon-devkit/commit/e0904716206b24c71f1952a30ce4cafd9edead97))
* **dev-flow:** protect occupied slots and bind reviews to the correct clone ([08db922](https://github.com/evanharmon1/harmon-devkit/commit/08db9228a7e3661a06f83f02d4150fdef73b2990))
* **dev-flow:** retain lease locks through launcher loss ([0535e9b](https://github.com/evanharmon1/harmon-devkit/commit/0535e9b9e43d4cf9339580829928a322b8b7344f))
* **dev-flow:** stop leased gate children when the task leader exits ([e85c1b0](https://github.com/evanharmon1/harmon-devkit/commit/e85c1b03519b11823cedbdfefe3ee49f1a1b149a))
* **dev-flow:** stop timed out gates before releasing lane resources ([118545e](https://github.com/evanharmon1/harmon-devkit/commit/118545e738a53d198bbb6628a274703c07cc51f4))
* **orchestrate:** bind each provisioned run to its checkout grant ([8ea4954](https://github.com/evanharmon1/harmon-devkit/commit/8ea49540942383a345322efec458351db8f838fd))
* **orchestrate:** bind lane commands and the owner broker to one checkout ([cf384d4](https://github.com/evanharmon1/harmon-devkit/commit/cf384d4c83e77baf0fdf359afa43eea2aa12977c))
* **orchestrate:** check standalone leased runners before launch ([230b159](https://github.com/evanharmon1/harmon-devkit/commit/230b15916ee3f11ac037245365cb0a8ba8a149aa))
* **orchestrate:** hold lane leases for owner gates and bound dispatch ([f41003f](https://github.com/evanharmon1/harmon-devkit/commit/f41003f9b46c78efadaa640ecfdae186b5daa4ac))
* **orchestrate:** preserve checkout bindings across lane recovery ([617cfff](https://github.com/evanharmon1/harmon-devkit/commit/617cfff79952a351f178aa27c7eeffe06060c5d9))
* **orchestrate:** preserve checkout identity and bound activation retries ([e798172](https://github.com/evanharmon1/harmon-devkit/commit/e7981723bec9aae8946339edd57814e382bc9f64))
* **orchestrate:** preserve the checkout lease on draft reactivation ([079e1b6](https://github.com/evanharmon1/harmon-devkit/commit/079e1b692feb9f96f8fa6910d96ce9b918eecabd))
* **orchestrate:** protect lane rollback and verify solo gate leases ([729d175](https://github.com/evanharmon1/harmon-devkit/commit/729d1751b0b78d0168a23471cb0773a5f4d913d2))
* **orchestrate:** retry bound lane activation and verify replacements ([5dd6db5](https://github.com/evanharmon1/harmon-devkit/commit/5dd6db590e2feff6ad99ac4e5af423f69f1ded2b))
* **orchestrate:** stop leased tasks when their full gate runner exits ([6935b50](https://github.com/evanharmon1/harmon-devkit/commit/6935b5017323d85e1af05df0a3491a3df17b258f))
* **orchestrate:** verify checkout leases before running lane commands ([21fafee](https://github.com/evanharmon1/harmon-devkit/commit/21fafeef4aa3e863c014398bfeb3c450beb3af54))
* **orchestrate:** verify lane identity during rollback and gate selection ([e64e7d4](https://github.com/evanharmon1/harmon-devkit/commit/e64e7d4df93be8cd4021ef0ccfd6d9c4e43f6455))
* **retro:** check escape ownership after authenticating the issue ([223438c](https://github.com/evanharmon1/harmon-devkit/commit/223438c21717e147ecdb89c0c5dc9203ada11d5d))
* **retro:** compare delivery PRs only when both are bound ([895575c](https://github.com/evanharmon1/harmon-devkit/commit/895575c88508834fa6b45a83214e0fc1e23c2b6b))
* **retro:** corroborate escape gaps and isolate discovery failures ([ae1e292](https://github.com/evanharmon1/harmon-devkit/commit/ae1e292698ddb09803e4b5dcc31b0960feb3669a))
* **retro:** detect a missing first comment read in the regression test ([cb7721d](https://github.com/evanharmon1/harmon-devkit/commit/cb7721d974fa8fb2bdc783bfc775a3819e3a19f2))
* **retro:** flag unpublished escape coverage without counting local records ([530f87b](https://github.com/evanharmon1/harmon-devkit/commit/530f87b30e96714e4191614d932321dffa8dd6ea))
* **retro:** preserve uncertainty when escape evidence is unavailable ([97af677](https://github.com/evanharmon1/harmon-devkit/commit/97af677167f75b1f8f22c4f7e99f4c2c7eecaa6d))
* **retro:** reconcile registered escape evidence with observed comments ([9797f37](https://github.com/evanharmon1/harmon-devkit/commit/9797f379ee4d1ef234cd53f314c2e8e5bccf2947))
* **retro:** record escaped defects independently of interventions ([4c38151](https://github.com/evanharmon1/harmon-devkit/commit/4c38151dbfe8c6ccc81aea62ff3702cc13e4e4d8))
* **retro:** resolve escape history independently of live lanes ([cbc8063](https://github.com/evanharmon1/harmon-devkit/commit/cbc80634cf70877f53f158bd2657c9031867ce6d))
* **retro:** scope escape gaps to individual evidence bindings ([d3ab600](https://github.com/evanharmon1/harmon-devkit/commit/d3ab600bbb0c3dc1f2473e474d354ac5ee714646))
* **retro:** validate escape history and reconcile observed destinations ([1b1eb4f](https://github.com/evanharmon1/harmon-devkit/commit/1b1eb4f7985f3e019ab47b9580ccabcc441a431e))
* **retro:** verify escaped defect history before reporting ([ea8e90b](https://github.com/evanharmon1/harmon-devkit/commit/ea8e90bec7302e5a39d700ce9622bb3e950616cb))
* **review:** allow a first envelope on bases without history support ([e247418](https://github.com/evanharmon1/harmon-devkit/commit/e2474184e0ed4091d097787a4ea93b2f0dfa23a2))
* **review:** authenticate prior findings before dispatch and publication ([3a35709](https://github.com/evanharmon1/harmon-devkit/commit/3a35709a02421acedc2099afb520ed25f993f7db))
* **review:** authorize prior history from completed rounds ([09eae00](https://github.com/evanharmon1/harmon-devkit/commit/09eae008fcd17c6df0eb5dc151f2b14e0426eee8))
* **review:** corroborate failure cutoffs and enforce producer tiers ([7ecee27](https://github.com/evanharmon1/harmon-devkit/commit/7ecee279eb3306ac1b14834560a4008a01b45697))
* **review:** document receipt-backed findings in envelope prompts ([b499636](https://github.com/evanharmon1/harmon-devkit/commit/b4996360fb0929ce9559316047f273782f5e02b5))
* **review:** keep the ancestry fixture receipt consistent with its pass ([b839739](https://github.com/evanharmon1/harmon-devkit/commit/b8397394ccec05a6fe2863ba942c2183ede3bbe4))
* **review:** pin envelope prompts and validation to captured schemas ([85326d1](https://github.com/evanharmon1/harmon-devkit/commit/85326d127c265af65666bb731b5c733f006bf2a9))
* **review:** replay transition receipts and verify history recipients ([721b148](https://github.com/evanharmon1/harmon-devkit/commit/721b148d015f74db8ec44391e85ae1eeb3a570c0))
* **review:** verify CLI model tiers and load history checks from the base ([a558b81](https://github.com/evanharmon1/harmon-devkit/commit/a558b81ff0dcd76d9d305a6cb446cd2fb2fdee23))
* **skills:** capture verified escape provenance at fix run startup ([fc25e1d](https://github.com/evanharmon1/harmon-devkit/commit/fc25e1df71f3d934bea29a2120c79cccac8fc86f))
* **worktree:** bind rollback to the checkout and prefix standalone gates ([94cd951](https://github.com/evanharmon1/harmon-devkit/commit/94cd9511db11fd9b7336b44801349b94fd6ccd6c))
* **worktree:** reject redirected teardown and retain saved Git operations ([72108dd](https://github.com/evanharmon1/harmon-devkit/commit/72108dd172645b807af59c8b3d430890afa3af9b))

## [0.89.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.88.0...v0.89.0) (2026-12-31)


### Features

* support custom skill paths, host gate settings and shared review findings ([#2685](https://github.com/evanharmon1/harmon-devkit/issues/2685)) ([e0b7bdf](https://github.com/evanharmon1/harmon-devkit/commit/e0b7bdff2c7b8ecbf1c36ab5b982b7bccc3faae9))


### Bug Fixes

* apply harmon-init v5.31.0 ([#2671](https://github.com/evanharmon1/harmon-devkit/issues/2671)) ([6e621c8](https://github.com/evanharmon1/harmon-devkit/commit/6e621c8cc3e09b11461e207edaa2f6b4908a6a5a))

## [0.88.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.87.0...v0.88.0) (2026-12-29)


### Features

* **ci:** run the skills tests in three jobs side by side ([#2652](https://github.com/evanharmon1/harmon-devkit/issues/2652)) ([539e20b](https://github.com/evanharmon1/harmon-devkit/commit/539e20b3a26e0cb0b4d2651d7fc3ad5f28a030a9))
* **gate-runner:** give a gate as many workers as the cores it was admitted for ([#2662](https://github.com/evanharmon1/harmon-devkit/issues/2662)) ([307e88a](https://github.com/evanharmon1/harmon-devkit/commit/307e88a4d9982c6acdef29297e9dce426fbf0208))
* **gate-runner:** reserve the memory that a gate has really used ([#2658](https://github.com/evanharmon1/harmon-devkit/issues/2658)) ([a0e58bc](https://github.com/evanharmon1/harmon-devkit/commit/a0e58bc37ca5b4e88817b132faa7ee73a4325082))
* **integrate:** accept only declared notices and runs after a promotion ([#2668](https://github.com/evanharmon1/harmon-devkit/issues/2668)) ([6b36aa5](https://github.com/evanharmon1/harmon-devkit/commit/6b36aa5a37809cbe47e09796644c619dcbe41181))
* **integrate:** look up earlier sightings of a CI failure before a re-run ([#2664](https://github.com/evanharmon1/harmon-devkit/issues/2664)) ([7c47554](https://github.com/evanharmon1/harmon-devkit/commit/7c475541340ed72541009712d5726574218b61e1))
* **orchestrate:** let the operator set lanes, issues in flight and agent runs to any numbers ([#2666](https://github.com/evanharmon1/harmon-devkit/issues/2666)) ([b1d516c](https://github.com/evanharmon1/harmon-devkit/commit/b1d516ced20da3200bf97af8113419ec9ab03cea))
* **review:** run the stage and finder runners from the synced skills ([#2661](https://github.com/evanharmon1/harmon-devkit/issues/2661)) ([81637cd](https://github.com/evanharmon1/harmon-devkit/commit/81637cd1a35aca70b864143e99b781e0b48d2da5))
* **round-push:** run the tests that a fix names before the push ([#2651](https://github.com/evanharmon1/harmon-devkit/issues/2651)) ([4713180](https://github.com/evanharmon1/harmon-devkit/commit/47131808e3100d713fa159a3c607d62d0387ec8f))


### Bug Fixes

* **integrate:** start the Codex integrator with the --effort option ([#2663](https://github.com/evanharmon1/harmon-devkit/issues/2663)) ([6fbb122](https://github.com/evanharmon1/harmon-devkit/commit/6fbb1222052cbbef8ca9de6d20eb8fb324d2f3c5))
* **orchestrate:** watch the lanes' panes with the command that resume prints ([#2655](https://github.com/evanharmon1/harmon-devkit/issues/2655)) ([fbe012d](https://github.com/evanharmon1/harmon-devkit/commit/fbe012d57f3af4f4d2f35004118d8d3361dbd9e6)), refs [#2592](https://github.com/evanharmon1/harmon-devkit/issues/2592)
* **standardize-repo:** say that a Claude review runs on a claimed target ([#2657](https://github.com/evanharmon1/harmon-devkit/issues/2657)) ([c872c30](https://github.com/evanharmon1/harmon-devkit/commit/c872c30a47f7eeb9de55be4a362b0a0c247f027f))

## [0.87.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.86.0...v0.87.0) (2026-12-27)


### Features

* **dev-flow-support:** flag edits that can weaken a gate ([#2644](https://github.com/evanharmon1/harmon-devkit/issues/2644)) ([ca4d0b0](https://github.com/evanharmon1/harmon-devkit/commit/ca4d0b05f7806cc2534e858a43f1d64f7bcb296c))
* **devflow-policy:** resolve the batch table and its limits in schema version 3 ([#2610](https://github.com/evanharmon1/harmon-devkit/issues/2610)) ([897ca0a](https://github.com/evanharmon1/harmon-devkit/commit/897ca0afcdf0bde2caec2dc1eb57fd1f91a569fa))
* **devflow-policy:** resolve the gate cadence, cost and reuse tables of schema version 3 ([#2589](https://github.com/evanharmon1/harmon-devkit/issues/2589)) ([d1133b9](https://github.com/evanharmon1/harmon-devkit/commit/d1133b9193fdbd453ec0efe56f2077753ed71e1e))
* **gate-runner:** admit a heavy gate only when the machine has room for it ([#2608](https://github.com/evanharmon1/harmon-devkit/issues/2608)) ([e58ce30](https://github.com/evanharmon1/harmon-devkit/commit/e58ce308262aa2bbf54927dfef6b753390f48075))
* **gate-runner:** start full gates through the runner, within the issue and slate limits ([#2629](https://github.com/evanharmon1/harmon-devkit/issues/2629)) ([d773d36](https://github.com/evanharmon1/harmon-devkit/commit/d773d36c375fa20453000ec59894266a4221a439))
* **orchestrate:** bring back the board's attention cards and watcher health from stated sources ([#2591](https://github.com/evanharmon1/harmon-devkit/issues/2591)) ([fc8550f](https://github.com/evanharmon1/harmon-devkit/commit/fc8550f1ec03e2fde25384ad516d999944526f1d))
* **review:** run CodeRabbit locally over exactly the scope of the round ([#2630](https://github.com/evanharmon1/harmon-devkit/issues/2630)) ([338771f](https://github.com/evanharmon1/harmon-devkit/commit/338771f17e7ecab81a0dbdfe29330701aa30b4dc))


### Bug Fixes

* **dev-flow-support:** check a run's added finders against the registry before an exit ([#2626](https://github.com/evanharmon1/harmon-devkit/issues/2626)) ([1380b06](https://github.com/evanharmon1/harmon-devkit/commit/1380b06e533a37c7578b4dbbd59495d66b314421))
* **dev-flow-support:** keep an issue's derived tier when a rigor is chosen ([#2647](https://github.com/evanharmon1/harmon-devkit/issues/2647)) ([c6cc491](https://github.com/evanharmon1/harmon-devkit/commit/c6cc491f6a21eb627a500f423d415d7454a0a2f7))
* **dev-flow-support:** refuse linked files in a --closure and cover every reader layout ([#2619](https://github.com/evanharmon1/harmon-devkit/issues/2619)) ([e01b10f](https://github.com/evanharmon1/harmon-devkit/commit/e01b10f3a4ab646bfb489894938e4dd6021ec932))
* **dev-flow-support:** settle finding origins for moved submodules and files without a text diff ([#2588](https://github.com/evanharmon1/harmon-devkit/issues/2588)) ([9e68eec](https://github.com/evanharmon1/harmon-devkit/commit/9e68eecb946866f4cc9b1cb91501c53d453b4f0b))
* **devflow-policy:** refuse malformed policy input and keep recorded policies readable ([#2634](https://github.com/evanharmon1/harmon-devkit/issues/2634)) ([a6d07b9](https://github.com/evanharmon1/harmon-devkit/commit/a6d07b9da29cc9c876b5a05dd4d2a37727b17b69))
* **integrate:** hold the handoff check when a PR lacks the run's rendered policy disclosure ([#2621](https://github.com/evanharmon1/harmon-devkit/issues/2621)) ([96e9bf7](https://github.com/evanharmon1/harmon-devkit/commit/96e9bf71c60c41dcb128fbf55654c01554e44677))
* **integrate:** keep a with-push pass going when one reviewer refuses or CI settles late ([#2616](https://github.com/evanharmon1/harmon-devkit/issues/2616)) ([8e975aa](https://github.com/evanharmon1/harmon-devkit/commit/8e975aace015fc1125fa9aa7e9fa1455a53368ba))
* **integrate:** keep declared bot status text out of the readiness fingerprint ([#2632](https://github.com/evanharmon1/harmon-devkit/issues/2632)) ([c37ebff](https://github.com/evanharmon1/harmon-devkit/commit/c37ebff0b721de9949fa67adab79fc3f1981706e))
* **orchestrate:** settle the status board's deferred findings on state, links and text ([#2606](https://github.com/evanharmon1/harmon-devkit/issues/2606)) ([73c7b2d](https://github.com/evanharmon1/harmon-devkit/commit/73c7b2df9607fa955daebadc72792c137ad19ca5))
* **review:** judge a change to the exit engine only with the merge base's own tools ([#2612](https://github.com/evanharmon1/harmon-devkit/issues/2612)) ([434ef8a](https://github.com/evanharmon1/harmon-devkit/commit/434ef8a7d67fd1920751471fbdfaf6a32c9fab6a))
* **review:** refuse a finder pass when the working tree changed while it ran ([#2618](https://github.com/evanharmon1/harmon-devkit/issues/2618)) ([f26f14c](https://github.com/evanharmon1/harmon-devkit/commit/f26f14cf75f8059cf3b692a885b0d4155b2c7293))
* **round-push:** follow the full-gate budget without asking the operator ([#2645](https://github.com/evanharmon1/harmon-devkit/issues/2645)) ([6603e60](https://github.com/evanharmon1/harmon-devkit/commit/6603e60b1344c4811f5c532763f196b7130dfb6c))
* **template:** apply harmon-init v5.27.0 ([#2603](https://github.com/evanharmon1/harmon-devkit/issues/2603)) ([39a9895](https://github.com/evanharmon1/harmon-devkit/commit/39a9895a7e2bc36c937f2cb72e9a5c8d69e208eb))
* **tests:** ask the gate runner's status again while another gate decides ([#2648](https://github.com/evanharmon1/harmon-devkit/issues/2648)) ([af00585](https://github.com/evanharmon1/harmon-devkit/commit/af0058586997e0126388f786999c39dfb90bd6fe))
* **tests:** run the handoff driver's test cases side by side ([#2646](https://github.com/evanharmon1/harmon-devkit/issues/2646)) ([238c2e0](https://github.com/evanharmon1/harmon-devkit/commit/238c2e0b4038124f352e63feae1363a3760e95c0))

## [0.86.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.85.0...v0.86.0) (2026-12-24)


### Features

* **orchestrate:** ask the operator for the session settings when the session starts ([#2573](https://github.com/evanharmon1/harmon-devkit/issues/2573)) ([752b693](https://github.com/evanharmon1/harmon-devkit/commit/752b693db2aec5f3d1ed2a7d1b8ad551bd85718f))
* **orchestrate:** one glyph legend with fourteen new status glyphs and banners for five events ([#2576](https://github.com/evanharmon1/harmon-devkit/issues/2576)) ([745b966](https://github.com/evanharmon1/harmon-devkit/commit/745b966e3ed3e7ea5f97a7fc92c429751cdbc25e))
* **orchestrate:** show a file-overlap preview before the operator picks a lane count ([#2567](https://github.com/evanharmon1/harmon-devkit/issues/2567)) ([d2a99ab](https://github.com/evanharmon1/harmon-devkit/commit/d2a99abea5ce1bbc609eb8490f2901db57af2b87))
* **orchestrate:** state CI, review, findings and cycles in the slate projection and on the board ([#2584](https://github.com/evanharmon1/harmon-devkit/issues/2584)) ([5d173ae](https://github.com/evanharmon1/harmon-devkit/commit/5d173ae2c25d9001cd6016c264211e878c617dcf))
* **review:** run an agent finder on a named harness with its own prompt file ([#2583](https://github.com/evanharmon1/harmon-devkit/issues/2583)) ([54eef80](https://github.com/evanharmon1/harmon-devkit/commit/54eef80c80b68f8c543db2bb4b9d80185d93bceb))


### Bug Fixes

* **dev-flow-support:** keep a live owner's pointer lock when the wall clock steps ([#2566](https://github.com/evanharmon1/harmon-devkit/issues/2566)) ([ddaacb2](https://github.com/evanharmon1/harmon-devkit/commit/ddaacb21ea2a424add914eb54f3f708170e390e3))
* **dev-flow-support:** prove a repeat of a fixed finding through later line shifts ([#2577](https://github.com/evanharmon1/harmon-devkit/issues/2577)) ([7c52ff3](https://github.com/evanharmon1/harmon-devkit/commit/7c52ff3687b5737e6d8cb795fbd29128a9b38d9c))
* **dev-flow-support:** settle a review finding that claims to repeat a challenge finding ([#2585](https://github.com/evanharmon1/harmon-devkit/issues/2585)) ([ce207e9](https://github.com/evanharmon1/harmon-devkit/commit/ce207e9f0d9dbb2700f5fde2a98bdb4ad158f17d))
* **integrate:** prove a promoted pull request's review again on every catch-up ([#2582](https://github.com/evanharmon1/harmon-devkit/issues/2582)) ([3fa25d8](https://github.com/evanharmon1/harmon-devkit/commit/3fa25d8f1d0a177aa2fb19468f160a39ebe450af))
* **review:** end everything a retained-round recovery started and bound the wait for it ([#2569](https://github.com/evanharmon1/harmon-devkit/issues/2569)) ([0db232b](https://github.com/evanharmon1/harmon-devkit/commit/0db232b0e1772d3cb952d184fa80ac57fee1b35c))
* **review:** end the network process of a recovery Git call that reaches its limit ([#2586](https://github.com/evanharmon1/harmon-devkit/issues/2586)) ([80284f8](https://github.com/evanharmon1/harmon-devkit/commit/80284f8418471c340285f73303f5d9db38640625))
* **review:** keep evidence comments registrable when GitHub alters the posted body ([#2570](https://github.com/evanharmon1/harmon-devkit/issues/2570)) ([7326a0b](https://github.com/evanharmon1/harmon-devkit/commit/7326a0be11c132797d00b3122027c17fb3b5194c))
* **review:** publish a round whose finding has no provable line origin ([#2572](https://github.com/evanharmon1/harmon-devkit/issues/2572)) ([e4cb383](https://github.com/evanharmon1/harmon-devkit/commit/e4cb383a0d884e61c06a1a4e9b4c0b7feb0316d7))
* **review:** validate a finder's envelope at the receipt, not in the finder ([#2575](https://github.com/evanharmon1/harmon-devkit/issues/2575)) ([6366a0b](https://github.com/evanharmon1/harmon-devkit/commit/6366a0b3797207bcc354ae4a3cfe734f2f9e1732))
* **track-work:** finish a delivery whose claim was already released ([#2574](https://github.com/evanharmon1/harmon-devkit/issues/2574)) ([f65d76e](https://github.com/evanharmon1/harmon-devkit/commit/f65d76ecb79be161b0cc1a2ff6efda8172e89413))
* **track-work:** release a claim whose recorded label value carries an explanation ([#2571](https://github.com/evanharmon1/harmon-devkit/issues/2571)) ([a34ac2c](https://github.com/evanharmon1/harmon-devkit/commit/a34ac2c7e4fe7847414a40cbf41d4855269772ab))

## [0.85.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.84.0...v0.85.0) (2026-12-22)


### Features

* **dev-flow-support:** enforce human workflow decisions across restarts ([#2554](https://github.com/evanharmon1/harmon-devkit/issues/2554)) ([f980d08](https://github.com/evanharmon1/harmon-devkit/commit/f980d086d9a7cdad6969e98f5582d91d3d183bd4))
* **dev-flow-support:** let an unrecoverable run end as abandoned on a recorded ruling ([#2552](https://github.com/evanharmon1/harmon-devkit/issues/2552)) ([01065ec](https://github.com/evanharmon1/harmon-devkit/commit/01065ec053e6612039cc7739b1195bc7a86ab0b1))
* **kickoff:** share one session preflight with orchestrate and report blockers before any question ([#2559](https://github.com/evanharmon1/harmon-devkit/issues/2559)) ([129954a](https://github.com/evanharmon1/harmon-devkit/commit/129954aded23c41901a165b37f7651a1eb276f9c))
* **retro:** show adjudication overrides in stage reports ([#2562](https://github.com/evanharmon1/harmon-devkit/issues/2562)) ([11c6e11](https://github.com/evanharmon1/harmon-devkit/commit/11c6e119605b144e01444707d9b853f03413795f))
* **review:** recover and publish a retained round from a trusted verifier closure ([#2555](https://github.com/evanharmon1/harmon-devkit/issues/2555)) ([61d0610](https://github.com/evanharmon1/harmon-devkit/commit/61d0610f25d7d2f5e39a5affd946f046465b3db2)), closes [#2549](https://github.com/evanharmon1/harmon-devkit/issues/2549)
* **review:** run configured finders with policy-selected models and effort ([#2548](https://github.com/evanharmon1/harmon-devkit/issues/2548)) ([e49e4a5](https://github.com/evanharmon1/harmon-devkit/commit/e49e4a50554aeb365234859ba51ef2727752aa44))


### Bug Fixes

* **dev-flow-support:** make an abandoned close retry succeed after the ruling file was archived ([#2560](https://github.com/evanharmon1/harmon-devkit/issues/2560)) ([6e61d15](https://github.com/evanharmon1/harmon-devkit/commit/6e61d15071591e788892b6700d747d30ebe95726))
* **devflow-policy:** refuse malformed numbers in the policy parser ([#2564](https://github.com/evanharmon1/harmon-devkit/issues/2564)) ([916bd77](https://github.com/evanharmon1/harmon-devkit/commit/916bd77c95c8c2f2d0da9d1eb6baf4e7b33dd290))
* **review:** bound the remaining Git reads and the exit-engine process in retained-round recovery ([#2558](https://github.com/evanharmon1/harmon-devkit/issues/2558)) ([ad63a37](https://github.com/evanharmon1/harmon-devkit/commit/ad63a374648cac43d92b30b94a04078fc4bc8222))
* **review:** resolve round gate inputs from the merge base ([#2561](https://github.com/evanharmon1/harmon-devkit/issues/2561)) ([3068cc3](https://github.com/evanharmon1/harmon-devkit/commit/3068cc34b9317ab4bb1987137977a4c591266634)), closes [#791](https://github.com/evanharmon1/harmon-devkit/issues/791)

## [0.84.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.83.1...v0.84.0) (2026-12-21)


### Features

* **devflow-policy:** make the full-gate run budget per issue and gate concurrency configurable ([#2546](https://github.com/evanharmon1/harmon-devkit/issues/2546)) ([54d8c02](https://github.com/evanharmon1/harmon-devkit/commit/54d8c026d53caf850b75bc05286889e9b3265be3))

## [0.83.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.83.0...v0.83.1) (2026-12-20)


### Bug Fixes

* **devflow-policy:** remove the end-condition settings from the session-defaults table ([#2533](https://github.com/evanharmon1/harmon-devkit/issues/2533)) ([a0518ec](https://github.com/evanharmon1/harmon-devkit/commit/a0518ecbfb88c94a770cd9027ce540ca3b50651a)), closes [#2524](https://github.com/evanharmon1/harmon-devkit/issues/2524)

## [0.83.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.82.1...v0.83.0) (2026-12-20)


### Features

* **dev-flow-support:** rename the bottom model tier to micro, keeping local as an alias ([#2529](https://github.com/evanharmon1/harmon-devkit/issues/2529)) ([4187176](https://github.com/evanharmon1/harmon-devkit/commit/41871761d8966573b5ec5409e33e885cab7c8153))
* **devflow-policy:** resolve a session-defaults table in the policy reader ([#2523](https://github.com/evanharmon1/harmon-devkit/issues/2523)) ([0834c35](https://github.com/evanharmon1/harmon-devkit/commit/0834c35e2bc6d3b98c54ee25b9c7d65969e3ed86))
* **orchestrate:** render the status board from slate state in one fixed layout with links ([#2530](https://github.com/evanharmon1/harmon-devkit/issues/2530)) ([6d9a03a](https://github.com/evanharmon1/harmon-devkit/commit/6d9a03a6abe5145791980b9666700d9e3d1d6a6c)), closes [#2515](https://github.com/evanharmon1/harmon-devkit/issues/2515)


### Bug Fixes

* **review:** verify provable repeat-of claims and correct unprovable ones ([#2519](https://github.com/evanharmon1/harmon-devkit/issues/2519)) ([9d8dd40](https://github.com/evanharmon1/harmon-devkit/commit/9d8dd409b98a7db9b7983e52ef798afa4b986d93))

## [0.82.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.82.0...v0.82.1) (2026-12-20)


### Bug Fixes

* **implement:** record an implementer whose model the registry does not list ([#2503](https://github.com/evanharmon1/harmon-devkit/issues/2503)) ([2b825db](https://github.com/evanharmon1/harmon-devkit/commit/2b825db655b313820ebfb796d482899d8be44bb2))
* **review:** verify retained original lines against trusted Git history ([#2493](https://github.com/evanharmon1/harmon-devkit/issues/2493)) ([076a3ac](https://github.com/evanharmon1/harmon-devkit/commit/076a3ac08a9534837554e747e6ff9b3f51a214dc))
* **review:** verify unchanged lines shifted by earlier edits ([#2504](https://github.com/evanharmon1/harmon-devkit/issues/2504)) ([31ba2a5](https://github.com/evanharmon1/harmon-devkit/commit/31ba2a58f6f5ab7eab452ef3217a4707aa6ddb2f))

## [0.82.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.81.1...v0.82.0) (2026-12-18)


### Features

* **integrate:** support read-only Codex CLI integrators ([#2483](https://github.com/evanharmon1/harmon-devkit/issues/2483)) ([c89c336](https://github.com/evanharmon1/harmon-devkit/commit/c89c3364f0cecdd246b272d94003ab6e646679ef)), closes [#2482](https://github.com/evanharmon1/harmon-devkit/issues/2482)


### Bug Fixes

* **dev-flow:** recover retained clean reviews after a PR head moves ([#2486](https://github.com/evanharmon1/harmon-devkit/issues/2486)) ([18210df](https://github.com/evanharmon1/harmon-devkit/commit/18210dfd9f9b22e9e3b76ef4dd61fd7b141a1b79)), closes [#1928](https://github.com/evanharmon1/harmon-devkit/issues/1928)
* **devcontainer:** make agent profile fixture modes independent of umask ([#2485](https://github.com/evanharmon1/harmon-devkit/issues/2485)) ([b4aa23e](https://github.com/evanharmon1/harmon-devkit/commit/b4aa23e3f31b7cc7a59dd5308bc5cd547d0726bc))
* **review:** bind evidence to the recorded lane issue ([#2480](https://github.com/evanharmon1/harmon-devkit/issues/2480)) ([81c94bb](https://github.com/evanharmon1/harmon-devkit/commit/81c94bb91af0c3171a850703f40b04e022814f77)), closes [#1405](https://github.com/evanharmon1/harmon-devkit/issues/1405)

## [0.81.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.81.0...v0.81.1) (2026-12-17)


### Bug Fixes

* **integrate:** classify advisory checks consistently before review and handoff ([#2478](https://github.com/evanharmon1/harmon-devkit/issues/2478)) ([5e44bff](https://github.com/evanharmon1/harmon-devkit/commit/5e44bff1e69250b73a1c361c108b85c9f2690dbe))

## [0.81.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.80.1...v0.81.0) (2026-12-17)


### Features

* **agent-registry:** register finders by kind (cli, agent and pr) ([#2470](https://github.com/evanharmon1/harmon-devkit/issues/2470)) ([88e1886](https://github.com/evanharmon1/harmon-devkit/commit/88e1886fa993b10423ae6cec9f93ff28a1e539dd))
* **devflow-policy:** derive rigor from Risk as of the orchestration's start ([#2456](https://github.com/evanharmon1/harmon-devkit/issues/2456)) ([a59e880](https://github.com/evanharmon1/harmon-devkit/commit/a59e8808520be6d9da05804526528ced9547ac2a))
* **devflow-policy:** resolve breadth as finders per round and a lane agent budget ([#2466](https://github.com/evanharmon1/harmon-devkit/issues/2466)) ([f261e89](https://github.com/evanharmon1/harmon-devkit/commit/f261e89ae6595b63fa6f9bf3f8ca4027b2e4f340))
* **devflow-policy:** settle v3 strategy budgets, finder eligibility, fallbacks and merge-base warnings ([#2472](https://github.com/evanharmon1/harmon-devkit/issues/2472)) ([374f73d](https://github.com/evanharmon1/harmon-devkit/commit/374f73d126e98a6ef8788fd673bf14aa6c32bd4d)), closes [#2467](https://github.com/evanharmon1/harmon-devkit/issues/2467)
* **orchestrate:** list open P3s for a lane's files and prune stale lines in groom ([#2450](https://github.com/evanharmon1/harmon-devkit/issues/2450)) ([75a7b82](https://github.com/evanharmon1/harmon-devkit/commit/75a7b823046156d1ebd8bee16f3f9795e2a4fca5))


### Bug Fixes

* **dev-flow:** gate unrecorded deferrals, require filing references, and neutralize rendered closing keywords ([#2455](https://github.com/evanharmon1/harmon-devkit/issues/2455)) ([73c7b9b](https://github.com/evanharmon1/harmon-devkit/commit/73c7b9b83ae4cd039934ccc326a7fc9c45179607))
* **dev-flow:** validate the whole recorded transition graph in the exit reader ([#2462](https://github.com/evanharmon1/harmon-devkit/issues/2462)) ([d1ba7d9](https://github.com/evanharmon1/harmon-devkit/commit/d1ba7d9f121f862a8e109cb3a9dc8e945896fc8c))
* **devflow:** accept min_rounds 0 when challenge and review are both off ([#2476](https://github.com/evanharmon1/harmon-devkit/issues/2476)) ([28f2244](https://github.com/evanharmon1/harmon-devkit/commit/28f22441b990d3dfd1e0a263348efe0663a17584)), closes [#2139](https://github.com/evanharmon1/harmon-devkit/issues/2139)
* **groom:** refuse close-and-prune plans and bind prune approval to the checked revision ([#2453](https://github.com/evanharmon1/harmon-devkit/issues/2453)) ([c24b723](https://github.com/evanharmon1/harmon-devkit/commit/c24b723cb82164b7cbef6b36d1b5cd402eb39109))
* **groom:** refuse prune citations inside submodules ([#2461](https://github.com/evanharmon1/harmon-devkit/issues/2461)) ([6511613](https://github.com/evanharmon1/harmon-devkit/commit/65116133a21fada12e7b991ef75110487e515e7c))
* **run-record:** harden the pointer-lock edge cases and bind upward overrides to a verdict ([#2468](https://github.com/evanharmon1/harmon-devkit/issues/2468)) ([08a11b5](https://github.com/evanharmon1/harmon-devkit/commit/08a11b5af58e99d685dab7b6570faf3cb3de0531))
* **run-record:** refuse an unrecorded remediation re-entry and add an append-only recovery ([#2464](https://github.com/evanharmon1/harmon-devkit/issues/2464)) ([bbf971c](https://github.com/evanharmon1/harmon-devkit/commit/bbf971cfdc7dd5480a8b8d34af3a112c1d1dca4b))
* **track-work:** harden P3 collector creation, discovery and integration routing ([#2459](https://github.com/evanharmon1/harmon-devkit/issues/2459)) ([614374e](https://github.com/evanharmon1/harmon-devkit/commit/614374e324764413420d66fb4cefdd2f02604abb))
* **track-work:** stop merging duplicate P3 collectors and align the collector line grammar ([#2474](https://github.com/evanharmon1/harmon-devkit/issues/2474)) ([a3d1b0e](https://github.com/evanharmon1/harmon-devkit/commit/a3d1b0e77b379c6c1de63d459ad2ab04b844e237))

## [0.80.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.80.0...v0.80.1) (2026-12-14)


### Bug Fixes

* check vendored Python formatting in infrastructure consumers ([#2449](https://github.com/evanharmon1/harmon-devkit/issues/2449)) ([1b74d86](https://github.com/evanharmon1/harmon-devkit/commit/1b74d8630773ce801052f3f6c77c1ad9f616267c))
* **run-record:** close the remaining stage-advance races and model upward overrides ([#2445](https://github.com/evanharmon1/harmon-devkit/issues/2445)) ([b0f720b](https://github.com/evanharmon1/harmon-devkit/commit/b0f720b102509efaafe4d78043b7270923dc8115))

## [0.80.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.79.1...v0.80.0) (2026-12-14)


### Features

* **dev-flow-support:** accept a schema v3 policy in every stage skill ([#2441](https://github.com/evanharmon1/harmon-devkit/issues/2441)) ([4d34339](https://github.com/evanharmon1/harmon-devkit/commit/4d34339d1da3c088073d041524ab2260df33facb))
* **devflow-policy:** define the schema v3 policy file shape with conformance fixtures ([#2383](https://github.com/evanharmon1/harmon-devkit/issues/2383)) ([b353240](https://github.com/evanharmon1/harmon-devkit/commit/b3532409dd4699405531b3bc5b833f91bdc3b6e6))
* **devflow-policy:** read schema v3 and resolve the orchestration and run scopes ([#2434](https://github.com/evanharmon1/harmon-devkit/issues/2434)) ([3917b6b](https://github.com/evanharmon1/harmon-devkit/commit/3917b6b6fe3ca7030b028b7ea7cd7f533eb55594))
* **orchestrate:** dispatch from the ready set instead of numbered waves ([#2427](https://github.com/evanharmon1/harmon-devkit/issues/2427)) ([33b8622](https://github.com/evanharmon1/harmon-devkit/commit/33b8622b95b8ffd121c9abd682ec5c1e0b73327f))
* **plan:** add batches, lane bases and the ready-set inputs to the plan schema ([#2392](https://github.com/evanharmon1/harmon-devkit/issues/2392)) ([cb839a4](https://github.com/evanharmon1/harmon-devkit/commit/cb839a48b876b3fff9ba34715f59bb41ce160d92))
* **repo-audit:** track findings in an evergreen collector ([#2397](https://github.com/evanharmon1/harmon-devkit/issues/2397)) ([8b205e0](https://github.com/evanharmon1/harmon-devkit/commit/8b205e0fe4f770590e88051294e7901085510f31))
* **repo-audit:** verify findings and add specialized audit checks ([#2390](https://github.com/evanharmon1/harmon-devkit/issues/2390)) ([9703f60](https://github.com/evanharmon1/harmon-devkit/commit/9703f60e1573ae44090b834307f7e0e43b9eb9a2))
* **review:** fix confirmed P2 findings before the lane PR merges ([#2431](https://github.com/evanharmon1/harmon-devkit/issues/2431)) ([326bb84](https://github.com/evanharmon1/harmon-devkit/commit/326bb843b15614909ac01baf922837caceae165c))
* **skills:** add repo audit and fix pilot findings ([#2385](https://github.com/evanharmon1/harmon-devkit/issues/2385)) ([8a514d5](https://github.com/evanharmon1/harmon-devkit/commit/8a514d5285857ce8ce0c1f7c30234b4c998dcb52))
* **track-work:** collect P3 findings in one issue per area ([#2439](https://github.com/evanharmon1/harmon-devkit/issues/2439)) ([d115dc5](https://github.com/evanharmon1/harmon-devkit/commit/d115dc5c54475d7536e542a96279b37b4f0bcb9f))


### Bug Fixes

* **devflow-policy:** refuse a non-string spend pointer instead of disabling spend limits ([#2430](https://github.com/evanharmon1/harmon-devkit/issues/2430)) ([f96e200](https://github.com/evanharmon1/harmon-devkit/commit/f96e2002d3a82d82d99533a87e7fe6819b97e6e3))
* **devflow-policy:** refuse malformed registry collections instead of crashing ([#2408](https://github.com/evanharmon1/harmon-devkit/issues/2408)) ([1661a7d](https://github.com/evanharmon1/harmon-devkit/commit/1661a7d4b5c3735e91f1507387f9c004a7aa20c5))
* **devflow-policy:** reject malformed v2 policy input instead of accepting it ([#2407](https://github.com/evanharmon1/harmon-devkit/issues/2407)) ([0ac302a](https://github.com/evanharmon1/harmon-devkit/commit/0ac302a817dfd0e78d8cb687edef76bc9d65a99f))
* **orchestrate:** provision a reactivated lane whose branch is ahead of the plan base ([#2402](https://github.com/evanharmon1/harmon-devkit/issues/2402)) ([fb404d1](https://github.com/evanharmon1/harmon-devkit/commit/fb404d151d137401136242b58c32551efdfee8f6))
* **run-record:** bind stage advance to the read record and active generation ([#2436](https://github.com/evanharmon1/harmon-devkit/issues/2436)) ([2459aa8](https://github.com/evanharmon1/harmon-devkit/commit/2459aa845cdc680799441ebd130637af03259013))
* **scripts:** keep setup-remote liveness correct across wall-clock steps ([#2386](https://github.com/evanharmon1/harmon-devkit/issues/2386)) ([d39cd72](https://github.com/evanharmon1/harmon-devkit/commit/d39cd7246e113ec1a93d4e747c2ae587ab821135))
* **skills:** validate selections and verify artifact identity ([#2400](https://github.com/evanharmon1/harmon-devkit/issues/2400)) ([5c08541](https://github.com/evanharmon1/harmon-devkit/commit/5c08541c1c2d9d3b0a45af6da568d69db5e12d45))
* **tests:** make the post-evidence and readiness tests deterministic under host load ([#2420](https://github.com/evanharmon1/harmon-devkit/issues/2420)) ([893605d](https://github.com/evanharmon1/harmon-devkit/commit/893605de9ba4621042f4229805936a75b158c750))
* validate skills releases against downstream consumer toolchains ([#2444](https://github.com/evanharmon1/harmon-devkit/issues/2444)) ([b2b56ce](https://github.com/evanharmon1/harmon-devkit/commit/b2b56cec05663455f2ad99a1d75d32a25c708812))

## [0.79.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.79.0...v0.79.1) (2026-12-10)


### Bug Fixes

* **dev-flow-support:** let a settled Codex reservation recover end to end ([#2371](https://github.com/evanharmon1/harmon-devkit/issues/2371)) ([e7b5dfa](https://github.com/evanharmon1/harmon-devkit/commit/e7b5dfaef48a937cfbf9d8ecc8df017a8f2d3a95))
* **review:** restore Bash 3.2 evidence publisher parsing ([#2380](https://github.com/evanharmon1/harmon-devkit/issues/2380)) ([0e0116e](https://github.com/evanharmon1/harmon-devkit/commit/0e0116e71be6fbf6edd3e57d2dcdd0e4b2d95d54)), closes [#2079](https://github.com/evanharmon1/harmon-devkit/issues/2079)

## [0.79.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.78.0...v0.79.0) (2026-12-09)


### Features

* **skills:** vendor the official Obsidian agent skills ([#2368](https://github.com/evanharmon1/harmon-devkit/issues/2368)) ([531f39b](https://github.com/evanharmon1/harmon-devkit/commit/531f39b2721297720d0679615516ac24a1000a12))


### Bug Fixes

* **integrate:** close the Codex cycle accounting leftovers ([#2362](https://github.com/evanharmon1/harmon-devkit/issues/2362)) ([f142a63](https://github.com/evanharmon1/harmon-devkit/commit/f142a6353369f58b60ccee7ce433ea2a10315811))
* **integrate:** preserve Bash 3.2 promotion arguments ([#2369](https://github.com/evanharmon1/harmon-devkit/issues/2369)) ([8792df9](https://github.com/evanharmon1/harmon-devkit/commit/8792df941d081a1506f78fddec8a573d88155756)), closes [#2370](https://github.com/evanharmon1/harmon-devkit/issues/2370)
* **standardize-repo:** carry proxy settings into reconcile re-probes and keep approval evidence ([#2363](https://github.com/evanharmon1/harmon-devkit/issues/2363)) ([d3c1f74](https://github.com/evanharmon1/harmon-devkit/commit/d3c1f7408d70f3da8a54c5c9d4697d2b77baad49))
* **standardize-repo:** cover reconcile writer refusals ([#2357](https://github.com/evanharmon1/harmon-devkit/issues/2357)) ([b7a6cb9](https://github.com/evanharmon1/harmon-devkit/commit/b7a6cb9f56c1f5c10755e315c7e5dfa95c04d410))
* **standardize-repo:** record a failed release proof on a repository with no reconcile rows ([#2366](https://github.com/evanharmon1/harmon-devkit/issues/2366)) ([de3d346](https://github.com/evanharmon1/harmon-devkit/commit/de3d346a9a95d7aa9599b0e062d1278e574fff86))

## [0.78.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.77.0...v0.78.0) (2026-12-07)


### Features

* **standardize-repo:** harden fleet-run adoption, host binding and manual-change reconciliation ([#2235](https://github.com/evanharmon1/harmon-devkit/issues/2235)) ([fa6c3cb](https://github.com/evanharmon1/harmon-devkit/commit/fa6c3cbfe10ca4bf9825a4b82ea0585a7f21ba73))
* **standardize-repo:** run release-approved reconcile writes from a parent-owned fleet run ([#2239](https://github.com/evanharmon1/harmon-devkit/issues/2239)) ([1c189a5](https://github.com/evanharmon1/harmon-devkit/commit/1c189a55bfd3b457e502433f6547640f9ca154d1))


### Bug Fixes

* **devcontainer:** preinstall Python tools in user environments ([#2353](https://github.com/evanharmon1/harmon-devkit/issues/2353)) ([bc5a876](https://github.com/evanharmon1/harmon-devkit/commit/bc5a876bb0c0c759944e28f47bce8b121e8416bc))
* **integrate:** bind a replacement Codex reservation to its own trigger comment ([#2348](https://github.com/evanharmon1/harmon-devkit/issues/2348)) ([9fd34e4](https://github.com/evanharmon1/harmon-devkit/commit/9fd34e40bf9c2fb6f8fbda4b83e440c293b2c663))
* **integrate:** document settle-reservation in the integrator recipe and the checker ([#2354](https://github.com/evanharmon1/harmon-devkit/issues/2354)) ([5532917](https://github.com/evanharmon1/harmon-devkit/commit/55329179b339649457fac70813efa7f8d50cbb5d))
* **integrate:** settle a failed-trigger Codex reservation after the head moves ([#2242](https://github.com/evanharmon1/harmon-devkit/issues/2242)) ([96d7767](https://github.com/evanharmon1/harmon-devkit/commit/96d7767402dd1054d68e3a73f32ea2ec03577a99))
* **standardize-repo:** bound the reconcile writer and re-probe before writing ([#2340](https://github.com/evanharmon1/harmon-devkit/issues/2340)) ([ec2c18f](https://github.com/evanharmon1/harmon-devkit/commit/ec2c18ff8067311e87b0179ec7f0b9ee9fe73074))
* **standardize-repo:** couple the answers check to the trusted copier run ([#2341](https://github.com/evanharmon1/harmon-devkit/issues/2341)) ([8722b65](https://github.com/evanharmon1/harmon-devkit/commit/8722b655dc45087f479549f2ea6e89350ec76a78))
* **standardize-repo:** cover the fleet-run host guards and handle an empty GH_HOST consistently ([#2339](https://github.com/evanharmon1/harmon-devkit/issues/2339)) ([7c20925](https://github.com/evanharmon1/harmon-devkit/commit/7c2092595590ada14fec195198e15d6099c639c7))
* **standardize-repo:** forward fleet approval to merge-gate writes with an explicit target ([#2332](https://github.com/evanharmon1/harmon-devkit/issues/2332)) ([4d15797](https://github.com/evanharmon1/harmon-devkit/commit/4d15797d075dca5b22cd683c21f9b3bb97cf04fa))
* **standardize-repo:** print classification steps that resolve in the target checkout ([#2346](https://github.com/evanharmon1/harmon-devkit/issues/2346)) ([5fbfed5](https://github.com/evanharmon1/harmon-devkit/commit/5fbfed5fd73f5a6231471803bb3c85ef5a47cbea))
* **standardize-repo:** validate fleet report markers consistently ([#2343](https://github.com/evanharmon1/harmon-devkit/issues/2343)) ([7679c2b](https://github.com/evanharmon1/harmon-devkit/commit/7679c2b17ee98c2bf3dee056330bdd2a6ee9b768))
* **standardize-repo:** validate reused fleet report markers ([#2254](https://github.com/evanharmon1/harmon-devkit/issues/2254)) ([940f73e](https://github.com/evanharmon1/harmon-devkit/commit/940f73efbb11648aa7c7005d9e482822793a5b28))
* **template:** apply harmon-init v5.22.4 ([#2252](https://github.com/evanharmon1/harmon-devkit/issues/2252)) ([edb32ca](https://github.com/evanharmon1/harmon-devkit/commit/edb32cae6fc43d02a44f3ed35646c2ee4003af38)), closes [#2234](https://github.com/evanharmon1/harmon-devkit/issues/2234)
* update ShellCheck and format shared shell assets ([#2251](https://github.com/evanharmon1/harmon-devkit/issues/2251)) ([b0c16cd](https://github.com/evanharmon1/harmon-devkit/commit/b0c16cd958ada85e6dfd54aa77a36e11b317a5a4))

## [0.77.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.76.0...v0.77.0) (2026-12-04)


### Features

* **dev-flow-support:** replace needs-review with stage:integration ([#2228](https://github.com/evanharmon1/harmon-devkit/issues/2228)) ([f2875b5](https://github.com/evanharmon1/harmon-devkit/commit/f2875b53da38142aef605592d8521b2ea7716404))
* **standardize-repo:** add a read-only status phase to the fleet run ([#2226](https://github.com/evanharmon1/harmon-devkit/issues/2226)) ([573cf1d](https://github.com/evanharmon1/harmon-devkit/commit/573cf1d943bba4f20765e0e54ba8c9b7c2c82d41))
* **standardize-repo:** default the slash command to a fleet run built from the inventory ([#2220](https://github.com/evanharmon1/harmon-devkit/issues/2220)) ([0481c12](https://github.com/evanharmon1/harmon-devkit/commit/0481c12ada47fc73c5aba93330a09cbed9f8e03d))


### Bug Fixes

* **integrate:** harden the Codex cycle accounting edges deferred from [#1783](https://github.com/evanharmon1/harmon-devkit/issues/1783) ([#2217](https://github.com/evanharmon1/harmon-devkit/issues/2217)) ([a62df3f](https://github.com/evanharmon1/harmon-devkit/commit/a62df3f1512c424e3dbb95e838f431c458f05441))
* **tests:** give the genuine-delay status rows slack above their latency claim ([#2225](https://github.com/evanharmon1/harmon-devkit/issues/2225)) ([21fa806](https://github.com/evanharmon1/harmon-devkit/commit/21fa806828c951149bdc768cdb399760e4d38c0d))
* **tests:** remove wall-clock margins below 3 s from the status suite ([#2213](https://github.com/evanharmon1/harmon-devkit/issues/2213)) ([8cc26fc](https://github.com/evanharmon1/harmon-devkit/commit/8cc26fc45e6a08772aa109d2781ba10eee1b34ef))

## [0.76.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.75.0...v0.76.0) (2026-12-02)


### Features

* **standardize-repo:** apply declared toolchain floors in the guarded update ([#2208](https://github.com/evanharmon1/harmon-devkit/issues/2208)) ([aac3ad0](https://github.com/evanharmon1/harmon-devkit/commit/aac3ad0e3e4215e55468b77e98e4630193dba7ea))

## [0.75.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.74.0...v0.75.0) (2026-12-01)


### Features

* **orchestrate:** refuse an identical retry after a session returned no artifact ([#2198](https://github.com/evanharmon1/harmon-devkit/issues/2198)) ([b1dafcf](https://github.com/evanharmon1/harmon-devkit/commit/b1dafcff0ec578571a94bb51e75c0ce9cc071b56))


### Bug Fixes

* **dev-flow-support:** bound pre-cycle recovery evidence to the applicable integration entry ([#2206](https://github.com/evanharmon1/harmon-devkit/issues/2206)) ([b1e1935](https://github.com/evanharmon1/harmon-devkit/commit/b1e1935d41b542b6d1fa3d08d07a39a197ac5888))
* **implement:** publish the policy disclosure through render-dev-flow in lane PR bodies ([#2204](https://github.com/evanharmon1/harmon-devkit/issues/2204)) ([691d588](https://github.com/evanharmon1/harmon-devkit/commit/691d588a3c498e953f02d7e2679675429631bce8))
* **integrate:** report an inaccessible state lock directory apart from a held lock ([#2202](https://github.com/evanharmon1/harmon-devkit/issues/2202)) ([509f753](https://github.com/evanharmon1/harmon-devkit/commit/509f753aeef213c839fe9212e4ae1b3fac073f03))

## [0.74.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.73.0...v0.74.0) (2026-11-30)


### Features

* **integrate:** advance a rendered handoff through readiness and catch-up to promotion ([#2196](https://github.com/evanharmon1/harmon-devkit/issues/2196)) ([d8036ed](https://github.com/evanharmon1/harmon-devkit/commit/d8036edf55bdce9e6092b701cd96e095d7e64701))
* **orchestrate:** define the Herdr tab, process and worktree lifecycle ([#2194](https://github.com/evanharmon1/harmon-devkit/issues/2194)) ([6732c43](https://github.com/evanharmon1/harmon-devkit/commit/6732c43bf019d5f1e8a47b7790130b1481b8aeb3))
* **standardize-repo:** report a Renovate-health row per repository from a read-only probe ([#2181](https://github.com/evanharmon1/harmon-devkit/issues/2181)) ([2f58569](https://github.com/evanharmon1/harmon-devkit/commit/2f58569a2c5dc134b8177186b722931e166aaad6))
* **standardize-repo:** report a suspected partial merge as its own audit class ([#2187](https://github.com/evanharmon1/harmon-devkit/issues/2187)) ([c8526f8](https://github.com/evanharmon1/harmon-devkit/commit/c8526f8cb51fecc155aa60b4537619cefd151773))


### Bug Fixes

* **dev-flow-support:** discharge a receipted quota-exhausted advisory cycle from the remediation debt guard ([#2191](https://github.com/evanharmon1/harmon-devkit/issues/2191)) ([e616211](https://github.com/evanharmon1/harmon-devkit/commit/e616211f9895abfc6c8fda66d22104ced25d93d3))
* **implement:** write the issue reference on its own line in the PR body ([#2185](https://github.com/evanharmon1/harmon-devkit/issues/2185)) ([97cc973](https://github.com/evanharmon1/harmon-devkit/commit/97cc973a3b7006aefb2103613fdb92fbc4e88b50))
* **integrate:** check draft state, tolerate head lag and clamp the codex-cloud budget in the cycle driver ([#2179](https://github.com/evanharmon1/harmon-devkit/issues/2179)) ([ad626bf](https://github.com/evanharmon1/harmon-devkit/commit/ad626bf791f1e4c1bc7f4761671bffd7de8bb8a7))
* **orchestrate:** classify Copier-conditional validator names in the dependency scan ([#2184](https://github.com/evanharmon1/harmon-devkit/issues/2184)) ([86ab9a9](https://github.com/evanharmon1/harmon-devkit/commit/86ab9a98eb95f4288a0cdda6fd1ff2f6334a0140))
* **orchestrate:** describe the plan-first lock order for capacity checks ([#2177](https://github.com/evanharmon1/harmon-devkit/issues/2177)) ([1655a8a](https://github.com/evanharmon1/harmon-devkit/commit/1655a8a142a7b0b6aba9a5822af54cdc42ae2821))
* **standardize-repo:** describe the fleet collector as one line per repository in SKILL.md ([#2190](https://github.com/evanharmon1/harmon-devkit/issues/2190)) ([ba50236](https://github.com/evanharmon1/harmon-devkit/commit/ba502360995c77ae3d5d743c52cd485c1bb01fa2))

## [0.73.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.72.0...v0.73.0) (2026-11-28)


### Features

* **standardize-repo:** move the guarded update's present and apply steps into the asset ([#2152](https://github.com/evanharmon1/harmon-devkit/issues/2152)) ([c52dee8](https://github.com/evanharmon1/harmon-devkit/commit/c52dee83e794820e8b45f5a066be5af1cb81627c))
* **standardize-repo:** move the guarded update's reconcile, promote and rollback steps into the asset ([#2154](https://github.com/evanharmon1/harmon-devkit/issues/2154)) ([49a720e](https://github.com/evanharmon1/harmon-devkit/commit/49a720ee76c2028acd76cf0e53a929f292c9a506))
* **standardize-repo:** move the guarded update's rehearsal into the asset as a rehearse step ([#2145](https://github.com/evanharmon1/harmon-devkit/issues/2145)) ([ce2545e](https://github.com/evanharmon1/harmon-devkit/commit/ce2545e52eaf0e635fde90cb6ac662b7385907a9))


### Bug Fixes

* **dev-flow-support:** give a clean capped stage its own exit status so it advances instead of stopping ([#2151](https://github.com/evanharmon1/harmon-devkit/issues/2151)) ([1bcd57a](https://github.com/evanharmon1/harmon-devkit/commit/1bcd57a6cb0c9e57174f81902e790187b7515937))
* **dev-flow-support:** keep run-id admission cheap and isolated when one locked slate plan is malformed ([#2155](https://github.com/evanharmon1/harmon-devkit/issues/2155)) ([12fb450](https://github.com/evanharmon1/harmon-devkit/commit/12fb4509ce27429990ed55c883374fbe981ad4ad))
* **dev-flow-support:** let membership --close retire an abandoned slate's memberships without its lock ([#2142](https://github.com/evanharmon1/harmon-devkit/issues/2142)) ([0a588ab](https://github.com/evanharmon1/harmon-devkit/commit/0a588abaf2a75f2e4d10e898e13c300747ddd51b))
* **dev-flow-support:** let replace-unprovisioned replace a lane whose run directory another slate owns ([#2146](https://github.com/evanharmon1/harmon-devkit/issues/2146)) ([66929d3](https://github.com/evanharmon1/harmon-devkit/commit/66929d3ba10c70442ea46eb2fcd17b818e78a317))
* **integrate:** adopt a publish the renderer finished after the handoff driver was killed ([#2153](https://github.com/evanharmon1/harmon-devkit/issues/2153)) ([3cf11d3](https://github.com/evanharmon1/harmon-devkit/commit/3cf11d324fea794ae110d949f7a1a910e4a91deb))
* **integrate:** kill a handoff command's process groups when the driver dies, through a watchdog lifeline ([#2166](https://github.com/evanharmon1/harmon-devkit/issues/2166)) ([0c488d1](https://github.com/evanharmon1/harmon-devkit/commit/0c488d1164048a60e4b9ef31f696f9a5514f882a))
* **integrate:** refuse a catch-up until a settled findings cycle has a clean receipt, so the carry stays admissible ([#2161](https://github.com/evanharmon1/harmon-devkit/issues/2161)) ([ae20833](https://github.com/evanharmon1/harmon-devkit/commit/ae20833ca70bb77469c520da23b0f5ffffa544b9))
* **integrate:** stop a timed-out handoff command's descendants and forward driver signals to them ([#2147](https://github.com/evanharmon1/harmon-devkit/issues/2147)) ([22685df](https://github.com/evanharmon1/harmon-devkit/commit/22685df10fd0d62b31fb956109a5d293cac626a1))
* **standardize-repo:** keep the fleet epic and collector bodies under GitHub's size limit at fleet scale ([#2149](https://github.com/evanharmon1/harmon-devkit/issues/2149)) ([3f1e324](https://github.com/evanharmon1/harmon-devkit/commit/3f1e3242e49e5989884e2e5f6e811803e97b5241))
* **standardize-repo:** render the review scope from the release carrier through one renderer ([#2160](https://github.com/evanharmon1/harmon-devkit/issues/2160)) ([333473b](https://github.com/evanharmon1/harmon-devkit/commit/333473b88404e82db99e0e105da84d9b9addc9e7))

## [0.72.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.71.0...v0.72.0) (2026-11-25)


### Features

* **integrate:** drive the owner handoff from validated receipt to rendered PR body ([#2107](https://github.com/evanharmon1/harmon-devkit/issues/2107)) ([26af05c](https://github.com/evanharmon1/harmon-devkit/commit/26af05c4d447882e6d2c72b7547c0cf473342c0e))
* **orchestrate:** escalate to the maintainer without blocking the slate, and watchdog quiet passes ([#2113](https://github.com/evanharmon1/harmon-devkit/issues/2113)) ([a8b646e](https://github.com/evanharmon1/harmon-devkit/commit/a8b646e2288a4d76e94424142bbba580e869f700))
* **standardize-repo:** move guarded update prepare and discover into an executable asset ([#2138](https://github.com/evanharmon1/harmon-devkit/issues/2138)) ([6210501](https://github.com/evanharmon1/harmon-devkit/commit/6210501a507d1db474e5a4b90cddc8038f16130f))
* **standardize-repo:** probe GitHub-side configuration read-only at the end of every mode ([#2106](https://github.com/evanharmon1/harmon-devkit/issues/2106)) ([60aa644](https://github.com/evanharmon1/harmon-devkit/commit/60aa6441898349d72b0665e4759d2f410159c2bc))
* **standardize-repo:** render the PR review-scope section from one source and refuse branch-local reviewer config ([#2129](https://github.com/evanharmon1/harmon-devkit/issues/2129)) ([4fe4c23](https://github.com/evanharmon1/harmon-devkit/commit/4fe4c23121d9699fedf829a3cda87936022fe28d))


### Bug Fixes

* **agents:** pin the same-turn command-results rule in test-agents.sh and the Codex review guide ([#2134](https://github.com/evanharmon1/harmon-devkit/issues/2134)) ([3ecee7a](https://github.com/evanharmon1/harmon-devkit/commit/3ecee7a49d97d2e1b7082bbb318c184e0c869933))
* **agents:** require subagents to collect every gate result in the same turn ([#2121](https://github.com/evanharmon1/harmon-devkit/issues/2121)) ([da9d96e](https://github.com/evanharmon1/harmon-devkit/commit/da9d96ea4b800d92e4b3a8a0318ea7725eb198cf))
* **dev-flow-support:** close five P2 gaps left by the stage-label projection ([#2104](https://github.com/evanharmon1/harmon-devkit/issues/2104)) ([cc48410](https://github.com/evanharmon1/harmon-devkit/commit/cc48410b309e70497888f96adaac462829ab7d7b))
* **dev-flow-support:** make run-id reservation atomic across solo-init and plan publication ([#2128](https://github.com/evanharmon1/harmon-devkit/issues/2128)) ([1a6427d](https://github.com/evanharmon1/harmon-devkit/commit/1a6427d8dfe717097a840cbf3be160e103cf9bf2))
* **integrate:** bound every external call the handoff driver makes with a timeout ([#2136](https://github.com/evanharmon1/harmon-devkit/issues/2136)) ([821fb23](https://github.com/evanharmon1/harmon-devkit/commit/821fb238359c32d586fc8e26d7369e67beaa8c16))
* **integrate:** treat a receipt-marker-first Codex findings review as a carrier ([#2141](https://github.com/evanharmon1/harmon-devkit/issues/2141)) ([eedf3fc](https://github.com/evanharmon1/harmon-devkit/commit/eedf3fc9fe439e7db29fde52f4a373efc7d85395))
* **orchestrate:** run the whitespace-path pass only over texts that can hold such a reference ([#2137](https://github.com/evanharmon1/harmon-devkit/issues/2137)) ([876efdd](https://github.com/evanharmon1/harmon-devkit/commit/876efdd229b6871b3f5dfd9d4241a6f8aa916698))
* **track-work:** isolate test-track-work.sh from the shared receipts directory ([#2127](https://github.com/evanharmon1/harmon-devkit/issues/2127)) ([a1dd6e5](https://github.com/evanharmon1/harmon-devkit/commit/a1dd6e52376f2dd3a4e2727f16d603a28376d024))
* **track-work:** let fleet-report markers pass the issue authoring check through an exact-grammar carve-out ([#2140](https://github.com/evanharmon1/harmon-devkit/issues/2140)) ([b62e68d](https://github.com/evanharmon1/harmon-devkit/commit/b62e68db7e348f106d796d5fc81976d7d430ef42))

## [0.71.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.70.0...v0.71.0) (2026-11-24)


### Features

* **dev-flow-support:** add stage:* and fixing/verifying labels alongside needs-review ([#2095](https://github.com/evanharmon1/harmon-devkit/issues/2095)) ([4652935](https://github.com/evanharmon1/harmon-devkit/commit/4652935d55097c6a0b6acf049b841d8dfb5c4f5c))
* **dev-flow-support:** chain a converged confidence stage into integration entry with one command ([#2057](https://github.com/evanharmon1/harmon-devkit/issues/2057)) ([f97f534](https://github.com/evanharmon1/harmon-devkit/commit/f97f534f7d5c7941f56c60749f9e45723c310667))
* **integrate:** bound final integrator evidence collection after CI and reviews settle ([#2099](https://github.com/evanharmon1/harmon-devkit/issues/2099)) ([6691ed9](https://github.com/evanharmon1/harmon-devkit/commit/6691ed9da4f780efa83a10f746fa2a0a4d22b6b1))
* **standardize-repo:** report skills pin lag at the end of a single-repo update ([#2091](https://github.com/evanharmon1/harmon-devkit/issues/2091)) ([c9c459b](https://github.com/evanharmon1/harmon-devkit/commit/c9c459b5ca4966b0664bed2a5a80ced91227f2f7))


### Bug Fixes

* **agent-registry:** add Claude Fable 5.2 so implementer records can name it ([#2039](https://github.com/evanharmon1/harmon-devkit/issues/2039)) ([a0074bd](https://github.com/evanharmon1/harmon-devkit/commit/a0074bd3ee1f3fc803ecf9268dff2d8d477bd26c))
* **dev-flow-support:** bound the remaining gh reads in receipt authentication and plan-revise ([#2025](https://github.com/evanharmon1/harmon-devkit/issues/2025)) ([35b982f](https://github.com/evanharmon1/harmon-devkit/commit/35b982ff9593f3f97bbba574e3eebf001159817b))
* **dev-flow-support:** qualify the stage-outcome mapper paragraph and tighten the mapper oracles ([#2027](https://github.com/evanharmon1/harmon-devkit/issues/2027)) ([c825287](https://github.com/evanharmon1/harmon-devkit/commit/c825287254e9212e0abd77cf26f6274bfb715df1))
* **integrate:** make test-integrate-codex and test-inline-record deterministic under host load ([#2092](https://github.com/evanharmon1/harmon-devkit/issues/2092)) ([ecfc094](https://github.com/evanharmon1/harmon-devkit/commit/ecfc09419fbc7b34ea078fa11a3eea99d310c760))
* **orchestrate:** observe owned lanes when herdr lists unrelated unnamed agents ([#2032](https://github.com/evanharmon1/harmon-devkit/issues/2032)) ([b8a5757](https://github.com/evanharmon1/harmon-devkit/commit/b8a5757c44b1b6c71f2243dfb51b7ccf932cd9ba))
* **orchestrate:** reference whitespace-bearing paths in validator dependency scans and waivers ([#2088](https://github.com/evanharmon1/harmon-devkit/issues/2088)) ([918e879](https://github.com/evanharmon1/harmon-devkit/commit/918e8796407cd1ba996d2ba9d5c29834327cc8f2))
* **orchestrate:** remove the broken-pipe race from the first-push-URL mutant ([#2036](https://github.com/evanharmon1/harmon-devkit/issues/2036)) ([c05a5bb](https://github.com/evanharmon1/harmon-devkit/commit/c05a5bb690c1888d9386f5dc6c5232662de50f57)), closes [#2028](https://github.com/evanharmon1/harmon-devkit/issues/2028)
* **orchestrate:** report the one-rung escalation option on a dispatch preflight refusal ([#2061](https://github.com/evanharmon1/harmon-devkit/issues/2061)) ([9488a2c](https://github.com/evanharmon1/harmon-devkit/commit/9488a2c34624664af04b498d58177e8ef6e37ada))
* **retro:** exclude automatic admission captures from human intervention metrics ([#2073](https://github.com/evanharmon1/harmon-devkit/issues/2073)) ([7f33fdb](https://github.com/evanharmon1/harmon-devkit/commit/7f33fdbccf6a638c026d30b066f37364e78f03fb))
* **standardize-repo:** converge update-mode discovery when a gated question has a required validator ([#2060](https://github.com/evanharmon1/harmon-devkit/issues/2060)) ([6eb5442](https://github.com/evanharmon1/harmon-devkit/commit/6eb54427b9e0b8def38b17ba3558267777cadc1c))
* **standardize-repo:** fail closed on unmerged and intent-to-add index entries in diff-template ([#2059](https://github.com/evanharmon1/harmon-devkit/issues/2059)) ([2403a1f](https://github.com/evanharmon1/harmon-devkit/commit/2403a1f3f874599c4127bc75f25f984bf726ffcd))
* **standardize-repo:** harden vendored skills reporting ([#2098](https://github.com/evanharmon1/harmon-devkit/issues/2098)) ([3008746](https://github.com/evanharmon1/harmon-devkit/commit/30087462ed99b1a581286b975e46ed9161dddbc8))
* **standardize-repo:** retain the ruleset audit discovery diagnostic ([#2058](https://github.com/evanharmon1/harmon-devkit/issues/2058)) ([1024e53](https://github.com/evanharmon1/harmon-devkit/commit/1024e53acc3e9efec270630bb1eeb8684501c0b8)), closes [#1859](https://github.com/evanharmon1/harmon-devkit/issues/1859)
* **standardize-repo:** validate every question row and displayed order number ([#2056](https://github.com/evanharmon1/harmon-devkit/issues/2056)) ([c4eb127](https://github.com/evanharmon1/harmon-devkit/commit/c4eb127f1053e2095a450f39eb4ee11e471fabc5)), closes [#1877](https://github.com/evanharmon1/harmon-devkit/issues/1877)
* **tests:** make the dev-flow and tracking test suites pass on macOS ([#2052](https://github.com/evanharmon1/harmon-devkit/issues/2052)) ([f525356](https://github.com/evanharmon1/harmon-devkit/commit/f525356cb64800074fe1700682ecb63536605587))

## [0.70.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.69.0...v0.70.0) (2026-11-18)


### Features

* **agent-registry:** mirror Gemini 4 Carbon and Hydrogen and the antigravity efforts ladder ([#1955](https://github.com/evanharmon1/harmon-devkit/issues/1955)) ([7db9373](https://github.com/evanharmon1/harmon-devkit/commit/7db9373c9c1208dbe98a5920f8703f97d7598919))
* **dev-flow-support:** define the stage outcome and next-action vocabulary ([#1960](https://github.com/evanharmon1/harmon-devkit/issues/1960)) ([61b7dc5](https://github.com/evanharmon1/harmon-devkit/commit/61b7dc5868897c2a408d4afb6ed994d859cbcd0e))
* **dev-flow-support:** map stage primitive exit codes to stage outcomes ([#1982](https://github.com/evanharmon1/harmon-devkit/issues/1982)) ([6ac7997](https://github.com/evanharmon1/harmon-devkit/commit/6ac79979125ea41acd99da0adf94129f9a4cb703))
* **integrate:** fire lifecycle label transitions from the scripts that cause each event ([#2004](https://github.com/evanharmon1/harmon-devkit/issues/2004)) ([bc72415](https://github.com/evanharmon1/harmon-devkit/commit/bc72415ec82ab2d70269a2b8645c0ce983db8034))
* **orchestrate:** refuse a dispatch whose harness, role, effort or result schema is unsupported ([#1993](https://github.com/evanharmon1/harmon-devkit/issues/1993)) ([06de9ac](https://github.com/evanharmon1/harmon-devkit/commit/06de9ac525a72af40f4ea1c001aaf801a3327d3e))
* **track-work:** add one lifecycle label-transition asset writing issue and delivery PRs together ([#1970](https://github.com/evanharmon1/harmon-devkit/issues/1970)) ([26cf761](https://github.com/evanharmon1/harmon-devkit/commit/26cf761a443bba9de4fc99ac1794ee1f0372c60c))
* **track-work:** audit lifecycle labels on slated issues and their delivery PRs ([#1991](https://github.com/evanharmon1/harmon-devkit/issues/1991)) ([b5cee21](https://github.com/evanharmon1/harmon-devkit/commit/b5cee210957ffb9ee0422cdec1309b36b77ab6f1))
* **track-work:** let a slate-owning orchestrator tick an open slate issue after handoff ([#1945](https://github.com/evanharmon1/harmon-devkit/issues/1945)) ([b1a76b7](https://github.com/evanharmon1/harmon-devkit/commit/b1a76b708a8826b1551bae252ed4439e02d25f14))


### Bug Fixes

* **dev-flow-support:** bound review-comment retrieval during pre-cycle receipt authentication ([#1998](https://github.com/evanharmon1/harmon-devkit/issues/1998)) ([63a3040](https://github.com/evanharmon1/harmon-devkit/commit/63a304098dca93936273349435a5958250d7cb98))
* **dev-flow-support:** harden the stage-outcome vocabulary and its fixture corpus ([#1990](https://github.com/evanharmon1/harmon-devkit/issues/1990)) ([eee9f49](https://github.com/evanharmon1/harmon-devkit/commit/eee9f499c68c506a7bc3c3fc8194e38d73c4e43d))
* **dev-flow-support:** keep the claim through integration and bind the draft PR without releasing it ([#1984](https://github.com/evanharmon1/harmon-devkit/issues/1984)) ([9361f1a](https://github.com/evanharmon1/harmon-devkit/commit/9361f1a6b7ed050eb5ce8a656d53180b5118f9e5))
* **integrate:** preserve non-gating reviewer semantics during catch-up ([#1941](https://github.com/evanharmon1/harmon-devkit/issues/1941)) ([afbb45d](https://github.com/evanharmon1/harmon-devkit/commit/afbb45d43ad1c151c3da69373b58f40cc3f74059))
* **orchestrate:** align resume checkpoint writers ([#1956](https://github.com/evanharmon1/harmon-devkit/issues/1956)) ([5cbc9aa](https://github.com/evanharmon1/harmon-devkit/commit/5cbc9aa5138b9fe2c25de9473a58559928f1b92e))
* **orchestrate:** record the firstpushurl mutant's refusal output when the mutation is not caught ([#1967](https://github.com/evanharmon1/harmon-devkit/issues/1967)) ([e6c2547](https://github.com/evanharmon1/harmon-devkit/commit/e6c25478b91fb191f8be1b1f2c689117e9a499f1)), closes [#1959](https://github.com/evanharmon1/harmon-devkit/issues/1959)
* **standardize-repo:** stop verify-applied flagging template-shipped delimiter text as unrendered ([#1981](https://github.com/evanharmon1/harmon-devkit/issues/1981)) ([2f3fc88](https://github.com/evanharmon1/harmon-devkit/commit/2f3fc88e3be379f611b0c814e006a3f27cac8aa9))
* **test:** describe the codex-review stub stream routing correctly in its test comments ([#1978](https://github.com/evanharmon1/harmon-devkit/issues/1978)) ([b660f03](https://github.com/evanharmon1/harmon-devkit/commit/b660f03215915fd1c2b3f98e6f2e65713e0c71c6))
* **tests:** remove the one-second timing margin from the test-status shared auth-deadline case ([#1999](https://github.com/evanharmon1/harmon-devkit/issues/1999)) ([049818e](https://github.com/evanharmon1/harmon-devkit/commit/049818e10e35dd0501c1c4dbad1d14aceb1acbdd)), closes [#1992](https://github.com/evanharmon1/harmon-devkit/issues/1992)
* **track-work:** read claim-record fields only after the record heading in release-claim.sh ([#1957](https://github.com/evanharmon1/harmon-devkit/issues/1957)) ([712abd9](https://github.com/evanharmon1/harmon-devkit/commit/712abd9fe7f078a83f4fce538565046f63caf985))

## [0.69.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.68.0...v0.69.0) (2026-11-11)


### Features

* **claim:** independently challenge issue validity after exploring the code ([#1923](https://github.com/evanharmon1/harmon-devkit/issues/1923)) ([e4cc357](https://github.com/evanharmon1/harmon-devkit/commit/e4cc357d4308c0552adc40d4aabf753c208e7533))
* **orchestrate:** add the autonomy contract for routine orchestrator steps ([#1939](https://github.com/evanharmon1/harmon-devkit/issues/1939)) ([1b8e495](https://github.com/evanharmon1/harmon-devkit/commit/1b8e4959f5dc4ad7819058c07341d2466378dc45))
* **orchestrate:** resume from a compact operational checkpoint ([#1930](https://github.com/evanharmon1/harmon-devkit/issues/1930)) ([fa6cde7](https://github.com/evanharmon1/harmon-devkit/commit/fa6cde7dd4f093e5c30b0bf6e0b6310928e64468))


### Bug Fixes

* **integrate:** accept Greptile's summary comment as its clean current-head verdict ([#1937](https://github.com/evanharmon1/harmon-devkit/issues/1937)) ([5fdbebd](https://github.com/evanharmon1/harmon-devkit/commit/5fdbebddd7455a1d3cd2a062e3c675f70224196a))
* **test:** make the codex-review golden prompt test immune to stub output under parallel verify ([#1933](https://github.com/evanharmon1/harmon-devkit/issues/1933)) ([0b7ea68](https://github.com/evanharmon1/harmon-devkit/commit/0b7ea6825a4607de5cb43be038c5f8a4629d71b3))
* update to harmon-init v5.18.2 ([#1904](https://github.com/evanharmon1/harmon-devkit/issues/1904)) ([447bb3c](https://github.com/evanharmon1/harmon-devkit/commit/447bb3c60c24063251c04cca8890f6febad7c901))

## [0.68.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.67.0...v0.68.0) (2026-11-08)


### Features

* **dev-flow-support:** support remaining slate plan revisions ([#1866](https://github.com/evanharmon1/harmon-devkit/issues/1866)) ([235a438](https://github.com/evanharmon1/harmon-devkit/commit/235a438c854c47f7dafc7519c1ef1981e271c241))
* **orchestrate:** reconstruct slate state after restart ([#1860](https://github.com/evanharmon1/harmon-devkit/issues/1860)) ([4d0b93e](https://github.com/evanharmon1/harmon-devkit/commit/4d0b93e87e837d2a980d33e59da474858b6243db))
* **review:** record observed finder effort ([#1867](https://github.com/evanharmon1/harmon-devkit/issues/1867)) ([5f79860](https://github.com/evanharmon1/harmon-devkit/commit/5f7986044c7117db58efc31ded002fc8d8be6337))
* **standardize-repo:** report live ruleset drift as advisory ([#858](https://github.com/evanharmon1/harmon-devkit/issues/858)) ([#1854](https://github.com/evanharmon1/harmon-devkit/issues/1854)) ([4a45e9e](https://github.com/evanharmon1/harmon-devkit/commit/4a45e9e3a93fc285b940a4c8e51d662f0beefae3))


### Bug Fixes

* **dev-flow:** disclose only receipted effort observations ([#1878](https://github.com/evanharmon1/harmon-devkit/issues/1878)) ([22c5ec2](https://github.com/evanharmon1/harmon-devkit/commit/22c5ec28bcf79671a4cc32e91afbd18db732c800))
* **integrate:** keep remediation diagnostics outside the run lock ([#1864](https://github.com/evanharmon1/harmon-devkit/issues/1864)) ([9801ccb](https://github.com/evanharmon1/harmon-devkit/commit/9801ccb4bfe8349a3583998b824ff6d816725c10))
* **integrate:** preserve findings fixed before the first review cycle ([#1880](https://github.com/evanharmon1/harmon-devkit/issues/1880)) ([1dda18e](https://github.com/evanharmon1/harmon-devkit/commit/1dda18e98b1cfac803ae6c7fc3427c26314d93f5))
* **integrate:** refuse remediation before review receipts ([#1862](https://github.com/evanharmon1/harmon-devkit/issues/1862)) ([d64f8b4](https://github.com/evanharmon1/harmon-devkit/commit/d64f8b43af0cc74ed00e15b0f44d39f0c316933a))
* **orchestrate:** release lane claims at handoff ([#1872](https://github.com/evanharmon1/harmon-devkit/issues/1872)) ([1566442](https://github.com/evanharmon1/harmon-devkit/commit/15664422ae55320c6067eb7685d121f613fb0f56))
* preserve authenticated checker-only integration history ([#1885](https://github.com/evanharmon1/harmon-devkit/issues/1885)) ([c9a5a98](https://github.com/evanharmon1/harmon-devkit/commit/c9a5a987e01ce3bdb4b51ec6d82195be9c926e7d))
* record orchestrator takeover and promotion history ([#1879](https://github.com/evanharmon1/harmon-devkit/issues/1879)) ([32150a1](https://github.com/evanharmon1/harmon-devkit/commit/32150a128b5a7a6b1bd49661424c8aa2a3fb2c45))
* **standardize-repo:** add label provisioning question ([#1849](https://github.com/evanharmon1/harmon-devkit/issues/1849)) ([f185800](https://github.com/evanharmon1/harmon-devkit/commit/f1858004ecddd021f2f821d305ca085344efd15c))
* **standardize-repo:** pin question table to decisions keys ([#1876](https://github.com/evanharmon1/harmon-devkit/issues/1876)) ([397c59c](https://github.com/evanharmon1/harmon-devkit/commit/397c59c9764d9f2487931665cdff18469c22c3ac))
* **standardize-repo:** skip app bundle internals in orphan sweep ([#1852](https://github.com/evanharmon1/harmon-devkit/issues/1852)) ([b798df3](https://github.com/evanharmon1/harmon-devkit/commit/b798df3c4cd8d0c539cf65aa5c145e4228b90ac0))
* **standardize-repo:** validate update identity and paginate rollback snapshot ([#1850](https://github.com/evanharmon1/harmon-devkit/issues/1850)) ([a56aa3e](https://github.com/evanharmon1/harmon-devkit/commit/a56aa3e33ed52a2d610910627222500ec26f4c28))

## [0.67.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.66.0...v0.67.0) (2026-11-04)


### Features

* **integrate:** ship one run-owner command that drives a current-head Codex cycle ([#1803](https://github.com/evanharmon1/harmon-devkit/issues/1803)) ([#1847](https://github.com/evanharmon1/harmon-devkit/issues/1847)) ([27371f7](https://github.com/evanharmon1/harmon-devkit/commit/27371f7292f62d3a0311f62edf722b81ef5c512f))
* **orchestrate:** keep handed-off lanes alive until merge and route their fix rounds back to them ([#1829](https://github.com/evanharmon1/harmon-devkit/issues/1829)) ([f4b3d57](https://github.com/evanharmon1/harmon-devkit/commit/f4b3d575152371e6fc28ee4bdc9084da3c879d34))
* **orchestrate:** support foreign-lane worktrees in review and setup ([#1776](https://github.com/evanharmon1/harmon-devkit/issues/1776)) ([#1828](https://github.com/evanharmon1/harmon-devkit/issues/1828)) ([64025ea](https://github.com/evanharmon1/harmon-devkit/commit/64025ea268017a0e488fea95f55fe77c676c4386))
* **review:** ship one run-owner command that reserves, pushes and reconciles a fix round ([#1804](https://github.com/evanharmon1/harmon-devkit/issues/1804)) ([#1841](https://github.com/evanharmon1/harmon-devkit/issues/1841)) ([7d2d4ff](https://github.com/evanharmon1/harmon-devkit/commit/7d2d4ffe707c2d4d7ed6d49e1ee24254229b1d07))
* **standardize-repo:** close diff-template OWNED matcher gaps ([#416](https://github.com/evanharmon1/harmon-devkit/issues/416)) ([#1844](https://github.com/evanharmon1/harmon-devkit/issues/1844)) ([bad73a5](https://github.com/evanharmon1/harmon-devkit/commit/bad73a55a760818bced9f4c3f82deb8fe847fac3))
* **standardize-repo:** fail audit when renovate.json drifts ([#1677](https://github.com/evanharmon1/harmon-devkit/issues/1677)) ([#1840](https://github.com/evanharmon1/harmon-devkit/issues/1840)) ([1a5e2e8](https://github.com/evanharmon1/harmon-devkit/commit/1a5e2e8652c2c3b4791df196eac0545e086015ca))
* **standardize-repo:** split update guide into runbook and references ([#1843](https://github.com/evanharmon1/harmon-devkit/issues/1843)) ([698f15a](https://github.com/evanharmon1/harmon-devkit/commit/698f15ab387743723bc5874b62d25baa09149da0))


### Bug Fixes

* **dev-flow-support:** accept brackets in overlap paths ([#1836](https://github.com/evanharmon1/harmon-devkit/issues/1836)) ([5f8cfc8](https://github.com/evanharmon1/harmon-devkit/commit/5f8cfc8dad3724992a3dc2482f070c4ce26a101f))
* **dev-flow-support:** preflight asset freshness on retained lane-init and pin retained policy across fresh runs ([#1830](https://github.com/evanharmon1/harmon-devkit/issues/1830)) ([#1837](https://github.com/evanharmon1/harmon-devkit/issues/1837)) ([d5869cf](https://github.com/evanharmon1/harmon-devkit/commit/d5869cf7465d8a11b9c0896cbbd1767543bbe97e))
* **orchestrate:** count working by claim label ([#1846](https://github.com/evanharmon1/harmon-devkit/issues/1846)) ([d3e9dc3](https://github.com/evanharmon1/harmon-devkit/commit/d3e9dc329063a98667fd91706cb15aba6282e049))
* **orchestrate:** keep shipped scripts alive on Bash 3.2 when optional arrays are empty ([#1853](https://github.com/evanharmon1/harmon-devkit/issues/1853)) ([70d098c](https://github.com/evanharmon1/harmon-devkit/commit/70d098c722c5add8e74984ff23bce6654224bb98))
* **review:** verify repeats of unchanged deferred findings ([#1842](https://github.com/evanharmon1/harmon-devkit/issues/1842)) ([efce2ad](https://github.com/evanharmon1/harmon-devkit/commit/efce2ada0b8edee6da8b8de5187a0da1f008e7bc))
* **skills:** detect missing prescribed assets ([#1839](https://github.com/evanharmon1/harmon-devkit/issues/1839)) ([51ea3d7](https://github.com/evanharmon1/harmon-devkit/commit/51ea3d71524463ab0f807efb84761064461e4196))
* **standardize-repo:** fail closed on ambiguous collector boundaries ([#1791](https://github.com/evanharmon1/harmon-devkit/issues/1791)) ([#1845](https://github.com/evanharmon1/harmon-devkit/issues/1845)) ([d2c51bb](https://github.com/evanharmon1/harmon-devkit/commit/d2c51bba216996ed9760e77914e08e216775e1e6))
* **standardize-repo:** harden label provisioning assertions ([#1834](https://github.com/evanharmon1/harmon-devkit/issues/1834)) ([e8e7e8e](https://github.com/evanharmon1/harmon-devkit/commit/e8e7e8eebfdc5f50719bf934c65b07835ce1ea06))
* **standardize-repo:** keep collector task identity stable ([#1794](https://github.com/evanharmon1/harmon-devkit/issues/1794)) ([#1835](https://github.com/evanharmon1/harmon-devkit/issues/1835)) ([69ee012](https://github.com/evanharmon1/harmon-devkit/commit/69ee0126e92a0e986a3c1a7d390b5b61b871d5e4))
* **standardize-repo:** recognize ANSI-C quoted markers ([#1831](https://github.com/evanharmon1/harmon-devkit/issues/1831)) ([62fe1ec](https://github.com/evanharmon1/harmon-devkit/commit/62fe1ecd3816f5aa23ec09dc288f783132444496))
* **standardize-repo:** scope probe checks to latest workflow run ([#1838](https://github.com/evanharmon1/harmon-devkit/issues/1838)) ([ad04e2e](https://github.com/evanharmon1/harmon-devkit/commit/ad04e2e23032db3565ba4af9ccf6094f9dc58ecc))
* **standardize-repo:** validate sensitivity marker safely ([#1832](https://github.com/evanharmon1/harmon-devkit/issues/1832)) ([bfecaa4](https://github.com/evanharmon1/harmon-devkit/commit/bfecaa4c9d27395a69e14494940c95037f005e36))

## [0.66.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.65.0...v0.66.0) (2026-11-03)


### Features

* **integrate:** read check runs through a GitHub App installation token ([#1732](https://github.com/evanharmon1/harmon-devkit/issues/1732)) ([c574947](https://github.com/evanharmon1/harmon-devkit/commit/c5749470d31b8b1fe2ee9ebaf7e4cacde70f97a8))
* **orchestrate:** accept an epic or umbrella issue as the slate input ([#1767](https://github.com/evanharmon1/harmon-devkit/issues/1767)) ([01c1550](https://github.com/evanharmon1/harmon-devkit/commit/01c1550bfb789f3e2533834049fe984c505b801c)), closes [#1663](https://github.com/evanharmon1/harmon-devkit/issues/1663)
* **orchestrate:** allow base-move re-verification for unprovisioned lanes ([#1741](https://github.com/evanharmon1/harmon-devkit/issues/1741)) ([46dee03](https://github.com/evanharmon1/harmon-devkit/commit/46dee03af8ec16b8b3d9454cbd3b594ad90d59cc)), closes [#1736](https://github.com/evanharmon1/harmon-devkit/issues/1736)
* **orchestrate:** derive lane fences from the validator scan and refuse incomplete ones ([#1781](https://github.com/evanharmon1/harmon-devkit/issues/1781)) ([024a7a0](https://github.com/evanharmon1/harmon-devkit/commit/024a7a0de324264cced752e0a459797671c7133e))
* **orchestrate:** document merged-lane teardown ([#1739](https://github.com/evanharmon1/harmon-devkit/issues/1739)) ([be1501a](https://github.com/evanharmon1/harmon-devkit/commit/be1501a73db6beae972f096ccc65ce70acc1d940))
* **orchestrate:** enforce the working and in-flight ceilings at lane admission ([#1733](https://github.com/evanharmon1/harmon-devkit/issues/1733)) ([7fa4483](https://github.com/evanharmon1/harmon-devkit/commit/7fa4483d8e537a25dd0dbf6d8b74ba8694f80de1))
* **orchestrate:** mark slate membership with a slated label ([#1743](https://github.com/evanharmon1/harmon-devkit/issues/1743)) ([0694c50](https://github.com/evanharmon1/harmon-devkit/commit/0694c5022452aa86e750f5c4adc2f8f5a43aa4fa))
* **orchestrate:** refuse stale asset checkouts and disclose the skills pin ([#1746](https://github.com/evanharmon1/harmon-devkit/issues/1746)) ([db64062](https://github.com/evanharmon1/harmon-devkit/commit/db64062c895a66d0f3c05124472c1ca15c0c9b02))
* **orchestrate:** signal lane state through a structured status file ([#1749](https://github.com/evanharmon1/harmon-devkit/issues/1749)) ([f6a5a7a](https://github.com/evanharmon1/harmon-devkit/commit/f6a5a7ad72c71e05b5895a0a3d7ff2abf70460e9))
* **orchestrate:** state the one-head merge queue, ready-claim re-check and flake policy ([#1740](https://github.com/evanharmon1/harmon-devkit/issues/1740)) ([88747ae](https://github.com/evanharmon1/harmon-devkit/commit/88747aec1c50b7efc5986550b4f5e87631aef7c5))
* **orchestrate:** support multi-repo slates with a repository per issue ([#1780](https://github.com/evanharmon1/harmon-devkit/issues/1780)) ([72f86f1](https://github.com/evanharmon1/harmon-devkit/commit/72f86f124f4afd9ce69db53bd1b685d661d950e4)), closes [#1664](https://github.com/evanharmon1/harmon-devkit/issues/1664)
* **orchestrate:** watch promoted and parked PRs until merge instead of a fixed window ([#1726](https://github.com/evanharmon1/harmon-devkit/issues/1726)) ([f9406c6](https://github.com/evanharmon1/harmon-devkit/commit/f9406c6850c8668cfaa66b42a46867a1daaff4b6))
* **skills:** enforce fenced-shell line budget in skill Markdown ([#1750](https://github.com/evanharmon1/harmon-devkit/issues/1750)) ([a20d691](https://github.com/evanharmon1/harmon-devkit/commit/a20d691a0a09ad85d83ed37ca776612efcf7a364))
* **standardize-repo:** ask a fixed start-of-run question set and record the answers ([#1756](https://github.com/evanharmon1/harmon-devkit/issues/1756)) ([dd2742f](https://github.com/evanharmon1/harmon-devkit/commit/dd2742fdd18e0c398f616213cc5c261f855f0d1f))
* **standardize-repo:** authenticate the frozen-render bundle that decides review exclusions ([#1737](https://github.com/evanharmon1/harmon-devkit/issues/1737)) ([cec7a68](https://github.com/evanharmon1/harmon-devkit/commit/cec7a68fd9db4c278aafad5f9a6b21eb37878829))
* **standardize-repo:** check the skills pin against the target release's declared minimum ([#1775](https://github.com/evanharmon1/harmon-devkit/issues/1775)) ([1ab7fca](https://github.com/evanharmon1/harmon-devkit/commit/1ab7fca41d7bf628548293c0dcb836db9d8034eb)), closes [#1533](https://github.com/evanharmon1/harmon-devkit/issues/1533)
* **standardize-repo:** handle open skills-sync PRs and the release-minimum pin before updating ([#1779](https://github.com/evanharmon1/harmon-devkit/issues/1779)) ([1ed32fa](https://github.com/evanharmon1/harmon-devkit/commit/1ed32faa596ccd589f644e22f3437906f63a8063)), closes [#1673](https://github.com/evanharmon1/harmon-devkit/issues/1673)
* **standardize-repo:** keep a fleet report on the epic and a per-repo report on each tracking issue ([#1793](https://github.com/evanharmon1/harmon-devkit/issues/1793)) ([c3f3db6](https://github.com/evanharmon1/harmon-devkit/commit/c3f3db64d7383109277728769748e2e211bae75c)), closes [#1667](https://github.com/evanharmon1/harmon-devkit/issues/1667)
* **standardize-repo:** provision missing model labels before the draft PR ([#1824](https://github.com/evanharmon1/harmon-devkit/issues/1824)) ([a5be054](https://github.com/evanharmon1/harmon-devkit/commit/a5be054f7edef33bc8ad668326e5453e360eab86))
* **standardize-repo:** read fleet-run rulings from one versioned decisions file ([#1723](https://github.com/evanharmon1/harmon-devkit/issues/1723)) ([c6ea24d](https://github.com/evanharmon1/harmon-devkit/commit/c6ea24de4013d9b38705e5f7ec5802d521caab9e))
* **standardize-repo:** read the copier.yml sensitivity marker in confirm-answers ([#1790](https://github.com/evanharmon1/harmon-devkit/issues/1790)) ([6257444](https://github.com/evanharmon1/harmon-devkit/commit/625744454fa5417631991f359f6cf761dfee4d2d)), closes [#1762](https://github.com/evanharmon1/harmon-devkit/issues/1762)
* **standardize-repo:** report devcontainer status, CI image and rebuild queue ([#1670](https://github.com/evanharmon1/harmon-devkit/issues/1670)) ([#1823](https://github.com/evanharmon1/harmon-devkit/issues/1823)) ([28d7e34](https://github.com/evanharmon1/harmon-devkit/commit/28d7e34d16534fe453786d9aba45fd67bd2d472d))
* **standardize-repo:** support superseding fleet decisions ([#1744](https://github.com/evanharmon1/harmon-devkit/issues/1744)) ([edc5a8b](https://github.com/evanharmon1/harmon-devkit/commit/edc5a8b2ad7b35ebbdacddda97ba27370e62977a))


### Bug Fixes

* **dev-loop:** replace line-based label conformance with whole-file invariant ([#1747](https://github.com/evanharmon1/harmon-devkit/issues/1747)) ([cb23a34](https://github.com/evanharmon1/harmon-devkit/commit/cb23a341c18384aacfe6b058928df535b153d089))
* **implement:** record retired model versions as facts ([#1765](https://github.com/evanharmon1/harmon-devkit/issues/1765)) ([db4e302](https://github.com/evanharmon1/harmon-devkit/commit/db4e30225491cef2131e4e8f21e0d4217906ab39))
* **integrate:** authenticate immutable integrator results ([#1691](https://github.com/evanharmon1/harmon-devkit/issues/1691)) ([c968b5f](https://github.com/evanharmon1/harmon-devkit/commit/c968b5fd547c253a016219a383078a031dfd9987))
* **integrate:** compare vendored asset bytes without external diff or textconv ([#1727](https://github.com/evanharmon1/harmon-devkit/issues/1727)) ([6f0f322](https://github.com/evanharmon1/harmon-devkit/commit/6f0f32228fe02689e45d87699899e75580f638db))
* **integrate:** exclude the gated integrator result from its own known-finding universe ([#1772](https://github.com/evanharmon1/harmon-devkit/issues/1772)) ([2d119d4](https://github.com/evanharmon1/harmon-devkit/commit/2d119d4352fea784454d36cf2be2729365b83821))
* **integrate:** keep Codex cycle accounting consistent across releases, captures and receipts ([#1811](https://github.com/evanharmon1/harmon-devkit/issues/1811)) ([0f975cf](https://github.com/evanharmon1/harmon-devkit/commit/0f975cf08ba7e5b97126a6afa33598e36f27e6c2)), closes [#1783](https://github.com/evanharmon1/harmon-devkit/issues/1783)
* **orchestrate:** bound lane validator scans to original fences ([#1798](https://github.com/evanharmon1/harmon-devkit/issues/1798)) ([0c79878](https://github.com/evanharmon1/harmon-devkit/commit/0c798788ceacb3db25476bf5048b48642f9446c0))
* **orchestrate:** close the lane-admission edge cases left by the dispatch ceilings ([#1800](https://github.com/evanharmon1/harmon-devkit/issues/1800)) ([b5299ff](https://github.com/evanharmon1/harmon-devkit/commit/b5299ffe0a843a0328449085815389da3cbda691)), closes [#1734](https://github.com/evanharmon1/harmon-devkit/issues/1734)
* **orchestrate:** exclude needs-review issues the slate does not own from planning ([#1742](https://github.com/evanharmon1/harmon-devkit/issues/1742)) ([b3693df](https://github.com/evanharmon1/harmon-devkit/commit/b3693df41a83924adf434560c3b9a596f814f115))
* **orchestrate:** exclude wiring from fence scan sources ([#1809](https://github.com/evanharmon1/harmon-devkit/issues/1809)) ([f1557b4](https://github.com/evanharmon1/harmon-devkit/commit/f1557b478168dbdf0b7e9b69d9a5d4ade9a6c586)), closes [#1799](https://github.com/evanharmon1/harmon-devkit/issues/1799)
* **orchestrate:** never mute live lanes and require a passing gate to record a promotion ([#1813](https://github.com/evanharmon1/harmon-devkit/issues/1813)) ([9c8e93f](https://github.com/evanharmon1/harmon-devkit/commit/9c8e93fe7571c99f38f513505163bcf6f981eca7))
* **orchestrate:** record overlaps between existing lanes ([#1820](https://github.com/evanharmon1/harmon-devkit/issues/1820)) ([4b98f89](https://github.com/evanharmon1/harmon-devkit/commit/4b98f89fb0ec2079b42846ff3ed8fc74107f590e))
* **review:** run trusted finders against changed branches ([#1763](https://github.com/evanharmon1/harmon-devkit/issues/1763)) ([a22de6c](https://github.com/evanharmon1/harmon-devkit/commit/a22de6c112faceb113342eac06701e8f2517f009))
* **schemas:** document strict integrator receipt validation context ([#1796](https://github.com/evanharmon1/harmon-devkit/issues/1796)) ([71e1d55](https://github.com/evanharmon1/harmon-devkit/commit/71e1d5510be15e5110403a7e942d25619fb1a2ae))
* **skills:** recognize shell fences inside every Markdown container ([#1778](https://github.com/evanharmon1/harmon-devkit/issues/1778)) ([2ae7d80](https://github.com/evanharmon1/harmon-devkit/commit/2ae7d809ff1b0eb692599ccb1ba332abf4295c13)), closes [#1760](https://github.com/evanharmon1/harmon-devkit/issues/1760)
* **skills:** run pollers as bounded background passes and fail loudly when gh or herdr is unreachable ([#1720](https://github.com/evanharmon1/harmon-devkit/issues/1720)) ([fa5b3ec](https://github.com/evanharmon1/harmon-devkit/commit/fa5b3ec6778732615fd03a6b2ea95ba2dec610c0))
* **standardize-repo:** derive CodeQL setting from answers ([#1745](https://github.com/evanharmon1/harmon-devkit/issues/1745)) ([b4b7e26](https://github.com/evanharmon1/harmon-devkit/commit/b4b7e267756f2761cce9f446e09b2b97c2c784d4))
* **standardize-repo:** distinguish intentional template markers from leaks ([#1817](https://github.com/evanharmon1/harmon-devkit/issues/1817)) ([2037eaf](https://github.com/evanharmon1/harmon-devkit/commit/2037eaf7b75a2400351e775a2dc40071793d4fa8)), closes [#193](https://github.com/evanharmon1/harmon-devkit/issues/193)
* **standardize-repo:** keep legacy fleet rulings loadable under structured-ruling parsing ([#1770](https://github.com/evanharmon1/harmon-devkit/issues/1770)) ([f098856](https://github.com/evanharmon1/harmon-devkit/commit/f098856cfabe033ec89ceb362ae1e145952cccb0)), closes [#1759](https://github.com/evanharmon1/harmon-devkit/issues/1759)
* **standardize-repo:** require the native marker helper in skills-source detection ([#1755](https://github.com/evanharmon1/harmon-devkit/issues/1755)) ([39d79ae](https://github.com/evanharmon1/harmon-devkit/commit/39d79ae86a1da1d38b397fbcec33c55d1360de80))
* **standardize-repo:** tie the native skills-source probe set to the prescribed assets ([#1788](https://github.com/evanharmon1/harmon-devkit/issues/1788)) ([c10bc31](https://github.com/evanharmon1/harmon-devkit/commit/c10bc314d3f3cbdcb1bdd36efc6a830ee7f33bca)), closes [#1758](https://github.com/evanharmon1/harmon-devkit/issues/1758)
* **track-work:** match closing links by repository identity and document the Refs cleanup limit ([#1768](https://github.com/evanharmon1/harmon-devkit/issues/1768)) ([5183edf](https://github.com/evanharmon1/harmon-devkit/commit/5183edfd187ed7efbe2f4e7f003f9e2242629b80))

## [0.65.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.64.0...v0.65.0) (2026-10-29)


### Features

* **dev-loop:** publish one label transition table and hold the skills to it ([#1701](https://github.com/evanharmon1/harmon-devkit/issues/1701)) ([40c8607](https://github.com/evanharmon1/harmon-devkit/commit/40c8607a7230bcd000405fdbcd92181bced339ca))
* **devflow:** add max_in_flight to every breadth profile and a fleet breadth profile ([#1708](https://github.com/evanharmon1/harmon-devkit/issues/1708)) ([c6f1c51](https://github.com/evanharmon1/harmon-devkit/commit/c6f1c5147a29b59cd9970baf71e10ca0eab13e34))
* **devflow:** add named run profiles that select rigor, breadth and strategy together ([#1716](https://github.com/evanharmon1/harmon-devkit/issues/1716)) ([77a5df9](https://github.com/evanharmon1/harmon-devkit/commit/77a5df9f3e9c9fd663feb92b2cf08678d822601e))
* **orchestrate:** release the next wave when the previous wave passes the handoff check ([#1714](https://github.com/evanharmon1/harmon-devkit/issues/1714)) ([33700ec](https://github.com/evanharmon1/harmon-devkit/commit/33700ec267ef08f1f924799417708457b25826a3))
* **review:** add a standardize review profile scoped to the template's application ([#1711](https://github.com/evanharmon1/harmon-devkit/issues/1711)) ([ec77ed8](https://github.com/evanharmon1/harmon-devkit/commit/ec77ed8742250ee80b38c46824d619cb5f4c780b))
* **standardize-repo:** show unchanged answers as carried forward in confirm-answers.sh ([#1700](https://github.com/evanharmon1/harmon-devkit/issues/1700)) ([9162b70](https://github.com/evanharmon1/harmon-devkit/commit/9162b70ae1387df48e2a77497e44d12ec766e3f3))


### Bug Fixes

* **integrate:** check readiness against the live base ref ([#1616](https://github.com/evanharmon1/harmon-devkit/issues/1616)) ([1389041](https://github.com/evanharmon1/harmon-devkit/commit/1389041c6aea8d391f14c8798bdda27c2c647d2f))
* **skills:** drop the ask-before-ending-a-process rule for one shared convention ([#1694](https://github.com/evanharmon1/harmon-devkit/issues/1694)) ([41a9416](https://github.com/evanharmon1/harmon-devkit/commit/41a941618c4a48cb18b1021feb6201c1b25ff37e))
* **skills:** give needs-review the agent-owed meaning and stop adding it at the ready-for-review handoff ([#1709](https://github.com/evanharmon1/harmon-devkit/issues/1709)) ([3badc7d](https://github.com/evanharmon1/harmon-devkit/commit/3badc7d1290daddde81f6fc6d62a9d67702fd2d2))
* **standardize-repo:** close the classification catalog gaps from [#1598](https://github.com/evanharmon1/harmon-devkit/issues/1598) ([#1706](https://github.com/evanharmon1/harmon-devkit/issues/1706)) ([034f90d](https://github.com/evanharmon1/harmon-devkit/commit/034f90df849c0b8a845ecc5b445469cd0db5d086))
* **template:** update harmon-init to v5.13.3 ([#1699](https://github.com/evanharmon1/harmon-devkit/issues/1699)) ([1475392](https://github.com/evanharmon1/harmon-devkit/commit/14753921267d80d80f6c6ec9ca3fc4cdb1389334))
* **tests:** make invalid ignore-file fixture portable ([#1615](https://github.com/evanharmon1/harmon-devkit/issues/1615)) ([c34f4f6](https://github.com/evanharmon1/harmon-devkit/commit/c34f4f684d1eab13eb42aa0c6222ce9fa6a93772))

## [0.64.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.63.1...v0.64.0) (2026-10-27)


### Features

* **orchestrate:** rename lane sentinels to DRAFT-PUBLISHED and MERGE-READY ([#1654](https://github.com/evanharmon1/harmon-devkit/issues/1654)) ([b1092c6](https://github.com/evanharmon1/harmon-devkit/commit/b1092c67351f59d5527e1b3d7b9bee2c6867b207))


### Bug Fixes

* **orchestrate:** run each run-record and plan write as its own Bash command ([#1686](https://github.com/evanharmon1/harmon-devkit/issues/1686)) ([e9e1b3f](https://github.com/evanharmon1/harmon-devkit/commit/e9e1b3ff46061ed1fa5649aeddec8623e4969099))
* render structured policy disclosures ([#1631](https://github.com/evanharmon1/harmon-devkit/issues/1631)) ([a57da58](https://github.com/evanharmon1/harmon-devkit/commit/a57da5826f6e50f0b0c3778fba2ea905b2c5a922))
* **review:** make round-push's docs_only_paths glob segment-aware like the CI classifier ([#1652](https://github.com/evanharmon1/harmon-devkit/issues/1652)) ([cc4d8a0](https://github.com/evanharmon1/harmon-devkit/commit/cc4d8a08e74885e189ddc193b0901e27b71acb0b))
* **standardize-repo:** describe the split Build jobs instead of the lint job ([#1684](https://github.com/evanharmon1/harmon-devkit/issues/1684)) ([6358346](https://github.com/evanharmon1/harmon-devkit/commit/635834648f5073e9befc5829e1779cfe0468d001))

## [0.63.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.63.0...v0.63.1) (2026-10-25)


### Bug Fixes

* **integrate:** treat a failed base-SHA read in the asset freshness check as transient ([#1645](https://github.com/evanharmon1/harmon-devkit/issues/1645)) ([1d9ab79](https://github.com/evanharmon1/harmon-devkit/commit/1d9ab79bbcc8017c8052072c313f3af7785cd399))
* **skills:** bind audit scans and preserve same-head review retries ([#1642](https://github.com/evanharmon1/harmon-devkit/issues/1642)) ([a0f4c02](https://github.com/evanharmon1/harmon-devkit/commit/a0f4c02f18c639bbca09f9b31b27f83d45996840)), closes [#1636](https://github.com/evanharmon1/harmon-devkit/issues/1636)

## [0.63.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.62.1...v0.63.0) (2026-10-25)


### Features

* **dev-flow-support:** add the plan merge queue and the handed-off issue state ([#1639](https://github.com/evanharmon1/harmon-devkit/issues/1639)) ([91b6747](https://github.com/evanharmon1/harmon-devkit/commit/91b67471d6c4789c69b22c095ae5486500ae179c))

## [0.62.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.62.0...v0.62.1) (2026-10-24)


### Bug Fixes

* **integrate:** align promotion IDs and reconciliation timestamps ([#1629](https://github.com/evanharmon1/harmon-devkit/issues/1629)) ([689a841](https://github.com/evanharmon1/harmon-devkit/commit/689a84151546c92ed037ba9f60f50d748c7bbba4))

## [0.62.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.61.0...v0.62.0) (2026-10-24)


### Features

* **dev-flow-support:** configure per-reviewer finders and per-PR operator overrides ([#1613](https://github.com/evanharmon1/harmon-devkit/issues/1613)) ([2d5d396](https://github.com/evanharmon1/harmon-devkit/commit/2d5d396d61063c2940501555bc26b44569708b44))


### Bug Fixes

* **dev-flow-support:** prevalidate promotion records before notifying reviewers ([#1618](https://github.com/evanharmon1/harmon-devkit/issues/1618)) ([0bf0fc7](https://github.com/evanharmon1/harmon-devkit/commit/0bf0fc7a68ed6506343603ceef3d2e430d398c6f))

## [0.61.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.60.0...v0.61.0) (2026-10-23)


### Features

* **dev-flow-support:** add plan writers for genesis, added issues, expansions, release and done ([#1590](https://github.com/evanharmon1/harmon-devkit/issues/1590)) ([d99b386](https://github.com/evanharmon1/harmon-devkit/commit/d99b38688b14e30527d43b5dc7712bc36d9a0953))
* **integrate:** file review findings as issues carrying the adjudicated badge as Priority (AI) ([#1607](https://github.com/evanharmon1/harmon-devkit/issues/1607)) ([aa1cb4a](https://github.com/evanharmon1/harmon-devkit/commit/aa1cb4a4f724e942e0aeadc425177e3d3ed570ce))

## [0.60.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.59.0...v0.60.0) (2026-10-23)


### Features

* **dev-flow-support:** retire a run's active pointer at its outcome and prune stale ones ([#1586](https://github.com/evanharmon1/harmon-devkit/issues/1586)) ([af4dccc](https://github.com/evanharmon1/harmon-devkit/commit/af4dcccb64009d615ac1f343f0bae8e995ad3cf1))
* **dev-flow:** record answered approval prompts so prompt-heavy runs never read as unattended ([#1596](https://github.com/evanharmon1/harmon-devkit/issues/1596)) ([24f0d3f](https://github.com/evanharmon1/harmon-devkit/commit/24f0d3ffedc9f60aacc31f50a53d9201844d9943))
* **integrate:** mark an issue needs-review while its PR awaits human review ([#1592](https://github.com/evanharmon1/harmon-devkit/issues/1592)) ([e62968b](https://github.com/evanharmon1/harmon-devkit/commit/e62968b4b1b14ad97cec75ef0c84be891638af81))
* **integrate:** promote a draft through one command that gates, promotes and reads back ([#1597](https://github.com/evanharmon1/harmon-devkit/issues/1597)) ([496dbee](https://github.com/evanharmon1/harmon-devkit/commit/496dbee65f8f82fed88661c5b882c7d548cd8b5b))
* **orchestrate:** provision a lane from a validated plan revision in one command ([#1572](https://github.com/evanharmon1/harmon-devkit/issues/1572)) ([6141d10](https://github.com/evanharmon1/harmon-devkit/commit/6141d10303805a38e04e37a9809a2f0d028de052))
* **review:** record a local finder pass end to end and prepare its review checkout ([#1582](https://github.com/evanharmon1/harmon-devkit/issues/1582)) ([54c4d3a](https://github.com/evanharmon1/harmon-devkit/commit/54c4d3ac1575e1f3b82067b706c31bb2692c3f0c))


### Bug Fixes

* **integrate:** exempt fingerprint from the asset freshness check and ([3990148](https://github.com/evanharmon1/harmon-devkit/commit/3990148ec3891e59e7c3a9078f0dfdc714cc2454))
* **integrate:** run the vendored checker and gate from an up-to-date checkout ([#1580](https://github.com/evanharmon1/harmon-devkit/issues/1580)) ([3990148](https://github.com/evanharmon1/harmon-devkit/commit/3990148ec3891e59e7c3a9078f0dfdc714cc2454))
* **orchestrate:** document the agy lane posture for each devcontainer profile ([#1587](https://github.com/evanharmon1/harmon-devkit/issues/1587)) ([24163f6](https://github.com/evanharmon1/harmon-devkit/commit/24163f69600ddab7d0f1a2d5a7e8df2571956d85))
* **orchestrate:** make the lane-watch operating rules binding ([#1577](https://github.com/evanharmon1/harmon-devkit/issues/1577)) ([fb3e2af](https://github.com/evanharmon1/harmon-devkit/commit/fb3e2afb6d67fe85f7263e12aa53ac0e087bd9fd))
* **retro:** measure remediation pushes and findings by finder; stop citing closed issues ([#1569](https://github.com/evanharmon1/harmon-devkit/issues/1569)) ([779e4d7](https://github.com/evanharmon1/harmon-devkit/commit/779e4d7288df041d62be47e2928fe94f2bc1cbe0))
* **standardize-repo:** catalog the classification fields, labels and reconciler ([#1598](https://github.com/evanharmon1/harmon-devkit/issues/1598)) ([cc3336f](https://github.com/evanharmon1/harmon-devkit/commit/cc3336fe1cbc2a8924edfb71a9a6135ca333e3c7))

## [0.59.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.58.2...v0.59.0) (2026-10-20)


### Features

* accept max effort for Codex CLI ([#1557](https://github.com/evanharmon1/harmon-devkit/issues/1557)) ([af32a00](https://github.com/evanharmon1/harmon-devkit/commit/af32a0057cb453d8a03eb28fed38a2b7e47f914c))
* **track-work:** write a metadata receipt on a passing preflight and ship its verifier ([#1559](https://github.com/evanharmon1/harmon-devkit/issues/1559)) ([8585a6a](https://github.com/evanharmon1/harmon-devkit/commit/8585a6a8b2b996398f3658f1dcc2945662d2df3c))


### Bug Fixes

* **dev-flow-support:** give the slate lock a unique owner token and match every promotion field ([#1567](https://github.com/evanharmon1/harmon-devkit/issues/1567)) ([b8b77dd](https://github.com/evanharmon1/harmon-devkit/commit/b8b77dd63504aa332b7a801af13079907fb9877d))
* **dev-flow-support:** make test-run-record.sh's partial-archive fault independent of readdir order ([#1548](https://github.com/evanharmon1/harmon-devkit/issues/1548)) ([56d408b](https://github.com/evanharmon1/harmon-devkit/commit/56d408bb6807e2f49ca4ca198650690d2c6a1b50))
* **orchestrate:** make lane-watch.sh report approval prompts, stalls and a heartbeat ([#1563](https://github.com/evanharmon1/harmon-devkit/issues/1563)) ([e2520a3](https://github.com/evanharmon1/harmon-devkit/commit/e2520a331630badd8f632c4426408d735d846f5e))
* **orchestrate:** make test-settle-wait's paging case robust under host load ([#1561](https://github.com/evanharmon1/harmon-devkit/issues/1561)) ([10943e7](https://github.com/evanharmon1/harmon-devkit/commit/10943e7ed7f73a410f3b691aaee47946303fa19f))
* **retro:** report a preauthorized cap ceiling for a stage that has not started ([#1566](https://github.com/evanharmon1/harmon-devkit/issues/1566)) ([03b2a35](https://github.com/evanharmon1/harmon-devkit/commit/03b2a3539bf008d8cf7ed54d95ddeaaa73dee0ca))
* **test:** escape command substitution in fixture heredoc ([#1546](https://github.com/evanharmon1/harmon-devkit/issues/1546)) ([749c319](https://github.com/evanharmon1/harmon-devkit/commit/749c31905a6524199a7099de7079093c3bd8e14c))

## [0.58.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.58.1...v0.58.2) (2026-10-18)


### Bug Fixes

* **dev-flow:** authorize extra charged integration cycles ([#1511](https://github.com/evanharmon1/harmon-devkit/issues/1511)) ([e6f0a7c](https://github.com/evanharmon1/harmon-devkit/commit/e6f0a7c483fc7d0366ce754ecc06d2417696cb72))
* **dev-flow:** complete cap authorization recording and reporting ([#1521](https://github.com/evanharmon1/harmon-devkit/issues/1521)) ([fc1b05a](https://github.com/evanharmon1/harmon-devkit/commit/fc1b05a849afd887134a575494f8b3ae9b6760bd))
* **groom:** keep audit grants intact for spaced paths and find triage beside the synced skill ([#1512](https://github.com/evanharmon1/harmon-devkit/issues/1512)) ([8ba39b3](https://github.com/evanharmon1/harmon-devkit/commit/8ba39b333bbc973e428a263647dd3ba726cf0197))

## [0.58.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.58.0...v0.58.1) (2026-10-16)


### Bug Fixes

* **ci:** give the shared test suite its own required job ([#1482](https://github.com/evanharmon1/harmon-devkit/issues/1482)) ([42c34d8](https://github.com/evanharmon1/harmon-devkit/commit/42c34d88890cdd91b73f0b5d02a0b429edb9607d))
* **dev-flow-support:** harden the run-record writer's carried edge cases and record integrate promotion through run-record.mjs promote ([#1494](https://github.com/evanharmon1/harmon-devkit/issues/1494)) ([1a8363e](https://github.com/evanharmon1/harmon-devkit/commit/1a8363e7bda10b5274a5f93caca4081d3394e850))
* **groom:** ship the task groom wrapper with the skill so consumers can apply decisions ([#1506](https://github.com/evanharmon1/harmon-devkit/issues/1506)) ([8182248](https://github.com/evanharmon1/harmon-devkit/commit/8182248adf5be2dc08798a0b3a3c9b07610b4d08))
* **integrate:** carry draft-flip blocker evidence in the typed integrator result ([#1487](https://github.com/evanharmon1/harmon-devkit/issues/1487)) ([48e7dc5](https://github.com/evanharmon1/harmon-devkit/commit/48e7dc55a8f953354322582104443b7915fed92e))
* **integrate:** recognise Codex receipts and restore bash 3.2 parsing ([#1505](https://github.com/evanharmon1/harmon-devkit/issues/1505)) ([68edbbf](https://github.com/evanharmon1/harmon-devkit/commit/68edbbff9c6cfe53f146dcd3eefda1f003412b37))
* **integrate:** recover untriggered reservations, tolerate check-suite 403s, budget late attaches ([#1469](https://github.com/evanharmon1/harmon-devkit/issues/1469)) ([19c8c1a](https://github.com/evanharmon1/harmon-devkit/commit/19c8c1a34469fe1553f00390a6f0377372458afb))
* **integrate:** require the vendored checker and readiness gate for any session driving integration ([#1481](https://github.com/evanharmon1/harmon-devkit/issues/1481)) ([67e676f](https://github.com/evanharmon1/harmon-devkit/commit/67e676fc0b28c311075db5fb8afc134b04eb9f70)), closes [#1077](https://github.com/evanharmon1/harmon-devkit/issues/1077)
* **integrate:** settle CI from Actions runs when the token cannot read the checks rollup ([#1490](https://github.com/evanharmon1/harmon-devkit/issues/1490)) ([ee1d8cd](https://github.com/evanharmon1/harmon-devkit/commit/ee1d8cd5fe68b48c2ae128e5dc508ae9a8f697f0))
* **orchestrate:** let lane-watch read the brief's report path and HANDOFF sentinel ([#1478](https://github.com/evanharmon1/harmon-devkit/issues/1478)) ([09772d6](https://github.com/evanharmon1/harmon-devkit/commit/09772d60b2c1cc5fd1c0c2f0da116ea1d79964f2))
* **orchestrate:** record the cloud-lane end-to-end check and its account precondition ([#1470](https://github.com/evanharmon1/harmon-devkit/issues/1470)) ([2e932b0](https://github.com/evanharmon1/harmon-devkit/commit/2e932b0213026b08aa83d762d22fe7ad2b226bff))
* **retro:** classify every local-read filesystem error as an exit-14 refusal ([#1480](https://github.com/evanharmon1/harmon-devkit/issues/1480)) ([21813d5](https://github.com/evanharmon1/harmon-devkit/commit/21813d57e538f39a5fad5088c0af714369f1f81c))
* **security:** scope the round-push secret scan to the pushed range ([#1479](https://github.com/evanharmon1/harmon-devkit/issues/1479)) ([4fe454f](https://github.com/evanharmon1/harmon-devkit/commit/4fe454f6e724c2d87a28c3d5cf78f3814f541565))
* **skills:** accept an optional ## Surface heading in track-work's pre-create gate ([#1472](https://github.com/evanharmon1/harmon-devkit/issues/1472)) ([0f27e1f](https://github.com/evanharmon1/harmon-devkit/commit/0f27e1fc8fd9dd7e4c5859f6ed54431e81d654d3))
* **skills:** route session gh api reads through a path that works in the agent posture ([#1489](https://github.com/evanharmon1/harmon-devkit/issues/1489)) ([699f121](https://github.com/evanharmon1/harmon-devkit/commit/699f121f10619a3eacf49678025d40a45dbda9dd))
* **standardize-repo:** accept predicate-derived expected results in verify-applied aggregates ([#1486](https://github.com/evanharmon1/harmon-devkit/issues/1486)) ([ec6c205](https://github.com/evanharmon1/harmon-devkit/commit/ec6c205b032d496d6ed5717811feebf4ed7cb757))
* **template:** update harmon-init to v5.8.2 ([#1503](https://github.com/evanharmon1/harmon-devkit/issues/1503)) ([d377431](https://github.com/evanharmon1/harmon-devkit/commit/d3774314e13bf1453d9c9e4fe32a6105b38e1303))
* **test:** make test-registry-drift.sh collation-independent so local verify passes ([#1492](https://github.com/evanharmon1/harmon-devkit/issues/1492)) ([8f7e059](https://github.com/evanharmon1/harmon-devkit/commit/8f7e059149ef80397df84c89cdfca024907cace0))
* **track-work:** let tick-criteria tick issues the current branch's open PR references ([#1496](https://github.com/evanharmon1/harmon-devkit/issues/1496)) ([60cd209](https://github.com/evanharmon1/harmon-devkit/commit/60cd20988a1103b5c8f78eed173c5edaa1a72194))

## [0.58.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.57.0...v0.58.0) (2026-10-14)


### Features

* **dev-flow:** score a maintainer-authorized round above the cap ([#1427](https://github.com/evanharmon1/harmon-devkit/issues/1427)) ([00fe75f](https://github.com/evanharmon1/harmon-devkit/commit/00fe75f9f9cd036245f3a6f3b14eeb0329ae95ec))
* **integrate:** charge a CI-failed head's review cycle to integration_exempt ([#1440](https://github.com/evanharmon1/harmon-devkit/issues/1440)) ([0a43e90](https://github.com/evanharmon1/harmon-devkit/commit/0a43e903aec6b2951b8c9d3a3592e56642c5aea3))
* **integrate:** honor review_trigger when requesting the integration review ([#1407](https://github.com/evanharmon1/harmon-devkit/issues/1407)) ([2b98dd3](https://github.com/evanharmon1/harmon-devkit/commit/2b98dd35522b5c0f031ce76463260efcb35f6fb4))
* **retro:** report a local-only run record as unverified behind an opt-in flag ([#1429](https://github.com/evanharmon1/harmon-devkit/issues/1429)) ([725cde3](https://github.com/evanharmon1/harmon-devkit/commit/725cde3954f711dc6719c52fe9edb527ae77fe37))
* **retro:** report findings by class and provenance per stage ([#1442](https://github.com/evanharmon1/harmon-devkit/issues/1442)) ([b4461e8](https://github.com/evanharmon1/harmon-devkit/commit/b4461e8cedbc8e2c74a5ae669bfbcaa5221e5162))
* **review:** post the dev-flow-v2-evidence marker through a helper ([#1411](https://github.com/evanharmon1/harmon-devkit/issues/1411)) ([629fb49](https://github.com/evanharmon1/harmon-devkit/commit/629fb498da1b8d4a0dffbc046ebcee81c622f02d))
* **review:** write the v2 run record from the inline confidence-stage path ([#1449](https://github.com/evanharmon1/harmon-devkit/issues/1449)) ([55e2c55](https://github.com/evanharmon1/harmon-devkit/commit/55e2c55825fb5330b61cfd0253e8a1832733e296))


### Bug Fixes

* **build:** isolate closing-reference edits and parallelize test suites ([#1447](https://github.com/evanharmon1/harmon-devkit/issues/1447)) ([035a714](https://github.com/evanharmon1/harmon-devkit/commit/035a7149b486e9be075fcc58d2b3a5180221e4f7))
* **dev-flow-exit:** keep the latest charged count when integration passes repeat a cycle ([#1450](https://github.com/evanharmon1/harmon-devkit/issues/1450)) ([949f088](https://github.com/evanharmon1/harmon-devkit/commit/949f08815ee8aaead60b090cad6689938546923d))
* **dev-flow-support:** refuse an unknown [stage.*] table and re-vendor the conformance corpus ([#1468](https://github.com/evanharmon1/harmon-devkit/issues/1468)) ([70e9b1a](https://github.com/evanharmon1/harmon-devkit/commit/70e9b1aaaf368fd2fdfadfc0a65da43a353e32cb))
* **integrate:** detect and undo a ready-for-review flip no readiness gate produced, against the run record ([#1458](https://github.com/evanharmon1/harmon-devkit/issues/1458)) ([50312d8](https://github.com/evanharmon1/harmon-devkit/commit/50312d8dc06b45167939e4ec97397bf07a51ac26)), closes [#1420](https://github.com/evanharmon1/harmon-devkit/issues/1420)
* **integrate:** refuse a base catch-up while the current Codex cycle is unsettled ([#1439](https://github.com/evanharmon1/harmon-devkit/issues/1439)) ([6c282c5](https://github.com/evanharmon1/harmon-devkit/commit/6c282c54c800e4d7c0dc6cad11aac6f7e12e57a5))
* **orchestrate:** run cloud-lane gates from a quoted per-gate script and refuse failed ref reads ([#1465](https://github.com/evanharmon1/harmon-devkit/issues/1465)) ([f60bc16](https://github.com/evanharmon1/harmon-devkit/commit/f60bc167a5051807f6349d153472d4eed345623d))
* **retro:** harden --local-unverified against crashes, bidi controls, bad paths and a read race ([#1459](https://github.com/evanharmon1/harmon-devkit/issues/1459)) ([cb3f578](https://github.com/evanharmon1/harmon-devkit/commit/cb3f578af587fcfdc69af1dc8b9439372e5ca94f))
* **retro:** paginate without --slurp plus --jq and fail closed on malformed evidence markers ([#1464](https://github.com/evanharmon1/harmon-devkit/issues/1464)) ([e3f103a](https://github.com/evanharmon1/harmon-devkit/commit/e3f103a6eb56587839ba7fc5487225228854133a))
* **retro:** pass the run's history and heads ledger to the exit engine ([#1452](https://github.com/evanharmon1/harmon-devkit/issues/1452)) ([cf6d59b](https://github.com/evanharmon1/harmon-devkit/commit/cf6d59bed06494d59c91536cf41bd34b2113d18b))
* **review:** record and check the reasoning effort a Codex finder actually ran at ([#1441](https://github.com/evanharmon1/harmon-devkit/issues/1441)) ([78c17f9](https://github.com/evanharmon1/harmon-devkit/commit/78c17f929e5ab0b37ae1f5f1c81795b4e65efc43)), closes [#1408](https://github.com/evanharmon1/harmon-devkit/issues/1408)
* **template:** update harmon-init to v5.7.2 ([#1453](https://github.com/evanharmon1/harmon-devkit/issues/1453)) ([d18b8e9](https://github.com/evanharmon1/harmon-devkit/commit/d18b8e9358de353c84cb0a9f14f13e1004dc211e))
* **test:** match TMPDIR-derived paths as fixed strings in test-worktree.sh ([#1448](https://github.com/evanharmon1/harmon-devkit/issues/1448)) ([36f1396](https://github.com/evanharmon1/harmon-devkit/commit/36f1396d9ebfc5b18e3f7c124841ff8cb4f7ed92)), closes [#1413](https://github.com/evanharmon1/harmon-devkit/issues/1413)
* **test:** match worktree registry entries exactly in test-worktree.sh ([#1423](https://github.com/evanharmon1/harmon-devkit/issues/1423)) ([b7f4a3a](https://github.com/evanharmon1/harmon-devkit/commit/b7f4a3a2eb75f0ec0198feb7830004b18ab28595)), closes [#1388](https://github.com/evanharmon1/harmon-devkit/issues/1388)
* **test:** prove the attach timeout bound without depending on host speed ([#1432](https://github.com/evanharmon1/harmon-devkit/issues/1432)) ([2303ee4](https://github.com/evanharmon1/harmon-devkit/commit/2303ee4c9008e03e4a937c5922fa6c2c94d11701)), closes [#1387](https://github.com/evanharmon1/harmon-devkit/issues/1387)
* **triage:** grant the triage scripts under the ./-prefixed path the worker uses ([#1457](https://github.com/evanharmon1/harmon-devkit/issues/1457)) ([8aead19](https://github.com/evanharmon1/harmon-devkit/commit/8aead1904985dfac20afbb5b87a0e45ccb4476bd))

## [0.57.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.56.0...v0.57.0) (2026-10-12)


### Features

* **dev-flow:** record remediation pushes explicitly and enforce the integration fixing ceiling ([#1401](https://github.com/evanharmon1/harmon-devkit/issues/1401)) ([23fd8b0](https://github.com/evanharmon1/harmon-devkit/commit/23fd8b086581efe7c8cb04db64a9c1616da78859))
* **orchestrate:** support explicitly requested cloud lanes ([#1385](https://github.com/evanharmon1/harmon-devkit/issues/1385)) ([9b1bc88](https://github.com/evanharmon1/harmon-devkit/commit/9b1bc88b46ebd23768ccac1fdf84e486ef2ff156))
* **retro:** read the trusted-orchestrator allowlist from agent-registry.json ([#1392](https://github.com/evanharmon1/harmon-devkit/issues/1392)) ([e0b909d](https://github.com/evanharmon1/harmon-devkit/commit/e0b909d6ec9b9fe86e5a9565dc8e257abb4e8c06))
* **retro:** render adjudication findings and overrides in run trajectories ([#1384](https://github.com/evanharmon1/harmon-devkit/issues/1384)) ([49b626a](https://github.com/evanharmon1/harmon-devkit/commit/49b626affb35bfdf1dcb7cce42817ae4f3df57c7))
* **review:** emit validated result envelopes from the finder scripts ([#1374](https://github.com/evanharmon1/harmon-devkit/issues/1374)) ([426fe8a](https://github.com/evanharmon1/harmon-devkit/commit/426fe8aab1102193d3d4cbf1823a8b304db691db))


### Bug Fixes

* **dev-flow-support:** carry an absent merge-base policy through step 0, integration and the exit engine ([#1381](https://github.com/evanharmon1/harmon-devkit/issues/1381)) ([0c11b67](https://github.com/evanharmon1/harmon-devkit/commit/0c11b67b4bb830b2a62951b8a8f41b65f18a7472))

## [0.56.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.55.0...v0.56.0) (2026-10-12)


### Features

* **implement:** record the implementing model on the pull request and the issue ([#1363](https://github.com/evanharmon1/harmon-devkit/issues/1363)) ([19a7735](https://github.com/evanharmon1/harmon-devkit/commit/19a77356469ba6aa006b961b79748922ab5554d4))
* **integrate:** catch a PR up to its base with GitHub update-branch ([#1377](https://github.com/evanharmon1/harmon-devkit/issues/1377)) ([3aee925](https://github.com/evanharmon1/harmon-devkit/commit/3aee9257b58d82e31b4124b5aa796635ce8c31fc))
* **integrate:** let readiness-gate.sh accept a clean checker state without an integrator result ([#1372](https://github.com/evanharmon1/harmon-devkit/issues/1372)) ([593b81d](https://github.com/evanharmon1/harmon-devkit/commit/593b81df6813dd2001f000851e06775a0b6f8a94))
* **orchestrate:** ship tested run-record and plan writers over common-dir state ([#1367](https://github.com/evanharmon1/harmon-devkit/issues/1367)) ([07cf0fb](https://github.com/evanharmon1/harmon-devkit/commit/07cf0fb0d19c627be8fe33be3316564a7fc8baff))


### Bug Fixes

* **codex:** mirror corrected GPT model pins and registry versions ([#1370](https://github.com/evanharmon1/harmon-devkit/issues/1370)) ([e12a250](https://github.com/evanharmon1/harmon-devkit/commit/e12a250e9a9846c80ed1d4f24cb6842d1cf2e1a7))
* **dev-flow-support:** bind split adjudications to issue shape and stage time ([#1373](https://github.com/evanharmon1/harmon-devkit/issues/1373)) ([c026dad](https://github.com/evanharmon1/harmon-devkit/commit/c026daddb0b3fe3631dcff1392971a8400b5d280))

## [0.55.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.54.0...v0.55.0) (2026-10-11)


### Features

* **agent-registry:** mirror model lines with versions and per-harness effort levels ([#1355](https://github.com/evanharmon1/harmon-devkit/issues/1355)) ([341f7db](https://github.com/evanharmon1/harmon-devkit/commit/341f7db2a6c898d91916e11cf2df7b1029b66233))


### Bug Fixes

* **dev-flow-support:** make the absent policy and registry fallback determinate ([#1361](https://github.com/evanharmon1/harmon-devkit/issues/1361)) ([e4d7f7a](https://github.com/evanharmon1/harmon-devkit/commit/e4d7f7ae11bad7429312e63d8dd5aae0fe7abd98))
* **gemini:** keep Gemini Code Assist on request and stop its PR-open reviews ([#1354](https://github.com/evanharmon1/harmon-devkit/issues/1354)) ([87ba690](https://github.com/evanharmon1/harmon-devkit/commit/87ba690aa5dcd4398c3c75f002f2d993392ff546))
* **standardize-repo:** describe the template-owned pnpm security-floor block and the widened Renovate rule ([#1352](https://github.com/evanharmon1/harmon-devkit/issues/1352)) ([033bc92](https://github.com/evanharmon1/harmon-devkit/commit/033bc92102e3f671ba81cc1c9baa83e630851680)), closes [#1346](https://github.com/evanharmon1/harmon-devkit/issues/1346)

## [0.54.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.53.0...v0.54.0) (2026-10-10)


### Features

* **integrate:** enforce integration-stage convergence in the integrate skill and the exit engine ([#1331](https://github.com/evanharmon1/harmon-devkit/issues/1331)) ([620738b](https://github.com/evanharmon1/harmon-devkit/commit/620738beee6b8edd165a742c322abce0b6568bc7))


### Bug Fixes

* **dev-flow-support:** add the absent merge-base policy flag and usage exits for bad tier options ([#1343](https://github.com/evanharmon1/harmon-devkit/issues/1343)) ([199a3be](https://github.com/evanharmon1/harmon-devkit/commit/199a3bef23118c01ea9f7bb305a09928fccc909b))
* **dev-flow-support:** bind step 0 to the validated remote and stop the tier recipe on translation failure ([#1333](https://github.com/evanharmon1/harmon-devkit/issues/1333)) ([fdc4a95](https://github.com/evanharmon1/harmon-devkit/commit/fdc4a958720e362b0504868838c26944df842227))
* **dev-flow-support:** read organization Risk and Complexity only from fields ([#1341](https://github.com/evanharmon1/harmon-devkit/issues/1341)) ([021a84a](https://github.com/evanharmon1/harmon-devkit/commit/021a84ac1dd4f5a6fe9980d42ba46f0a7615e512))
* **dev-flow-support:** resolve after the base fetch, record lane profiles, skip an absent registry ([#1342](https://github.com/evanharmon1/harmon-devkit/issues/1342)) ([71a9a26](https://github.com/evanharmon1/harmon-devkit/commit/71a9a26120b6ef01e58e85bee6842c3ca0a9235d))
* **review:** keep round-push's replace-ref suppression out of the gate and push it runs ([#1340](https://github.com/evanharmon1/harmon-devkit/issues/1340)) ([e05349f](https://github.com/evanharmon1/harmon-devkit/commit/e05349f7f6a6e5ba6cc9bc9152e6b780c8b8fa40)), closes [#1310](https://github.com/evanharmon1/harmon-devkit/issues/1310)
* **triage:** post overflowing removal records as report comments ([#1336](https://github.com/evanharmon1/harmon-devkit/issues/1336)) ([0cb22fd](https://github.com/evanharmon1/harmon-devkit/commit/0cb22fd4233e0f2fed5a01adfd91d17663e3cc9e))
* **triage:** re-add human when its removal guards stop holding during the edit ([#1344](https://github.com/evanharmon1/harmon-devkit/issues/1344)) ([a11f1c3](https://github.com/evanharmon1/harmon-devkit/commit/a11f1c35f121930ac7de463a3c3cc6f22319fa78))

## [0.53.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.52.0...v0.53.0) (2026-10-09)


### Features

* **triage:** remove the human label when the work no longer qualifies ([#1314](https://github.com/evanharmon1/harmon-devkit/issues/1314)) ([df49f39](https://github.com/evanharmon1/harmon-devkit/commit/df49f39fc0acf7c57d32ee3069e009385f4e3977))


### Bug Fixes

* **breakdown:** restore unconditional family-id uniqueness in label discovery ([#1313](https://github.com/evanharmon1/harmon-devkit/issues/1313)) ([2222720](https://github.com/evanharmon1/harmon-devkit/commit/2222720f1e99302f1669e01f197728864d4161fe))
* **dev-flow-exit:** count consecutive clean rounds across fix-moved heads ([#1311](https://github.com/evanharmon1/harmon-devkit/issues/1311)) ([c76829f](https://github.com/evanharmon1/harmon-devkit/commit/c76829f7912c29f2d5d835fdc6ab294f22ad7b39))
* **dev-flow-support:** port policy path and tier evidence fixes ([#1319](https://github.com/evanharmon1/harmon-devkit/issues/1319)) ([3981759](https://github.com/evanharmon1/harmon-devkit/commit/3981759c4df622deda92cf59d281eb955418d492))
* **dev-flow-support:** refuse a policy path through a dangling directory symlink ([#1323](https://github.com/evanharmon1/harmon-devkit/issues/1323)) ([83326d6](https://github.com/evanharmon1/harmon-devkit/commit/83326d61f08324a7a596082ecdbaf646dc390454))
* **integrate:** guard the Codex trigger in the broker so it can be one literal command ([#1330](https://github.com/evanharmon1/harmon-devkit/issues/1330)) ([10c1670](https://github.com/evanharmon1/harmon-devkit/commit/10c1670efa2cbddb6d2a0fb803c0f600473f133e))
* **integrate:** sweep the whole class once a second finding of the same kind appears ([#1318](https://github.com/evanharmon1/harmon-devkit/issues/1318)) ([b4fd749](https://github.com/evanharmon1/harmon-devkit/commit/b4fd7498af27771f140827b60c76ca8cdb6da291))
* **labels:** say agents write the derived Tier in the tier family's registry entry ([#1316](https://github.com/evanharmon1/harmon-devkit/issues/1316)) ([0a8af12](https://github.com/evanharmon1/harmon-devkit/commit/0a8af12b300f240e75759e2fd7eab91ddd518a40))
* **track-work:** accept a host-qualified repository in the metadata preflight ([#1324](https://github.com/evanharmon1/harmon-devkit/issues/1324)) ([2d1afd8](https://github.com/evanharmon1/harmon-devkit/commit/2d1afd8429a1c8b912563e3c9f393a0ed90a1c4b))
* **track-work:** derive required axes from the manifest and validate the filing marker ([#1307](https://github.com/evanharmon1/harmon-devkit/issues/1307)) ([f2d3340](https://github.com/evanharmon1/harmon-devkit/commit/f2d3340d7f18ebc5a9428ddea7c09c2b652c3cc3))
* **triage:** restore the Tier when tier:pinned lands during the label edit ([#1325](https://github.com/evanharmon1/harmon-devkit/issues/1325)) ([bf41964](https://github.com/evanharmon1/harmon-devkit/commit/bf41964a512beaa61ba51c6ff753af6a413abc66))
* **triage:** say that work no automated check can prove rates higher Complexity ([#1320](https://github.com/evanharmon1/harmon-devkit/issues/1320)) ([dac11aa](https://github.com/evanharmon1/harmon-devkit/commit/dac11aaba7f045376b881d0dca74897fbeaa6692))

## [0.52.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.51.0...v0.52.0) (2026-10-07)


### Features

* **breakdown:** propose impact, risk and complexity per chunk and drop suggest from the vocabulary ([#1302](https://github.com/evanharmon1/harmon-devkit/issues/1302)) ([c362d6f](https://github.com/evanharmon1/harmon-devkit/commit/c362d6f609914fa84ce8fc2dd7b725e1d24b7fe8))
* **track-work:** require full classification on agent-authored issues at creation ([#1294](https://github.com/evanharmon1/harmon-devkit/issues/1294)) ([579d56c](https://github.com/evanharmon1/harmon-devkit/commit/579d56c495add67a8df3c7e427a8b912e36dbaf0))
* **triage:** decide the human label at triage and at filing ([#1304](https://github.com/evanharmon1/harmon-devkit/issues/1304)) ([e8fc4a8](https://github.com/evanharmon1/harmon-devkit/commit/e8fc4a84773ff4858285ea06fbec1d309776787a))
* **triage:** set impact, risk, complexity and priority (AI) and derive the tier in triage-apply ([#1275](https://github.com/evanharmon1/harmon-devkit/issues/1275)) ([975de6c](https://github.com/evanharmon1/harmon-devkit/commit/975de6cde6421415db2cad8133e4f9dc774aabc0))


### Bug Fixes

* **groom:** require Layer in the shared conformance check like Area and Domain ([#1301](https://github.com/evanharmon1/harmon-devkit/issues/1301)) ([796ec54](https://github.com/evanharmon1/harmon-devkit/commit/796ec54a282964ad2d2f387e4b4c65abe1f36788))
* **standardize-repo:** sweep catalog and mode-guide drift against the template ([#1295](https://github.com/evanharmon1/harmon-devkit/issues/1295)) ([9c13e25](https://github.com/evanharmon1/harmon-devkit/commit/9c13e258d355e98ca3ad0d9e60109fa559b711d1))
* **triage:** stop flagging tier-missing when no Tier can be derived ([#1306](https://github.com/evanharmon1/harmon-devkit/issues/1306)) ([8bba6f3](https://github.com/evanharmon1/harmon-devkit/commit/8bba6f352578f286d8bc0f8d519ffffa483b84ce))

## [0.51.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.50.0...v0.51.0) (2026-10-04)


### Features

* **dev-flow-support:** vendor the derived tier, pin and adaptive retirement into the reader ([#1263](https://github.com/evanharmon1/harmon-devkit/issues/1263)) ([ec32da8](https://github.com/evanharmon1/harmon-devkit/commit/ec32da8ef0829851a9f01a1d7ca041d9f6f6df43))

## [0.50.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.49.0...v0.50.0) (2026-10-03)


### Features

* **skills:** vendor ce-code-review skill from compound-engineering-plugin ([#1244](https://github.com/evanharmon1/harmon-devkit/issues/1244)) ([20d5eb5](https://github.com/evanharmon1/harmon-devkit/commit/20d5eb534d66aeeb4138ed8e708504294def1212)), closes [#1243](https://github.com/evanharmon1/harmon-devkit/issues/1243)
* **triage:** add the long-form classification and priority rubrics ([#1259](https://github.com/evanharmon1/harmon-devkit/issues/1259)) ([31b81d5](https://github.com/evanharmon1/harmon-devkit/commit/31b81d50f7e789e2878e4e1f60540c89addbc5f2))


### Bug Fixes

* **claim:** normalise trailing newlines on claim record compare ([#1238](https://github.com/evanharmon1/harmon-devkit/issues/1238)) ([cef0b00](https://github.com/evanharmon1/harmon-devkit/commit/cef0b00b98be709e51beec239fd5efaaed613955))

## [0.49.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.48.0...v0.49.0) (2026-09-28)


### Features

* **skills:** route human-only work to (HUMAN)/(QA) collector issues ([#1230](https://github.com/evanharmon1/harmon-devkit/issues/1230)) ([849d293](https://github.com/evanharmon1/harmon-devkit/commit/849d293a65d7fd14e153f1b5bf4ce71d715d785d))

## [0.48.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.47.0...v0.48.0) (2026-09-28)


### Features

* **skills:** allow agents to invoke claim skill without confirmation ([#1221](https://github.com/evanharmon1/harmon-devkit/issues/1221)) ([94421dd](https://github.com/evanharmon1/harmon-devkit/commit/94421dd88ec3a5f70c699585e01705f297dcc540))


### Bug Fixes

* **integrate:** wait out a lagging PR head at reserve; fail closed on a base retarget ([#1212](https://github.com/evanharmon1/harmon-devkit/issues/1212)) ([6883553](https://github.com/evanharmon1/harmon-devkit/commit/68835536071e42aa2df792cee037533179dff875))
* **orchestrate:** unit-safe lane and CI waits; non-interactive lane merges ([#1209](https://github.com/evanharmon1/harmon-devkit/issues/1209)) ([91d73ab](https://github.com/evanharmon1/harmon-devkit/commit/91d73aba4779f54e9c88a25d64f59f1209c397cd))
* **skills:** make two skill test suites hermetic for root and env-injected git config ([#1198](https://github.com/evanharmon1/harmon-devkit/issues/1198)) ([4a3700b](https://github.com/evanharmon1/harmon-devkit/commit/4a3700b8fea6e28d5ff63335401a8a6568705dcd))
* **skills:** retire OpenSpec from the integrate and groom skills ([#1204](https://github.com/evanharmon1/harmon-devkit/issues/1204)) ([81480b5](https://github.com/evanharmon1/harmon-devkit/commit/81480b50f843fbcfd118ad7ed378a8f4999dd0a7))

## [0.47.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.46.0...v0.47.0) (2026-09-24)


### Features

* **dev-flow:** vendor the v2 runtime with the skills as dev-flow-support ([#1108](https://github.com/evanharmon1/harmon-devkit/issues/1108)) ([93fd90f](https://github.com/evanharmon1/harmon-devkit/commit/93fd90fc0df371edda280fcb84e288fa84896903))
* **groom:** redesign the report and link its sections together ([#1101](https://github.com/evanharmon1/harmon-devkit/issues/1101)) ([af22980](https://github.com/evanharmon1/harmon-devkit/commit/af229809b41624d982fd9313902c1c251a7f77fc))
* **integrate:** carry a clean verdict across a base catch-up when the change is provably unchanged ([#1163](https://github.com/evanharmon1/harmon-devkit/issues/1163)) ([26ff601](https://github.com/evanharmon1/harmon-devkit/commit/26ff6016a008c134d009a10ebb474ab07f14f22f))
* **integrate:** stop charging the integration cap for base-merge-only review cycles ([#1135](https://github.com/evanharmon1/harmon-devkit/issues/1135)) ([4531788](https://github.com/evanharmon1/harmon-devkit/commit/453178811869eaa28909b3c899c40e19e906c5bc))
* **skills:** ship the implementer brief template and the one delegation contract ([#1138](https://github.com/evanharmon1/harmon-devkit/issues/1138)) ([fcf31d2](https://github.com/evanharmon1/harmon-devkit/commit/fcf31d21ddc783a8f11f59c1ac7f1df5c9371241))


### Bug Fixes

* **devcontainer:** relax protect-files to credential-shaped paths only ([#1095](https://github.com/evanharmon1/harmon-devkit/issues/1095)) ([212c2b6](https://github.com/evanharmon1/harmon-devkit/commit/212c2b61ea31ccd81493ab34006ab8f77698b537))
* **integrate:** classify every Codex reply shape the current-head checker has met in practice ([#1125](https://github.com/evanharmon1/harmon-devkit/issues/1125)) ([bd20c2a](https://github.com/evanharmon1/harmon-devkit/commit/bd20c2a2c3442bfee354e7aace5a8df9f2a6c186))
* **integrate:** fail the readiness gate when a claimed closing keyword has no closing-issue linkage ([#1137](https://github.com/evanharmon1/harmon-devkit/issues/1137)) ([89f344d](https://github.com/evanharmon1/harmon-devkit/commit/89f344db35f33622e3b08416174c6d893e34988d))
* **integrate:** gate on behind_by, reconcile the base once, and name the merge direction ([#1123](https://github.com/evanharmon1/harmon-devkit/issues/1123)) ([e763ebc](https://github.com/evanharmon1/harmon-devkit/commit/e763ebc6379c3fe4f061609b919ff50550924640))
* let test-integrate-codex pass the settle timestamp on macOS ([#1144](https://github.com/evanharmon1/harmon-devkit/issues/1144)) ([61b91cb](https://github.com/evanharmon1/harmon-devkit/commit/61b91cb436058851749cabecb5306788571848d9))
* **orchestrator:** retry transient GitHub read failures in lane-watch with bounded backoff ([#1102](https://github.com/evanharmon1/harmon-devkit/issues/1102)) ([3760968](https://github.com/evanharmon1/harmon-devkit/commit/3760968b9bd25e54177841219daab165c609b167)), closes [#1041](https://github.com/evanharmon1/harmon-devkit/issues/1041)
* **skills:** load the shared conformance projection without a nested include ([#1100](https://github.com/evanharmon1/harmon-devkit/issues/1100)) ([b90cd85](https://github.com/evanharmon1/harmon-devkit/commit/b90cd85c395b4774573504c91e128cc5444d78e6))
* **skills:** state the stage-exit, sequencing, and CI-concluded rules at the point of use ([#1116](https://github.com/evanharmon1/harmon-devkit/issues/1116)) ([12bbde1](https://github.com/evanharmon1/harmon-devkit/commit/12bbde114720c77cd0faf890967e7545d9e8b583)), closes [#918](https://github.com/evanharmon1/harmon-devkit/issues/918)

## [0.46.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.45.0...v0.46.0) (2026-09-19)


### Features

* **groom:** preserve retitle wording and document frontier fanout model ([#1059](https://github.com/evanharmon1/harmon-devkit/issues/1059), [#1065](https://github.com/evanharmon1/harmon-devkit/issues/1065)) ([#1089](https://github.com/evanharmon1/harmon-devkit/issues/1089)) ([ce04391](https://github.com/evanharmon1/harmon-devkit/commit/ce043917e13b80780d7c4098f5087ef062646157))
* **groom:** report redesign, ranking rules & spec proposals ([#1061](https://github.com/evanharmon1/harmon-devkit/issues/1061), [#1062](https://github.com/evanharmon1/harmon-devkit/issues/1062), [#1063](https://github.com/evanharmon1/harmon-devkit/issues/1063)) ([#1090](https://github.com/evanharmon1/harmon-devkit/issues/1090)) ([da66479](https://github.com/evanharmon1/harmon-devkit/commit/da664792e190e5bf5deffa136ee8aea39477b15c))
* **groom:** run triage and track-work conformance in audit and share assets ([#1064](https://github.com/evanharmon1/harmon-devkit/issues/1064)) ([#1091](https://github.com/evanharmon1/harmon-devkit/issues/1091)) ([75df62b](https://github.com/evanharmon1/harmon-devkit/commit/75df62bc0eae4afa3d761f7e673f5e28fe0e55ca))
* **orchestrator:** add a dispatch-time planning step that emits a schema-bound plan.json ([#1005](https://github.com/evanharmon1/harmon-devkit/issues/1005)) ([f8de702](https://github.com/evanharmon1/harmon-devkit/commit/f8de702826e7bc66b75dbdce423acb79d61836c9))
* **orchestrator:** gate the ready report on a positive post-promotion watch close ([#1043](https://github.com/evanharmon1/harmon-devkit/issues/1043)) ([046aaaf](https://github.com/evanharmon1/harmon-devkit/commit/046aaafd13274d573dc51379fe62eb169d590676))
* **skills:** add the groom skill for backlog audit, apply, and decisions ([#1032](https://github.com/evanharmon1/harmon-devkit/issues/1032)) ([c2863df](https://github.com/evanharmon1/harmon-devkit/commit/c2863dfcb122b6670599c1c023bc254a9029e50c))
* **skills:** rename orchestrator skill to orchestrate ([#1094](https://github.com/evanharmon1/harmon-devkit/issues/1094)) ([1719114](https://github.com/evanharmon1/harmon-devkit/commit/17191141f55db4fb285e638aa6af808ed4455dc6))
* **standardize-repo:** support index.md documentation landing pages ([#1092](https://github.com/evanharmon1/harmon-devkit/issues/1092)) ([ce66162](https://github.com/evanharmon1/harmon-devkit/commit/ce6616228428957de3c6730f178d1c681efe31fe))


### Bug Fixes

* **integrate:** anchor prior-trigger detection to server timestamps and harden result ordering ([#1027](https://github.com/evanharmon1/harmon-devkit/issues/1027)) ([0d79b4c](https://github.com/evanharmon1/harmon-devkit/commit/0d79b4cdba82a27a6b5af57fa5c6de1afb62905a))
* **integrate:** bind Codex results to the attempt that requested them and report stale locks ([#988](https://github.com/evanharmon1/harmon-devkit/issues/988)) ([1f82f99](https://github.com/evanharmon1/harmon-devkit/commit/1f82f992b64e86a184163b06c3cc9dc1c789a42a))
* **integrate:** detect prior same-head triggers on reconstruct and order top-level and empty-body results ([#1013](https://github.com/evanharmon1/harmon-devkit/issues/1013)) ([7bcc270](https://github.com/evanharmon1/harmon-devkit/commit/7bcc270d8a9558be1b372d61e1ffffbe7cc86492))
* **orchestrator:** match literal fence paths, derive the base from the target remote, and accept quoted keys ([#1038](https://github.com/evanharmon1/harmon-devkit/issues/1038)) ([373d68c](https://github.com/evanharmon1/harmon-devkit/commit/373d68c9b5ca7e856762906bae60b50a5aae95a1))
* **orchestrator:** reject backdated expansions, pin policy across plan revisions, and constrain run ids ([#1028](https://github.com/evanharmon1/harmon-devkit/issues/1028)) ([5ce8e48](https://github.com/evanharmon1/harmon-devkit/commit/5ce8e48933c225468c995582899613ac140ef8b7))
* **retro:** read local run records through the exit engine's CLI instead of its helpers ([#1031](https://github.com/evanharmon1/harmon-devkit/issues/1031)) ([159977f](https://github.com/evanharmon1/harmon-devkit/commit/159977f59d39dd087cb3c7a602a242b6db33480d))
* **retro:** reconstruct runs from the evidence-marker grammar and a local record directory ([#991](https://github.com/evanharmon1/harmon-devkit/issues/991)) ([f21d413](https://github.com/evanharmon1/harmon-devkit/commit/f21d4138cca443d03df9f4f02d4dc9d010f999d4))
* **review:** validate stage-advance candidates with --receipts strict mode ([#1018](https://github.com/evanharmon1/harmon-devkit/issues/1018)) ([00579d7](https://github.com/evanharmon1/harmon-devkit/commit/00579d7cb3574f3111c66e074c2787eb39010084))
* **review:** write schema-shaped stage transitions on stage advance ([#965](https://github.com/evanharmon1/harmon-devkit/issues/965)) ([94d7009](https://github.com/evanharmon1/harmon-devkit/commit/94d7009f17335175888da594a00e6ab67654767a))
* **schemas:** define the receipts sequence in run.schema.json ([#1000](https://github.com/evanharmon1/harmon-devkit/issues/1000)) ([fee2fcb](https://github.com/evanharmon1/harmon-devkit/commit/fee2fcb643d55b5e73f97c0a2c6ce6972fb3a6ec))
* **skills:** grant the headless triage and groom workers Edit(path) so scratch writes are honored ([#1084](https://github.com/evanharmon1/harmon-devkit/issues/1084)) ([07fbe6f](https://github.com/evanharmon1/harmon-devkit/commit/07fbe6f155c8828a2b974cbd7098f4acff438d0d))
* **skills:** groom fan-out subagents default to the frontier model tier ([#1045](https://github.com/evanharmon1/harmon-devkit/issues/1045)) ([218ce03](https://github.com/evanharmon1/harmon-devkit/commit/218ce037e8a369d818f658f590cc368f993dfdee))
* **tests:** make the consumer-pin-audit, groom-skill, and lane-fences suites pass on macOS ([#1083](https://github.com/evanharmon1/harmon-devkit/issues/1083)) ([b962281](https://github.com/evanharmon1/harmon-devkit/commit/b962281ade8285b24aed672b5cc496af48d03e6d))

## [0.45.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.44.0...v0.45.0) (2026-09-14)


### Features

* **backend:** vendor official Convex agent skills from get-convex ([#943](https://github.com/evanharmon1/harmon-devkit/issues/943)) ([ec246e2](https://github.com/evanharmon1/harmon-devkit/commit/ec246e24016e3bc8d561e1e1caadc9a63cb29a0f))
* **dev-flow:** add the brief envelope schema and bind the spec and skill contracts to it ([#964](https://github.com/evanharmon1/harmon-devkit/issues/964)) ([9a4c043](https://github.com/evanharmon1/harmon-devkit/commit/9a4c043817cc0a97e2de1f3416bafc95b3303499))
* **integrate:** drive a cloud cycle per configured PR-side finder ([#804](https://github.com/evanharmon1/harmon-devkit/issues/804)) ([#946](https://github.com/evanharmon1/harmon-devkit/issues/946)) ([9f61ff4](https://github.com/evanharmon1/harmon-devkit/commit/9f61ff49f23d53e00bd59fb311b670dc485f79df))
* **orchestrator:** define lane fences with a dependency scan and a pre-gate subset check ([#984](https://github.com/evanharmon1/harmon-devkit/issues/984)) ([b131dba](https://github.com/evanharmon1/harmon-devkit/commit/b131dba3ac922390b4354e8632c361e095125e57))
* **orchestrator:** ship persistent lane watcher ([#963](https://github.com/evanharmon1/harmon-devkit/issues/963)) ([8e10734](https://github.com/evanharmon1/harmon-devkit/commit/8e10734f0b15672bc7aa7d3c67fcb1580b0c8302))
* **orchestrator:** ship policy-bound lane brief template ([#954](https://github.com/evanharmon1/harmon-devkit/issues/954)) ([008138e](https://github.com/evanharmon1/harmon-devkit/commit/008138e4a9b9a3f2322fde01bb813c015612f978))
* **skills:** make breakdown model-invocable ([#945](https://github.com/evanharmon1/harmon-devkit/issues/945)) ([f0aade7](https://github.com/evanharmon1/harmon-devkit/commit/f0aade7e671d40d36c1f0f0003fb88928932407b))


### Bug Fixes

* **agent-registry:** refresh model inventory ([#947](https://github.com/evanharmon1/harmon-devkit/issues/947)) ([878a08b](https://github.com/evanharmon1/harmon-devkit/commit/878a08bfcbcda2d55e4b86948f29b9a2482e31f6))
* **dev-flow-stats:** bound gh output buffers and look runs up by id instead of listing every issue ([#967](https://github.com/evanharmon1/harmon-devkit/issues/967)) ([3f6e4c1](https://github.com/evanharmon1/harmon-devkit/commit/3f6e4c13e332fcaec39bc9249335161d2175d4d8))
* **orchestrator:** carry the head OID in lane-watch PR snapshots and key activity on updated_at ([#989](https://github.com/evanharmon1/harmon-devkit/issues/989)) ([0f1220b](https://github.com/evanharmon1/harmon-devkit/commit/0f1220b7d88a6a2649da58d45e600ca6e3de6b03))
* **retro:** discover runs through non-closing references and body run ids ([#982](https://github.com/evanharmon1/harmon-devkit/issues/982)) ([e61f545](https://github.com/evanharmon1/harmon-devkit/commit/e61f5450ea0c532c44994358627ed7e0f0c29b26))
* **template:** update harmon-init to v4.43.3 ([#956](https://github.com/evanharmon1/harmon-devkit/issues/956)) ([2c0d5ed](https://github.com/evanharmon1/harmon-devkit/commit/2c0d5edadd70827a66ec07d5fd4144e340d8ab43))
* **track-work:** enforce 100 soft and 120 hard issue title limits with never-truncate remedy ([#983](https://github.com/evanharmon1/harmon-devkit/issues/983)) ([9cb8d05](https://github.com/evanharmon1/harmon-devkit/commit/9cb8d05e169a10ce798344dce9099518ed62e827))

## [0.44.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.43.0...v0.44.0) (2026-09-13)


### Features

* **labels:** generate tier:&lt;role&gt;:&lt;tier&gt; labels from agent registry ([#931](https://github.com/evanharmon1/harmon-devkit/issues/931)) ([c82f3a8](https://github.com/evanharmon1/harmon-devkit/commit/c82f3a866300ba3b76c4078154da752d42a53ddf))
* **registry:** detect cross-anchor severity_map shadows ([#929](https://github.com/evanharmon1/harmon-devkit/issues/929)) ([500cb53](https://github.com/evanharmon1/harmon-devkit/commit/500cb53e9833c5f272a1a243a84bbcbae4af52d3)), closes [#893](https://github.com/evanharmon1/harmon-devkit/issues/893)
* **skills:** route orchestrated lanes through /review + /integrate for v2 evidence ([#932](https://github.com/evanharmon1/harmon-devkit/issues/932)) ([a132588](https://github.com/evanharmon1/harmon-devkit/commit/a132588e743239a453e1f4bc094ce8231be2da25))


### Bug Fixes

* **review:** harden sandbox probe, env shebang parsing, and SIGPIPE fixture ([#937](https://github.com/evanharmon1/harmon-devkit/issues/937)) ([6c0e2a6](https://github.com/evanharmon1/harmon-devkit/commit/6c0e2a6ad2d2a0cfaba588cd43e6ce58858dc478))
* **tasks:** add verify × test dedupe regression guard ([#924](https://github.com/evanharmon1/harmon-devkit/issues/924)) ([3c5f1a8](https://github.com/evanharmon1/harmon-devkit/commit/3c5f1a8f5ac02b900a4e9ab2d2fefbd4e84507f5))
* **tests:** clear inherited HARMON_BOT_AUTONOMY_ANTIGRAVITY in disabled-path tests ([#923](https://github.com/evanharmon1/harmon-devkit/issues/923)) ([af90aaf](https://github.com/evanharmon1/harmon-devkit/commit/af90aaf3b9357f3edef79153b9c6569355c88d69)), closes [#888](https://github.com/evanharmon1/harmon-devkit/issues/888)

## [0.43.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.42.0...v0.43.0) (2026-09-12)


### Features

* **schemas:** add --receipts strict mode to validate-result-schemas ([#914](https://github.com/evanharmon1/harmon-devkit/issues/914)) ([560cd83](https://github.com/evanharmon1/harmon-devkit/commit/560cd834c352746f4460d7685449cfffb3ae8bf5))
* **skills:** add official herdr skill category ([#915](https://github.com/evanharmon1/harmon-devkit/issues/915)) ([c5e4c56](https://github.com/evanharmon1/harmon-devkit/commit/c5e4c56127850c593de5630db239dcab57a8be30))

## [0.42.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.41.1...v0.42.0) (2026-09-12)


### Features

* **devflow:** persist effective finder set as run evidence ([#906](https://github.com/evanharmon1/harmon-devkit/issues/906)) ([98cf6c4](https://github.com/evanharmon1/harmon-devkit/commit/98cf6c4e53710420fcc62adf26e9a39e9a91f560))


### Bug Fixes

* **devflow:** align monitor trust checks with registry contract ([#896](https://github.com/evanharmon1/harmon-devkit/issues/896)) ([54a9f86](https://github.com/evanharmon1/harmon-devkit/commit/54a9f86d7aae4d0e33bb9c1db3a3b2fcfb5bd68a))
* **devflow:** correct three wrong-verdict bugs in consumer-pin-audit ([#897](https://github.com/evanharmon1/harmon-devkit/issues/897)) ([51f4666](https://github.com/evanharmon1/harmon-devkit/commit/51f4666f508943f47033f260567ecbef24d20905))
* **devflow:** harden consumer-pin-audit against seven open defects ([#905](https://github.com/evanharmon1/harmon-devkit/issues/905)) ([de7c0d4](https://github.com/evanharmon1/harmon-devkit/commit/de7c0d4f33d6e02400318ac7e9a5e5d046991e34))
* **devflow:** harden consumer-pin-audit input validation ([#889](https://github.com/evanharmon1/harmon-devkit/issues/889)) ([ecc24d9](https://github.com/evanharmon1/harmon-devkit/commit/ecc24d92a86f9904ad18e3b31dc0bfac473bce3c))
* **devflow:** stop counting confidence finders against breadth envelope ([#900](https://github.com/evanharmon1/harmon-devkit/issues/900)) ([3d5060c](https://github.com/evanharmon1/harmon-devkit/commit/3d5060c04d062bf9f6f728876f480a82030fcb33)), closes [#807](https://github.com/evanharmon1/harmon-devkit/issues/807)
* **hooks:** replace SIGPIPE-vulnerable pipelines with herestrings ([#895](https://github.com/evanharmon1/harmon-devkit/issues/895)) ([f159c6b](https://github.com/evanharmon1/harmon-devkit/commit/f159c6b7377541aa5cdfd7dfcb4b96768a048ada)), closes [#822](https://github.com/evanharmon1/harmon-devkit/issues/822) [#689](https://github.com/evanharmon1/harmon-devkit/issues/689)
* make agent isolation optional ([#886](https://github.com/evanharmon1/harmon-devkit/issues/886)) ([9d5948e](https://github.com/evanharmon1/harmon-devkit/commit/9d5948e1586f70c9e7c4a666445a719788ea5032))
* **registry:** reject shadowed severity rules and invalid regex signals ([#891](https://github.com/evanharmon1/harmon-devkit/issues/891)) ([ac260f7](https://github.com/evanharmon1/harmon-devkit/commit/ac260f707c93965e3c975be1f9e14723c7773738))
* restrict Codex judgment-role capabilities ([#884](https://github.com/evanharmon1/harmon-devkit/issues/884)) ([1d2123d](https://github.com/evanharmon1/harmon-devkit/commit/1d2123d67c4c63bebc205587271b9667a3631b53))
* **review:** harden finder-normalization decoder evidence binding ([#894](https://github.com/evanharmon1/harmon-devkit/issues/894)) ([b32b733](https://github.com/evanharmon1/harmon-devkit/commit/b32b733e368ec65b652e1a844d342c4a5770cd34))
* **review:** harden sandbox scope binding and submodule checks ([#890](https://github.com/evanharmon1/harmon-devkit/issues/890)) ([9edad16](https://github.com/evanharmon1/harmon-devkit/commit/9edad1637731d2b62ff30b7f854e22bdd9db8d87))
* **tasks:** de-duplicate test suites that task verify runs twice ([#903](https://github.com/evanharmon1/harmon-devkit/issues/903)) ([19c0966](https://github.com/evanharmon1/harmon-devkit/commit/19c09664fcef7b417e204176d5f2f15de468e978)), closes [#823](https://github.com/evanharmon1/harmon-devkit/issues/823)

## [0.41.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.41.0...v0.41.1) (2026-09-09)


### Bug Fixes

* **skills:** close Chromium in measure-rendered-contrast on throw ([#337](https://github.com/evanharmon1/harmon-devkit/issues/337)) ([f80b5c5](https://github.com/evanharmon1/harmon-devkit/commit/f80b5c5aa1376693f3f1ead7370443d209e1e27d))

## [0.41.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.40.0...v0.41.0) (2026-09-09)


### Features

* **devflow:** ship the stage skills as v2-only with a consumer pin audit ([#818](https://github.com/evanharmon1/harmon-devkit/issues/818)) ([2c03038](https://github.com/evanharmon1/harmon-devkit/commit/2c03038e398b626bdd8bf62a2b11b624fd755b20)), closes [#604](https://github.com/evanharmon1/harmon-devkit/issues/604)


### Bug Fixes

* **template:** update harmon-init to v4.43.0 ([#862](https://github.com/evanharmon1/harmon-devkit/issues/862)) ([34cea5a](https://github.com/evanharmon1/harmon-devkit/commit/34cea5afc28ebaaa4ebf03422ffdf9c86835dd12))
* **track-work:** keep release-claim.sh jq inputs off argv ([#868](https://github.com/evanharmon1/harmon-devkit/issues/868)) ([48396cd](https://github.com/evanharmon1/harmon-devkit/commit/48396cd970e95dd2bfd364b271bce07cbcb951b1))
* **track-work:** trust a self-assigned claimant in release-claim.sh ([#869](https://github.com/evanharmon1/harmon-devkit/issues/869)) ([7431cb3](https://github.com/evanharmon1/harmon-devkit/commit/7431cb3868a55c487962b43a72ca10b12b0cd2a6))

## [0.40.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.39.0...v0.40.0) (2026-09-07)


### Features

* **agent-registry:** add the trusted-orchestrator actor allowlist, pinned per write ([#797](https://github.com/evanharmon1/harmon-devkit/issues/797)) ([5f1ebb8](https://github.com/evanharmon1/harmon-devkit/commit/5f1ebb837c040efa7a08264f680dd961b143345f))
* **dev-flow:** add deterministic renderer and PR-body publisher ([#719](https://github.com/evanharmon1/harmon-devkit/issues/719)) ([6450a9b](https://github.com/evanharmon1/harmon-devkit/commit/6450a9b52c8eb7f06602d37a30250c9fb9bd5e19))
* **dev-flow:** add dev-flow-stats.mjs evidence/metrics harvester ([#751](https://github.com/evanharmon1/harmon-devkit/issues/751)) ([f411de6](https://github.com/evanharmon1/harmon-devkit/commit/f411de6ff78ee9f3fa713c53942f061c3ca106fd))
* **dev-flow:** add the integrator agent and /integrate skill for [#639](https://github.com/evanharmon1/harmon-devkit/issues/639) ([#758](https://github.com/evanharmon1/harmon-devkit/issues/758)) ([8051003](https://github.com/evanharmon1/harmon-devkit/commit/805100330dac961bc6a7aa73cb47ad9df4f3eb8f))
* **dev-flow:** add the split strategy for a non-converging review cycle ([#852](https://github.com/evanharmon1/harmon-devkit/issues/852)) ([a71ea3e](https://github.com/evanharmon1/harmon-devkit/commit/a71ea3e8976e27610b3cfab9226a643270e17d2f)), closes [#747](https://github.com/evanharmon1/harmon-devkit/issues/747)
* **devflow:** add .devflow.toml v2 reader and confidence-stage exit computation ([#720](https://github.com/evanharmon1/harmon-devkit/issues/720)) ([b5ef93c](https://github.com/evanharmon1/harmon-devkit/commit/b5ef93c55b9769a088b40288876b7fcd52270ea9))
* **devflow:** add diff-aware round-push broker for dev-flow-v2 ([#748](https://github.com/evanharmon1/harmon-devkit/issues/748)) ([3664539](https://github.com/evanharmon1/harmon-devkit/commit/3664539a57df5d20f080abe5c5cab02c5e1ae48f))
* **devflow:** add review orchestration ([#768](https://github.com/evanharmon1/harmon-devkit/issues/768)) ([f058ebd](https://github.com/evanharmon1/harmon-devkit/commit/f058ebd90f83be33a68901836601ae9bdc77dde3))
* **registry:** add roles, finders, model tiers, and the challenger result schema ([#713](https://github.com/evanharmon1/harmon-devkit/issues/713)) ([2c5bf75](https://github.com/evanharmon1/harmon-devkit/commit/2c5bf755c3613bc704041e1c4320ea29a758bc6b))
* **retro:** read the run record and round trajectory instead of memory ([#781](https://github.com/evanharmon1/harmon-devkit/issues/781)) ([b96e621](https://github.com/evanharmon1/harmon-devkit/commit/b96e621db9fa5fc041ed783d69143a6cf5520865)), closes [#664](https://github.com/evanharmon1/harmon-devkit/issues/664)
* **review:** run Copilot and CodeRabbit finders alongside Codex ([#814](https://github.com/evanharmon1/harmon-devkit/issues/814)) ([43ad3ff](https://github.com/evanharmon1/harmon-devkit/commit/43ad3ff8808c3dca6c10466417f56424c8155f30)), closes [#796](https://github.com/evanharmon1/harmon-devkit/issues/796)


### Bug Fixes

* **dev-flow:** enforce the run-trajectory receipt invariants from [#685](https://github.com/evanharmon1/harmon-devkit/issues/685) ([#800](https://github.com/evanharmon1/harmon-devkit/issues/800)) ([a3be44a](https://github.com/evanharmon1/harmon-devkit/commit/a3be44aa6b2ee4cceee75c62cc7a3606fd9ebf72))
* **integrate:** name the cancelled-run cases the readiness gate already handles ([#827](https://github.com/evanharmon1/harmon-devkit/issues/827)) ([bdcad77](https://github.com/evanharmon1/harmon-devkit/commit/bdcad77de23781ed8834b7d7f8d543abd849f01d))
* **schemas:** close single-document validator residue from PR [#678](https://github.com/evanharmon1/harmon-devkit/issues/678) cycle 7 ([#740](https://github.com/evanharmon1/harmon-devkit/issues/740)) ([36d4b8c](https://github.com/evanharmon1/harmon-devkit/commit/36d4b8cf06e4c68e07e39c8ce21c38957e8eeac6)), closes [#686](https://github.com/evanharmon1/harmon-devkit/issues/686)
* **schemas:** pad the render fixture's evidence digest to 64 hex characters ([#744](https://github.com/evanharmon1/harmon-devkit/issues/744)) ([b6bf6dc](https://github.com/evanharmon1/harmon-devkit/commit/b6bf6dcacaf4c2268eda74effeee01f6efdbc2e2))
* **shell:** stop `| grep -q` and test reporters reporting success as failure ([#828](https://github.com/evanharmon1/harmon-devkit/issues/828)) ([4e044a4](https://github.com/evanharmon1/harmon-devkit/commit/4e044a43e122d271d804b1fa0cdaebe0fc83696c)), closes [#689](https://github.com/evanharmon1/harmon-devkit/issues/689) [#800](https://github.com/evanharmon1/harmon-devkit/issues/800)
* **shepherd:** scope readiness-gate check-run collapse to superseded runs ([#723](https://github.com/evanharmon1/harmon-devkit/issues/723)) ([c4071b8](https://github.com/evanharmon1/harmon-devkit/commit/c4071b8d840107ba6846bcf6fd61d6c9105ffefe))
* **skills:** make gauntlet, shepherd, implement, kickoff, and triage model-invocable ([#710](https://github.com/evanharmon1/harmon-devkit/issues/710)) ([81431e5](https://github.com/evanharmon1/harmon-devkit/commit/81431e5f0292a64a0572b2f617e5ef354c1f7bf7)), closes [#702](https://github.com/evanharmon1/harmon-devkit/issues/702)

## [0.39.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.38.0...v0.39.0) (2026-09-01)


### Features

* **openspec:** adopt OpenSpec tooling and spec the Dev flow v2 milestone ([#701](https://github.com/evanharmon1/harmon-devkit/issues/701)) ([1c5da62](https://github.com/evanharmon1/harmon-devkit/commit/1c5da622a37b060d55af697a613700f21b2278de))

## [0.38.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.37.0...v0.38.0) (2026-08-31)


### Features

* **schemas:** Dev flow v2 result schemas and conformance fixtures ([#678](https://github.com/evanharmon1/harmon-devkit/issues/678)) ([e96f20e](https://github.com/evanharmon1/harmon-devkit/commit/e96f20e68b29d097fc3b5f14e0994533ab95617c))
* **triage:** surface apparently completed open issues as advisory candidates ([#677](https://github.com/evanharmon1/harmon-devkit/issues/677)) ([887283b](https://github.com/evanharmon1/harmon-devkit/commit/887283b562be51dc6a817dfdeb79fb44357759f3))


### Bug Fixes

* **skills:** make task ci an on-demand tool, not a mandatory pre-PR/push gate ([#690](https://github.com/evanharmon1/harmon-devkit/issues/690)) ([d8e2ad8](https://github.com/evanharmon1/harmon-devkit/commit/d8e2ad87cedfbc8c1c26a4b5670071ce7c940f13))

## [0.37.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.36.0...v0.37.0) (2026-08-28)


### Features

* add stage ledgers to gauntlet and shepherd skills ([#619](https://github.com/evanharmon1/harmon-devkit/issues/619)) ([f6c912e](https://github.com/evanharmon1/harmon-devkit/commit/f6c912e6580444160da17db40e8646cc01565f1b))
* **skills:** dogfood the matt-pocock skills via .agents/skills symlinks ([#660](https://github.com/evanharmon1/harmon-devkit/issues/660)) ([42c1d97](https://github.com/evanharmon1/harmon-devkit/commit/42c1d972215d2fb935a94ab942ec45c689e9dbee))
* **skills:** orchestrators claim on behalf of dispatched subagents ([#612](https://github.com/evanharmon1/harmon-devkit/issues/612)) ([2bfb0d5](https://github.com/evanharmon1/harmon-devkit/commit/2bfb0d51aebde9504cd33bb7b11ebab175d918d6))
* **skills:** standardize-repo vendors + refreshes skills as a first-class step ([#613](https://github.com/evanharmon1/harmon-devkit/issues/613)) ([bebb75b](https://github.com/evanharmon1/harmon-devkit/commit/bebb75b0b21ccd7a7abd6d9bbd8d7d3eb28a2bfe))
* test skills vendoring status ([#628](https://github.com/evanharmon1/harmon-devkit/issues/628)) ([c1c2a7f](https://github.com/evanharmon1/harmon-devkit/commit/c1c2a7f39b11cf7ec133d6a9849a3262163aec2c))


### Bug Fixes

* **agy-adapter:** anchor CLAUDE_PROJECT_DIR on the worktree root ([#649](https://github.com/evanharmon1/harmon-devkit/issues/649)) ([120fdbd](https://github.com/evanharmon1/harmon-devkit/commit/120fdbdbc5bcad7ea83d0a8022f01bdb2571c08b))
* **gauntlet:** use security as pre-PR gate ([#661](https://github.com/evanharmon1/harmon-devkit/issues/661)) ([d1a995f](https://github.com/evanharmon1/harmon-devkit/commit/d1a995f6e3c75438aee3194a17a1463010d744a0))
* **track-work:** accept backticked angle-bracket placeholders ([#650](https://github.com/evanharmon1/harmon-devkit/issues/650)) ([8be1ca5](https://github.com/evanharmon1/harmon-devkit/commit/8be1ca55c74483f6929b66f384e9e332b97d61e8))
* **track-work:** allow completed post-merge criteria ticks ([#625](https://github.com/evanharmon1/harmon-devkit/issues/625)) ([612c63b](https://github.com/evanharmon1/harmon-devkit/commit/612c63b2099f73994fc6b12812dc547578247392))
* **triage:** allow absent layer classification ([#606](https://github.com/evanharmon1/harmon-devkit/issues/606)) ([64333ed](https://github.com/evanharmon1/harmon-devkit/commit/64333ed5ff0d31fcb21b2a4f9032f7b2c57d2506))
* **triage:** set organization native issue Types ([#611](https://github.com/evanharmon1/harmon-devkit/issues/611)) ([552643d](https://github.com/evanharmon1/harmon-devkit/commit/552643d92280ef9e0fbc5f3fd54ebbac700cb186))

## [0.36.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.35.0...v0.36.0) (2026-08-25)


### Features

* **skills:** resolve Dev Loop caps through rigor review policies; method → strategy ([#601](https://github.com/evanharmon1/harmon-devkit/issues/601)) ([9417db5](https://github.com/evanharmon1/harmon-devkit/commit/9417db591fd3dfb2587869a921dfa2a2fb76045f))
* **skills:** sync Matt Pocock skills ([#598](https://github.com/evanharmon1/harmon-devkit/issues/598)) ([2255b1d](https://github.com/evanharmon1/harmon-devkit/commit/2255b1d87461334461107fb80fc820aae6625b6d))
* **skills:** vendor Matt Pocock implement/tdd/code-review skills ([#599](https://github.com/evanharmon1/harmon-devkit/issues/599)) ([4479ef7](https://github.com/evanharmon1/harmon-devkit/commit/4479ef7bab00bddb1a19cec284d4314c10bf3d9e))


### Bug Fixes

* **gauntlet:** support macOS Bash 3.2 ([#596](https://github.com/evanharmon1/harmon-devkit/issues/596)) ([ba89fc4](https://github.com/evanharmon1/harmon-devkit/commit/ba89fc49318e03e966d45792284d25d05e8c9630))
* **skills:** sync Matt Pocock skills to current upstream ([#600](https://github.com/evanharmon1/harmon-devkit/issues/600)) ([10d7550](https://github.com/evanharmon1/harmon-devkit/commit/10d7550bda85cff9adb1333252b86cd590172548))

## [0.35.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.34.3...v0.35.0) (2026-08-22)


### Features

* **standardize-repo:** confirm resolved copier answers before trusted runs ([#570](https://github.com/evanharmon1/harmon-devkit/issues/570)) ([f43096f](https://github.com/evanharmon1/harmon-devkit/commit/f43096f16bdcdc931e7cfa4f982076dc4f44f39a)), closes [#568](https://github.com/evanharmon1/harmon-devkit/issues/568)

## [0.34.3](https://github.com/evanharmon1/harmon-devkit/compare/v0.34.2...v0.34.3) (2026-08-21)


### Bug Fixes

* **track-work:** anonymize sibling-repo name in closing-keywords example ([#567](https://github.com/evanharmon1/harmon-devkit/issues/567)) ([640ebb3](https://github.com/evanharmon1/harmon-devkit/commit/640ebb3e0d91d7b459001e0bee316702ba1a7cc8))

## [0.34.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.34.1...v0.34.2) (2026-08-21)


### Bug Fixes

* update to harmon-init v4.36.0 ([#565](https://github.com/evanharmon1/harmon-devkit/issues/565)) ([effaa30](https://github.com/evanharmon1/harmon-devkit/commit/effaa30b8486700ad1c1893f54aa654589e54ac1))

## [0.34.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.34.0...v0.34.1) (2026-08-20)


### Bug Fixes

* **claim:** make claim ownership transactional ([#562](https://github.com/evanharmon1/harmon-devkit/issues/562)) ([c91791c](https://github.com/evanharmon1/harmon-devkit/commit/c91791cb114e72368734871ecba57d39d8b26b32))

## [0.34.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.33.0...v0.34.0) (2026-08-20)


### Features

* **skills:** require scoped issue titles ([#550](https://github.com/evanharmon1/harmon-devkit/issues/550)) ([286390c](https://github.com/evanharmon1/harmon-devkit/commit/286390cb7353c800843c2dc64b1b7574bd26157c))
* **track-work:** expose registry label guidance ([#557](https://github.com/evanharmon1/harmon-devkit/issues/557)) ([66c2f58](https://github.com/evanharmon1/harmon-devkit/commit/66c2f580e961a884b15934651aa605cb85ae9fc0))


### Bug Fixes

* handle partial claim delivery ([#556](https://github.com/evanharmon1/harmon-devkit/issues/556)) ([4961569](https://github.com/evanharmon1/harmon-devkit/commit/49615698cb99ff8b4f58e1af3b02c0de284f8e64))
* resolve portable claim ownership families ([#558](https://github.com/evanharmon1/harmon-devkit/issues/558)) ([96c478f](https://github.com/evanharmon1/harmon-devkit/commit/96c478f526a82bdbbc5aca503d3300f0e1e035b4))
* **shepherd:** recognize numeric severity badges ([#544](https://github.com/evanharmon1/harmon-devkit/issues/544)) ([5c7e3f4](https://github.com/evanharmon1/harmon-devkit/commit/5c7e3f4be867013c2700b0c730cacfedf2596fd7))
* **skills:** make breakdown registry-aware ([#552](https://github.com/evanharmon1/harmon-devkit/issues/552)) ([ab650e5](https://github.com/evanharmon1/harmon-devkit/commit/ab650e58e1dc1bdb13d3260d282103866aec180d))
* **skills:** preserve claim ownership across refreshes ([#540](https://github.com/evanharmon1/harmon-devkit/issues/540)) ([6b0fa17](https://github.com/evanharmon1/harmon-devkit/commit/6b0fa17b3a90394604891b36be77d9ae98e1499a))

## [0.33.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.32.0...v0.33.0) (2026-08-18)


### Features

* **breakdown:** derive planning labels from registries ([#511](https://github.com/evanharmon1/harmon-devkit/issues/511)) ([265df9c](https://github.com/evanharmon1/harmon-devkit/commit/265df9c430819e63f39af476d18521265bc991dc))
* **pm:** customize domain and area label taxonomy for harmon-devkit ([#505](https://github.com/evanharmon1/harmon-devkit/issues/505)) ([476cb19](https://github.com/evanharmon1/harmon-devkit/commit/476cb19fc3cdc358a189785721e35cd92d4c8ca1))
* **skills:** add the triage skill — manifest-governed backlog classifier (v1) ([#480](https://github.com/evanharmon1/harmon-devkit/issues/480)) ([06abbca](https://github.com/evanharmon1/harmon-devkit/commit/06abbca2b16240f473a89bb284cb09eaf16f4de3))
* **skills:** gauntlet commits, gates and pushes each adjudicated round ([#491](https://github.com/evanharmon1/harmon-devkit/issues/491)) ([2557846](https://github.com/evanharmon1/harmon-devkit/commit/255784637180d62b8069bd763b9277551110a1d0))
* **skills:** record claim runtime identity ([#519](https://github.com/evanharmon1/harmon-devkit/issues/519)) ([b0ee811](https://github.com/evanharmon1/harmon-devkit/commit/b0ee8119813b8d884d0a022b4140d270938921b1))
* **skills:** share label registry interpreter ([#531](https://github.com/evanharmon1/harmon-devkit/issues/531)) ([b49e866](https://github.com/evanharmon1/harmon-devkit/commit/b49e866394b7fea30fb4567813131b6b40add53e))
* **track-work:** issue authoring standard v2 with pre-create metadata gate ([#512](https://github.com/evanharmon1/harmon-devkit/issues/512)) ([1f9e603](https://github.com/evanharmon1/harmon-devkit/commit/1f9e6037a7f20072f47cbf842a4c2dc51b940eda))
* **triage:** derive labels from the repo label registry ([#523](https://github.com/evanharmon1/harmon-devkit/issues/523)) ([45a4a91](https://github.com/evanharmon1/harmon-devkit/commit/45a4a91a10978167060bcd24a6edb7286da66d12))
* vendor selected Matt Pocock skills ([#507](https://github.com/evanharmon1/harmon-devkit/issues/507)) ([b2bb113](https://github.com/evanharmon1/harmon-devkit/commit/b2bb113d216e93273481d36199a80d2570157a61))


### Bug Fixes

* **skills:** rename rigor tiers to levels ([#522](https://github.com/evanharmon1/harmon-devkit/issues/522)) ([0abcace](https://github.com/evanharmon1/harmon-devkit/commit/0abcacef2068c3b2e45e65079ec49f9e3f2284e1))
* **skills:** update claim family examples ([#521](https://github.com/evanharmon1/harmon-devkit/issues/521)) ([b2756c4](https://github.com/evanharmon1/harmon-devkit/commit/b2756c4e49be3bc962c403b8febfe0a42a5b55f6))
* update to harmon-init v4.32.0 ([#479](https://github.com/evanharmon1/harmon-devkit/issues/479)) ([5a0188d](https://github.com/evanharmon1/harmon-devkit/commit/5a0188dfc087d43fddfd6da12a886c93145b67f8))
* update to harmon-init v4.33.0 ([#495](https://github.com/evanharmon1/harmon-devkit/issues/495)) ([2b5e789](https://github.com/evanharmon1/harmon-devkit/commit/2b5e78936c314d737cbc4bcfb1d0cd36fa98aa22))

## [0.32.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.31.0...v0.32.0) (2026-08-15)


### Features

* **claim:** add per-issue preflight vetting to the sanity analysis ([#469](https://github.com/evanharmon1/harmon-devkit/issues/469)) ([98da194](https://github.com/evanharmon1/harmon-devkit/commit/98da194acb56b779c5b3ba249679abd28dbec20d))
* **skills:** add the gauntlet skill for the challenge/review stage ([#465](https://github.com/evanharmon1/harmon-devkit/issues/465)) ([c5d37dc](https://github.com/evanharmon1/harmon-devkit/commit/c5d37dc034c123f53c8443c9965aa2bab2c5eedb))

## [0.31.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.30.1...v0.31.0) (2026-08-15)


### Features

* **kickoff:** run and report status:creds credential preflight ([#458](https://github.com/evanharmon1/harmon-devkit/issues/458)) ([60d2c37](https://github.com/evanharmon1/harmon-devkit/commit/60d2c37d66ff3bf10ba5c5c3d2fc9ff7196f24fe))

## [0.30.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.30.0...v0.30.1) (2026-08-13)


### Bug Fixes

* update to harmon-init v4.30.2 ([#448](https://github.com/evanharmon1/harmon-devkit/issues/448)) ([047ed78](https://github.com/evanharmon1/harmon-devkit/commit/047ed78bdd1999db34613a4edf107118af55e422))

## [0.30.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.29.1...v0.30.0) (2026-08-13)


### Features

* **shepherd:** settle the Auto-review knobs as fact and harden the readiness gate against ARG_MAX ([#445](https://github.com/evanharmon1/harmon-devkit/issues/445)) ([99500ef](https://github.com/evanharmon1/harmon-devkit/commit/99500ef4178cd9f2f01ac8854651a4e606826c3b))

## [0.29.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.29.0...v0.29.1) (2026-08-12)


### Bug Fixes

* **shepherd:** correct the settle procedure and stop restating its command ([#430](https://github.com/evanharmon1/harmon-devkit/issues/430)) ([8a3e306](https://github.com/evanharmon1/harmon-devkit/commit/8a3e30603be8c0c5829da1e4c75ecd69f3531c88))

## [0.29.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.28.0...v0.29.0) (2026-08-11)


### Features

* **shepherd:** settle findings the reply rule cannot reach ([#424](https://github.com/evanharmon1/harmon-devkit/issues/424)) ([7b645fe](https://github.com/evanharmon1/harmon-devkit/commit/7b645feff73e11a76f22b8e003312ec40664fd40))

## [0.28.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.27.0...v0.28.0) (2026-08-11)


### Features

* **standardize-repo:** classify template-declared repo-owned paths as OWNED, non-gating ([#414](https://github.com/evanharmon1/harmon-devkit/issues/414)) ([ba6f7fb](https://github.com/evanharmon1/harmon-devkit/commit/ba6f7fb2982c3bd0cb7d9da18aa554e26eb989a7))


### Bug Fixes

* **shepherd:** empty-body review shells crash check and race the clean gates ([#405](https://github.com/evanharmon1/harmon-devkit/issues/405)) ([d3f121d](https://github.com/evanharmon1/harmon-devkit/commit/d3f121de4032cf51b5d7ba7ce7e6ba5d9fed543a))
* **standardize-repo:** require a staged change before reporting staged state ([#409](https://github.com/evanharmon1/harmon-devkit/issues/409)) ([5c4b798](https://github.com/evanharmon1/harmon-devkit/commit/5c4b798aeb1fc70599d35d5f87731aa5a1d658a8))
* update to harmon-init v4.27.0 ([#413](https://github.com/evanharmon1/harmon-devkit/issues/413)) ([52a0f20](https://github.com/evanharmon1/harmon-devkit/commit/52a0f20c60457555611373b65de12853adc7de2b))

## [0.27.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.26.1...v0.27.0) (2026-08-11)


### Features

* **shepherd:** executable readiness gate + scoped read-only gh wrapper ([#403](https://github.com/evanharmon1/harmon-devkit/issues/403)) ([5c3a51e](https://github.com/evanharmon1/harmon-devkit/commit/5c3a51ed7c1643f1066801bc07dc57f896d521e6))


### Bug Fixes

* **shepherd:** never chain external writes off non-gate exits; abort when the PR closes ([#395](https://github.com/evanharmon1/harmon-devkit/issues/395)) ([d0dc8d6](https://github.com/evanharmon1/harmon-devkit/commit/d0dc8d6605c21fad511f0f2d09298465d6ad4b4d))
* **standardize-repo:** fail-closed hardening batch for diff-template.sh and the non-adoption probes ([#400](https://github.com/evanharmon1/harmon-devkit/issues/400)) ([17616eb](https://github.com/evanharmon1/harmon-devkit/commit/17616ebec55aba6c531e59fe36de58a1994df927))

## [0.26.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.26.0...v0.26.1) (2026-08-11)


### Bug Fixes

* **standardize-repo:** describe mention-only claude workflow triggers without literal trigger phrases ([#394](https://github.com/evanharmon1/harmon-devkit/issues/394)) ([e774cfd](https://github.com/evanharmon1/harmon-devkit/commit/e774cfd4c376722890f858178adf7572fc8b8c36))

## [0.26.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.25.1...v0.26.0) (2026-08-10)


### Features

* strengthen the skills-source classifier waiver detector ([#372](https://github.com/evanharmon1/harmon-devkit/issues/372)) ([6dbee68](https://github.com/evanharmon1/harmon-devkit/commit/6dbee68cf0c7f7065f005eceaa2c692dd3814347))


### Bug Fixes

* **shepherd:** document unexplained draft promotion — mechanism, recovery procedure, Trigger knob ([#373](https://github.com/evanharmon1/harmon-devkit/issues/373)) ([071ddff](https://github.com/evanharmon1/harmon-devkit/commit/071ddff0a2824ef13a8f1f1e9fb8fe8b6a079937))
* **shepherd:** persist the review-attempt timeout across commands and sessions ([#380](https://github.com/evanharmon1/harmon-devkit/issues/380)) ([3c31a3f](https://github.com/evanharmon1/harmon-devkit/commit/3c31a3fa0520eab663971be365db1e78915d614d)), closes [#223](https://github.com/evanharmon1/harmon-devkit/issues/223)
* **test:** shepherd-codex slow-fixture cases assert behavior, not wall-clock budgets ([#378](https://github.com/evanharmon1/harmon-devkit/issues/378)) ([ce0f727](https://github.com/evanharmon1/harmon-devkit/commit/ce0f7279ca63fff363fc4871c32b1a06bb547595)), closes [#308](https://github.com/evanharmon1/harmon-devkit/issues/308)

## [0.25.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.25.0...v0.25.1) (2026-08-10)


### Bug Fixes

* **shepherd:** let adjudicated inline findings satisfy the Codex cloud-review check ([#361](https://github.com/evanharmon1/harmon-devkit/issues/361)) ([7bce06e](https://github.com/evanharmon1/harmon-devkit/commit/7bce06e10a6f7f9e4d60ff087cfd6506b9526b5e)), closes [#275](https://github.com/evanharmon1/harmon-devkit/issues/275)

## [0.25.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.24.2...v0.25.0) (2026-08-10)


### Features

* extend diff-template.sh to a full render-to-repo sweep ([#356](https://github.com/evanharmon1/harmon-devkit/issues/356)) ([17b54cc](https://github.com/evanharmon1/harmon-devkit/commit/17b54cc779df0b51b8fa1105c461a00c162ac375))


### Bug Fixes

* **shepherd:** promotable BLOCKED, push-read settle, untrusted-head isolation, helper-only polling ([#355](https://github.com/evanharmon1/harmon-devkit/issues/355)) ([8c71b27](https://github.com/evanharmon1/harmon-devkit/commit/8c71b27e21bcc4acbf069b3542498ed3ccf66ae8))

## [0.24.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.24.1...v0.24.2) (2026-08-10)


### Bug Fixes

* make mode-update snippets survive UTF-8 collation and set -e ([#352](https://github.com/evanharmon1/harmon-devkit/issues/352)) ([2beee0c](https://github.com/evanharmon1/harmon-devkit/commit/2beee0cf6cda3318d458fcce8e136d57727f3c68))
* **standardize-repo:** drop the forced CLAUDE_CODE_EFFORT_LEVEL=max devcontainer standard ([#353](https://github.com/evanharmon1/harmon-devkit/issues/353)) ([e66488f](https://github.com/evanharmon1/harmon-devkit/commit/e66488f6a1211bd042c0745cbeef6eec3b5c67ca))

## [0.24.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.24.0...v0.24.1) (2026-08-09)


### Bug Fixes

* drop deprecated harmon-ops from the platform roster and skill docs ([#349](https://github.com/evanharmon1/harmon-devkit/issues/349)) ([2f6b743](https://github.com/evanharmon1/harmon-devkit/commit/2f6b743573e230714174fb222922a6b8b0bc737e))

## [0.24.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.23.1...v0.24.0) (2026-08-09)


### Features

* make shared agent assets portable across harnesses ([#339](https://github.com/evanharmon1/harmon-devkit/issues/339)) ([6b88cb4](https://github.com/evanharmon1/harmon-devkit/commit/6b88cb46eadaf4572683128571819440fff8fe7c))


### Bug Fixes

* close three template gaps — Foreman runtime hygiene and the pinned yq install ([#348](https://github.com/evanharmon1/harmon-devkit/issues/348)) ([78035f8](https://github.com/evanharmon1/harmon-devkit/commit/78035f823bdec02362f5d0360b7ac18043d9733b))
* update to harmon-init v4.23.1 ([#340](https://github.com/evanharmon1/harmon-devkit/issues/340)) ([898ae8a](https://github.com/evanharmon1/harmon-devkit/commit/898ae8a577d5ec8283b5f6d2925fda4959072275))

## [0.23.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.23.0...v0.23.1) (2026-08-09)


### Bug Fixes

* **shepherd:** reap codex-review state once its PR closes ([#331](https://github.com/evanharmon1/harmon-devkit/issues/331)) ([5e7f135](https://github.com/evanharmon1/harmon-devkit/commit/5e7f13527098d848b9da0b8ac21355d5b571ff4d))
* **standardize-repo:** let the skills-source repo enable Codex cloud review natively ([#334](https://github.com/evanharmon1/harmon-devkit/issues/334)) ([e0b4f77](https://github.com/evanharmon1/harmon-devkit/commit/e0b4f77e7e28f47d8600fcc12f934e28487c00f1))

## [0.23.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.22.1...v0.23.0) (2026-08-08)


### Features

* **skills:** migrate session suite from agent:* to claim:* vocabulary ([#326](https://github.com/evanharmon1/harmon-devkit/issues/326)) ([1af7c10](https://github.com/evanharmon1/harmon-devkit/commit/1af7c103b63ee035bae6d00662310527065b36bb))


### Bug Fixes

* **claim:** treat /claim invocation as approval for the routine claim writes ([#329](https://github.com/evanharmon1/harmon-devkit/issues/329)) ([1061c5d](https://github.com/evanharmon1/harmon-devkit/commit/1061c5d10290d997c9cbc3380fe4115415eb8fb2))
* **standardize-repo:** align agent vocabulary catalog ([#324](https://github.com/evanharmon1/harmon-devkit/issues/324)) ([2ebcb44](https://github.com/evanharmon1/harmon-devkit/commit/2ebcb44e5629166338415760a9a5f74a31d9080c))

## [0.22.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.22.0...v0.22.1) (2026-08-08)


### Bug Fixes

* update to harmon-init v4.18.0 with deliberate fleet copier answers ([#317](https://github.com/evanharmon1/harmon-devkit/issues/317)) ([#322](https://github.com/evanharmon1/harmon-devkit/issues/322)) ([c4d2222](https://github.com/evanharmon1/harmon-devkit/commit/c4d2222fc67b1a08927f18ab717f9ca2f8a7af7b))

## [0.22.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.21.0...v0.22.0) (2026-08-07)


### Features

* **skills:** add /breakdown — decompose work into session-sized, dependency-ordered issues ([#312](https://github.com/evanharmon1/harmon-devkit/issues/312)) ([df45168](https://github.com/evanharmon1/harmon-devkit/commit/df45168d3aa2a2d07c124fc9145a69617671f2df))

## [0.21.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.20.4...v0.21.0) (2026-08-05)


### ⚠ BREAKING CHANGES

* **skills:** `/orient`, `/preflight`, and `/close` are now `/kickoff`, `/claim`, and `/wrap`. No alias skills ship — the old names disappear from the picker. Consumer repos pick the rename up on their next skills-sync pin bump; the sync removes managed directories the pin no longer ships, so no manual migration is needed.

### Features

* **skills:** rename the session suite — orient→kickoff, preflight→claim, close→wrap ([#301](https://github.com/evanharmon1/harmon-devkit/issues/301)) ([cfc2085](https://github.com/evanharmon1/harmon-devkit/commit/cfc2085d3540e4fa251238464f1212b3129364bd)), closes [#300](https://github.com/evanharmon1/harmon-devkit/issues/300)


### Bug Fixes

* update to harmon-init v4.15.1 ([#302](https://github.com/evanharmon1/harmon-devkit/issues/302)) ([92f4c5b](https://github.com/evanharmon1/harmon-devkit/commit/92f4c5bd33a40038e3997541964a65397e5112b8))

## [0.20.4](https://github.com/evanharmon1/harmon-devkit/compare/v0.20.3...v0.20.4) (2026-08-05)


### Bug Fixes

* **skills:** point issue-authoring's --limit assertion at the rule ([#299](https://github.com/evanharmon1/harmon-devkit/issues/299)) ([2c4eff3](https://github.com/evanharmon1/harmon-devkit/commit/2c4eff3b83601d69a1cb960153a4ea45923fbaf7)), closes [#292](https://github.com/evanharmon1/harmon-devkit/issues/292) [#207](https://github.com/evanharmon1/harmon-devkit/issues/207)
* **skills:** state the gh list --limit rule once, for verification too ([#293](https://github.com/evanharmon1/harmon-devkit/issues/293)) ([f374b42](https://github.com/evanharmon1/harmon-devkit/commit/f374b4240d27f79596b5ebbc17ac0098b7559a7f))

## [0.20.3](https://github.com/evanharmon1/harmon-devkit/compare/v0.20.2...v0.20.3) (2026-08-04)


### Bug Fixes

* **shepherd:** correct comments describing the deleted praise allowlist ([#286](https://github.com/evanharmon1/harmon-devkit/issues/286)) ([f87ba51](https://github.com/evanharmon1/harmon-devkit/commit/f87ba512fa2becef757e487312fe7b9ca974e259))

## [0.20.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.20.1...v0.20.2) (2026-08-04)


### Bug Fixes

* **shepherd:** judge the Codex praise clause by shape, not by an allowlist ([#272](https://github.com/evanharmon1/harmon-devkit/issues/272)) ([4bea340](https://github.com/evanharmon1/harmon-devkit/commit/4bea340c9677c96a554a6fa2b66b17de6e2e7800))
* **skills:** record the observed auto-close that Refs caused ([#271](https://github.com/evanharmon1/harmon-devkit/issues/271)) ([5db8db5](https://github.com/evanharmon1/harmon-devkit/commit/5db8db510df8bc15686919fef04b4d5081cf71ff))
* **skills:** stop shell comments inside fenced blocks from terminating the Verify section ([#273](https://github.com/evanharmon1/harmon-devkit/issues/273)) ([174d1fa](https://github.com/evanharmon1/harmon-devkit/commit/174d1fa69387038a3212d86a3d77a65dc75a6db7))

## [0.20.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.20.0...v0.20.1) (2026-08-04)


### Bug Fixes

* **skills:** stop shipping references to the maintainer's personal dotfiles repo ([#266](https://github.com/evanharmon1/harmon-devkit/issues/266)) ([ce97d89](https://github.com/evanharmon1/harmon-devkit/commit/ce97d89fe349cb7cd1ff4e7a15ada700191fb3e3))

## [0.20.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.19.0...v0.20.0) (2026-08-04)


### Features

* **skills:** teach track-work's dedup step to read a PR's review threads ([#265](https://github.com/evanharmon1/harmon-devkit/issues/265)) ([1331c3a](https://github.com/evanharmon1/harmon-devkit/commit/1331c3a6c4d8b18d4fdd1b6336b7a97929638a0d))


### Bug Fixes

* **skills:** make track-work's incident repo-agnostic ([#268](https://github.com/evanharmon1/harmon-devkit/issues/268)) ([1454774](https://github.com/evanharmon1/harmon-devkit/commit/1454774efefc15ace57ca08546fafff5924d1574)), closes [#262](https://github.com/evanharmon1/harmon-devkit/issues/262)

## [0.19.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.18.0...v0.19.0) (2026-08-03)


### Features

* **skills:** retarget the foreman standard to the v2 thin uvx integration ([#237](https://github.com/evanharmon1/harmon-devkit/issues/237)) ([0c2e549](https://github.com/evanharmon1/harmon-devkit/commit/0c2e549f171cfde8a945df7a4bd3502d82265848))

## [0.18.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.17.0...v0.18.0) (2026-08-02)


### Features

* **skills:** vendor shared agents from the same pinned manifest ([#256](https://github.com/evanharmon1/harmon-devkit/issues/256)) ([dabd16c](https://github.com/evanharmon1/harmon-devkit/commit/dabd16cbe58e6d64c9ceadfe0830be6a0847dc0c))

## [0.17.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.16.0...v0.17.0) (2026-08-02)


### Features

* **agents:** centralize shared subagents with an implementer agent ([#253](https://github.com/evanharmon1/harmon-devkit/issues/253)) ([90a3bf7](https://github.com/evanharmon1/harmon-devkit/commit/90a3bf741fd5cfff8568b4a414e675eaa77b7ac9))


### Bug Fixes

* align public skill indexes with the draft-PR lifecycle ([#238](https://github.com/evanharmon1/harmon-devkit/issues/238)) ([4c84626](https://github.com/evanharmon1/harmon-devkit/commit/4c84626566b44711bfd31cdea64e6f41a75ec1a1))

## [0.16.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.15.3...v0.16.0) (2026-08-02)


### Features

* cap the Codex review loops at 4 rounds each ([#247](https://github.com/evanharmon1/harmon-devkit/issues/247)) ([252ca33](https://github.com/evanharmon1/harmon-devkit/commit/252ca33853874135056bf45671d3b45e17863e25))

## [0.15.3](https://github.com/evanharmon1/harmon-devkit/compare/v0.15.2...v0.15.3) (2026-08-02)


### Bug Fixes

* **shepherd:** match Codex's clean verdict as a prefix, not an exact line ([#241](https://github.com/evanharmon1/harmon-devkit/issues/241)) ([1f9002e](https://github.com/evanharmon1/harmon-devkit/commit/1f9002e8f054300a686337de009da3dbc63309b6))

## [0.15.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.15.1...v0.15.2) (2026-08-02)


### Bug Fixes

* **track-work:** make the ATX heading test portable to mawk ([#239](https://github.com/evanharmon1/harmon-devkit/issues/239)) ([e7448b6](https://github.com/evanharmon1/harmon-devkit/commit/e7448b68318435bd5d5c40008d4d85a1e262f532))
* update to harmon-init v4.11.0 (shared devcontainer image) ([#243](https://github.com/evanharmon1/harmon-devkit/issues/243)) ([0880fd3](https://github.com/evanharmon1/harmon-devkit/commit/0880fd3bcf41d163487681b63454b03a0efdd9cf))

## [0.15.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.15.0...v0.15.1) (2026-08-01)


### Bug Fixes

* standardize-repo draft-PR bootstrap boundary + bot PAT Projects write ([#234](https://github.com/evanharmon1/harmon-devkit/issues/234)) ([4227145](https://github.com/evanharmon1/harmon-devkit/commit/42271452e6405d8dfceb3e73e3612873c293a6aa))

## [0.15.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.14.0...v0.15.0) (2026-08-01)


### Features

* rewrite GitHub SSH URLs to HTTPS in devcontainers ([#225](https://github.com/evanharmon1/harmon-devkit/issues/225)) ([25e836c](https://github.com/evanharmon1/harmon-devkit/commit/25e836c833ad4ad102ca7b0c41f010b53642b8f8))


### Bug Fixes

* include all four SSH endpoint mappings in the shepherd fallback ([#233](https://github.com/evanharmon1/harmon-devkit/issues/233)) ([020bf70](https://github.com/evanharmon1/harmon-devkit/commit/020bf70a6085fff0bcef306d60670c3275558b88))

## [0.14.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.13.2...v0.14.0) (2026-07-31)


### Features

* make draft PRs the agent workbench ([#230](https://github.com/evanharmon1/harmon-devkit/issues/230)) ([bac3036](https://github.com/evanharmon1/harmon-devkit/commit/bac3036533b3be732323ac056b645308b56c0f7e))

## [0.13.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.13.1...v0.13.2) (2026-07-31)


### Bug Fixes

* require current-head Codex shepherd evidence ([#220](https://github.com/evanharmon1/harmon-devkit/issues/220)) ([b4a13f7](https://github.com/evanharmon1/harmon-devkit/commit/b4a13f72a9328f23447279dbbc920c24e746d49e))

## [0.13.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.13.0...v0.13.1) (2026-07-30)


### Features

* **track-work:** event-driven claim release ([#213](https://github.com/evanharmon1/harmon-devkit/issues/213)) ([c0ff86d](https://github.com/evanharmon1/harmon-devkit/commit/c0ff86d139c0fee50667085f3f8d48423af93421)) — the release cut raced this merge, so the `v0.13.1` tag ships it although the generated notes omitted it


### Bug Fixes

* **close:** release the claim on the merged path too ([#212](https://github.com/evanharmon1/harmon-devkit/issues/212)) ([c0d88e5](https://github.com/evanharmon1/harmon-devkit/commit/c0d88e5d1d5e6a2614027564ffd15d072bfc5646))
* **implement:** make the strong claim-ownership check executable ([#211](https://github.com/evanharmon1/harmon-devkit/issues/211)) ([8eb558d](https://github.com/evanharmon1/harmon-devkit/commit/8eb558dd237f7e4e3c4ac1efca6dadce17602189))

## [0.13.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.12.0...v0.13.0) (2026-07-29)


### ⚠ BREAKING CHANGES

* `/start` and `/reflect` are now `/orient` and `/retro`. Consumer repos pick the rename up on their next skills-sync pin bump; the sync removes managed directories the pin no longer ships, so no manual migration is needed.

### Features

* rename /start to /orient and /reflect to /retro, add /implement ([#196](https://github.com/evanharmon1/harmon-devkit/issues/196)) ([b3211f1](https://github.com/evanharmon1/harmon-devkit/commit/b3211f1557a486bce462157d00d809479a2b6c75))


### Bug Fixes

* **codex-review:** adopt harmon-init v4.8.1's P0/P1/P2 review contract ([#195](https://github.com/evanharmon1/harmon-devkit/issues/195)) ([e1635ea](https://github.com/evanharmon1/harmon-devkit/commit/e1635ea3518bd25e6521a4a740352457719994c6)), closes [#180](https://github.com/evanharmon1/harmon-devkit/issues/180)
* **preflight:** flag Copier-template-managed targets before implementation ([#202](https://github.com/evanharmon1/harmon-devkit/issues/202)) ([0475c29](https://github.com/evanharmon1/harmon-devkit/commit/0475c2980951b9ae39da59ac3870db252576ba28))
* **track-work:** enumerate only the checkboxes GitHub renders as criteria ([#200](https://github.com/evanharmon1/harmon-devkit/issues/200)) ([ecf7bb6](https://github.com/evanharmon1/harmon-devkit/commit/ecf7bb610c6f34fce05dab6b8e40d426d6110295)), closes [#189](https://github.com/evanharmon1/harmon-devkit/issues/189)
* **track-work:** search the target repo for duplicates before filing ([#205](https://github.com/evanharmon1/harmon-devkit/issues/205)) ([7c86fef](https://github.com/evanharmon1/harmon-devkit/commit/7c86fef5d5db7c74724d78df41d26abe1cabde87))

## [0.12.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.11.1...v0.12.0) (2026-07-29)


### Features

* **skills:** claim an issue on the project board when an agent starts work ([#176](https://github.com/evanharmon1/harmon-devkit/issues/176)) ([ece1e3c](https://github.com/evanharmon1/harmon-devkit/commit/ece1e3c45a30a7124b19384921bac77edbd38492))


### Bug Fixes

* **shepherd:** route agents into /shepherd and settle the round cap at 5 ([#184](https://github.com/evanharmon1/harmon-devkit/issues/184)) ([7af47ee](https://github.com/evanharmon1/harmon-devkit/commit/7af47ee9f8ae334c4264467bf760527a134b9266))
* **standardize-repo:** add starter-views and auto-add steps to the post-generation checklist ([#175](https://github.com/evanharmon1/harmon-devkit/issues/175)) ([7236d2f](https://github.com/evanharmon1/harmon-devkit/commit/7236d2fe69de16a1d42a05f46192ae8b258ebde7))
* **standardize-repo:** reconcile live GitHub metadata in update mode ([#177](https://github.com/evanharmon1/harmon-devkit/issues/177)) ([afc6451](https://github.com/evanharmon1/harmon-devkit/commit/afc6451ba83e7823848a54b57be2a8aa54b5c1e0))
* **standardize-repo:** sync the GitHub project-management reference to harmon-init v4.7.0 ([#173](https://github.com/evanharmon1/harmon-devkit/issues/173)) ([10f807e](https://github.com/evanharmon1/harmon-devkit/commit/10f807ec8667ac4051e48184ab994a50fa7880f1))
* **track-work:** tick acceptance criteria as they are verified, not at PR time ([#182](https://github.com/evanharmon1/harmon-devkit/issues/182)) ([5b8788e](https://github.com/evanharmon1/harmon-devkit/commit/5b8788efcecde2182794c2436c029edc0e99129c))

## [0.11.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.11.0...v0.11.1) (2026-07-28)


### Bug Fixes

* **shepherd:** find unanswered comments by reply linkage, not timestamp ([#167](https://github.com/evanharmon1/harmon-devkit/issues/167)) ([555e28a](https://github.com/evanharmon1/harmon-devkit/commit/555e28ac56c1425f701e1e57940e220cfb5cd949))
* **shepherd:** match the head remote on its push URL, not the fetch URL ([#168](https://github.com/evanharmon1/harmon-devkit/issues/168)) ([1687336](https://github.com/evanharmon1/harmon-devkit/commit/168733668ec11e2d6718ae44672141d6b0c2f29b)), closes [#162](https://github.com/evanharmon1/harmon-devkit/issues/162)

## [0.11.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.10.0...v0.11.0) (2026-07-28)


### Features

* **shepherd:** raise the cap to 5 rounds and settle deferred findings ([#164](https://github.com/evanharmon1/harmon-devkit/issues/164)) ([8fac515](https://github.com/evanharmon1/harmon-devkit/commit/8fac51564fb9aaaa3228a0efdf649a1a4515ba74))

## [0.10.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.9.0...v0.10.0) (2026-07-28)


### Features

* add /shepherd skill for driving an open PR to green ([#158](https://github.com/evanharmon1/harmon-devkit/issues/158)) ([29175ba](https://github.com/evanharmon1/harmon-devkit/commit/29175ba1befa6877ff56f9753808ea210d772ecd))
* **track-work:** add the issue/PR tracking-hygiene skill and pre-merge guard ([#159](https://github.com/evanharmon1/harmon-devkit/issues/159)) ([2a28b5b](https://github.com/evanharmon1/harmon-devkit/commit/2a28b5b11f81d2ebb89700e25eb09c122f643ca3))

## [0.9.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.7...v0.9.0) (2026-07-27)


### Features

* add dev-workflow session skills and SessionEnd transcript-archive hook template ([#152](https://github.com/evanharmon1/harmon-devkit/issues/152)) ([6a817c8](https://github.com/evanharmon1/harmon-devkit/commit/6a817c8d291536c6bff309fbb540840d6d6fa194))
* **lint-hygiene:** fail a shebanged file that is not executable in git ([#151](https://github.com/evanharmon1/harmon-devkit/issues/151)) ([7187812](https://github.com/evanharmon1/harmon-devkit/commit/7187812064541c51f1f94acf9af6cda973a902ff)), closes [#88](https://github.com/evanharmon1/harmon-devkit/issues/88)
* notify harmon-init when a release is published ([#157](https://github.com/evanharmon1/harmon-devkit/issues/157)) ([5c1c001](https://github.com/evanharmon1/harmon-devkit/commit/5c1c0011493ab4e6289958ae3aeeeb061d7cde4d))


### Bug Fixes

* **implement-design:** correct font/trademark licensing facts and fail closed on unreadable scans ([#146](https://github.com/evanharmon1/harmon-devkit/issues/146)) ([9b8a521](https://github.com/evanharmon1/harmon-devkit/commit/9b8a52157c63f87e8a4ca159b7db67464e5b1b11)), closes [#84](https://github.com/evanharmon1/harmon-devkit/issues/84)
* make copier available in the brew-less devcontainer ([#141](https://github.com/evanharmon1/harmon-devkit/issues/141)) ([7334cd5](https://github.com/evanharmon1/harmon-devkit/commit/7334cd5116b3503fb43ccfa371a7d93cda6aaf79))
* **standardize-repo:** detect required-check trigger wedges and bind the toolchain to the gate job ([#143](https://github.com/evanharmon1/harmon-devkit/issues/143)) ([8228403](https://github.com/evanharmon1/harmon-devkit/commit/8228403cefd3edc5152fd79b22152e253dbabae8))
* **standardize-repo:** persist the peeled Copier commit and scope the gh precondition ([#139](https://github.com/evanharmon1/harmon-devkit/issues/139)) ([1ba94da](https://github.com/evanharmon1/harmon-devkit/commit/1ba94da31afdfb9e8dd95eff9da5d246a17b35f1)), closes [#133](https://github.com/evanharmon1/harmon-devkit/issues/133) [#134](https://github.com/evanharmon1/harmon-devkit/issues/134)
* **standardize-repo:** scope the audit-mode local checkout exemption ([#137](https://github.com/evanharmon1/harmon-devkit/issues/137)) ([9dde60a](https://github.com/evanharmon1/harmon-devkit/commit/9dde60a487712683c18ac738fc7ee5815b7942ee)), closes [#135](https://github.com/evanharmon1/harmon-devkit/issues/135)
* **standardize-repo:** stop reading a Copier template's payload as first-party source ([#147](https://github.com/evanharmon1/harmon-devkit/issues/147)) ([f323856](https://github.com/evanharmon1/harmon-devkit/commit/f323856db3ad1eaa480a1d64c52bd30debd3ed8d))
* **standardize-repo:** sweep orphans against a rendered inventory ([#148](https://github.com/evanharmon1/harmon-devkit/issues/148)) ([095a05e](https://github.com/evanharmon1/harmon-devkit/commit/095a05e98055886520da87e3bef4a6d9f9a97558)), closes [#145](https://github.com/evanharmon1/harmon-devkit/issues/145)

## [0.8.7](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.6...v0.8.7) (2026-07-25)


### Bug Fixes

* **standardize-repo:** freeze Copier update baselines ([#131](https://github.com/evanharmon1/harmon-devkit/issues/131)) ([63d3486](https://github.com/evanharmon1/harmon-devkit/commit/63d34866eeb53094b2f223b2bae009c3fb3d5238))

## [0.8.6](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.5...v0.8.6) (2026-07-24)


### Bug Fixes

* **standardize-repo:** freeze verified Copier commits ([#129](https://github.com/evanharmon1/harmon-devkit/issues/129)) ([fc983e9](https://github.com/evanharmon1/harmon-devkit/commit/fc983e9be7cc1b59a521e4f57adb4500334e9113))
* **standardize-repo:** make CodeRabbit opt-in ([#128](https://github.com/evanharmon1/harmon-devkit/issues/128)) ([81aa43a](https://github.com/evanharmon1/harmon-devkit/commit/81aa43ad360148060e5528a0d01694e8119eaf0f))

## [0.8.5](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.4...v0.8.5) (2026-07-23)


### Bug Fixes

* update to harmon-init v4.4.0 ([#125](https://github.com/evanharmon1/harmon-devkit/issues/125)) ([792e1a9](https://github.com/evanharmon1/harmon-devkit/commit/792e1a9240fa1836f6c555234f4e8419e3b5f0f9))

## [0.8.4](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.3...v0.8.4) (2026-07-22)


### Bug Fixes

* **standardize-repo:** document script-inventory diff step + unrelated-hunk pairing ([#121](https://github.com/evanharmon1/harmon-devkit/issues/121)) ([014ff1a](https://github.com/evanharmon1/harmon-devkit/commit/014ff1a2293ccac11c780d03f153a5ddb27197be))
* **standardize-repo:** teach verify-applied split-workflow CI layouts ([#122](https://github.com/evanharmon1/harmon-devkit/issues/122)) ([4d9e2c2](https://github.com/evanharmon1/harmon-devkit/commit/4d9e2c2cc8530e81717762a7d529ae3237c58408))

## [0.8.3](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.2...v0.8.3) (2026-07-22)


### Bug Fixes

* update to harmon-init v4.3.0 (adds Codex second-model review) ([#116](https://github.com/evanharmon1/harmon-devkit/issues/116)) ([2c37404](https://github.com/evanharmon1/harmon-devkit/commit/2c3740474fa3a08c38b8d98e92060abd47d56acb))

## [0.8.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.1...v0.8.2) (2026-07-20)


### Bug Fixes

* align standardize-repo with explicit CodeQL intent ([#104](https://github.com/evanharmon1/harmon-devkit/issues/104)) ([a0e063a](https://github.com/evanharmon1/harmon-devkit/commit/a0e063aa2e0757ee7744a1d92b8c434214a28eff))
* **standardize-repo:** add focused update safeguards ([#112](https://github.com/evanharmon1/harmon-devkit/issues/112)) ([9f6a2d1](https://github.com/evanharmon1/harmon-devkit/commit/9f6a2d14d8b67bb2dc5125eace8c978abe0394f8))

## [0.8.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.8.0...v0.8.1) (2026-07-19)


### Bug Fixes

* **skills:** call them design handoff bundles, not implement-design bundles ([#109](https://github.com/evanharmon1/harmon-devkit/issues/109)) ([bd667b5](https://github.com/evanharmon1/harmon-devkit/commit/bd667b5cbb3f76abbd34edab0698aa3ed4b112b6))

## [0.8.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.7.2...v0.8.0) (2026-07-19)


### ⚠ BREAKING CHANGES

* **skills:** the skill directory and name change from `design-handoff` to `implement-design`. Repos that vendor it via skills-sync keep a stale `design-handoff/` directory until it is removed; re-sync and delete the old directory. Invoke as `/implement-design`.

### Features

* **design-handoff:** always ship downloadable logos on /brand ([#106](https://github.com/evanharmon1/harmon-devkit/issues/106)) ([e1bd734](https://github.com/evanharmon1/harmon-devkit/commit/e1bd73483efea46312e41dea1d0a61c310c55f4b))
* **skills:** rename design-handoff to implement-design ([#108](https://github.com/evanharmon1/harmon-devkit/issues/108)) ([65edbb1](https://github.com/evanharmon1/harmon-devkit/commit/65edbb111c147e2c80029e0643234c5fd629db62))

## [0.7.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.7.1...v0.7.2) (2026-07-18)


### Bug Fixes

* update to harmon-init v4.1.0 and adopt the release-content guard ([#99](https://github.com/evanharmon1/harmon-devkit/issues/99)) ([4cb937d](https://github.com/evanharmon1/harmon-devkit/commit/4cb937d3f19ee41605d0caa79c667dd8497fa4d2))

## [0.7.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.7.0...v0.7.1) (2026-07-17)


### Bug Fixes

* **skills:** require safe design bundle ingestion ([#97](https://github.com/evanharmon1/harmon-devkit/issues/97)) ([1fccc29](https://github.com/evanharmon1/harmon-devkit/commit/1fccc29f850f12b43d9fc0c556e678861d1afe5b))

## [0.7.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.6.2...v0.7.0) (2026-07-16)


### Features

* **security:** align standardize-repo with the tiered repository scanning policy ([#94](https://github.com/evanharmon1/harmon-devkit/issues/94)) ([e243875](https://github.com/evanharmon1/harmon-devkit/commit/e243875c33edb4aa5b2cbbae57c4dff507f3de56))
* **standardize-repo:** add bot PAT setup guidance to the post-generation checklist ([#93](https://github.com/evanharmon1/harmon-devkit/issues/93)) ([338f89b](https://github.com/evanharmon1/harmon-devkit/commit/338f89b0e6191ceb87cd422c372d0c147fe38936))

## [0.6.2](https://github.com/evanharmon1/harmon-devkit/compare/v0.6.1...v0.6.2) (2026-07-13)


### Bug Fixes

* **skills:** harden sync-skills dest against absolute/traversal paths ([#89](https://github.com/evanharmon1/harmon-devkit/issues/89)) ([a81bb40](https://github.com/evanharmon1/harmon-devkit/commit/a81bb4056b12639166a1c7970357461335354297))

## [0.6.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.6.0...v0.6.1) (2026-07-13)


### Bug Fixes

* **skills:** design-handoff review-finding fixes (CodeRabbit on ponderous-site[#31](https://github.com/evanharmon1/harmon-devkit/issues/31) + lawnomator-site[#14](https://github.com/evanharmon1/harmon-devkit/issues/14)) ([#86](https://github.com/evanharmon1/harmon-devkit/issues/86)) ([61534e2](https://github.com/evanharmon1/harmon-devkit/commit/61534e29459a0bb249eff1e22f25e2ac0ae65e68))

## [0.6.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.5.0...v0.6.0) (2026-07-12)


### Features

* **skills:** local-skill-safe sync engine + standardize-repo fixes ([#82](https://github.com/evanharmon1/harmon-devkit/issues/82)) ([ce46861](https://github.com/evanharmon1/harmon-devkit/commit/ce468612d90e5bc4eca8ca5de18ad677e3ad0340))

## [0.5.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.4.0...v0.5.0) (2026-07-11)


### Features

* **skills-sync:** vendor & sync shared agent skills from harmon-devkit ([#76](https://github.com/evanharmon1/harmon-devkit/issues/76)) ([24ae0d0](https://github.com/evanharmon1/harmon-devkit/commit/24ae0d02ed3bbe42b616f69f6db33accc9460b32)), closes [#53](https://github.com/evanharmon1/harmon-devkit/issues/53)

## [0.4.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.3.1...v0.4.0) (2026-07-07)


### Features

* **design-handoff:** harden the skill from a live handoff run ([#74](https://github.com/evanharmon1/harmon-devkit/issues/74)) ([b0d12d1](https://github.com/evanharmon1/harmon-devkit/commit/b0d12d1a43281fe4cf597c30e9932c00d03c4803))

## [0.3.1](https://github.com/evanharmon1/harmon-devkit/compare/v0.3.0...v0.3.1) (2026-07-07)


### Bug Fixes

* **standardize-repo:** --show shows all drift + update-mode guidance ([#71](https://github.com/evanharmon1/harmon-devkit/issues/71)) ([52a71b6](https://github.com/evanharmon1/harmon-devkit/commit/52a71b6d21c3ecd5e32f79876bf650c868d90bb8))

## [0.3.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.2.0...v0.3.0) (2026-07-04)


### Features

* **design-handoff:** session-hardened gates, assets, and guidance from the ponderous-web v2 run ([#60](https://github.com/evanharmon1/harmon-devkit/issues/60)) ([c75baea](https://github.com/evanharmon1/harmon-devkit/commit/c75baeada3385a4199a30d5890bd11d10a9cc5ca))

## [0.2.0](https://github.com/evanharmon1/harmon-devkit/compare/v0.1.0...v0.2.0) (2026-07-01)


### Features

* add ai/ design skill suite and document it in CLAUDE.md + README ([#8](https://github.com/evanharmon1/harmon-devkit/issues/8)) ([c5ab996](https://github.com/evanharmon1/harmon-devkit/commit/c5ab9967de1ae77d5d46ac83654a7bb38fbb83c2))
* **skills:** add standardize-repo skill ([#13](https://github.com/evanharmon1/harmon-devkit/issues/13)) ([a35b837](https://github.com/evanharmon1/harmon-devkit/commit/a35b83748e4ea1bc39b8bbab58fbcbc1bb35f632))
* **skills:** upgrade design-handoff for greenfield + real export bundle ([#9](https://github.com/evanharmon1/harmon-devkit/issues/9)) ([5e8f9d7](https://github.com/evanharmon1/harmon-devkit/commit/5e8f9d77f4fafc57ff61412c883df7784f2f339f))
* **standardize-repo:** add update mode + template drift detection ([#28](https://github.com/evanharmon1/harmon-devkit/issues/28)) ([b942d17](https://github.com/evanharmon1/harmon-devkit/commit/b942d1737b7b230899362297e1d23d6cbd54ed60))
* **standardize-repo:** audit for status:setup + universal Taskfile targets ([#26](https://github.com/evanharmon1/harmon-devkit/issues/26)) ([da89dd9](https://github.com/evanharmon1/harmon-devkit/commit/da89dd93c8887064d2779fb0e35843f6be6f5859))
* **standardize-repo:** detect missing template files, not just drift ([#34](https://github.com/evanharmon1/harmon-devkit/issues/34)) ([b37beda](https://github.com/evanharmon1/harmon-devkit/commit/b37bedab1ea782e36d943eeeba5147d9aeccad68))
* **standardize-repo:** enforce the workflow↔Taskfile contract in verify-applied ([#35](https://github.com/evanharmon1/harmon-devkit/issues/35)) ([7203465](https://github.com/evanharmon1/harmon-devkit/commit/7203465b95243a560c29f99f33f46751a8b338c2))
* **standardize-repo:** guard against CODEOWNERS owner drops on adopt ([#43](https://github.com/evanharmon1/harmon-devkit/issues/43)) ([0a318ce](https://github.com/evanharmon1/harmon-devkit/commit/0a318ce6f4bcbf58f1f389e5c49b04543054fd1a))


### Bug Fixes

* make lint:markdown a read-only gate + codify the standard ([#44](https://github.com/evanharmon1/harmon-devkit/issues/44)) ([63b8784](https://github.com/evanharmon1/harmon-devkit/commit/63b87840fdae953f983bb693c51ac01e38c0a992))
* **standardize-repo:** adopt-doc + verify-applied fixes from v2→v3 stack work ([#41](https://github.com/evanharmon1/harmon-devkit/issues/41)) ([67b88d1](https://github.com/evanharmon1/harmon-devkit/commit/67b88d1e715f07bdf03ccc9db494483c05e01aec))
* **standardize-repo:** align org Project Status options with renamed automation ([#48](https://github.com/evanharmon1/harmon-devkit/issues/48)) ([6c59c40](https://github.com/evanharmon1/harmon-devkit/commit/6c59c4055ba1f9ab1a7e4af3bacdf728866e04b0))
* **standardize-repo:** scan only non-ignored files for template markers ([#22](https://github.com/evanharmon1/harmon-devkit/issues/22)) ([3416e67](https://github.com/evanharmon1/harmon-devkit/commit/3416e67c7b842ddc893f3c92939a75f42c3a4c7b))
* **standardize-repo:** stop two audit false positives ([#30](https://github.com/evanharmon1/harmon-devkit/issues/30)) ([137ac54](https://github.com/evanharmon1/harmon-devkit/commit/137ac5460489e95126d1f6042228d3702c22f161))

## [Unreleased]

### Added

- Initial repository scaffolding generated from [harmon-init](https://github.com/evanharmon1/harmon-init) on 2026-06-27.
