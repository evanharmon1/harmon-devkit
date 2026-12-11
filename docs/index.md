# Harmon DevKit Documentation

My personal developer kit: reusable templates and boilerplates, standalone scripts, and AI assets (skills, prompts, agents, schemas).

This is the **hub** — read it when you're unsure where something belongs. It
**routes; it does not hold facts.** Every doc has a *type* and lives in a
*bucket*.

## The four buckets

| Bucket | Answers | Holds |
|---|---|---|
| [product/](product/index.md) | **Why does it exist / who is it for?** | business & problem-space knowledge — the non-code, non-how layer |
| [architecture/](architecture/index.md) | **How is it built / secured / governed / tested?** | the durable narrative of how the system *is*; home for subject hubs |
| [decisions/](decisions/index.md) | **Why was this choice made?** | append-only, backward-looking records — they stop agents from "helpfully" undoing deliberate choices |
| [guides/](guides/index.md) + [runbooks/](runbooks/index.md) | **How do I do X?** | procedures — `guides/` are calm (read in advance), `runbooks/` are crisis (read under pressure) |

## Doc types

- **Hub** — every `index.md`. Routes to where facts live; never duplicates them.
- **Typed** — holds one kind of content (a vision, an ADR, a guide…).
- **Flat lookup** (root) — [conventions.md](conventions.md), [glossary.md](glossary.md): grep them, don't read them.
- **Procedural, run-once** — [CHECKLIST.md](CHECKLIST.md): tick through once when the repo is created, then ignore.

## Where things are

| Area | Where |
|---|---|
| Conventions (enforced rules) | [conventions.md](conventions.md) |
| Review guidelines (what every reviewer is told; the normative severity scale) | [review-guidelines.md](review-guidelines.md) |
| Glossary (term → definition) | [glossary.md](glossary.md) |
| Product — vision, roadmap, domain | [product/](product/index.md) |
| Architecture (subject hubs) | [architecture/](architecture/index.md) — ci-cd, security, branch-protection, tests |
| Decisions (ADRs) | [decisions/](decisions/index.md) |
| Dev loop reference | [dev-loop/label-lifecycle.md](dev-loop/label-lifecycle.md) — label transitions; [dev-loop/dev-flow-v3.md](dev-loop/dev-flow-v3.md) — diagrams of the planned v3 flow |
| Research notes (experiments and their answers) | `research/` — [2270-rebase-merge-after-catch-up.md](research/2270-rebase-merge-after-catch-up.md) (rebase merge after a catch-up) |
| Guides (calm how-tos) | [guides/](guides/index.md) — onboarding, deploying, troubleshooting, devcontainers, devflow, skills-pin-policy |
| Runbooks (crisis procedures) | [runbooks/](runbooks/index.md) |
| Project management (GitHub Projects) | [project-management.md](project-management.md) |
| Post-generation setup | [CHECKLIST.md](CHECKLIST.md) |
| Active change planning (OpenSpec) | [`../openspec/changes/`](../openspec/changes/) — proposals, designs, tasks, and capability delta specs |
| Milestone-level anchor specs | [`../specs/`](../specs/) |

Design intent is at [`../DESIGN.md`](../DESIGN.md). Active OpenSpec changes live
under [`../openspec/changes/`](../openspec/changes/); their capability deltas are
the implementation-ready contract for the change, while [`../specs/`](../specs/)
holds milestone-level anchor specs. Validate that planning surface with
`task openspec:validate`, and guard the vendored OpenSpec workflow skills with
`task validate:openspec-skills`. Tests remain in [`../tests/`](../tests/) at the
repo root.
