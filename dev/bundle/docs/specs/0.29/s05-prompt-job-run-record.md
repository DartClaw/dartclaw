# S05: Prompt-Job Run Record

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S05

## Feature Overview and Goal

**Intent**: A scheduled prompt job's failure exists today only as a log line and an in-memory alert event, so the runs list and the run metrics have nothing to show for scheduled work; this story keeps one durable record per fire, so a failed fire is still visible after a restart.

**Expected Outcomes**:

- [OC01] Every fire of a prompt job that has a prompt to run, scheduled or on demand, leaves exactly one run record with job id, start, end, status, session, error and token totals, while `usage.jsonl` and the daily usage aggregate keep receiving their `cron:<id>` entries as today.
- [OC02] A failed fire, and a fire cut off by a server stop, reads `failed` after the server restarts.
- [OC03] An existing database at the released 0.28.1 shape opens with the prompt-job run table added in the milestone's one admitted transition, and the records can be read back filtered by job, status and time range, newest first.
- [OC04] The `visual` profile holds prompt-job run records, one of them failed.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout, so read each relative to that root; Proof and Verify targets are public-root-relative. Paths starting `docs/` are private and arrive in the exported bundle under `dev/bundle/docs/`. Preflight notes cite code at `7f3b80fba` (v0.28.1); read by symbol.

- `docs/specs/0.29/plan.json` – the `sharedDecisions` "One admitted schema transition", "Seed ownership" and "Impact ledger, merge rules and checkout" bind this story.
- `docs/specs/0.29/s01-review-feedback-record.md` – § Architecture Decision "Admitted transition" (the list of 0.29 additions this story appends to) and the timestamp and live-suite constraints; this story extends what story S01 builds and does not re-specify it.
- `docs/specs/0.29/prd.md#fr6-one-runs-list` – the run-record criterion (fields, survives a restart, sits beside `usage.jsonl`). The list page itself is story S06.
- `docs/specs/0.29/prd.md#data-requirements` – the record's fields.
- `docs/specs/0.29/prd.md#decisions-log` – planning row "The prompt-job run record sits beside `usage.jsonl`'s `cron:<id>` entries"; owner row "A per-run record for scheduled prompt jobs".
- `docs/specs/0.29/prd.md#constraints` – own tables only, one admitted transition, Proportionality (megabytes, one administrator).
- `docs/specs/0.29/prd.md#fr9-seeded-factory-data` – seeded prompt-job runs, one failed, and the one-copy rule.
- `docs/specs/0.29/preflight/metrics-scheduling-origins.md#q3-scheduled-prompt-jobs-and-usagejsonl` – fire-to-finish path through `ScheduleService`, where the tokens are, why the record sits beside `usage.jsonl`, and the knowledge-inbox gap.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#4-seed-and-visual-checks-fr9` – the seed's whole-fixture skip.


## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A failed fire is recorded once and survives a restart, end to end**
  - **Given** `dartclaw serve` composed on PostgreSQL with config prompt job `daily-summary` (`retry: {attempts: 1, delay_seconds: 0}`), whose turns both fail
  - **When** the operator runs `daily-summary` on demand, both attempts fail, and the server is shut down and composed again on the same database
  - **Then** the database holds exactly one record for that fire: job `daily-summary`, status `failed`, a start before its end, the session of the second attempt, the second attempt's error text, and token totals equal to the sum the two turn outcomes reported; it reads the same after the second start; `ScheduledJobFailedEvent` fires once, as today

- **S02 [OC01] [runtime] A completed fire carries its session and tokens, and usage accounting is unchanged**
  - **Given** the same serve composition and prompt job `daily-summary` whose turn completes with 1,000 input, 200 output, 500 cache-read and 50 cache-write tokens
  - **When** the job is run on demand
  - **Then** its one record is `completed` with that session, no error and those four token totals, and `usage.jsonl` still gains one line with `agent_name` `cron:daily-summary`

- **S03 [OC01] A fire with nothing to run, or a job that is not a prompt job, records nothing**
  - **When** a heartbeat fire finds no checklist, a paused job's fire is skipped, a fire lands while the previous one still runs, and a callback job and a shell job fire
  - **Then** no run record exists for any of them, and each behaves as it does today

- **S04 [OC01] Scheduled and on-demand fires are recorded alike**
  - **Given** a prompt job whose turn completes
  - **When** it fires on its timer, and separately runs on demand
  - **Then** each leaves one `completed` record; a retried fire that succeeds on its second attempt leaves one `completed` record whose tokens sum both attempts

- **S05 [OC02] [runtime] A fire cut off by a server stop reads failed after the restart**
  - **Given** a database holding a `running` record left by a server that stopped mid-fire, plus a `completed` and a `failed` record
  - **When** `dartclaw serve` starts on it
  - **Then** the `running` record is `failed`, with no end time and an error saying the server stopped before the fire finished; the other two are unchanged; a fire started after that is recorded normally

- **S06 [OC01] A record that cannot be written does not stop the job**
  - **Given** a prompt job and a run-record store whose writes throw, and separately a schedule service with no run-record store
  - **When** the job fires
  - **Then** the turn runs, the result is delivered and a failure still alerts exactly as today; the failed write is logged as a warning naming the job; without a store nothing is written anywhere

- **S07 [OC03] [runtime] Upgrading a 0.28.1 database adds the empty table; other shapes refuse unchanged**
  - **Given** a database at the released 0.28.1 shape; a store that has story S01's `review_feedback` table but no `prompt_job_runs`; a store with `prompt_job_runs` missing one of its indexes
  - **When** `prepare` runs on each, and on the 0.28.1 shape with a failure injected at each of this story's statements
  - **Then** the 0.28.1 store gains `prompt_job_runs` with its indexes and no rows in the one admitted transition, beside story S01's additions; each other store refuses with reset/recreate guidance and the catalog unchanged; each injected failure leaves the 0.28.1 shape exactly as before and a retry converges

- **S08 [OC03] Records read back by job, status and time range, newest first**
  - **Given** records for two jobs, in all three statuses, over three days
  - **When** they are listed by job, by status, by a start-time range, by a combination matching nothing, and one page at a time
  - **Then** each listing holds exactly the matching records ordered by start time, newest first, the range inclusive at both ends, and the no-match listing is empty

- **S09 [OC04] [runtime] The visual profile seeds prompt-job runs, once**
  - **Given** a `visual` database, fresh or already seeded by 0.28.1
  - **When** the seed runs, and runs again
  - **Then** it holds two `completed` `daily-summary` records with tokens and one `failed` `test-job` record with its error, exactly one copy of each after the second run


## Structural Criteria

- **SC01** `prompt_job_runs` has no foreign key, and `PromptJobRunRepository` is its only writer.
- **SC02** The `repository.prompt_job_run` contract group exists, is registered in `contract_groups.json`, and runs in the PostgreSQL gate.
- **SC03** The package size targets and the per-file limit pass when re-measured on the finished tree.
- **SC04** Every document that describes the schema gate's tables, the scheduler's failure handling, the scheduling guide or the glossary states this story's contract: the `prompt_job_runs` record, what writes it, and that an interrupted fire reads `failed`.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_core/lib/src/storage/` – new `prompt_job_run.dart` and `prompt_job_run_repository.dart`; `schema_identity.dart`; `postgres_schema_gate.dart` (story S01's list of 0.29 additions); the core barrel
- `../dartclaw-public/packages/dartclaw_core/test/storage/` – `postgres_schema_gate_live_test.dart`, `schema_identity_test.dart`, `contract/repository_contract.dart`, `contract/contract_groups.json`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – `scheduling/schedule_service.dart`, `runtime/storage_wiring.dart`, `runtime/scheduling_wiring.dart`
- `../dartclaw-public/packages/dartclaw_runtime/test/` – `scheduling/schedule_service_test.dart` (or a new `scheduling/schedule_service_run_record_test.dart` beside it), `runtime/storage_wiring_postgres_live_test.dart`, new `integration/prompt_job_run_postgres_live_test.dart`
- `../dartclaw-public/apps/dartclaw_cli/` – `tool/seed_visual_profile.dart`, `test/tool/seed_visual_profile_live_test.dart`
- `../dartclaw-public/dev/tools/postgres_contract.sh` – the new live file in the plain lane's runtime list
- Documents per the ledger below

### Impact ledger
- **Schema**: new table `prompt_job_runs` and its indexes, appended to story S01's admitted 0.28.1 → 0.29 transition and to `schema_identity.dart`. No data step, no epoch bump, no foreign key.
- **Packages**: `dartclaw_core` (row type, repository, schema identity and gate, contract group), `dartclaw_runtime` (schedule service, storage and scheduling wiring), `apps/dartclaw_cli` (seed tool), `dev/tools/postgres_contract.sh`. Sizes re-measured by TI08.
- **Service wiring**: the repository is constructed in its own block of the PostgreSQL branch of `storage_wiring.dart` and handed over in `scheduling_wiring.dart`. No MCP tool, no HTTP route, no config key.
- **Documents**: `dev/architecture/data-model.md` (§ 3.2 transition sentence, § 3.4 table row, § 6 cross-store reference, § 8 retention row) and `diagrams/data-entities.svg`; `dev/architecture/observability-operations-architecture.md` § 10 Scheduling and Heartbeat and its "Current through" marker; `dev/adrs/045-pluggable-database-backend.md` 0.29 amendment where it lists the transition's tables; `docs/guide/scheduling.md`; `dev/state/UBIQUITOUS_LANGUAGE.md` (new row Prompt-Job Run; the Scheduled Job row's kinds); `CHANGELOG.md` 0.29 section only. The plan's ledger named "the scheduling architecture doc"; there is none, and § 10 of the observability doc is that home. The glossary row is added because the runs list (story S06) names the term.

### What We're NOT Doing
- A page, HTTP route, CLI command or MCP tool that reads the records – the runs list is story S06, the metrics query and CLI story S08; both read through this story's repository.
- Records for callback jobs (`knowledge-inbox` included, whose own model turns stay in `usage.jsonl` only), shell jobs and scheduled task jobs – FR6 names prompt jobs; a task job's work is already a task.
- A `skipped` status or a record for a skipped fire – no consumer needs one, and a heartbeat with no checklist would add one every interval.
- Changing `usage.jsonl`, the daily aggregate, `BudgetEnforcer` or `ScheduledJobFailedEvent` – the Decisions Log keeps them as they are.
- A `cancelled` status – a cancelled turn already ends its fire as success, and changing the scheduler's dispositions is outside FR6.
- Retention or pruning – no FR asks; records are kept without limit (megabytes).
- A record in standalone mode – the scheduler is not composed there.
- Rendering the seeded records on a page in the seed's live test – story S13.


## Architecture Decision

**Approach**: One `prompt_job_runs` table owned by `dartclaw_core`, written only through `PromptJobRunRepository`; `ScheduleService` inserts a `running` record once a fire has a prompt and finishes it when the fire's attempts end, and the serving scheduling wiring marks records left `running` by a stopped server `failed` before the scheduler is built. Records sit beside the `usage.jsonl` accounting, never replacing it.
**Why this over the floor**: the floor, reading `usage.jsonl` `cron:<id>` lines, is ruled out by FR6's criterion: those lines carry no status, error, end or cache tokens and are written per turn, not per fire, so a failed fire is not visible there after a restart.
**Flow**: fire (timer or `runJobNow`) → `_executeWithRetry` → first attempt whose prompt resolves → `PromptJobRunRepository.insert` (`running`, start) → attempts run, each turn's outcome adding tokens → `finish` (status, end, last session, last error, totals) → delivery and the failure event as today. Startup: `SchedulingWiring.wire` → `failInterrupted` → `ScheduleService(...)`.

**Names later stories build on** (each fixed here):
- **Row**: `PromptJobRun` in `../dartclaw-public/packages/dartclaw_core/lib/src/storage/prompt_job_run.dart`, exported from the core barrel: `id`, `jobId`, `startedAt`, `endedAt?`, `status`, `sessionId?`, `error?`, `inputTokens`, `outputTokens`, `cacheReadTokens`, `cacheWriteTokens` (0 while running). Times are UTC.
- **Status**: `PromptJobRunStatus` – `running`, `completed`, `failed`, stored as those strings.
- **Filter**: `PromptJobRunFilter` – `jobId`, `status`, `since`, `until` (inclusive, on `startedAt`).
- **Repository**: `PromptJobRunRepository(DatabaseBackend)` in `../dartclaw-public/packages/dartclaw_core/lib/src/storage/prompt_job_run_repository.dart`: `insert(PromptJobRun)`; `finish(PromptJobRun)`, which writes end, status, session, error and tokens only while the stored row is `running` and returns whether it did; `failInterrupted({required String error})`, which marks every `running` row `failed` with that error and returns the count; `getById(id)`; `list(PromptJobRunFilter, {limit = 50, offset = 0})`, newest first by `started_at`, then `id`, descending, limit capped at 500.
- **Table** `prompt_job_runs`: `id` TEXT primary key; `job_id`, `started_at`, `status` TEXT NOT NULL; `ended_at`, `session_id`, `error` TEXT; `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens` bigint NOT NULL DEFAULT 0; indexes on `job_id`, `status` and `started_at`; no foreign key.
- **Seams**: `ScheduleService(..., PromptJobRunRepository? runRecords)`; `StorageWiring.promptJobRuns` (`PromptJobRunRepository?`, null outside the PostgreSQL branch).


## Constraints & Gotchas

- **Constraint**: story S01's transition admits exactly the released 0.28.1 shape, so a database prepared by a build of story S01 refuses once this story extends it. – Workaround: recreate branch-local databases; `visual` uses a disposable database per launch unless `DARTCLAW_POSTGRES_URL` is set.
- **Constraint**: `failInterrupted` is safe only while one server owns the database. – Workaround: call it from `SchedulingWiring.wire` only, which is composed only on the serving path (`channel != null` in `service_wiring.dart`), after `StorageWiring` holds the PostgreSQL serving interlock; never from storage wiring, which read-only commands also run.
- **Constraint**: `perFireSession` jobs (heartbeat) open a new session on every attempt, and `_runJobTurn` returns only text. – Workaround: carry each attempt's session and outcome tokens back to `_executeWithRetry`; a turn that throws before an outcome adds no tokens.
- **Constraint**: PostgreSQL live suites are tagged `integration` and run only through `bash dev/tools/postgres_contract.sh`; a new live file not listed there never runs in the gate.
- **Constraint**: at authoring time another session's uncommitted edits sit in `CHANGELOG.md`, `dev/state/DECISIONS.md`, `task_executor.dart`, `task_executor_helpers.dart`, `version.dart` and the pubspecs. – Workaround: touch none of them except this story's own `CHANGELOG.md` hunk.


## Implementation Plan

### Implementation Tasks

- **TI01** Fresh schemas create `prompt_job_runs` and its indexes with no foreign key, and story S01's admitted transition adds them to a 0.28.1 store as one more entry of its 0.29 additions list, with no data step.
  - Depends on story S01's transition. Extend story S01's 0.28.x group in `packages/dartclaw_core/test/storage/postgres_schema_gate_live_test.dart`: its store is built by dropping every 0.29 table, so the group holds whichever of this story and story S10 lands first.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the 0.28.x group passes with every clause of scenario S07, and its existing cases still pass with every 0.29 table dropped; `cmd: dart test --reporter=failures-only packages/dartclaw_core/test/storage/schema_identity_test.dart` – the three lists agree and the `CREATE TABLE prompt_job_runs` statement contains no `REFERENCES`
  - **SATISFIES**: S07, SC01

- **TI02** `PromptJobRun`, `PromptJobRunStatus`, `PromptJobRunFilter` and `PromptJobRunRepository` exist as named in § Architecture Decision, exported from the core barrel with dartdoc on the contract.
  - Pattern: `../dartclaw-public/packages/dartclaw_core/lib/src/storage/turn_trace_service.dart#TurnTraceService` and story S01's `ReviewFeedbackRepository`. Depends on TI01.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `[contract:repository.prompt_job_run]` group in `packages/dartclaw_core/test/storage/contract/repository_contract.dart` passes: every field round-trips with times read back in UTC; `finish` updates a `running` row and returns `false`, changing nothing, for a row already `completed` or `failed`; `failInterrupted` changes only `running` rows and returns their count; each listing of scenario S08 returns exactly its rows newest first with the `id` tie-break, `since`/`until` inclusive, `limit`/`offset` paging and the 500 cap; the group is registered and `contract_groups_check.dart` passes; `` cmd: test -z "$(git grep -n -i -E '(insert into|update|delete from) prompt_job_runs' -- packages apps ':!packages/dartclaw_core/lib/src/storage/prompt_job_run_repository.dart' ':!*test*')" `` – no other code writes the table
  - **SATISFIES**: S08, SC01, SC02

- **TI03** `ScheduleService` records each prompt-job fire: it inserts a `running` record once a fire has a prompt (static, resolved or composed), finishes it `completed` or `failed` when the fire's attempts end with the last attempt's session and error and the tokens of every attempt's turn outcome, writes nothing for a skipped fire or a callback or shell job, logs a failed record write as a warning without changing the fire, and writes nothing without a repository.
  - Hook in `_executeWithRetry`, which both the timer path and `runJobNow` reach. Depends on TI02.
  - **Verify**: `packages/dartclaw_runtime/test/scheduling/schedule_service_test.dart` – a new group with a repository fake recording `insert` and `finish` and `ConfigurableTurnManager` outcomes carrying tokens: scenario S03's five non-fires leave no call; a timer fire and an on-demand run each leave one insert and one `completed` finish; a fire that fails then succeeds leaves one record whose tokens sum both outcomes; a fire whose attempts all fail leaves one `failed` record with the last error and the last session, and the `ScheduledJobFailedEvent` still fires once; a fake whose writes throw leaves delivery and the failure event as without it and logs a warning naming the job; the existing groups pass unchanged
  - **SATISFIES**: S03, S04, S06

- **TI04** The serving composition hands the repository to the scheduler: `StorageWiring.promptJobRuns` is built in its own block of the PostgreSQL branch and is null in the standalone file branch, and `SchedulingWiring.wire` awaits `failInterrupted` with an error saying the server stopped before the fire finished, then passes the repository to `ScheduleService`.
  - Depends on TI03.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `packages/dartclaw_runtime/test/runtime/storage_wiring_postgres_live_test.dart` gains a case asserting `promptJobRuns` is non-null on PostgreSQL, and the TI05 file passes scenario S05; `packages/dartclaw_runtime/test/runtime/scheduling_live_wiring_test.dart` passes unchanged
  - **SATISFIES**: S05

- **TI05** The walking skeleton runs against PostgreSQL in the contract gate: it composes `DartclawRuntime` on a prepared PostgreSQL backend with config prompt jobs and a fake harness, runs them on demand, and composes it again on the same database.
  - Pattern: `packages/dartclaw_runtime/test/integration/postgres_serve_run_probe_test.dart` (build on `withPostgresBackend`, fake harness, shutdown). Place it in `packages/dartclaw_runtime/test/integration/prompt_job_run_postgres_live_test.dart` and add it to the plain lane's runtime list. Depends on TI04.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the file runs with a positive test count and passes every clause of scenarios S01, S02 and S05, reading records through a fresh `PromptJobRunRepository` after the second composition and reading `usage.jsonl` from the data directory
  - **SATISFIES**: S01, S02, S05

- **TI06** The `visual` seed adds two `completed` `daily-summary` records with tokens and a session id, and one `failed` `test-job` record with an error, under their own fixed ids and existence check inside the seed's transaction.
  - Those two jobs are the ones `dev/testing/profiles/visual/data/dartclaw.yaml` declares. Depends on TI02.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` passes with its first test asserting the three records' fields and its re-seed test asserting one copy of each after a second seed and after seeding a database that already holds the 0.28.1 fixtures
  - **SATISFIES**: S09

- **TI07** The documents in the impact ledger state this story's contract: `prompt_job_runs` among the transition's additions and as a table row (no foreign key, soft `session_id`), a cross-store reference row and a retention row (unbounded) in `data-model.md`, with the entity in `data-entities.svg` re-rendered in both themes per `dev/architecture/diagrams/README.md`; in observability § 10 the record each prompt-job fire writes, what records nothing, and the interrupted-fire rule, with "Current through" at 0.29; in `docs/guide/scheduling.md` the same for operators; glossary row Prompt-Job Run and the Scheduled Job row listing `prompt`, `task` and `shell`; an entry naming the prompt-job run record in the `## [0.29.0]` section of `CHANGELOG.md`.
  - **Verify**: `` cmd: git grep -q 'prompt_job_runs' -- dev/architecture/data-model.md && git grep -q 'prompt_job_runs' -- dev/architecture/observability-operations-architecture.md && git grep -q -i 'interrupted' -- dev/architecture/observability-operations-architecture.md && git grep -q -i 'record' -- docs/guide/scheduling.md && git grep -q '^| Prompt-Job Run |' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q 'prompt_job_runs' -- dev/architecture/diagrams/data-entities.svg && git grep -q -i 'prompt-job run' -- CHANGELOG.md `` – each document carries its part
  - **SATISFIES**: SC04

- **TI08** The package size targets and the per-file limit are re-measured after the change, and every touched package passes or carries a reviewed exception note.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_core`, `dartclaw_runtime` and `dartclaw_cli` within target; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC03

DECIDED: A record begins once a fire has a prompt to run, so a heartbeat with no checklist, a paused or still-running skip, and callback, shell and task jobs write none – a consumer needing skipped fires would add a `skipped` status.
DECIDED: A fire with retries is one record: tokens sum every attempt's turn outcome, and session and error are the last attempt's – a need for per-attempt detail would add an attempt count or rows per attempt.
DECIDED: A record left `running` by a stopped server is marked `failed` at the next serve start, with no end time and an error naming the stop, because one server owns the database under the serving interlock – a deployment with two schedulers on one database would need ownership per record.
DECIDED: A failed record write is logged as a warning and the fire proceeds, because bookkeeping must not stop the heartbeat or a user job – an owner rule that no fire may run unrecorded would make the insert a precondition.
DECIDED: A cancelled turn keeps today's disposition and its fire is recorded `completed` – a consumer that must tell cancellations apart would add a `cancelled` status and change the scheduler's dispositions.
DECIDED: Times are stored as UTC ISO-8601, following story S01's `review_feedback` rather than the local-time `turns` columns, so stories S06 and S08 compare ranges in one form – a decision to keep local time everywhere would change both tables.
DECIDED: The seeded records use the visual profile's configured jobs `daily-summary` and `test-job`, with session ids but no session directories – story S06 needing a session page to link to would seed the session too.
DECIDED: The entry goes under the open `## [0.29.0]` top section of `CHANGELOG.md`, which the 0.29 branch cut with `dartclawVersion` 0.29.0 creates before story S01 runs. If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **Extend the admitted transition through S01's seams**: S01's 0.28.x → 0.29 transition in `packages/dartclaw_core/lib/src/storage/postgres_schema_gate.dart` takes new tables by appending to `_transitionAdditions`, plus the matching entries in `schema_identity.dart` and the hand-written `requiredTaskTables`/`requiredTaskIndexes` manifest in `database_backend_contract.dart`. `FailingDatabaseBackend.failQueryAfterExecutes` is now an int, so a failure can be injected at each post-DDL query. Rationale: the transition's shape was fixed in S01's execution. Interpretation: append to those lists; never add a second transition. A database prepared by an earlier 0.29 build is refused once the transition grows, so reset or recreate branch-local databases. Traced from: S01. Date: 2026-11-26.

## Implementation Observations

- ASSUMPTION: The record is finished after the last attempt's delivery, not before it: delivery runs inside an attempt today, so a delivery that throws fails the attempt and retries, and the record reports that outcome. The § Architecture Decision Flow line ("`finish` → delivery and the failure event as today") is read as "delivery and the failure event stay as today" – a reading that the record must finish before delivery would record `completed` for a fire whose delivery then failed.
- ASSUMPTION: The record begins right after the prompt resolver returns a prompt, before the cron session opens (a composed prompt is composed after the session, but a composing job always has one), so a fire whose session cannot be opened still leaves a `failed` record with no session – a rule that a record needs a session would move `begin` after session creation.
- ASSUMPTION: `sessionId` is the most recently opened cron session; an attempt that throws before opening one keeps the previous attempt's – a need for strictly per-attempt session would reset it at each attempt start.
- ASSUMPTION: A record's `error` is `lastError.toString()`, the same string `ScheduledJobFailedEvent.error` carries (e.g. `ScheduleTurnFailureException: Turn failed: <provider error>`) – a decision to store the bare provider message would strip the exception prefix in `_FireRecord.finish`.
- ASSUMPTION: A later attempt whose resolver returns no prompt after an earlier attempt began finishes the record `failed` with the earlier error, so no record stays `running` – nothing in use produces this today (only the heartbeat resolves, and it has no retry).
- ASSUMPTION: `PromptJobRunRepository.finish` throws `ArgumentError` for a `running` status, the contract the signature leaves open – a caller needing a no-op instead would change that guard.
- The UTC fixed-fraction time formatter moved from a private function in `review_feedback_repository.dart` to `storage/stored_time.dart` (`storedUtcTime`), used by both repositories, so the two tables keep one formatter (ADR-054).
- `SchedulingWiring.wire` logs a warning with the count when `failInterrupted` marks any record.
- TI03's tests live in a new `packages/dartclaw_runtime/test/scheduling/schedule_service_run_record_test.dart` (Work Areas allows it); `schedule_service_test.dart` is unchanged. Scenario S03's overlapping fire is a timer-path fire landing during an on-demand run; the in-flight fire's own record is the only one written.
- `storage_wiring_postgres_live_test.dart`'s new case also asserts `promptJobRuns` is null in the standalone file branch.
- The walking skeleton drives the on-demand run through `POST /api/scheduling/jobs/daily-summary/run` on the composed server, and opens a fresh `PostgresBackend` per serve composition because `DartclawRuntime.shutdown` closes the backend it was given.
- Documents changed beyond the impact ledger: `packages/dartclaw_core/AGENTS.md` (schema-gate bullet, new one-writer bullet, file index) and `packages/dartclaw_runtime/AGENTS.md` (new run-record bullet; "Curation keeps no durable record" was falsified by this story), and the memory-curation sentence in `docs/guide/scheduling.md` ("It keeps no durable run record"), likewise falsified.
- Merge-friendly placement for the parallel S02: the `postgres_contract.sh` line and the `contract_groups.json` entry are pure insertions mid-list, not appends that edit the previous last line.
- For S10, which extends the same transition: the 0.28.x live group now builds its store by dropping both 0.29 tables, counts 13 transition statements (review_feedback + 4 indexes, prompt_job_runs + 3, 4 backfill inserts), injects query failures after 9 and 13 executes, and shares `_additionDdl(table)`; each moves when S10 appends its tables.
- For S06 and S08, which read through `PromptJobRunRepository`: `PromptJobRun` has no `toJson`; times are UTC with a fixed six-digit fraction; `list` caps `limit` at 500.
- NOTICED BUT NOT TOUCHING: `CHANGELOG.md`'s `## [0.29.0]` section carries two `### Changed` headings (left by the S01/S04 merges). Merging them is a one-line fix, but it would edit the lines where the parallel S02 likely writes its entry, so it is left for the plan run after S02 merges.
- Deferred to plan-final verification: the full tier, `mise check-full` – workspace-wide default tests (`--no-full-tier`).
- Note (review F2, LOW, Routing: Note): `_FireRecord.begin` retries a failed insert on the next attempt, so after a database blip between attempts the record's `startedAt` is the later attempt's while its tokens include the earlier one; dropped under Proportionality (not seen in use).
- Reviewed: one fresh reviewer (`andthen:review --quick --fix --auto`) over the story diff against this FIS found one Fix (F1, MEDIUM: no test reached the `try/catch` in `_FireRecord.finish`, whose loss would re-run a delivered fire or drop the failure alert) and one Note (F2 above); the repair round added the test "a finish that throws neither retries a delivered fire nor drops the failure alert" to `schedule_service_run_record_test.dart`, proven falsifiable by a `rethrow` mutation. It found no production-code defect and confirmed OC01–OC04, SC03 and SC04. Open: the full tier, deferred to plan-final verification.
