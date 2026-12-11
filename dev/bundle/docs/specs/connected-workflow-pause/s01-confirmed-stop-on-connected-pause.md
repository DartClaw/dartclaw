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

## Discovered Requirements

- **Write-capable subprocesses**. A managed root process exit does not confirm a checkout is free of writers if provider helpers can outlive that root.
  - **Rationale**: The host harness contract confirms root termination only. The execution coordinator can confirm teardown of a task-scoped container.
  - **Interpretation**: A pause may succeed for an interrupted execution with confirmed containment, including a processless harness. An interrupted host provider without that guarantee reports the task ID as unconfirmed. Keep the pending stop with the checkpoint so reopening the server does not clear it.
  - **Traced from**: TI02, TI03, ADR-070, and the Control Protocol’s process termination contract.
  - **Date**: 2026-12-11.
  - **Proof**: The connected control tests cover refused host confirmation and persisted refusal in addition to the cancellable, processless provider.

## Implementation Observations

- OC01. S01 and S02 exercise TI01 and TI02 through connected control and the dispatcher. The hold wins a queued claim, stops both of its running children, and leaves the other run free to finish. Both checkout modes stay held through the last write and execution settlement.
- OC02. S02 and S03 exercise TI02 and TI03. A premature resume returns HTTP 409 with retry guidance, a failed stop reports the task ID, and reopening the server preserves the stop guard.
- OC03. S04 and S05 exercise TI04. An accepted task whose checkpoint write loses to pause leaves its declared output out of the saved run and `context.json`. Resume preserves earlier outputs and edits while giving the interrupted item a fresh task ID.
- SC01. TI05 inspection at `docs/guide/cli-reference.md:682` agrees with the workflow guide, architecture and run-status diagram. Chrome displayed the pause caption and connected arrows in light and dark themes. `xmllint --noout dev/architecture/diagrams/workflow-run-status.svg` exited 0.
- Reviewed: Independent code and specification review fixed a stale run version after late shared-worktree binding and a delay in requesting agent cancellation while a sibling Bash step was running. The two regressions reproduced HTTP 409 and a missing cancellation acknowledgement, then passed after the repair.
- Simplification: Shared the cancelled turn outcome across the workflow turn runner and its caller. The task executor names active work by the life of its lease.
- Tidy: The workflow checkpoint update now precedes its context file mirror, using the existing helper across agent controllers. The changelog drops the superseded pause description.
- Verification artifact: `.agent_temp/connected-workflow-pause/final-proofs.log` records the seven exact selectors and their exit codes. TI01–TI04 and all three additional cases each exited 0 with `+1: All tests passed!`.
- Full tier: `mise check-full` exited 0 after review. The analyzer reported no issues, architecture passed 18/18, and 14,190 tests passed with 75 default skips. The selected connected pause tests used a controllable provider and the assembled HTTP runtime.
- Fitness: `bash dev/tools/fitness/run_all.sh` exited 0 and its Dart suite reported `+122: All tests passed!`.
- Product scope check: ADR-070 sets the operator contract. The workflow service owns the saved hold, the task executor owns cancellation and turn settlement, and the coordinator owns worker teardown. They reuse the existing paused state, task lifecycle and lease. The persisted marker prevents restart from clearing an unconfirmed stop. The final scope pass limits the dispatcher guard to that marker and the task's own status. The connected pause, workflow one-shot executor and turn cancellation settlement suites then exited 0 with `+46: All tests passed!`.
- PostgreSQL: `bash dev/tools/postgres_contract.sh` initially timed out at the 30-second test timeout in the 1,000-run CLI metrics case using Docker for the plain lane. The exact case passed on disposable native PostgreSQL 16. The complete contract then exited 0 with 213 passes using the documented supplied plain endpoint and the pinned PostgreSQL 14 pgvector image.
- Review follow-up: the runtime tracks task admission before provider startup and retains stop evidence after lease release. Connected tests cover a losing claim, host release before checkpoint settlement, refusal after inheriting a run, and the task deletion guard. The container component tests cover failed removal during startup and active execution. In both cases a late confirmation leaves the run held until a new explicit resume starts a fresh task on the remaining healthy slot. The PostgreSQL test confirms that a fresh server cannot clear a saved unconfirmed task ID.
- Artifact and browser follow-up: the task ID scopes unclaimed artifact capture. The retry regression found the predecessor's report before the change and finds no output after it. Chrome reproduced the lost task ID after an SSE replacement of the Pause button and shows one notification with the ID after the fix.
