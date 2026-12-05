# S06: Runs List

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S06

## Feature Overview and Goal

**Intent**: The operator's work sits in three separate lists (tasks, workflow runs, and scheduled jobs that keep no list at all), so nothing answers "what is running, failed or waiting on me" in one place; this story builds the one runs list the Work navigation (story S07) and the Metrics tab (story S09) build on.

**Expected Outcomes**:

- [OC01] One page lists tasks, workflow runs and scheduled prompt-job runs together, each row with kind, title, status, origin badge, starter, start time and duration, and a link to its existing detail page.
- [OC02] Every row says where its work came from, including records stored before origins existed.
- [OC03] What waits on the operator comes first, and the operator narrows the list with four status filters and a background-runs toggle. The list pages on the server and refreshes itself when a task or workflow run changes status.
- [OC04] The page offers a way forward in every state: New task, a way to the Workflows page to start a workflow, an empty state and a no-match state.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from this repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout. Proof and Verify targets are public-root-relative (`packages/...`, `dev/...`), run from that checkout. Paths starting `docs/` are in this repo and arrive in the exported bundle under `dev/bundle/docs/`.

- `docs/specs/0.29/prd.md#fr6-one-runs-list` – the list, sort, filter, toggle and badge criteria this story makes true. The redirect and removal criteria belong to story S07, and the origin and run-record criteria to stories S04 and S05.
- `docs/specs/0.29/prd.md#non-functional-requirements` – the 500 ms render target and the desktop and mobile visual validation. Both are measured by story S13 on the seed plus 1,000 runs.
- `docs/specs/0.29/prd.md#decisions-log` – rows: `cron` badge reads "Schedule"; waiting on you always includes child tasks; status filters and the background toggle are the only filters; the runs list replaces the Tasks list page and the Workflows run list.
- `docs/wireframes/runs-list.html` (states via `#state=`) – structure, copy and states. Its shared `docs/wireframes/factory-work.css` and `factory-work.js` are exported with the bundle beside it, so it renders styled in the public checkout. Its closing design notes map each region to a design-system component. The List/Metrics tabs belong to story S09 and the rail's Work group to story S07.
- `docs/wireframes/factory-work-validation.md` § Remediation – FW-04's resolution: a status filter applies to waiting rows, and only the toggle is ignored for them.
- `../dartclaw-public/dev/design-system/DESIGN.md` – visual style: § Layout primitives (wide tier), Status indicators, Chips (toggle chips), Forms (`.form-toggle`), List toolbar and pager, Data tables, Empty and absent states.
- `docs/specs/0.29/s04-one-run-origin.md` § Architecture Decision – `RunOrigin`, `Task.origin`, the surface set, `starter`, and child tasks reading `unknown`.
- `docs/specs/0.29/s05-prompt-job-run-record.md` § Architecture Decision "Names later stories build on" – `PromptJobRun`, `PromptJobRunStatus`, `PromptJobRunFilter`, `PromptJobRunRepository`, `StorageWiring.promptJobRuns`.
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#3-navigation-and-pages-fr5-fr6` – page registration, the list pages' load patterns (the Tasks page's N+1) and the live-refresh path. Its line numbers are at `7f3b80fba`, so read by symbol.
- `docs/specs/0.29/plan.json` – `sharedDecisions` "One run origin type", "Waiting on you and the status buckets" and "Impact ledger, merge rules and checkout" bind this story.


## Acceptance Scenarios

- **S01 [OC01] [runtime] A composed server lists all three kinds, end to end**
  - **Given** `DartclawRuntime` composed on PostgreSQL with a fake harness, holding a standalone task in `review`, a `completed` workflow run with one `accepted` child task, and a `failed` `daily-summary` prompt-job run record
  - **When** the operator opens `/runs`, then `/runs?background=1`
  - **Then** the first page lists the review task first and the workflow run after it, with no child task or prompt-job row. The second adds the child task and the `daily-summary` row. The rows link to `/tasks/<id>`, `/workflows/<id>`, `/tasks/<childId>` and `/scheduling`

- **S02 [OC01] Each kind's row carries its fields**
  - **Given** a Slack-origin task "Add retry to webhook sender" in project `website`, created by `Tobias` 2 hours ago, first moved to running 1 hour 30 minutes ago, and in review. Also an `implement-story` run with `PROJECT=website`, origin `web`, starter `operator`, awaiting approval at step `plan-approval`, started 5 hours ago. Also its child task "Implement: Billing export", accepted 31 minutes after it first moved to running. Also a `heartbeat` prompt-job run that completed in 12 seconds. Also a queued task that has never run
  - **When** `/runs?background=1` renders
  - **Then** the task row reads kind Task, sub-line `website`, status "Review", origin "Slack", started by `Tobias`, started "2h ago", duration "1h 30m so far"
  - **And** the run row reads kind Workflow run, title `implement-story`, sub-line `website · implement-story · step "plan-approval"`, status "Awaiting approval", origin "Web", started by `operator`, duration "5h 0m so far"
  - **And** the child row reads kind Task with a "background" tag, sub-line `website · child of "implement-story"`, origin "Web" and starter `operator` taken from its run, status "Completed", duration "31m"
  - **And** the prompt-job row reads kind Scheduled run with a "background" tag, title `heartbeat`, sub-line "job `heartbeat`", origin "Schedule", started by `scheduler`, status "Completed", duration "12s"
  - **And** the queued task's duration cell is the absent-value dash

- **S03 [OC02] Origin badges name every surface, and an unrecorded one reads Unknown**
  - **Given** tasks or runs whose origin surface is each of `slack`, `googlechat`, `whatsapp`, `signal`, `web`, `cron`, `mcp`, `cli`, `api` and `github`, plus a task with no stored origin, a run whose `origin_json` is NULL, a 0.28.1 task origin naming channel type `bogus`, and a task with no `created_by`
  - **When** `/runs` renders
  - **Then** the badges read Slack, Google Chat, WhatsApp, Signal, Web, Schedule, MCP, CLI, API and GitHub. The three unrecorded or unlisted origins read "Unknown", and those rows are still listed and filterable. The starter cell of the task with no `created_by` is the absent-value dash

- **S04 [OC03] Waiting rows come first, whatever the toggle says**
  - **Given** a standalone task in review created 1 hour ago, a run awaiting approval started 5 hours ago, and a workflow child task in review created 40 minutes ago, plus running, failed and completed rows started between 10 minutes and 3 days ago
  - **When** `/runs` renders with the background toggle off, and again with it on
  - **Then** both renderings open with the group "Waiting on you · 3", holding the child task, the standalone task and the run, newest first. The group "All runs" follows, holding the rest newest first. The child task in review is listed with the toggle off, and no other child task is

- **S05 [OC03] Status filters select exactly their rows, and the waiting count holds across filters**
  - **Given** the rows of scenario S04, plus a queued task, a cancelled run and a rejected task
  - **When** `/runs?status=running`, `?status=waiting`, `?status=failed` and `?status=completed` render, and then `/runs?status=bogus`
  - **Then** each filter lists exactly the rows of its status under one group named for the filter ("Running", "Waiting on you · 3", "Failed", "Completed"). The failed filter shows no waiting row. The queued, cancelled and rejected rows appear only with no filter, with the neutral status dot. `?status=bogus` renders as no filter
  - **And** in every rendering the pressed chip is the active filter and the Waiting on you chip reads "Waiting on you (3)"

- **S06 [OC03] The list pages on the server**
  - **Given** 60 non-background tasks and 520 prompt-job run records, all completed
  - **When** `/runs?page=1`, `?page=3`, `?page=9` and `/runs?background=1&status=completed&page=21` render
  - **Then** page 1 holds the 25 newest tasks with "Previous" disabled and the label "Page 1 of 3". Page 3 holds the last 10 tasks. `?page=9` renders page 3. The background page is page 21 of 24 and holds rows 501 to 525 of the 580, newest first across both kinds
  - **And** the Previous and Next links and the chip and toggle links each keep the other two parameters

- **S07 [OC04] An empty instance and an empty filter each say what to do**
  - **Given** an instance with no task, workflow run or prompt-job run record; then one holding only a running task; then one holding only prompt-job run records
  - **When** `/runs` renders on the first, `/runs?status=failed` on the second, and `/runs` with the toggle off on the third
  - **Then** the first shows "No runs yet" with "Tasks, workflow runs and scheduled runs show up here." and a New task action, and no filters, table or pager. The second keeps the filters, and the table holds one row "No failed runs." with a "Clear filter" action to `/runs`. The third's row says only background runs exist and offers "Show background runs"

- **S08 [OC04] The page starts work through the existing entry points**
  - **Given** a server with tasks shown and the workflow service; then one with tasks shown and no workflow service; then one with the task service and the workflow service but tasks hidden (no configured task entry point), holding a workflow child task
  - **When** `/runs` renders on each, the third also with `?background=1`
  - **Then** the first page's header offers "New task", which loads the existing New Task dialog from `/tasks/new` into the page, and "Run workflow", a link to `/workflows`. The second offers only New task and the third only Run workflow. Each page lists only the kinds its services hold, the third's child task row still links to `/tasks/<childId>`, and each renders without error

- **S09 [OC03] [runtime] An open runs page refreshes on task and workflow status changes**
  - **Given** the runs page open at `/runs?status=waiting&page=2` in a browser connected to the task stream
  - **When** a `task_status_changed` frame arrives, then a `workflow_sidebar_update` frame carrying a `runId`, then a `workflow_sidebar_update` frame without one
  - **Then** each of the first two re-fetches `/runs?status=waiting&page=2` as a fragment and replaces the page content in place, and the third changes nothing


## Structural Criteria

- **SC01** `runStatusBucket` maps every value of `TaskStatus`, `WorkflowRunStatus` and `PromptJobRunStatus` explicitly. Adding a status value to any of them fails the analyzer or the bucket test until it is mapped, and the runs list derives every bucket through this one function.
- **SC02** A `/runs` request reads tasks, workflow runs and projects once each, the first-running times of the page's task rows in at most one `TaskEventService.firstRunningTimes` call, and prompt-job runs in a bounded number of calls, whatever the number of rows. No source is read once per row.
- **SC03** The web UI section of the system architecture doc, the design system's wide-tier list and the 0.29 CHANGELOG describe the runs list.
- **SC04** `dart run dev/tools/arch_check.dart` and the per-file limit pass on the finished tree.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/runs/` (new): `run_status_bucket.dart`, `runs_list_query.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/web/pages/runs_page.dart` (new), `web/system_pages.dart`, `server_deps.dart` and the composition that reaches it (`StorageWiring.promptJobRuns` to the page)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/templates/` – `runs.html`, `runs.dart` (new), `loader.dart#expectedTemplates`, `helpers.dart` (duration formatter)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/static/` – `app.css` (runs-page rules), `controllers/dc_tasks_controller.js` (refresh)
- `../dartclaw-public/packages/dartclaw_core/lib/src/storage/` – `prompt_job_run_repository.dart` (`count`), `task_event_service.dart` (`firstRunningTimes`); `test/storage/` – `contract/repository_contract.dart`, `task_event_service_test.dart`, `file_execution_store_test.dart`
- `../dartclaw-public/packages/dartclaw_testing/lib/` – `InMemoryPromptJobRunRepository`, unless story S05 already ships one; `src/in_memory_task_event_service.dart` (`firstRunningTimes`)
- `../dartclaw-public/packages/dartclaw_runtime/test/` – `runs/`, `web/pages/runs_page_test.dart`, `web/system_pages_test.dart`, `static/runs_refresh_controller_test.dart`, `integration/runs_list_postgres_live_test.dart`; `dev/tools/postgres_contract.sh` (plain lane runtime list)
- Documents per the ledger below

### Impact ledger
- **Schema**: none.
- **Packages**: `dartclaw_runtime` (the classifier, the list query, the page, the template, CSS, the controller refresh, page registration), `dartclaw_core` (`PromptJobRunRepository.count`, a repository method the paging needs, and `TaskEventService.firstRunningTimes`, the bulk read FR2's duration clock needs), `dartclaw_testing` (in-memory prompt-job repository, and the in-memory task-event service's `firstRunningTimes`). The plan's Impact sentence omits `dartclaw_testing`. Sizes re-measured by TI09.
- **Service wiring**: the prompt-job repository reaches `registerSystemDashboardPages` as one new parameter, in its own block at each call site. No MCP tool, HTTP API route or config key. No `sidebar.dart` or `sidebar.html` edit.
- **Documents**: `dev/architecture/system-architecture.md` § Web UI and its "Current through" marker; `dev/design-system/DESIGN.md` § Layout primitives wide-tier list; `CHANGELOG.md` 0.29.0 section only. Deviations from the wireframe go to this FIS's Implementation Observations, for story S14 to record in `docs/wireframes/deviations.md`. User guide pages: story S14.

### What We're NOT Doing
- The rail's Work group, the Waiting on you rail entry and count, and moving Tasks and Workflows out of System – story S07. Until it lands, the Runs entry renders under the sidebar's Extensions group.
- Redirecting `/tasks`, removing the Workflows page's run list, removing the New Task dialog's workflow tab, and changing the task SSE and sidebar-state payloads – story S07. It keeps a task status frame and a run status frame carrying `runId` that this page refreshes on.
- The List/Metrics tab bar and the Metrics tab – story S09, which adds the tabs to this page's template.
- Measuring the 500 ms target with 1,000 synthetic runs, and the screen captures – story S13.
- Seeding records: the rows come from story S04's origins and story S05's prompt-job records on `visual`.
- A JSON API or CLI listing of runs – FR6 asks for one web page.
- A search box, project or kind filter, or sort control – the Decisions Log makes status filters and the toggle the only filters.
- A detail page for a prompt-job run – its row links to the Scheduling page, which the wireframe draws.
- Live refresh on a prompt-job fire – no existing event announces one. The scope names the task and workflow status events.
- A row for a skipped scheduled fire – story S05 records none.
- Registering `/tasks/<id>` when tasks are hidden – story S07 keeps `TasksPage` registered whenever the task service exists, so the child-task rows' links resolve.


## Architecture Decision

**Approach**: A `RunsPage` at `/runs` renders one server-paged list from `RunsListQuery`. The query reads tasks, workflow runs and projects once each from their existing services, and reads prompt-job runs through `PromptJobRunRepository`, taking only the newest rows a page needs. It merges the three kinds in memory, classifies each row through `runStatusBucket`, sorts waiting rows first and the rest newest first, slices the requested page, and reads the first-running times of that page's tasks in one call. The live refresh reuses the shell's existing task-stream connection.
**Why this over the floor**: The floor is to extend the Tasks page with workflow runs. FR6 rules it out: it requires "one list over tasks, workflow runs and scheduled runs", and story S07 redirects `/tasks` to this page. A SQL union over the three tables is ruled out because each table has one repository owner. In-memory merging is the floor at Proportionality's scale.

**Names later stories build on** (each fixed here):
- **Route**: `/runs`, with `status` = `running` | `waiting` | `failed` | `completed` (absent or unrecognised: all), `background=1`, and `page` (1-based, clamped to the last page). Story S07's Waiting on you entry opens `/runs?status=waiting`.
- **Page**: `RunsPage` in `packages/dartclaw_runtime/lib/src/web/pages/runs_page.dart`, with `title` "Runs" and `navGroup` `work`. The group name `work` is the one story S07 renders. The content root is `#runs-content`, and the template is `runs` (`templates/runs.html`, `templates/runs.dart`).
- **Buckets**: `enum RunStatusBucket { running, waitingOnYou, failed, completed }`, and `RunStatusBucket? runStatusBucket(Object record)` for a `Task`, `WorkflowRun` or `PromptJobRun`, which throws `ArgumentError` for anything else. Both live in `packages/dartclaw_runtime/lib/src/runs/run_status_bucket.dart`. Task `running` and run `running` map to running. Task `review` (workflow child tasks included) and run `awaitingApproval` map to waitingOnYou. `failed` maps to failed. Task `accepted`, run `completed` and prompt-job `completed` map to completed. Task `draft`, `queued`, `interrupted`, `rejected` and `cancelled`, and run `pending`, `paused` and `cancelled`, map to null (listed only with no filter). Prompt-job `running` and `failed` map to their names.
- **Query**: `RunsListQuery` in `packages/dartclaw_runtime/lib/src/runs/runs_list_query.dart`, constructed from `TaskService?`, `WorkflowService?`, `PromptJobRunRepository?`, `ProjectService?` and `TaskEventService?` (the page passes `PageContext.taskEventService`), each absent kind contributing nothing; without the task-event service no task row has a duration. `Future<RunsListPage> page({RunStatusBucket? status, bool background = false, int page = 1, int pageSize = 25})` returns the rows, `total`, `pageCount`, the clamped `page`, `waitingCount` and `hasAnyRecord`. `Future<int> waitingCount()` counts tasks in review (children included) plus runs awaiting approval, ignoring toggle and filter, for story S07's rail count.
- **Background rows**: a task whose `workflowRunId` is set, and every prompt-job run. A background row in review is listed whatever the toggle says.
- **Duration** (FR2's clock, the plan's "One clock for a task's duration"): a task's runs from its first `statusChanged` event to `running` to its terminal time (`completedAt`), reads "so far" until the task is terminal (a task in review included), and is absent when the task never ran. The Started column and the sort stay on `createdAt`. A run's runs from `startedAt` to `completedAt`, and a prompt-job run's from `startedAt` to `endedAt`. A record with no end runs "so far" while its status is not terminal; a terminal one with no end has no duration. `formatRunDuration(Duration)` in `templates/helpers.dart` (`12s`, `3m 10s`, `14m`, `5h 2m`) formats it, shared with story S09.
- **First-running read**: `TaskEventService.firstRunningTimes(Iterable<String> taskIds)` → `Future<Map<String, DateTime>>` in `packages/dartclaw_core/lib/src/storage/task_event_service.dart`. For each id it returns the time of the task's earliest `statusChanged` event whose `newStatus` is `running`, and no entry for a task that never ran. It is one query for the whole set on PostgreSQL, implemented on the file store too, and overridden by `InMemoryTaskEventService`. Story S08 reuses it for a task's start.
- **Repository addition**: `PromptJobRunRepository.count(PromptJobRunFilter)`, with the same matching as `list`.

**Flow**: request → `RunsPage` parses `status`/`background`/`page` → `RunsListQuery.page` → `TaskService.list()`, `WorkflowService.list()` and `ProjectService.getAll()` once each. When the toggle is on and the filter is not `waiting`, it calls `PromptJobRunRepository.count` and pages `list` in chunks of at most 500 down to the needed offset. → classify, drop background non-waiting rows when the toggle is off, filter by bucket, sort, slice → `TaskEventService.firstRunningTimes` over the page's task ids (skipped when the page holds none) → `runs` template (full page, or fragment for `HX-Request`).


## Constraints & Gotchas

- **Constraint**: Canon has no stacked-row table: every existing list table scrolls sideways in `.table-wrap` at 768px and below. The owner-approved wireframe restacks each row into a labelled block instead. – Workaround: follow the wireframe with page-local `app.css` rules keyed on the runs table and per-cell `data-label` attributes. Leave the canon `.data-table` and the other tables alone, and note the second pattern in Implementation Observations.
- **Constraint**: `taskStatusPresentations` gives `queued` an `--attention` dot, but the design system reserves that pulse for "blocked on you". – Workaround: the runs list takes its dot from the bucket (`--live`, `--attention`, `--error`, `--success`) and gives unbucketed rows `--idle`. The task pages keep their own table.
- **Constraint**: A workflow child task stores no origin and no `created_by` (story S04). – Workaround: a child row reads origin and starter from its run, found in the run list the query already holds. With the run gone, it reads Unknown and the absent dash.
- **Constraint**: Another session holds uncommitted edits to `CHANGELOG.md`, `dev/state/DECISIONS.md`, `task_executor.dart`, `task_executor_helpers.dart`, `version.dart` and the pubspecs. – Workaround: touch none of them except this story's own `CHANGELOG.md` hunk, and commit by path.
- **Constraint**: A new template file renders only once it is listed in `loader.dart#expectedTemplates` and the embedded assets are regenerated (`dart run dev/tools/embed_assets.dart`). Without the regeneration, the analyzer and the page tests see the old asset set.


## Implementation Plan

### Implementation Tasks

- **TI01** `RunStatusBucket` and `runStatusBucket` exist as named in § Architecture Decision, with one exhaustive `switch` per status enum.
  - **Verify**: `packages/dartclaw_runtime/test/runs/run_status_bucket_test.dart` (new) – iterates `TaskStatus.values`, `WorkflowRunStatus.values` and `PromptJobRunStatus.values` and asserts each value's bucket from the § Architecture Decision table, a workflow child task in review included; a `String` argument throws `ArgumentError`
  - **SATISFIES**: SC01

- **TI02** The two reads the page adds exist. `PromptJobRunRepository.count(PromptJobRunFilter)` returns the number of rows `list` would return without a limit, and an in-memory `InMemoryPromptJobRunRepository` in `dartclaw_testing` implements `insert`, `list` and `count` for tests that run no SQL. `TaskEventService.firstRunningTimes` exists as § Architecture Decision "First-running read" names it, on PostgreSQL and the file store, and `InMemoryTaskEventService` overrides it.
  - Pattern: `packages/dartclaw_testing/lib/src/in_memory_turn_trace_service.dart#InMemoryTurnTraceService`. Reuse story S05's fake if it already ships one.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the `[contract:repository.prompt_job_run]` group gains a case: for each listing of story S05's scenario S08, and for an empty filter, `count` equals the length of `list` with limit 500. The `[contract:repository.task_event]` group gains a case: over a task moved to running twice with a push-back between, a task moved to running once, a task never moved to running and a task not asked for, `firstRunningTimes` maps the first two to their earliest move to running and holds no entry for the other two; `packages/dartclaw_core/test/storage/task_event_service_test.dart` and `packages/dartclaw_core/test/storage/file_execution_store_test.dart` – the same case passes on `InMemoryTaskEventService` and on `TaskEventService.file`
  - **SATISFIES**: S02, S06, SC02

- **TI03** `RunsListQuery.page` returns one ordered page over the three kinds. Each row holds the fields of scenario S02 and the origin and starter of scenarios S02 and S03. The waiting rows come first, then the rest, each group newest first. The status filter and background rule apply, `total`, `pageCount` and the clamped `page` are set, and `waitingCount` and `hasAnyRecord` are filled. Each row's start and duration follow § Architecture Decision "Duration", the tasks' first-running times coming from one `firstRunningTimes` call over the page's task rows after the slice.
  - Depends on TI01, TI02.
  - **Verify**: `packages/dartclaw_runtime/test/runs/runs_list_query_test.dart` (new), over `InMemoryTaskRepository`-backed services, an in-memory workflow run repository, `InMemoryPromptJobRunRepository` and `InMemoryTaskEventService`. Groups assert scenarios S04, S05 (row sets per filter, `waitingCount` 3 under every filter and toggle) and S06 (page contents, clamping, page 21 of 24 across the 500-row chunk boundary). Further cases: a task's duration runs from its first move to running, not its creation, reads "so far" while it is in review, and is absent for a task that never ran and for every task without a task-event service; a child row's origin and starter come from its run, or read unknown with no starter once the run is gone; an absent service contributes no rows and no error. Counting fakes record one `list` call per service per `page` call, one `firstRunningTimes` call over exactly the page's task ids, and at most ⌈(offset + pageSize) / 500⌉ prompt-job `list` calls
  - **SATISFIES**: S02, S04, S05, S06, S08, SC02

- **TI04** `RunsPage` serves `/runs` through the `runs` template. The header holds New task (loading `/tasks/new` into a dialog host on the page) only when tasks are shown (`showTasks`), and Run workflow (a link to `/workflows`) only when the workflow service exists. A toolbar holds the status chips (`button.chip[aria-pressed]`, the waiting chip carrying its count in `.chip-meta`), the "Show background runs" `.form-toggle` and the live-region count ("N runs", or "R of N runs" once paged). The `.data-table` holds the group header rows and the status dot plus word, and kind, "background" and origin as neutral `.chip`s. The starter cell uses `.value-absent` when missing. The start is relative with an ISO `title`, and the duration comes from `formatRunDuration`. Below the table are the `.pager` and the empty and no-match states. The page sits in `.content-inner--wide`, and every cell carries `data-label`. Chip, toggle and pager requests swap `#runs-content` with `hx-push-url`.
  - Pattern: `packages/dartclaw_runtime/lib/src/templates/task_timeline.html` (filter chips), `templates/tasks.dart` (`pageHeaderTemplate`, `emptyStateTemplate`, the `/tasks/new` button), `templates/knowledge_hub.html` (`.pager`). Copy comes from `docs/wireframes/runs-list.html`, and the mobile restack rules go in `app.css` per § Constraints & Gotchas. Depends on TI03.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/runs_page_test.dart` (new) – the rendered HTML carries scenario S02's cell texts and links, scenario S03's eleven badge labels and the absent starter, scenario S05's pressed chip and "Waiting on you (3)", and scenario S06's pager label, disabled Previous and parameter-preserving links. It carries scenario S07's three states with their copy and actions, with no toolbar or table in the empty state, and scenario S08's header actions per configuration, the tasks-hidden page listing its child task with its `/tasks/<childId>` link. Every `td` carries `data-label`, an `HX-Request` gets the `#runs-content` fragment without the shell, and `route`, `title` and `navGroup` read `/runs`, Runs and `work`
  - **SATISFIES**: S02, S03, S05, S06, S07, S08

- **TI05** `registerSystemDashboardPages` registers `RunsPage` whenever tasks or workflows are shown, handing it the prompt-job repository and `showTasks`, which alone keys its New task action. `server_deps.dart` passes `StorageWiring.promptJobRuns` through the composition. The registry call in `web/web_routes.dart` passes none.
  - Keep the new parameter and the page's registration each in its own block (merge rule); put no new wiring in `service_wiring.dart` or `harness_wiring.dart`, which are near the per-file limit.
  - **Verify**: `packages/dartclaw_runtime/test/web/system_pages_test.dart` – with tasks shown, with only workflows, and with neither, `/runs` is registered, registered, and absent respectively, and the page registered with tasks hidden renders no New task action; the existing order assertions are updated to include Runs
  - **SATISFIES**: S08

- **TI06** The walking skeleton runs against PostgreSQL in the contract gate. It composes `DartclawRuntime` on a prepared PostgreSQL backend with a fake harness, writes scenario S01's records through the services and repositories, and drives `/runs` and `/runs?background=1` through `server.handler`.
  - Pattern: `packages/dartclaw_runtime/test/integration/postgres_serve_run_probe_test.dart`. Place the test in `packages/dartclaw_runtime/test/integration/runs_list_postgres_live_test.dart` and add it to the plain lane's runtime list in `dev/tools/postgres_contract.sh`. Depends on TI05.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the file runs with a positive test count and asserts every clause of scenario S01 on the two responses, including the row order and the four hrefs
  - **SATISFIES**: S01

- **TI07** On a page holding `#runs-content`, the shell's task-stream handler refreshes that content when a `task_status_changed` frame arrives, or a `workflow_sidebar_update` frame that carries a `runId`. It re-fetches the current path and query with `HX-Request`, replaces the element, and lets HTMX process the replacement.
  - Pattern: `packages/dartclaw_runtime/lib/src/static/controllers/dc_tasks_controller.js#refreshTasksPageContent`, generalised or mirrored for `#runs-content`; `test/static/task_refresh_controller_test.dart` for the Node harness.
  - **Verify**: `packages/dartclaw_runtime/test/static/runs_refresh_controller_test.dart` (new) – with `window.location` at `/runs?status=waiting&page=2`, the first two frames of scenario S09 each produce one fetch of that URL with `HX-Request` and one replacement processed by `htmx`, and the third produces none
  - **SATISFIES**: S09

- **TI08** The documents in the impact ledger describe the runs list. The system architecture § Web UI covers `RunsPage` over the three kinds, waiting first, the server paging and the refresh on the task stream, with "Current through" at 0.29. DESIGN.md's wide-tier list names the runs list. The 0.29.0 CHANGELOG section gains an entry for the runs list.
  - **Verify**: `` cmd: git grep -q 'RunsPage' -- dev/architecture/system-architecture.md && git grep -q 'Current through\*\*: 0.29' -- dev/architecture/system-architecture.md && git grep -q -i 'runs list' -- dev/design-system/DESIGN.md && git grep -q -i 'runs list' -- CHANGELOG.md `` – each document carries its part
  - **SATISFIES**: SC03

- **TI09** The package size targets and the per-file limit are re-measured on the finished tree.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_runtime`, `dartclaw_core` and `dartclaw_testing` within target; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC04


DECIDED: Statuses outside the four buckets are task `draft`, `queued`, `interrupted`, `rejected` and `cancelled`, and run `pending`, `paused` and `cancelled`. They are listed only with no filter, with the idle dot. A rejected task is not completed, because the operator turned it down. – An owner rule that rejected or cancelled counts as completed, or queued as running, would change one row of the bucket table and TI01's test.
DECIDED: A task's duration follows FR2's clock, from its first `statusChanged` event to `running` (not `startedAt`, which resets on every push-back round) to its terminal time. It reads "so far" until the task is terminal, a task in review included, although the wireframe draws review rows without "so far", and it is absent when the task never ran. The Started column and the sort stay on `createdAt`. Story S08 reads a task's start through the same `firstRunningTimes`.
DECIDED: A prompt-job row links to `/scheduling` and its starter reads `scheduler`, as the wireframe draws, because the record carries neither a detail page nor a starter. – A prompt-job detail page, or a starter recorded per fire, would change the row's href or starter cell.
DECIDED: Pages hold 25 rows, and the count reads "N runs" on a single page and "R of N runs" once paged (R the rows on this page), a reading of the wireframe's "12 of 58 runs". – An owner-chosen page size or count wording changes only TI04's template and TI03's default.
DECIDED: `RunsPage` declares `navGroup` `work`, so before story S07 adds the Work group it renders under Extensions. It is registered whenever tasks or workflows are shown. – Story S07 choosing another group key would rename one getter, and an owner rule tying the page to tasks alone would narrow TI05's condition.
DECIDED: Paging prompt-job runs needs a total, so `PromptJobRunRepository` gains `count` (the plan's "`dartclaw_core` only if a list query needs a repository method"). – A pager with Previous and Next only, and no "Page p of P", would drop TI02.
DECIDED: With the toggle off and only background records present, the no-match row offers "Show background runs" rather than "Clear filter", since there is no filter to clear. – Owner copy for this state changes TI04 only.
DECIDED: The CHANGELOG entry goes under the open `## [0.29.0]` top section, which the 0.29 branch cut with `dartclawVersion` 0.29.0 creates before story S01 runs. If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.
DECIDED: Code was read at `1ed267df7` on `feat/0.28.2`, and stories S04 and S05 are assumed delivered with the names their FIS fix (`RunOrigin`, `Task.origin`, `PromptJobRunRepository`, `StorageWiring.promptJobRuns`). – A name changed in their execution renames the reference here, and the executor re-reads each cited symbol on the 0.29 branch.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **Origin readers are `Task.origin` and `RunOrigin.starter`**: S04 replaced `TaskOrigin`/`WorkflowRunOrigin` with one `RunOrigin` (`dartclaw_core`), read through `Task.origin` and a workflow run's origin; `RunOrigin.starter` names who started a run (`operator`, `github`, `agent`). Workflow child tasks read `unknown`; their run's origin is the authority. Rationale: the reader names became concrete in S04's execution. Interpretation: show a child task's origin from its run, not from the task. Traced from: S04. Date: 2026-11-26.
- **`PromptJobRun` has no JSON form yet**: S05's `PromptJobRun` (`dartclaw_core`) has no `toJson`; times are stored UTC with a fixed six-digit fraction (`storage/stored_time.dart`, shared with `ReviewFeedbackRepository`), and `PromptJobRunRepository.list` caps `limit` at 500. Rationale: the record's shape was fixed in S05's execution. Interpretation: add serialization beside the type if this story needs one; reuse `stored_time.dart` for any new time column. Traced from: S05. Date: 2026-11-26.
- **Every waiting or in-flight status has a bucket**: PRD FR6 (amended 2026-12-01, review Findings 21 and 25) maps running = task `running`, `queued` and run `running`, `pending`; waiting on you = task `review`, `interrupted` and run `awaitingApproval`, `paused`; failed = `failed`; completed = task `accepted`, run and prompt-job `completed`. Only task `draft`, `rejected`, `cancelled` and run `cancelled` stay unbucketed (listed only under All), and the user guide says so. Rationale: the FIS's Buckets line left paused, interrupted, queued and pending unbucketed, so work needing a resume or retry showed under no filter. Interpretation: change `runStatusBucket` only, so the sort, the background rule and `waitingCount` follow it; waiting rows name how they wait (Review, Awaiting approval, Interrupted, Paused), while queued and pending rows read Running, because a queue state display stays out of scope (PRD § Out of Scope). Scenario S05's "queued … only with no filter" is superseded: the queued task lists under Running. Traced from: PRD amendment. Date: 2026-12-05.

## Implementation Observations

#### DRIFT
- ambiguous-intent: TI04 says "an `HX-Request` gets the `#runs-content` fragment". A sidebar navigation is also an `HX-Request` (it selects `#main-content` from the full page), so keying on the header alone breaks navigating to `/runs`. `RunsPage` answers with the fragment only when `wantsFragment` holds and `HX-Target` ends in `#runs-content`; the live refresh sends `HX-Target: #runs-content` with `HX-Request`. | Stale targets: this FIS TI04 | –

ASSUMPTION: Empty-filter copy for the filters the wireframe does not draw: "Nothing is running.", "Nothing is waiting on you.", "No completed runs."; the toggle-off background-only row reads "Only background runs so far." – owner copy changes `templates/runs.dart#_noMatch` only.
ASSUMPTION: The pager renders only when there is more than one page, as the wireframe's single-page states draw no pager. – an owner rule for an always-visible pager changes `runsContentFragment`.
ASSUMPTION: "Clear filter" keeps the background toggle (`/runs` with the toggle off, `/runs?background=1` with it on). – an owner rule that it resets the toggle changes `_noMatch`.
ASSUMPTION: Chip links keep the shown `page` as scenario S06 says, so a filter change can land past the new last page and is clamped. – an owner rule that a filter change resets to page 1 drops `page` from the chip hrefs.
ASSUMPTION: A task row's status reads its bucket ("Completed" for an accepted task, as scenario S02's child row does), waiting rows read "Review" or "Awaiting approval", and unbucketed rows read their own status title-cased (Queued, Rejected, Paused). – an owner label table changes `_statusLabel`.
ASSUMPTION: A task's project sub-line omits `_local`, as the task pages do, and a child task without a `projectId` takes its run's `PROJECT` variable; a running run's sub-line adds "step N of M" from its definition snapshot, as the wireframe draws. – changes `RunsListQuery._taskRow` / `_runRow` only.
ASSUMPTION: `formatRunDuration` adds a days tier (`3d 4h`) for runs awaiting approval for days, and reads `0s` for a negative span from clock skew. – an owner format changes the helper only.
ASSUMPTION: The Runs nav entry uses the existing `play` icon until story S07 places it in the Work group. – S07 choosing another icon changes one getter.

Wireframe deviations for story S14's `deviations.md`:
- New task and Run workflow sit in the page header (`pageHeaderTemplate`) inside `#runs-content`, as on the Tasks page, not in the topbar.
- A workflow run's title is its definition name (scenario S02), not "definition: subject" as drawn.
- Review rows read "so far" (FIS DECIDED); Started is relative for every row ("6h ago", never "today 09:00").
- The Unknown origin badge is a plain neutral chip; the wireframe draws it dashed.
- The mobile restack is a second table pattern beside canon's sideways-scrolling `.table-wrap`: page-local rules in `app.css` keyed on `.runs-table` and per-cell `data-label` (FIS § Constraints & Gotchas).

Deferred to plan-final verification:
- TI02/TI06 `cmd: bash dev/tools/postgres_contract.sh` – the whole script was not run. Its parts this story changes ran against a disposable PostgreSQL 14 container: `dart test --run-skipped -t integration --concurrency=1 test/storage/contract/postgres_backend_contract_test.dart` (core) -> 47 passed, incl. `count equals the length of each listing` and `firstRunningTimes maps each asked task to its earliest move to running in one read`; `dart test --run-skipped -t integration --concurrency=1 test/integration/runs_list_postgres_live_test.dart` (runtime) -> 1 passed. Assertion: every repository contract group and the runs-list walking skeleton pass on both lanes, and `contract_groups_check` still sees every shared group.
- Full tier `mise check-full` (`--no-full-tier`).

NOTICED BUT NOT TOUCHING: canon's touch tier (`dev/design-system/components.css`, `@media (max-width: 768px), (pointer: coarse)`) gives every `.chip` a 44px floor, non-interactive metadata chips included; the runs table caps its own `span.chip` back to 22px. A canon fix would scope the floor to `button.chip, a.chip`.
NOTICED BUT NOT TOUCHING: `dartclaw_testing`'s `in_memory_turn_trace_service.dart` and `in_memory_temporal_knowledge_graph_service.dart` each keep a private copy of the unused SQL backend this story extracted to `src/unused_database_backend.dart`; left alone to stay off files a parallel story may touch.
- P3 (visual review), Routing: Note – `packages/dartclaw_runtime/lib/src/static/app.css` `.runs-table`: columns size to content, so they shift when a filter swaps the rows in place. A fixed `table-layout` or column widths would hold them.
- P3 (visual review), Routing: Note – `templates/runs.dart#runsContentFragment`: the page header's left side is empty (no title or subtitle; the topbar carries "Runs"). Part of the recorded header-placement deviation.

Reviewed: a fresh reviewer ran `andthen:review --quick --fix --auto` against this FIS and found nothing to fix (0 findings; format, analyze, the runs/web/static/templates and core storage suites, the live PostgreSQL test, arch_check and the per-file limit all green); a fresh reviewer ran `andthen:visual-validation` on `/runs` at 1280px and 375px – PASS on all six required views (default, background, waiting and failed filters, no-match, in-place swaps with Back and the New task dialog, mobile restack with no horizontal scroll), no console errors, two P3 notes above. No repair round was needed. Not judged visually: the pager and the empty-instance and background-only states, which the visual seed cannot reach (the page tests assert their markup and copy).

#### DRIFT
- spec-stale: SC02 claims a bounded number of prompt-job calls; the chunked read costs ceil(25p/500) calls for page p, as the FIS Flow line describes | Stale targets: s06 SC02 | –
- spec-stale: `runs_list_query_test.dart` "status filters › each filter selects exactly the rows of its bucket, and waitingCount holds under every filter" now expects the queued task under Running (`['task-queued', 'task-running']`), per the 2026-12-05 Discovered Requirement "Every waiting or in-flight status has a bucket" | Stale targets: this FIS scenario S05 ("The queued … rows appear only with no filter"), the DECIDED unbucketed-status line | –
- spec-stale: `runs_page_test.dart` "filters › each filter lists its rows under one group named for it, the pressed chip and the waiting count" now expects the queued task under Running and no longer asserts its idle dot under All, per the 2026-12-05 Discovered Requirement "Every waiting or in-flight status has a bucket" | Stale targets: this FIS scenario S05 (queued row's neutral dot), the ASSUMPTION status-label line (Queued and Paused no longer unbucketed) | –
