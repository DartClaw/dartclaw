# S08: Run Metrics Query and CLI Summary

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S08

## Feature Overview and Goal

**Intent**: The owner cannot tell whether a workflow or skill change made runs need fewer corrections, finish sooner or cost less, because nothing adds a run up; this story derives interventions, time and tokens per run at query time and prints them from the CLI, so a before-and-after comparison is one command.

**Expected Outcomes**:

- [OC01] For any time range, each top-level task, workflow run and prompt-job fire has its human interventions, start → accepted (task) or start → completed (run) time, tokens and estimated USD, each derived at query time from existing records, and a metric whose input is missing reads n/a for that row alone.
- [OC02] The operator prints those rows and their totals with one CLI command, as a table or as JSON, filtered by time range, project and kind, and its help states what each metric counts.
- [OC03] The `visual` profile holds turns with tokens and the status events that give a start and an acceptance for its seeded tasks and run steps, so a seeded workflow run shows all three metrics and a seeded accepted task its time.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout, so read each relative to that root; Proof and Verify targets are public-root-relative. Paths starting `docs/` are private and arrive in the exported bundle under `dev/bundle/docs/`. The preflight note cites code at `7f3b80fba` (v0.28.1); read by symbol.

- `docs/specs/0.29/plan.json` – the `sharedDecisions` "One feedback writer and the resolver kinds", "One clock for a task's duration", "Seed ownership" and "Impact ledger, merge rules and checkout" bind this story.
- `docs/specs/0.29/prd.md#fr2-run-outcome-metrics` – the metric rules, the totals and n/a rules, the CLI output.
- `docs/specs/0.29/prd.md#non-functional-requirements` – the 1,000-run p95 < 500 ms row and "every metric shows its definition".
- `docs/specs/0.29/prd.md#edge-cases` – a run with child tasks on both providers.
- `docs/specs/0.29/prd.md#decisions-log` – tokens for every provider plus USD only where reported; start → completed for runs; interventions are corrective human rows only (the human-authored-turns clause is dropped); prompt-job runs tokens only; n/a per metric; duration totals are a sum with a per-run mean.
- `docs/specs/0.29/prd.md#fr9-seeded-factory-data` – turns with tokens for the seeded tasks and run steps, and the one-copy rule.
- `docs/specs/0.29/s01-review-feedback-record.md#architecture-decision` – `ReviewFeedback`, `ReviewFeedbackRepository.list`, `ReviewFeedbackFilter`, the resolution and resolver-kind strings; a task row carries its workflow run id.
- `docs/specs/0.29/s03-gate-review-feedback.md#architecture-decision` – gate rows carry run and step and no task, and the run's project is its `PROJECT` variable, read by the function story S03 moves into `workflow_gate_feedback.dart`.
- `docs/specs/0.29/s05-prompt-job-run-record.md#architecture-decision` – `PromptJobRun`, `PromptJobRunStatus`, `PromptJobRunFilter`, `PromptJobRunRepository.list` and `StorageWiring.promptJobRuns`.
- `docs/specs/0.29/s06-runs-list.md#architecture-decision` – the "First-running read" bullet: `TaskEventService.firstRunningTimes`, the one bulk read of a task's start, which this story reuses and does not redefine.
- `docs/specs/0.29/preflight/metrics-scheduling-origins.md#q2-run-timing-and-tokens` – why start comes from `task_events` and not `tasks.started_at`, why `turns.input_tokens` needs no second normalization, why cost is a Dart-side join over `session_cost:<sessionId>` KV entries keyed by `turns.session_id`.
- `docs/wireframes/run-metrics.html` – the rows and totals the CLI prints and story S09 renders (child tasks summed into their run). Its interventions definition predates the Decisions Log and still names human messages; the definition in § Architecture Decision governs.


## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A task and a workflow run are measured end to end from the CLI**
  - **Given** hosted PostgreSQL storage; task "Add retry to sync" in project `acme`, first moved to running at 10:00, pushed back once from the web UI, accepted at 10:40, with two turns in two sessions (1,000 in / 200 out / 500 cache-read / 50 cache-write, and 2,000 / 300 / 0 / 0) whose providers reported $0.10 and $0.05 for every turn; a workflow run started 11:00 with `PROJECT=acme`, completed 11:30, whose child task has one turn (4,000 / 600 / 1,000 / 0, $0.20 reported), whose gate was sent back once by a Slack sender and then approved, and whose child task was auto-accepted
  - **When** the operator runs `dartclaw metrics --since 7d`, and the same with `--json`
  - **Then** both outputs hold the same two rows, the run first: the run with 1 intervention, 30m, 4,000 / 600 / 1,000 / 0 tokens and $0.20; the task with 1 intervention, 40m, 3,000 / 500 / 500 / 50 tokens and $0.15; the child task is not a row of its own; totals are 2 interventions, 70m with a 35m per-run mean, 7,000 / 1,100 / 1,500 / 50 tokens and $0.35, each with 0 excluded

- **S02 [OC01] Only corrective resolutions by a person count as interventions**
  - **Given** a task whose feedback rows are an `admin` push-back, a `channel` reject, a backfilled `unknown` push-back, an `agent` push-back, an `mcp` push-back and a `system` accept; and a workflow run whose rows are a child task's `channel` push-back, a backfilled push-back on a child task that carries no run id, an `admin` gate `changes_requested`, an `admin` gate `rejected`, a `system` gate approval and an `admin` gate approval
  - **When** the metrics are queried
  - **Then** the task has 3 interventions and the run has 4

- **S03 [OC01] A missing input makes that metric alone n/a, and the total says how many it left out**
  - **Given** a task still in `review` with turns, an accepted task with no turns, a task accepted with no recorded move to running, a running workflow run and a failed one
  - **When** the metrics are queried
  - **Then** the in-review task, the task with no running event and both runs read n/a for time and still show their tokens and interventions; the task with no turns reads n/a for tokens and USD and still shows its time; each n/a is left out of that metric's total and mean, and each total reports how many rows it excluded

- **S04 [OC01] A prompt-job fire shows tokens only**
  - **Given** a `completed` fire of `daily-summary` with 1,000 / 200 / 500 / 50 tokens whose session reported $0.02 for every turn, and a fire of `heartbeat` still `running`
  - **When** the metrics are queried
  - **Then** both rows read n/a for interventions and time; the completed fire shows those tokens and $0.02; the running fire reads n/a for tokens and USD; the interventions and time totals count both fires as excluded

- **S05 [OC01] USD is never a made-up zero**
  - **Given** a workflow run with one child task on Claude ($0.40 reported for every turn) and one on Codex (no estimate); a task whose only session ran on Codex; a task whose one session reported cost for 2 of its 3 turns ($0.03)
  - **When** the metrics are queried
  - **Then** the run's tokens sum both child tasks' turns and its USD reads $0.40 partial; the Codex task reads "not reported", never $0; the third task reads $0.03 partial; the USD total is $0.43, marked partial, with 1 row not reported

- **S06 [OC02] Range, project and kind filters select the rows, and no match is reported**
  - **Given** tasks, workflow runs and prompt-job fires created across three days and two projects
  - **When** the operator runs `dartclaw metrics` with no range, with `--since`/`--until` whose bounds equal two rows' creation times, with `--project acme`, with `--kind task`, `--kind workflow` and `--kind prompt_job`, and with a combination matching nothing
  - **Then** no range covers the last 30 days; the bounded range includes both boundary rows; `--project acme` holds tasks bound to `acme` and runs whose `PROJECT` is `acme`, and no prompt-job fire; each `--kind` holds only that kind; the no-match run prints `No runs found.` with zero totals, and with `--json` an empty `rows` list

- **S07 [OC02] An invalid filter is refused, naming it**
  - **When** the operator runs `dartclaw metrics --kind boss`, or calls `GET /api/metrics/runs?kind=boss`, `?since=notadate`, or `?since=2026-11-20T00:00:00Z&until=2026-11-19T00:00:00Z`
  - **Then** the CLI exits non-zero naming `--kind` and its allowed values without calling the server; the API answers 400 `INVALID_PARAM` naming `kind`, `since`, and `until` respectively

- **S08 [OC02] The CLI help defines every metric**
  - **When** the operator runs `dartclaw metrics --help`
  - **Then** it prints the one-line definition of human interventions, start → accepted / completed, tokens and estimated USD, each the text § Architecture Decision fixes

- **S09 [OC01] [runtime] A range compares instants whatever the server's time zone**
  - **Given** a server whose local zone is UTC+05:30, a task created at 14:00 local (08:30Z) with an `admin` push-back at 08:45Z, and a prompt-job fire started at 08:50Z
  - **When** the metrics are queried for 08:00Z to 09:00Z, and for 09:00Z to 10:00Z
  - **Then** the first range holds the task with its 1 intervention and the fire; the second holds neither

- **S10 [OC03] [runtime] The visual profile seeds turns and status events once, and seeded runs and tasks show their metrics**
  - **Given** a `visual` database, fresh or already seeded by 0.28.1 or by a build of stories S01, S03 and S05
  - **When** the seed runs, runs again, and the metrics are queried over the seeded range
  - **Then** every seeded task and workflow child task except the failed standalone task "Draft task review" has its turns with tokens; every seeded task and child task has a move to running, and each accepted one a move to accepted; exactly one copy of each turn and event exists after the second run; the completed `implement-story` run shows 0 interventions, its start → completed time and the sum of its child task's seeded tokens; the accepted standalone task "Review runtime output" shows its start → accepted time; "Draft task review" reads n/a for tokens

- **S11 [OC01] [runtime] The query stays within the page budget at 1,000 runs**
  - **Given** the seeded `visual` data plus 1,000 synthetic workflow runs, each with one child task, two turns, its status events and two feedback rows
  - **When** the metrics for a range covering all of them are queried 20 times on local PostgreSQL
  - **Then** the p95 query time is under 500 ms


## Structural Criteria

- **SC01** No metric is stored: this story adds no table, column or KV key, and the metrics module writes nothing.
- **SC02** Each metric's definition has one home, `runMetricDefinitions`, which the CLI help prints; no other file carries the definition text.
- **SC03** The query takes tokens only from `turns` and prompt-job run records and a task's start only from story S06's `TaskEventService.firstRunningTimes`: it never reads `workflow_runs.total_tokens`, `step_token_breakdown_json`, `usage.jsonl` or `tasks.started_at`.
- **SC04** The package size targets and the per-file limit pass when re-measured on the finished tree.
- **SC05** The CLI reference, the tasks guide, the HTTP API guide and the observability and CLI/API architecture docs state this story's contract: `dartclaw metrics`, `GET /api/metrics/runs`, each metric's definition and the n/a rule; the `## [0.29.0]` section of `CHANGELOG.md` has its entry.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/observability/` – new `run_metrics.dart` (row, totals, report, filter, kind, definitions, derivation) and `run_metrics_query.dart` (bulk reads)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/web/session_usage.dart` – the session cost decoding exposes reported and total turn counts
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/api/` – new `run_metrics_routes.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – `server_deps.dart` (`ServerTaskDeps.runMetrics`), `server.dart` (mount), `runtime/service_wiring_builder.dart` (construction, own block)
- `../dartclaw-public/packages/dartclaw_core/lib/src/storage/` – the `turn_trace_service.dart` bulk read
- `../dartclaw-public/packages/dartclaw_workflow/lib/` – the barrel exports story S03's run project reader if it is private
- `../dartclaw-public/apps/dartclaw_cli/` – new `lib/src/commands/metrics_command.dart`, `lib/src/runner.dart`, `tool/seed_visual_profile.dart`, `test/tool/seed_visual_profile_live_test.dart`
- `../dartclaw-public/dev/tools/postgres_contract.sh` – the new live files in the plain lane
- Documents per the ledger below

### Impact ledger
- **Schema**: none.
- **Packages**: `dartclaw_runtime` (metrics module, route, server deps and mount, session usage decoding); `dartclaw_core` (a bulk read on `TurnTraceService`; a task's start comes through story S06's `TaskEventService.firstRunningTimes`); `apps/dartclaw_cli` (command, seed tool); `dev/tools/postgres_contract.sh`. Correction to the story brief: `dartclaw_workflow` gains at most one barrel export, the run project reader story S03 places in `workflow_gate_feedback.dart`, so metrics and gate rows read a run's project one way. Sizes re-measured by TI09.
- **Service wiring**: the query is built in its own block where `ServerTaskDeps` is composed, from the PostgreSQL branch's repositories, the task-event service and the KV service, and is null when no feedback repository is wired; nothing is added to `harness_wiring.dart`, `service_wiring.dart` or `workflow_service.dart`. No MCP tool, no config key.
- **Documents**: `docs/guide/cli-reference.md` (`metrics`); `docs/guide/tasks.md` § Goals and Observability; `docs/guide/web-ui-and-api.md` (the route; added, as story S01 did for its route); `dev/architecture/observability-operations-architecture.md` § 5 Usage and Token Accounting and "Current through"; `dev/architecture/cli-api-architecture.md` route and command tables (added); `CHANGELOG.md` 0.29.0 section only.

### What We're NOT Doing
- The metrics page, its range chips, paging and empty state – story S09, which reuses this story's query instance and report.
- Origin, starter or a run title beyond the definition name – FR2 asks for none; the runs list's columns are story S06.
- Child tasks as rows of their own – they are summed into their run (wireframe note), so totals never count a child task twice.
- Interventions from turns or messages – the Decisions Log drops the human-authored-turns clause.
- A per-provider token or cost breakdown, a USD price table, or USD for Codex – PRD § Out of Scope.
- An MCP tool or agent access to metrics – FR2 names the CLI and one page; the proposer's signals are story S10.
- Seeding `session_cost:` KV entries – FR9 asks for turns; seeded USD reads "not reported".
- A second first-running read or a bulk task-event read of its own – story S06's `firstRunningTimes` is the one read of a task's start.
- Stored or cached metrics, retention – FR2 says no metrics store.


## Architecture Decision

**Approach**: `RunMetricsQuery` in `dartclaw_runtime` loads each source once per query – tasks, workflow runs, prompt-job records, the tasks' first-running times through story S06's `TaskEventService.firstRunningTimes`, turns, feedback rows and `session_cost:` KV entries – and a pure derivation in `run_metrics.dart` turns them into a `RunMetricsReport`; `GET /api/metrics/runs` serves it and `dartclaw metrics` prints it.
**Why this over the floor**: the floor, `dartclaw traces list` plus `dartclaw feedback list` added up by hand, is ruled out by FR2: three numbers per task and per run, with totals and per-metric n/a, from one command – no existing read joins turns to runs, events to start times or KV cost to sessions.
**Flow**: CLI → `GET /api/metrics/runs` → `RunMetricsQuery.run(RunMetricsFilter)` → bulk reads → `deriveRunMetrics` → `RunMetricsReport.toJson()`. Story S09's page calls `RunMetricsQuery.run` in process.

**Names and rules this story fixes**:
- **Rows**: one per top-level task (no workflow run id), workflow run and prompt-job fire, created inside the range: a task by `created_at`, a run by `started_at` (set at insert), a fire by `startedAt`; both bounds inclusive; default the last 30 days to now, applied by the query. Ordered by creation time, newest first, then id. A run's child tasks feed its row and are not rows. `--project` keeps tasks whose `projectId` matches and runs whose `PROJECT` matches, and drops prompt-job fires.
- **Kind**: `RunMetricsKind` – `task`, `workflow`, `prompt_job`.
- **Human interventions**: feedback rows with resolver kind `admin`, `channel` or `unknown` and resolution `push_back`, `reject`, `rejected` or `changes_requested`. A task counts its own rows; a run counts rows with its run id or a child task's id, each row once. n/a for prompt-job fires.
- **Start → accepted / completed** (the plan's "One clock for a task's duration"): a task from its first-running time, as story S06's `firstRunningTimes` returns it, to its terminal time (`completedAt`), for status `accepted` only; a run from `started_at` to `completed_at`, for status `completed` only. n/a otherwise, and for prompt-job fires.
- **Tokens**: input, output, cache-read and cache-write summed over the task's turns, or the run's child tasks' turns, across providers as stored; a prompt-job fire's record totals. n/a with no turns, or while the fire is `running`.
- **Estimated USD**: over the distinct `turns.session_id` values of the row (a fire: its record's session), each session's `session_cost:` entry is reported when every turn reported cost, partial when some did, unreported when none did or it has no entry. The row's estimate sums reported and partial sessions; it is `reported` when all sessions are, `partial` when some are, `not_reported` when none are; n/a when tokens are n/a.
- **Totals**: interventions and tokens are sums; time is a sum and a mean over the rows counted; each carries `counted` and `excluded`; USD sums row estimates and is `partial` when any row with tokens is partial or not reported, with the not-reported count.
- **Report JSON**: `{"since", "until", "rows": [{"kind", "id", "title", "projectId", "status", "createdAt", "interventions", "durationMs", "tokens": {"input", "output", "cacheRead", "cacheWrite"}, "usd": {"state", "estimate"}}], "totals": {"runs", "interventions": {"sum", "counted", "excluded"}, "duration": {"sumMs", "meanMs", "counted", "excluded"}, "tokens": {"input", "output", "cacheRead", "cacheWrite", "counted", "excluded"}, "usd": {"state", "estimate", "notReported"}}}`; times UTC ISO-8601; n/a is `null`; `title` is the task title, the run's definition name or the job id.
- **Definitions** (`runMetricDefinitions`, one line each): Human interventions – push-backs, rejections and change requests by a person on the task, or on a workflow run's child tasks and gates; accepts, approvals and agent, MCP or automatic resolutions do not count. Start → accepted – a task from its first move to running until accepted; a workflow run from start to completed. Tokens – input (cache reads excluded), output, cache-read and cache-write tokens of every turn, counted the same way for every provider. Estimated USD – the provider's own estimate; partial when some turns reported none, "not reported" when none did.
- **Route**: `GET /api/metrics/runs` with `since`, `until` (ISO-8601), `projectId`, `kind`; mounted when `ServerTaskDeps.runMetrics` is set. **CLI**: `dartclaw metrics` with `--since`, `--until` (ISO-8601 or relative `30m`/`2h`/`7d`, through story S01's shared date normalizer), `--project`, `--kind`, `--json`.


## Constraints & Gotchas

- **Constraint**: `tasks.created_at`, `workflow_runs.started_at`/`completed_at` and `turns.started_at` hold local `toIso8601String()` text without an offset, while `review_feedback` and `prompt_job_runs` hold UTC, and SQL compares text. – Workaround: render a range bound in each column's own form before comparing in SQL, parse every stored time to an instant in Dart, and compare and subtract instants only; output UTC.
- **Constraint**: `ReviewFeedbackRepository.list` and `PromptJobRunRepository.list` page with a limit (the latter capped at 500). – Workaround: page until a short page; feedback for rows in range is read with `since` alone, because a row's feedback is never older than the row.
- **Constraint**: PostgreSQL live suites are tagged `integration` and run only through `bash dev/tools/postgres_contract.sh`; a live file not listed there never runs.
- **Constraint**: other sessions may hold uncommitted edits in the checkout, `CHANGELOG.md` included. – Workaround: leave them alone and commit only this story's hunks of any shared file.


## Implementation Plan

### Implementation Tasks

- **TI01** `TurnTraceService` returns per-task, per-session token sums and provider for a set of tasks in one statement (chunked only past the backend's parameter limit) without reading `tool_calls`.
  - Sum in Dart or cast in SQL: PostgreSQL widens BIGINT sums to NUMERIC (see the comment in `turn_trace_service.dart#TurnTraceService.query`). The file-store constructors keep working.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – new cases in the `[contract:repository.turn_trace]` group of `packages/dartclaw_core/test/storage/contract/repository_contract.dart` pass: turns of two sessions on one task and one on another come back as three per-task, per-session sums equal to their columns, with provider; an empty id set returns nothing without a query
  - **SATISFIES**: S11

- **TI02** `run_metrics.dart` holds the types, `runMetricDefinitions` and `deriveRunMetrics`, a pure function from loaded records to a `RunMetricsReport` that applies every rule in § Architecture Decision, with `toJson` producing the report JSON.
  - **Verify**: `packages/dartclaw_runtime/test/observability/run_metrics_test.dart` – a new file over in-memory records: scenario S02's counts 3 and 4; each n/a case of scenario S03 with its excluded counts and a mean over counted rows only; scenario S04's fires; scenario S05's $0.40 partial, "not reported", $0.03 partial and the $0.43 partial total with 1 not reported; scenario S01's rows and totals; a child task never appears as a row; a pushed-back task whose `startedAt` was overwritten by its second run measures from its first-running time to its `completedAt`, never from `startedAt`; rows newest first with the id tie-break; `toJson` keys as fixed, with `null` for n/a; times out in UTC for inputs given in local time
  - **SATISFIES**: S01, S02, S03, S04, S05, SC03

- **TI03** `RunMetricsQuery.run(RunMetricsFilter)` loads tasks, runs and their child tasks, prompt-job records, turn sums, feedback rows and the rows' `session_cost:` entries once each, and the top-level tasks' first-running times in one story S06 `TaskEventService.firstRunningTimes` call; it selects rows by range, project and kind, and returns `deriveRunMetrics`' report. The session cost decoding in `session_usage.dart` exposes reported and total turn counts, and its existing callers behave as before.
  - Depends on TI01, TI02, and story S06's TI02. A run's project comes from story S03's reader (export it from the `dartclaw_workflow` barrel if it is private).
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the TI06 file's query cases pass every clause of scenario S06's range, project and kind selections; `cmd: dart test --reporter=failures-only packages/dartclaw_runtime/test/web/` – the session usage callers pass unchanged; `` cmd: test -z "$(git grep -n -i -e total_tokens -e totalTokens -e step_token_breakdown -e stepTokenBreakdown -e usage.jsonl -- packages/dartclaw_runtime/lib/src/observability/run_metrics.dart packages/dartclaw_runtime/lib/src/observability/run_metrics_query.dart)" `` – the metrics module reads no excluded token source; `` cmd: git grep -q 'firstRunningTimes' -- packages/dartclaw_runtime/lib/src/observability/run_metrics_query.dart && test -z "$(git grep -n -e listForTask -e task_events -- packages/dartclaw_runtime/lib/src/observability/run_metrics.dart packages/dartclaw_runtime/lib/src/observability/run_metrics_query.dart)" `` – a task's start comes through story S06's read only; `` cmd: test -z "$(git grep -n -i -E 'kv[a-z]*\.set|insert into|update [a-z_]+ set|delete from' -- packages/dartclaw_runtime/lib/src/observability/run_metrics.dart packages/dartclaw_runtime/lib/src/observability/run_metrics_query.dart)" && test -z "$(git grep -n -i 'metric' -- packages/dartclaw_core/lib/src/storage/schema_identity.dart)" `` – nothing is stored
  - **SATISFIES**: S06, SC01, SC03

- **TI04** `GET /api/metrics/runs` validates `since`, `until`, `projectId` and `kind`, answers 400 `INVALID_PARAM` naming the field for an unknown kind, an unparsable time or `since` after `until`, and returns the report JSON; `ServerTaskDeps.runMetrics` carries one `RunMetricsQuery` built in its own block of the composition, and `server.dart` mounts the route when it is set.
  - Pattern: `../dartclaw-public/packages/dartclaw_runtime/lib/src/api/trace_routes.dart#traceRoutes` and its mount in `server.dart`.
  - Depends on TI03.
  - **Verify**: `packages/dartclaw_runtime/test/api/run_metrics_routes_test.dart` – a new file: each invalid parameter of scenario S07 answers 400 naming its field before the query runs; valid parameters reach the query as the matching `RunMetricsFilter`, absent ones as null; the body is the report's JSON; a throwing query answers 500 `INTERNAL_ERROR`
  - **SATISFIES**: S06, S07

- **TI05** `dartclaw metrics`, registered in `runner.dart`, sends its filters to `GET /api/metrics/runs`, prints the rows and a totals line as a table or the JSON report, prints `No runs found.` for none, refuses an unknown `--kind` as a usage error listing the allowed values, and prints `runMetricDefinitions` in its help.
  - Pattern: `../dartclaw-public/apps/dartclaw_cli/lib/src/commands/traces/traces_list_command.dart#TracesListCommand` and story S01's `feedback list` command, with the shared date normalizer.
  - **Verify**: `apps/dartclaw_cli/test/commands/metrics_command_test.dart` – a new file over `FakeApiTransport`: each flag lands as its query parameter, `--since 7d` arrives as an ISO time, the header has columns KIND, ID, TITLE, PROJECT, STATUS, CREATED, INTERVENTIONS, TIME, IN_TOKENS, OUT_TOKENS, CACHE_R, CACHE_W, USD, n/a values print `n/a`, a not-reported estimate prints `not reported` and a partial one carries `partial`, the totals line shows each excluded count and the time mean, `--json` prints the server's report, an empty report prints `No runs found.`, `--kind boss` exits non-zero naming the flag with no request sent, and `--help` contains each definition of `runMetricDefinitions`; `` cmd: test -z "$(git grep -n -l 'cache reads excluded' -- packages apps ':!packages/dartclaw_runtime/lib/src/observability/run_metrics.dart' ':!*test*')" `` – no other file carries the definition text
  - **SATISFIES**: S06, S07, S08, SC02

- **TI06** The walking skeleton runs against PostgreSQL in the contract gate: it writes scenario S01's records through the real repositories and a KV file, serves `GET /api/metrics/runs` on loopback, reads it with `dartclaw metrics` through a real API client, and times the query at scale.
  - Depends on TI04, TI05. Place it in `apps/dartclaw_cli/test/commands/run_metrics_postgres_live_test.dart`, add it to the plain lane's CLI list; reuse `packages/dartclaw_core/test/storage/postgres_live_support.dart#withPostgresBackend`.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the file runs with a positive test count and passes every clause of scenarios S01, S06 and S11 (p95 of 20 queries over 1,000 synthetic runs under 500 ms); `cmd: TZ=Asia/Kolkata bash dev/tools/postgres_contract.sh` – the same file passes scenario S09's two ranges
  - **SATISFIES**: S01, S06, S09, S11

- **TI07** The `visual` seed adds turns with tokens for every seeded task and workflow child task except "Draft task review" – stories S01's and S03's fixtures included – timed inside each task's run window, with one child task of the failed `code-review` run on provider `codex`. For every seeded task and child task without status events of its own (story S01's push-back task has them), it adds a `statusChanged` event to running at the task's `startedAt`, and for each accepted one an event to accepted at its `completedAt`. Turns and events go under their own fixed ids and a per-record existence check inside the seed's transaction.
  - Turns and events on existing tasks are safe to add: their own existence check, not the task fixture's whole-fixture skip, guards them. Insert through `TurnTraceService` and `TaskEventService`.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` passes with its first test asserting each seeded task's turns and "Draft task review" having none, each seeded task's first-running time and each accepted task's event to accepted, a `RunMetricsQuery` over the seeded database giving the completed `implement-story` run 0 interventions, its start → completed time and its child task's token sum, and "Review runtime output" its start → accepted time, and its re-seed test asserting one copy of each turn and event after a second seed and after seeding a database holding the 0.28.1 fixtures
  - **SATISFIES**: S10

- **TI08** The documents in the impact ledger state this story's contract: `dartclaw metrics` with its flags, default range and output in `cli-reference.md`; what each metric counts, the n/a rule and that child tasks fold into their run in `tasks.md` § Goals and Observability, with the same definitions as `runMetricDefinitions`; `GET /api/metrics/runs` and its report in `web-ui-and-api.md` and the route and command tables of `cli-api-architecture.md`; in observability § 5 a run outcome metrics subsection naming the sources, the KV cost join and that nothing is stored, with "Current through" at 0.29; an entry for `dartclaw metrics` in the `## [0.29.0]` section of `CHANGELOG.md`.
  - **Verify**: `` cmd: git grep -q 'dartclaw metrics' -- docs/guide/cli-reference.md && git grep -q -i 'intervention' -- docs/guide/tasks.md && test "$(git grep -l '/api/metrics/runs' -- docs/guide/web-ui-and-api.md dev/architecture/cli-api-architecture.md | wc -l)" -eq 2 && git grep -q -i 'run outcome metrics' -- dev/architecture/observability-operations-architecture.md && git grep -q 'Current through\*\*: 0.29' -- dev/architecture/observability-operations-architecture.md && git grep -q 'dartclaw metrics' -- CHANGELOG.md `` – each document carries its part
  - **SATISFIES**: SC05

- **TI09** The package size targets and the per-file limit are re-measured after the change, and every touched package passes or carries a reviewed exception note.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_core`, `dartclaw_runtime`, `dartclaw_workflow` and `dartclaw_cli` within target (it applies `dev/tools/loc_target.dart`'s package targets); `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC04

DECIDED: Rows are top-level tasks, workflow runs and prompt-job fires, with a run's child tasks summed into it and never listed, as the approved wireframe notes – a need to see child tasks would add a drill-down on story S09's page, never a second row in the totals.
DECIDED: A row belongs to a range by its creation time (task `created_at`, run `started_at`, fire `startedAt`), bounds inclusive, defaulting to the last 30 days as the wireframe's selected chip – a need to anchor on first-running time would change the task selection only.
DECIDED: A gate's `rejected` counts as an intervention beside a task's `reject`, because FR2 lists the task value only while the wireframe and the Decisions Log count every rejection by a person – an owner reading that a gate rejection is not corrective would drop one value from the rule.
DECIDED: A run's interventions count rows with its run id or a child task's id, so backfilled child-task push-backs that carry no run id still count – story S01's backfill setting the run id would make the second test redundant, not wrong.
DECIDED: USD comes from each session's `session_cost:` entry over the row's distinct `turns.session_id` values, and a prompt-job fire's from its record's session, which is the last attempt's – storing every attempt's session on the record would let retried fires' USD cover all attempts.
DECIDED: A prompt-job fire still `running` reads n/a for tokens, and a finished fire shows its record's totals even when zero – a need to tell "no outcome" from zero tokens would add a flag to story S05's record.
DECIDED: The route and query return every row in the range with no paging; story S09 pages on the page – ranges far past the 1,000-run NFR would add paging to the route.
DECIDED: A run's title is its definition name and a fire's its job id – story S06 fixing a run title would replace both.
DECIDED: The seed adds turns and status events: "Draft task review" gets no turns so a no-turns n/a renders, and the moves to running and to accepted give the seeded tasks their times on both the List and Metrics tabs; no KV cost entries are seeded, so seeded USD reads "not reported" – story S13 needing a reported USD would seed KV entries.
DECIDED: The route is mounted only on hosted PostgreSQL, where the feedback repository exists, because interventions need it – a standalone metrics need would add a file-store path, which FR1 excludes.
DECIDED: The CHANGELOG entry goes under the open `## [0.29.0]` top section, which the 0.29 branch cut with `dartclawVersion` 0.29.0 creates before story S01 runs. If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **`PromptJobRun` has no JSON form yet**: S05's `PromptJobRun` (`dartclaw_core`) has no `toJson`; times are stored UTC with a fixed six-digit fraction (`storage/stored_time.dart`, shared with `ReviewFeedbackRepository`), and `PromptJobRunRepository.list` caps `limit` at 500. Rationale: the record's shape was fixed in S05's execution. Interpretation: add serialization beside the type if this story needs one; reuse `stored_time.dart` for any new time column. Traced from: S05. Date: 2026-11-26.
- **Every workflow child task's automatic accept writes a `system` row**: S02's executor commits one `system`/`system` `accept` row per workflow child task it auto-accepts, carrying the run id, so a run with N child tasks has N such rows besides any person's. Rationale: the executor path's row only became concrete in S02. Interpretation: count or filter by resolver kind wherever a figure means human feedback; never treat row count as review count. Traced from: S02. Date: 2026-11-26.
- **Gate rows and their revision**: S03's gate rows carry `runId` and `stepId`, no `taskId`, and `revision` = the gate's revision count after the resolution; timeouts write no row; standalone compositions wire no feedback store (`storage_wiring.dart` keys it on hosted mode). Three code paths read `<step>.approval.revision` with different defaults (`workflowGateRevision` is one). The test fake `RecordingReviewFeedbackRepository` now lives in `dartclaw_testing`. Rationale: the gate row shape was fixed in S03's execution. Interpretation: read a gate's revision from the row, not by re-reading the step context; use the `dartclaw_testing` fake in tests. Traced from: S03. Date: 2026-11-26.
- **Seeded tasks lack move-to-running events**: most finished tasks in the `visual` seed have no `→ running` status event, so `TaskEventService.firstRunningTimes` finds no start and the Runs list shows "–" for their duration. Rationale: S06 found it rendering the seed. Interpretation: if this story's seed work owns duration fixtures, seed those events; otherwise S13 does. Traced from: S06. Date: 2026-11-26.
- **Per-workflow filter, CLI only**: PRD FR2 and User Flow 3 (amended 2026-12-01, review Finding 27) add `dartclaw metrics --workflow <name>`: only workflow runs of that definition, matched on the run's recorded definition name (so a deleted definition's runs still count), with totals over those runs. The filter implies `--kind workflow` and is refused with a clear error beside any other kind; a name with no runs in the range prints an empty summary whose totals read n/a and exits 0. The metrics page gets no workflow filter. Rationale: `--kind workflow` mixed every definition into one total, so Flow 3 needed hand sums. Interpretation: the CLI reads `GET /api/metrics/runs`, so the report's filter and the route take the name too (the server validates the kind combination once); the page passes none. Traced from: PRD amendment. Date: 2026-12-05.

## Implementation Observations

- ASSUMPTION: Tasks and workflow runs are read whole (`TaskRepository.list`, `WorkflowRunRepository.list`, one call each) and selected in Dart by parsed instant, rather than range-filtered in SQL in each column's own text form; a run's child tasks come from the same task read whatever their own creation time. Prompt-job fires and feedback rows are bounded in SQL on their UTC text. – A range far past the 1,000-run NFR making the whole-table reads slow would add a created-at range read to both repositories.
- ASSUMPTION: An unset `since` with a set `until` covers the 30 days before `until`; neither set covers the 30 days to now. – An owner wanting `since` always anchored on now would change `RunMetricsFilter.rangeAt`.
- ASSUMPTION: `SessionUsageRecord` exposes `reportedCostUsd` (the entry's `estimated_cost_usd`, the sum over the turns that reported) beside the `turnCount` and `costReportedTurnCount` the FIS names, because the existing `estimatedCostUsd` is null for a partial session; a session entry without turn counts reads as unreported. Existing callers read `estimatedCostUsd` unchanged. – None expected.
- ASSUMPTION: The USD total is `not_reported` with a null estimate when every row with tokens is not reported, `partial` when any is partial or not reported, and `reported` otherwise, including `reported` 0.0 when no row has tokens (the no-match case's "zero totals"); `duration.meanMs` is `null` when no row was counted. – An owner reading `$0.00` over no priced rows as a made-up zero would make the no-priced-rows total `not_reported`.
- ASSUMPTION: The CLI prints `No runs found.` and then the zero totals line, and the totals are one line (`TOTAL n runs  interventions …  time …, mean …  tokens in/out/cache-r/cache-w …  USD …`); an estimate below a cent prints `<$0.01`. – Story S09's page or an owner wanting a multi-line summary.
- ASSUMPTION: `RunMetricsQuery` is a plain (non-final) class so the route test fakes it with `implements`; an empty `projectId` query value reads as unset. – None expected.
- ASSUMPTION: Story S03's gate-rounds run has no child task, so the seed adds no turn for it and it reads n/a for tokens (1 intervention, its web change request). Seeded turns: one per task, 10–40 s after the task's stored `startedAt` (inside its last run window also for a database seeded by 0.28.1 at an earlier `now`), ids `<taskId>-turn`; status events `<taskId>-running` and `<taskId>-accepted` with trigger `system`. – Story S13 needing tokens on the gate-rounds run would add a child task fixture.
- NOTICED BUT NOT TOUCHING: `CHANGELOG.md` `## [0.29.0]` holds a stale duplicate of the prompt-job run record bullet ending "Nothing lists the records yet." (already on `feat/0.29` at `0670bc254`); left so the merge with S07/S10 entries appended at the section end does not conflict. Delete it on the 0.29 branch.
- NOTICED BUT NOT TOUCHING: `normalizeDateFilter` (`apps/dartclaw_cli/lib/src/commands/connected_command_support.dart`) sends a relative `--since 7d` as local text without an offset, so a CLI and a server in different zones read it as different instants; `.toUtc()` before `toIso8601String()` fixes it for `metrics`, `feedback list` and `traces list`. Not this story's file.
- NOTICED BUT NOT TOUCHING: `InMemoryTurnTraceService` (`dartclaw_testing`) does not override `taskSessionTokens`, so calling it there throws `UnsupportedError`; nothing calls it yet.
- `ServerTaskDeps.runMetrics` is mounted in `server.dart` the way the feedback route is; no composition test drives `GET /api/metrics/runs` through `DartclawRuntime` (the walking skeleton serves `runMetricsRoutes` on loopback, as the FIS names), so the `service_wiring_builder.dart` block is proven by analysis and review only.

Proof evidence (2026-11-26, worktree `story/S08` at base `0670bc254` plus this change):

- TI01 `cmd: bash dev/tools/postgres_contract.sh` -> exit=0, "PostgreSQL plain and pgvector gates passed, including managed research, rebuild, and temporary retention."; `[contract:repository.turn_trace]` includes `taskSessionTokens sums each asked task per session and provider in one read`.
- TI02 `packages/dartclaw_runtime/test/observability/run_metrics_test.dart` -> exit=0, `+12: All tests passed!` (mutations: dropping `unknown` from the human resolvers and measuring from `startedAt` each fail it).
- TI03 `bash dev/tools/postgres_contract.sh` -> exit=0 (as TI01); `dart test --reporter=failures-only packages/dartclaw_runtime/test/web/ …/observability/ …/api/run_metrics_routes_test.dart …/api/trace_routes_test.dart …/api/review_feedback_routes_test.dart` -> exit=0, `+483: All tests passed!`; the four `git grep` checks (excluded token sources, start via `firstRunningTimes` only, nothing stored, `metric` absent from `schema_identity.dart`) -> exit=0 each.
- TI04 `packages/dartclaw_runtime/test/api/run_metrics_routes_test.dart` -> exit=0, `+4: All tests passed!`.
- TI05 `apps/dartclaw_cli/test/commands/metrics_command_test.dart` + `test/runner_test.dart` -> exit=0, `+17: All tests passed!`; definition-text `git grep` -> exit=0 (only `run_metrics.dart` carries it).
- TI06 `bash dev/tools/postgres_contract.sh` -> exit=0 (CLI lane `+18`, including the 4 cases of `run_metrics_postgres_live_test.dart`; S11 p95 155 ms over 20 queries); `TZ=Asia/Kolkata bash dev/tools/postgres_contract.sh` -> exit=0, every lane "All tests passed!".
- TI07 `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` (in the contract's CLI lane, and alone on PostgreSQL 14) -> exit=0, `+4: All tests passed!`.
- TI08 docs `git grep` chain -> exit=0.
- TI09 `dart run dev/tools/arch_check.dart` -> exit=0, `PASS summary: 18/18 checks passed.`; `dart test --reporter=failures-only dev/fitness` (includes `max_file_loc_test.dart`) -> exit=0, `+122: All tests passed!`.
- Fast tier `mise check` -> exit=0 (format 0 changed, `dart analyze --fatal-infos` no issues, arch_check 18/18, `+29: All tests passed!`). Full tier left to the plan run (`--no-full-tier`).

Reviewed: a fresh reviewer ran `andthen:review --quick --fix --auto` (code and gap lenses) over the story's changed paths against this FIS and found no Fix-routed defects, so the repair round changed nothing. Four Notes stay open: the stale duplicate CHANGELOG bullet (above); the USD total reading `reported` $0.00 when no row has tokens (the ASSUMPTION above); the metric definitions copied word for word into `docs/guide/tasks.md` beside `runMetricDefinitions`, as TI08 asks, which can drift; and `_row` in `run_metrics.dart` being a thin pass-through. Its reruns: format, analyze, runtime and CLI suites, both live files on PostgreSQL (and the metrics file under `TZ=Asia/Kolkata`), the `turn_trace` contract group, `dev/fitness` and `arch_check`, all green.

#### Plan review remediation (2026-11-26)
- The ASSUMPTION on the USD total is superseded: with no priced row the total is `not_reported` with a null estimate, never `reported` 0.0, per PRD FR2 "never zero" (`0.29-andthen-mixed-review-claude-2026-11-26.md` Finding 6). `run_metrics_test.dart` covers the no-match case.
- A fire's USD reads `not_reported` when any other stored prompt-job run, in range or not, carries its session id, since a shared cron session's `session_cost:` entry covers every fire on it; `PromptJobRunRepository.countBySession` supplies the counts in one read, and the Estimated USD definition says so (`0.29-andthen-mixed-review-claude-2026-11-26.md` Finding 1). `run_metrics_test.dart` and `run_metrics_postgres_live_test.dart` cover two fires on one session and a per-fire session.

#### DRIFT
- spec-stale: scenario S06 and the fifth ASSUMPTION have the no-match summary print `No runs found.` then a zero totals line (`interventions 0`, `time 0s`, tokens `0 / 0 / 0 / 0`, `USD not reported`); per the 2026-12-05 Discovered Requirement (per-workflow filter: a name with no runs prints totals reading n/a) the CLI now prints a metric total that counted no row as `n/a`, and USD as `n/a` when no tokens were counted, the rule the metrics page's totals already follow. `metrics_command_test.dart` "an empty report prints No runs found., totals reading n/a, and an empty rows list with --json" (was "… USD not reported …") and the no-match assertion in `run_metrics_postgres_live_test.dart` changed; the report JSON is unchanged | Stale targets: this FIS § Scenarios S06, § Implementation Observations (fifth ASSUMPTION) | –
