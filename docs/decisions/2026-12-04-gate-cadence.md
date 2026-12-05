# Gate cadence: verify at the ends, check in between

Date: 2026-12-04

## Status

Proposed. The maintainer set the cadence in the design session of 2026-12-04.
It is implemented with the `[gates.<name>]` tables specified in
[specs/dev-flow-v3.md](../../specs/dev-flow-v3.md). Until then every code push
passes `verify`, as `AGENTS.md` says.

## Context

Today every push that touches code passes `task verify`, and a fix round runs
it twice: once in the implementer and again in the push broker. `verify` takes
10–30 minutes in harmon-devkit and is the heaviest thing a machine runs. One
fix round has a median of 1.39 hours there, and local confidence stages take
61% of the time from claim to merge.

What that verification buys is small. The first CI run on a PR failed on 0 of
45 harmon-devkit PRs and 9% of ponderousdev/omator PRs. On omator, two local
rounds took about 13 minutes before the draft PR and four took 3.2 hours.

The maintainer does not read diffs, so a lighter gate must not make a fix
less proven than it is today.

## Decision

- **After implementation:** `verify`.
- **After each fix round:** `check`, plus targeted tests the fixing agent
  names for that fix.
- **Before the lane PR:** `verify` and `security`.
- **After the lane PR exists:** `check` and targeted tests locally. CI is the
  proof.
- **Every push:** the secret scan. This is not configurable.
- **Each fix for a confirmed finding** carries a test that fails before the
  fix and passes after it, where a test can express the defect.
- **An unchanged tree need not be verified twice, where a repository opts
  in.** No gate result is reused by default. A repository may list a gate
  that reads only the tree; its result is then keyed by the tree, the gate
  and the governing commit. A gate that reads more than the tree is never
  reused: the secret scan reads history and runs on every push.
- A fix forced by the final `verify` owes no new local confidence round
  where a gating PR finder reviews the published head. Where none gates, it
  owes one confirming round within the cap.

The cadence is a named `[gates.<name>]` table that a rigor level selects, so
a level or a repository can run more.

### Alternatives rejected (the explicit "not")

- **Not `verify` on every push.** It repeats what CI proves and is the main
  source of machine overload.
- **Not `check` alone on a fix round.** A lint pass says nothing about
  whether the fix works. The targeted tests and the fail-then-pass test are
  what replace the full run.
- **Not skipping the second `verify`.** Fix rounds change the tree, and the
  PR should open on a tree that passed the whole gate.
- **Not trusting a published commit status in CI.** A status an agent wrote
  is evidence for the flow and never a substitute for the CI run.

## Consequences

- A change sees full verification twice before its PR exists, or once where
  the repository opted `verify` into reuse and no fix changed the tree.
- A fix round costs minutes.
- Choosing the targeted tests is a judgment the agent makes and records. A
  poor choice is caught by the `verify` before the PR and by CI, later than
  today.
- The "every push passes its round gate" invariant stays. What changes is
  which gate a fix round resolves to.
- About a dozen enforcement points name `verify` directly, among them the
  push broker, the implementer agent and the stage skills. They move to the
  resolved gate.
