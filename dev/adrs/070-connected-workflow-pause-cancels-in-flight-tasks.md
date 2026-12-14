# ADR-070: Connected Workflow Pause Cancels In-Flight Agent Tasks

## Status

Accepted 2026-12-11 for 0.29.1.

## Context

An operator pause sets the run to `paused` and interrupts the executor's wait. If pause races task completion, the abort wins. In standalone mode the owner process exits. In connected mode the server keeps executing the task even though the workflow has discarded its result. Resume creates a fresh task from the saved checkpoint. With an inline or shared checkout, both attempts can then write the same files.

## Decision

On a connected operator pause, hold the run at its checkpoint and cancel its queued and running workflow agent tasks, including parallel children. Use the existing task lifecycle to stop their execution. A successful pause means the interrupted tasks can no longer write. A concurrent resume may dispatch a replacement only after the interrupted executions have stopped. If the runtime cannot confirm the stop, keep the run paused and report the affected task to the operator.

Resume re-runs interrupted work with a fresh task ID. The workflow discards late results, keeps completed steps and settled items, and leaves edits already written to the checkout in place.

## Consequences

The operator can inspect or edit the checkout after pause succeeds. Pause may take as long as stopping the active executions. Partial edits and other side effects from the interrupted attempt can be visible on resume.

This is a two-way door. Changing to finish-and-record later would require defining how pending work settles and exposing that transition to run-status consumers.

## Alternatives Considered

- **Keep the current behavior.** An immediate resume can put two writers in the same checkout.
- **Refuse resume until the old task finishes naturally.** This prevents overlapping attempts but spends tokens and continues editing during the hold for a result the workflow discards.
- **Finish the step and record its result.** This preserves the turn's work but can delay the hold for a full turn. It needs a visible `pausing` state and changes the abort-over-completion contract.

## Implementation Notes

[ADR-022](022-workflow-run-status-and-step-outcome-protocol.md) supplies the existing `paused` status. This decision covers deliberate operator holds. [ADR-023](023-workflow-task-boundary.md) puts task lifecycle transitions behind the workflow task service. The [runtime cancellation subscriber](../../packages/dartclaw_runtime/lib/src/task/task_cancellation_subscriber.dart) stops a running turn asynchronously, so a `cancelled` task row alone cannot establish that the checkout is safe to reuse.

The task executor tracks admission before provider startup and retains stop evidence through release. It treats host execution without full process containment as unconfirmed, even if the managed process has already exited. The container cleanup owner can establish that a task's container was removed on a later attempt. Pause saves the IDs that still lack confirmation. A new resume request checks those IDs and clears the marker in the same write that restarts the run. A restart loses in-memory evidence and leaves the saved hold in place.

An inherited run with task history cannot establish a connected handoff from this runtime's missing receipts. Connected pause reports that uncertainty. Task deletion preserves the history of any run that can still resume.

The factory uses the task ID for the attempt's artifact directory and persists that directory on the task. The extractor reads the same directory for unclaimed outputs. Each retry starts with a distinct directory, and earlier accepted paths remain valid.

## Project Compliance

The [Product decision rules](../state/PRODUCT.md#deciding) give data safety precedence, then favor extending the existing owner with fewer concepts. Cancellation protects the checkout and reuses the task lifecycle. The maintainer is currently the sole user and accepts this behavior change without a compatibility switch.
