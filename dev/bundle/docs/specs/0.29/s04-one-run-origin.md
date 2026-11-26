# S04: One Run Origin

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S04

## Feature Overview and Goal

**Intent**: The runs list (story S06) and run metrics (story S08) must say where every task and workflow run was started and by whom, but a task records an origin only when a chat channel started it, in a second type that `dartclaw_core` code cannot share with runs; this story gives tasks and runs one host-assigned origin, so "where did this come from" has one answer and one authority (ADR-054).

**Expected Outcomes**:

- [OC01] Every task and workflow run started after the upgrade records one origin, set by the host when it is created: a surface, the channel fields for a chat start, and for a workflow run its starter. No API client can set or forge it.
- [OC02] Work started through an MCP client reads as `mcp`, and a record from before origins reads as unknown, still listed.
- [OC03] Push-back delivery, task notifications, failure alerts, notification routing and delegated turn identity behave as in 0.28.1, read from the one origin, and tasks stored before the upgrade keep them.
- [OC04] The `visual` profile shows tasks and runs with origins across at least four surfaces.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from this repo. Proof and Verify targets are public-root-relative (`packages/...`, `dev/...`), run from the `../dartclaw-public` checkout. Paths starting `docs/` are in this repo and arrive in the exported bundle under `dev/bundle/docs/`.

- `docs/specs/0.29/prd.md#fr6-one-runs-list` – the origin, `mcp`, starter, badge-surface and "Unknown" criteria this story makes true in storage (badges themselves are story S06's).
- `docs/specs/0.29/prd.md#data-requirements` – the Task run origin row: the shape, the move to a package tasks can import, `mcp`, the run starter, JSON in existing columns.
- `docs/specs/0.29/prd.md#decisions-log` – the rows on `cron` staying with an `mcp` addition, the task run origin replacing `TaskOrigin`, and the type move with a run's starter recorded with its origin.
- `docs/specs/0.29/prd.md#fr9-seeded-factory-data` – origins across at least four surfaces; a re-seed leaves one copy.
- `docs/specs/0.29/preflight/metrics-scheduling-origins.md#q5-origins` – the writer and reader inventory and the shape differences. Its line numbers are at `7f3b80fba`; the task list below was re-read at `1ed267df7`.
- `docs/specs/0.29/plan.json` – `sharedDecisions` "One run origin type", "Seed ownership" and "Impact ledger, merge rules and checkout" bind this story.


## Acceptance Scenarios

- **S01 [OC01] Web, API and CLI task creation records its own surface**
  - **Given** a running server with the task API enabled
  - **When** the operator creates a task from the New Task dialog, a client posts `POST /api/tasks` with no `surface` field, and `dartclaw tasks create --title T --description D` runs against the server
  - **Then** the three tasks' origins read `web`, `api` and `cli`, each with every channel field null and no starter, and each task's `created_by` is `operator`
  - **And** `POST /api/tasks` with `surface: "slack"` answers `400 INVALID_INPUT` naming field `surface` and creates no task

- **S02 [OC01] An origin an API client supplies is ignored**
  - **Given** a client that posts `POST /api/tasks` with `configJson.origin` set to `{surface: "slack", channelType: "slack", recipientId: "C0FORGE", sessionKey: "agent:main:group:slack:C0FORGE"}`
  - **When** the task is created, put in review and pushed back with a comment
  - **Then** its stored origin is `api` with no channel fields, no push-back turn starts on any channel session, and no notification goes to `C0FORGE`

- **S03 [OC01,OC02] A task or run started through MCP records `mcp`, or the calling turn's surface**
  - **Given** the `task_create` and `workflow_run` tools reached through MCP dispatch
  - **When** each is called by a caller running no turn, from a Slack turn (recipient `C0ENG`, thread `T1`, sender `U07`), from a web-chat turn, and from a scheduled prompt turn
  - **Then** the no-turn task and run read `mcp` with no channel fields; the Slack ones read `slack` with channel type, recipient, thread, session key and sender `U07`; the web-chat ones read `web` with only the session key; the scheduled ones read `cron` with nothing else
  - **And** a channel turn that carries no recipient or session key is refused by `task_create` and creates nothing, as today

- **S04 [OC01] Host-started tasks record where their trigger came from**
  - **Given** a Google Chat `/new` command from sender `users/42` in space `spaces/AAA`, a scheduled task definition that fires, and a code-review run started from a Slack turn that completes with minor findings
  - **When** each creates its task
  - **Then** the `/new` task's origin is `googlechat` with recipient `spaces/AAA`, its session key and sender `users/42`; the scheduled task's origin is `cron` with nothing else; the follow-up draft's origin is `slack` with every channel field and the sender null, so it is never delegated as the Slack requester

- **S05 [OC03] Push-back is delivered to the chat a task came from, and only there**
  - **Given** one task created by `task_create` from a Slack turn and one created from the web form, both in review
  - **When** each is pushed back with "read the project's skills first"
  - **Then** the Slack task starts exactly one human-input turn on its origin session, with Slack channel provenance and no sender; the web task starts none; both move to `running` with the comment recorded

- **S06 [OC03] Notifications, alerts, routing and delegated identity read the one origin**
  - **Given** a task with a WhatsApp DM origin (sender `+4670`) and a task with an `mcp` origin, both with a running session
  - **When** each moves `queued → running` and then fails, its session sends a budget warning, and each runs a turn
  - **Then** the WhatsApp task posts its status to its recipient, raises no failure alert, routes the budget warning to that recipient, and runs its turn as sender `+4670` marked delegated; the `mcp` task posts nothing, raises a failure alert, finds no channel route, and runs its turn with no provenance

- **S07 [OC03] A task stored by 0.28.1 keeps its chat origin**
  - **Given** a task row whose `config_json.origin` holds 0.28.1 keys only: `channelType: "googlechat"`, `sessionKey`, `recipientId: "spaces/AAA"`, `contactId`, `senderId: "users/42"`, `senderDisplayName`, and no `surface`
  - **When** its origin is read, and the task is pushed back and changes status
  - **Then** it reads as surface `googlechat` with that recipient, session key and sender; push-back delivery and notifications reach `spaces/AAA` as they did before the upgrade

- **S08 [OC02] A record from before origins reads as unknown**
  - **Given** a task with no `origin` key, a task whose `origin` is not an object of a known shape, and a workflow run whose `origin_json` is NULL
  - **When** each origin is read
  - **Then** each reads surface `unknown` with every other field null, the tasks still list through `TaskService.list` and the run through the run list API, and none gets a notification, a push-back turn or delegated provenance
  - **And** a task origin naming a channel type that is not a `ChannelType` still fails the delegated turn with `ArgumentError`, as today

- **S09 [OC01] A workflow run records who started it**
  - **Given** runs started from the web run form, `POST /api/workflows/run` with and without the CLI marker, standalone `dartclaw workflow run`, the GitHub webhook, and `workflow_run` with and without a calling turn
  - **When** each run is read back from PostgreSQL and from the standalone file store
  - **Then** the web, API, CLI and standalone runs' starter is `operator`, the webhook run's is `github`, and both `workflow_run` runs' is `agent`, the principal `task_create` records as a task's `created_by`
  - **And** a run stored before 0.29 reads with no starter and serializes without a `starter` key

- **S10 [OC04] [runtime] The visual profile seeds origins across surfaces, once**
  - **Given** an empty PostgreSQL namespace
  - **When** `seedVisualProfile` runs twice
  - **Then** the accepted standalone task reads `slack` (with recipient, session key, sender and a matching `created_by`), the failed one `mcp` with `created_by` `agent`, the review task `unknown`; the completed, failed and awaiting-approval runs read `web`, `github` and `cli` with their starters; the second run leaves every task and run byte-identical to the first


## Structural Criteria

- **SC01** One origin type remains: `TaskOrigin` and `WorkflowRunOrigin` exist nowhere in code, tests or current documentation, and `RunOrigin` is exported from the `dartclaw_core` barrel only.
- **SC02** An origin with no starter serializes to exactly the map 0.28.1 wrote for a run origin (six keys, no `starter`), so stored `origin_json`, standalone checkpoints and run API responses for runs started before 0.29 are unchanged.
- **SC03** The documents in the impact ledger describe the one origin, `mcp` and the run starter.
- **SC04** `dart run dev/tools/arch_check.dart` passes: no `dartclaw_core → dartclaw_workflow` import, and every touched package and file within its size target.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_core/lib/src/task/` – `run_origin.dart` (new, the moved type), `task.dart` (`Task.origin`), `workflow_task_service.dart`; `lib/dartclaw_core.dart` barrel; `src/channel/task_origin.dart` deleted; `README.md`
- `../dartclaw-public/packages/dartclaw_workflow/lib/src/` – `workflow/workflow_run_origin.dart` deleted; `workflow/workflow_run.dart`, `workflow/workflow_service.dart`, `storage/database_workflow_run_repository.dart`, `workflow/follow_up_draft.dart`; barrel
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – `task/task_service.dart`, `task/task_creation_service.dart`, `api/task_routes.dart`, `api/workflow_routes.dart` and `api/api_helpers.dart` (the shared surface-marker parser, TI04), `web/pages/tasks_page.dart`, `mcp/task_tools.dart`, `mcp/workflow_tools.dart`, `api/slash_command_handler.dart`, `api/github_webhook.dart`, `scheduling/scheduled_task_runner.dart`; the five readers `task/task_review_service.dart`, `runtime/service_wiring.dart#_pushBackFeedbackDelivery`, `task/task_notification_subscriber.dart`, `alerts/alert_classifier.dart` (and the `alerts/alert_router.dart` dartdoc), `runtime/service_wiring_notifications.dart#_resolveChannelRoute`, `task/delegated_turn_provenance.dart`
- `../dartclaw-public/packages/dartclaw_testing/lib/src/channel_test_helpers.dart`
- `../dartclaw-public/apps/dartclaw_cli/` – `lib/src/commands/tasks/tasks_create_command.dart`, `lib/src/commands/workflow/workflow_run_command.dart`, `tool/seed_visual_profile.dart`, `test/tool/seed_visual_profile_live_test.dart` (this story's origin assertion only)
- Documents per the ledger below

### Impact ledger
- **Schema**: none. A task's origin stays JSON under `tasks.config_json` key `origin`, a run's in `workflow_runs.origin_json` and the checkpoint's `origin` key; `starter` is one optional key. Stored 0.28.1 task origins are read in place, never rewritten.
- **Packages**: `dartclaw_core` (`RunOrigin`, `Task.origin`, `WorkflowTaskService.create`; `TaskOrigin` removed: a public API move), `dartclaw_workflow` (uses the moved type; `WorkflowRunOrigin` removed from its barrel; the follow-up draft's origin), `dartclaw_runtime` (task creation, the task API `surface` marker, the web form, MCP `task_create` and `workflow_run`, `/new`, the webhook, scheduled tasks, the five readers), `dartclaw_testing` (channel test helpers), `apps/dartclaw_cli` (`tasks create` marker, standalone run starter, seed tool). The plan's Impact sentence omits `dartclaw_testing` and the CLI command changes. Size targets re-measured by TI10.
- **Config keys**: none. **Service wiring**: none added; the push-back closure in `service_wiring.dart` changes type only. **MCP tools**: none registered or removed.
- **Documents**: `dev/state/UBIQUITOUS_LANGUAGE.md` rows Run Origin (extended to tasks, `mcp`, starter) and Sender Attribution; `dev/architecture/channel-messaging-architecture.md` (§4.3 trigger table row for `task_create`, §4.4, the task-notifications paragraph); `dev/architecture/task-execution-architecture.md` (push-back delivery item); `dev/architecture/workflow-architecture.md` (Run origin paragraph); `dev/architecture/data-model.md` (`tasks` row, workflow-run origin note); `dev/architecture/security-architecture.md` (shared-write gate and channel attribution paragraphs); `dev/architecture/cli-api-architecture.md` (standalone origin); `dev/architecture/diagrams/channels-multi-user-governance.svg` (the `TaskOrigin` box and caption); `dev/state/TECH-DEBT-BACKLOG.md` TD-149 (type name only); `packages/dartclaw_core/README.md`; `packages/dartclaw_runtime/CLAUDE.md` (delegated-turn bullet); `packages/dartclaw_workflow/CLAUDE.md` (role line, run-origin bullet); `docs/guide/web-ui-and-api.md` (run origin section; task create: `surface` marker, host-assigned origin); `docs/guide/tasks.md` (Agent Tool Surface origin bullet); `CHANGELOG.md` 0.29.0 section only. SDK docs: none, since `docs/sdk/` names neither type (checked). No `sidebar.dart` edit.

### What We're NOT Doing
- Origin badges, the starter column or any page – story S06. Templates render no origin today, so this story changes no screen.
- Giving workflow child tasks an origin of their own – their run's origin is the authority, which delegated provenance already reads; copying a chat origin onto them would also make `TaskNotificationSubscriber` post every step to the chat. `Task.origin` reads `unknown` for them; story S06 shows a child row from its run.
- A job id on the origin or a `cron` run writer – FR7 is carved; a scheduled task records `cron` alone.
- Setting `created_by` where it is null today (scheduled tasks, workflow child tasks), or changing what any creator writes there.
- Rewriting stored 0.28.1 task origins – read-time mapping covers them (scenario S07), with no schema transition.
- Carrying `contactId`, `sourceMessageId`, `senderDisplayName` or `senderAvatarUrl` forward – no code reads them (grep at `1ed267df7`); `/new` keeps the display name in `created_by`.
- A top-level `origin` field in the task JSON API – story S06 reads it in process.


## Architecture Decision

**Approach**: `WorkflowRunOrigin` moves to `dartclaw_core` as `RunOrigin` (`src/task/run_origin.dart`), gaining `mcp` in its surface set and an optional `starter`. `Task.origin` is its one task reader and maps 0.28.1 `TaskOrigin` keys. `TaskService.create` takes the origin as an argument and is its one task writer. `TaskOrigin` is deleted, and one provenance mapper serves tasks and runs.
**Why this over the floor**: The floor, keeping `TaskOrigin` beside the run type, is ruled out twice. The Decisions Log says "The task run origin replaces `TaskOrigin`" (one authority). Data Requirements requires the type to move to "a package tasks can import", and the tier order forbids `dartclaw_core → dartclaw_workflow`.
**Flow**: creator chooses the origin (route, form, CLI marker, MCP caller, `/new`, scheduler, follow-up draft) → `TaskService.create(origin:)` writes `configJson['origin']`, replacing any key the caller passed → `Task.origin` reads it (absent or malformed: `unknown`; no `surface`: 0.28.1 keys) → the readers act on a chat origin only. Runs: creator → `WorkflowService.start(origin:)`, unchanged.


## Constraints & Gotchas

- **Constraint**: A chat origin is one whose `channelType`, `recipientId` and `sessionKey` are all set. `TaskOrigin` required all three, and a task could only carry a chat origin. Now tasks also carry `web`, `cron`, `mcp`, `api` and `cli` origins, some with a session key. – Workaround: every reader (TI07) acts only on a chat origin and treats anything else as a task with no origin had been treated, so a web-chat origin's session key never reaches `getOrCreateByKey(type: channel)` or `SessionKey.parse` scope checks.
- **Constraint**: Another session holds uncommitted edits to `packages/dartclaw_runtime/lib/src/task/task_executor.dart`, `task_executor_helpers.dart` and `test/task/task_execution_policy_routing_test.dart`. – Workaround: keep `delegatedTurnProvenance(Task, WorkflowRunRepository?)` callable as it is, so `task_executor.dart` needs no edit, and edit none of the three files. Commit by path.
- **Constraint**: Removing an `origin` key the caller put in `configJson` breaks fixtures that seed an origin through `TaskService.create`'s `configJson`. – Workaround: they pass `origin:` instead. Fixtures that insert a `Task` directly (the repository, `TaskOps`, `putTaskInReview` over a fake) may keep 0.28.1 keys, which `Task.origin` maps.
- **Constraint**: 0.30 adds `admittingRow` to this type on its branch (0.30 story S04, reconciled by 0.30 story S14). – Workaround: `starter` is the last field in the constructor, `toJson`, `fromJson`, `==`, `hashCode` and `toString`, written only when set, so 0.30's field appends after it as a union.


## Implementation Plan

### Implementation Tasks

- **TI01** `RunOrigin` in `dartclaw_core` is the only origin type for runs: surfaces are `ChannelType` names plus `cron`, `github`, `cli`, `api`, `mcp`, `unknown`; `starter` is optional and omitted from JSON when null. `WorkflowRunOrigin`, its file and its export are gone, and `dartclaw_workflow`, `dartclaw_runtime` and `apps/dartclaw_cli` compile against the moved type.
  - Pattern: `packages/dartclaw_workflow/lib/src/workflow/workflow_run_origin.dart` as it stands (null reads `unknown`, an unlisted surface throws `FormatException`); error messages say "run origin".
  - **Verify**: `packages/dartclaw_core/test/task/run_origin_test.dart` (new) – a chat origin with starter round-trips; one with no starter serializes to exactly the six-key map; `mcp` decodes; `{surface: "slack-ish"}` and a non-string `starter` throw `FormatException`; two origins differing only in starter are unequal. `packages/dartclaw_workflow/test/workflow/workflow_run_test.dart` – group `WorkflowRun origin` passes with only the type renamed (SC02 parity)
  - **SATISFIES**: SC01, SC02

- **TI02** `Task.origin` is the one reader of a task's stored origin: no `origin` key or an unreadable value reads `RunOrigin.unknown`; a map with no `surface` and a string `channelType` reads as a chat origin of that surface with `recipientId`, `sessionKey` and `senderId`; a map with `surface` reads through `RunOrigin.fromJson`. `TaskOrigin`, its export and `test/channel/task_origin_test.dart` are gone.
  - Depends on TI01.
  - **Verify**: `packages/dartclaw_core/test/task/task_test.dart` – a new group `origin`: scenario S07's 0.28.1 map reads `googlechat` with recipient, session key and sender and no contact or display name; scenario S08's absent and non-map values read `unknown`; a `channelType: "bogus"` 0.28.1 map reads surface `bogus` with channel type `bogus`, which TI07's provenance then refuses
  - **SATISFIES**: S07, S08, SC01

- **TI03** `TaskService.create` and `WorkflowTaskService.create` take `RunOrigin origin = RunOrigin.unknown` and are the only writers of `configJson['origin']`. A known origin is written as its JSON; an `origin` key in the passed `configJson` is always dropped; an unknown origin writes no key.
  - Depends on TI01, TI02.
  - **Verify**: `packages/dartclaw_runtime/test/task/task_service_test.dart` – create with a Slack origin stores it and `Task.origin` equals it after `get`; create with `configJson: {'origin': <scenario S02's map>}` and no `origin` stores no `origin` key; create with neither stores none
  - **SATISFIES**: S02, S08

- **TI04** Operator-facing task creation records its surface. `/api/tasks` passes `api`, or `cli` on a `surface: "cli"` body field, and refuses any other `surface` with `400 INVALID_INPUT` (field `surface`, `allowedValues: ["cli"]`), creating nothing. The web form passes `web`. `dartclaw tasks create` sends the marker. `TaskCreationService.create` takes the origin from its caller and never reads one from the body.
  - Shared parser: `packages/dartclaw_runtime/lib/src/api/workflow_routes.dart#_parseSurfaceMarker` moves to `packages/dartclaw_runtime/lib/src/api/api_helpers.dart` as `parseSurfaceMarker(Object? raw)`, returning `({String? surface, Response? error})`: the bare surface `api` when `raw` is null, `cli` when it is `"cli"`, else a null surface and the 400 `INVALID_INPUT` response it answers today (field `surface`, `allowedValues: ["cli"]`). The run-start route and the task routes each build their own origin or resolver from the surface. Reuse it if it is already on the branch.
  - **Verify**: `packages/dartclaw_runtime/test/api/task_routes_test.dart` – group `POST /api/tasks`: no marker reads `api`; `cli` reads `cli`; `slack` is a 400 with `field: surface` and the task list is unchanged; scenario S02's forged `configJson.origin` stores `api` with no channel fields. `packages/dartclaw_runtime/test/web/pages/tasks_page_test.dart#task form creates through the shared service and redirects with HX-Location` – the created task's origin is `web`. `apps/dartclaw_cli/test/commands/tasks/tasks_commands_test.dart#create posts the expected payload` – the payload carries `surface: cli`. `packages/dartclaw_runtime/test/api/workflow_run_form_route_test.dart` – the three surface-marker tests stay green. `` cmd: test -z "$(git grep -n '_parseSurfaceMarker' -- packages)" `` – no private copy of the parser remains
  - **SATISFIES**: S01, S02

- **TI05** One function in `dartclaw_runtime/lib/src/mcp/` maps an MCP call's caller context to an origin. No turn gives `mcp`; a turn gives that turn's surface with its channel type, recipient, thread, session key and sender. `task_create` and `workflow_run` both use it, and `workflow_run` records starter `agent` (`taskToolPrincipal`). `task_create` keeps refusing a channel turn with no recipient or session key.
  - Depends on TI03. Pattern: `packages/dartclaw_runtime/lib/src/mcp/workflow_tools.dart#_start`, the turn-to-origin mapping that moves into the shared function.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/task_tools_test.dart` – group `task_create records the chat origin of the turn that asked for the task`: the Slack case also stores the thread; `a web turn and a caller with no turn record no origin` becomes web with session key only, plus `mcp` with nothing else; a scheduled turn records `cron`; the refusal case passes unchanged. `packages/dartclaw_runtime/test/mcp/workflow_tools_test.dart` – group `run origin`: `a caller that is running no turn records api, whatever the lane` now expects `mcp`, and every case asserts starter `agent`
  - **SATISFIES**: S03, S09

- **TI06** The remaining creators record their origin and starter. `/new` records a `googlechat` chat origin (recipient, session key, sender). A scheduled task records `cron`. The follow-up draft records its run's surface with no channel fields or sender. Runs from the web form, the JSON API and standalone `dartclaw workflow run` carry starter `operator`; webhook runs carry `github`.
  - Depends on TI03.
  - **Verify**: `packages/dartclaw_runtime/test/api/slash_command_handler_test.dart#/new creates a task, stores origin, and fires a slash_command event` – the origin reads as scenario S04 states. `packages/dartclaw_runtime/test/scheduling/scheduled_task_runner_test.dart#creates task when cron fires and no open task exists` – origin `cron`. `packages/dartclaw_workflow/test/workflow/workflow_builtin_code_review_test.dart` – group `follow-up draft`: a run with a Slack origin yields a draft whose origin is `slack` with every other field null. `packages/dartclaw_runtime/test/api/workflow_run_form_route_test.dart` – the web and JSON-API origin tests assert starter `operator`. `packages/dartclaw_runtime/test/api/github_webhook_test.dart#run origin: a webhook start records surface github with no channel fields` – starter `github`. `apps/dartclaw_cli/test/commands/workflow/workflow_run_command_standalone_test.dart#run origin: a standalone run stores surface cli with no channel fields` – starter `operator` read back from the file store
  - **SATISFIES**: S04, S09

- **TI07** The five readers act on `Task.origin`, and only on a chat origin. These are push-back delivery (`PushBackFeedbackDelivery` takes a `RunOrigin`, and the review service calls it only for a chat origin), task notifications, the failure-alert filter, `_resolveChannelRoute`, and delegated provenance. In `delegated_turn_provenance.dart` one mapper replaces `taskOriginProvenance` and `runOriginProvenance`. It returns null for a non-chat origin, throws `ArgumentError` for a channel type no `ChannelType` names, keeps `includeSender`, and passes the origin's thread. The `channel_test_helpers.dart` builders write origins `Task.origin` reads.
  - Depends on TI02. `_pushBackFeedbackDelivery`'s dartdoc says the turn starts "on the task's own session", but the code starts it on the origin channel's session: correct the dartdoc.
  - **Verify**: `packages/dartclaw_runtime/test/task/task_review_service_test.dart#push_back invokes PushBackFeedbackDelivery callback` – gets the chat origin, plus a web-origin task invokes nothing (scenario S05); `packages/dartclaw_runtime/test/runtime/service_wiring_push_back_delivery_test.dart#task_review push-back starts one turn on the task session` – one turn, channel provenance, no sender; `packages/dartclaw_runtime/test/task/task_notification_subscriber_test.dart` – an `mcp`-origin task posts nothing and a 0.28.1-keyed origin posts to its recipient (scenario S07); `packages/dartclaw_runtime/test/alerts/alert_classifier_test.dart` – the dm, group, web and cron scope cases pass with their titles renamed off the old type, plus an `mcp` origin and a `web` origin with a session key alert; `packages/dartclaw_runtime/test/runtime/service_wiring_notifications_test.dart` – a session whose task has a WhatsApp chat origin routes to its recipient, one whose task has an `mcp` origin falls back to the session key; `packages/dartclaw_runtime/test/task/task_executor_delegated_provenance_test.dart` – group `a delegated turn carries its requester` passes, plus an `mcp`-origin task keeps no provenance and a `bogus` channel type throws
  - **SATISFIES**: S05, S06, S07, S08

- **TI08** The `visual` seed writes scenario S10's origins and `created_by` values on the existing standalone-task and run fixtures, within each fixture's own insert. The review task carries none, so the profile also shows a record that predates origins.
  - Pattern: `apps/dartclaw_cli/tool/seed_visual_profile.dart#seedVisualProfile`. A run's origin is immutable after `insert`, and the live test requires a committed session per task, so the origins ride the fixtures' fixed ids rather than new records.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `seed_visual_profile_live_test.dart` passes with one added assertion. It reads the five origins and starters of scenario S10, confirms at least four distinct surfaces, and finds the review task `unknown`. The existing re-seed equality covers the one copy
  - **SATISFIES**: S10

- **TI09** The documents in the impact ledger describe the one origin: a task's origin set by the host at creation, `mcp` for a start with no calling turn, the run starter, and 0.28.1 task origins read in place. The glossary Run Origin row names tasks, `RunOrigin`, `mcp` and the starter. The diagram, rendered in both themes, names `RunOrigin`. The 0.29.0 CHANGELOG section gains an entry for the API change and the `surface` marker.
  - Depends on TI01–TI07.
  - **Verify**: `` cmd: test -z "$(git grep -n -w -E 'TaskOrigin|WorkflowRunOrigin' -- packages apps docs dev/architecture dev/state)" && git grep -q -F '`mcp`' -- dev/architecture/workflow-architecture.md && git grep -qi 'starter' -- docs/guide/web-ui-and-api.md && git grep -q -w 'RunOrigin' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q -w 'RunOrigin' -- dev/architecture/diagrams/channels-multi-user-governance.svg && git grep -q -w 'RunOrigin' -- CHANGELOG.md `` – no current file names either old type; each document states the new contract
  - **SATISFIES**: SC01, SC03

- **TI10** The package size targets and tier order are re-measured after the change.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0, with `dartclaw_core`, `dartclaw_workflow` and `dartclaw_runtime` passing their targets
  - **SATISFIES**: SC04


DECIDED: The moved type is named `RunOrigin`, after the glossary's Run Origin, and lives in `packages/dartclaw_core/lib/src/task/run_origin.dart`, because it now serves tasks as well as workflow runs – a decision to keep the `WorkflowRunOrigin` name would change only the identifier.
DECIDED: "Started through an MCP client" means a tool call with no calling turn (an external client on the gateway token or a named client, or an agent turn carrying no provenance), which records `mcp`; a call from a chat, web-chat or scheduled turn keeps that turn's surface. This follows the Decisions Log row that MCP starts record "`api` or the turn's surface today", and delegated identity needs a chat start's channel fields – an owner decision that every MCP start reads `mcp` would change the surface rule in TI05 while keeping the channel fields.
DECIDED: A run's starter mirrors what its task twin records in `created_by`: `operator` for web, API and CLI starts, `github` for the webhook, `agent` for `workflow_run`. A task's origin carries no starter, because its starter is `created_by` (FR6) – a wish for finer starters (the MCP caller's principal, the chat sender) would change TI05 and TI06 only.
DECIDED: Workflow child tasks store no origin and read `unknown` through `Task.origin`, their run's origin being the authority – if story S06 needs a child row's origin, it reads the run's.
DECIDED: A follow-up draft records its run's surface without channel fields or sender, so it shows where its run started but is never delegated as, or notified to, the chat requester (its text is model-written) – an owner wish to leave it origin-less, as 0.30's plan assumes, would drop one line from TI06.
DECIDED: The `POST /api/tasks` body accepts the workflow API's `surface` marker under the same rule (only `cli`, else `400`), so a CLI-created task reads `cli` – a decision that tasks have no CLI surface would make the CLI's tasks read `api`.
DECIDED: Origins ride the existing visual fixtures, not new fixed-id records as the plan's "Seed ownership" decision asks for other record kinds. A run's origin cannot be added after insert, and the live test ties every task to a committed session file. A reused database seeded before 0.29 therefore shows those records as `unknown`, which is true of records that predate origins – story S13 may move them to their own fixtures if its screen proof needs origins on a reused database.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before story S01 runs, and this story writes its entry into that section, adding no section or version pin. If the top section is not `0.29.0` when this story runs, it stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.
DECIDED: Code was read at `1ed267df7` on `feat/0.28.2`, the tip of the main `../dartclaw-public` checkout. `feat/0.29` does not exist yet, so the executor re-reads each cited symbol on `feat/0.29` before relying on it.


## Implementation Observations

- ASSUMPTION: "a matching `created_by`" for the seeded Slack task means `created_by` equals the origin's sender (`U0VISUAL`) – a reading that `created_by` should be a display name would change one fixture value and one live-test expectation.
- ASSUMPTION: `TaskCreationService.create` takes `{required RunOrigin origin}` and `shouldAlertTaskFailure` takes a `RunOrigin` instead of `configJson` (the failure-alert filter reads `Task.origin`, TI07) – both are `dartclaw_runtime` public API changes, named in the CHANGELOG SDK sentence; keeping the map signature would need a second origin reader.
- ASSUMPTION: the `dartclaw_testing` helper `channelOriginJson` became `channelOrigin` returning a `RunOrigin`, and `putTaskInReview` gained `origin:` (TI07's "builders write origins `Task.origin` reads"), because `TaskService.create` now drops an origin passed in `configJson` – a wish to keep the JSON helper would change only the test helper's shape.
- ASSUMPTION: the visual seed writes `configJson['origin']` itself from `RunOrigin.toJson()`, because it inserts rows through the repository, not `TaskService.create` – it is a dev tool; moving it onto the task service would also change how its tasks are timestamped and transitioned.
- ASSUMPTION: `channel-messaging-architecture.md` §4.4 is retitled "Run origin" (anchor `#44-run-origin`, the governance diagram's link updated) and the glossary lists "task origin" as a synonym to avoid, so the one term is Run Origin – a wish for a task-specific heading changes the heading and the diagram link only.
- The FIS constraint about another session's uncommitted edits to `task_executor.dart`, `task_executor_helpers.dart` and `task_execution_policy_routing_test.dart` did not apply in this worktree (clean at `7ef40decf`); the three files were left untouched anyway and `delegatedTurnProvenance(Task, WorkflowRunRepository?)` keeps its signature.
- Test integrity: `task_notification_subscriber_test.dart` "ignores unknown channel types in task origin" seeded its 0.28.1 origin through `TaskService.create`, which now drops it, so it passed vacuously; it now inserts the stored row through the repository.
- Tidies: removed the now-unused `sourceMessageId` parameter of private `_handleNew` (`api/slash_command_handler.dart`); corrected the `_pushBackFeedbackDelivery` dartdoc (FIS-directed); sorted the `dartclaw_core` `show` lists where `RunOrigin` was added.
- For story S06: `Task.origin` and `RunOrigin.starter` are the readers; workflow child tasks read `unknown` (their run's origin is the authority). For story S13: a PostgreSQL namespace seeded before 0.29 keeps its fixtures' `unknown` origins, since the seed skips existing records.
- NOTICED BUT NOT TOUCHING: `SlashCommandExecutor.handle` in `dartclaw_google_chat` still declares `sourceMessageId`, which no implementation reads now – outside this story's files (sibling story running in parallel); dropping it is a one-parameter API change in that package.
- Deferred to plan-final verification: the full tier (`mise check-full`), per `--no-full-tier`. Nothing else deferred.

Proof lines (final tree):
- TI01/TI02: `dart test packages/dartclaw_core/test/task/run_origin_test.dart packages/dartclaw_core/test/task/task_test.dart` -> exit=0, +54: All tests passed!; `packages/dartclaw_workflow/test/workflow/workflow_run_test.dart`, `workflow_builtin_code_review_test.dart`, `file_workflow_run_repository_test.dart` -> exit=0, +40: All tests passed!
- TI03: `packages/dartclaw_runtime/test/task/task_service_test.dart` -> exit=0, +42: All tests passed!
- TI04: `task_routes_test.dart` -> exit=0, +79; `web/pages/tasks_page_test.dart` -> exit=0, +23; `workflow_run_form_route_test.dart` -> exit=0, +13; `apps/dartclaw_cli` `tasks_commands_test.dart` + `workflow_run_command_standalone_test.dart` -> exit=0, +34; `test -z "$(git grep -n '_parseSurfaceMarker' -- packages)"` -> exit=0
- TI05: `mcp/task_tools_test.dart` -> exit=0, +53; `mcp/workflow_tools_test.dart` -> exit=0, +18
- TI06: `api/slash_command_handler_test.dart` -> exit=0, +11; `scheduling/scheduled_task_runner_test.dart` -> exit=0, +18; `api/github_webhook_test.dart` -> exit=0, +17; follow-up draft and standalone run as above
- TI07: `task/task_review_service_test.dart` -> exit=0, +52; `runtime/service_wiring_push_back_delivery_test.dart` -> exit=0, +1; `task/task_notification_subscriber_test.dart` -> exit=0, +12; `alerts/alert_classifier_test.dart` -> exit=0, +30; `runtime/service_wiring_notifications_test.dart` -> exit=0, +6; `task/task_executor_delegated_provenance_test.dart` -> exit=0, +14
- TI08: `bash dev/tools/postgres_contract.sh` -> exit=0, "PostgreSQL plain and pgvector gates passed" (CLI lane incl. `seed_visual_profile_live_test.dart`: +9: All tests passed!)
- TI09: the TI09 `git grep` chain -> exit=0; governance diagram rendered in light and dark and inspected; `xmllint --noout` clean
- TI10: `dart run dev/tools/arch_check.dart` -> exit=0, PASS summary: 18/18 checks passed.; `dart test dev/fitness` -> exit=0, +122: All tests passed!
- Fast tier: `mise check` -> exit=0 (format 0 changed, analyze No issues found!, arch 18/18, +29: All tests passed!)

Reviewed: a fresh reviewer subagent ran `andthen:review --quick --fix --auto` (code lens, Critic posture) over the change against this FIS and tried to falsify all 13 attested claims; none broke. One finding: F1 (LOW) a 124-character dartdoc line in `follow_up_draft.dart`, fixed in the repair round (comment only). Nothing open. The security lens did not run; origin forgery was checked under the code lens.
