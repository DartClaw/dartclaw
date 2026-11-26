# S01: Review-Feedback Record

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S01

## Feature Overview and Goal

**Intent**: The owner's review feedback is the richest signal of what the factory gets wrong, yet only the latest push-back survives and a reject comment is never kept; this walking skeleton keeps every web-UI review round as an append-only record and proves the review → record → read leg end to end, fixing the table, names and seams stories S02, S03, S08 and S10 build on.

**Expected Outcomes**:

- [OC01] Every accept, reject or push-back of a task from the web UI is kept as its own feedback row with resolution, comment, resolver and time, and the review does not take effect without its row.
- [OC02] The operator lists feedback from the CLI, filtered by project, task, run, step, resolution, resolver kind and time range, newest first, as a table or as JSON.
- [OC03] An existing database at the released 0.28.1 shape opens under this release with every past push-back kept as a feedback row, and every other non-current shape, the 0.27 one included, still refuses without change.
- [OC04] The `visual` profile holds a task with a push-back round and its feedback row.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes on `feat/0.29` in the main `../dartclaw-public` checkout, so read each relative to that root (`../dartclaw-public/packages/x` is `packages/x` there); Proof and Verify targets are public-root-relative. Paths starting `docs/` are private and arrive in the exported bundle under `dev/bundle/docs/`. The preflight note cites code at `7f3b80fba` (v0.28.1); line numbers have drifted, so read by symbol.

- `docs/specs/0.29/plan.json` – the `sharedDecisions` "One admitted schema transition", "One feedback writer and the resolver kinds", "Seed ownership" and "Impact ledger, merge rules and checkout" bind this story; this FIS fixes their names (§ Architecture Decision).
- `docs/specs/0.29/prd.md#fr1-review-feedback-record` – row content, resolution values, resolver kinds, the transaction and failure rules, the retry rule, the backfill, the standalone exclusion. This story covers the web surface; the other task surfaces are story S02, gates story S03.
- `docs/specs/0.29/prd.md#data-requirements` – the feedback record's fields.
- `docs/specs/0.29/prd.md#constraints` – the one-transition schema rule and Proportionality (megabytes, one administrator).
- `docs/specs/0.29/prd.md#non-functional-requirements` – the 20 ms p95 row write and "0 status transitions without a row".
- `docs/specs/0.29/prd.md#decisions-log` – planning rows: the transition replaces the 0.27 one; backfill task push-back only; git side effects repeated without harm on retry; timeouts and standalone write none.
- `docs/specs/0.29/prd.md#fr9-seeded-factory-data` – the seeded push-back round and the one-copy rule.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#1b-task-review-db-writes-transactions-git-order-_reviewunlocked` – where `_reviewUnlocked` writes, what commits in which transaction, and why the row must join `_persistTransition`'s transaction.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#2-schema-gate-and-admitted-transitions` – how `_differences` reports a missing table and its indexes, and the tests that pin the gate.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#4-seed-and-visual-checks-fr9` – the seed's whole-fixture skip and its live test.
- `../dartclaw-public/dev/adrs/045-pluggable-database-backend.md#028-amendment-preserve-pre-origin-workflow-runs` – the bounded-transition contract this story moves from the 0.27 shape to the 0.28.1 shape.
- `../dartclaw-public/dev/adrs/060-postgresql-only-storage.md#decision` – clause 6 forbids a migration framework; clause 7 is the standalone file store that writes no rows.


## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A web push-back and a web accept are listed by the CLI, end to end**
  - **Given** hosted PostgreSQL storage and task "Add retry to sync" in `review`, bound to project `acme`
  - **When** the operator pushes it back from the web UI with "Read the project's skills first", the task returns to `review`, the operator accepts it from the web UI with no comment, and then runs `dartclaw feedback list --task <id>` and the same with `--json`
  - **Then** both outputs hold exactly two rows, the accept first: `accept` with empty text and `push_back` with "Read the project's skills first", each with resolver kind `admin`, surface `web`, project `acme` and the time of its review

- **S02 [OC01] A reject comment is kept**
  - **Given** a task in `review`
  - **When** the operator rejects it from the web UI with "Wrong module"
  - **Then** the task is `rejected` and its one feedback row is `reject` with text "Wrong module"

- **S03 [OC01] [runtime] A review without its row does not take effect**
  - **Given** a task in `review`, and the feedback row cannot be written (the table is unavailable)
  - **When** the operator accepts it, and separately pushes it back with a comment, from the web UI
  - **Then** each attempt re-renders the task page with an error; the task is still in `review` with its previous config (no push-back comment stored), no status-change event is recorded and no feedback row exists; once the row can be written, the same action succeeds with exactly one row. A review that loses a concurrent status change to another writer likewise leaves no row.

- **S04 [OC01] A retried accept repeats its git side effects without harm**
  - **Given** an accept whose merge (local task) or push and pull request (project-backed task) completed but whose status transition then failed, leaving the task in `review`
  - **When** the operator accepts again
  - **Then** the task is `accepted` with one `accept` row; the local task's change is on the base branch once; the project-backed task still has its worktree until the transition commits, and keeps the first attempt's pull request URL with no second pull request requested

- **S05 [OC02] The CLI filters, orders and reports no match**
  - **Given** feedback rows across two projects, three tasks, one workflow run with a child task, three resolutions, two resolver kinds and three days
  - **When** the operator lists with each of `--project`, `--task`, `--run`, `--step`, `--resolution`, `--resolver-kind`, and `--since`/`--until`, and with a filter combination matching nothing
  - **Then** each listing holds exactly the matching rows, newest first, `--run` including the child task's rows; the no-match listing prints `No feedback found.` and, with `--json`, an empty list

- **S06 [OC02] An invalid filter is refused, naming it**
  - **When** the operator runs `dartclaw feedback list --resolver-kind boss`, or calls `GET /api/feedback?resolution=maybe` or `?since=notadate`
  - **Then** the CLI exits non-zero naming `--resolver-kind` and its allowed values without calling the server; the API answers 400 `INVALID_PARAM` naming the field

- **S07 [OC01] Deleting a task keeps its feedback rows**
  - **Given** an accepted task with two feedback rows
  - **When** the task is deleted
  - **Then** `dartclaw feedback list --task <id>` still lists both rows

- **S08 [OC03] [runtime] Upgrading a 0.28.1 database keeps every push-back**
  - **Given** a database at the released 0.28.1 shape holding task A (project `acme`) with two `pushBack` events, a `pushBack` event whose task was deleted, and a `pushBack` event whose details are not valid JSON
  - **When** `dartclaw serve` prepares it
  - **Then** the feedback table exists with four `push_back` rows, each with resolver kind `unknown` and its event's time: A's two with their comments and project `acme`, the deleted task's with its comment and no project, the malformed one with empty text; the marker and every other row are unchanged; a second prepare writes nothing

- **S09 [OC03] [runtime] Every other shape refuses unchanged, and a failed upgrade rolls back**
  - **Given** a store at the 0.27 shape (no `workflow_runs.origin_json`); the 0.28.1 shape plus another missing column, table or mismatched column; a feedback table missing one of its indexes; an absent, empty, duplicated, malformed or non-1 marker
  - **When** `prepare` runs on each; and `validateCurrent` runs on the exact 0.28.1 shape; and `prepare` runs on the 0.28.1 shape with a failure injected at each transition statement, backfill inserts and re-validation included
  - **Then** each `prepare` refuses with reset/recreate guidance and the catalog unchanged; `validateCurrent` refuses without writing and names `dartclaw serve`; each injected failure leaves the 0.28.1 shape and its rows exactly as before, and a retry converges to the current schema

- **S10 [OC01] Without a feedback store, a review transition proceeds and records nothing**
  - **Given** a task service with no feedback store, as the standalone file store has
  - **When** a transition is applied with a feedback row
  - **Then** the transition commits as it does today and no row is written anywhere

- **S11 [OC04] [runtime] The visual profile seeds one push-back round, once**
  - **Given** a `visual` database, fresh or already seeded by 0.28.1
  - **When** the seed runs, and runs again
  - **Then** it holds a task in `review` whose events record queued, running, review, the push-back with its comment, running and review again, with one `push_back` feedback row (resolver kind `admin`, surface `web`, that comment), and exactly one copy of each after the second run

- **S12 [OC01] [runtime] Writing the row stays cheap**
  - **When** 200 review transitions with a feedback row run against local PostgreSQL
  - **Then** the p95 time the row append adds inside the transition's transaction is under 20 ms


## Structural Criteria

- **SC01** Feedback rows are append-only: no code updates or deletes `review_feedback` rows, and the table has no foreign key to `tasks` or `workflow_runs`.
- **SC02** `PostgresSchemaGate` carries exactly one admitted transition, from the released 0.28.1 shape; the 0.27 `workflow_runs.origin_json` transition and its legacy-origin path are gone.
- **SC03** The `repository.review_feedback` contract group exists, is registered in `contract_groups.json`, and runs in the PostgreSQL gate.
- **SC04** The package size targets and the per-file limit pass when re-measured on the finished tree.
- **SC05** Every document that describes the schema gate, task review storage, the HTTP API, the CLI or the glossary states this story's contract: the 0.28.1 transition (not 0.27), the `review_feedback` record, `GET /api/feedback`, `dartclaw feedback list`, and the Review Feedback row.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_core/lib/src/` – new `task/review_feedback.dart` and `storage/review_feedback_repository.dart`; `storage/schema_identity.dart`; `storage/postgres_schema_gate.dart`; the core barrel
- `../dartclaw-public/packages/dartclaw_core/test/storage/` – `postgres_schema_gate_live_test.dart`, `schema_identity_test.dart`, `contract/repository_contract.dart`, `contract/contract_groups.json`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – `task/task_service.dart`, `task/task_review_service.dart`, `task/task_action_service.dart`, `web/pages/tasks_page.dart`, new `api/review_feedback_routes.dart`, `runtime/storage_wiring.dart`, `runtime/service_wiring_builder.dart`, `server_deps.dart`, `server.dart`
- `../dartclaw-public/apps/dartclaw_cli/` – new `lib/src/commands/feedback/` (group and `list`), `lib/src/runner.dart`, `lib/src/commands/connected_command_support.dart`, `lib/src/commands/traces/traces_list_command.dart`, `tool/seed_visual_profile.dart`, `test/tool/seed_visual_profile_live_test.dart`
- `../dartclaw-public/dev/tools/postgres_contract.sh` – the new live suites in the plain lane
- Documents per the ledger below

### Impact ledger
- **Schema**: new table `review_feedback`, its indexes and the branch's one admitted transition, 0.28.1 → 0.29, which replaces the 0.27 origin transition and backfills task push-backs. Stories S05 and S10 extend the same transition and expected shape. No epoch bump, no foreign key.
- **Packages**: `dartclaw_core` (row type, repository, schema identity and gate, contract group), `dartclaw_runtime` (task service, review and action services, task review route, feedback HTTP route, storage and server wiring), `apps/dartclaw_cli` (feedback command, seed tool), `dev/tools/postgres_contract.sh`. Sizes re-measured by TI11.
- **Service wiring**: the repository is constructed in its own block of the PostgreSQL branch of `storage_wiring.dart`; nothing is added to `harness_wiring.dart`, `service_wiring.dart` or `workflow_service.dart`. No MCP tool, no config key.
- **Documents**: `dev/adrs/045-pluggable-database-backend.md` (a 0.29 amendment) and its `dev/state/DECISIONS.md` row; `dev/architecture/data-model.md` (schema gate, tables, "Current through"); `dev/architecture/task-execution-architecture.md` (review path); `dev/architecture/system-architecture.md` (gate sentence); `dev/architecture/cli-api-architecture.md` (route and command tables); `dev/architecture/diagrams/system-storage-startup.svg` (names the 0.27 transition) and `data-entities.svg` (the new entity); `packages/dartclaw_core/CLAUDE.md` (schema gate bullet); `docs/guide/architecture.md` (schema-upgrade sentence); `docs/guide/cli-reference.md`; `docs/guide/web-ui-and-api.md`; `docs/guide/tasks.md` (review section); `dev/state/UBIQUITOUS_LANGUAGE.md` § Task & Review row Review Feedback; `CHANGELOG.md` 0.29 section only. No `sidebar.dart` edit.

### What We're NOT Doing
- Rows from the HTTP API, CLI, channel, MCP `task_review` and automatic (`auto-accept`, `completionAction: accept`) paths, and telling the CLI from the API – story S02. Until then those paths pass no resolver and write no row.
- The MCP read tool for agents – story S02, over this story's repository and filter.
- Gate rows and the gate's transaction – story S03; the table already carries run, step and revision.
- Recovering earlier gate rounds – the Decisions Log backfills task push-back only.
- A file-backed feedback store for standalone runs – PRD § Out of Scope.
- Admitting 0.27 stores – the shared decision allows one transition; they start once on 0.28.x first.
- A web page for feedback, retention or pruning – no FR asks; rows are kept without limit (megabytes).
- Rendering the seeded rows on a page in the seed's live test – story S13.


## Architecture Decision

**Approach**: One append-only `review_feedback` table owned by `dartclaw_core`, written only through `ReviewFeedbackRepository.append` on the shared backend; task rows are appended by `TaskService.transition` inside the one transaction that commits the status change, and the web review route hands the `admin`/`web` resolver down. The read path mirrors traces: repository → `GET /api/feedback` → `dartclaw feedback list`.
**Why this over the floor**: the floor, keeping review history in `task_events`, is ruled out by FR1: rows need resolver, surface, and a gate's run, step and revision, must commit in the status transition's transaction (task events are written after it commits), and are a new record in § Data Requirements.
**Flow**: `POST /tasks/<id>/review` → `TasksPage` → `TaskActionService.review(resolver:)` → `TaskReviewService` (git side effects, then builds the row) → `TaskService.transition(feedback:)` → one transaction {`tasks` conditional update, agent execution when it changes, `append`} → after commit, task events and the event bus as today. Read: CLI → `GET /api/feedback` → `ReviewFeedbackRepository.list`.

**Names later stories build on** (each fixed here):
- **Row**: `ReviewFeedback` in `../dartclaw-public/packages/dartclaw_core/lib/src/task/review_feedback.dart`, exported from the core barrel: `id`, `taskId?`, `runId?`, `projectId?`, `stepId?`, `revision?`, `resolution`, `text` (empty when none), `resolver`, `createdAt` (UTC). A task row has `taskId`, plus `runId` when the task belongs to a workflow run; a gate row (story S03) has `runId` and `stepId` and no `taskId`; a row with neither is refused.
- **Resolution**: `ReviewFeedbackResolution` – `accept`, `reject`, `push_back`, `approved`, `rejected`, `changes_requested`, stored and serialized as those strings.
- **Resolver**: `ReviewResolver` – `kind` (`ReviewResolverKind`: `admin`, `channel`, `agent`, `mcp`, `system`, `unknown`), `surface` (a string: `web` here; story S02 adds `cli`, `api`, `mcp`, `system` and channel types such as `googlechat` and `slack`; backfill uses `unknown`), `id?` and `displayName?`. A channel resolution stores the channel type as its surface and the sender id as its `id`. The web UI resolver is `admin`/`web` with no id.
- **Repository**: `ReviewFeedbackRepository(DatabaseBackend)` in `../dartclaw-public/packages/dartclaw_core/lib/src/storage/review_feedback_repository.dart`. `append(ReviewFeedback)` is the one append entry point: one INSERT on the backend, so it joins the caller's transaction and never opens one. `list(ReviewFeedbackFilter, {limit, offset})` returns rows newest first (`created_at`, then `id`, descending). No update or delete.
- **Filter**: `ReviewFeedbackFilter` – `projectId`, `taskId`, `runId`, `stepId`, `resolution`, `resolverKind`, `since`, `until` (inclusive) – shared by the route, story S02's MCP tool and stories S08 and S10.
- **Table** `review_feedback`: `id` TEXT primary key; `task_id`, `run_id`, `project_id`, `step_id` TEXT; `revision` bigint; `resolution`, `resolver_kind`, `surface`, `created_at` TEXT NOT NULL; `text` TEXT NOT NULL DEFAULT `''`; `resolver_id`, `resolver_name` TEXT; indexes for the task, run, project and time filters; no foreign key.
- **Task seam**: `TaskService.transition(..., ReviewFeedback? feedback)`; `TaskService` receives the repository from the PostgreSQL branch of storage wiring and skips the row when it has none (the standalone file branch). `TaskReviewService.review(..., ReviewResolver? resolver)` and `TaskActionService.review(taskId, input, {ReviewResolver? resolver})` build and forward it; a null resolver writes no row.
- **Read surfaces**: `GET /api/feedback` with query `projectId`, `taskId`, `runId`, `stepId`, `resolution`, `resolverKind`, `since`, `until`, `limit` (default 50, max 500), `offset`, answering `{"feedback": [<row JSON>]}`; `dartclaw feedback list` with `--project`, `--task`, `--run`, `--step`, `--resolution`, `--resolver-kind`, `--since`, `--until` (ISO-8601 or relative `30m`/`2h`/`7d`), `--limit`, `--json`.
- **Admitted transition**: it starts from the released shape before 0.29, which is 0.28.1's (0.28.2 changes no DDL), so its refusal text, its test group name and the CHANGELOG line call the source shape 0.28.x. In `PostgresSchemaGate.prepare`, one list of 0.29 additions, each pairing the gate differences it repairs (here `missing table review_feedback` plus each of its index lines) with its DDL and an optional data step (here the backfill). A current-epoch store whose differences are exactly the list's union is transitioned in one transaction that re-validates before commit. Stories S05 and S10 append to the list and to `schema_identity.dart`.


## Constraints & Gotchas

- **Constraint**: nested transactions throw `NestedTransactionError`, and `_persistTransition` opens a transaction only when the agent execution changes. – Workaround: with a feedback row it always opens the one transaction and appends inside it; nothing may wrap it in another.
- **Constraint**: existing TEXT timestamps (`task_events.timestamp` among them) are local `DateTime.toIso8601String()` values without an offset, while range filters and ordering compare text. – Workaround: `createdAt` is stored as UTC ISO-8601; the backfill parses each event time in Dart and converts it.
- **Constraint**: a backfill that throws makes `serve` refuse to start. – Workaround: decode each `pushBack` event's `details` in Dart inside the transition's transaction, as `TaskEventService#_eventFromRow` tolerates; unparseable details give empty text. Ids derive from the event id, so the backfill is deterministic.
- **Constraint**: PostgreSQL live suites are tagged `integration` and skipped by default; `bash dev/tools/postgres_contract.sh` runs them (Docker, or `DARTCLAW_TEST_POSTGRES_URL`). A new live file not added to that script never runs in the gate.
- **Constraint**: the transition admits exactly the released 0.28.1 shape, so a database prepared by a build of this story refuses once story S05 or S10 extends the transition. – Workaround: recreate branch-local development databases; `visual` uses a disposable database per launch unless `DARTCLAW_POSTGRES_URL` is set.
- **Constraint**: at authoring time another session's uncommitted edits sit in `CHANGELOG.md`, `dev/state/DECISIONS.md`, `packages/dartclaw_runtime/lib/src/task/task_executor.dart`, `task_executor_helpers.dart`, `version.dart` and the pubspecs. – Workaround: leave the executor files alone, and commit only this story's hunks of `CHANGELOG.md` and `DECISIONS.md`.


## Implementation Plan

### Implementation Tasks

- **TI01** Fresh schemas create `review_feedback` and its indexes with no foreign key; `prepare` applies the one admitted 0.28.1 → 0.29 transition with the backfill, its refusal action names the 0.28.x shape, and the 0.27 origin transition is removed.
  - Pattern: `postgres_schema_gate.dart#_addOriginColumn` (transaction, then re-validate) is the precedent the new transition replaces. The `released 0.27 workflow run transition` group in `packages/dartclaw_core/test/storage/postgres_schema_gate_live_test.dart` becomes a 0.28.x group with the same kinds of case, its store built by preparing the current schema and dropping `review_feedback`.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the 0.28.x group passes with every clause of scenarios S08 and S09, and each refusal names the 0.28.x shape; `cmd: dart test --reporter=failures-only packages/dartclaw_core/test/storage/schema_identity_test.dart` – the three lists agree and the `CREATE TABLE review_feedback` statement contains no `REFERENCES`; `` cmd: test -z "$(git grep -n -E '_addOriginColumn|_missingOriginColumn|admitLegacyOrigin' -- packages)" ``
  - **SATISFIES**: S08, S09, SC01, SC02

- **TI02** `ReviewFeedback`, its enums, `ReviewResolver`, `ReviewFeedbackFilter` and `ReviewFeedbackRepository` exist as named in § Architecture Decision, the row type exported from the core barrel with dartdoc on its contract.
  - Pattern: `../dartclaw-public/packages/dartclaw_core/lib/src/storage/turn_trace_service.dart#TurnTraceService` (backend-bound service with filtered, paged reads).
  - Depends on TI01.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `[contract:repository.review_feedback]` group in `packages/dartclaw_core/test/storage/contract/repository_contract.dart` passes: every field round-trips, `createdAt` reads back in UTC, a row with neither task nor run is refused, each filter of scenario S05 returns exactly its rows newest first with the `id` tie-break, `since`/`until` are inclusive, `limit`/`offset` page; the group is registered and `contract_groups_check.dart` passes; `` cmd: test -z "$(git grep -n -i -E '(update|delete from) review_feedback' -- packages apps)" `` – no code changes or removes a row
  - **SATISFIES**: S05, SC01, SC03

- **TI03** `TaskService.transition` commits a supplied feedback row in the transaction of the status change: a lost conditional update appends nothing, a failed append commits nothing, and a service with no repository commits the transition and writes nothing; storage wiring hands the repository to `TaskService` in the PostgreSQL branch only, in its own block.
  - Depends on TI02. Make the row unwritable by renaming the table away and back, never by dropping it: `prepare` would re-admit the missing table and backfill.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `packages/dartclaw_runtime/test/task/task_service_review_feedback_postgres_live_test.dart` in the plain lane's runtime list passes: a `review → running` push-back with a row commits both; with the table renamed away the transition throws and the task row, its config and its events are unchanged; a transition losing to a concurrent status change leaves no row; the p95 of scenario S12 is under 20 ms over 200 transitions; `packages/dartclaw_runtime/test/task/task_service_test.dart` – a new case without a repository commits a transition handed a row
  - **SATISFIES**: S03, S10, S12

- **TI04** A web-UI review hands `TaskService.transition` one row: the action's resolution, the trimmed comment or empty text, `taskProjectId`, the task's workflow run id, the `admin`/`web` resolver and the transition time; a review given no resolver hands none; a failed transition re-renders the task page with an error and the task unchanged.
  - Pattern: the existing refusal path in `tasks_page.dart#_handleAction` (toast on the re-rendered detail page).
  - Depends on TI03.
  - **Verify**: `packages/dartclaw_runtime/test/task/task_review_service_test.dart` – new cases with a task service recording the `feedback` it receives: push-back carries " Read the project's skills first " trimmed, reject carries "Wrong module", accept without a comment carries empty text, each with project, run id and resolver; no resolver hands `null`; `packages/dartclaw_runtime/test/web/pages/tasks_page_test.dart` – a new case: `POST /tasks/<id>/review` reaches the review service with resolver kind `admin`, surface `web`, and a transition that throws renders the detail page with an error toast and leaves the task in `review`
  - **SATISFIES**: S01, S02, S03

- **TI05** A retried accept is harmless: a project-backed accept removes its worktree only after the status transition commits, and reuses the pull request URL its earlier attempt stored instead of requesting another.
  - The non-project accept already cleans up after the transition; the project-backed special case in `_reviewUnlocked` goes with this change.
  - **Verify**: `packages/dartclaw_runtime/test/task/task_review_service_test.dart` – new cases whose first transition throws once: the project-backed task keeps its worktree, the retry accepts it, the fake PR creator is called once and the task's PR artifact holds the first URL; the local task's retry merges with "nothing to commit" as success and the base branch carries the change once; each retry hands exactly one `accept` row
  - **SATISFIES**: S04

- **TI06** `GET /api/feedback` parses and validates its query, answers 400 `INVALID_PARAM` naming the field for an unknown `resolution` or `resolverKind`, an unparsable `since`/`until`, or a bad `limit`/`offset`, and returns `{"feedback": [...]}` from the repository; it is mounted when the repository is wired, through `ServerTaskDeps`.
  - Pattern: `../dartclaw-public/packages/dartclaw_runtime/lib/src/api/trace_routes.dart#traceRoutes` and its mount in `server.dart`.
  - Depends on TI02.
  - **Verify**: `packages/dartclaw_runtime/test/api/review_feedback_routes_test.dart` – each invalid parameter answers 400 naming its field before the repository is touched; valid parameters reach the repository as the matching `ReviewFeedbackFilter`, `limit` defaults to 50 and caps at 500, and the rows serialize with keys `id`, `taskId`, `runId`, `projectId`, `stepId`, `revision`, `resolution`, `text`, `resolver` (`kind`, `id`, `displayName`), `surface`, `createdAt`
  - **SATISFIES**: S05, S06

- **TI07** `dartclaw feedback list`, registered in `runner.dart`, sends its filters to `GET /api/feedback`, prints a table or the JSON list, prints `No feedback found.` for none, and refuses an unknown `--resolution` or `--resolver-kind` as a usage error listing the allowed values.
  - Pattern: `../dartclaw-public/apps/dartclaw_cli/lib/src/commands/traces/traces_list_command.dart#TracesListCommand`; move its `_normalizeDateFilter` into `connected_command_support.dart` and use it from both.
  - **Verify**: `apps/dartclaw_cli/test/commands/feedback/feedback_commands_test.dart` – over `FakeApiTransport`: each flag lands as its query parameter, `--since 2h` arrives as an ISO time, the table header has columns CREATED, RESOLUTION, RESOLVER, SURFACE, TASK, RUN, STEP, PROJECT, TEXT, `--json` prints the server's list, an empty answer prints `No feedback found.` and `[]` with `--json`, and `--resolver-kind boss` exits non-zero naming the flag with no request sent; `apps/dartclaw_cli/test/commands/traces/traces_commands_test.dart` passes unchanged
  - **SATISFIES**: S05, S06

- **TI08** The walking skeleton runs against PostgreSQL in the contract gate: it drives the real `TasksPage` review route over PostgreSQL repositories, serves `GET /api/feedback` on loopback, and reads it with `dartclaw feedback list` through a real API client.
  - Depends on TI04, TI06, TI07. Place it in `apps/dartclaw_cli/test/commands/feedback/review_feedback_postgres_live_test.dart` (the CLI package reaches the runtime), add it to the plain lane's CLI list; reuse `packages/dartclaw_core/test/storage/postgres_live_support.dart#withPostgresBackend` as the seed's live test does.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the file runs with a positive test count and passes scenario S01's push-back and accept with both outputs, scenario S02's reject, scenario S03 with the table renamed away and back, and scenario S07's deletion
  - **SATISFIES**: S01, S02, S03, S07

- **TI09** The `visual` seed adds a standalone task in `review` with one push-back round – its status events, a `pushBack` event with its comment, and one `push_back` feedback row (`admin`/`web`) – under its own fixed ids and existence check, inside the seed's transaction.
  - A new fixture, not an existing task: the seed skips a fixture whole when its task exists, so rows on an existing task never reach a database seeded by 0.28.1.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` passes with its first test asserting the fixture's status, its events in order and its one row's fields, and its re-seed test asserting one copy of the task, its events and its row after a second seed and after seeding a database that already holds the 0.28.1 fixtures
  - **SATISFIES**: S11

- **TI10** The documents in the impact ledger state this story's contract: the 0.28.1 transition wherever the 0.27 one was described (prose, ADR-045 0.29 amendment saying 0.27 stores start once on 0.28.x and a 0.28.1 binary still opens a 0.29 store, its DECISIONS row, `system-storage-startup.svg`); `review_feedback` in `data-model.md` and `data-entities.svg` (both SVGs re-rendered in both themes per that directory's `README.md`); the row's write in the task review path of `task-execution-architecture.md` and the review section of `docs/guide/tasks.md`; `GET /api/feedback` and `dartclaw feedback list` in the API and CLI docs; the Review Feedback glossary row; an entry in the `## [0.29.0]` section of `CHANGELOG.md` that names the read-only commands refusing a 0.28.x store until `serve` has run.
  - **Verify**: `` cmd: test -z "$(git grep -n -e 'released 0.27' -e 'admitted 0.27 transition' -e 'origin_json` gets the column' -e 'origin_json` as the only difference' -- docs/guide dev/architecture packages/dartclaw_core/CLAUDE.md)" `` – no document still names the 0.27 transition; `` cmd: git grep -q 'review_feedback' -- dev/architecture/data-model.md && git grep -q '0.29 [Aa]mendment' -- dev/adrs/045-pluggable-database-backend.md && git grep -q 'feedback list' -- docs/guide/cli-reference.md && test "$(git grep -l '/api/feedback' -- docs/guide/web-ui-and-api.md dev/architecture/cli-api-architecture.md | wc -l)" -eq 2 && git grep -q '^| Review Feedback |' -- dev/state/UBIQUITOUS_LANGUAGE.md `` – each document carries its part; `` cmd: sed -n '/^## \[0\.29\.0\]/,/^## \[0\.28/p' CHANGELOG.md | grep -q '0\.28\.x' `` – the entry sits in the 0.29.0 section and names the 0.28.x store
  - **SATISFIES**: SC05

- **TI11** The package size targets and the per-file limit are re-measured after the change, and every touched package passes or carries a reviewed exception note.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_core`, `dartclaw_runtime` and `dartclaw_cli` within target; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC04

DECIDED: The web UI resolver is kind `admin`, surface `web`, with no id or display name, because a web session carries no principal – a principal on web sessions would fill them.
DECIDED: `surface` is a free string and there is no channel-type column; a channel resolution stores the channel type as surface and the sender id as resolver id – a need to tell two surfaces of one channel apart would add a column inside the transition.
DECIDED: A task's row carries the task's workflow run id when it has one, so `--run` lists child-task rows beside gate rows and they survive task deletion – story S08 or S10 needing gate rows alone filters on a null task id.
DECIDED: Only the web review route passes a resolver in this story; the HTTP API, CLI, channel, MCP and automatic paths write no row until story S02 – executing S02 late would leave those reviews unrecorded in between.
DECIDED: The retry rule is met for project-backed accepts by removing the worktree after the transition commits and reusing the stored pull request URL, not by looking the pull request up on GitHub – a path that can push and create a PR without storing its URL would need the lookup.
DECIDED: The one admitted transition replaces the 0.27 one, so a 0.27 database starts once on 0.28.x first, and ADR-045 gains a 0.29 amendment saying so – an owner decision to keep 0.27 admitted needs a second transition the shared decision forbids.
DECIDED: The backfill takes the project from `tasks.project_id` only, so a push-back on a task with a legacy `configJson.projectId`, or on a deleted task, has no project; its surface is `unknown` and its resolver has no id – a need for those projects would add a JSON read of `config_json` to the backfill.
DECIDED: `GET /api/feedback` defaults to 50 rows, caps at 500 and pages by offset, as `/api/traces` does – a need to export every row would add paging to the CLI.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before this story runs, and this story writes its entry into that section, adding no section or version pin (`dev/tools/check_versions.sh` holds the top section to the pinned version). If the top section is not `0.29.0` when this story runs, it stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.


## Implementation Observations

- ASSUMPTION: The backfill also fills `run_id` from the surviving task's `workflow_run_id` (the FIS names only the project source), following the row contract that a task row carries its run – a decision that backfilled rows carry no run would drop that column from the backfill SELECT.
- ASSUMPTION: The seeded push-back round orders the `pushBack` event 1 ms before the `review → running` status event, as scenario S11's Then lists them; the runtime itself records the status event first – a scenario amendment to runtime order swaps the two seed timestamps.
- ASSUMPTION: A retried branch-only project accept also reuses its stored `Branch` artifact (the FIS names only the pull request URL), so a retry adds no duplicate artifact – nothing would change it short of a second branch artifact being wanted.
- ASSUMPTION: `ReviewFeedbackRepository` is a plain (non-`final`) class so route tests, and story S02's tool tests, can substitute a recording fake – a rule that it stay `final` would move those tests to live PostgreSQL.
- ASSUMPTION: The walking-skeleton live test drives `TasksPage.handler` in-process (the real route and page) and serves only `GET /api/feedback` on loopback for the real API client – a requirement to drive the web route over HTTP too would add the auth middleware and form posting to the test.
- `FailingDatabaseBackend.failQueryAfterExecute` (bool) became `failQueryAfterExecutes` (int): the transition now runs queries after its DDL (the backfill read) and after its inserts (re-validation), and the live test injects a failure at each.
- `dev/architecture/diagrams/tasks-accept-flow.svg` and its § 6.2 prose changed though the impact ledger does not list them: both said the external accept path cleans the worktree before the transition, which this story reverses.
- The contract's hand-written manifest (`requiredTaskTables`/`requiredTaskIndexes` in `database_backend_contract.dart`) gained the new table and indexes; `[contract:schema.fresh_bootstrap]` compares against it.
- Deferred to plan-final verification: the full tier, `mise check-full` – workspace-wide default tests (`--no-full-tier`).
- Reviewed: one fresh reviewer (`andthen:review --quick --fix --auto`, code lens, Critic posture) over the story diff against this FIS found no Fix or Note findings and applied no fixes; it dropped two as non-findings (relative `--since`/`--until` sent as local time, hypothetical under Proportionality; an `accept` row on a push-back transition in the TaskService live test's test data, which the implementer then corrected). It reran format, analyze, the package suites and every PostgreSQL live suite green; it did not view the SVG renders (the implementer rendered and viewed all three in both themes). Open: the full tier, deferred to plan-final verification.

#### DRIFT

- spec-stale: the impact ledger and TI10 name `packages/dartclaw_core/CLAUDE.md` for the schema-gate bullet; that file only imports `AGENTS.md`, where the bullet lives and was updated (TI10's grep was run over both) | Stale targets: this FIS | –
- spec-stale: § Constraints says another session's uncommitted edits sit in `CHANGELOG.md`, `DECISIONS.md` and executor files; this story ran in a clean worktree off `7ef40decf`, so whole-file commits were safe | Stale targets: this FIS | –
