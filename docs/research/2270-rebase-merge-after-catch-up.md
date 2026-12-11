# Rebase merge after a catch-up

Date: 2026-12-10 · Issue: evanharmon1/harmon-devkit#2270 · Part of
evanharmon1/harmon-devkit#2256 · Spec:
[specs/dev-flow-v3.md](../../specs/dev-flow-v3.md) § "When the default branch
moves"

## Question

A batch reaches the default branch by rebase merge so that each lane PR becomes
one commit there. Does that still hold after the batch was caught up with
GitHub's update-branch, which adds a merge commit to the batch? And does a
linear-history ruleset accept the result?

## Answer

- **One commit per lane PR survives a clean catch-up: yes.** After an
  update-branch merge commit, the rebase merge landed exactly one commit per
  lane PR, in order, with its title, message and closing keyword intact. The
  catch-up merge commit did not land. Observed twice: once where the default
  branch moved on a file no lane touched (variant A), and once where it made a
  non-conflicting edit to a file a lane touched (variant B).
- **The linear-history ruleset accepts the merge: yes.** Both rebase merges
  succeeded under an active `required_linear_history` ruleset on the default
  branch. The same ruleset refused a merge-commit merge and a pushed merge
  commit, so it was enforced and not merely present.
- **A catch-up that resolves a conflict does not work: GitHub refuses it.**
  update-branch refuses a conflicting catch-up (HTTP 422). A conflict resolved
  in a merge commit on the batch leaves the PR mergeable, but `rebaseable`
  turns false and the rebase merge is refused (HTTP 405, "This branch can't be
  rebased"). A rebuild of the same batch from the current default branch
  landed one commit per lane PR (variant C).

**Rebuild rule.** What the observations imply, for a sealed batch created
from the default branch with an open batch PR (the only shape the spike
exercised): a clean catch-up by update-branch, followed by a rebase merge,
keeps one commit per lane PR. A catch-up that conflicts (update-branch
refuses it), or one that leaves the batch PR not rebaseable, means the batch
is rebuilt on a fresh branch from the current default branch; a conflict
resolved in a merge commit on the batch cannot be rebase-merged. Every lane in
the spike still had a change to replay; a lane whose patch is already on the
default branch was not tested (see Limits). Inferred and
untested: whether update-branch may write to a batch branch under the planned
"Protect Batch" ruleset (it was never exercised), and how a stale
`expected_head_sha` is answered (none was ever sent). How the landing
procedure adopts this is evanharmon1/harmon-devkit#2287, under the
constraints below.

## Setup

Scratch repository:
<https://github.com/evanharmon1/scratch-2270-rebase-merge-spike> (public,
throwaway text files and scratch issues only). The maintainer may archive or
delete it. The account's plan cannot enforce rulesets on a private repository
(`GET …/rulesets` on its private repositories returns 403 "Upgrade to GitHub
Pro or make this repository public"), so the maintainer chose a public one.

- Merge methods: squash, rebase and merge commit all allowed
  (`allow_merge_commit: true`, so any refusal of a merge commit comes from the
  ruleset).
- Ruleset `29217483` `linear-history-on-main`: `enforcement: active`, target
  `~DEFAULT_BRANCH`, one rule, `required_linear_history`.
  `GET repos/…/rules/branches/main` returned exactly that rule.
- Seed commit `dd2f3ff` on `main`: a one-line README and, per variant, files
  `l1.txt`, `l2.txt`, `l3.txt` and `other.txt` of 20 numbered lines each.
- Scratch issues #1–#9, one per lane (variant A lanes 1–3 are #1–#3, B is
  #4–#6, C is #7–#9).

Per variant, the flow mirrors the spec's landing model:

1. `batch/<V>` is created from the `main` tip.
2. Three lane branches start from the batch tip. Lane *i* makes two commits to
   `<V>/l<i>.txt` (lines 2 and 4) and opens a lane PR into the batch.
3. Each lane PR is squash-merged with an explicit title and message carrying
   the closing keyword:
   `PUT /pulls/<n>/merge` with `merge_method=squash`, `sha=<head>`,
   `commit_title="feat(<V>): lane <V>-<i> change (#<n>)"`,
   `commit_message="Closes #<issue>"`. Lanes 2 and 3 were not caught up after
   lane 1 merged; their files are disjoint.
4. The batch PR `batch/<V> → main` is opened. Its body carries no closing
   keyword, so issues can only close through the lane commits.
5. `main` moves with one direct commit.
6. Catch-up: `PUT /pulls/<n>/update-branch` with `expected_head_sha=<head>`.
   The REST endpoint always merges; nothing was rebased.
7. `GET /pulls/<n>` after mergeability settles, recording `mergeable`,
   `mergeable_state` and `rebaseable`.
8. Land: `PUT /pulls/<n>/merge` with `merge_method=rebase`, `sha=<head>`.

## Results

| Variant | Default-branch move | update-branch | `rebaseable` after catch-up | Rebase merge | Commits landed |
|---|---|---|---|---|---|
| A | `A/other.txt` line 10 (untouched by lanes) | merged, `1339398` | `true` (`clean`) | succeeded, `8bdfbc9` | 3, no merge commit |
| B | `B/l1.txt` line 15 (lane B-1's file, non-conflicting) | merged, `22d8508` | `true` (`clean`) | succeeded, `c945b38` | 3, no merge commit |
| C | `C/l1.txt` line 2 (lane C-1's line, conflicting) | refused, 422 | `false` (`clean`) after a local resolving merge `4c0cf5e` | refused, 405 | none |
| C rebuild | — | — | `true` (`clean`) | succeeded, `949c3e5` | 3, no merge commit |

### Variant A — the default branch moved on an untouched file

Batch PR #13. Lane PRs #10, #11 and #12 squash-merged into `batch/A` as
`3c9c1f6`, `7db5e80` and `1ffd996`. `main` moved to `7074449`.

- Before the catch-up: head `1ffd996`, `mergeable: true`,
  `mergeable_state: clean`, `rebaseable: true`, 3 commits.
- update-branch returned `{"message":"Updating pull request branch."}`. The
  new head was `1339398d84ad453baf22d6963a764378841f3a8e`, message
  `Merge branch 'main' into batch/A`, parents `1ffd996…` (the old head) then
  `7074449…` (the `main` tip), committer GitHub, signature verified.
- After the catch-up: `mergeable: true`, `mergeable_state: clean`,
  `rebaseable: true`, 4 commits.
- The rebase merge returned
  `{"sha":"8bdfbc924a48e244d23e1dde4283f8a2b0dd10b0","merged":true}`.

`git log --format='%H %P %s'` on `main` afterwards:

```text
8bdfbc924a48e244d23e1dde4283f8a2b0dd10b0 18aace8265f70992667c103cd8bd8f3e29c3801d feat(A): lane A-3 change (#12)
18aace8265f70992667c103cd8bd8f3e29c3801d ca2c16626dc4cf116c09f95e6fd012244cb9fa8f feat(A): lane A-2 change (#11)
ca2c16626dc4cf116c09f95e6fd012244cb9fa8f 7074449d56fea75e14c5fa2900ff0ebbc8f51bd0 feat(A): lane A-1 change (#10)
7074449d56fea75e14c5fa2900ff0ebbc8f51bd0 dd2f3ff23935d5e79741ecbb19e1aac3405e47a4 chore: move main (A other line 10 edited on main (variant A))
dd2f3ff23935d5e79741ecbb19e1aac3405e47a4  chore: seed scratch files for the #2270 spike
```

Each landed commit has one parent, and its message is unchanged (for example
`feat(A): lane A-1 change (#10)` / blank line / `Closes #1`).
`git rev-list --merges --count origin/main` was 0. Issues #1, #2 and #3
closed as completed. Their `closed` events name `ca2c166`, `18aace8` and
`8bdfbc9`, the rebased commits on `main`. The tree of `main` after landing
(`e25009f`) equals the tree of the caught-up batch head `1339398` that CI
would have tested.

### Variant B — a non-conflicting edit to a lane's file

Batch PR #17. Lane PRs #14, #15 and #16 squash-merged as `6b546f7`, `bc8749e`
and `4e7f1a1`. `main` moved to `be4e521`, editing line 15 of `B/l1.txt`.
Lane B-1 had edited lines 2 and 4 of the same file.

- Before the catch-up: `mergeable: true`, `clean`, `rebaseable: true`.
- update-branch moved the head to `22d8508bf5e4a34160b6c5790dc0286a139175fc`
  (`Merge branch 'main' into batch/B`, parents `4e7f1a1…` then `be4e521…`).
- After the catch-up: `mergeable: true`, `clean`, `rebaseable: true`.
- The rebase merge returned
  `{"sha":"c945b385bf25e35d13fde43815a7abcf9274cf37","merged":true}`.

```text
c945b385bf25e35d13fde43815a7abcf9274cf37 c6f90f4b76d80ae0c8980e1d700824fad25b067c feat(B): lane B-3 change (#16)
c6f90f4b76d80ae0c8980e1d700824fad25b067c 0a7abbf310eb99d7fb1f93894c20b8aabe45ada6 feat(B): lane B-2 change (#15)
0a7abbf310eb99d7fb1f93894c20b8aabe45ada6 be4e52102bdc8b724f27e37b985288ecc4cd3463 feat(B): lane B-1 change (#14)
be4e52102bdc8b724f27e37b985288ecc4cd3463 8bdfbc924a48e244d23e1dde4283f8a2b0dd10b0 chore: move main (B l1 line 15 edited on main (variant B))
```

There were no merge commits. Issues #4, #5 and #6 closed, named by
`0a7abbf`, `c6f90f4` and `c945b38`. The landed tree (`8a93478`) equals the
caught-up head's tree. `B/l1.txt` on `main` carries both lane B-1's lines 2
and 4 and `main`'s line 15.

### Variant C — a catch-up that resolves a conflict

Batch PR #21. Lane PRs #18, #19 and #20 squash-merged as `85f817a`, `a6ab4a7`
and `104c41f`. `main` moved to `751fff4`, rewriting line 2 of `C/l1.txt`,
the line lane C-1 had edited.

- Before the catch-up: `mergeable: false`, `mergeable_state: dirty`,
  `rebaseable: false`.
- update-branch:
  `{"message":"merge conflict between base and head","status":"422"}`.
  The head did not move.
- A catch-up that resolves the conflict has to be made outside update-branch.
  `git merge --no-edit 751fff4` on `batch/C` conflicted in `C/l1.txt`. Line 2
  was resolved to combine both edits and committed as
  `4c0cf5e6d67ae4c53bb25abb243d143871623e91` (parents `104c41f…` then
  `751fff4…`), then pushed to `batch/C`.
- After the resolving catch-up: `mergeable: true`, `mergeable_state: clean`,
  **`rebaseable: false`**.
- The rebase merge was refused with
  `{"message":"This branch can't be rebased","status":"405"}`. `main` did not
  move, and issues #7–#9 stayed open.

`mergeable_state` reads `clean` here even though the rebase merge is refused.
Only `rebaseable` predicts the refusal, so a gate that checks the merge state
alone would report this batch landable.

### The ruleset is enforced

- Control PR #22 (one commit) with `merge_method=merge`:
  `{"message":"Merge commits are not allowed on this repository.","status":"405"}`,
  although the repository setting `allow_merge_commit` was `true`.
- A local merge commit `8b1c759` pushed directly to `main` was rejected:
  `GH013: Repository rule violations found for refs/heads/main. … This branch
  must not contain merge commits. Found 1 violation: 8b1c759…`.

The rebase merges in variants A and B, and of the rebuild below, therefore
passed an active, enforced `required_linear_history` rule.

### A rebuild of variant C

This is a manual demonstration of the alternative, not the rebuild mechanism
(that is evanharmon1/harmon-devkit#2287).

`batch/C-rebuild` was created from `main` (`751fff4`) and the three lane
commits were cherry-picked in order. Lane C-1's replay conflicted and was
resolved exactly as the catch-up had resolved it. The rebuilt head `389cd08`
has the same tree (`f643399`) as the resolving catch-up `4c0cf5e`.

Rebuild PR #23 reported `mergeable: true`, `clean`, `rebaseable: true`. Its
rebase merge returned
`{"sha":"949c3e570f848ff380c89fb58d77e4aac4a93aeb","merged":true}`:

```text
949c3e570f848ff380c89fb58d77e4aac4a93aeb d2e0d9dfd5e763d8ad2bc68272ed6b01118a5d58 feat(C): lane C-3 change (#20)
d2e0d9dfd5e763d8ad2bc68272ed6b01118a5d58 bc2d3b31b378139903715608cc731f816d63afb9 feat(C): lane C-2 change (#19)
bc2d3b31b378139903715608cc731f816d63afb9 751fff49ec7f67aabbd42d6473a6d50545b67d3a feat(C): lane C-1 change (#18)
751fff49ec7f67aabbd42d6473a6d50545b67d3a c945b385bf25e35d13fde43815a7abcf9274cf37 chore: move main (C l1 line 02 edited on main (variant C, conflicts with lane C-1))
```

Issues #7, #8 and #9 closed, named by `bc2d3b3`, `d2e0d9d` and `949c3e5`.
PR #21 was closed as superseded. The replayed C-1 commit needed a conflict
resolution, so under the spec's carry rule it owes a new review. C-2 and C-3
replayed cleanly.

## Further observations

- **The rebase merge re-commits under the merging user.** Squash commits on
  the batch are committed by GitHub and signature-verified (`3c9c1f6`:
  committer GitHub, `verified: true`). The rebased copies on `main` keep the
  author and author date. Their committer is the user who merged, with a new
  committer date, and they are unsigned (`ca2c166`: committer Evan Harmon,
  `verified: false`, reason `unsigned`). Inferred: a default branch whose rules
  require signed commits would not accept this landing as is. Not tested.
- **Issue closure works on the rebased commits.** The closing keyword in each
  squash commit's message closed its issue when the rebased copy reached the
  default branch, as the spec's lane-PR section expects. Every one of the nine
  scratch issues was closed by the commit carrying its keyword.
- **harmon-devkit's own default branch already fits.** Its effective rules on
  `main` are `creation`, `deletion`, `non_fast_forward`, `pull_request`
  (`allowed_merge_methods: ["squash","rebase"]`),
  `required_linear_history` and `required_status_checks`. It has no signature
  rule. The repository setting `allow_rebase_merge` is also `true` (live read,
  2026-12-11); a rule that lists rebase does not enable it without that
  setting. A rebase merge of a batch PR is therefore an allowed method there.
  Inferred from those two reads, the branch rules and the repository setting;
  no batch has landed there yet.

## Constraints for the landing procedure (#2287)

Each case below came from the challenge of this change, when it still wrote
the procedure into the spec. That procedure was deleted and handed to
evanharmon1/harmon-devkit#2287; every case is a required case that procedure
must handle, with a test where it can have one.

- **Authorization guard (challenge-r1-codex-adversarial-1).** A batch caught
  up by update-branch holds a GitHub merge commit and default-branch ancestry
  that map to no lane handoff (batch PR #13 showed 4 commits for 3 lanes). The
  "batch holds only what was authorized" guard must accept a verified server
  catch-up (parents, GitHub committer, web-flow signature) without accepting
  an arbitrary merge commit, or every clean catch-up orders a rebuild.
- **Superseded parent batch (challenge-r1-codex-adversarial-2).** A stacked
  batch whose parent was rebuilt without an issue can catch up cleanly onto
  the rebuilt parent while still carrying that issue's commits.
  `rebaseable: true` does not establish membership; the removal rule must
  still hold.
- **Indeterminate outcomes (challenge-r1-codex-adversarial-3).** A
  `rebaseable: null` or `mergeable_state: unknown` read on an open PR is
  pending (inferred; not observed on an open PR, see Limits), and a
  refusal for a stale `expected_head_sha` is a newer push, not a conflict.
  Neither may order a rebuild or supersede a batch PR.
- **Protect Batch ruleset (challenge-r1-codex-adversarial-4,
  challenge-r2-codex-adversarial-3).** The spike never ran update-branch on a
  batch branch under the planned ruleset or the orchestrator identity. The
  procedure must test it there, and route a confirmed policy refusal to a
  rebuild while keeping timeouts and ambiguous writes indeterminate, so a
  clean base move cannot strand the queue-head batch.
- **Review and CI after a clean catch-up (challenge-r1-codex-adversarial-5).**
  Variant B shows the batch diff can change under a clean catch-up while
  `rebaseable` stays true. Full CI runs on the caught-up head, and the batch's
  deep review carries only under the canonical diff digest; otherwise the
  owed review is requested.
- **Rebuild input (challenge-r1-codex-adversarial-6).** A batch that took a
  clean catch-up and later needs a rebuild must replay its recorded lane and
  fix commits only, never the earlier catch-up merge or base ancestry.
- **Still-filling batch (challenge-r1-codex-adversarial-7).** update-branch
  needs a pull request, and a batch has none until it seals. A batch still
  filling when its predecessor lands needs a defined way onto the new base.
- **ADR, diagram and governing commit (challenge-r1-codex-adversarial-8).**
  The batch-landing ADR's "a batch is never rewritten" section, the
  `Sealed --> Rebuilt` transition in `docs/dev-loop/dev-flow-v3.md`, and the
  spec's governing-commit table must all be updated with the procedure, so no
  document still orders a rebuild where the procedure catches up.
- **Governing inputs after a catch-up (challenge-r2-codex-adversarial-1).** A
  catch-up moves the batch's governing commit. If the default branch changed a
  finder prompt or the review guidelines without touching a batch file, the
  diff digest is unchanged, yet the review ran under inputs that no longer
  govern. Required reviewers and their inputs are resolved at the new
  governing commit, and only verdicts that still satisfy them carry.
- **Rebuild keeps the batch's state (challenge-r2-codex-adversarial-2).** A
  rebuild of a still-filling batch must not open a batch PR, supersede one, or
  owe seal-time CI and review. The batch PR, CI and review obligations follow
  the batch's state, unchanged by the rebuild.
- **Newer head on catch-up (challenge-r2-codex-adversarial-4).** An
  `expected_head_sha` refusal invalidates the snapshot that authorized the
  write. The procedure returns to the live gate (base, head, currency,
  authorization) under the existing "no newer push" contract; it never
  retries the write from the new head.
- **Stacked child of an unlanded parent (challenge-r2-codex-adversarial-5).**
  When the parent took a clean catch-up and is neither landed nor rebuilt, a
  rebuilt child starts from the parent's current tip, not the default branch,
  or it drops the parent content its commits were built on.
- **Parked batches are not caught up (challenge-r2-codex-adversarial-6).** A
  sealed batch parked behind another is not caught up on each default-branch
  move; only the merge-queue head is, and a parked batch's drift is reported.
- **Authorization acceptance criterion (challenge-r2-codex-adversarial-7).**
  The spec's checklist line "A batch holds only commits whose lane handoff
  check named that batch" must be restated in terms of batch content, with a
  positive case for a verified catch-up merge beside the retarget negative
  case.
- **Glossary rebuild entry (challenge-r2-codex-adversarial-8).**
  `docs/glossary.md` defines a rebuild as replaying "its commits" from the
  current default branch; it must exclude catch-up merges and name the right
  base for a stacked rebuild.
- **Tested tree equals landed tree (challenge round 2, attack scenario
  as-12).** A rebase merge replays the lane commits rather than landing the
  caught-up merge result. The tree it lands must equal the tree CI tested on
  the caught-up head. Variants A and B observed equality; a divergence is
  unevidenced, so the procedure checks it rather than assuming it.
- **Lane patch already upstream (challenge-r3-codex-adversarial-2).** When
  the default branch already holds a lane's exact change, that lane's replay is
  empty. Plain `git rebase` drops such a commit, and its closing keyword with
  it; whether GitHub's rebase merge does the same is untested. The procedure
  must handle this case and check the landed commits and issue state.

## Limits

- Each variant ran once, on 2026-12-10, against github.com. GitHub documents
  that a rebase merge is refused when rebasing is "considered unsafe", without
  a complete definition. Variant B is one non-conflicting same-file case, not a
  proof for every content shape, so `rebaseable` has to be read on the exact
  head rather than predicted.
- No CI or required checks were configured on the scratch repository. The
  variants test GitHub's merge mechanics and the linear-history rule only.
- omator's rules were not read. Whether its default branch allows rebase merges
  is unknown, and the rollout should read both its branch rules and its
  `allow_rebase_merge` repository setting.
- Every lane in every variant still had a non-empty change to replay. A lane
  whose patch is already on the default branch was not tested: plain
  `git rebase` skips such a commit, and its closing keyword with it, and
  whether GitHub's rebase merge does the same is unknown. The one-commit-per-lane
  result does not cover that shape.
- Only `main` had a ruleset. The batch branches had none, so update-branch
  writing its merge commit to a branch under the planned "Protect Batch"
  ruleset (pull requests required, required checks, squash only, no
  force-push), and under the orchestrator identity, is untested. Whether it is
  allowed there is unknown.
- `rebaseable` was read after mergeability settled. A later read of PR #21,
  during the challenge of this note, returned `rebaseable: null` and
  `mergeable_state: unknown`, but PR #21 was already closed as superseded, so
  that read is not evidence of an open PR still computing. That an open PR can
  read `null` while GitHub computes mergeability is inferred, not observed
  here.
- Not exercised: a stale `expected_head_sha` (inferred to be refused as a newer
  push, not a conflict), a batch stacked on another batch's tip, a batch with no
  batch PR yet, and a rebuild of a batch that had already taken a catch-up
  merge.
- No CI ran and no review was carried, so nothing here shows that a batch's
  review covers its caught-up head. Variant B kept `rebaseable: true` while the
  default branch changed a lane's file, so the batch diff can change under a
  clean catch-up.

## Reproducing

The repository and its PRs (#10–#23), issues (#1–#9) and ruleset are left in
place. Every command above was a `gh api` REST call or a plain `git` command
against a local clone; the SHAs and responses quoted here are from that run.
