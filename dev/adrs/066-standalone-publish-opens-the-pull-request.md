# ADR-066: Standalone Workflow Publish Opens the Pull Request

**Status:** Accepted – 2026-12-10 (owner decision; implemented in 0.29.1); D2 amended 2026-12-25
**Deciders:** DartClaw team (owner decision, 2026-12-10)

**Supersedes:** the 0.16.4 decision "Production standalone wiring leaves it null (push-only – operator creates the PR)" (`CHANGELOG.md` § 0.16.4, *Standalone CLI publish PR-creation hook*). It was recorded only as a CHANGELOG line, so this ADR is its first ADR form.
**Related:** [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) (one authority per concern), [ADR-063](063-workflow-git-candidate-approval.md) (publish candidate approval; unchanged).

---

## Context

A zero-server run (`dartclaw-workflow run`, `dartclaw workflow run --standalone`, and their `resume`/`retry`) publishes through `_publishWorkflowBranchLocalLane` (`packages/dartclaw_runtime/lib/src/runtime/service_wiring_workflow.dart`). That lane opened a pull request only when a `PrCreator` was injected through `DartclawRuntime.stageHeadless(prCreator:)`, and production injected none. A connected run's publish fell back to the `PrCreator` that `TaskWiring` builds from `config.credentials`, and opened the PR whenever the project's `pr.strategy` was `github-pr`.

The 0.16.4 choice predates the built-ins handing the pull request to publish. Since 0.29.1, `implement-story` and `implement-prd` run `andthen:ship --auto --no-push` and name its handoff in `gitStrategy.publish.pullRequest`, so publish is the only step that can open the PR. On 2026-12-10 an unattended `dartclaw-workflow run implement-story` on a `github-pr` project (0.28.2, linux-x64) completed every step and exited 0. Publish pushed the branch, `publish.pr_url` stayed empty, and no request reached `POST /repos/{owner}/{repo}/pulls`. The PR the workflow promised was lost without an error.

## Decision

**A standalone run publishes like a connected one: under `pr.strategy: github-pr` it opens the pull request, and a publish that promised a pull request fails when it ends without one.**

- **D1 – Wiring.** The workflow turn adapter uses the injected `PrCreator` or, when none was injected, `TaskWiring.prCreator` (`PrCreator(credentials: config.credentials)`), for both publish lanes. Run, resume and retry all compose through `stageHeadless`, so none of them needs wiring of its own. `PrCreator`'s request is unchanged: `POST /repos/{owner}/{repo}/pulls` with the `github-token` credential's headers and `draft` from `pr.draft`. No `gh pr create`.
- **D2 – One strategy gate.** `_finishWorkflowPublish`, which both lanes call after a successful push, opens a PR only when `pr.strategy` is `github-pr`. A `branch-only` project never gets one. A project-backed publish with no remote (published through the checkout's own `origin`) reaches `_finishWorkflowPublish` with no creator (superseded by the [2026-12-25 amendment](#amendment-2026-12-25--a-local-path-project-opens-its-pull-request-on-its-origins-repository)). A run on no project (`_local`) has no strategy and keeps its push-only path.
- **D3 – A promised PR fails the publish when it is missing.** When the strategy is `github-pr`, the workflow hands off a pull request (`publish.pullRequest` named and read), and publish would succeed with an empty `publish.pr_url`, the publish fails, naming the project, the strategy and the branch it pushed. The run fails: `publish.status: failed` and `publish.error` in context, the error on the run, the warning in the log, exit 1, and the digest's `retry` next action. After D1 the one reachable case is a `github-pr` project with no remote. The connected lane already failed that case, through `PrCreator`'s "requires a github.com remote" refusal.
- **Amendment (0.33) – A run that changed nothing promised nothing.** When the publish branch adds no commit to its base and nothing is pending, publish pushes nothing, opens nothing and reports `publish.status: unchanged`, and the run completes. GitHub refuses a pull request with no commits, so D3 turned a run with nothing to propose into a failure. A `pull-request.json` handoff is exempt: it names a commit its step prepared, so an empty branch there still fails.

## Consequences

- An unattended standalone run either ends with the PR its workflow promised or exits non-zero. A CI caller that reads only the exit code learns the difference.
- Standalone runs on `github-pr` projects now make one more outbound call, the PR creation, and the configured `github-token` needs pull-request write access. `pr.labels` and handoff attachments add the calls `PrCreator` already makes for connected runs (`POST /repos/{owner}/{repo}/issues/{n}/labels`; `gh` for attachments plus `GET`/`PATCH /repos/{owner}/{repo}/pulls/{n}`).
- A `github-pr` project with no remote fails at publish, after its steps ran, instead of completing push-only.
- Retrying a run whose PR creation failed re-runs publish. That pushes the same branch again and opens the PR on a transient failure.

## Amendment (2026-12-25) – a local-path project opens its pull request on its origin's repository

Owner decision, 2026-12-25, for 0.32. Amends D2.

A project configured with a local path opens the pull request under `pr.strategy: github-pr`, in the standalone and the
connected lane. The repository comes from the push destination the publish lane already resolved and reviewed: the push
URL of the checkout's `origin`. It is never a second read of `origin`. `PrCreator` uses the project's `github-token`
credential with the checks it makes for any project.

D3 stands. Its reachable case is now a `github-pr` project whose `origin` is not a `github.com` repository. A run on no
project (`_local`) has no strategy and no credential, and keeps its push-only path.

Reason: a run can end locally and be published by a later run ([ADR-075](075-publish-choice-declared-as-a-condition.md)).
A project DartClaw cloned has no Local Ending, and under D2 a local-path project opened no pull request, so no project
could do both.

## Alternatives Considered

1. **Build a `PrCreator` in each CLI entry point** (`workflow_run_command.dart`, `standalone_lifecycle_support.dart`) – rejected: it duplicates the instance `TaskWiring` already builds in the same composition, and an entry point that forgets to pass one goes back to a silent push-only.
2. **Warn instead of failing on a missing PR** – rejected: an unattended run's exit code is the signal its caller reads, and a warning beside exit 0 is the failure this ADR exists to remove. A failed PR creation already fails publish, so a silently missing PR failing too keeps the two consistent.
3. **Refuse a `github-pr` project with no remote at run start** – not taken now: it would fail earlier but needs a second check beside the publish-time one. Revisit if the case shows up in use.
4. **Floor option, keep push-only and document it** – rejected: the built-ins' ship step no longer opens the PR, so push-only drops the workflow's deliverable.

## Project Compliance

ADR-054 Rule 2: one strategy gate (`_finishWorkflowPublish`) and one `PrCreator` per composition. PRODUCT.md § Core Philosophy, "Good enough for real use": the case occurred in use, and the fix fails clearly rather than adding a fallback.

## References

- `packages/dartclaw_runtime/lib/src/runtime/service_wiring_workflow.dart` (`_buildWorkflowTurnAdapter`, `publishWorkflowBranchWithProjectAuth`, `_finishWorkflowPublish`), `task/pr_creator.dart`, `runtime/task_wiring.dart`.
- Tests: `packages/dartclaw_runtime/test/runtime/headless_workflow_publish_test.dart`, `packages/dartclaw_workflow/test/workflow/executor_publish_recovery_test.dart`.
