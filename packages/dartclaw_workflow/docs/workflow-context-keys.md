# Workflow Context Keys

Keys the engine and the host write are persisted in `WorkflowRun.contextJson` and survive
crash/resume: the private ones (underscore-prefixed), the step rollup under `step.*` and the publish record under
`publish.*`. Stability is load-bearing: changing a key name or JSON shape without a migration
breaks in-flight runs.

## Namespaces

### `_map.<stepId>.promotedIds`

Per-step promoted-IDs tracking, written by the `foreach` controller
(`foreach_iteration_runner.dart`). The `_map.current.*` progress namespace was retired with the map step
controller; foreach progress lives under `_foreach.current.*` below.

| Key | Type | Semantics |
|-----|------|-----------|
| `_map.<stepId>.promotedIds` | `List<String>` | Story IDs successfully promoted to integration branch |

### `_foreach.current.*`

Set by `_persistForeachProgress` in `foreach_iteration_runner.dart`. Cleared when the foreach step exits.

| Key | Type | Semantics |
|-----|------|-----------|
| `_foreach.current.stepId` | `String` | ID of the foreach step currently executing |
| `_foreach.current.total` | `int` | Total number of iterations |
| `_foreach.current.completedIndices` | `List<int>` | Settled (success/fail/cancel) indices |
| `_foreach.current.failedIndices` | `List<int>` | Failed iteration indices |
| `_foreach.current.cancelledIndices` | `List<int>` | Cancelled iteration indices |

### `_loop.current.*`

Set by `loop_step_runner.dart` and `_persistLoopStepCheckpoint`.

| Key | Type | Semantics |
|-----|------|-----------|
| `_loop.current.id` | `String` | ID of the loop currently executing |
| `_loop.current.iteration` | `int` | Current loop iteration (1-based) |
| `_loop.current.stepId` | `String?` | Loop body step ID to resume at (`null` ⇒ start of iteration). Empty when the iteration's last step settled: a resume then runs no step and evaluates the exit gate |

### `_loop.<loopId>.foreach.<foreachStepId>[<iterIndex>].*`

Set by `loop_step_runner.dart` (`_writeNestedLoopCheckpoint`) for a loop nested inside a
`foreach` body. Per-iteration, per-item resume state for the nested loop – kept separate from
the global `_loop.current.*` so one foreach item's loop position never gates or overwrites
another's. Written into the enclosing foreach's run context after every loop body step (so it
survives crash/resume) and cleared when the loop converges or fails for that item. On resume the
foreach re-dispatches the in-progress loop child (it stays absent from
`completedSubStepIdsByIndex`), and the controller restores its position from these keys.

| Key | Type | Semantics |
|-----|------|-----------|
| `_loop.<loopId>.foreach.<foreachStepId>[<iterIndex>].iteration` | `int` | 1-based loop iteration to resume at |
| `_loop.<loopId>.foreach.<foreachStepId>[<iterIndex>].stepId` | `String?` | Loop body step ID to resume at (`null` ⇒ start of iteration). Empty as for `_loop.current.stepId` |
| `_loop.<loopId>.foreach.<foreachStepId>[<iterIndex>].tokens` | `int` | Loop-body tokens accumulated so far for this item's loop. Seeds the controller's token accumulator on resume and feeds the in-loop budget check, so a crash-resumed loop neither undercounts the run total nor lets *this loop instance* run past the remaining budget. Budget checks include this checkpoint and the other items’ saved charges, less any amount already committed during recovery. |
| `_loop.<loopId>.foreach.<foreachStepId>[<iterIndex>].iterData` | `Map` | Snapshot of the iteration context (completed body-step outputs), restored so a resumed step sees prior outputs. Holds the loop's bare review keys – never promoted to a top-level key, and dropped when the loop ends. |

### `_accounting.*`

A temporary usage read failure keeps work at its checkpoint. Retry reads the original receipts before dispatch.
The run stores pending foreach receipts alongside the cursor from the first child checkpoint, so a restart
while siblings drain can recover them.

| Key | Type | Semantics |
|-----|------|-----------|
| `_accounting.pendingTaskId`, `_accounting.pendingStepId` | `String` | Task to read again and its step for a single step or top-level loop. |
| `_accounting.pendingKnownTokens` | `int` | Already charged attempts of that step, excluded from the new charge. |
| `_accounting.pendingForeach` | `List<Map>` | Each pending receipt records `taskId`, `stepId`, item `index`, known tokens before the fault (`known`) and whether the task `succeeded`. For a nested loop, `bodyStepId` and `bodyKnown` restore the individual step count for the exit gate separately from the loop total. |
| `_accounting.baseComplete` | `bool` | Whether the prior total was complete before the pending reads. |
| `_accounting.foreachCommittedTokens` | `int` | Tokens already in the run total that also appear in the foreach checkpoints. Budget checks and final settlement subtract this overlap. |

### `_parallel.*`

The executor keeps the cursor at the group start while its members run. The checkpoint lock serializes
each result and its token charge in one run update. At the join, the executor merges outputs in definition
order and retains only members awaiting usage reads. A blocking failure keeps the membership and the IDs to retry.

| Key | Type | Semantics |
|-----|------|-----------|
| `_parallel.current.stepIds` | `List<String>` | All step IDs in the group, in definition order. |
| `_parallel.settled` | `Map<String, Map>` | Step ID to saved outcome. The executor restores these results without dispatching the steps or charging them again. A missing map means no member has a saved result. |
| `_parallel.failed.stepIds` | `List<String>` | Members to re-run after the group reported blocking failures. |

Each saved outcome holds `outputs`, `success`, `tokenCount` and `tokenUsageComplete`. Optional fields carry the task
reference (`taskId`), outcome (`outcome`, `outcomeReason`), failure or hold (`error`, `executionError`, `awaitingApproval`)
and accounting state (`accountingStop`, `accountingReadError`, `accountingKnownBeforeReadError`). On a capped usage read
error, `_accounting.baseComplete` records whether usage was complete before the first fault. On recovery, the
executor re-reads the affected tasks, adds only missing usage to the total and restores the completeness flag
if all contributions are known. A cancelled member with a pending charge stays in this map only until its usage is recovered. It still needs a new attempt.

### `_merge_resolve.<stepId>.*`

Set by the merge-resolve FSM inside `_resolveMergePromotionConflict` in
`foreach_iteration_runner.dart`. The on-wire JSON shape is **stability-critical** for
crash-recovery: these keys are read on resume to detect in-flight attempts, restore attempt
counters, and determine FSM phase. Do NOT rename them without a migration.

Serialize-drain FSM state:

| Key | Type | Semantics |
|-----|------|-----------|
| `_merge_resolve.serializeRemaining` | `Map?` | Typed state object for a serialize-drain transition (one tracked at a time, scoped by `stepId`). Fields: `stepId` (`String` foreach controller id), `phase` (`'enacting'` / `'drained'`), `iterIndex` (`int` iteration that triggered serialize-remaining), `failedAttemptNumber` (`int` attempt count at escalation time), `settleDeadlineIso` (`String?` deadline for in-flight siblings to settle). |

Per-iteration per-attempt state:

| Key | Type | Semantics |
|-----|------|-----------|
| `_merge_resolve.<stepId>.<iterIndex>.pre_attempt_sha` | `String` | Branch HEAD SHA captured before the current attempt |
| `_merge_resolve.<stepId>.<iterIndex>.attempt_counter` | `int` | Number of attempts completed so far |

### `_workflow.git.*`

The integration branch lives in workflow data. The hold and candidate approval
live in the host-owned top level of `WorkflowRun.contextJson`. Creating a new
hold clears the prior approval and interaction. A person resolving the hold
replaces it with approval for that exact candidate.

| Key | Type | Semantics |
|-----|------|-----------|
| `_workflow.git.integration_branch` | `String` | Integration branch name for promotion |
| `_workflow.git.execution_surface_hold` | `Map` | Pending Git review with `branch`, `paths`, `publish`, `candidate`, and optional `destination`, `worktreePath` and `destinationWorktreePath` |
| `_workflow.git.approved_candidate` | `String` | Git candidate identity approved for the recorded operation and destination |

### `_workflow.approvals`

Set once by `WorkflowService.start` when the run is created.

| Key | Type | Semantics |
|-----|------|-----------|
| `_workflow.approvals` | `String` | Effective approval-resolution policy for this run: `manual`, `auto-on-stall`, or `auto`. Persisted so resume uses the same policy instead of re-reading process config or invocation flags |

### `_pause.stopPending`

Connected pause saves `true` with `paused` while it drains dispatch and stops agent tasks. When the sweep finishes,
it removes the marker on success or replaces it with the list of task IDs whose stops remain unconfirmed. A later
explicit resume clears the list with the transition to `running` if the task executor can confirm every named stop.
A server restart does not supply that confirmation.

### `_approval.pending.*`

Set by `_transitionStepAwaitingApproval` in `parallel_group_and_step_outcome_runner.dart`.

| Key | Type | Semantics |
|-----|------|-----------|
| `_approval.pending.stepId` | `String` | Step ID awaiting approval |
| `_approval.pending.stepIndex` | `int` | Step index awaiting approval |

### `_approval.interaction`

Written by `WorkflowService.issueApprovalInteraction` (the record is `WorkflowApprovalInteraction`, `workflow_approval_interaction.dart`) for a run pending at an approval step, completed by `bindApprovalPost` and consumed by the resolution. One record per run, replaced by each issue, kept after resolution so the chat post can be edited, and ended with the run. It is absent from the keys an approval resolution clears. The nonce is readable by an authenticated run-detail API caller; no tool result, audit entry or log line carries it.

| Key | Type | Semantics |
|-----|------|-----------|
| `_approval.interaction` | `Map` | `stepId` (approval step it was issued for), `nonce` (128-bit `Random.secure()`, 32 hex characters), `issuedAt` (ISO 8601), optional `post` (`channelType`, `recipientId`, `messageId`; absent until a sent post is bound), optional `resolution` (`approved`, `changesRequested` when the gate was sent back to its revise step, `source` of `button`, `tool` or `web` when recorded, `senderId`, `displayName`, `at`; absent while pending) |

### `_revision.gateId`

Written by `WorkflowService.requestChanges` in the update that records a request-changes round, and dropped by `executeApprovalStep` when the gate pauses again. While present, the run is in a revision round at that gate: the executor runs the gate's `revise` step despite its `entryGate` and ends that step's prompt with the gate's feedback (`<gateId>.approval.feedback`, a public key, as is `<gateId>.approval.revision`, the rounds so far). Restart recovery restarts a marked run at its persisted step index instead of deriving it from completed tasks.

| Key | Type | Semantics |
|-----|------|-----------|
| `_revision.gateId` | `String` | ID of the approval gate whose request-changes round is in flight |

### `_approval.auto_resolved.<stepId>`

Set when `_workflow.approvals` auto-resolves a `needsInput` outcome or explicit approval step.

| Key | Type | Semantics |
|-----|------|-----------|
| `_approval.auto_resolved.<stepId>` | `Map` | Audit record with `policy`, `reason`, `source` (`needsInput` or `approval`), and `resolved_at` |

### `step.<stepId>.outcome` / `step.<stepId>.outcome.reason`

Not `_`-prefixed (these are part of the public step rollup the status table and the
standalone-run digest read), but listed here because the **blocked** value is load-bearing.

| Key | Type | Semantics |
|-----|------|-----------|
| `step.<stepId>.outcome` | `String` | Settle classification: `succeeded`, `failed`, `needsInput`, `skipped`, `blocked`, or `cancelled`. For a `foreach` controller, `blocked` means one or more items emitted `needsInput` (a recoverable hold), distinct from a hard `failed`; the controller's `blocked` reason names the blocked item ids. `cancelled` marks a run-teardown interruption of the step's task (plain step or loop body) — the run pauses unless required accounting fails. Recorded only at the controller level — never promoted from inside an iteration, preserving per-iteration isolation. Per-item state lives under the namespaced `step.<childId>[<iterIndex>].outcome`. |
| `step.<childId>[<iterIndex>].outcome` | `String` | Per-item settle classification inside a `foreach` iteration. `cancelled` here marks a run-teardown interruption of a nested-loop body step or a direct child task — the step remains unfinished even when missing required accounting fails the run. The controller does not inherit the child’s `cancelled` outcome. |
| `step.<stepId>.outcome.reason` | `String` | Operator-facing reason for the outcome; surfaced inline in the live console and in the settle-time digest. |

A blocked `foreach` item is **retryable**: it is left out of the cursor's `completedIndices`/`failedIndices`,
so a resume re-attempts it. When a still-open story depends on a blocked or hard-failed prerequisite,
the run pauses for a human (`awaitingApproval`) via the existing approval-hold transition; when nothing
open depends on it, independent stories continue and the blocked item is reported in the digest.
An escalation-marked blocked item (nested loop exhausted with `onMaxIterations: escalate`) additionally
carries `requires_dependency_hold: true` in its result slot (`MapStepContext.requiresDependencyHoldKey`) –
engine-owned routing metadata carried from the loop's `StepOutcome.requiresDependencyHold` that forces the
dependency hold even when the controller declares `onFailure: continue` (under which plain hard failures
do not hold).

### `publish.*`

How the run ends. Written only when the definition's `gitStrategy.publish.enabled` is `true`. The names of the first
three keys are defined in `workflow_publish_choice.dart`, and a definition whose step declares one as an output is
refused.

| Key | Type | Writer and time | Semantics |
|-----|------|-----------------|-----------|
| `publish.local_ending` | `String` | `WorkflowService.start`, from the host's `WorkflowStartResolution.localEndingAvailable` | `available` or `unavailable`: whether the run may end locally. `available` without a host resolver. |
| `publish.choice` | `String` | `WorkflowService.start` for an `--inline` start; else the executor, once, at the first step boundary where every key `gitStrategy.publish.when` reads has a value, at the latest before the first top-level step whose `entryGate` reads it and at completion | `publish` or `local`. Never overwritten, so it holds across resume and retry. `local` while `publish.local_ending` is `unavailable` fails the run before the next step. |
| `publish.local_reason` | `String` | `WorkflowService.start` for an `--inline` start; else `runLocalEnding` when the work could not land, or when an inline run's checkout ended on a detached `HEAD` | Why an inline run published nothing, and that no branch holds its work where that is so; or why the work stayed on the run's own branch. Absent when it landed. |
| `publish.status` | `String` | `runLocalEnding` or `runDeterministicPublish`, at completion; the engine, at the cap of an `onMaxIterations: fail-and-push` loop when `publish.choice` is `publish` | `local` for a local ending; `success`, `manual`, `held` or `failed` for a publish; `success`, `held` or `failed` for the push at the cap. `failed` also for a landing that fails the run. |
| `publish.branch` | `String` | the same | The branch that holds the work of a local ending, or the branch a publish or the push at the cap was for. For an inline start, the branch Git says the checkout is on; absent on a detached `HEAD`. |
| `publish.error` | `String` | the same | Why the landing, the publish or the push at the cap failed. |
| `publish.remote` | `String` | `runDeterministicPublish`; the engine at the cap | See [Projects and Git](../../../docs/guide/projects-and-git.md#workflow-owned-promotion-and-publish). |
| `publish.pr_url`, `publish.warnings` | | `runDeterministicPublish` | See the same section. The push at the cap opens no pull request and writes neither. |

### `review.reviewed_revision`, `git.final_revision` and `git.final_branch`

Two commits and a branch the host reads from Git, never from a model's reply. A client shows them; no engine or host
decision reads them. The two `git.` keys are reserved names: a definition whose step declares one as an output is refused.
`review.reviewed_revision` is an ordinary output key, which `implement-plan` declares with `source: worktree.head` on
its two plan-level reviews and their re-reviews.

| Key | Type | Writer and time | Semantics |
|-----|------|-----------------|-----------|
| `review.reviewed_revision` | `String` | The executor, when a plan-level review step settles, before that step's promotion | Full SHA the step's checkout pointed at. The latest settled review wins. Empty, with a warning naming the step, when the checkout held uncommitted changes or Git could not read it; that also replaces an earlier SHA. Never written in an `--inline` run. |
| `git.final_revision` | `String` | The executor, in the write that completes the run, after its publish or landing, and in every write that fails it, after the push at the cap | Full SHA of the branch that holds the work: `publish.branch`, else the integration branch, else for an inline start the branch its checkout is on, else the `dartclaw/…` branch the shared worktree got for itself, else `BRANCH`. Absent when none is named or Git cannot read it, and at a cancelled end. |
| `git.final_branch` | `String` | The executor, in the same write | The branch `git.final_revision` was read from. Absent when `publish.branch` names it, when it is `BRANCH`, and when every commit on it is on `BRANCH` or `origin`'s copy of it, because cleanup may then delete it. |

## Rules

1. New engine- or host-written keys must extend this documented set with an entry here before landing.
2. Existing key names and JSON shapes must not change without a data migration.
3. Merge sites that copy persisted context use `mergeContextPreservingPrivate` to ensure
   private keys from storage are never shadowed by a stale in-memory copy.
