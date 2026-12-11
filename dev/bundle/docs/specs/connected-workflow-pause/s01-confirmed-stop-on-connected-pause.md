# Confirmed Stop on Connected Pause

**Plan**: dev/bundle/docs/specs/connected-workflow-pause/plan.json
**Story-ID**: S01

## Feature Overview and Goal

**Intent**: The operator can take over an interrupted workflow's checkout without an old agent writing over their edits.

**Expected Outcomes**

- [OC01] A successful connected pause hands the operator a checkpoint and a checkout safe to edit.
- [OC02] The operator knows when a stop is unconfirmed and retains control over when work restarts.
- [OC03] Resume continues from the checkpoint with earlier results and checkout edits intact.

## Required Context

- `dev/bundle/docs/specs/0.next-content-guard-provider/prd.md#fr18-connected-pause-stops-in-flight-agent-tasks-scheduled` — connected operator contract and required proof.
- `dev/adrs/070-connected-workflow-pause-cancels-in-flight-tasks.md#decision` — cancellation semantics.
- `dev/adrs/070-connected-workflow-pause-cancels-in-flight-tasks.md#implementation-notes` — task lifecycle ownership.
- `dev/state/PRODUCT.md#deciding` — protect data and extend the existing execution owner.

## Acceptance Scenarios

- **S01 [OC01] [runtime] A hold stops only this run's agent work**
  - **Given** run A has two running parallel children and a queued child, and run B has active work of its own.
  - **When** the operator pauses A and the dispatcher gets a chance to start its queued child.
  - **Then** A is held at its checkpoint. Both active children receive cancellation, the queued child never starts, and B continues. Stopping only the first child is insufficient for pause to succeed.

- **S02 [OC01,OC02] [runtime] A cancelled task can still write in either checkout mode**
  - **Given** the old execution has written a partial edit in the inline project checkout or in the run's shared worktree.
  - **When** its task row becomes `cancelled` during connected pause, keep that execution able to write in the same directory and issue a concurrent resume.
  - **Then** pause has yet to report success. Resume returns a refusal with retry guidance while the old execution is still active. The run stays paused and creates no replacement. Once the last execution stops, pause succeeds. Releasing the old execution does not replay the refused request.

- **S03 [OC02] [runtime] An unconfirmed stop is an operator-visible pause failure**
  - **Given** one interrupted execution stops and the runtime cannot confirm the stop of task T.
  - **When** connected pause returns and the operator attempts resume while T is still unconfirmed.
  - **Then** pause reports failure with T's actual ID, the saved run remains `paused` at the same checkpoint, and resume refuses without dispatching a task.

- **S04 [OC03] [runtime] Pause wins a race with a usable result**
  - **Given** an interrupted agent can return a valid result with a distinguishable declared output.
  - **When** pause and completion are ready together, or the result arrives after the hold.
  - **Then** the old result cannot complete the step, settle an interrupted item, publish the output or advance the saved checkpoint.

- **S05 [OC01,OC03] [runtime] A fresh attempt continues from the held checkpoint**
  - **Given** a preceding step and one item are complete, another item wrote a partial edit before interruption, and the operator adds an edit after pause succeeds.
  - **When** the operator explicitly resumes.
  - **Then** only interrupted work is retried, with fresh task IDs. The replacement sees both edits in the original checkout, earlier step results and settled items are preserved, and only the replacement's output is published for the retried item.

## Structural Criteria

- **SC01** The connected pause guidance describes when either checkout is safe to edit, when resume can be retried, and what an unconfirmed stop reports.

## Scope & Boundaries

### Work Areas

- Connected workflow control and checkpoint ownership in `dartclaw_workflow`, the workflow task contract in `dartclaw_core`, and the connected task executor, turn settlement and control routes in `dartclaw_runtime`.
- Existing pause descriptions in the CLI reference, workflow guide, workflow architecture and run-status diagram.

### What We're NOT Doing

- Standalone pause, approval resolution, failure holds, terminal workflow cancellation and bash-step control have separate contracts. This story covers a deliberate connected operator hold on agent tasks.

## Architecture Decision

**Approach**: Extend the existing workflow task lifecycle with confirmation from the connected execution owner for each interrupted task. Use the existing `paused` checkpoint and refuse premature resume immediately so a later start always reflects an explicit operator request.

**Why this over the floor**: The cancellation subscriber handles task events asynchronously. A terminal row or accepted cancellation can precede the last checkout write. FR18 requires the same confirmed stop before either pause success or replacement dispatch.

## Implementation Plan

### Implementation Tasks

- **TI01** Pausing closes dispatch for this run and cancels all its interrupted children through the task lifecycle.
  - Start at `WorkflowService.pause` and the run-scoped child lookup in `WorkflowService._cancel`. Account for a child already being created or claimed at the hold. A queued task is safe once it cannot start. A claimed task must be accounted for through execution stop. Keep the worktree bound across the hold.
  - **Verify**: `packages/dartclaw_runtime/test/api/workflow_connected_pause_test.dart#pause stops only this run's queued and running children` — drive two runs through their normal writers and race queue claim with the hold. Check A stays at its checkpoint, the queued child never starts, both active children receive cancellation, the first stop does not complete pause, and B makes progress while a child of A is still stopping.
  - **SATISFIES**: S01

- **TI02** Connected pause and resume use the execution owner's confirmation for the interrupted attempt.
  - Follow `TaskExecutor`'s task-to-runner ownership through `StepTurnRunner.runStepTurn` and `TurnRunner.waitForExecutionSettled`. Check that the execution owner's confirmation covers the processes still able to write. Account for the gaps before and between turns, and for settlement errors. Install the guard before another caller can observe a resumable checkpoint. A missing active session, an outcome or an elapsed delay cannot prove stop.
  - **Verify**: `packages/dartclaw_runtime/test/api/workflow_connected_pause_test.dart#confirmed stop gates pause and resume in both checkouts` — drive connected control through the production dispatcher and turn lifecycle with a controllable provider. Confirm the working directory is the project checkout for `inline` and the distinct run worktree for `shared`. Wait for the real cancelled row and an acknowledged old-execution marker write in that directory. Await refusal with retry guidance **before** releasing stop. Assert the run stays paused with no pause success, replacement task or second writer. Observe the last write-capable execution exit before success and zero replacement starts until an explicit retry. Order events with acknowledgements.
  - **SATISFIES**: S02

- **TI03** An execution-stop failure reaches the operator and keeps resume gated.
  - Carry the affected task ID through the existing connected control error path. While confirmation is outstanding, every resume entry goes through the same workflow guard.
  - **Verify**: `packages/dartclaw_runtime/test/api/workflow_connected_pause_test.dart#unconfirmed stop reports its task and refuses subsequent resume` — fail one of two stops after cancellation is recorded. Read the failed pause response and stored checkpoint, then call resume again and assert the refusal and the unchanged task IDs.
  - **SATISFIES**: S03

- **TI04** The interrupted executor relinquishes checkpoint and output ownership before a replacement takes over.
  - Exercise both a plain step and an item checkpoint. Drive completion and pause with controlled signals. Compare persisted progress, declared outputs and task IDs before the hold and after resume.
  - **Verify**: `packages/dartclaw_runtime/test/api/workflow_connected_pause_test.dart#resume preserves the checkpoint and edits while discarding racing results` — run S04 and S05 with distinct old and new results. Read the checkout from the replacement in each mode, assert both edits survive, and count attempts for the completed step, settled item and interrupted work.
  - **SATISFIES**: S04, S05

- **TI05** The pause guidance matches the connected control contract.
  - Correct the pause descriptions in the Work Areas, including the diagram's “in-flight tasks keep running” caption. Distinguish the existing standalone behavior.
  - **Verify**: `inspect: docs/guide/cli-reference.md:682` — follow the connected instructions through success, refusal and a failure naming a task. Cross-check the corresponding workflow guide and architecture text and diagram against those outcomes.
  - **SATISFIES**: SC01
