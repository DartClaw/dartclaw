# S02: Task Review Resolvers and Agent Read Tool

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S02

## Feature Overview and Goal

**Intent**: The intervention count (FR2) and the proposer (FR3) trust a feedback row only as far as its resolver says who wrote it. Story S01 records web reviews only. This story records every other task-review path under the resolver it really had, so agent and automatic resolutions never pass as the owner's, and it gives agents a read path to the record.

**Expected Outcomes**:

- [OC01] Every task review resolution from the HTTP API, the CLI, a Google Chat card, the `task_review` tool or an automatic accept is kept as its feedback row. The row names its resolver kind and surface, and for a channel or tool caller, who it was. The resolution does not take effect without that row.
- [OC02] An agent lists feedback rows through an MCP tool with the CLI's filters, newest first.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes on the 0.29 branch (story S01 names it `feat/0.29`) in the main `../dartclaw-public` checkout, so read each relative to that root. Proof and Verify targets are public-root-relative. Paths starting `docs/` are private and arrive in the exported bundle under `dev/bundle/docs/`. The preflight note cites code at `7f3b80fba` (v0.28.1), so read by symbol.

- `docs/specs/0.29/s01-review-feedback-record.md#architecture-decision` – the names this story writes through, unchanged: `ReviewFeedback`, `ReviewFeedbackResolution`, `ReviewResolver`/`ReviewResolverKind`, `ReviewFeedbackRepository`, `ReviewFeedbackFilter`, the `TaskService.transition(feedback:)` seam, `TaskReviewService.review(resolver:)`, `TaskActionService.review(resolver:)`, and the `GET /api/feedback` row JSON.
- `docs/specs/0.29/plan.json` – the `sharedDecisions` "One feedback writer and the resolver kinds" and "Impact ledger, merge rules and checkout" bind this story.
- `docs/specs/0.29/prd.md#fr1-review-feedback-record` – the resolver kinds, the channel type and sender id rule, the failure rule, the read path's filters.
- `docs/specs/0.29/prd.md#non-functional-requirements` – "0 status transitions without a row".
- `docs/specs/0.29/prd.md#decisions-log` – the planning row on `governance.admin_senders`, and the self-review row saying only `admin` text is trusted.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#1a-task-review-every-path` – every task-review entry point, the identity each one has, and where it is dropped.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#1e-other-identity-facts-that-bear-on-the-resolver-kinds` – `isAdmin` is true for every sender when the list is empty. `task_review` is the only tool a turn-less client reaches.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#6-mcp-and-cli-read-surfaces` – the four places an own MCP tool touches. The `CanonicalTool` enum is in `dartclaw_core` (`harness/canonical_tool.dart`), not the kernel.


## Acceptance Scenarios

- **S01 [OC01] An API review and a CLI review record their surface**
  - **Given** two tasks in `review`
  - **When** one is accepted through `POST /api/tasks/<id>/review` with body `{"action": "accept"}`, and the other is pushed back with `dartclaw tasks review <id> --action push_back --comment "Add a test"`
  - **Then** the first task's one row is `accept`, resolver kind `admin`, surface `api`, empty text. The second task's one row is `push_back`, kind `admin`, surface `cli`, text "Add a test".

- **S02 [OC01] An unknown surface marker is refused**
  - **When** `POST /api/tasks/<id>/review` arrives with `{"action": "accept", "surface": "web"}`
  - **Then** it answers 400 `INVALID_INPUT` naming `surface` with allowed value `cli`. The task stays in `review` and gets no row.

- **S03 [OC01] A Google Chat accept by a listed admin sender records who it was**
  - **Given** `governance.admin_senders: [users/123]` and a task in `review`
  - **When** `users/123` clicks Accept on the task's Google Chat card
  - **Then** the task is `accepted`, and its one row is `accept` with resolver kind `admin`, surface `googlechat` and resolver id `users/123`.

- **S04 [OC01] With no admin list, a card click is a channel resolution**
  - **Given** an empty `governance.admin_senders` and a task in `review`
  - **When** `users/456` clicks Reject on its Google Chat card
  - **Then** the task is `rejected` (the gate admits every sender, as today). Its one row is `reject` with resolver kind `channel`, surface `googlechat` and resolver id `users/456`.

- **S05 [OC01] A tool review records the agent or the MCP client**
  - **When** an agent running a Google Chat turn from admin sender `users/123` pushes a task back through `task_review` with feedback "Split the migration", and a turn-less MCP client accepts another task through `task_review`
  - **Then** the first row is `push_back`, kind `agent`, surface `googlechat`, id `users/123`, text "Split the migration". The second row is `accept`, kind `mcp`, surface `mcp`, with the caller's authority id as its id.

- **S06 [OC01] Automatic accepts record `system`**
  - **Given** a task with `reviewMode: auto-accept`, a workflow child task of run `run-7` (always `auto-accept`), a `worktree-only` task with no worktree, and, under `tasks.completion_action: accept`, a task reaching `review`
  - **When** each completes its turn
  - **Then** each is `accepted` with one `accept` row: kind `system`, surface `system`, empty text, no resolver id. The child task's row carries run id `run-7`. A `mandatory` task that reaches `review` gets no row.

- **S07 [OC01] A held or refused attempt records nothing**
  - **When** an automatic accept or a `task_review` accept meets an execution-surface hold, and when a chat turn from a sender not in a non-empty `governance.admin_senders` calls `task_review`
  - **Then** the task stays in `review` and no row is written. The hold and the refusal answer as they do today.

- **S08 [OC01] A review whose row cannot be written does not take effect**
  - **Given** the feedback row cannot be written
  - **When** a task is accepted through the HTTP API, through `task_review`, and from a Google Chat card, and an `auto-accept` task completes
  - **Then** the API answers 500 `INTERNAL_ERROR`, the tool answers `action_failed` and the card reports an error, and each of those tasks is still in `review`. The `auto-accept` task is not `accepted`: the executor's existing failure handling takes it, with the error in its summary. No row exists for any of them.

- **S09 [OC02] An agent lists feedback with the CLI's filters**
  - **Given** feedback rows across two projects, two tasks, one workflow run, three resolutions and two resolver kinds
  - **When** an agent calls `feedback_list` with each of `project_id`, `task_id`, `run_id`, `step_id`, `resolution`, `resolver_kind`, `since`/`until`, and with `limit: 1`
  - **Then** each answer holds exactly the rows `dartclaw feedback list` holds for the same filter, newest first, in the `GET /api/feedback` row JSON. `limit: 1` returns one row with `truncated: true`.

- **S10 [OC02] An invalid filter is refused, and no match is empty**
  - **When** an agent calls `feedback_list` with `resolver_kind: "boss"`, with `since: "yesterday"`, and with a filter combination matching nothing
  - **Then** the first two answer `invalid_request` naming the argument. The last answers an empty `feedback` list with `truncated: false`.

- **S11 [OC02] Without a feedback store the tool says so**
  - **Given** a runtime wired with no feedback repository (the standalone file store)
  - **When** an agent calls `feedback_list`
  - **Then** it answers `feedback_not_enabled`, and the tool stays listed.


## Structural Criteria

- **SC01** A review cannot be requested without its resolver: `resolver` is required on `TaskReviewService.review`, `TaskReviewService.reviewForChannel` and `TaskActionService.review`. Every surface's `ReviewResolver` is built in one file, `packages/dartclaw_runtime/lib/src/task/review_resolvers.dart`.
- **SC02** `feedback_list` is registered with `McpToolAccess.read` and maps to `CanonicalTool.feedbackList` (stable name `feedback_list`). Its registration and its canonical entry each sit in their own block.
- **SC03** Every document that lists DartClaw's own MCP tools or canonical tool names, or that describes the task review path, states this story's contract: `feedback_list`, and the resolver each review path records.
- **SC04** The package size targets and the per-file limit pass when re-measured on the finished tree.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/task/` – new `review_resolvers.dart`; `task_review_service.dart` (`channelReviewHandler`), `task_action_service.dart`, `task_executor.dart` and `task_executor_helpers.dart` (the two post-completion transitions)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/api/` – `task_routes.dart`; `api_helpers.dart` and `workflow_routes.dart` (the shared surface-marker parser, TI02)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/web/pages/tasks_page.dart` – story S01's web resolver now comes from `review_resolvers.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/mcp/` – `task_tools.dart` (`TaskReviewTool`), new `review_feedback_tool.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/runtime/` – `task_wiring.dart` (`buildAutoAcceptCallback`, `channelReviewHandler` wiring), `service_wiring_mcp_tools.dart`, `harness_wiring.dart` (`_ownMcpToolCanonicals`)
- `../dartclaw-public/packages/dartclaw_core/lib/src/harness/canonical_tool.dart`
- `../dartclaw-public/apps/dartclaw_cli/lib/src/commands/tasks/tasks_review_command.dart`
- Documents per the ledger below

### Impact ledger
- **Schema**: none.
- **Packages**: `dartclaw_runtime` (resolvers, task review and action services, task and workflow routes, task executor, task wiring, MCP task tool, new feedback tool, MCP registration, canonical map); `dartclaw_core` (`CanonicalTool.feedbackList`); `apps/dartclaw_cli` (`tasks review` sends the surface marker). Correction to the story brief: `dartclaw_kernel` is untouched. The canonical enum is in core, and the admin-list rule reads `GovernanceConfig.adminSenders`. Sizes re-measured by TI08.
- **Service wiring**: the tool's registration is its own block in `service_wiring_mcp_tools.dart`. Its canonical entry is one literal line in its own block of `harness_wiring.dart#_ownMcpToolCanonicals`. Nothing else is added to `harness_wiring.dart`, `service_wiring.dart` or `workflow_service.dart`. No config key.
- **Documents**: `dev/architecture/task-execution-architecture.md` § 6 Review (the resolver per path, the executor's `system` row); `dev/architecture/control-protocol.md` and `dev/architecture/system-architecture.md` (own MCP tool tables); `packages/dartclaw_runtime/CLAUDE.md` (task-surface read tools) and `packages/dartclaw_core/CLAUDE.md` (canonical taxonomy); `docs/guide/tasks.md` (§ Review Workflow: who each path records; § Agent Tool Surface: the seventh tool); `docs/guide/agents.md` and `docs/guide/workflows-reference.md` (canonical name lists); `CHANGELOG.md` 0.29 section only.

### What We're NOT Doing
- Gate rows and the resolver of `workflow_resume`, `workflow_cancel` and `workflow_request_changes` – story S03, which reuses this story's channel and tool resolvers.
- The proposer's signal tool, with its host-fixed `admin`-only filter – story S10. `feedback_list` returns every resolver kind, so story S11's proposer step must not be granted it.
- A display name on channel rows – `ChannelReviewHandler` carries none, and FR1 asks for the channel type and sender id only.
- Task-review buttons on Slack, WhatsApp or Signal, or a channel push-back – no FR asks.
- Gating `feedback_list` by caller or knowledge scope – it reads as `task_list` and `review_list` do.
- Rows for transitions that are not review resolutions (cancel, fail, retry, `review → queued`).
- Changing `trigger` values or what they drive (the execution-surface hold check, task events).
- A feedback store for standalone runs – PRD § Out of Scope.


## Architecture Decision

**Approach**: One file, `task/review_resolvers.dart`, builds the `ReviewResolver` for every surface, and each caller of the review services passes the one for its path. It is the one home of the admin-sender rule and of the channel and tool resolvers: story S03's gate path (`WorkflowRunControl._resolve`) consumes `channelReviewResolver` and `toolReviewResolver` from it, so both stay callable without a task. The executor's direct auto-accept hands `TaskService.transition` a `system` row, built by the same row builder `TaskReviewService` uses. `feedback_list` is a thin read adapter over `ReviewFeedbackRepository.list` and `ReviewFeedbackFilter`.
**Why this over the floor**: the floor is to derive the resolver inside `TaskReviewService` from the existing `trigger` string. FR1 rules it out. `trigger: 'user'` cannot tell the web, the API and the CLI apart, and carries no sender id. The executor's `auto-accept` transition bypasses the review service, so the floor would miss every workflow child task.

**Resolver per path** (the one home is `review_resolvers.dart`; story S01's `admin`/`web` resolver moves there unchanged):

| Path | kind | surface | id |
|---|---|---|---|
| HTTP API, CLI | `admin` | `api`; `cli` when the body carries `"surface": "cli"` | none |
| Channel card (`channelReviewResolver`) | `admin` when the sender is in a non-empty `governance.admin_senders`, else `channel` | the channel type | sender id |
| `task_review` tool (`toolReviewResolver`) | `agent` when the call runs in a turn, `mcp` when it does not | the turn's channel type, else `mcp` | the turn's sender id, else the caller's `authorityId` |
| `completionAction: accept`, executor auto-accept | `system` | `system` | none |


## Constraints & Gotchas

- **Constraint**: some tests enumerate the full registered own-tool set or its read subset, `packages/dartclaw_runtime/test/runtime/service_wiring_local_path_bootstrap_test.dart` among them. – Workaround: add `feedback_list` to each exact set that lists every own tool, and leave alone the sets scoped to one story's tools.
- **Constraint**: `harness_wiring.dart` and `service_wiring.dart` are within about 65 lines of the 1650-line file limit. – Workaround: per the impact ledger, only one literal canonical line goes into `harness_wiring.dart`.
- **Constraint**: at authoring time another session's uncommitted edits sit in `task_executor.dart`, `task_executor_helpers.dart`, `CHANGELOG.md`, `dev/state/DECISIONS.md`, `version.dart` and the pubspecs. TI05 edits the two executor files. – Workaround: commit only this story's hunks of those files (`git apply --cached` of a patch of just them), and leave the other files alone apart from this story's `CHANGELOG.md` entry.


## Implementation Plan

### Implementation Tasks

- **TI01** `review_resolvers.dart` builds every resolver in § Architecture Decision's table, and `resolver` is required on `TaskReviewService.review`, `reviewForChannel` and `TaskActionService.review`.
  - Story S01's "no resolver hands `null`" case in `task_review_service_test.dart` cannot be written once `resolver` is required. Drop it. The no-store case of S01's scenario S10 still holds through `TaskService`.
  - **Verify**: `packages/dartclaw_runtime/test/task/review_resolvers_test.dart` – a new file: the channel resolver gives `admin` for a sender in `[users/123]`, `channel` for `users/456` against that list, and `channel` for any sender against an empty list, each with the channel type as surface and the sender id. The tool resolver gives `agent` with the turn's channel type and sender id for a chat turn, `agent` with surface `mcp` for a web-chat turn, and `mcp` with the authority id for a turn-less caller. The API, CLI, web and system resolvers have the table's kinds and surfaces. Plus `` cmd: test -z "$(git grep -n 'ReviewResolver? resolver' -- packages/dartclaw_runtime/lib/src/task/task_review_service.dart packages/dartclaw_runtime/lib/src/task/task_action_service.dart)" `` and `cmd: dart analyze` – zero issues.
  - **SATISFIES**: SC01, S03, S04, S05

- **TI02** `POST /api/tasks/<id>/review` reviews as `admin`/`api`, or `admin`/`cli` for `"surface": "cli"`, and refuses any other `surface` with 400 before reviewing. `dartclaw tasks review` sends `"surface": "cli"`.
  - Shared parser: `packages/dartclaw_runtime/lib/src/api/workflow_routes.dart#_parseSurfaceMarker` moves to `packages/dartclaw_runtime/lib/src/api/api_helpers.dart` as `parseSurfaceMarker(Object? raw)`, returning `({String? surface, Response? error})`: the bare surface `api` when `raw` is null, `cli` when it is `"cli"`, else a null surface and the 400 `INVALID_INPUT` response it answers today (field `surface`, `allowedValues: ["cli"]`). The run-start route and the task routes each build their own origin or resolver from the surface. Reuse it if it is already on the branch.
  - **Verify**: `packages/dartclaw_runtime/test/api/task_routes_test.dart` – new cases with a review service recording its resolver: no `surface` reaches it as `admin`/`api`, `cli` as `admin`/`cli`, and `web` answers 400 `INVALID_INPUT` with `field: surface` and `allowedValues: [cli]` without reaching it. A review service whose transition throws answers 500 `INTERNAL_ERROR`. `apps/dartclaw_cli/test/commands/tasks/tasks_commands_test.dart` – over `FakeApiTransport`, the review body carries `surface: cli` beside action and comment. The existing `packages/dartclaw_runtime/test/api/workflow_routes_test.dart` cases for the run-start surface pass unchanged. `` cmd: test -z "$(git grep -n '_parseSurfaceMarker' -- packages)" `` – no private copy of the parser remains.
  - **SATISFIES**: S01, S02, S08

- **TI03** A Google Chat card review reaches `TaskService.transition` with the resolver `channelReviewResolver` builds from the click's channel type and sender id. `channelReviewHandler` stops dropping them, at both places `task_wiring.dart` builds it.
  - **Verify**: `packages/dartclaw_runtime/test/task/task_review_service_test.dart` – new cases through `channelReviewHandler` wrapped in `adminGatedReviewHandler`, with a task service recording the `feedback` it receives. `users/123` against `[users/123]` accepts with an `accept` row of kind `admin`, surface `googlechat`, id `users/123`. `users/456` against an empty list rejects with a `reject` row of kind `channel`. A transition that throws answers `ChannelReviewError` and leaves the task in `review`.
  - **SATISFIES**: S03, S04, S08

- **TI04** `task_review` reviews with the resolver `toolReviewResolver` builds from the caller's context. An execution-surface hold or a refused chat caller writes no row.
  - `TaskReviewTool._review` receives only `context.turn` today, so it must also receive `authorityId`.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/task_tools_test.dart` – new cases with a recording task service. A Google Chat turn from `users/123` pushing back with "Split the migration" hands a `push_back` row of kind `agent`, surface `googlechat`, id `users/123`, with that text. A turn-less caller's accept hands kind `mcp`, surface `mcp`, id its authority id. A sender outside a non-empty admin list is refused with `not_admin`, and an accept meeting a hold answers `review_required`, neither handing a row. A throwing transition answers `action_failed` with the task in `review`.
  - **SATISFIES**: S05, S07, S08

- **TI05** Automatic accepts hand a `system` row. `buildAutoAcceptCallback` reviews with the `system` resolver it owns. The executor's two post-completion `_tasks.transition(task.id, postStatus, trigger: 'system')` calls hand a `system` `accept` row when `postStatus` is `accepted`, and none for `review`.
  - Build the executor's row with the same builder `TaskReviewService` uses (story S01's TI04), so the project, run id and time fields agree. See § Constraints & Gotchas on the two executor files.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/task_wiring_test.dart` – a new case: the callback's review receives action `accept` with resolver kind `system`, surface `system`. `packages/dartclaw_runtime/test/task/task_executor_test.dart` – new cases with a `TaskService` given a recording feedback repository: an `auto-accept` task, a workflow child task of `run-7`, and a `worktree-only` task without a worktree each end `accepted` with one `system` `accept` row (the child's with run id `run-7`). A `mandatory` task ends in `review` with none. With the repository's append throwing, the `auto-accept` task is not `accepted`, and its failure summary carries the error. `packages/dartclaw_runtime/test/task/task_review_service_test.dart` – a new case: an `auto_accept` review with the `system` resolver that meets an execution-surface hold returns the hold and hands no row.
  - **SATISFIES**: S06, S07, S08

- **TI06** `feedback_list` is an `McpToolAccess.read` tool in `mcp/review_feedback_tool.dart`. It takes optional `project_id`, `task_id`, `run_id`, `step_id`, `resolution` (enum of `ReviewFeedbackResolution` values), `resolver_kind` (enum of `ReviewResolverKind` values), `since` and `until` (ISO-8601), and `limit` (1–200, default 50). It answers `{"feedback": [...], "truncated": bool}` from `ReviewFeedbackRepository.list`. It is registered whatever the store, and answers `feedback_not_enabled` when no repository is wired. It maps to the new `CanonicalTool.feedbackList`.
  - Pattern: `../dartclaw-public/packages/dartclaw_runtime/lib/src/mcp/task_tools.dart#TaskListTool` (bounded listing, `truncated`) and `#_bindingStoreAbsent` (absent store reported at call time). Serialize rows with the one serializer `GET /api/feedback` uses. If story S01 left it in the route file, move it beside `ReviewFeedback` so both share it.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/review_feedback_tool_test.dart` – a new file. Each filter argument reaches the repository as the matching `ReviewFeedbackFilter` field, and rows come back in the repository's order with the route's keys. `limit: 1` over two rows answers one row with `truncated: true`. `resolver_kind: "boss"` and `since: "yesterday"` answer `invalid_request` naming the argument, without touching the repository. An empty answer gives `feedback: []`, `truncated: false`. No repository answers `feedback_not_enabled`. `packages/dartclaw_core/test/harness/canonical_tool_test.dart` – `CanonicalTool.feedbackList.stableName` is `feedback_list` and `fromName('feedback_list')` resolves it. `packages/dartclaw_runtime/test/runtime/service_wiring_local_path_bootstrap_test.dart` – the expected own-tool set and the read-access set include `feedback_list`.
  - **SATISFIES**: S09, S10, S11, SC02

- **TI07** The documents in the impact ledger state this story's contract. Each tool table and canonical list names `feedback_list`. `docs/guide/tasks.md` § Agent Tool Surface lists seven tools with `feedback_list`'s arguments and bound. § Review Workflow and `task-execution-architecture.md` § 6 give the resolver each path records, including that a workflow child task's automatic accept records `system`. An entry in the `## [0.29.0]` section of `CHANGELOG.md` names the new tool and the per-surface resolvers.
  - **Verify**: `` cmd: test "$(git grep -l 'feedback_list' -- dev/architecture/control-protocol.md dev/architecture/system-architecture.md packages/dartclaw_runtime/CLAUDE.md packages/dartclaw_core/CLAUDE.md docs/guide/tasks.md docs/guide/agents.md docs/guide/workflows-reference.md | wc -l)" -eq 7 `` – each document names the tool. `` cmd: test -z "$(git grep -n -e 'six MCP tools' -e 'The six are' -- docs/guide/tasks.md)" `` – the tool count is current. `` cmd: git grep -q 'review_resolvers.dart' -- dev/architecture/task-execution-architecture.md `` – § 6 names the resolvers' one home. `` cmd: sed -n '/^## \[0\.29\.0\]/,/^## \[0\.28/p' CHANGELOG.md | grep -q 'feedback_list' `` – the entry sits in the 0.29.0 section.
  - **SATISFIES**: SC03

- **TI08** The package size targets and the per-file limit are re-measured after the change. Every touched package passes or carries a reviewed exception note.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_core`, `dartclaw_runtime` and `dartclaw_cli` within target. `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes.
  - **SATISFIES**: SC04

DECIDED: The CLI marks its task reviews with the body field `"surface": "cli"`, as it already marks workflow starts, and an unmarked API call is `api` – a per-client principal on API tokens would replace the marker.
DECIDED: A `task_review` call is kind `agent` whenever it runs in a turn, an admin's own chat turn included, because the agent writes the feedback text: FR1 gives tool calls `agent` or `mcp`, and `admin` would hand agent-written text to the proposer (Product rule 2). Its surface is the turn's channel type, else `mcp`. Its id is the turn's sender id, else the caller's `authorityId`.
DECIDED: Channel rows carry no display name, because `ChannelReviewHandler` forwards none – a need for names in the inbox or metrics would add one to that typedef and to the Google Chat webhook.
DECIDED: An executor auto-accept whose row cannot be written goes through the executor's existing failure handling (failed or retried, with the error in its summary) instead of staying `running`, since no person is there to retry it – a rule that it must stay `running` would need an executor recovery path.
DECIDED: Every workflow child task's automatic accept writes a `system` row, one per child task per run, as the story scope says. Story S08 counts only human rows as interventions – a volume concern would drop child-task rows and leave the run's gate rows as its record.
DECIDED: `feedback_list` is ungated like `task_list`, bounded at 200 rows with a default of 50, takes ISO-8601 times only (relative times stay CLI-side), and registers whatever the store, like the thread-binding tools – team deployments needing a reader scope would gate it under 0.30's reader model.
DECIDED: `resolver` becomes required on the review service seams that story S01 left nullable, because every caller now has one and the NFR allows no review without a row – executing story S02 before every S01 caller exists would leave it nullable.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before story S01 runs, and this story writes its entry into that section, adding no section or version pin. If the top section is not `0.29.0` when this story runs, it stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **Review-feedback names and test seams are fixed by S01**: S01 shipped `ReviewFeedback`, `ReviewFeedbackResolution`, `ReviewResolver`, `ReviewResolverKind` (exported from `dartclaw_core`) and a plain, non-`final` `ReviewFeedbackRepository`, so tool tests can substitute a recording fake. `packages/dartclaw_runtime/test/task/task_review_test_support.dart` holds a shared `FeedbackRecordingTaskService` and `FakePrCreator.callCount`. Rationale: the names only became concrete in S01's execution. Interpretation: reuse these seams rather than add a second fake. Traced from: S01. Date: 2026-11-26.
- **Package rules live in `AGENTS.md`, not `CLAUDE.md`**: `packages/dartclaw_core/CLAUDE.md` only imports `@AGENTS.md`; the bullets this FIS assigns to `CLAUDE.md` go in `packages/dartclaw_core/AGENTS.md`. Rationale: the FIS predates the `CLAUDE.md`→`AGENTS.md` split. Interpretation: edit `AGENTS.md`, and run any `CLAUDE.md` grep proof over both files. Traced from: S01 (DRIFT). Date: 2026-11-26.

## Implementation Observations

- ASSUMPTION: A channel card click that names no channel type or no sender is refused with `ChannelReviewError` instead of reviewed, because its row could not say who resolved it (ADR-054: no defaulted resolver) – a requirement to accept sender-less clicks would need a resolver id rule for them.
- ASSUMPTION: `buildAutoAcceptCallback`'s `reviewTask` now takes the action, trigger and resolver, so the callback itself owns `'accept'`, `'auto_accept'` and `systemReviewResolver` (the FIS says the callback "reviews with the `system` resolver it owns") – nothing would change it short of moving the resolver back into the wiring closure.
- ASSUMPTION: The one row builder, `taskReviewFeedback`, is a top-level function in `task/task_review_service.dart` (not exported from the barrel), and the executor imports it from there – a rule that row builders live beside the resolvers would move it to `review_resolvers.dart`.
- ASSUMPTION: The executor's append-failure test runs on an in-memory transactor that restores the task rows when a transaction throws (`_RollbackTransactor` in `task_executor_test.dart`), because the in-memory store has no rollback; PostgreSQL's own rollback of a failed append is S01's live test – a requirement to prove it on PostgreSQL here would add a live executor test.
- TI02's shared parser was already on the branch: S04 moved it to `api/api_helpers.dart#parseSurfaceMarker` for task creation and workflow starts; the review route reuses it.
- `FeedbackRecordingTaskService` now records every transition whose trigger is not the executor's `system` (it recorded `user` only), so the channel, tool and auto-accept paths are observable through the same seam; `RecordingReviewFeedbackRepository` was added beside it for the tool and executor suites.
- Documents outside the impact ledger changed because the change makes them wrong otherwise: `docs/guide/web-ui-and-api.md` (the review endpoint's `surface` marker and 500), `docs/guide/governance.md` (how an empty `admin_senders` records card clicks), `dev/state/PROMPT-SURFACES.md` (one row for the new tool definition file).
- Deferred to plan-final verification: the full tier, `mise check-full` (`--no-full-tier`), and the PostgreSQL live suites, `bash dev/tools/postgres_contract.sh` – this story changes no SQL; the live review-feedback suites (`task_service_review_feedback_postgres_live_test.dart`, `review_feedback_postgres_live_test.dart`) exercise the unchanged `TaskService.transition(feedback:)` seam and the web path this story only re-sources its resolver for.
- NOTICED BUT NOT TOUCHING: `CHANGELOG.md`'s `## [0.29.0]` section carries two consecutive `### Changed` headings (from the S01 and S04 merges). Collapsing them here risks a merge conflict with S05's parallel entry; the plan run should merge them once.
- NOTICED BUT NOT TOUCHING: `apps/dartclaw_cli/tool/seed_visual_profile.dart` spells its own `admin`/`web` `ReviewResolver` literal rather than `webReviewResolver`; S05 seeds in the same file in parallel, so the one-line swap is left for after the merge.
- Reviewed: one fresh reviewer (`andthen:review --quick --fix --auto`, against this FIS and the Chain Attestation) over the 43-path story diff found no defect against OC01/OC02, S01–S11 or SC01–SC04 and raised three LOW findings. Fixed in the repair round: F1, the `review_feedback_tool.dart` export moved into alphabetical order in `mcp_exports.dart`. Notes: F2, the attested +439 covered 15 files while the reviewer's 12-file set counts +327 (no failures either way); F3, no test pins that the real `TaskWiring` passes `config.governance.adminSenders`, and the sender-less card refusal was untested. The implementer then added a focused test for the sender-less refusal. Still open: the `TaskWiring` admin-list wiring has no test of its own (verified by reading both call sites). The reviewer reran format, analyze, the story suites, the canonical and CLI tests, `arch_check` and the per-file limit, all green.

#### DRIFT

- spec-stale: TI07's first Verify greps `packages/dartclaw_runtime/CLAUDE.md` and `packages/dartclaw_core/CLAUDE.md`, which only import `AGENTS.md`; per the Discovered Requirement the bullets went into the two `AGENTS.md` files and the grep was run over them (7 of 7) | Stale targets: this FIS | –
- spec-stale: TI02 says to move `workflow_routes.dart#_parseSurfaceMarker`; S04 had already moved it to `api_helpers.dart#parseSurfaceMarker`, which this story reuses ("reuse it if it is already on the branch") | Stale targets: this FIS | –
- spec-stale: § Constraints & Gotchas' uncommitted-edits constraint no longer holds (first Discovered Requirement); files were committed whole by path | Stale targets: this FIS | –
- Note: review round 2 finding 18 closed "Still open": `task_wiring_test.dart` drives `TaskWiring.reviewHandler` (both the pre-server build and the push-back rebuild) over `StorageWiring`'s new `reviewFeedbackRepositoryFactory`, and `service_wiring_run_approvals_test.dart` drives the gate control through the extracted `wireRunControl`; each fails with its site's list replaced by `const []`.
