# Dev flow v3: workflow diagrams

These diagrams show the planned dev flow that
[specs/dev-flow-v3.md](../../specs/dev-flow-v3.md) specifies. They describe a
design, not what runs today: until the implementing milestones land, the flow
in `AGENTS.md` applies. The spec is the source of truth; when a diagram and
the spec disagree, the spec wins.

Terms such as batch, lane PR and `batched` are defined in the
[glossary](../glossary.md).

## From issue to the default branch

One issue's trip, with the batch it travels in.

```mermaid
flowchart TD
    issue["Issue: Risk, Complexity, derived Tier"] --> plan["Orchestrator plans batches and the ready set"]
    plan --> lane["Lane branches from the batch tip"]

    subgraph local ["Local loop, one lane"]
        lane --> impl["Implement"]
        impl --> v1["verify"]
        v1 --> chal["Challenge rounds"]
        chal --> rev["Review rounds"]
        rev --> v2["verify and security"]
    end

    v2 --> lpr["Lane PR into the batch, opened as a draft"]

    subgraph lanepr ["Lane PR"]
        lpr --> lci["CI: build and test, security scan"]
        lpr --> lrev["Gating PR review, requested with the push"]
        lci --> lgate{"Lane handoff check"}
        lrev --> lgate
        lgate -- "fails" --> fixpush["Fix push: check and targeted tests"]
        fixpush --> lpr
    end

    lgate -- "passes" --> merge["Orchestrator squash-merges into the batch"]
    merge --> batched["Issue labelled batched"]
    batched --> more{"Target reached with no sealed batch waiting, or a hard cap?"}
    more -- "no" --> plan
    more -- "yes" --> seal["Batch sealed"]

    subgraph batchpr ["Batch PR"]
        seal --> bpr["Batch PR into the default branch"]
        bpr --> bci["Full CI: build, security, Preview, end-to-end"]
        bpr --> brev["Deep review across the issues"]
        bci --> bgate{"Batch handoff check"}
        brev --> bgate
        bgate -- "confirmed finding or red CI" --> fixpr["Fix PR into the batch"]
        fixpr --> bpr
    end

    bgate -- "passes" --> report["Merge-ready report, exceptions first"]
    report --> human["Maintainer merges by rebase merge"]
    human --> main["Default branch: one commit per lane PR"]
    main --> closed["Issues close, production deploys"]
```

## Branches and pull requests

Three issues in one batch. Issue 102 depends on 101, so its lane starts only
after 101 is in the batch. Issue 103 is independent and runs beside 101.

The diagram draws each lane merge and the final landing as merge commits,
because that is what the notation offers. In practice a lane PR is
squash-merged into one commit on the batch, and the batch PR is rebase-merged,
so the default branch receives those three commits and no merge commit. Real
branch names use a slash, such as `batch/7`.

```mermaid
gitGraph
    commit id: "default branch tip"
    branch batch-7
    checkout batch-7
    branch lane-101
    checkout batch-7
    branch lane-103
    checkout lane-101
    commit id: "101 work"
    commit id: "101 fix round"
    checkout lane-103
    commit id: "103 work"
    checkout batch-7
    merge lane-101 id: "feat 101, squashed"
    branch lane-102
    checkout lane-102
    commit id: "102 work"
    checkout batch-7
    merge lane-103 id: "fix 103, squashed"
    merge lane-102 id: "feat 102, squashed"
    checkout main
    merge batch-7 id: "batch PR, rebase merge"
```

## What runs on each pull request

| | Lane PR | Batch PR |
|---|---|---|
| Base | The batch branch | The default branch |
| Size | One issue | The batch: 5 issues by target, 15 at most |
| Build and test | Yes | Yes |
| Security scan | Yes | Yes |
| Preview deploy and end-to-end tests | Only on request | Yes, required |
| Current with its base | Not required | Required |
| AI review | Gating PR finder per issue; others advisory | One deep review across the issues, from another model family |
| Who merges | The orchestrator | The maintainer, always |
| Merge method | Squash | Rebase merge |

Between lane merges, the batch tip runs a build so a broken batch is found at
the merge that broke it.

## The local loop and its gates

Full verification runs once after implementation and once before the PR. A
fix round in between runs the fast gate and the tests that prove the fix.

```mermaid
flowchart TD
    impl["Implement"] --> verify1["verify"]
    verify1 --> stage["Confidence round: challenge, then review"]
    stage --> adj{"Confirmed findings to fix?"}
    adj -- "yes" --> fix["Fix round"]
    fix --> proof["Test that fails before the fix and passes after"]
    proof --> check["check and targeted tests"]
    check --> scan1["Secret scan, then push"]
    scan1 --> stage
    adj -- "no, stage converged" --> next{"Both stages converged?"}
    next -- "no" --> stage
    next -- "yes" --> same{"verify opted into reuse, and tree unchanged since the first verify?"}
    same -- "yes" --> sec["security"]
    same -- "no" --> verify2["verify"]
    verify2 --> sec
    sec --> pr["Open the lane PR as a draft"]
    pr --> after["After the PR: check and targeted tests per fix push; CI is the proof"]
```

## An issue's states

```mermaid
stateDiagram-v2
    [*] --> Open
    Open --> Slated : enters an orchestrator plan
    Slated --> Working : claimed, lane dispatched
    Working --> LanePR : draft lane PR opened
    LanePR --> Working : fix push needed
    LanePR --> Batched : orchestrator merges the lane PR
    Batched --> Slated : removed from the batch by a rebuild
    Batched --> Closed : its commit reaches the default branch
    Closed --> [*]
```

`Batched` is the `batched` label on the still-open issue. An issue is
complete only when it is closed by its commit landing.

## A batch's states

```mermaid
stateDiagram-v2
    [*] --> Filling : created from the default branch tip
    Filling --> Filling : lane PR merged
    Filling --> Sealed : target reached with nothing waiting ahead, or a hard cap
    Sealed --> Sealed : fix PR merged
    Sealed --> Sealed : default branch moved, clean update-branch catch-up, CI again
    Sealed --> Rebuilt : catch-up conflict or not rebaseable, stacked parent rebuilt, or an issue removed
    Rebuilt --> Sealed : fresh branch, full CI again
    Sealed --> MergeReady : batch handoff check passes
    MergeReady --> Sealed : late finding, red CI, or the base moved
    MergeReady --> Landed : maintainer merges
    Sealed --> Retired : a removal left no issues
    Filling --> Retired : limit reached with nothing merged
    Landed --> [*]
    Retired --> [*]
```

## How the policy resolves

Which input decides which part of a run.

```mermaid
flowchart LR
    risk["Issue Risk"] --> derived["Derived rigor"]
    risk --> tier["Issue Tier"]
    cx["Issue Complexity"] --> tier
    op["Operator instruction: per issue, then per orchestration"] --> rigor["Resolved rigor level"]
    derived --> rigor
    default["Repo default rigor"] --> rigor

    tier --> impl["Implementer tier"]
    rigor --> rounds["Rounds: how many"]
    rigor --> breadth["Breadth: finders per round, sub-agent budget"]
    rigor --> gates["Gate cadence"]
    rigor --> offsets["Checker tier offsets and effort"]
    impl --> checkers["Challenger and reviewer tiers"]
    offsets --> checkers

    orch["Orchestration table and operator lane instruction"] --> lanes["Lanes working and in flight"]
    machine["Machine capacity"] --> lanes
```

Rigor never reaches the implementer tier unless a level's
`implementer_tier_bump` is set above 0.

## Sharing a machine

Two orchestrations in separate containers on one host ask for a heavy gate at
the same moment.

```mermaid
sequenceDiagram
    participant LA as Lane, orchestration A
    participant LB as Lane, orchestration B
    participant R as Gate runner
    participant M as Machine

    LA->>R: run verify
    R->>M: read load and free memory
    M-->>R: room for one heavy gate
    R-->>LA: admitted, 8 workers, ports leased
    LB->>R: run verify
    R->>M: read load and free memory
    M-->>R: no room
    R-->>LB: wait
    LA->>R: verify finished, cost recorded
    R->>M: read load and free memory
    M-->>R: room for one heavy gate
    R-->>LB: admitted, 8 workers, ports leased
```

Each container runs its own copy of the runner. The diagram shows requests
that arrive one after the other. When the host mounts a shared directory into
every container, a runner takes a slot there before it starts a gate, so two
requests at the same moment are still admitted one at a time. Without that
directory the runners only read load, and two of them can admit together:
that mode is best effort and is reported as such.
