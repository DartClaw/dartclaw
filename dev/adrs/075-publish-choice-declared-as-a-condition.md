# ADR-075: A Definition Declares When It Publishes, and the Engine Records the Choice

**Status:** Accepted 2026-12-25 for 0.32
**Deciders:** DartClaw team (owner decisions, 2026-12-25)

**Related:** [ADR-041](041-framework-agnostic-workflow-engine-generic-output-validation.md) (the engine names no built-in), [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) (one authority per concern), [ADR-063](063-workflow-git-candidate-approval.md) (candidate approval), [ADR-066](066-standalone-publish-opens-the-pull-request.md) (a handed-off pull request must be opened).

## Context

In 0.31 a definition publishes always or never (`gitStrategy.publish.enabled`). `implement-plan` runs both a plan and one story of it. A plan is published. A user who runs one story usually wants to look at the work before anything leaves the machine.

Gating the `ship` step on a variable in YAML cannot express that. Publish requires the pull request handoff `ship` writes (`gitStrategy.publish.pullRequest`), so a run that skips `ship` fails at publish, and cleanup then deleted the unpushed work.

Two facts bound what a run may choose:

- For a project with a `remote`, DartClaw works in its own clone, under `serve` and standalone alike. Work left there is out of the user's sight.
- An `--inline` run has no branch of its own to publish from.

## Decision

**`gitStrategy.publish.when` is a condition the engine evaluates once per run into `publish.choice`. Steps and host code read that recorded choice and never the condition's inputs.**

- **D1 – Key and evaluator.** `publish.when` uses the `entryGate` grammar and `GateEvaluator`, the only condition evaluator. It may read a declared variable, a step output or `publish.local_ending`. Anything else, and a `when` without `enabled: true`, fails validation. Without `when` the choice is `publish`, as in 0.31.
- **D2 – When it is recorded.** The executor records the choice before a top-level step, as soon as every key the condition reads has a value, and at the latest before the first step whose `entryGate` reads `publish.choice` and at completion. It is never overwritten, so resume and retry keep it. No step may declare `publish.choice`, `publish.local_ending` or `publish.local_reason` as an output.
- **D3 – Host statement.** At start the host states `publish.local_ending`: `unavailable` for a project with a remote, else `available`. The condition is one predicate, `workflowProjectHasNoRemote`, which also selects the publish arm, so the statement and the publish cannot disagree.
- **D4 – Refusals.** A `local` choice on a project that only publishes fails the run before the next step. An `--inline` start of a publishing definition records `local` with its reason, or is refused before a run exists where a local ending is `unavailable`. Both live in the engine, so they hold for every definition, and neither names a built-in or its variables. A definition that itself declares `worktree: inline` keeps its publish: only an `--inline` start drops it. A start that is sure to end locally (`--inline`, or start values that alone make the condition false) needs no `origin` and no pull-request base; every other start of a publishing definition that works in its user's checkout, on a local-path project or on none, is refused without an `origin`, and on a local-path project without a base (owner decision, 2026-12-26).
- **D5 – The built-in's condition.** `implement-plan` declares `PUBLISH` (default `auto`), gates `ship` on `publish.choice == publish`, and sets `when: PUBLISH == true || PUBLISH == auto && run_scope == plan || PUBLISH == auto && publish.local_ending == unavailable`.
- **D6 – A local ending completes the run.** It moves the Project Base Branch forward to the result. Where it cannot, the work stays on the Integration Branch with `publish.local_reason`. A result that changes an execution surface also stays there instead of holding for approval, because a standalone run cannot release a hold.
- **D7 – No end of a run deletes undelivered work.** Cleanup deletes a local branch only when its commits are all on the base (or its `origin` copy) or were pushed by the completed run's publish.

## Consequences

- A custom definition gets the choice from two lines of YAML, and a step can prepare delivery only when there is one.
- Failed and cancelled runs leave `dartclaw/…` branches that hold their commits, and the user removes them. A `promotion: rebase` run also keeps its Story Branches, since the Integration Branch holds their changes in new commits.
- `PUBLISH=yes` is not refused: variables have no value set, so it evaluates as neither `true` nor `auto` and ends locally.

## Alternatives Considered

1. **Publish follows the gate of the step that produces the handoff** (skip `ship`, skip publish) – rejected. A producer skipped or failed for another reason would silently turn a promised pull request into a local run, the failure ADR-066 removed. It also gives a definition without a handoff no choice, and leaves the engine nothing to check against the host's statement.
2. **Gate `ship` on a variable, engine unchanged** – rejected: the run fails at publish, as the context describes.
3. **The engine reads `PUBLISH` itself** – rejected: it would tie the engine to one built-in's variable (ADR-041) and could not express a default that depends on the input.
4. **Hold a local ending for execution-surface approval** – rejected for now: a standalone run would stop on a hold it cannot release. The Integration Branch already leaves the work where a person can review and merge it.

## References

- `packages/dartclaw_workflow/lib/src/workflow/workflow_publish_choice.dart`, `workflow_git_lifecycle.dart` (`runLocalEnding`), `packages/dartclaw_runtime/lib/src/runtime/workflow_git_support.dart` (`workflowProjectHasNoRemote`, `landWorkflowBranch`), `service_wiring_workflow_git.dart` (`_runWorkflowGitCleanupPlan`).
- [Workflow Architecture § 10.5](../architecture/workflow-architecture.md#105-publish-artifact-auto-commit-and-cleanup).
