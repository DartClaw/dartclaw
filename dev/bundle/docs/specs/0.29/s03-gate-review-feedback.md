# S03: Gate Review Feedback

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S03

## Feature Overview and Goal

**Intent**: A gate's feedback and resolver are overwritten every round, so the corrections the owner makes at workflow approval gates – the signal the improvement workflow and the intervention metric need – are lost; this story keeps every gate resolution as a review-feedback row beside the context keys that keep their runtime role.

**Expected Outcomes**:

- [OC01] Every approval, rejection or change request at a workflow approval gate is kept as its own feedback row with run, project, step, revision, text, resolver and surface, and the resolution does not take effect without its row.
- [OC02] Each gate row says who resolved it: the channel type and sender for a Slack or Google Chat click, the agent and its chat turn's sender for a tool call, `system` for the `workflow.approvals` policy, and `admin` for the run page, the HTTP API and the CLI.
- [OC03] The `visual` profile holds a workflow run with a changes-requested round and an approval, and their feedback rows.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout, so read each relative to that root; Proof and Verify targets are public-root-relative. Paths starting `docs/` are private and arrive in the exported bundle under `dev/bundle/docs/`. The preflight note cites code at `7f3b80fba` (v0.28.1); read by symbol.

- `docs/specs/0.29/plan.json` – the `sharedDecisions` "One feedback writer and the resolver kinds", "Seed ownership" and "Impact ledger, merge rules and checkout" bind this story.
- `docs/specs/0.29/s01-review-feedback-record.md#architecture-decision` – the row, resolution, resolver, repository, filter and table names this story writes through unchanged (story S01 delivers them, the CLI and `GET /api/feedback`).
- `docs/specs/0.29/s02-task-review-resolvers-and-agent-read-tool.md#architecture-decision` – `review_resolvers.dart`, the one home of the admin-sender rule and of `channelReviewResolver` and `toolReviewResolver`, which this story's run control consumes (story S02 delivers them).
- `docs/specs/0.29/prd.md#fr1-review-feedback-record` – the gate row's content, the resolver kinds, the transaction and failure rules, timeouts and standalone runs writing none.
- `docs/specs/0.29/prd.md#decisions-log` – planning rows: `admin` only for a sender listed in a non-empty `governance.admin_senders`; timeouts and standalone write none.
- `docs/specs/0.29/prd.md#fr9-seeded-factory-data` – the seeded changes-requested round and the one-copy rule.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#1c-workflow-approval-gate-every-path` – every gate entry, the two choke points, which write commits the context and where the resolver's channel is dropped.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#1e-other-identity-facts-that-bear-on-the-resolver-kinds` – `isAdmin` is true for everyone under an empty list; tool calls succeed only on a live admin chat turn.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#4-seed-and-visual-checks-fr9` – the seed's whole-fixture skip and its live test.


## Acceptance Scenarios

- **S01 [OC01] [runtime] Two change requests and an approval from the run page are three rows**
  - **Given** hosted PostgreSQL storage and a run of a definition whose gate `plan-approval` revises step `plan`, started with `PROJECT=acme`, awaiting approval at `plan-approval`
  - **When** the operator requests changes from the run page with "Split the migration into its own story", the run returns to the gate, requests changes again with "Name the rollback", and then approves
  - **Then** the run's feedback, newest first, is `approved` with empty text and revision 2, `changes_requested` "Name the rollback" revision 2, `changes_requested` "Split the migration into its own story" revision 1; each has the run, step `plan-approval`, project `acme`, no task, resolver kind `admin`, surface `web` and its resolution time; the gate's `plan-approval.approval.*` context keys still hold the latest round as before this story

- **S02 [OC01] A rejection keeps its feedback**
  - **Given** a run awaiting approval
  - **When** the operator rejects it through `POST /api/workflows/runs/<id>/cancel` with `{"feedback": " Wrong scope "}`, and, on a second run, with the run page's Reject button
  - **Then** each run is `cancelled` with one `rejected` row: "Wrong scope" for the first, empty text for the second (the button sends no feedback); both rows have resolver kind `admin` and surface `web`, the API's included

- **S03 [OC02] A chat click records the channel and the sender**
  - **Given** `governance.admin_senders` empty
  - **When** Slack sender `U-ADA` ("Ada") clicks Approve on a run's approval post, and Google Chat sender `users/42` submits Request changes with "Add a test" on another
  - **Then** the rows are `approved` with resolver kind `channel`, surface `slack`, id `U-ADA`, display name "Ada", and `changes_requested` "Add a test" with kind `channel`, surface `googlechat`, id `users/42`; with `governance.admin_senders: [U-ADA]` the same Slack click records kind `admin`

- **S04 [OC02] A run-control tool call records the agent and its turn**
  - **Given** a live Slack chat turn of admin sender `U-ADA`
  - **When** the agent calls `workflow_cancel` with feedback "Out of budget" on a run awaiting approval
  - **Then** the row is `rejected` "Out of budget" with resolver kind `agent`, surface `slack` and id `U-ADA`; a refused call (no chat turn, delegated turn, non-admin sender) writes no row

- **S05 [OC02] A policy approval records `system`**
  - **Given** a run started with approvals `auto`
  - **When** the executor reaches an approval step
  - **Then** the gate approves itself as today and one `approved` row exists for that step with empty text and resolver kind `system`, surface `system`; under `auto-on-stall` the same step pauses for a person and writes no row until resolved

- **S06 [OC01] [runtime] A gate resolution without its row does not take effect**
  - **Given** a run awaiting approval at a gate with a 1-hour `timeout`, and the feedback row cannot be written (the table is unavailable)
  - **When** the operator approves, rejects and requests changes from the run page, and a Slack admin clicks Approve
  - **Then** each fails as a failed resolution does today (the route's 500, the click's private "could not be resolved" answer); the run is still `awaitingApproval` at the same step with its context, its `_approval.interaction` unconsumed (the same post can still resolve it), no `WorkflowApprovalResolvedEvent`, no row, and the gate's timeout still armed; once the row can be written, the same action succeeds with exactly one row. A resolution that loses its conditional update to a concurrent writer likewise leaves no row.

- **S07 [OC01] A policy approval without its row fails the run, and a retry records it**
  - **Given** a run started with approvals `auto` and the feedback row cannot be written
  - **When** the executor reaches the approval step
  - **Then** the run is `failed` with the executor's unexpected-error message and the step is not recorded as approved; once the row can be written, `retry` re-runs the gate and leaves exactly one `system` row

- **S08 [OC01] An approval timeout writes no row**
  - **When** a gate's timeout expires, from the in-process timer and from a timer rehydrated after a restart
  - **Then** the run is `cancelled` with the step `timed_out` and no feedback row exists for it

- **S09 [OC01] Without a feedback store, a gate resolves as today and records nothing**
  - **Given** a workflow service with no feedback store, as the standalone file store and the lifecycle-only service have
  - **When** a gate is approved, rejected and sent back for changes, including `dartclaw workflow resume <id> --standalone`
  - **Then** each resolution behaves as it does at 0.28.1 and no row is written anywhere

- **S10 [OC03] [runtime] The visual profile seeds a changes-requested round and an approval, once**
  - **Given** a `visual` database, fresh or already seeded by 0.28.1 or by a build of story S01
  - **When** the seed runs, and runs again
  - **Then** it holds a completed `implement-prd` run whose `plan-approval` context records one change request and its approval, with a `changes_requested` row (text, revision 1, `admin`/`web`) and an `approved` row (revision 1, kind `channel`, surface `slack`, a sender id), and exactly one copy of the run and each row after the second run

- **S11 [OC01] With the feedback store wired, a resolution with no resolver is refused**
  - **Given** a workflow service whose persistence ports carry the feedback repository (hosted mode) and a run awaiting approval
  - **When** an approve, a reject and a request for changes each reach it with no resolver
  - **Then** each is refused before any write: the run is still `awaitingApproval` at the same step with its context, its `_approval.interaction` unconsumed, no `WorkflowApprovalResolvedEvent`, no row, and the gate's timeout still armed


## Structural Criteria

- **SC01** One gate-row builder: in `packages/dartclaw_workflow/lib`, only `workflow_gate_feedback.dart` constructs a `ReviewFeedback`, and both resolution paths (`WorkflowService` and the automatic approval) append through it.
- **SC02** The package size targets and the per-file limit pass when re-measured on the finished tree, with `workflow_service.dart` under the 1650-line limit.
- **SC03** The workflow and security architecture docs state this story's contract: the gate row, its transaction, its resolver kinds and surfaces, and run control as the one place a gate resolver's kind is set.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_workflow/lib/src/workflow/` – new `workflow_gate_feedback.dart`; `workflow_approval_interaction.dart` (`WorkflowApprovalResolver`); `workflow_service.dart`; `workflow_service_deps.dart` (`WorkflowPersistencePorts`); `workflow_runner_types.dart` (`StepExecutionContext`); `approval_step_runner.dart`; `step_dispatcher.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – `task/workflow_run_control.dart` (consumes story S02's `task/review_resolvers.dart`); `runtime/service_wiring.dart` (named arguments in existing calls); `runtime/storage_wiring.dart` (expose story S01's repository if it is not exposed)
- `../dartclaw-public/packages/dartclaw_workflow/test/workflow/`, `../dartclaw-public/packages/dartclaw_runtime/test/task/` – new and extended tests
- `../dartclaw-public/apps/dartclaw_cli/` – `tool/seed_visual_profile.dart`, `test/tool/seed_visual_profile_live_test.dart`
- `../dartclaw-public/dev/tools/postgres_contract.sh` – the new live suite in the plain lane's runtime list
- Documents per the ledger below

### Impact ledger
- **Schema**: none; gate rows use story S01's `review_feedback` table, which already carries run, step and revision.
- **Packages**: `dartclaw_workflow` (gate-row builder, workflow service, persistence ports, step context, approval step runner, a public API change on `WorkflowApprovalResolver`), `dartclaw_runtime` (run control, wiring), `apps/dartclaw_cli` (seed tool). No `dartclaw_slack` or `dartclaw_google_chat` change: both already hand run control the channel type and sender. Sizes re-measured by TI08.
- **Service wiring**: no new wiring block; `service_wiring.dart` gains one named argument in the `WorkflowPersistencePorts(...)` call and, only if `channelReviewResolver` needs the admin-sender list passed in, `isListedAdmin` in the `WorkflowRunControl(...)` call. No MCP tool, no config key.
- **Documents**: `dev/architecture/workflow-architecture.md` (§ 8.2 Approval, § 12 Persistence, "Current through"); `dev/architecture/security-architecture.md` (Run approval gate paragraph); `CHANGELOG.md` 0.29 section only. No user guide page (story S14), no glossary row (story S01 adds Review Feedback).

### What We're NOT Doing
- Task review rows from the CLI, API, channel, MCP and automatic paths, and telling the CLI from the API – story S02.
- The MCP feedback read tool – story S02; the CLI and `GET /api/feedback` – story S01.
- A `surface` marker on the resume, cancel and request-changes routes, or from the CLI – run page, HTTP API and CLI gate rows all record `admin`/`web` (see the operator-surfaces `DECIDED:` line).
- A row for an auto-resolved `needsInput` stall under `auto` or `auto-on-stall` – not an approval-step resolution; it commits in the step outcome, not a gate's run-context update.
- A `timed_out` resolution or a file-backed feedback store for standalone runs – PRD § Decisions Log and § Out of Scope.
- Recovering earlier gate rounds – the Decisions Log backfills task push-back only.
- A rejection-feedback field on the run page's Reject button – no FR asks.
- Rendering the seeded rows on a page – story S13.


## Architecture Decision

**Approach**: Gate rows are built in one place, `workflow_gate_feedback.dart`, from the run, the step, the resolution and a `WorkflowApprovalResolver` that now carries the channel type and resolver kind; `WorkflowService` and the automatic approval append it through story S01's `ReviewFeedbackRepository.append` inside the execution transactor's transaction that commits the gate's run-context update. `WorkflowRunControl` is the one place a gate resolver's kind is set, taking kind, surface and id from story S02's `review_resolvers.dart`.
**Why this over the floor**: the floor, the overwritten `<step>.approval.*` keys and `_approval.interaction`, is ruled out by FR1: every round must survive as an append-only row with resolver and surface, committed with the run-context update.
**Flow**: run page / API / CLI → `WorkflowRunControl.*FromWeb`; Slack / Google Chat → `handleApproval`; tool → `*FromTool` → `_resolve` builds the resolver (kind, channel, sender) → `WorkflowService.resume` / `cancel` / `requestChanges` → `_recordApprovalResolution` or `_requestChanges` → one transaction {`workflow_runs` conditional update, `append`} → after commit: timeout timer cleared, context file, events, status change and executor as today. Policy: executor → approval step (`auto`) → one transaction {`updateOwned`, `append`}.

**Decisions this story fixes** (names from story S01 unchanged):
- **`WorkflowApprovalResolver`** gains `channelType` (`String?`, the chat channel the click or turn came from) and a required `kind` (`ReviewResolverKind`). `WorkflowRunControl._resolve` sets them: web → `admin`; button → kind, channel type and sender id from story S02's `channelReviewResolver`, which carries the admin-sender rule (`admin` only for a sender in a non-empty `governance.admin_senders`, else `channel`); tool → kind, channel type and sender id from `toolReviewResolver` (`agent` with the turn's channel type and sender). The display name stays the click's sender name. Run control applies no listing rule of its own: it gains an `isListedAdmin` argument, wired from `config.governance.adminSenders`, only if `channelReviewResolver` needs the list passed in, and none if the resolver carries it. The `isAdmin` gate is unchanged.
- **Gate row**: `runId`, `stepId` (the pending step), no `taskId`; `projectId` the run's `PROJECT` variable as `WorkflowService#_cleanupProjectId` reads it (that function moves into `workflow_gate_feedback.dart`, used by both); `resolution` `approved`, `rejected` or `changes_requested`; `text` the trimmed feedback, empty when none and always for `approved`; `revision` the gate's `<step>.approval.revision` value after the resolution (the new round for `changes_requested`, the rounds so far otherwise, null when it has none); `createdAt` the instant written to `<step>.approval.resolved_at`, in UTC. `ReviewResolver`: `kind` from the resolver; `surface` `web` for source web, else the resolver's channel type; `id` and `displayName` the sender's. The policy row is kind `system`, surface `system`, no id.
- **Seam**: `WorkflowPersistencePorts` gains an optional `reviewFeedback` (`ReviewFeedbackRepository?`), wired from the repository story S01 constructs in storage wiring's PostgreSQL branch and null in the file branch; `StepExecutionContext` carries it to the approval step runner. No repository (the standalone file store and the lifecycle-only service have none) means no row and today's write. With a repository wired (hosted mode), a resolution handed no resolver is refused before any write and the gate stays where it was (scenario S11).


## Constraints & Gotchas

- **Constraint**: nested transactions throw `NestedTransactionError`, and today neither gate write runs in a transaction. – Workaround: open the one transaction around the conditional update and the append only; nothing inside may open another, and nothing may wrap a resolution in one.
- **Constraint**: `_recordApprovalResolution` and `_requestChanges` clear the gate's timeout timer before writing, so a failed write today leaves a pending gate with no timeout. – Workaround: clear it only after the transaction commits.
- **Constraint**: `ApprovalStepDependencies` is built in two places (`approval_step_runner.dart#approvalStepRun` and `step_dispatcher.dart#_executeApprovalStep`), and `StepExecutionContext` is rebuilt by its copy constructors in `workflow_runner_types.dart`. – Workaround: carry the repository through every construction; a missed one silently drops policy rows on that path.
- **Constraint**: PostgreSQL live suites are tagged `integration` and skipped by default; only `bash dev/tools/postgres_contract.sh` runs them, and a live file not listed there never runs. Make the row unwritable by renaming `review_feedback` away and back, never by dropping it (story S01's gotcha).
- **Constraint**: at authoring time the checkout was on `feat/0.28.2` at `276a4583c`, where another session had committed a 0.28.2 pin and its `CHANGELOG.md` section on top of `1ed267df7`. – Workaround: if uncommitted edits from another session are present when this story runs, leave them alone and commit only this story's hunks of any shared file.


## Implementation Plan

### Implementation Tasks

- **TI01** `WorkflowApprovalResolver` carries `channelType` and `kind`, and `workflow_gate_feedback.dart` builds the gate row and its resolver as § Architecture Decision fixes, with the project read moved there from `WorkflowService`.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_gate_feedback_test.dart` – a new suite: each resolution's row has run, step, no task, project from `PROJECT` (variables and context forms, none when absent), trimmed or empty text, the revision rule for a first, second and no round, UTC time; surfaces `web`, `slack`, `googlechat` and `system`; `` cmd: test -z "$(git grep -n -e 'ReviewFeedback(' -- packages/dartclaw_workflow/lib ':!packages/dartclaw_workflow/lib/src/workflow/workflow_gate_feedback.dart')" `` – no other workflow code builds a row
  - **SATISFIES**: S01, S02, S03, SC01

- **TI02** `WorkflowService` approve, reject and request changes append the row in the transaction of the run-context update when its ports carry a repository and the call a resolver; a lost update appends nothing; the timeout timer is cleared only after commit; a timeout expiry or a missing repository writes none; with a repository, a resolution handed no resolver is refused before any write.
  - Depends on TI01. Pattern: `workflow_service.dart#_recordApprovalResolution` keeps its order after the commit (context file, event).
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_request_changes_test.dart` – new cases over the harness with a recording `ReviewFeedbackRepository`: two rounds and an approval hand three rows with revisions 1, 2, 2; reject hands its trimmed feedback; an append that throws leaves the run, its context and its unconsumed interaction unchanged, fires no event, and the gate still expires at its deadline; an update losing to a changed `updatedAt` appends nothing; `packages/dartclaw_workflow/test/workflow/workflow_service_test.dart` – a rehydrated expired timeout and a service without the repository each hand no row and behave as before; on a service with the repository, an approve, a reject and a request for changes without a resolver each throw before writing, leaving the run `awaitingApproval` with its context, its unconsumed interaction and its armed timeout, firing no event and handing no row
  - **SATISFIES**: S01, S02, S06, S08, S09, S11

- **TI03** An approval step auto-approved by `workflow.approvals: auto` appends one `system` row in the transaction of its `updateOwned` write; an append failure throws so the executor fails the run, and `retry` re-runs the gate.
  - Depends on TI01. Carry the repository on `StepExecutionContext` and both `ApprovalStepDependencies` constructions (§ Constraints & Gotchas).
  - **Verify**: `packages/dartclaw_workflow/test/workflow/approval_step_runner_test.dart` – new cases: `auto` hands one `approved` `system`/`system` row with empty text; `auto-on-stall` pauses with no row; the in-process timeout cancels with no row; a throwing append leaves the step unapproved and the run failed, and a retry hands exactly one row
  - **SATISFIES**: S05, S07, S08

- **TI04** `WorkflowRunControl` hands each resolution its resolver kind and channel – web `admin`; button and tool from story S02's `channelReviewResolver` and `toolReviewResolver`, with no admin-sender rule of its own – and `service_wiring.dart` passes the ports' `reviewFeedback`, null in the standalone and lifecycle-only compositions, plus `isListedAdmin` only if the channel resolver needs the list passed in.
  - Pattern: the resolver construction in `workflow_run_control.dart#_resolve`; `packages/dartclaw_runtime/lib/src/task/review_resolvers.dart#channelReviewResolver` and `#toolReviewResolver`. Storage wiring exposes story S01's repository as a nullable getter if story S01 did not.
  - **Verify**: `packages/dartclaw_runtime/test/task/workflow_run_control_test.dart` – new cases over a `WorkflowService` with persistence ports and a recording repository: an empty and a listing `admin_senders` give `channel` and `admin` for the same Slack click with surface `slack`, sender and display name; a Google Chat request-changes submission gives `googlechat`; a tool cancel gives `agent`, the turn's channel and sender; refused tool calls hand no row; each web entry gives `admin`/`web`; `` cmd: test -z "$(git grep -n -i 'adminSenders' -- packages/dartclaw_runtime/lib/src/task/workflow_run_control.dart)" `` – run control applies no admin-sender rule of its own; `cmd: dart test --reporter=failures-only packages/dartclaw_runtime/test/runtime/` – the wiring suites pass with the new arguments, and a new case asserts the standalone (file-store) composition hands `WorkflowService` ports with no `reviewFeedback`
  - **SATISFIES**: S03, S04, S09

- **TI05** Gate rows commit with their run-context update on PostgreSQL, proven through `WorkflowRunControl` over a real `WorkflowService` and story S01's repository.
  - Depends on TI02, TI04. Place it in `packages/dartclaw_runtime/test/task/workflow_gate_feedback_postgres_live_test.dart`, add it to the plain lane's runtime list in `dev/tools/postgres_contract.sh`; reuse `packages/dartclaw_core/test/storage/postgres_live_support.dart#withPostgresBackend`. The definition revises a `bash` step, which the validator allows, so no agent runs.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the file runs with a positive test count and passes scenario S01 read back through `ReviewFeedbackRepository.list` with a run filter, scenario S02's API reject, and scenario S06 with the table renamed away and back for each web action and a Slack click
  - **SATISFIES**: S01, S02, S06

- **TI06** The `visual` seed adds a completed `implement-prd` run fixture with `PLAN_REVIEW=true` whose `plan-approval` context records one change request and its approval, with its `changes_requested` and `approved` rows, under its own fixed ids and existence checks, inside the seed's transaction.
  - A new run fixture, not an existing one: the seed skips a run fixture whole when the run exists, so rows on an existing run never reach a database seeded earlier.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` passes with its first test asserting the run's status, its gate context and both rows' fields, and its re-seed test asserting one copy of the run and each row after a second seed and after seeding a database holding the 0.28.1 fixtures
  - **SATISFIES**: S10

- **TI07** The workflow and security architecture docs state this story's contract: § 8.2 says every gate resolution appends one row in the transaction of its run-context update with the resolver kinds and surfaces, timeouts write none, and the context keys keep their role; § 12 names the review-feedback repository on the persistence ports; "Current through" reads 0.29; the security doc's Run approval gate paragraph says run control sets the resolver kind; an entry in the `## [0.29.0]` section of `CHANGELOG.md` says approval gate resolutions are now kept.
  - **Verify**: `` cmd: git grep -q 'review_feedback\|review-feedback' -- dev/architecture/workflow-architecture.md && git grep -q 'Current through\*\*: 0.29' -- dev/architecture/workflow-architecture.md && git grep -q -i 'resolver kind' -- dev/architecture/security-architecture.md `` – each document carries its part; `` cmd: sed -n '/^## \[0\.29\.0\]/,/^## \[0\.28/p' CHANGELOG.md | grep -q -i 'approval gate' `` – the entry sits in the 0.29.0 section
  - **SATISFIES**: SC03

- **TI08** The package size targets and the per-file limit are re-measured after the change, and every touched package passes or carries a reviewed exception note.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_workflow`, `dartclaw_runtime` and `dartclaw_cli` within target; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC02

DECIDED: Operator surfaces. A gate resolved from the run page, the HTTP API or the connected CLI goes through the same routes as `WorkflowApprovalSource.web` and records `admin`/`web`. No `surface` marker is added to the resume, cancel and request-changes routes: nothing in 0.29 reads `surface` (Product rule 3), and telling web from API would need a marker from the page too. The cost: rows are append-only, so these rows cannot be relabelled later.
DECIDED: A run-control tool call records kind `agent`, the turn's channel type as surface and its sender as id, as story S02's tool resolver does for a chat turn; run control admits only live, non-delegated admin chat turns, so kind `mcp` cannot arise for gates – run control admitting turn-less MCP clients would add the `mcp` case.
DECIDED: A gate row's revision is the gate's `<step>.approval.revision` after the resolution (null when none) – story S08 or S10 needing a per-gate round ordinal for approvals would count `changes_requested` rows instead.
DECIDED: Every person-resolved hold that `_recordApprovalResolution` settles writes a row, `needsInput` and execution-surface holds included, while an auto-resolved `needsInput` stall writes none – a need to count policy stall resolutions would add an append at the step-outcome persistence.
DECIDED: An automatic approval whose row cannot be written fails the run, so no policy approval takes effect without its row – an owner preference for keeping the run going would make the policy row best-effort, against the PRD's "0 status transitions without a row".
DECIDED: Where the feedback repository is wired (hosted mode), a resolution handed no resolver is refused and the gate stays where it was (scenario S11; PRD NFR "0 status transitions without a row"); every hosted caller goes through run control, which always hands one. Only a standalone run, which has no repository, writes no row (scenario S09).
DECIDED: The seeded approval comes from a Slack click with kind `channel`, matching `visual`'s empty `governance.admin_senders`, and the seeded run has no `PROJECT` variable, so its rows have no project – a screen needing a project on gate rows would add `PROJECT` to the fixture.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before story S01 runs, and this story writes its entry into that section, adding no section or version pin. If the top section is not `0.29.0` when this story runs, it stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **Resolver builders exist and need no task**: S02's `channelReviewResolver(channelType:, senderId:, adminSenders:)` and `toolReviewResolver(turn:, authorityId:)` in `packages/dartclaw_runtime/lib/src/task/review_resolvers.dart` take no task and are exported from `dartclaw_runtime`; `systemReviewResolver` is the policy resolver. None carries a display name. `parseSurfaceMarker` is in `api/api_helpers.dart`. Rationale: the builders were fixed in S02's execution. Interpretation: build gate resolvers with these; extend them (not a second builder) if a gate row needs a display name. Traced from: S02. Date: 2026-11-26.

## Implementation Observations

- ASSUMPTION: `WorkflowRunControl` takes the click classification as an injected `channelResolver` (wired in `service_wiring.dart` as `channelReviewResolver` over `config.governance.adminSenders`) instead of an `isListedAdmin` argument – `channelReviewResolver` takes the list, not a predicate, and TI04's grep forbids `adminSenders` in `workflow_run_control.dart`, so passing the list there is impossible; a predicate-taking `channelReviewResolver` would remove the closure.
- ASSUMPTION: `StepExecutionContext` carries the gate-row writer (`gateFeedback`, a `WorkflowGateFeedback` over the repository and the execution transactor, built once by `WorkflowService`) rather than the bare repository – the approval step needs both; a second consumer needing only the repository would change it.
- ASSUMPTION: a tool resolution calls `toolReviewResolver(turn:, authorityId: turn.sessionKey ?? channel)` and takes only its kind and surface; the row's id is the turn's sender, which every channel turn names (`TurnProvenance` doc) – threading the MCP caller's `authorityId` through the three tools would change it.
- ASSUMPTION: `systemGateResolver` in `workflow_gate_feedback.dart` repeats the value of runtime's `systemReviewResolver`, because `dartclaw_workflow` cannot import `dartclaw_runtime` – moving `systemReviewResolver` into `dartclaw_core` would remove the second constant.
- ASSUMPTION: storage wiring keys the feedback store on hosted mode (`_standaloneMode ? null : ReviewFeedbackRepository(backend)`), not on the file branch alone – `workflow_lifecycle_standalone_test.dart` composes standalone over an injected backend, and there `workflow resume --standalone` (no resolver) was refused (two failures before the change, green after); a production standalone composition over PostgreSQL would change it.
- ASSUMPTION: an `auto` approval persists its context file after the transaction commits (it used to write it before the run update), so a failed row leaves no approved state on disk – retry reads the run row's context either way.
- ASSUMPTION: the seeded gate-rounds run (`66666666-…`) has no step tasks; `seed_visual_profile_live_test.dart` excludes it from the per-run task checks and asserts it on its own, and its re-seed checks cover the full run list – S13 adds tasks if a screen needs them.
- ASSUMPTION: the live suite drives the run page through the HTTP routes of a full `DartclawRuntime` over PostgreSQL (the page posts to the same routes), which also proves the hosted wiring hands `WorkflowService` the repository, and the Slack click through a `WorkflowRunControl` over that runtime's service; the lost update and the armed timeout are proven in `workflow_request_changes_test.dart` and `workflow_service_test.dart`, not live.
- TI04's standalone wiring case asserts the outcome rather than the ports: `headless_file_storage_test.dart` resolves two gates with no resolver on the file-store composition, which a wired store would refuse.
- NOTICED BUT NOT TOUCHING: `workflow_git_lifecycle.dart#_cleanupProjectId` is a copy of the project read this story moved to `workflowRunProjectId`; replace it with the shared function (outside this story's files under the worktree merge rule).
- NOTICED BUT NOT TOUCHING: `dart test dev/fitness` is red at this story's base `a6b8385e5`, from S02: `packages/dartclaw_runtime/test/task/task_review_service_test.dart` is 1594 lines (fails at 1430), and `dev/fitness/test/allowlist/config_key_consumers.txt` keeps `governance.admin_senders`, which `task_wiring.dart` now reads directly. Split the suite and delete the allowlist line before release.
- Review note (Routing: Note, `workflow_gate_feedback.dart#workflowGateRevision`): it is a third reader of `<step>.approval.revision`, beside `workflow_view_helpers.dart#workflowRevisionState` (defaults to 0) and `step_dispatcher.dart` (defaults to 1); all agree today. One shared reader (a nullable count on `workflowRevisionState`) would keep them from drifting.
- Reviewed: a fresh reviewer ran `andthen:review --quick --fix --auto` (code lens) over the story's changed paths against this FIS and found 3 issues: it fixed 2 (`RecordingReviewFeedbackRepository` moved from `dartclaw_runtime`'s test tree into `dartclaw_testing`, so the workflow suites no longer import another package's tests; § 12 of the workflow architecture doc now says the store is `null` in a standalone composition), and left 1 open as a Note (the third revision reader above). After the repair the story re-ran: `mise check` -> exit=0, the story suites, both live suites and `bash dev/tools/postgres_contract.sh` -> exit=0.

#### DRIFT

- spec-stale: TI04 and § Architecture Decision name an `isListedAdmin` argument on `WorkflowRunControl`; it takes `channelResolver` (see the first ASSUMPTION) | Stale targets: this FIS | –
- spec-stale: § Work Areas scopes `storage_wiring.dart` to exposing the repository; it also wires no store in standalone mode (see the fifth ASSUMPTION) | Stale targets: this FIS | –
- design-changed: review round 2 finding 8 retired the third and fourth ASSUMPTIONs: `systemReviewResolver` moved into `dartclaw_core` (`systemGateResolver` deleted), `WorkflowApprovalResolver` carries the run-control `ReviewResolver` as `identity` (`gateReviewResolver` deleted), a click's display name rides `channelResolver`, and a tool resolution passes `toolReviewResolver` no `authorityId`, so gate rows store the same fields as before | Stale targets: this FIS § Architecture Decision | –
