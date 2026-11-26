# S09: Run Metrics Page

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S09

## Feature Overview and Goal

**Intent**: The owner judges whether a workflow or skill change made runs need fewer corrections, finish sooner or cost less, and story S08's CLI answers that only in a terminal; this story puts the same rows and totals on the Runs page, so the comparison is a tab and a range chip away.

**Expected Outcomes**:

- [OC01] For a chosen range, each top-level task, workflow run and scheduled run shows its human interventions, start → accepted (or completed) time, tokens and estimated USD, with a totals row over the whole range, and a missing input reads n/a with its reason, or "not reported" for USD, never a made-up zero.
- [OC02] Each of the three metric cards shows its total, its per-run figure, its definition (always visible, not on hover) and how many runs it left out.
- [OC03] The operator narrows the figures by a preset or custom time range, a project and a kind, and an invalid custom range is refused, naming the field.
- [OC04] Metrics is a tab of the Runs page with the same page actions. Its table pages on the server, and an empty range says what to do next.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from this repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout. Proof and Verify targets are public-root-relative (`packages/...`, `dev/...`) and run from that checkout. Paths starting `docs/` are in this repo and arrive in the exported bundle under `dev/bundle/docs/`.

- `docs/specs/0.29/prd.md#fr2-run-outcome-metrics` – the page criterion ("per-run rows and totals, each metric with its one-line definition"), the totals, mean and n/a rules. The CLI and the derivation belong to story S08.
- `docs/specs/0.29/prd.md#non-functional-requirements` – "every metric shows its definition" binds here. The 500 ms render at 1,000 runs and the desktop and mobile captures are story S13's.
- `docs/specs/0.29/prd.md#decisions-log` – rows: Metrics is a tab of Runs; duration totals are a sum with a per-run mean; prompt-job runs show tokens only; n/a is per metric; tokens for every provider and USD only where reported.
- `docs/wireframes/run-metrics.html` (states via `#state=default|custom|no-cost|empty`; shared `factory-work.css` and `factory-work.js`, exported with the bundle so it renders styled) – structure, copy and states. Its closing design notes map each region to a design-system component. Its card definition texts predate the Decisions Log: the text of `runMetricDefinitions` governs.
- `docs/wireframes/factory-work-validation.md` § Remediation – FW-07 (the Metrics tab carries the List tab's page actions), FW-15 (chips wrap) and FW-06 (44px controls at 768px and below).
- `../dartclaw-public/dev/design-system/DESIGN.md` – visual style: § Layout primitives (wide tier), Cards (`.card-metric`), Tabs, Chips, Forms and Selects, List toolbar and pager, Empty and absent states.
- `docs/specs/0.29/s08-run-metrics-query-and-cli-summary.md` § Architecture Decision – `RunMetricsQuery.run`, `RunMetricsFilter`, `RunMetricsKind`, `RunMetricsReport` and its row and totals fields, `runMetricDefinitions`, `ServerTaskDeps.runMetrics`, and the row, n/a and USD rules this page renders without re-deriving.
- `docs/specs/0.29/s06-runs-list.md` § Architecture Decision – `RunsPage`, route `/runs`, `#runs-content`, the `runs` template, `formatRunDuration`, the kind labels and row hrefs, and its § Constraints & Gotchas mobile restack rules.
- `docs/specs/0.29/plan.json` – `sharedDecisions` "Waiting on you and the status buckets" and "Impact ledger, merge rules and checkout" bind this story.


## Acceptance Scenarios

The fixture "the five-row report" is a `RunMetricsReport` for 21 Oct to 20 Nov 2026 holding, newest first:

| # | Row | Status | Interventions | Time | Tokens (in / out / cache-read / cache-write) | USD |
|---|---|---|---|---|---|---|
| 1 | workflow run `implement-prd`, project `cookbook` | running | 3 | n/a | 1,900,000 / 210,000 / 600,000 / 40,000 | $4.10 partial |
| 2 | task "Add retry to webhook sender", project `website` | review | 2 | n/a | 310,000 / 42,000 / 95,000 / 0 | $1.05 reported |
| 3 | task "Draft release notes", project `cookbook` | accepted | 1 | 7m | n/a | n/a |
| 4 | prompt-job run `heartbeat`, no project | completed | n/a | n/a | 4,000 / 2,000 / 0 / 0 | not reported |
| 5 | workflow run `code-review`, project `website` | completed | 0 | 9m | 140,000 / 22,000 / 61,000 / 0 | $0.61 reported |

Its totals are: 5 runs; interventions 6 (4 counted, 1 excluded); time 16m with a mean of 8m (2 counted, 3 excluded); tokens 2,354,000 / 276,000 / 756,000 / 40,000 (4 counted, 1 excluded); USD $5.76 partial with 1 not reported.

- **S01 [OC01,OC04] [runtime] A composed server shows the metrics of real records, end to end**
  - **Given** `DartclawRuntime` composed on PostgreSQL with a fake harness, holding the records of story S08's scenario S01 (its task, its workflow run with a child task and a gate round, their turns and `session_cost:` entries), all within the last 7 days
  - **When** the operator opens `/runs`, follows its Metrics tab, then opens `/runs/metrics?range=7`
  - **Then** `/runs` carries a List | Metrics tab bar whose Metrics tab links to `/runs/metrics`. The metrics page lists the run first and the task second, with no child-task row. It shows story S08's scenario S01 figures in the rows and in the totals row (2 interventions, 1h 10m, $0.35), and the run's title links to `/workflows/<runId>` and the task's to `/tasks/<taskId>`

- **S02 [OC02] Each card shows its total, per-run figure, definition and excluded runs**
  - **Given** the five-row report
  - **When** `/runs/metrics` renders
  - **Then** the Human interventions card reads 6, "1.5 per run" and "1 excluded: 1 scheduled". The Start → accepted card reads 16m, "8m per run" and "3 excluded: 1 in review, 1 running, 1 scheduled". The Tokens card reads 3.4M, "856.5K per run", "in 2.4M · out 276.0K · cache 796.0K", "Estimated USD: $5.76 (partial: 1 run not reported)" and "1 excluded: 1 no turns"
  - **And** under each value, as visible text, the card shows its definition from `runMetricDefinitions`. The Tokens card shows both the tokens and the estimated USD definitions, so all four definitions are on the page

- **S03 [OC01] Rows and the totals row show values, n/a reasons and USD states**
  - **Given** the five-row report and a project service naming `cookbook` "Cookbook" and `website` "Website"
  - **When** `/runs/metrics` renders
  - **Then** row 1 reads kind Workflow run, title `implement-prd` linking to `/workflows/<id>`, "Started <d MMM yyyy>", project Cookbook, 3, "n/a (running)", "1.9M / 210.0K / 640.0K", "$4.10 partial"
  - **And** row 2 reads "n/a (in review)" for time and "$1.05". Row 3 reads 7m, "n/a (no turns)" for tokens and "n/a" for USD. Row 4 reads kind Scheduled run, title `heartbeat` linking to `/scheduling`, the absent-value dash for project, "n/a" for interventions and time, and "not reported" for USD. Row 5 reads 0, 9m and "$0.61"
  - **And** the totals row reads "Totals · 5 runs", "6 (1 excluded)", "16m (3 excluded)", "2.4M / 276.0K / 796.0K (1 excluded)" and "$5.76 partial". The footnote under the table says child tasks are summed into their run

- **S04 [OC01] No provider reported cost, so USD reads "not reported", never $0**
  - **Given** a report whose three rows carry tokens and USD state `not_reported`, with totals USD state `not_reported`
  - **When** `/runs/metrics` renders
  - **Then** every row's USD cell, the totals row's USD cell and the Tokens card's line read "not reported", and the page contains no "$0.00"

- **S05 [OC03] Range, project and kind reach the query, and unknown values fall back to the defaults**
  - **Given** the server's clock at 2026-11-20 12:00 local time and projects `cookbook` and `website`
  - **When** `/runs/metrics` renders with no parameters, with `?range=7`, `?range=90`, `?range=custom&from=2026-11-01&to=2026-11-14`, `?range=custom`, `?project=website&kind=workflow`, and `?range=bogus&project=nope&kind=boss`
  - **Then** the query receives, in order: 2026-10-21 12:00 to now; 7 days back to now; 90 days back to now; 2026-11-01 00:00 local to the end of 2026-11-14 local; the last-30-days bounds with From and To prefilled 2026-10-21 and 2026-11-20; the last 30 days with project `website` and kind `workflow`; and the last 30 days with no project and no kind
  - **And** each rendering presses exactly one range chip (`aria-pressed="true"`) matching its range, shows From and To only for Custom, shows the selected project and kind in the selects, and reads the count line "<N> runs · 21 Oct – 20 Nov 2026" for the default range

- **S06 [OC03] An invalid custom range is refused, naming the field**
  - **When** `/runs/metrics?range=custom&from=2026-13-01&to=2026-11-14` renders, and then `?range=custom&from=2026-11-15&to=2026-11-14`
  - **Then** each answers 400 with a warning banner naming From. The filters keep the submitted values, no card, table or pager renders, and the query is not called

- **S07 [OC04] The table pages on the server while the cards and totals cover the whole range**
  - **Given** a report of 60 rows and totals over all 60
  - **When** `/runs/metrics?range=90&kind=task&page=1`, `?page=3` and `?page=9` render (same range and kind), and then a report of 10 rows renders
  - **Then** page 1 holds rows 1 to 25, with Previous disabled and "Page 1 of 3". Page 3 holds rows 51 to 60, and `?page=9` renders page 3. The cards and the totals row are the same on every page and count 60 runs. The Previous and Next links keep `range`, `from`, `to`, `project` and `kind`. The 10-row report renders no pager

- **S08 [OC04] An empty range says what to do**
  - **Given** a report with no rows
  - **When** `/runs/metrics?project=website&kind=task` renders
  - **Then** the filters stay with the count line "0 runs · …". In place of the cards and table it shows "No runs in this range", "Widen the range or clear the project and kind filters." and a "Last 90 days" action to `/runs/metrics?range=90`

- **S09 [OC04] Metrics is a tab of Runs, present only where metrics exist**
  - **Given** a server whose `ServerTaskDeps.runMetrics` is set, with tasks and workflows shown, and a second server with tasks shown and no metrics query (file storage)
  - **When** `/runs` and `/runs/metrics` render on the first, `/runs/metrics` is requested with `HX-Request`, and `/runs` and `/runs/metrics` are requested on the second
  - **Then** on the first, both pages carry the same header actions (New task, Run workflow) and the List | Metrics tab bar, with `aria-current="page"` on the current tab, and the rail marks Runs as active on both. The `HX-Request` response is the `#run-metrics-content` fragment without the shell. On the second, `/runs` has no tab bar and `/runs/metrics` answers 404


## Structural Criteria

- **SC01** The page shows each metric's label and definition from `runMetricDefinitions`. No page, template or CSS file carries definition text of its own.
- **SC02** A `/runs/metrics` request calls `RunMetricsQuery.run` at most once and `ProjectService.getAll` at most once, whatever the number of rows. Paging slices the one report in memory.
- **SC03** One compact count formatter serves the metrics page, the task pages and session info. The two private copies in `templates/tasks.dart` and `templates/session_info.dart` are gone, and their output is unchanged.
- **SC04** The user guide's web UI section, the system architecture § Web UI, the design system's wide-tier list and the 0.29 CHANGELOG describe the metrics tab.
- **SC05** `dart run dev/tools/arch_check.dart` and the per-file limit pass on the finished tree.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/runs/run_metrics_view.dart` (new): request parsing and the view model
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/web/pages/run_metrics_page.dart` (new), `web/pages/runs_page.dart` (tab bar flag), `web/system_pages.dart`, `server_deps.dart#registerServerSystemPages`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/templates/` – `run_metrics.html`, `run_metrics.dart` (new), `runs.html` and `runs.dart` (shared page head), `loader.dart#expectedTemplates`, `helpers.dart` (compact count), `tasks.dart`, `session_info.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/static/app.css` – metrics card, `tfoot`, numeric-cell and shared restack rules
- `../dartclaw-public/packages/dartclaw_runtime/test/` – `runs/run_metrics_view_test.dart`, `web/pages/run_metrics_page_test.dart`, `web/system_pages_test.dart`, `templates/helpers_test.dart`, `integration/run_metrics_page_postgres_live_test.dart`; `dev/tools/postgres_contract.sh` (plain lane runtime list)
- Documents per the ledger below

### Impact ledger
- **Schema**: none.
- **Packages**: `dartclaw_runtime` only (page, view, template, CSS, registration, the formatter tidy). Sizes are re-measured by TI08.
- **Service wiring**: `registerSystemDashboardPages` gains one parameter, the `RunMetricsQuery?` that `registerServerSystemPages` reads from `ServerTaskDeps.runMetrics`. The parameter and the page's registration each sit in their own block. There is no new MCP tool, HTTP API route or config key, and no `sidebar.dart` or `sidebar.html` edit.
- **Documents**: `docs/guide/web-ui-and-api.md` § Web Interface › Features; `dev/architecture/system-architecture.md` § Web UI; `dev/design-system/DESIGN.md` § Layout primitives wide-tier list; `CHANGELOG.md` 0.29.0 section only. Deviations from the wireframe go to this FIS's Implementation Observations, for story S14 to record in `docs/wireframes/deviations.md`.

### What We're NOT Doing
- The derivation, the report, the definitions, `GET /api/metrics/runs` and `dartclaw metrics` – story S08. This page calls the query in process and re-derives nothing.
- Paging in the query or the route – story S08 returns every row in the range; this page slices it.
- Measuring the 500 ms render with 1,000 synthetic runs, and the captures against the wireframe – story S13.
- Seeding records – story S08 seeds the turns, and story S13 proves every kind renders.
- Live refresh on task or workflow status events – the scope does not ask for it. The metrics root is not `#runs-content`, so story S06's refresh leaves it alone.
- A child-task drill-down, a median, charts, or a before/after comparison view – FR2 asks for rows and totals; the Decisions Log fixes sum plus per-run mean.
- Separate cache-read and cache-write columns, or a per-provider breakdown – the wireframe draws one cache figure, and per-provider is PRD § Out of Scope.
- The rail's Work group – story S07.
- A CSV or JSON export from the page – the CLI's `--json` (story S08) covers it.


## Architecture Decision

**Approach**: `RunMetricsPage` serves `/runs/metrics` as a sub-page of Runs, a `DashboardNavigationExclusion` that marks Runs active as `KgTimelinePage` does for Knowledge. It parses the request into a `RunMetricsFilter`, calls `RunMetricsQuery.run` once in process, turns the report into a view through the pure `runMetricsView`, and slices 25 rows per page, while the cards and the totals row show the whole report. Both Runs pages render one shared page head (header actions plus the List | Metrics tab bar).
**Why this over the floor**: The floor is story S08's `dartclaw metrics` alone. FR2 rules it out: "When the operator opens the metrics page with a time range, the page shall show per-run rows and totals, each metric with its one-line definition." A paged query is ruled out because story S08 fixes the report unpaged, so in-memory slicing is the floor at Proportionality's scale.

**Names and rules this story fixes**:
- **Route**: `/runs/metrics` with `range` = `7` | `30` | `90` | `custom` (absent or unrecognised: `30`), `from` and `to` (`YYYY-MM-DD`, custom only; one missing takes the matching bound of the last 30 days), `project` (a project id, or absent or unknown: all), `kind` = `task` | `workflow` | `prompt_job` (`RunMetricsKind`; absent or unrecognised: all), and `page` (1-based, clamped to the last page). A preset runs from now minus N days to now. Custom dates are whole days in the server's local zone, both inclusive. An unparsable date, or From after To, is refused (scenario S06).
- **Page and template**: `RunMetricsPage` in `web/pages/run_metrics_page.dart` (`title` "Metrics", `navGroup` `work`), template `run_metrics` (`templates/run_metrics.html`, `templates/run_metrics.dart`) with content root `#run-metrics-content`. The shared head is a `runsHead` fragment in `templates/runs.html` with the active tab as a parameter. `RunsPage` renders it with the tab bar only when the metrics page is registered.
- **View**: `runMetricsView(RunMetricsReport, {projects, page, pageSize = 25})` in `lib/src/runs/run_metrics_view.dart`, returning the card figures, the page's row cells, the totals cells and the pager state. Request parsing lives beside it and takes an injectable `now`.
- **n/a reasons**: a prompt-job row reads plain "n/a" for interventions and time, and counts as "scheduled". Otherwise a null time reads "n/a (<status words>)" (`review` reads "in review", `awaitingApproval` reads "awaiting approval"), and an accepted task with a null time reads "n/a (no start recorded)". Null tokens read "n/a (running)" for a running prompt-job row and "n/a (no turns)" otherwise. USD is plain "n/a" when tokens are n/a. A card's excluded line groups the rows' reasons by count: "N excluded: a reason, b reason", largest first, then alphabetical.
- **Formats**: duration through `formatRunDuration`; token counts through `formatCompactCount` in `templates/helpers.dart`, the existing one-decimal K/M shape; cache is cache-read plus cache-write; USD as `$` with 2 decimals, with " partial" appended when partial, and "not reported" for `not_reported`. Per-run figures: interventions and tokens are sum ÷ counted (one decimal for interventions), and time is the report's mean. Dates use `d MMM yyyy` in the server's local zone, with the count line's first date dropping a repeated year.
- **Rows**: kind label, href and project cell follow story S06 (Task → `/tasks/<id>`, Workflow run → `/workflows/<id>`, Scheduled run → `/scheduling`). A project shows its `ProjectService` name, falls back to its id, and shows `.value-absent` when it has none.
- **Controls**: the range chips are submit buttons of one GET form, so a chip keeps the project and kind. A select change re-submits the form, and the custom dates apply with an Apply button. Each request swaps `#run-metrics-content` with `hx-push-url`, and the form also works as a plain GET without HTMX.


## Constraints & Gotchas

- **Constraint**: Stories S06 and S08 are not on the branch at authoring. – Workaround: build on the names their FIS fix. If execution renamed one, follow the delivered name and note it in Implementation Observations.
- **Constraint**: The canon `.card-metric` centres its content, and `metricCardTemplate` requires a semantic colour, but the wireframe's cards carry none and hold five lines. The canon `.data-table` has no `tfoot` rule. – Workaround: render the cards as inline `.card.card-metric` markup with no `--{color}` modifier and no `metricCardTemplate` call. Add page-local `app.css` rules for the card's left-aligned layout, the `tfoot` totals band and right-aligned `num` cells, and leave canon untouched.
- **Constraint**: Story S06 restacks its table into labelled blocks at 768px and below with page-local rules keyed on its table. – Workaround: key those rules on one class both tables carry (widen S06's selector rather than copy it), and give every metrics `td` and `tfoot` cell a `data-label`.
- **Constraint**: A new template file renders only once it is listed in `loader.dart#expectedTemplates` and the embedded assets are regenerated (`dart run dev/tools/embed_assets.dart`).
- **Constraint**: The report's times are UTC instants, while the page shows server-local dates. – Workaround: convert to local only for display and for the custom-day bounds, and hand the query instants.
- **Constraint**: Another session may hold uncommitted edits to `CHANGELOG.md`, `version.dart` and the pubspecs. – Workaround: touch only this story's own `CHANGELOG.md` hunk, and commit by path.
- **Constraint**: PostgreSQL live suites are tagged `integration` and run only through `bash dev/tools/postgres_contract.sh`. A live file not listed there never runs.


## Implementation Plan

### Implementation Tasks

- **TI01** Request parsing turns `range`, `from`, `to`, `project`, `kind` and `page` into a `RunMetricsFilter`, the pressed range, the prefilled dates and the page number, with the defaults, fallbacks and refusals of § Architecture Decision.
  - **Verify**: `packages/dartclaw_runtime/test/runs/run_metrics_view_test.dart` (new), parsing group – with `now` fixed at 2026-11-20 12:00 local, each request of scenario S05 yields its bounds, project and kind. Each request of scenario S06 yields a refusal naming From. A custom range keeps 2026-11-14 23:59:59 local inside it. `page=0` and `page=x` read as page 1
  - **SATISFIES**: S05, S06

- **TI02** `runMetricsView` turns a report into card figures, row cells, totals cells and a pager per § Architecture Decision. `formatCompactCount` in `templates/helpers.dart` replaces the private compact formatters in `tasks.dart` and `session_info.dart`.
  - **Verify**: `packages/dartclaw_runtime/test/runs/run_metrics_view_test.dart`, view group – the five-row report gives every figure, reason and excluded line of scenarios S02 and S03. Scenario S04's report gives "not reported" everywhere. The 60-row report of scenario S07 gives pages 1 and 3 and the clamp, with the same totals on each. `packages/dartclaw_runtime/test/templates/helpers_test.dart` – `formatCompactCount` gives `999`, `1.5K` and `2.4M`. `cmd: dart test --reporter=failures-only packages/dartclaw_runtime/test/templates/ packages/dartclaw_runtime/test/web/` – the task and session-info renderings pass unchanged. `` cmd: test -z "$(git grep -n -E 'String _format(Tokens|Number)\(' -- packages/dartclaw_runtime/lib/src/templates/tasks.dart packages/dartclaw_runtime/lib/src/templates/session_info.dart)" `` – both private copies are gone
  - **SATISFIES**: S02, S03, S04, S07, SC03

- **TI03** `RunMetricsPage` renders `/runs/metrics` through the `run_metrics` template, inside `.content-inner--wide`. The `runsHead` fragment is shared with `RunsPage`. Below it sit the filter form (range chips as `button.chip[aria-pressed]` that wrap, the From and To date inputs shown for Custom, the project and kind `select.form-select`, and the count line in a polite live region), then the three cards in `.metrics-grid.metrics-grid-3`, the `.data-table` with its totals `tfoot`, the `.pager`, the footnote, the `.empty-state`, and the warning banner with 400 for a refused range. Labels and definitions come from `runMetricDefinitions`. An `HX-Request` (`wantsFragment`) gets the `#run-metrics-content` fragment.
  - Pattern: `web/pages/kg_timeline_page.dart#KgTimelinePage` (sub-page, `navItems(activePage:)`, 400 banner); story S06's `runs.html` (chips, pager, header actions). Copy comes from `docs/wireframes/run-metrics.html`, and the CSS goes in `app.css` per § Constraints & Gotchas. Depends on TI01, TI02.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/run_metrics_page_test.dart` (new), over a stub `RunMetricsQuery` that returns a fixed report and records each filter and call. The rendered HTML carries scenario S02's card texts and four definitions (each equal to its `runMetricDefinitions` entry), scenario S03's cells, links and totals row, and scenario S04's absence of "$0.00". It carries scenario S05's pressed chips, selects and count line, scenario S06's 400 and banner with zero query calls, scenario S07's pager and parameter-preserving links, and scenario S08's empty state with no cards or table. It carries scenario S09's shared head with `aria-current` on Metrics and the fragment response. Every `td` carries `data-label`. Each request makes one query call and at most one `getAll` call
  - **SATISFIES**: S02, S03, S04, S05, S06, S07, S08, S09, SC01, SC02

- **TI04** `registerSystemDashboardPages` registers `RunMetricsPage`, and tells `RunsPage` to render the tab bar, exactly when `RunsPage` is registered and the `RunMetricsQuery` it receives is non-null. `registerServerSystemPages` passes `ServerTaskDeps.runMetrics`, and the registry call in `web/web_routes.dart` passes none.
  - Keep the new parameter and the registration each in its own block (merge rule). Put no wiring in `service_wiring.dart` or `harness_wiring.dart`.
  - **Verify**: `packages/dartclaw_runtime/test/web/system_pages_test.dart` – with tasks shown and a query, `/runs/metrics` is registered and `/runs` renders the tab bar. With tasks shown and no query, `/runs/metrics` is absent and `/runs` has no tab bar. With neither tasks nor workflows shown, both are absent. The existing order assertions include Metrics as a navigation-excluded page
  - **SATISFIES**: S09

- **TI05** The walking skeleton runs against PostgreSQL in the contract gate. It composes `DartclawRuntime` on a prepared PostgreSQL backend with a fake harness, writes scenario S01's records through the real repositories and the KV service, and drives `/runs`, `/runs/metrics` and `/runs/metrics?range=7` through `server.handler`.
  - Pattern: story S06's `test/integration/runs_list_postgres_live_test.dart` and story S08's `run_metrics_postgres_live_test.dart` record setup. Place the file at `packages/dartclaw_runtime/test/integration/run_metrics_page_postgres_live_test.dart` and add it to the plain lane's runtime list in `dev/tools/postgres_contract.sh`. Depends on TI04.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the file runs with a positive test count and asserts every clause of scenario S01, including the tab link, the row order, the absent child row, the totals and the two hrefs
  - **SATISFIES**: S01

- **TI06** The documents in the impact ledger describe the metrics tab. `web-ui-and-api.md` § Features covers the Metrics tab, its filters, the n/a and "not reported" readings and the child-task rollup, and points to `dartclaw metrics` for the same figures. System architecture § Web UI names `RunMetricsPage` over `RunMetricsQuery`. DESIGN.md's wide-tier list names run metrics. The 0.29.0 CHANGELOG section gains an entry.
  - **Verify**: `` cmd: git grep -q -i 'metrics tab' -- docs/guide/web-ui-and-api.md && git grep -q 'RunMetricsPage' -- dev/architecture/system-architecture.md && git grep -q -i 'run metrics' -- dev/design-system/DESIGN.md && git grep -q -i 'metrics tab' -- CHANGELOG.md `` – each document carries its part
  - **SATISFIES**: SC04

- **TI07** The definition-text check of story S08 still holds with the page in place.
  - **Verify**: `` cmd: test -z "$(git grep -n -l 'cache reads excluded' -- packages apps ':!packages/dartclaw_runtime/lib/src/observability/run_metrics.dart' ':!*test*')" `` – no page, template or CSS file carries definition text
  - **SATISFIES**: SC01

- **TI08** The package size targets and the per-file limit are re-measured on the finished tree.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_runtime` within target; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC05


## Final Validation Checklist

- On the `visual` profile, `/runs/metrics` at 375×667 and 1280×800 shows no horizontal page scroll. At 375 the cards stack, the chips wrap, every control is at least 44px tall, and the rows and the totals row restack into labelled blocks with long totals wrapping. This is a smoke look; the captures checked against the wireframe stay story S13's.


DECIDED: The Metrics tab is its own route, `/runs/metrics`, a navigation-excluded sub-page as the page inventory proposes and as `/knowledge/timeline` precedes. – A tab state on `/runs?view=metrics` would change only the route and the registration.
DECIDED: Custom dates are whole days in the server's local zone, inclusive, and presets end at now. – An operator in another zone than the server would need a browser-zone parameter, changing TI01 only.
DECIDED: Unrecognised `range`, `project` and `kind` values render as the defaults, as story S06 treats `?status=bogus`, while an unparsable or reversed custom range is refused with 400, as `KgTimelinePage` refuses a bad as-of. – An owner preference for a silent fallback on dates too would drop scenario S06.
DECIDED: The page shows tokens as in / out / cache, with cache being cache-read plus cache-write, as the wireframe draws. The card's value is the sum of all four. – A need to see the read/write split would add a column or a title attribute.
DECIDED: The Tokens card carries a per-run figure beside the wireframe's in/out/cache breakdown, because the story scope gives every card its per-run figure. – Recorded as a wireframe deviation for story S14. An owner rule following the wireframe would drop one line.
DECIDED: n/a reasons are derived on the page from the row's kind and status, because story S08's report carries no reason field. The card's excluded line groups those reasons, a reading of the wireframe's "4 runs excluded: 2 not accepted yet, 2 scheduled". – A reason field added to the report would replace the derivation, keeping the texts.
DECIDED: Per-run figures for interventions and tokens are computed on the page as sum ÷ counted, and time uses the report's mean, following FR2's "each mean dividing by the rows counted for that metric". – A report carrying those means would replace the arithmetic.
DECIDED: The page and its tab exist only where `ServerTaskDeps.runMetrics` is set (hosted PostgreSQL), following story S08's mounting rule. – A standalone metrics need would add a file-store path, which FR1 excludes.
DECIDED: Pages hold 25 rows as on the List tab, and the pager renders only past one page. – An owner-chosen page size changes one default.
DECIDED: Token counts use the existing one-decimal K/M shape ("210.0K"), hoisted into one shared formatter, rather than the wireframe's "210k". – An owner preference for the wireframe's shape changes `formatCompactCount` for all three callers, and recording it as a deviation is otherwise enough.
DECIDED: The empty state's "Last 90 days" action links to `/runs/metrics?range=90` and so also clears project and kind, matching its copy "Widen the range or clear the project and kind filters." – Owner copy for this state changes TI03 only.
DECIDED: The metrics page does not refresh live, because the scope names no event and a re-derivation per task status change would repeat a whole-range query. – An owner need for live figures would give the root a refresh like story S06's.
DECIDED: The page-render p95 at 1,000 runs is left to story S13, whose scope names it. Story S08 proves the query's p95. – Story S13 dropping that proof would move a timed render into TI05.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before story S01 runs, and this story writes its entry into that section (TI06). If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.
DECIDED: Code was read at `276a4583c` on `feat/0.28.2`, and stories S06 and S08 are assumed delivered with the names their FIS fix (`RunsPage`, `runs.html`, `formatRunDuration`, `RunMetricsQuery`, `RunMetricsFilter`, `RunMetricsKind`, `RunMetricsReport`, `runMetricDefinitions`, `ServerTaskDeps.runMetrics`). – A name changed in their execution renames the reference here, and the executor re-reads each cited symbol on the 0.29 branch.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **One "waiting on you" authority and the Runs page seams**: S06 shipped `runStatusBucket` (`packages/dartclaw_runtime/lib/src/runs/run_status_bucket.dart`) as the only decision of a record's status group and "waiting on you", `RunsListQuery.waitingCount()` for a count, and `RunsPage` with `navGroup` `work` (rendering under Extensions until the Work group exists). Rationale: these seams became concrete in S06's execution. Interpretation: reuse them; never re-derive the waiting rule or a second count. Traced from: S06. Date: 2026-11-26.
- **Reuse the duration formatter and the Runs content slot**: S06's `formatRunDuration` formats run durations (adds a days tier, `3d 4h`; a negative span shows `0s`). The Runs page's swappable content is `#runs-content` in `templates/runs.html`. Rationale: these were fixed in S06's execution. Interpretation: format durations with `formatRunDuration`; put the Metrics tab inside `#runs-content`. Traced from: S06. Date: 2026-11-26.
- **Reuse S08's report and definitions**: S08 exposes the report through `ServerTaskDeps.runMetrics` (`RunMetricsQuery`) returning an unpaged `RunMetricsReport`; `runMetricDefinitions` (`run_metrics.dart`) is the one home of each metric's definition (the duration label is "Start → accepted"); the USD total reads `reported` $0.00 when no row has tokens. Rationale: the report shape was fixed in S08's execution. Interpretation: page the report in the view, take labels and definitions from `runMetricDefinitions`, and show the USD state the report gives. Traced from: S08. Date: 2026-11-26.
- **Keep the Work group's marking on the metrics page**: S07's Work group marks Runs on `/runs` and Waiting on you on `/runs?status=waiting` (`workNavFragment` in `templates/sidebar.dart`; a filter-chip request returns the group out of band); the browser's path-based marking stands down when the server has marked an entry. Rationale: S07 built the marking after this FIS was written. Interpretation: `/runs/metrics` marks Runs through the same server-side marking; add no client-side marking. Traced from: S07. Date: 2026-11-26.

## Implementation Observations

#### DRIFT
- spec-stale: TI02 and SC03 name a private compact formatter in `templates/tasks.dart`; S07 had already removed it, so only `session_info.dart`'s `_formatNumber` moved onto `formatCompactCount`. The TI02 grep holds either way | Stale targets: this FIS TI02, SC03 | –
- ambiguous-intent: TI03 says an `HX-Request` (`wantsFragment`) gets the `#run-metrics-content` fragment. The page answers the fragment only when the request also targets `#run-metrics-content` (`wantsFragmentFor`, hoisted from `RunsPage`'s private check into `web/web_utils.dart`), because a sidebar navigation is an `HX-Request` too and selects from the full page; scenario S09's fragment request is proved with that target | Stale targets: this FIS TI03 | –
- ambiguous-intent: the Discovered Requirement "put the Metrics tab inside `#runs-content`" is read as: the shared `runsHead` (header actions plus tab bar) renders inside `#runs-content` on `/runs` and inside `#run-metrics-content` on `/runs/metrics`; the metrics page keeps its own root, as § What We're NOT Doing requires | Stale targets: – | –

#### Assumptions
- ASSUMPTION: the layout inherits `swap:none` for 4xx, so a refused custom range submitted through HTMX would show nothing; the filter form carries `hx-status:400:inherited="swap:outerHTML"` so the 400 banner swaps in (checked in the browser) – an owner rule that refusals stay 200 fragments (HTMX guideline) would drop the 400 and the override.
- ASSUMPTION: a select change carries no pressed submit button, so each select sends the current range through `hx-vals` plus `hx-include="closest form"`; without JavaScript only the chips and Apply submit – a need for no-JS select changes would add a submit button.
- ASSUMPTION: the implicit `_local` project is no project, as the runs list reads it: it is left out of the project select, an unknown or `_local` `project` reads as all, and a `_local` row shows the absent dash – an owner wanting `_local` filterable would list it.
- ASSUMPTION: a metric that counted no run reads `n/a` on its card with no per-run figure, and the totals' USD reads `n/a` when no row has tokens (the report's `reported` $0.00 then prices nothing) – keeps "never a made-up zero"; a report carrying its own empty state would replace it.
- ASSUMPTION: a card that left no run out shows no excluded line (as the wireframe draws only lines that name runs), and a totals cell with nothing excluded drops the "(0 excluded)" suffix – owner copy wanting "0 excluded" changes `_excluded` in `run_metrics_view.dart`.
- ASSUMPTION: an unparsable To (with a valid From) is refused naming To – scenario S06 covers only From.
- ASSUMPTION: the Tokens card labels its second definition "Estimated USD:" so the two definitions read apart – dropping the label changes one template line.

#### Wireframe deviations (for S14's `deviations.md`)
- Custom From and To are `input type="date"` controls, not text inputs, so the browser offers a picker and sends `YYYY-MM-DD`.
- The empty state's "Last 90 days" action is `.btn-primary` (DESIGN.md § Empty and absent states: one primary action), not ghost.
- Card definitions are `runMetricDefinitions`' texts (per the FIS), and the USD definition carries an "Estimated USD:" label.
- The selects share one toolbar row with the chips and the count line at 1280px; at 768px and below the count line takes its own line and the selects split a row.
- At 1280px a long count line ("11 runs · 28 Aug – 26 Nov 2026") wraps below the toolbar, moving the cards about 26px against the shorter 7- and 30-day lines (visual review P3, left as is).
- Already decided in this FIS: the Tokens card's per-run figure, and the "210.0K" token shape.

#### Deferred to plan-final verification
- TI05 `cmd: bash dev/tools/postgres_contract.sh` (assertion: the new live file runs in the plain lane with a positive count). Ran here instead, on the finished change: the new file plus `runs_list_postgres_live_test.dart` against a disposable container of the lane's pinned `postgres:14` image with `DARTCLAW_TEST_SEARCH_BACKEND=lexical dart test --run-skipped -t integration --concurrency=1` (exit 0, `+2: All tests passed!`); the whole contract lane is left to the plan's final run.

#### Review and visual validation
- Reviewed: a fresh `andthen:review --quick --fix --auto` reviewer found no defects and applied no fixes; two Notes: (1) the 400 refusal plus the form's `hx-status:400:inherited` override is a second 4xx policy beside the HTMX guideline's "render validation errors as a 200 fragment" (recorded above as an ASSUMPTION; owner decision between scenario S06's 400 and the guideline), and (2) `dev/guidelines/HTMX-GUIDELINES.md` § DartClaw names only `wantsFragment` – `wantsFragmentFor` is now named in `dev/architecture/system-architecture.md` § Web UI, and the guideline line is NOTICED BUT NOT TOUCHING below. A fresh `andthen:visual-validation` reviewer passed every screen and state at 1280×800 and 375×667 (no horizontal scroll, stacked cards, wrapping chips, 44px controls, restacked rows and totals, no console errors) with three P3s: absent cells not muted (fixed: `.runs-table td.value-absent` takes `--fg-sub0`, since canon's `.data-table td` colour out-specifies `.value-absent`; also mutes the List tab's absent cells), "0 excluded" shown (fixed: the line is omitted), and the count line's wrap at 1280 (left, recorded under Wireframe deviations). Both fixes re-validated on a restarted server.
- Routing: Note – NOTICED BUT NOT TOUCHING: `dev/guidelines/HTMX-GUIDELINES.md:76` (§ DartClaw › Shell) should name `wantsFragmentFor` for a page whose controls swap a narrower root than `#main-content`; outside this story's files, left to avoid a merge with S11/S12.
- Routing: Note – NOTICED BUT NOT TOUCHING: `packages/dartclaw_runtime/lib/src/api/task_sse_routes.dart:262` formats a token-update count as `N.NK tokens` with no M tier, a third compact-count shape beside `formatCompactCount`; moving it onto the shared formatter changes its output at 1M+, so it is not a behaviour-preserving tidy.

#### Plan review remediation (2026-11-26)
- The report's USD total is now `not_reported` when no row is priced (`0.29-andthen-mixed-review-claude-2026-11-26.md` Finding 6); `_usdTotal`'s `tokens.counted == 0` check stays only to word that case n/a like the other totals. `HTMX-GUIDELINES.md` § DartClaw › Shell now names `wantsFragmentFor` (Finding 12).
