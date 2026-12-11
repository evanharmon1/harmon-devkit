# Specialized checks

Select the sections that fit the scope. For a comparison, record the version
or date on both sides. Apply the skill's read-only and external-access rules
throughout, including to comparators, images, and agent runs.

## Agent and prompt behavior

Pick a real handoff. Put the sender's promised output beside the receiver's
accepted input, including required fields, ownership of the next action,
fallbacks, and the signal that ends or retries the workflow. Compare the
instructions with the schema, its consumers, and a sanitized trace or existing
offline fixture. Exercise an ordinary case and a missing or malformed input
through the consumer when feasible. Check whether disagreement loses work,
repeats an action, or reports success prematurely.

Record the input, observable output, and downstream decision. For static
inspection, cite the conflicting instructions and mark runtime behavior
unverified. Use synthetic data for trials. Live model calls, paid services,
and actions taken by target agents require their own authorization.

## Multi-device UI journeys

Inventory routes and the tasks they support. Choose a consequential journey,
such as completing setup or recovering an interrupted edit. Walk it on a
local demo with representative desktop, tablet, and phone viewports. Record
the viewport dimensions, input method, steps, expected outcome, and observed
result. Include keyboard navigation, focus visibility and movement, zoom or
reflow, and errors that need to be announced. A screenshot can establish clipped
content. Keyboard and assistive-technology behavior need their own evidence.

Capture redacted screenshots for visible failures when permitted. For a serious
design issue, include an annotated alternative or a small mockup if it helps
explain the fix. Label it as a proposal. Name any missing browser, device,
assistive technology, or blocked journey in coverage.

## Architecture alternatives

Start with a change that forced callers to coordinate or modify several
modules. Apply the deletion test on paper. If the module disappeared,
which decisions and responsibilities would its callers have to take over?
Draw the current and proposed call or data flow for a promising alternative.
Compare keeping the existing interface with at least one plausible change.
Name the behavior the interface would hide, the tests that could exercise
it, migration costs, and any relevant architecture decision.

Report which option the evidence favors and why. If the choice depends on a
maintainer's constraint, record the question and the decision it would change.
Keep diagrams and design proposals in the audit artifacts.

## Fleet consistency

Identify the applicable shared standard and its pinned revision, adoption
profile, and documented exceptions. A sibling repo can supply a comparison
when access is in scope. Establish which provisions actually bind this repo
before treating a difference as drift. For example, trace a prescribed release
gate from the template through the consuming workflow to the job that runs it.
Record each material difference with the rule, local evidence, operational
effect, and any intentional exception. If the baseline is unavailable, identify
it as the missing input. Avoid treating the most common practice as policy.

## Market positioning

When product comparison is in scope, identify the intended user, the job they
need to do, and plausible alternatives for that same job. Use supplied sources
or authorized public research. Compare the same edition, platform, and task
on dated first-party evidence, such as installation guides, feature docs, or
release notes. Disclose unknowns and distinguish runtime observations from
vendor claims.

Show the comparison by user task and explain which differences could affect
adoption. Keep product opportunities separate from defects and severity
counts. An alternative offering a feature is evidence about positioning.
A defect needs evidence that this repository breaks its own contract.
