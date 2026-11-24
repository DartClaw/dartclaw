# 0.29 preflight: metrics, scheduling, origins

Written 2026-11-20 17:43 CET. Read-only research for `docs/specs/0.29/prd.md` FR2, FR6, FR7 and § Open Questions.

**Source tree.** All `path:line` references are relative to `dartclaw-public` at `7f3b80fba` (the 0.28.1 release), read from a
`git archive` export. The public checkout's `HEAD` is `93b2df644`, one commit later (`safe_process.dart` only, nothing these
notes cover). Its working tree also holds another session's uncommitted container-isolation edits in
`service_wiring.dart`, `settings_surface.dart`, `config_parser.dart`, `dartclaw_config.dart` and
`schemas/dartclaw.schema.json`. Line numbers there may differ from the working tree.

**Inferred** marks anything I concluded but did not read directly.

---

## Q1: Turn authorship

### What is recorded

- **`turns` table** has no author or role column. It holds `id, session_id, task_id, runner_id, model, provider, started_at,
  ended_at, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, is_error, error_type, tool_calls`
  (`packages/dartclaw_core/lib/src/storage/schema_identity.dart:271-274`; writer `turn_trace_service.dart:30-60`).
- **Only the task executor writes turn rows.** The one `TurnTrace` construction is `_persistTrace`
  (`packages/dartclaw_runtime/lib/src/task/task_executor_helpers.dart:371-406`). It is called for workflow one-shot turns
  (`task_executor.dart:672-684`) and for ordinary task turns (`task_executor.dart:858-870`). Chat, cron, push-back-delivery
  and knowledge-inbox turns write no `turns` row. So every `turns` row is an agent turn, and a `turns` row can never be
  "human-authored".
- **Messages are per-session NDJSON files, not PostgreSQL.** They live at `<sessions>/<id>/messages.ndjson`
  (`packages/dartclaw_core/lib/src/storage/message_service.dart:56-128`). A `Message` carries `role` (free string),
  `content`, an optional `metadata` JSON string and `createdAt` (`packages/dartclaw_kernel/lib/src/models.dart:295-326`).
  It carries no author field.
- **`TurnProvenance`** carries surface, channel and sender per turn (`packages/dartclaw_core/lib/src/turn/turn_provenance.dart:9-65`).
  The turn manager's `isHumanInput` flag (`packages/dartclaw_runtime/lib/src/execution_models.dart:21,43`) is in-memory turn
  context too. Neither is persisted. No storage file references provenance (grep of `dartclaw_core/lib/src/storage`).

### How text reaches a task session (all as `role: 'user'`)

| Source | Where | Role / metadata |
|---|---|---|
| Initial task prompt (host) | `task_executor.dart:637-641,760`; built by `_initialPrompt` `task_executor_helpers.dart:156-220` | `user`, no metadata |
| Push-back re-sent as prompt (host) | `_composePendingMessage` `task_executor_helpers.dart:137-154` builds `## Push-back Feedback` (`:228-256`); inserted at `task_executor.dart:760`; `pushBackComment` cleared `:762-768` | `user`, no metadata |
| Workflow step prompt + follow-ups (host) | `packages/dartclaw_runtime/lib/src/task/workflow_one_shot_runner.dart:165` (loop over `[pendingMessage, ...followUps]` `:205-221`) | `user`, no metadata |
| Budget warnings (host) | `task_executor.dart:648`, `workflow_one_shot_runner.dart:220` | `system` |
| Retry context (host) | folded into the initial prompt, `task_executor_helpers.dart:163-172` | `user` |
| Assistant output and guard blocks | `turn_runner_execution_loop.dart:334,399,459`; `turn_guard_evaluator.dart:48,87` | `assistant` |

Human paths into a task session:

- **Web chat send is refused for task sessions.** `ConversationService.requireSession(writable: true)` throws 403
  "Task sessions are managed via the task API" (`packages/dartclaw_runtime/lib/src/conversation/conversation_service.dart:150-152`).
  The send route validates through it (`api/session_message_routes.dart:300,605-612`). The `_sendExistingSessionTurn`
  branch (`:200-210`, with `isHumanInput: true` and `TurnProvenance.web` at `:304-310`) therefore never runs for `task`
  sessions.
- **Steering is refused for task sessions.** `/api/sessions/<id>/steer` allows only `user` and `main` sessions
  (`api/session_conversation_routes.dart:188-190`).
- **The task API has no "send message" route.** Its writes are create, start, checkout, cancel, review and bindings
  (`api/task_routes.dart:62-243`). The only human text it carries is the review comment, which becomes the host-composed
  push-back prompt above.
- **Bound channel threads.** A thread bound to a task (`task_routes.dart:229-236`, `mcp/task_tools.dart:413`) is routed to
  the binding's `sessionKey` (`packages/dartclaw_core/lib/src/channel/thread_binding_router.dart:17-49`). From there it goes
  through `dispatchChannelTurn`, which inserts a `role: 'user'` message whose metadata holds only `senderDisplayName` and
  attachments. The sender id is not stored (`runtime/channel_wiring.dart:714-730`; `runtime/channel_turn_attachments.dart:49-55`).
  The turn then starts with `isHumanInput: true` (`channel_wiring.dart:742-756`). **Inferred, worth a test:** the binding
  stores `task.sessionId ?? SessionKey.taskSession(...)`, which is the session *UUID* once the task has started. The key
  index (`storage/session_service.dart:338-368`) holds keys, not ids, so `getOrCreateByKey(uuid, type: channel)` would
  create a new channel session rather than reach the task session. If the key did match, the lazy migration at
  `session_service.dart:362-368` would retype the task session to `channel`. Either way, a bound-thread message probably
  does not land in the task's own session today.
- **Push-back delivery to the origin chat.** For a task with a `TaskOrigin`, push-back also starts a turn in the *origin
  channel session*, not the task session, with the raw feedback as `user` and `isHumanInput: true`
  (`runtime/service_wiring.dart:1402-1425`, called from `task/task_review_service.dart:316-327`). The dartdoc at
  `service_wiring.dart:1402` says "on the task's own session", which contradicts `getOrCreateByKey(origin.sessionKey, type: channel)`
  at `:1412`. Comment drift (inferred).

### Can a human follow-up be told apart from host prompts?

**No.** Every host prompt and every human message in a session is `role: 'user'`. Host prompts carry `metadata: null`. A
channel message carries metadata only when the sender has a display name or attachments
(`channel_turn_attachments.dart:49-55`), so metadata presence does not reliably mark it either. The push-back is human
text, but it arrives inside a host-composed prompt. Counting `user` messages after the first completion would count
every push-back a second time: it is already an FR1 row and a `task_events` `pushBack` row
(`task/task_event_recorder.dart:100-102`, written at `task_review_service.dart:317`).

### Smallest addition

1. **Recommended: drop the clause.** Given the paths above, the only human-authored input into a task session that is not
   already an FR1 row is a bound-thread channel message, and that path probably misroutes (inferred, above). The
   clause would count close to zero while costing a session-file scan.
2. **If the clause is kept:** add one `TaskEventKind`, for example `humanMessage` with `{surface, senderId}`, written where
   the bound thread is routed. `ThreadBindingRouter.routeBoundMessage` holds `binding.targetId` (the task id) and the
   message (`thread_binding_router.dart:31-49`). Add the kind to `packages/dartclaw_core/lib/src/task/task_event.dart:4-17`.
   That keeps the count in PostgreSQL beside `pushBack`. Stamping the author into message `metadata` instead would force
   FR2 to read NDJSON files per session, which conflicts with the 1,000-run p95 < 500 ms NFR (inferred). Fix the
   bound-thread session key first.

"First agent completion" can come from `task_events` `statusChanged` with `newStatus: review` (or `accepted` under
auto-accept), or from the earliest `turns.ended_at` for the task.

---

## Q2: Run timing and tokens

### Task status transitions

- **`task_events`** has `id, task_id, timestamp, kind, details` (`schema_identity.dart:266-267`). Its kinds are
  `statusChanged, toolCalled, artifactCreated, structuredOutput*, pushBack, tokenUpdate, taskError, compaction`
  (`packages/dartclaw_core/lib/src/task/task_event.dart:4-17`). `statusChanged.details` is `{oldStatus, newStatus, trigger}`
  (`:34-35`; writer `packages/dartclaw_runtime/lib/src/task/task_event_recorder.dart:22-33`).
- **Writers.** `TaskService.transition` writes the event *after* the repository write commits, as a separate insert
  outside any transaction (`task/task_service.dart:219-236`; the auto-start create path does the same at `:159-165`). This
  matters for FR1's "commit in the same transaction" requirement.
- **Trigger values**, a coarse resolver signal: `user` (task action and creation services, `task_action_service.dart:108`,
  `task_creation_service.dart:126`), `channel` (`task_review_service.dart:149,164`; `runtime/task_wiring.dart:176,264`),
  `auto_accept` (`task_wiring.dart:245`), `agent_tool` (`mcp/task_tools.dart:19`), `slash_command`, `system`, `retry`,
  `emergency_stop`, `workflow`.
- **`tasks.started_at` is unusable for "first move to running".** `Task.transition` overwrites it on every entry to
  `running` (`packages/dartclaw_core/lib/src/task/task.dart:262-265`), and push-back goes `review → running`
  (`task_review_service.dart:190`). `completed_at` is set on any terminal status (`task.dart:267-273`). Use the earliest
  `statusChanged` with `newStatus = running` and the `statusChanged` with `newStatus = accepted`, as the PRD says.
- **Workflow child tasks.** They are inserted directly as `queued`. `workflow_task_factory.dart:104-119` fires only a
  bus event, so there is no `draft→queued` row. Their later transitions go through `TaskService.transition` (executor
  `task_executor.dart:180`), so `running` rows exist (inferred from the call path).

### Workflow run timestamps

- Columns `workflow_runs.started_at NOT NULL, updated_at, completed_at, total_tokens` (`schema_identity.dart:280-285`).
- `started_at` is set at insert, while the run is still `pending` (`packages/dartclaw_workflow/lib/src/workflow/workflow_service.dart:288-299`).
- `completed_at` is set on completion (`workflow_executor.dart:1028-1036`), on cancel (`workflow_service.dart:602-607`,
  `workflow_executor.dart:943`, `workflow_service.dart:1453`) and on an executor failure (`workflow_service.dart:1198-1203`).
- Resuming a failed run clears `completed_at` and keeps `started_at` (`workflow_service.dart:517-521`). Start→completed
  then includes the failed span and any approval wait (inferred consequence).
- `workflow_runs.total_tokens` is a single running total (`workflow_executor_helpers.dart:393`). It is not split into
  input, output and cache.

### Token fields and joins

- **`turns` per provider.** The same columns serve every provider: `input_tokens, output_tokens, cache_read_tokens,
  cache_write_tokens` (`schema_identity.dart:271-274`). `turns.provider` is the runner's or workflow's provider id.
  `turns.model` is the task's model *override* and is often null (`task_executor.dart:680,866`).
- **Turn → task:** `turns.task_id` (`task_executor_helpers.dart:386`). **Turn → workflow run and step:**
  `turns.task_id → tasks.workflow_run_id, tasks.step_index` (`schema_identity.dart:246-251`), and
  `workflow_step_executions(task_id, workflow_run_id, step_index, step_id)` (`:241-245`).
- **Normalization is already done at the harness boundary.** `codexBuildTurnComplete` subtracts `cached_input_tokens`
  from Codex's cache-inclusive `input_tokens` and stores the cached part as `cacheReadTokens`
  (`packages/dartclaw_core/lib/src/harness/codex_protocol_utils.dart:99-124`; fed by
  `codex_protocol_adapter_messages.dart:236-252,303-312`). `TurnTrace.inputTokens` is documented as "Fresh input tokens
  (excludes cache reads)" (`packages/dartclaw_core/lib/src/turn/turn_trace.dart:33-34`). `computeEffectiveTokens` states
  the same contract (`turn_trace.dart:3-21`). So `turns.input_tokens` already means the same thing for Claude and Codex.
  FR2 needs no second normalization; summing the columns is correct.
- **Possible double normalization, inferred defect, outside `turns`.** The workflow one-shot runner writes
  `inputTokensNew: inputTokens - cacheReadTokens` (floored at 0) into `workflow_step_executions.step_token_breakdown_json`
  (`task/workflow_one_shot_runner.dart:199`, `workflow_one_shot_runner_helpers.dart:13`), but `inputTokens` is already
  fresh. `workflow_budget_monitor.dart:122` reads it. FR2 should not use the breakdown, and the subtraction deserves a test.
- **Per-task token events.** `tokenUpdate` `task_events` are written only for non-workflow task turns
  (`task_executor.dart:836-845`). `turns` is the complete source.

### Per-session cost estimate

- **Storage.** KV key `session_cost:<sessionId>` (`turn_runner_execution.dart:199-264`). Its value holds `input_tokens`,
  `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, `total_tokens`, `effective_tokens`, `estimated_cost_usd`,
  `cost_reported_turn_count`, `turn_count`, `provider`, `token_usage_complete` and a Claude native snapshot. It is written
  only for durable-retention sessions (`:208`).
- **KV is a JSON file, not PostgreSQL.** `KvService(filePath: ...)` (`packages/dartclaw_core/lib/src/storage/kv_service.dart:9-33`)
  is built at `config.kvPath` (`runtime/storage_wiring.dart:368`). A SQL join is impossible. The join runs in Dart: collect
  the run's session ids, then `kv.get('session_cost:<id>')` for each.
- **Which providers report cost.** Cost counts only when `supportsCostReporting`. That is true by default
  (`harness/agent_harness.dart:301`), `false` for Codex (`codex_harness.dart:220`) and `false` for ACP
  (`packages/dartclaw_acp/lib/src/acp_harness.dart:126`).
- **"Partial" is already derivable.** The reader exposes `estimated_cost_usd` only when `cost_reported_turn_count ==
  turn_count` (`runtime/lib/src/web/session_usage.dart:40-50`). FR2's partial marking can reuse those two counts.
- **Join key: `turns.session_id`, not `task.sessionId`.** `task.sessionId` is `agent_executions.session_id` (`task.dart:227`)
  and is cleared on retry (`task_service.dart:256-257`), so earlier attempts' sessions drop out. The distinct
  `turns.session_id` values for the task's turns cover every attempt (inferred).
- **Other readers of `session_cost:`:** `task/task_budget_policy.dart:108`, `workflow_budget_monitor.dart:157`, and the
  legacy-entry cleanup `runtime/service_wiring_workflow.dart:551`.

---

## Q3: Scheduled prompt jobs and `usage.jsonl`

### Fire to finish

1. **Timer.** `ScheduleService._armTimer → _executeJob` (`packages/dartclaw_runtime/lib/src/scheduling/schedule_service.dart:405-437`).
   It skips a paused job (`:417-421`) and skips while the in-memory `_running` set holds the id (`:422-426`). Both skips are
   log lines only.
2. **Retries.** `_executeWithRetry` loops `retryAttempts + 1` times (`:439-467`).
3. **`_runJobTurn`** (`:480-545`) does the following:
   - A callback job (`onExecute`) runs directly in a cron session.
   - A prompt job resolves its prompt first. Heartbeat's `promptResolver` may return null, which skips the fire
     (`:492-497`; `behavior/heartbeat_job.dart:22-26`, `perFireSession: true`).
   - It then opens the session `SessionKey.cronSession(jobId)`, which gets a per-fire timestamp suffix when
     `perFireSession` is set (`:499-512`).
   - Memory curation's `composePrompt` runs here (`:515-519`; `memory/memory_curation_job.dart:29-42`).
   - `TurnManager.startTurn` runs with `agentName: 'cron:<id>'` and `TurnProvenance.cron(jobId)` (`:522-534`).
   - `waitForOutcome` returns the outcome. `failed` throws `ScheduleTurnFailureException` (`:535-539`). `cancelled` is
     returned as success with empty text (inferred from `:537-541`).
4. **Delivery and logging.** The result goes to `_delivery.deliver(...)` and is logged as completed (`:456-457`).
5. **Failure.** Once attempts are exhausted, a `ScheduledJobFailedEvent` fires on the EventBus (`:469-477`). Its only
   consumer is the alert classifier (`alerts/alert_classifier.dart:44`). Nothing persists it, as the PRD says.

**What it records.** Log lines. The session's messages, if `startTurn` persists them (not verified). One `usage.jsonl` line
and daily KV aggregate update per turn. `session_cost:<sessionId>`. No `turns` row (only the task executor writes those).
The token figures are in the `TurnOutcome` at `:535`; that is where a run record can take them.

**Gap to note.** `knowledge-inbox` is a *callback* job that runs its own model turns, `agentName: 'cron:<jobId>'`, per
inbox file (`knowledge/knowledge_inbox_service.dart:72-85,465-490`). A run record hooked at `_runJobTurn`'s prompt branch
misses its tokens. A hook at `_executeJob`/`_executeWithRetry` sees every fire, but token totals only for prompt jobs.

### `usage.jsonl`

- **Writer.** Every completed turn of every agent goes through `TurnRunner`
  (`turn_runner_execution_loop.dart:266-288`) to `UsageTracker.record` (`observability/usage_tracker.dart:78-102`). Lines go
  to `<dataDir>/usage.jsonl` (`:74`), rotated to `.1` above `usage.max_file_size_bytes` (`:200-211`;
  `runtime/harness_wiring.dart:858-864`).
- **Line contents.** `timestamp, session_id, agent_name, input_tokens, output_tokens, token_usage_complete, duration_ms`
  (`usage_tracker.dart:14-43`). There are no cache tokens and no cost. A `cron:<id>` line is the same shape with
  `agent_name: 'cron:<jobId>'`. Writers of that name: `schedule_service.dart:528` and `knowledge_inbox_service.dart:479`.
- **Readers of the file.** None in code. A grep for `usage.jsonl` outside `usage_tracker.dart` finds only docs
  (`dev/architecture/data-model.md:29,57,356,442,470,482`). That doc calls it "Token/cost events" (`:57`), but no cost is
  written.
- **Readers of the daily KV aggregate** (`usage_daily:<date>` with `by_agent['cron:<id>']`, `usage_tracker.dart:166-198`):
  - `BudgetEnforcer` daily budget (`governance/budget_enforcer.dart:130`);
  - `HealthService` `daily_usage` (`health/health_service.dart:85-93`);
  - the budget-warning marker (`usage_tracker.dart:128-152`).

### Replace or sit beside?

**Sit beside.** `usage.jsonl` and the daily aggregate are cross-agent, per-turn accounting that the daily budget gate and
the health endpoint depend on. The run record is per fire.

- **What breaks if the `cron:` entries stopped:** `BudgetEnforcer` would undercount (scheduled turns leave the daily budget),
  health `daily_usage.by_agent` would lose the `cron:*` rows, and the knowledge-inbox turns would vanish from accounting.
- **What breaks if they stay:** nothing.
- **Token source for FR2:** the run record, filled from `TurnOutcome` (`inputTokens, outputTokens, cacheReadTokens,
  cacheWriteTokens`). Those are richer than `usage.jsonl`, which has no cache tokens.
- **Points for planning:**
  - Record per fire, not per attempt. Status `completed | failed | skipped`, with `lastError` as the error.
  - Decide whether a null-prompt heartbeat skip writes a record.
  - Decide whether knowledge-inbox fires carry tokens.

---

## Q4: Scheduled job types

### How types are modelled

- **Runtime model.** `enum ScheduledJobType { prompt, task, shell }`
  (`packages/dartclaw_runtime/lib/src/scheduling/scheduled_job.dart:12`). `ScheduledJob.fromConfig` maps `type`, and an
  **unknown string falls back to `prompt`** (`:193-198`). `type: workflow` today parses as a prompt job, which then fails
  with "missing prompt" (`:200-203`).
- **Kernel config.** `SchedulingConfig.jobs` is `List<Map<String, dynamic>>`, raw maps plus parsed `taskDefinitions`
  (`packages/dartclaw_kernel/lib/src/scheduling_config.dart:28-51`). `_parseScheduling` keeps maps as-is and parses only
  `type: task` (`config_parser.dart:835-903`). **There is no per-type validation at kernel config load.**
- **Validation at boot and live apply.** `composeConfigJobs` (`scheduling/scheduled_task_runner.dart:35-77`) runs
  `ScheduledJob.fromConfig`, and **a failure is logged as a warning and the entry skipped** (`:47-52`). Boot calls it from
  `runtime/scheduling_wiring.dart:176-183`. Live apply calls it from `config/scheduling_jobs_applier.dart:42-49`.
- **Field registry and schema.** `ConfigMeta` `scheduling.jobs` `FieldMeta` declares the entry fields and `type`
  `allowedValues: ['prompt','task','shell']` (`packages/dartclaw_kernel/lib/src/config_meta/agent_fields.dart:871-893`, the
  shell fields at `:968-989`). `schemas/dartclaw.schema.json` is generated from that registry by
  `packages/dartclaw_kernel/tool/generate_config_schema.dart`. The artifact check is in
  `packages/dartclaw_kernel/test/config_json_schema_test.dart`.
- **Settings UI.** It renders `scheduling.jobs` as an `entries` control, a read-only list of the entry fields and
  descriptions taken from `FieldMeta`, with no input (`web/settings/settings_field_view.dart:123,208-222,232-243`). It
  refuses writes to `scheduling.jobs` (`settings_form_model.dart:137-140`). The panel links to `/scheduling`
  (`settings_sections.dart:121-128`). Adding entry fields to the `FieldMeta` is therefore what gives "full field coverage"
  in both schema and settings.
- **Editing.** Edits go through `/scheduling`. The prompt form covers only name, schedule, at, prompt and delivery
  (`web/pages/scheduling_page.dart:152-161,212-219`). Non-prompt, non-task jobs get "Job not found" (`:152`). The mutation
  seam accepts only `prompt` and `task` (`scheduling/schedule_mutation.dart:234-236,282-283`). `shell` is file-only and
  writes to it are refused (`:14,330-347,693-700`).

### How the `task` type works

`ScheduledTaskRunner.buildJobs` turns each `ScheduledTaskDefinition` into a callback job `auto-task-<id>`
(`scheduled_task_runner.dart:151-176`). At fire time:

- **Dedup.** It skips when a non-terminal task with `configJson.scheduleId == def.id` exists (`:180-190`). This is a
  persisted check, not the in-memory `_running` set.
- **Creation.** Otherwise it calls `TaskService.create(..., configJson: {scheduleId, model?, effort?, tokenBudget?},
  trigger: 'system')` (`:195-208`). The task gets no `createdBy` and no origin.

### Adding a `workflow` type: what it touches

- **Kernel.** In `agent_fields.dart:871+`, add `'workflow'` to `type.allowedValues`, plus entry fields such as `workflow`
  (definition name), `inputs` (map) and `project`. Regenerate `schemas/dartclaw.schema.json`.
- **Runtime model.** `scheduled_job.dart`: add `ScheduledJobType.workflow`, parse it in `fromConfig` (`:193-198`), and
  consider refusing unknown `type` strings instead of falling back to prompt.
- **Composer.** `scheduled_task_runner.dart:35-77` `composeConfigJobs` needs the workflow service and registry to build
  the callback and validate the definition name and required variables. The same signature change reaches
  `scheduling_jobs_applier.dart:42-49` and its constructor at `scheduling_wiring.dart:513-518`.
- **Wiring.** `SchedulingWiring` constructor and `wire` (`scheduling_wiring.dart:34-57,136-142`), and
  `_wireScheduling` (`runtime/service_wiring.dart:1427-1456`).
- **Access is available.** `workflowService` exists at `service_wiring.dart:801`, before scheduling is wired at
  `:839-841` in the same `completeWithExecution`, and `_workflowRegistry` is a field (`:756`). The scheduler does **not**
  receive either today. `dartclaw_runtime` (T3) may import `dartclaw_workflow` (`dev/package_tiers.txt`).
- **Start.** `WorkflowService.start(definition, variables, origin: ..., projectId: ...)` (`workflow_service.dart:222-230`)
  validates required variables (`:243-246`) and needs the parsed definition. The MCP tool resolves it with
  `_definitions.getByName` (`mcp/workflow_tools.dart:59-65`).
- **Skip while active.** `start` returns after spawning the executor in the background (`workflow_service.dart:315-318`),
  so the in-memory `_running` guard (`schedule_service.dart:422-428`) clears long before the run ends. FR7's
  skip-while-active needs a persisted check, like the `task` type's `scheduleId` dedup. `WorkflowRunOrigin` has no job id
  field (`workflow_run_origin.dart:14-34`), so either add `jobId` to the origin (mirroring `TurnProvenance.cron(jobId)`,
  `turn_provenance.dart:33-40`) or mark the run's variables or context. "Record it as skipped" also needs the FR6 run record.
- **Write path.** `schedule_mutation.dart` must either accept `workflow` or treat it as file-only like `shell`. That is a
  planning decision; the shell precedent is the smaller change.
- **Page.** `scheduling_page.dart`: list and run-now handling for the new kind (`runJobNow` admits only prompt and shell
  jobs, `schedule_service.dart:290-300`).

**"Config load reports the error with the job id" (FR7 AC3).** Kernel load cannot see the workflow registry. The nearest
existing behaviour is `composeConfigJobs`' warn-and-skip at boot and live apply, whose messages already name the id
(`scheduled_job.dart:191-238`). Planning should name where the error surfaces: the boot log and live-apply result,
`dartclaw config validate`, or `doctor`.

---

## Q5: Origins

### `WorkflowRunOrigin`

- **Model.** `packages/dartclaw_workflow/lib/src/workflow/workflow_run_origin.dart:14-34`, with fields `surface, channelType,
  recipientId, threadId, sessionKey, senderId`. Valid surfaces are `ChannelType` names (`web, whatsapp, signal, googlechat,
  …`, `packages/dartclaw_kernel/lib/src/channel_type.dart:2-14`) plus `cron, github, cli, api, unknown`
  (`workflow_run_origin.dart:4-6`). `fromJson` **throws on an unlisted surface** (`:54-60`), so adding `mcp` means editing
  `:4`. The origin is stored in `workflow_runs.origin_json` (`schema_identity.dart:285`; added by the admitted transition
  `postgres_schema_gate.dart:165`; read at `database_workflow_run_repository.dart:232`).
- **Writers:**
  - web form, `web` (`api/workflow_routes.dart:395`);
  - HTTP API, `api` unless the body claims `cli` (`workflow_routes.dart:402-404`);
  - GitHub webhook, `github` (`api/github_webhook.dart:163`);
  - standalone CLI, `cli` (`apps/dartclaw_cli/lib/src/commands/workflow/workflow_run_command.dart:335`);
  - MCP `workflow_start`, `api` when `McpCallerContext.turn == null`, otherwise the calling turn's surface and channel
    fields (`mcp/workflow_tools.dart:74-88`; `mcp/mcp_server.dart:81-83`).
  - No writer produces `cron`.
- **Readers:**
  - run notifications skip `unknown` and post to `channelType`/`recipientId`/`threadId` (`task/workflow_run_notification_subscriber.dart:174-200`);
  - delegated turn provenance for child-task turns (`task/delegated_turn_provenance.dart:12-17,35-45`).

### `TaskOrigin` in `configJson['origin']`

- **Model.** `packages/dartclaw_core/lib/src/channel/task_origin.dart:4-72`, with fields `channelType, sessionKey,
  recipientId` (all required), plus `contactId, sourceMessageId, senderDisplayName, senderId, senderAvatarUrl`. There is no
  surface field: a task without a channel origin carries no origin at all.
- **Writers:**
  - Google Chat `/new` slash command (`api/slash_command_handler.dart:116-135`);
  - MCP `task_create`, only when the calling turn is a channel turn (`mcp/task_tools.dart:62-90`).
  - **Inferred hardening gap:** the HTTP API (`task_creation_service.dart:76-108`) passes client `configJson` through,
    reserving only `_`-prefixed keys and `securityProfile`. A client can therefore supply a forged `origin`. FR6 should
    make the origin host-assigned.
- **Readers:**
  - **push-back delivery** (`task/task_review_service.dart:316-327` → `runtime/service_wiring.dart:1410-1425`), which uses
    `origin.sessionKey`;
  - task notifications (`task/task_notification_subscriber.dart:69-161`);
  - alert filter (`alerts/alert_classifier.dart:169-178`);
  - notification target (`runtime/service_wiring_notifications.dart:162-167`);
  - delegated turn provenance (`task/delegated_turn_provenance.dart:18-31`);
  - test helper `packages/dartclaw_testing/lib/src/channel_test_helpers.dart:186-189`.
  - Readers use only `channelType, recipientId, sessionKey, senderId`, all present in `WorkflowRunOrigin`. The other four
    fields are written but not read (grep).
- **Shape differences for the replacement.** `WorkflowRunOrigin.sessionKey` and `recipientId` are nullable, while
  `TaskOrigin`'s are required, so push-back delivery needs a null check. `WorkflowRunOrigin` lives in `dartclaw_workflow`,
  and `Task`, `TaskOrigin` and its readers are in `dartclaw_core` and `dartclaw_runtime`. Tier order forbids
  core → workflow (`dev/package_tiers.txt`), so the shared type has to move down to `dartclaw_core` or `dartclaw_kernel`. It
  imports only `ChannelType` from kernel (`workflow_run_origin.dart:1`). That is a public API move; name it in the plan.
  Templates render no origin today (grep of `templates/`, `web/pages/`).

### MCP-started tasks and runs today

- **Task:** `createdBy: 'agent'`, `trigger: 'agent_tool'`. It gets a `TaskOrigin` only from a channel turn
  (`task_tools.dart:17-19,72-90`). An MCP client outside a turn gets no origin.
- **Run:** surface `api` with no turn, or the turn's surface, for example `web`, `slack` or `cron`
  (`workflow_tools.dart:77-87`). This matches the PRD Decisions Log.
- **Distinguishing external clients from agents.** `McpCallerContext.turn == null` separates them, and
  `authorityId`/`sessionId` are available as starter identity (`mcp_server.dart:59-83`).

### "Starter" identity

- **Tasks have one:** `tasks.created_by` (`schema_identity.dart:249`), already rendered in the task list and detail pages
  (`templates/tasks.dart:259-260`, `templates/task_detail.dart:190-191`). Values:
  - `operator` by default, or a client-supplied `createdBy`, for HTTP/web/CLI creation (`task_creation_service.dart:110-118`).
    The web form and CLI send none (grep), so they always store `operator`;
  - `agent` for MCP (`task_tools.dart:79`);
  - the sender display name for Google Chat `/new` (`slash_command_handler.dart:132`);
  - `workflow` for follow-up drafts (`workflow/follow_up_draft.dart:118`);
  - **null** for scheduled tasks (`scheduled_task_runner.dart:195-208`) and for workflow child tasks
    (`workflow_task_factory.dart:84-103`).
- **Workflow runs have none**, except `origin.senderId` on channel starts (`workflow_run_origin.dart:31`). FR6's starter
  column for runs needs either a field or a rule that derives it from origin (sender for chat, `operator` for web/CLI,
  the job id for cron, …).

---

## Contradictions with the PRD text

1. **FR2 "human-authored turns in its session".** `turns` rows are agent turns only (Q1). Task sessions refuse web send and
   steer. Push-back arrives as a host-composed `user` prompt and is already counted by FR1. The clause, as written, either
   counts near zero or double-counts push-backs.
2. **FR2 "input semantics normalized across providers before summing".** This is already done at the Codex harness
   boundary (`codex_protocol_utils.dart:99-124`). `turns.input_tokens` is fresh for every provider, so the work is already
   in place. The only suspect normalization is the workflow step breakdown (Q2, inferred double subtraction).
3. **"Cost is a per-session estimate in KV storage that only Claude reports"** (Problem Statement, Assumption). KV is
   `kv.json`, a file outside PostgreSQL, so FR2's cost cannot be a SQL join. ACP also reports no cost
   (`acp_harness.dart:126`), not just Codex.
4. **FR6 "a run origin of the `WorkflowRunOrigin` shape … replace `TaskOrigin`".** It is feasible, but the type lives in
   `dartclaw_workflow`, which core cannot import. It must move to core or kernel.
5. **FR6 "starter" column.** Tasks already have `created_by`. Runs have no starter. The PRD reads as if neither exists.
6. **FR7 "config load shall report the error with the job id".** Kernel config load does not validate job types.
   Validation happens at runtime composition as warn-and-skip, and workflow names can be checked only where the registry
   exists.
7. **FR7 "full field coverage" in the settings UI.** Today `scheduling.jobs` is listed read-only in settings and editable
   only on `/scheduling`, whose prompt form covers 5 fields, with `shell` file-only. FR7 coverage means `FieldMeta` entry
   fields, regenerated schema and the settings entries list. Editable coverage of `shell` and prompt `retry`/`model`/`effort`
   does not exist either.
8. **FR7 "while a run started by the same job is still active, skip".** The scheduler's only guard is in-memory and per
   fire. A workflow start returns immediately, so the skip needs a persisted marker (job id on the origin), which FR6 and
   FR7 do not mention.
9. **Problem Statement "a failure exists only as an in-memory event".** True for persistence. A failure also reaches logs
   and the alert router (`alert_classifier.dart:44`), and the tokens reach `usage.jsonl`. Minor.
10. **Comment drift** at `service_wiring.dart:1402` ("on the task's own session") against `:1412` (origin channel session).

## Unknown or unverified

- Whether bound-thread channel messages reach the task session (Q1). This needs a runtime test.
- Whether `TurnManager.startTurn` persists cron prompt messages to the cron session.
- Whether the `inputTokensNew` subtraction is a live defect or compensates for something upstream.
- How ACP-harness turns populate cache tokens in `turns`. Not read.
