# Recorded answers of the CodeRabbit CLI

Standard output of `coderabbit review --agent --fresh --committed --base-commit <commit>`,
version 1.20261221.1, recorded on 2026-12-26 on throwaway repositories of two
commits. `scripts/test-finder-review.sh` replays them, because CI has neither
the tool nor a sign-in. The local path in `workingDirectory` is replaced;
nothing else is.

| File | Exit code | What it was |
| --- | --- | --- |
| `finding.jsonl` | 0 | One changed file with a defect in it |
| `clean.jsonl` | 0 | Files added, deleted, renamed, empty, binary, a symlink and a mode change |
| `unverified.jsonl` | 0 | The reviewed commit filters `calc.py` out in `.coderabbit.yaml` |
| `no-changes.jsonl` | 0 | Two commits with the same tree |
| `signed-out.jsonl` | 1 | No sign-in on the machine |
| `bad-base.jsonl` | 1 | A base commit that does not exist |

`unverified.jsonl` names `calc.py` as reviewed and says nothing about the defect
of `finding.jsonl` in it. That happened in both runs with the filter, and the
defect was found in all three without it, so the list of reviewed files does not
show what a filter left out.

The answer to a rate limit has not been seen, so there is no file for it.
