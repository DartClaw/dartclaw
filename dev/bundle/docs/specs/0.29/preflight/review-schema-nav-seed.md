# 0.29 preflight: review resolutions, schema, navigation, seed, size limits, read surfaces

Written 2026-11-20 17:43 CET. Read-only survey of `dartclaw-public`. The checkout is on `feat/0.29` at `93b2df644`,
one commit past `v0.28.1` (`7f3b80fba`). That commit only touches `packages/dartclaw_kernel/lib/src/safe_process.dart`.
The working tree has uncommitted container-isolation edits (CLI init/serve, kernel config, runtime container and
wiring files, `settings_surface.dart`). None of them touch the files cited below except `service_wiring.dart` and
`security_wiring.dart`, which are cited only for size. Paths are relative to `dartclaw-public/` unless stated.
"Inferred" marks a conclusion I did not read directly in code.

---

## 1. Review resolutions (FR1)

### 1a. Task review: every path

Every human, tool and `completionAction` path goes through `TaskReviewService.review` →
`_reviewUnlocked` (`packages/dartclaw_runtime/lib/src/task/task_review_service.dart:155-157, 182-375`). The service
takes `(taskId, action, comment, trigger)` and nothing else, so no resolver identity gets past it.

| Surface | Entry | Call into the service | Resolver identity at entry | Where it is dropped |
|---|---|---|---|---|
| Web UI (HTMX form) | `POST /tasks/<id>/review`, `TasksPage` declared route `web/pages/tasks_page.dart:64`, handler `:90-99` | `TaskActionService.review` → `reviewService.review(..., trigger: 'user')` (`task/task_action_service.dart:99-108`) | Authenticated web session only. No principal is passed. | No identity exists beyond `trigger: 'user'` |
| HTTP API | `POST /api/tasks/<id>/review` (`api/task_routes.dart:123-133`) | Same `TaskActionService.review`, `trigger: 'user'` | Bearer token only | Same |
| CLI | `dartclaw tasks review <id> --action … --comment …` (`apps/dartclaw_cli/lib/src/commands/tasks/tasks_review_command.dart:20-40`) | Posts to `/api/tasks/<id>/review`, so the API path | Nothing marks the request as CLI. The API client sends only `accept`, `content-type` and `authorization` (`packages/dartclaw_client/lib/src/dartclaw_api_client.dart:221-225`). | CLI, web and API all arrive as `'user'` and cannot be told apart |
| Google Chat card | `CARD_CLICKED` `task_accept` / `task_reject` (`packages/dartclaw_google_chat/lib/src/google_chat_webhook.dart:302-328`) | `reviewHandler(taskId, action, channelType: 'googlechat', senderId: user.name)`, then `adminGatedReviewHandler` (`task/channel_review_gate.dart:57-74`), then `channelReviewHandler` (`task_review_service.dart:149-151`) | `channelType` and `senderId`. The display name is in the payload but is not forwarded for task review. Run approvals do forward it (`google_chat_webhook.dart:395`). | Dropped at `task_review_service.dart:150-151` (the PRD's citation is correct). The gate's audit entry does keep the sender (`channel_review_gate.dart:24-44`). |
| Slack, WhatsApp, Signal | None. No task-review buttons exist outside Google Chat (`rg task_accept` matches only Google Chat). Push back has no button on any channel. | – | – | – |
| MCP `task_review` tool | `TaskReviewTool._review` (`mcp/task_tools.dart:142-200`) | `_reviews.review(taskId, action, comment: feedback, trigger: 'agent_tool')` (`:180`) | `McpCallerContext.turn` (`TurnProvenance`: surface, `channelType`, `senderId`, `delegated`), plus `authorityId` and `deployment` (`mcp/mcp_server.dart:59-84`). A chat turn passes only for an admin sender. A delegated turn is refused. A web-chat turn or a turn-less external client is not gated (`task_tools.dart:508-534`). | Dropped at `task_tools.dart:180`. Only the audit entry keeps it. |
| `tasks.completionAction: accept` | `buildAutoAcceptCallback` (`runtime/task_wiring.dart:15-45`), wired at `:244-246` | `review(taskId, 'accept', trigger: 'auto_accept')` | None (system) | – |
| `reviewMode: auto-accept` (task config) and `worktree-only` without a worktree | `TaskExecutor`: `postCompletionStatus` (`task/task_config_view.dart:44-51`), then `_tasks.transition(task.id, postStatus, trigger: 'system')` (`task/task_executor.dart:752, 908`) | **Bypasses `TaskReviewService` entirely.** It is a direct `running → accepted` transition. | None | – |
| Workflow child tasks | `workflow_task_factory.dart:192` always sets `reviewMode: 'auto-accept'` | The same executor bypass | None | – |

### 1b. Task review: DB writes, transactions, git order (`_reviewUnlocked`)

1. Execution-surface check, for non-`user`/`channel` triggers on worktree tasks (`:224-260`). It reads git diffs.
   On a hold it writes `configJson` with `_tasks.updateFields` (its own write) and returns with no transition.
2. **Git side effects before the status transition** (`:267-299`):
   - Project-backed accept (`_handleProjectAccept`, `:381-427`): `git add -A`, `git commit`, `git diff` verify,
     **push**, then the **PR create** or branch artifact (a `task_artifacts` insert, `:507-527`), then worktree
     cleanup (`:412`). All of this happens before the transition.
   - Local accept: `MergeExecutor.merge` (squash or merge into the base ref). On a conflict it writes the
     `conflict.json` artifact and returns with no transition.
3. Transition: `_tasks.transition(...)` (`:306-312`). Push back passes the new `configJson` (`pushBackCount`++ and
   `pushBackComment`, `_withPushBackComment` `:618-624`) in the same row update.
   - `TaskService.transition` (`task/task_service.dart:200-250`) → `_persistTransition` (`:444-483`). This is
     `tasks` `updateIfStatus` (optimistic, by status). It is wrapped in `ExecutionRepositoryTransactor.transaction`
     **only when the agent execution changes** (`:457-475`). Otherwise it is a bare single-row update.
   - **After** the commit, and outside any transaction: `task_events` `statusChanged` (`:236`, through
     `TaskEventRecorder._record`, `task/task_event_recorder.dart:137-150`), then the EventBus fire.
4. Push back only: `task_events` `pushBack` with the comment (`task_review_service.dart:317`). This is a separate
   insert after the transition. Then the best-effort `PushBackFeedbackDelivery` (`:318-328`).
5. Accept or reject: worktree cleanup **after** the transition (`:331-346`).

The reject comment is accepted as an argument but never persisted. The push-back comment is consumed by
`TaskConfigView.pushBackComment` (`task/task_executor_helpers.dart:143-145`) and cleared by `_clearPushBackComment`
(`:258-262`, called at `task_executor.dart:762`).

**Transaction mechanics that constrain FR1.** `PostgresBackend.transaction` binds reentrant calls on the owning
backend through a zone value (`packages/dartclaw_core/lib/src/storage/postgres_backend.dart:155-180, 244-246`).
Nested transactions throw `NestedTransactionError` (`packages/dartclaw_kernel/lib/src/database_backend.dart:28-36`).
All task, run, event and turn repositories share the one `backend` (`runtime/storage_wiring.dart:316-340`). The
feedback insert can therefore join the transition's transaction, but **only if it runs inside the same
`transactor.transaction`**. Opening a second one around `_persistTransition`'s existing one would throw.
`_persistTransition` would need to always open the transaction when a feedback row is present (inferred design).

**Standalone mode** (`workflow --standalone`) wires a `FileExecutionStore` instead of PostgreSQL
(`runtime/storage_wiring.dart:276-277, 404-420`; ADR-060 clause 7). `TaskService`, `TaskEventService.file` and the
transactor are file-backed there. A PostgreSQL-only feedback table has no standalone writer, so it needs a file
variant or a stated exclusion (open).

### 1c. Workflow approval gate: every path

All human resolutions end in `WorkflowService.resume` / `cancel` / `requestChanges`
(`packages/dartclaw_workflow/lib/src/workflow/workflow_service.dart:366-374, 560-565, 646-651`), serialized per run
by `_withRunLock`.

| Surface | Entry | Path | Resolver identity |
|---|---|---|---|
| Web UI and HTTP API (and connected CLI `workflow resume` / `cancel`) | `POST /api/workflows/runs/<id>/resume`, `/cancel`, `/request-changes` (`runtime/lib/src/api/workflow_routes.dart:127-196`). The web template posts to the same API (`templates/workflow_detail.html:51, 63`). The connected CLI calls it through `ApiWorkflowConnection` (`apps/dartclaw_cli/lib/src/commands/workflow/api_workflow_connection.dart:52-79`). | `WorkflowRunControl.resumeFromWeb` / `cancelFromWeb` / `requestChangesFromWeb` (`runtime/lib/src/task/workflow_run_control.dart:181-215`), then `_resolve` (`:241-360`) | `WorkflowApprovalSource.web`. The audit principal is `'owner'` (`:89`). No sender. CLI is indistinguishable from web. |
| Slack buttons and modal | `slack_run_approval.dart:110-118, 175-183` builds `ChannelRunApprovalRequest(senderId, senderDisplayName, channelType: 'slack', nonce, post id)` | `ChannelWiring` forwards (`runtime/channel_wiring.dart:108-119`), bound at `runtime/service_wiring.dart:806`, to `WorkflowRunControl.handleApproval` (`:108-168`) | `source: button`, `senderId`, `displayName`, `channel`. The admin gate applies. |
| Google Chat buttons | `google_chat_webhook.dart:297-300, 388-396` | Same `handleApproval` | Same |
| MCP `workflow_resume`, `workflow_cancel`, `workflow_request_changes` | `mcp/workflow_run_control_tools.dart:16-122` | `resumeFromTool` / `cancelFromTool` / `requestChangesFromTool` → `_fromTool` (`:217-239`) | `source: tool`, the turn's `channelType` and `senderId`. **A turn-less caller, a web-chat turn (no `channelType`) or a delegated turn is refused with `needsChatTurn`** (`:219-235`). So an external MCP client or an agent's own decision cannot resolve a gate today. |
| Standalone CLI | `workflow resume --standalone` calls `service.resume(runId)` (`apps/dartclaw_cli/lib/src/commands/workflow/workflow_resume_command.dart:55-66`). `workflow cancel --standalone` calls `service.cancel(runId, feedback:)` (`workflow_cancel_command.dart:55`). | Directly on `WorkflowService` with **resolver `null`**. No run control, no audit. | None |
| CLI request changes | **No CLI command exists**, connected or standalone (`rg requestChanges apps/dartclaw_cli` is empty) | – | – |
| `workflow.approvals: auto` | `approval_step_runner.dart:117-157`. The gate is never opened. It writes context `approval.status=approved` plus the `_approval.auto_resolved.<step>` key through `repository.updateOwned`, then fires `WorkflowApprovalResolvedEvent`. | Not through `WorkflowService` | None (policy) |
| `auto` / `autoOnStall` on a `needsInput` outcome | `step_dispatcher.dart:477-497` | Not an approval-gate step. It auto-resolves a stalled agent step and fires `WorkflowApprovalResolvedEvent`. | None. Whether this counts as a "gate" row is open. |
| Approval timeout (a fourth outcome) | Two writers: the in-process timer in `approval_step_runner.dart:196-209` (context `timed_out`, `repository.update`, then `cancelRun`), and the rehydrated timer `WorkflowService._expireApprovalTimeoutLocked` (`workflow_service.dart:1440-1475`) | Neither goes through `_recordApprovalResolution` | None |

**Choke points in `WorkflowService`:**
- Approve and reject: `_recordApprovalResolution` (`workflow_service.dart:1265-1320`), called from `_resume:400-407`
  and `_cancel:590-599`.
  - It writes `$step.status`, `$step.approval.status`, `$step.approval.resolved_at`, the reject `feedback`
    (overwritten each round) and the consumed `_approval.interaction` (`WorkflowApprovalResolution{approved,
    changesRequested, source, senderId, displayName, at}`).
  - It writes in **one** `_repository.update(updatedRun, expectedStatus, expectedUpdatedAt)` (`:1306`), then
    `persistWorkflowContext` (a **file** in the data dir, `:1309`), then fires the event.
  - The status change is a **second, separate write**. Approve does `_repository.update(running)` (`:445`). Reject
    does `_repository.transitionStatus(cancelled)` (`:602-607`).
- Request changes: `_requestChanges` (`:683-765`) does the context and status change in **one**
  `_repository.update` (`:740`), then the context file (`:743`), then the event (with `revision`, `maxRevisions`).
- The transactor is reachable: `WorkflowPersistencePorts.executionRepositoryTransactor` (`workflow_service_deps.dart:19`).
  It is null for `lifecycleOnly`.
- Git side effects all run **after** the record:
  - Approve: `_spawnExecutor` (`:457`); execution-surface delivery uses `workflowApprovedCandidateKey` later.
  - Reject: cancel child tasks (`:624-634`), then `_invokeWorkflowGitCleanup` (`:635`).
  - Request changes: the executor re-enters the revise step (`:763`).
  - Timeout: git cleanup after.
- A row written inside the `_repository.update` transaction at `:1306` (approve and reject) or `:740` (request
  changes) meets "commits with the run-context update". The reject path's later `transitionStatus` stays separate,
  as it is today.

**Resolver identity drop for gates.** `WorkflowRunControl._resolve` receives `channel` but builds
`WorkflowApprovalResolver(source, senderId, displayName)` without it (`workflow_run_control.dart:285`;
`workflow_approval_interaction.dart:30-42`). `WorkflowApprovalResolution` has no channel type either (`:45-73`). The
channel type survives only on the interaction's `WorkflowApprovalPost.channelType` (`:97-108`) and in the audit
entry. `WorkflowApprovalSource` has only `button`, `tool` and `web` (`:18-27`). There is no `cli`, `mcp` or `system`.

### 1d. One choke point per kind?

- **Gate: yes for human resolutions, no for automatic ones.**
  - `WorkflowService._recordApprovalResolution` plus `_requestChanges` cover web, API, connected and standalone CLI,
    Slack, Google Chat and tools, because run control and the standalone CLI both end there.
  - `workflow.approvals: auto` (`approval_step_runner.dart:118`), the two timeout writers, and optionally the
    `needsInput` auto-resolve each need their own append, or a shared helper they all call.
- **Task: there is no single choke point.**
  - `TaskReviewService._reviewUnlocked` covers web, API, CLI, Google Chat, MCP and `completionAction: accept`.
  - `reviewMode: auto-accept`, including every workflow child task, transitions straight through
    `TaskService.transition` from the executor.
  - `TaskService.transition` / `_persistTransition` is the one place every status change commits. The cleanest
    single seam (inferred) is a feedback argument on `TaskService.transition` that `_persistTransition` writes in its
    transaction. `TaskReviewService` would pass it, and the executor would pass a `system` row, or none if
    auto-accept is ruled out of scope.

### 1e. Other identity facts that bear on the resolver kinds

- `GovernanceConfig.isAdmin` returns `true` for every sender when `governance.admin_senders` is empty
  (`packages/dartclaw_kernel/lib/src/governance_config.dart:56-59`). Every channel path refuses non-admins
  (`channel_review_gate.dart:63-72`, `workflow_run_control.dart:270-276`, `task_tools.dart:508-534`). So a
  successful channel resolution is always by an "admin" sender, and the PRD's `channel` kind (another channel sender)
  is unreachable today.
  - With an empty list, no sender is "the sender configured as the administrator's chat identity". By the letter of
    FR1 every chat resolution would then be `channel`, and FR3 (reads `admin` only) would ignore all chat feedback.
    This needs a decision.
- `workflow_resume` and its sibling tools only succeed on a live, non-delegated chat turn with an admin sender. The
  resolver is therefore the human chat sender, not "an agent or MCP client" (FR1 resolver-kind bullet 3). `task_review`
  is the only tool reachable by a turn-less external client (`deployment`) or a web-chat turn. That is where `mcp` and
  `agent` actually apply.
- The guard audit log already records most of these decisions with channel, peer and principal. These are
  `TaskReviewGate` button and tool entries, and `RunApprovalGate` entries for every hook (`channel_review_gate.dart`,
  `workflow_run_control.dart:362-385`). Web task reviews are not audited. The audit log is file-based and never
  throws (`packages/dartclaw_kernel/lib/src/guard_audit.dart:142, 232-260`). It is a parallel record of who resolved
  what, but not a store FR1 can transact with.

---

## 2. Schema gate and admitted transitions

**Mechanism** (`packages/dartclaw_core/lib/src/storage/postgres_schema_gate.dart`):
- `prepare`:
  - On an empty namespace it runs `_bootstrap` (`:124-128, 179-204`). That is every
    `SchemaIdentity.tasks.bootstrapStatements` in one transaction, with `workflow_step_executions` reordered after
    `tasks` for its FK, plus the memory and conversation chunk tables with `content_tsv`, and the marker table with
    epoch 1.
  - Otherwise it runs `_validate(admitLegacyOrigin: true)` (`:130`).
- `_validate` (`:138-161`):
  - `_differences` compares only the **required** tables, columns and indexes (`:286-361`). Extra tables, columns and
    indexes are ignored, which is the stated contract at `schema_identity.dart:52-55` and is pinned by
    `[contract:schema.orphan_column_tolerance]`.
  - If the epoch is current and the **only** difference is `missing column workflow_runs.origin_json`, it calls
    `_addOriginColumn` (`:163-168`): one transaction that runs the `ALTER`, then re-runs `_validate` with
    `admitLegacyOrigin: false` against the transaction handle before commit.
  - Every other shape throws `SchemaIncompatibleException`. Its `action` text is chosen by whether the shape is the
    legacy one (`:152-160`).
- `validateCurrent` (read-only callers) never transitions (`:134-136`).
- **The expected schema is hand-declared, not generated.** `schema_identity.dart` holds three parallel lists for the
  task store:
  - `_taskTables` (`SchemaTable` / `SchemaColumn` with type, `notNull`, `defaultValue`, `primaryKey`, `:86-211`)
  - `_taskIndexes` (`SchemaIndex`, `:213-235`)
  - `_taskBootstrap` (CREATE statements, `:237-293`)

  `schema_identity_test.dart:5-49` pins that the lists agree: one CREATE TABLE per table, one CREATE INDEX per index,
  index columns exist, no SQLite syntax. Column types map `INTEGER`→`bigint` and `TEXT`→`text`
  (`postgres_schema_gate.dart:423-429`). Timestamps are TEXT ISO strings throughout. `task_events.details` is TEXT
  JSON.
- **Recorded decision.** The admitted transition lives in **ADR-045's 0.28 amendment**
  (`dev/adrs/045-pluggable-database-backend.md:5, 301-309`), not in ADR-060. ADR-060 clause 6 only forbids an ORM or
  a generic migration framework (`060-postgresql-only-storage.md:44-46`). ADR-045 says "There is no ordered version
  stream, history table, **transition chain**, migration runner …" and "Admit **one** bounded transition from the
  released-0.27 … schema" (`:303-305`).

**Tests that pin the schema:**
- `packages/dartclaw_core/test/storage/postgres_schema_gate_live_test.dart` (tag `integration`; needs
  `DARTCLAW_TEST_POSTGRES_URL`, `postgres_live_support.dart:14`).
  - It covers fresh bootstrap, exact reopen as read-only, the rollback of every bootstrap prefix, and refusals. The
    group "released 0.27 workflow run transition" (`:161-300`) covers:
    - the transition applies once, leaves the marker and rows untouched, and a second prepare writes nothing;
    - every other shape refuses without mutation, including "legacy plus another missing table" (`DROP TABLE kg_facts`);
    - `validateCurrent` refuses the legacy shape and names `dartclaw serve`;
    - a fault at every statement position rolls back and a retry converges;
    - a failure in the post-ALTER revalidation rolls back.
  - `_prepareLegacyStore` builds the legacy shape by preparing the current schema and dropping the column (`:327-340`).
- PostgreSQL contract suite: `packages/dartclaw_core/test/storage/contract/` (`database_backend_contract.dart`,
  `schema_contract.dart`, `repository_contract.dart`, `postgres_backend_contract_test.dart`).
  - Its groups are registered in `contract_groups.json`, which lists `schema.*` and `repository.<name>` per repository.
  - `dev/tools/contract_groups_check.dart:10-26` fails on missing, unregistered or unexpected groups. It runs through
    `bash dev/tools/postgres_contract.sh`, part of the CI-equivalent gate (`dev/guidelines/KEY_DEVELOPMENT_COMMANDS.md:150-162`).
  - The contract's refusal mutations drop `goals`, `goals.max_tokens` and `idx_tasks_status`
    (`postgres_backend_contract_test.dart:74-76`), so they do not collide with new tables.
- Also touching the gate: `packages/dartclaw_runtime/test/runtime/storage_wiring_tasks_gate_test.dart`,
  `apps/dartclaw_cli/test/commands/postgres_sanctioned_clients_live_test.dart`, and the seed live test, which calls
  `prepare`.

**What four tables plus a backfill from `task_events` would need** (inferred design from the mechanism above):
1. Add four `SchemaTable`s, their `SchemaIndex`es and CREATE statements to the three `schema_identity.dart` lists.
   - Fresh stores then bootstrap them, and `schema_identity_test` checks that the lists agree.
   - The PRD's data list is five things: feedback, proposal, held-back pattern, **watermark per project**, and
     scheduled-job run. "Four tables" means the watermark goes in a column or row of another table. That choice is open.
2. Admit the 0.28.1 shape in `_validate`. The condition is: current epoch, and the difference list equals exactly the
   new tables' `missing table <t>` lines plus each new index's `missing or mismatched index <i>` line.
   - `_differences` `continue`s past a missing table, so its columns are not listed, but its indexes are (`:298-301, 346-358`).
   - The transition runs `CREATE`s, then the backfill, then re-validates inside one `backend.transaction`, mirroring
     `_addOriginColumn`.
   - The action text at `:156-159` needs a branch for the new shape.
3. Decide the 0.27 shape: origin plus the new tables missing. Today that refuses, as "legacy plus another missing
   table" does (live test `:191-192`). Keeping 0.27 upgradeable means admitting a second exact shape, which is what
   ADR-045 calls a chain. Dropping it means 0.27 stores must go through 0.28.x first.
   - **ADR-045 needs an amendment either way.** Its text says one transition and no chain. The PRD says "0.30 chains
     after it".
   - 0.30 adding its own tables makes 0.30's gate admit both the 0.28.1 shape and the 0.29 shape (inferred).
4. Backfill SQL, run once because the transition only fires while the tables are absent:
   `INSERT INTO <feedback> SELECT … FROM task_events e LEFT JOIN tasks t ON t.id = e.task_id WHERE e.kind = 'pushBack'`.
   - Comment: `(e.details::jsonb)->>'comment'`. Time: `e.timestamp` (TEXT ISO). Project: `t.project_id`.
   - Resolver kind `unknown`. Use a deterministic id, for example derived from `e.id`.
   - Use a `LEFT JOIN`, because tasks can be deleted.
5. **No FK with `ON DELETE CASCADE` to `tasks` or `workflow_runs`.** Terminal tasks are deletable, and a cascade would
   delete feedback rows, which breaks append-only and the "deleted run" edge case (inferred).
6. Add fault-injection tests mirroring the 0.27 group (every statement position, revalidation failure, a repeat
   prepare writes nothing, refused near-miss shapes). Add a `repository.<name>` contract group per new repository and
   register it in `contract_groups.json`.
7. Downgrade: ADR-045 notes that an older binary still opens a transitioned store because extras are tolerated
   (`:305`), so a 0.28.1 binary would open a 0.29 store (inferred from the tolerance rule).

---

## 3. Navigation and pages (FR5, FR6)

**Registration.** `registerSystemDashboardPages` (`packages/dartclaw_runtime/lib/src/web/system_pages.dart:31-144`)
registers pages in this order:
- Health (`showHealth`), Settings, Memory (`showMemory`), Knowledge, Timeline, Scheduling (`showScheduling`)
- Tasks (`showTasks`, default true), Projects (if a project service exists), Workflows (`showWorkflows`, default false)

Two call sites exist: `server_deps.dart:280-320` and `web/web_routes.dart:127-147` (the latter when no registry is
injected). Both pass `showTasks: visibility.showTasks` and `showWorkflows: workflowService != null`.
- `visibility` comes from `computeSidebarFeatureVisibility` (`web/sidebar_feature_visibility.dart:7-33`).
  `showTasks` there is `_hasConfiguredTaskEntryPoints(config)`, or `hasTaskService` when no config is present.
- FR5's "existing visibility rules" are therefore this function plus `workflowService != null`.
- `PageRegistry` is an ordered `LinkedHashMap` (`web/page_registry.dart:8-81`). `navItems()` emits
  `(label: title, href: route, active, navGroup, icon)` for every page that does not implement
  `DashboardNavigationExclusion`.
- `KgTimelinePage` implements that exclusion (`web/pages/kg_timeline_page.dart:13`), so Timeline is **not** in the
  nav today. The visible System order is Health, Settings, Memory, Knowledge, Scheduling, **Tasks (6th)**, Projects,
  **Workflows (8th)**, which matches the PRD's evidence.
- Every built-in page returns `navGroup => 'system'` (health, settings, memory, knowledge, scheduling, tasks,
  projects, workflows).
- `DashboardPage` (`web/dashboard_page.dart:24-50`) has `route`, `declaredRoutes`, `title`, `icon` and `navGroup`.
  Its doc says only `system` and "other groups render under Extensions". There is no order field.

**Sidebar** (`templates/sidebar.dart:50-252`, `templates/sidebar.html`):
- `navItems` splits into `system` (a collapsed `<details class="sidebar-system-menu">`, `sidebar.html:299-318`) and
  everything else (an "Extensions" `<nav>`, `:289-297`), both inside the footer. There is no third group, so a "Work"
  group needs a new branch in `sidebar.dart:75-76` and a new block in `sidebar.html` above "Chats" (`:182-183`).
- The rail order today is:
  - scope and view controls with the conversation-inbox filter menu (`:25-79`)
  - the "N waiting on you" attention button for **conversations** (`:89-94`)
  - Pinned main session, then channels
  - Running tasks (`#sidebar-running`, `:148-165`) and running workflows (`#sidebar-workflows`, `:167-180`)
  - Chats, settled, drafts, archive, projects
  - footer nav
- `tasksEnabled` goes to the `data-tasks-enabled` attribute that turns on the JS task SSE. It is computed in
  `server.dart:510, 524` as `taskService != null && eventBus != null`.
- **Badges** are injected by label-string match:
  - `item.label == 'Tasks'` → `<span id="tasks-badge">`
  - `'Workflows'` → `#workflows-badge` (`sidebar.dart:211-216`)

  Renaming or moving those entries must move these hooks.

**What the badges count and what feeds them:**
- `#tasks-badge` shows **tasks in `review` excluding every workflow-owned task** (`isWorkflowOwnedGitTask =>
  workflowRunId != null`, `packages/dartclaw_core/lib/src/task/task.dart:333`). The source is `visibleReviewTasks()`
  in `api/task_sse_routes.dart:53-54`.
  - It is delivered by SSE `GET /api/tasks/events` (the `connected` payload and every `task_status_changed`,
    `:70-121`) and by the `GET /api/tasks/sidebar-state` poll-on-demand fetch (`:56-68`).
  - The client is `static/controllers/dc_tasks_controller.js:55-97, 439-447`.
- `#workflows-badge` is **not a server count.**
  - It is a client-side counter incremented on each `workflow_sidebar_update` with `notification: true`, which is
    sent on terminal run status changes (`task_sse_routes.dart:209-227`, `dc_workflows_controller.js:13-38`).
  - It resets when `/workflows` is visited and is not persisted. No badge counts runs in `awaitingApproval`.
- So FR5's "Waiting on you" count (tasks in review **including** child tasks, plus runs awaiting approval) has no
  existing server source. It needs a new count in the sidebar-state and SSE payloads, recomputed on
  `WorkflowRunStatusChangedEvent` as well (inferred).

**Existing list pages:**
- `/tasks` (`web/pages/tasks_page.dart:255-345`):
  - It loads **all** tasks (`taskService.list(status:)`), with a `?status=` filter and an `?include=workflow` toggle
    for child tasks. Paging is client-side, if any (not checked).
  - It runs one `taskEventService.listForTask` per task (an N+1, `:284-289`) and has a project column. It is not paged.
  - Live update: SSE `task_status_changed` triggers `refreshTasksPageContent()`, which refetches the page with
    `HX-Request` and swaps `#tasks-content` (`dc_tasks_controller.js:96-98, 532-547`).
- `/workflows` (`web/pages/workflows_page.dart:81-185`):
  - It loads **all** runs (`workflowService.list(status:, definitionName:)`), sorts them in Dart, and loads **all
    tasks** for step progress.
  - Its filters are `?status=` and `?definition=`. The status options are `all, running, paused, completed, failed,
    cancelled` (`:149`). **`awaitingApproval` and `pending` are not offered.**
  - It is not paged, and the list has no live update. Only the run detail page subscribes to
    `/api/workflows/runs/<id>/events` (`dc_workflows_controller.js:40-110`). The list only resets the badge.
- Repository list APIs take only a status and a definition (`WorkflowRunRepository.list`,
  `dartclaw_workflow/lib/src/workflow/workflow_run_repository.dart:14`) or a status (`TaskService.list`). None takes
  a limit, offset or time range.
- Paging prior art elsewhere:
  - cursor paging in `api/session_inbox_routes.dart:37, 55` (`next_cursor`)
  - page-number paging in `audit/audit_log_reader.dart:14-91` (Health audit, `?page=`)
  - offset paging in `api/trace_routes.dart:66-70`

**Terminology clash (contradiction).** "Waiting on you" is already the conversation-inbox filter and attention count
(`sidebar.html:45-48, 89-94`, backed by Attention Events, `UBIQUITOUS_LANGUAGE.md:117`). FR5 reuses the label for
tasks and runs with a different source.

---

## 4. Seed and visual checks (FR9)

- `apps/dartclaw_cli/tool/seed_visual_profile.dart`:
  - `main` (`:11-37`) loads the profile config, opens PostgreSQL, runs `PostgresSchemaGate.prepare`, then
    `seedVisualProfile`.
  - The seed (`:42-164`) runs in **one** `DatabaseExecutionRepositoryTransactor.transaction` and inserts:
    - 3 standalone tasks (accepted, failed, review), each with an `AgentExecution` and a session id (`:224-255`)
    - 3 workflow runs from embedded built-in definitions (`:267-356`). They are `completed` (implement-story),
      `failed` (code-review) and `awaitingApproval` (implement-prd at `plan-approval`, with pending approval
      context, `:166-205`).
    - 5 step tasks with `WorkflowStepExecution`s
    - document artifacts pointing into the profile data dir
  - It seeds **no** turns, `task_events`, `configJson` origins, project ids, review rounds or schedule records.
    Tasks are built with `.transition()` in memory, so no `statusChanged` events exist and FR2's start→accepted has no
    input.
- **Idempotency:**
  - Fixed UUIDs. Existence is checked per fixture with `tasks.getById` (`:88-91`) and `runs.getById` (`:142-147`).
  - An existing fixture is skipped, except that its artifact is re-pointed to the current data dir (`:51-81`).
  - Because the early return skips the whole fixture, **new kinds attached to an already-seeded task would not be
    added to a database seeded by 0.28.1**. FR9's new rows need their own fixed ids and existence checks (inferred).
  - The seed only reaches reused state when `DARTCLAW_POSTGRES_URL` points at a persistent database. Otherwise
    `profiles/postgres.sh:7-42` starts a disposable Docker or Podman PostgreSQL per launch.
- **Live test** `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` (tag `integration`,
  `DARTCLAW_TEST_POSTGRES_URL`) has three tests:
  1. All states, sessions, artifacts, step links and run fields are seeded (`:26-176`).
  2. Reusing PostgreSQL with a fresh profile directory keeps artifacts reachable and a re-seed changes nothing
     (`:179-232`, the idempotency proof).
  3. A missing column rolls back all writes, SQLSTATE 42703 (`:234-251`).

  **It asserts database state only. No page is rendered**, so FR9's "assert each seeded kind renders on its page" is
  new test scope: it needs a server or a page handler in the test (inferred).
- **Visual profile.** Run it with `bash dev/testing/profiles/visual/run.sh` (port 3338,
  `dev/testing/profiles/visual/run.sh:1-64`). The script:
  - copies `profiles/visual/data` to a temp dir (or to `DARTCLAW_VISUAL_DATA_DIR`)
  - starts PostgreSQL through `postgres.sh`
  - runs `embed_assets.dart`, then the seed with `--config` and `--data-dir`
  - runs `serve --dev`

  Profile table: `dev/testing/README.md:24`. The data dir also commits `usage.jsonl` and session fixtures.
- **UI smoke test.** `dev/testing/UI-SMOKE-TEST.md` runs through the `andthen:visual-validation` skill following
  `dev/guidelines/VISUAL-VALIDATION-WORKFLOW.md`. It recommends the **`plain`** profile (`:17-31`), where tasks and
  runs are not seeded. The `visual` profile drives `dev/testing/scenarios/web-ui-visual-smoke-desktop.md` and
  `-mobile.md` (sub-scenarios S1–S9; the task surface is around `:108`). New FR2, FR4, FR5, FR6 and FR8 captures
  belong there and in the smoke test's page list.

---

## 5. Size limits

`dev/tools/loc_target.dart` holds only the rule: `locExceedsTarget(measured, target) => measured * 10 >= target * 11`,
so a check fails at 110%. The targets live in `_libLocCeilings` in `dev/tools/arch_check.dart:152-168`. The checks
count every `.dart` file line under `lib/` except `lib/src/generated/` (`:322-338`). Measured with
`find … | xargs cat | wc -l`, which is approximate within a few lines:

| Package | Target | Fails at | v0.28.1 measured | Headroom at v0.28.1 | Working tree |
|---|---|---|---|---|---|
| `dartclaw_runtime` | 79050 | 86955 | 81353 | ~5600 | 81224 |
| `dartclaw_core` | 32652 | 35918 | 32464 | ~3450 | 32464 |
| `dartclaw_workflow` | 26799 | 29479 | 27337 | ~2140 | 27337 |
| `dartclaw_kernel` | 21444 | 23589 | 21245 | ~2340 | 21221 |
| `dartclaw_cli` (apps) | 14480 | 15928 | 13698 | ~2230 | 13653 |

Runtime, workflow and kernel already measure above their target, but below the 110% failure line. 0.29 and 0.30 each
pass alone under the parallel contract. The merged tree spends both milestones' growth against the same headroom
(inferred risk).

**Exception-note format.** It is a dated comment block above `_libLocCeilings` (`arch_check.dart:5-151`), with lines
of the form `// Reviewed necessity, <date> (<milestone feature>), targets re-measured on the finished tree: <pkg>
<old> -> <new>, …`, followed by one or two sentences naming what each package now owns and that "each has one owner".
Examples: `:132-138` (0.28 run approvals), `:139-145` (request changes). The 0.27 entries use "Milestone rebaseline"
(`:32-40`) and "Package admission" (`:122-125`). The package-count ceiling is 14 under `packages/` (`:171`).

**Per-file limit.** `dev/fitness/test/max_file_loc_test.dart` sets a target of 1500 lines per `lib/src/**/*.dart`
file, failing at 1650. Its allowlist `dev/fitness/test/allowlist/max_file_loc.txt` is empty and has the format
`<relative-path>  # <LOC>; <shrink-target>`. Files the FRs touch are already near the limit:

| File | Lines | Left before 1650 | FR touch |
|---|---|---|---|
| `runtime/lib/src/runtime/harness_wiring.dart` | 1587 | 63 | canonical tool map |
| `runtime/lib/src/runtime/service_wiring.dart` | 1584 | 66 | wiring; also dirty in the working tree |
| `workflow/lib/src/workflow/workflow_service.dart` | 1502 | 148 | gate rows |

`workflow_definition.dart` (1433) and `foreach_iteration_runner.dart` (1432) are close as well.

---

## 6. MCP and CLI read surfaces

**MCP tool.** Example: `ReviewListTool` (`runtime/lib/src/mcp/task_tools.dart:254-293`). It implements
`McpTool` (`packages/dartclaw_core/lib/src/harness/mcp_tool.dart:27-52`) with `name`, `description`, `inputSchema`
(through `toolSchema`), `access` (`McpToolAccess.read`) and `call` (`validateToolArguments`, then `toolJson`). The
result is bounded by the host (`_taskListingMaxLimit`, with a `truncated` flag).
- Caller-aware tools extend `ContextualMcpTool` and implement `callWithContext(args, McpCallerContext)`
  (`mcp/mcp_server.dart:59-96`).
- Adding one touches four places:
  1. the tool class under `runtime/lib/src/mcp/`
  2. `server.registerTool(...)` in `_registerMcpTools` (`runtime/lib/src/runtime/service_wiring_mcp_tools.dart:5-31`,
     a `part of service_wiring.dart`)
  3. the canonical name map `_ownMcpToolCanonicals` (`runtime/lib/src/runtime/harness_wiring.dart:559-590`). It
     throws for an unmapped semantic tool, and own tools are listed literally.
  4. a `CanonicalTool` enum value (`packages/dartclaw_core/lib/src/harness/canonical_tool.dart:55-95`)
- The parallel contract's "MCP tools in their own blocks" applies to items 2 and 3, which both live in files with
  about 65 lines of per-file headroom.

**CLI command with table and JSON.** Example: `TasksListCommand`
(`apps/dartclaw_cli/lib/src/commands/tasks/tasks_list_command.dart:1-59`):
- It extends `ConnectedCommand` and declares its options with `argParser` (filters, `--limit`, `--json`).
- `run() => runConnected((apiClient) async { … apiClient.getList('/api/…', queryParameters: …) … })`.
- `--json` calls `writePrettyJson(writeLine, rows)`. Otherwise it prints a padded header row and rows with
  `truncate(...).padRight(n)`, and "No tasks found." when the result is empty.
- It is registered with `addSubcommand` in `tasks_command.dart:10-18`, and the group with `addCommand` in
  `apps/dartclaw_cli/lib/src/runner.dart:33-53`.
- A connected read command therefore needs an HTTP route in the runtime as well, for example beside
  `api/task_routes.dart`.
- A standalone-capable command follows `StandaloneWorkflowLifecycleCommand`
  (`workflow_cancel_command.dart:7-60`), which opens the file execution store, not PostgreSQL.

---

## Contradictions and corrections to the PRD text

1. **Line citations have drifted**, since the PRD surveyed `90e07272f`:
   - `pushBackComment` overwrite: now `task_review_service.dart:618-624`, not 596-602.
   - The executor's read is at `task_executor_helpers.dart:143-145`; the deletion is at `:258-262` and
     `task_executor.dart:762`.
   - Gate keys: `workflow_service.dart:715-721` (request changes) and `:1283-1301` (approve and reject), not 709-716,
     767 and 801.
2. **FR1 (channel resolver).** `WorkflowApprovalResolution` does **not** receive the channel type, only `source`,
   `senderId` and `displayName`. `WorkflowRunControl._resolve` drops `channel` when it builds the resolver
   (`workflow_run_control.dart:285`). The channel type exists only on the interaction's post and in the audit entry.
3. **FR1 (resolver kinds).**
   - `workflow_resume`, `workflow_cancel` and `workflow_request_changes` refuse anything but a live, non-delegated
     admin chat turn, so `agent` and `mcp` kinds cannot arise for gates today. They arise only for `task_review`.
   - The `channel` kind (a non-admin sender) is unreachable, because every channel path refuses non-admins.
   - With an empty `governance.admin_senders`, `isAdmin` is true for everyone, and "the sender configured as the
     administrator's chat identity" is undefined.
4. **FR1 ("from any surface").**
   - CLI task review is indistinguishable from web and API: all arrive as `trigger: 'user'`. Connected CLI gate
     resolutions arrive as `source: web`.
   - There is no CLI request-changes command.
   - Only Google Chat has task-review buttons. Slack has none, and no channel has push back.
5. **FR1 (system rows).**
   - `reviewMode: auto-accept`, and therefore **every workflow child task**, never goes through `TaskReviewService`.
     The executor transitions straight to accepted.
   - Approval **timeouts** (two writers) are a fourth gate outcome the PRD does not name.
   - The `needsInput` auto-resolve fires `WorkflowApprovalResolvedEvent` without being a gate.
6. **FR1 ("feedback row commits in the same transaction as the status transition").**
   - For tasks, the transition is a transaction only when the agent execution changes, and `task_events` writes always
     land after it.
   - For gates, approve and reject are two writes: a context update, then a status update. Only request changes is one.
   - The row can join the context update. A nested transaction throws, so it must be written inside the existing one.
7. **FR5, FR6 ("Waiting on you" includes workflow child tasks in review).** Child tasks are created with
   `reviewMode: auto-accept` (`workflow_task_factory.dart:192`) and do not normally reach `review`. The existing
   review badge also excludes them on purpose (`task_sse_routes.dart:53-54`). The case looks near-empty (inferred).
   "Waiting on you" is also already a conversation-inbox term in the rail.
8. **FR5 ("System menu shall keep … Timeline").** Timeline is not in the System menu today
   (`DashboardNavigationExclusion`).
9. **Constraints (schema).** The admitted-transition precedent is ADR-045's 0.28 amendment, not ADR-060 clause 6.
   ADR-045 states "one" transition and "no … transition chain", while the PRD says "0.30 chains after it". An ADR-045
   amendment is required, and the 0.27-store path must be decided.
10. **FR6 (task run origin).** `WorkflowRunOrigin` lives in `dartclaw_workflow`
    (`workflow/workflow_run_origin.dart:14`), while `Task` and `TaskOrigin` live in `dartclaw_core`
    (`channel/task_origin.dart:4`). Core cannot depend on workflow (ADR-056 tiers), so the origin type must move down
    to core or kernel. The surface list (`workflow_run_origin.dart:4`: cron, github, cli, api, unknown, plus channel
    names) has no `web` or `mcp`.
11. **Constraints ("`loc_target.dart` package targets").** `loc_target.dart` holds only the 110% rule. The targets
    are in `arch_check.dart`.

## Open (not settled by reading)

- Whether FR1 counts auto-accepted child tasks and `reviewMode: auto-accept` as `system` rows. That could be a row
  per child task per run.
- Whether standalone mode needs feedback rows, given its file store.
- Whether 0.27 stores stay upgradeable.
- How "four tables" covers the five PRD data items (the watermark).
- Whether `migrate_sqlite_to_postgres.py` (a fixed 0.26.1 manifest) needs to know new tables. Inferred no, since the
  gate creates them.
