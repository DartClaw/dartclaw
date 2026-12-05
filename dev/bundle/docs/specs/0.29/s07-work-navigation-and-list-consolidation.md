# S07: Work Navigation and List Consolidation

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S07

## Feature Overview and Goal

**Intent**: Tasks and Workflows sit 6th and 8th in a collapsed System menu, and the rail spreads "what is running" over live sections, two badges and three list pages. This story puts the work one click from any page and leaves the runs list (story S06) as the one place that shows it, with one count as the rail's signal for work.

**Expected Outcomes**:

- [OC01] Every page's rail opens on an expanded Work group above the project scope: Runs, Workflows, Waiting on you, and any page later registered in that group. Tasks and Workflows leave the System menu, and each entry follows the existing visibility rules, on desktop and in the mobile drawer.
- [OC02] Waiting on you counts the tasks in review (workflow child tasks included) plus the runs awaiting approval. The count stays current while a page is open, and the entry opens the runs list filtered to waiting.
- [OC03] The views the runs list replaces are gone: the Tasks list page, the Workflows page's run list, the New Task dialog's workflow tab, the rail's live Running and Workflows sections and their two badges. The New Task dialog, task detail, run detail and the workflow launch forms still work.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from this repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout, and its Proof and Verify targets are public-root-relative (`packages/...`, `dev/...`), run from that checkout. Paths starting `docs/` are in this repo and arrive in the exported bundle under `dev/bundle/docs/`.

- `docs/specs/0.29/prd.md#fr5-work-first-navigation` – the six criteria. The Improvements entry and its empty inbox belong to story S12.
- `docs/specs/0.29/prd.md#fr6-one-runs-list` – the second criterion only (Tasks redirect, Workflows run list, New Task workflow tab). The rest is stories S04–S06.
- `docs/specs/0.29/prd.md#decisions-log` – planning rows: the runs list replaces the Tasks list page and the Workflows run list; Work entries follow existing visibility flags; waiting on you always includes child tasks; Timeline stays in System; the wireframe decisions (Work in the fixed rail, "N chats waiting on you", landing page unchanged).
- `docs/wireframes/work-navigation.html` – states via `#state=<name>`. The rail is rendered by `docs/wireframes/factory-work.js#railHtml`; that script and `docs/wireframes/factory-work.css` are exported with the bundle beside the wireframe, so it renders styled in the public checkout. The wireframe is low-fi grayscale: it fixes structure, entry order, the "Entries" table (opens, marked current when, shown when), what is removed, and its design-notes mapping to design-system components.
- `docs/wireframes/factory-work-validation.md` § Remediation – FW-01 (System entries reachable in the open mobile drawer) and FW-06 (44px drawer controls), as the wireframe resolved them.
- `../dartclaw-public/dev/design-system/DESIGN.md` – visual style: § Typography (sidebar rail), § Mobile sidebar contract, § Icons vocabulary. Grayscale in the wireframe is never a style instruction.
- `docs/specs/0.29/s06-runs-list.md` § Architecture Decision "Names later stories build on": `/runs`, `?status=waiting`, `RunsPage` (`navGroup` `work`, content root `#runs-content`), `runStatusBucket`, and `RunsListQuery.waitingCount()`. Its § What We're NOT Doing hands this story the FR6 criterion above and the two frames it keeps (§ Constraints & Gotchas).
- `docs/specs/0.29/preflight/review-schema-nav-seed.md#3-navigation-and-pages-fr5-fr6` – how pages register, how the badges are fed, and how the list pages load. Its line numbers are at `7f3b80fba`, so read it by symbol.
- `docs/specs/0.29/plan.json` – `sharedDecisions` "Waiting on you and the status buckets" and "Impact ledger, merge rules and checkout".


## Acceptance Scenarios

- **S01 [OC01] The rail opens on the Work group, and System no longer holds work pages**
  - **Given** a server with tasks enabled and the workflow service present, holding a standalone task in review, a workflow child task in review, an `implement-story` run awaiting approval, a running task and a running run
  - **When** `/health-dashboard` and a chat page `/sessions/<id>` render
  - **Then** each rail shows the group "Work" between the Search row and the project scope, always expanded. It holds Runs, Workflows and "Waiting on you" with the count 3, in that order
  - **And** the System menu lists the System pages the server registers, without Tasks or Workflows, and no System entry carries a count
  - **And** the rail has no Running section and no Workflows live section

- **S02 [OC02] Waiting on you counts what waits, opens the filtered list, and stays at zero**
  - **Given** the records of scenario S01
  - **When** the rail renders, and again after the standalone task is accepted, the child task is accepted and the run is approved
  - **Then** the entry links to `/runs?status=waiting` and first reads 3. After the three resolutions it is still shown, with no count. The two running records never count

- **S03 [OC01] Entries follow the visibility rules**
  - **Given** three servers. In the first, tasks are hidden (no configured task entry point) and the workflow service is present. In the second, tasks are shown and there is no workflow service. In the third, tasks are hidden and there is no workflow service
  - **When** a page renders on each
  - **Then** the first rail's Work group holds Runs, Workflows and Waiting on you. The second holds Runs and Waiting on you. The third has no Work group, and its System menu still renders

- **S04 [OC01] A page registered in the Work group appears with no sidebar change**
  - **Given** the built-in pages, then a page titled "Improvements" at `/improvements` with `navGroup` `work`, registered after them, and a host page with `navGroup` `reports`
  - **When** a page renders
  - **Then** "Improvements" is the last Work entry, after Waiting on you, and "reports" still renders under Extensions

- **S05 [OC01] The current page is marked once, in the right place**
  - **When** `/runs`, `/runs?status=failed`, `/runs?status=waiting`, `/workflows`, `/health-dashboard`, `/tasks/<id>` and `/workflows/<runId>` render
  - **Then** Runs is current on `/runs`, on `/runs?status=failed`, and on both detail pages. Waiting on you is current on `/runs?status=waiting`, and Runs is then not. Workflows is current on `/workflows`. On `/health-dashboard` no Work entry is current, and the System trigger reads "System · Health"
  - **And** on the open runs page, pressing the Waiting on you chip moves the marking to Waiting on you, and pressing All moves it back, with no full page load
  - **And** both detail pages show a "Back to Runs" control that links to `/runs`

- **S06 [OC02] [runtime] An open page's count follows task and run status changes**
  - **Given** a page open with one task in review, connected to the task stream
  - **When** a second task enters review, then a run enters awaiting approval, then that run is approved
  - **Then** the rail's count reads 2, then 3, then 2, with no reload
  - **And** each frame announcing the run's status change still carries the run's id, so an open runs page refreshes on it as story S06's scenario S09 requires

- **S07 [OC03] The Tasks list page redirects to the runs list, and what stays keeps working**
  - **Given** a server with tasks shown and a task in review
  - **When** the operator opens `/tasks`, and `/tasks?status=review&include=workflow`
  - **Then** both answer 302 with `Location: /runs`
  - **And** `/tasks/new` still returns the New Task dialog, and `/tasks/<id>` still renders the task's detail page
  - **And** accepting the task from its detail page lands the operator on `/runs`

- **S08 [OC03] The Workflows page keeps definitions and launch, and loses its run list**
  - **Given** two loaded definitions and three workflow runs
  - **When** `/workflows` and `/workflows?status=failed&definition=implement-story` render
  - **Then** both show the two definition cards, each with its Run launch form. Neither shows a run card, the status tabs or the workflow filter
  - **And** launching `implement-story` from its form still opens the new run's detail page
  - **And** with no definitions loaded, the page shows "No workflows available"

- **S09 [OC03] The New Task dialog is one form**
  - **Given** loaded workflow definitions
  - **When** the operator opens New task from the runs page
  - **Then** the dialog "New Task" holds the single-task form with Cancel and Create Task. It has no tab list and no Workflow tab
  - **And** creating a task still opens its detail page

- **S10 [OC01] The conversations' attention button names chats**
  - **Given** two conversations waiting on the operator, then one, then none
  - **When** the rail's conversation inbox loads
  - **Then** the button reads "2 chats waiting on you", then "1 chat waiting on you", and is hidden at none

- **S11 [OC01] [runtime] The Work group holds its place on desktop and in the mobile drawer**
  - **Given** the `visual` profile with more chats than the rail can show
  - **When** the rail is viewed at 1280×800, and at 375×667 with the drawer open and then with System open
  - **Then** at 1280×800 the Work group stays in view while the chat list scrolls
  - **And** at 375×667 Work is the first group under Search. Every Work and System entry is at least 44px tall, and every Work entry and every System entry can be reached, scrolling the drawer if needed. The page has no horizontal overflow

- **S12 [OC03] Task detail answers wherever the task service exists, tasks hidden included**
  - **Given** a server with the task service and the workflow service but tasks hidden (no configured task entry point, as in a default workflow install with container isolation off), holding a workflow child task; and a server with no task service
  - **When** the operator opens `/tasks/<childId>` and `/tasks` on each
  - **Then** on the first, task detail renders, `/tasks` answers 302 to `/runs`, and the rail has no Tasks entry. On the second, neither route is registered


## Structural Criteria

- **SC01** Nothing in `dartclaw_runtime` still renders, styles, feeds or tests the removed views: the live Running and Workflows rail sections, the two badge hooks, `sidebar_sections.js`, the sidebar live-state builders and their record types, the Tasks list template and its execution overview, the Execution Capacity panel and the task stream's `execution_capacity` frame that only it consumed, the New Task dialog tabs, and the Workflows page run list and filters.
- **SC02** The rail count, the task stream's `waitingCount` and the runs page's waiting chip come from `RunsListQuery.waitingCount()` alone. The sidebar and stream code classify no status themselves.
- **SC03** The architecture, design-system and user documents named in the impact ledger describe the Work group, the redirect and the new stream payload, and nothing still describes what was removed.
- **SC04** `dart run dev/tools/arch_check.dart` and the per-file limit pass on the finished tree.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/templates/` – `sidebar.dart`, `sidebar.html`, `tasks.dart`, `tasks.html`, `task_detail.dart`, `workflow_list.dart`, `workflow_list.html`, `workflow_detail.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/web/` – `dashboard_page.dart` (`navGroup` contract), `system_pages.dart`, `sidebar_data_builder.dart`, `web_routes.dart`, `pages/tasks_page.dart`, `pages/workflows_page.dart`, `pages/runs_page.dart` (current marking), `signal_pairing.dart`, `whatsapp_pairing.dart`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – `server.dart` (sidebar builders, stream mount), `api/task_sse_routes.dart`, `sidebar_live_state.dart` (deleted)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/static/` – `controllers/dc_tasks_controller.js`, `controllers/dc_workflows_controller.js`, `controllers/dc_shell_controller.js`, `controllers/sidebar_sections.js` (deleted), `app.css`, `design-system.css` where the removed rail sections are styled; `lib/src/generated/embedded_assets.g.dart` (regenerated)
- `../dartclaw-public/packages/dartclaw_runtime/test/` – the tests named in the tasks, and every test that builds a `SidebarData` literal
- Documents per the impact ledger

### Impact ledger
- **Schema**: none.
- **Packages**: `dartclaw_runtime` only. Sizes are re-measured by TI11.
- **Service wiring**: the waiting count reaches `SidebarDataBuilder` (in `web_routes.dart` and in `server.dart`'s session routes) and `taskSseRoutes`, each as one new parameter in its own block. No MCP tool, HTTP route or config key is added, and nothing goes in `service_wiring.dart` or `harness_wiring.dart`. `sidebar.dart` and `sidebar.html` are edited here (0.29 owns them).
- **Public API**: `DashboardPage.navGroup` gains the `work` group in its contract. `SidebarData` drops `activeTasks` and `activeWorkflows` and gains `waitingCount`; it is internal. The task stream's payload changes as § Architecture Decision names.
- **Documents**:
  - `dev/architecture/system-architecture.md` § Web UI and its "Current through" marker.
  - `dev/architecture/observability-operations-architecture.md` § 7, its marker, `diagrams/observability-sse-topology.svg` and `diagrams/observability-direct-signals.svg`, for the payload.
  - `dev/architecture/task-execution-architecture.md`, its task-stream message list, its marker and `diagrams/tasks-live-progress.svg`, for the same payload.
  - `dev/architecture/workflow-architecture.md`, its `stepStatusFromTask` consumer list.
  - `dev/design-system/DESIGN.md`: § Mobile sidebar contract (the Work group, and the "System · Workflows" example), § Page title (the "Back to Tasks" example), § Layout primitives (the wide-tier list names the Tasks list) and § Icons vocabulary (Tasks nav context). `dev/design-system/showcase.html` renders the same "Back to Tasks" example.
  - The user guide's `web-ui-and-api.md`, `tasks.md` and `workflows.md`, for every statement this story makes false.
  - `CHANGELOG.md`, 0.29.0 section only.
  - The plan's Impact sentence omits the observability, task-execution and workflow architecture docs, their three figures and the showcase, which the payload change and the back-link change make stale.
  - Wireframe deviations go to Implementation Observations, for story S14 to record in `docs/wireframes/deviations.md`.

### What We're NOT Doing
- The Improvements page and its entry – story S12 registers it into the Work group (scenario S04 proves the seam).
- The runs list's rows, filters, paging and refresh, and the Metrics tab – stories S06 and S09. This story touches `RunsPage` only for scenario S05's marking.
- The screen captures against the wireframes and the UI smoke test on `visual` – story S13. The milestone's full user-guide narrative and the glossary – story S14.
- A new landing page – the Decisions Log keeps `/` on the chat.
- A Metrics rail entry – Metrics is a tab of Runs (wireframe decision).
- A count on Improvements, or a pulsing dot on Waiting on you – the wireframe keeps one attention signal for work.
- Moving the Tasks list's Execution Capacity panel to another page – see the first `DECIDED:` line.
- Mapping old `/tasks?status=…` queries onto `/runs` filters – no in-app link uses them after this story.
- A Timeline entry – Timeline has no menu entry today and gains none.
- Removing `RunnerObserver.capacityChanges`. Once the `execution_capacity` frame is gone it has no reader in `lib`, but two tests still observe the coordinator through it and queue states (Parallel Threads) may read it again. NOTICED BUT NOT TOUCHING: it is left in place.

## Architecture Decision

**Approach**: `work` becomes a third nav group. The rail renders it from `PageRegistry.navItems` in its fixed region, in registration order. Waiting on you is one derived entry (`/runs?status=waiting`), shown whenever the Runs entry is and placed after the Runs and Workflows entries. Its count is `RunsListQuery.waitingCount()`: it is server-rendered through `SidebarData.waitingCount` and pushed as `waitingCount` on the task stream's existing frames. `TasksPage` is registered whenever the task service exists, for its declared routes, is excluded from navigation, and answers `/tasks` with a redirect. Everything the Work group and the runs list replace is deleted, not hidden.
**Why this over the floor**: The floor is the Extensions region, where story S06's Runs entry already renders. FR5 rules it out, because it requires a Work group "expanded, in the fixed part of the rail above the project scope and Chats", while Extensions sits in the footer. A registry concept for nav-only links is not worth adding for one derived entry.

**Names this story fixes**:
- **Group order**: registration order. `registerSystemDashboardPages` registers Runs before Workflows, so Work reads Runs, Workflows, Waiting on you, then any later `work` page.
- **Task page registration**: `registerSystemDashboardPages` gains a `hasTaskService` flag and registers `TasksPage` when it is true. Both callers (`web_routes.dart` and `server_deps.dart#registerServerSystemPages`) set it from the task service's presence, as they set `showWorkflows` from the workflow service's. `showTasks` no longer gates `TasksPage`; it keys only the runs page's New task action (story S06).
- **Icons**: Runs `tasks`, Workflows `workflows`, Waiting on you `clock`.
- **Rail data**: `SidebarData.waitingCount` (`int`; `0` hides the count).
- **Stream payload**: every `connected`, `task_status_changed` and run-status `workflow_sidebar_update` frame, and `GET /api/tasks/sidebar-state`, carry `waitingCount`. `reviewCount`, `activeTasks` and `activeWorkflows` go. So do the step-completed `workflow_sidebar_update` frame, the run frame's `notification` field and the `execution_capacity` frame. The run frame keeps `runId` and `newStatus`.


## Constraints & Gotchas

- **Constraint**: Story S06's live refresh keys on the `task_status_changed` frame and on a `workflow_sidebar_update` frame carrying `runId`. – Workaround: keep both frame names and `runId` through TI08 and TI09, although the name `workflow_sidebar_update` no longer describes a sidebar.
- **Constraint**: `SidebarData` is a record built as a literal in about 25 test files and in `server.dart`, `signal_pairing.dart` and `whatsapp_pairing.dart`. – Workaround: change its shape once in TI01 and migrate every literal in the same task; the analyzer finds them all.
- **Constraint**: Adding or deleting a template or static file changes the embedded assets only after `dart run dev/tools/embed_assets.dart`. Until then the analyzer and the page tests see the old asset set.
- **Constraint**: Template comments ship in the rendered page. Tests elsewhere assert over whole pages, the sidebar included (LEARNINGS). – Workaround: keep any rationale for the `sidebar.html` edits in `sidebar.dart`.
- **Constraint**: Another session may hold uncommitted edits in the checkout. – Workaround: touch only this story's own hunks, and commit by path.


## Implementation Plan

### Implementation Tasks

- **TI01** The rail's data carries the waiting count and no live sections. `SidebarData` has `waitingCount` and no `activeTasks` or `activeWorkflows`. `SidebarDataBuilder` fills the count from a `RunsListQuery` over its task and workflow services wherever the server builds the rail with them: `web_routes.dart` and `server.dart`'s session routes. The minimal builders (pairing pages, 404) give `0`. `sidebar_live_state.dart` is deleted, and every `SidebarData` literal is migrated.
  - **Verify**: `packages/dartclaw_runtime/test/web/sidebar_data_builder_test.dart` – over scenario S01's records the built data reads `waitingCount` 3, and after the three resolutions of scenario S02 it reads 0; a builder with no task or workflow service reads 0; `packages/dartclaw_runtime/test/api/session_routes_test.dart` – a chat page rendered through the session routes, over scenario S01's records, shows the count 3 in its rail, which proves the session-route builder is wired; `cmd: dart analyze packages/dartclaw_runtime` – no errors and no warnings
  - **SATISFIES**: S01, S02, SC02

- **TI02** `sidebar.dart` and `sidebar.html` render the Work group as § Architecture Decision orders it: the `.sidebar-section-label` "Work", `.sidebar-nav-item` entries with their icons and the accent notch on the current entry, and the count in a `.nav-badge` that is hidden at 0. It sits between the Search row and the project scope, outside the scrolling list, and renders nothing when no `work` item exists. The System menu holds only `system` items, and Extensions only items of other groups. The live Running and Workflows sections, the `tasks-badge` and `workflows-badge` hooks and the "Chats" label's dependence on them are gone. The chats attention button carries its new wording (TI09 writes the count).
  - Copy and structure come from `docs/wireframes/work-navigation.html`. The style comes from DESIGN.md § Typography (sidebar rail) and § Mobile sidebar contract, with the 44px rail targets at 768px and below.
  - **Verify**: `packages/dartclaw_runtime/test/templates/sidebar_work_group_test.dart` (new) – over nav items and data built for scenarios S01–S04, the rendered rail has the Work `nav` before the scope row, with the entries, order, hrefs and count of S01 and S02, and no badge at 0. Its System panel has no Tasks or Workflows. There is no `#sidebar-running`, no `#sidebar-workflows` and no badge on a System entry. Each flag set of S03 yields its entries, and S04's `work` page follows Waiting on you while `reports` renders under Extensions; `inspect: packages/dartclaw_runtime/lib/src/templates/sidebar.html` – scenario S11 closes on the visual validation run at 1280×800 and 375×667 on `visual`, following `dev/guidelines/VISUAL-VALIDATION-WORKFLOW.md`, with the drawer open and then with System open
  - **SATISFIES**: S01, S02, S03, S04, S11
  - Depends on TI01.

- **TI03** Pages land in their groups. `WorkflowsPage` declares `navGroup` `work`, and `registerSystemDashboardPages` registers Runs before Workflows. `TasksPage` implements `DashboardNavigationExclusion` and is registered by § Architecture Decision "Task page registration". `DashboardPage.navGroup`'s dartdoc states the three groups: `system` renders in the System menu, `work` in the Work group, and any other under Extensions.
  - Pattern: `packages/dartclaw_runtime/lib/src/web/pages/kg_timeline_page.dart#KgTimelinePage` (navigation exclusion).
  - **Verify**: `packages/dartclaw_runtime/test/web/system_pages_test.dart` – the existing order assertions are updated. Nav items read Runs then Workflows in `work`, with no Tasks entry, under the flag sets of scenario S03. `TasksPage` is registered with the task service present and `showTasks` true or false, and is absent without the task service, as scenario S12 states
  - **SATISFIES**: S01, S03, S04, S12

- **TI04** The Tasks list page is gone. `GET /tasks`, with any query, answers 302 to `/runs`. A successful review or cancel action answers with `HX-Location: /runs`. Task detail's back control reads "Back to Runs" and links to `/runs`. The list's template fragment, its Dart builders (the status groups, the execution overview and the review-count plumbing) and the CSS rules only they used are deleted. `/tasks/new`, `/tasks/create`, `/tasks/<id>` and its actions are unchanged.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/tasks_page_test.dart` – the list-page cases are replaced by scenario S07's: both URLs answer 302 with `Location: /runs`, `/tasks/new` returns the dialog, `/tasks/<id>` renders, and an accept from detail answers `HX-Location: /runs`. Scenario S12's tasks-hidden server renders `/tasks/<childId>` and redirects `/tasks`; `packages/dartclaw_runtime/test/web/pages/task_detail_test.dart` – the back control reads "Back to Runs" with href `/runs`
  - **SATISFIES**: S05, S07, S12, SC01

- **TI05** The current entry follows the page. `/runs?status=waiting` marks Waiting on you and not Runs, and every other `/runs` rendering marks Runs. The `#runs-content` fragment that a chip, toggle or pager request returns also carries the Work group as an out-of-band swap, so a chip press moves the marking. Task detail and workflow run detail mark Runs. Run detail's back control reads "Back to Runs" with href `/runs`, and its empty-steps action links to `/runs`.
  - Pattern: `packages/dartclaw_runtime/lib/src/web/pages/kg_timeline_page.dart` (a page marking another page's entry through `navItems(activePage:)`). Story S06's live refresh reads only `#runs-content` from the fragment, so the out-of-band element leaves it unchanged.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/runs_page_test.dart` – the full renders of `/runs`, `/runs?status=failed` and `/runs?status=waiting` mark the entries of scenario S05. An `HX-Request` for `?status=waiting` and for no status returns the `#runs-content` fragment plus an out-of-band Work group carrying the same marking and count; `packages/dartclaw_runtime/test/web/pages/workflows_page_test.dart` – run detail marks Runs, its back control reads "Back to Runs" with href `/runs`, and `/workflows` marks Workflows; `packages/dartclaw_runtime/test/web/pages/task_detail_test.dart` – task detail marks Runs
  - **SATISFIES**: S05
  - Depends on TI02, TI03.

- **TI06** The Workflows page renders the definition browser and launch forms only. The run list, status tabs, workflow filter, their empty state and the run loading in `WorkflowsPage`'s management handler are deleted, and query parameters change nothing.
  - **Verify**: `packages/dartclaw_runtime/test/templates/workflow_list_template_test.dart` and `packages/dartclaw_runtime/test/web/pages/workflows_page_test.dart` – scenario S08's two URLs render the same page with two definition cards, each holding a launch form. Neither has `.run-card`, status tabs or `#workflow-definition-filter`, and the empty definitions state reads "No workflows available". An existing `/api/workflows/run-form` case still answers `HX-Location: /workflows/<runId>`
  - **SATISFIES**: S08, SC01

- **TI07** The New Task dialog is the single-task form. It has no tab list, no workflow panel and no second footer. `TasksPage`'s create-dialog handler reads no workflow definitions, the dialog's `workflowDefinitions` input and the then-unused `workflowDefinitionsFragment` are deleted, and so is the controller's dialog-tab code.
  - **Verify**: `packages/dartclaw_runtime/test/templates/tasks_test.dart` – with definitions loaded, the dialog fragment has the title "New Task", the `#new-task-panel` form, Cancel and Create Task, and no `[role=tablist]` or `data-task-tab`; `packages/dartclaw_runtime/test/web/pages/tasks_page_test.dart` – a valid create still answers `HX-Location: /tasks/<id>`; `packages/dartclaw_runtime/test/static/task_dialog_tabs_test.dart` is deleted with the code it covered
  - **SATISFIES**: S09, SC01

- **TI08** The task stream carries the waiting count, as § Architecture Decision names. `taskSseRoutes` takes the count source as one parameter, `GET /api/tasks/sidebar-state` returns `{"waitingCount": n}`, and the route no longer sends `execution_capacity` frames.
  - Pattern: the existing `WorkflowRunStatusChangedEvent` subscription in `task_sse_routes.dart#taskSseRoutes`. Depends on TI01.
  - **Verify**: `packages/dartclaw_runtime/test/api/workflow_sidebar_sse_test.dart` – sociable, over real `TaskService` and `WorkflowService` on in-memory repositories and the `EventBus`, driven through the router's handler. Scenario S06's three changes yield frames with `waitingCount` 2, 3 and 2. Each run-status frame carries `runId` and `newStatus`, no frame carries `reviewCount`, `activeTasks`, `activeWorkflows` or `notification`, and a capacity change on the runner observer sends no frame; `packages/dartclaw_runtime/test/api/task_sse_routes_test.dart` – the `connected` frame and `sidebar-state` read `waitingCount` 3 over scenario S01's records, a workflow child task in review included; the cases asserting the removed fields are replaced
  - **SATISFIES**: S06, SC01, SC02

- **TI09** The browser keeps the count current, and the removed client code is gone. `dc_tasks_controller.js` writes `waitingCount` from every frame that carries it, and from `sidebar-state`, into the Work group's count, hiding it at 0. It keeps refreshing task detail and story S06's runs page. `sidebar_sections.js`, the running-section, badge and `execution_capacity` code in `dc_tasks_controller.js`, and the workflow badge and notification counter in `dc_workflows_controller.js` are deleted. `dc_shell_controller.js` writes "N chats waiting on you", or "1 chat waiting on you" at one.
  - Pattern: `packages/dartclaw_runtime/test/static/task_refresh_controller_test.dart` and `controller_test_support.dart` (Node harness). Run `dart run dev/tools/embed_assets.dart` after the file deletions.
  - **Verify**: `packages/dartclaw_runtime/test/static/work_nav_count_controller_test.dart` (new) – `connected`, `task_status_changed` and `workflow_sidebar_update` frames with `waitingCount` 2, 3 and 0 set the badge to 2, then 3, then hidden. A frame without the field leaves the badge as it was; `packages/dartclaw_runtime/test/static/chats_attention_label_test.dart` (new) – a waiting total of 2, 1 and 0 gives the texts of scenario S10 and a hidden button; `packages/dartclaw_runtime/test/static/workflow_controller_test.dart` – the badge cases are removed and the run-detail stream cases still pass; `packages/dartclaw_runtime/test/static/sidebar_sections_test.dart` is deleted with its module
  - **SATISFIES**: S06, S10, SC01
  - Depends on TI02, TI08.

- **TI10** The documents in the impact ledger describe the change:
  - System architecture § Web UI covers the three nav groups, the Waiting on you entry and its count source, and the `/tasks` redirect, with "Current through" at 0.29.
  - Observability § 7 and the task-execution task-stream list, their markers and their three figures carry the new payload, `observability-direct-signals.svg` only by dropping the `execution_capacity` frame. Each figure is rendered in both themes, following `dev/architecture/diagrams/README.md`.
  - The workflow architecture's `stepStatusFromTask` line drops the sidebar.
  - DESIGN.md's four passages and the showcase's back-control example are corrected, and § Mobile sidebar contract describes the Work group.
  - The guide's rail figure and "Waiting count" bullet name the Work group and "N chats waiting on you". Its `/tasks` lines in `tasks.md` point to the runs list and to `GET /api/runners` and `dartclaw runners` for worker metrics. The `## [0.29.0]` section of `CHANGELOG.md` gains an entry naming the Work group.
  - **Verify**: `` cmd: git grep -q 'navGroup' -- dev/architecture/system-architecture.md && test "$(git grep -l 'Current through\*\*: 0.29' -- dev/architecture/system-architecture.md dev/architecture/observability-operations-architecture.md dev/architecture/task-execution-architecture.md | wc -l)" -eq 3 && test "$(git grep -l 'waitingCount' -- dev/architecture/observability-operations-architecture.md dev/architecture/task-execution-architecture.md dev/architecture/diagrams/observability-sse-topology.svg dev/architecture/diagrams/tasks-live-progress.svg | wc -l)" -eq 4 && test "$(git grep -l 'Work group' -- dev/design-system/DESIGN.md docs/guide/web-ui-and-api.md | wc -l)" -eq 2 && git grep -q -i 'chats waiting on you' -- docs/guide/web-ui-and-api.md && git grep -q -i 'work group' -- CHANGELOG.md && test -z "$(git grep -n -e 'review count, active tasks' -e 'System · Workflows' -e 'Back to Tasks' -e 'Open `/tasks`' -e '`/tasks` shows' -e 'execution_capacity' -- dev/architecture dev/design-system docs/guide ':!dev/bundle')" `` – each document carries its part, and no removed view or frame is still described. At authoring the absence search matched 18 lines in 8 files, all of them in this story's ledger. Dry-run each `git grep` against the unchanged tree first (LEARNINGS)
  - **SATISFIES**: SC03

- **TI11** The removed views leave no reference, and the package size and per-file limits hold on the finished tree.
  - **Verify**: `` cmd: test -z "$(git grep -n -e 'sidebar-running' -e 'sidebar-workflows' -e 'tasks-badge' -e 'workflows-badge' -e 'sidebar_sections' -e 'buildActiveSidebar' -e 'SidebarActiveTask' -e 'SidebarActiveWorkflow' -e 'reviewCount' -e 'execution-overview' -e 'data-task-tab' -e 'workflow-runs-list' -e 'tasksPageTemplate' -e 'execution_capacity' -- packages/dartclaw_runtime)" `` – no match in lib, the regenerated assets or test; `` cmd: test -z "$(git grep -n -e 'TaskStatus.review' -e 'awaitingApproval' -- packages/dartclaw_runtime/lib/src/api/task_sse_routes.dart packages/dartclaw_runtime/lib/src/web/sidebar_data_builder.dart packages/dartclaw_runtime/lib/src/templates/sidebar.dart)" `` – no status classification outside `RunsListQuery`; `cmd: dart run dev/tools/arch_check.dart` – exit 0 with `dartclaw_runtime` within target; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC01, SC02, SC04


DECIDED: The Tasks list's Execution Capacity panel (worker pool bar and runner cards) leaves with the page (Product rule 4). `GET /api/runners` and `dartclaw runners` keep the same data, and `tasks.md` points there. The task stream's `execution_capacity` frame, whose only consumer is that panel, is removed with it.
DECIDED: `/tasks` answers 302 to `/runs` and drops its query, because no in-app link carries a Tasks filter after this story. – An owner wish to honour old bookmarks would map `status=review` to `status=waiting`.
DECIDED: Task detail and workflow run detail sit under Runs: they mark Runs and their back control reads "Back to Runs". Their parent lists are gone, and the wireframe leaves the detail pages unchanged otherwise. – An owner rule keeping run detail under Workflows would change that page's `activePage` and back link only.
DECIDED: Runs takes the `tasks` icon (`clipboard-list`) of the entry it replaces, Workflows keeps `workflows`, and Waiting on you takes `clock`, so no icon is added to `icons.css`. – A design pick of another Lucide icon adds it under DESIGN.md § Adding new icons and its vocabulary row.
DECIDED: The chats button reads "1 chat waiting on you" at one. FR5 gives only the plural form "N chats waiting on you". – Owner copy for one changes TI09's label only.
DECIDED: The count is server-rendered on every rail the server builds with its task and workflow services, chat pages included. The pairing pages and the 404 show none until the task stream connects. – A rule that only the stream sets the count would drop TI01's builder wiring.
DECIDED: The task stream's removed fields (`reviewCount`, `activeTasks`, `activeWorkflows`, `notification`) and its step-completed frame have no consumer outside the web UI. A search of the repository found none, and breaking changes are accepted at this stage. – A known external client of `/api/tasks/events` would keep them for a release.
DECIDED: This story corrects only the user-guide statements its change makes false and adds the Work group to the rail description. Story S14 writes the milestone's narrative. Wireframe deviations go to Implementation Observations, because implementation does not write this repository. – A plan change giving this story the full guide pages would add them to TI10.
DECIDED: The CHANGELOG entry goes under the open `## [0.29.0]` top section, which the 0.29 branch cut with `dartclawVersion` 0.29.0 creates before story S01 runs. If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.
DECIDED: Code was read at `276a4583c` on `feat/0.28.2`. Story S06 is assumed delivered with the names its FIS fixes (`RunsPage`, `RunsListQuery.waitingCount()`, `#runs-content`, and the refresh on the two frames). – A name changed in its execution renames the reference here, and the executor re-reads each cited symbol on the 0.29 branch.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **One "waiting on you" authority and the Runs page seams**: S06 shipped `runStatusBucket` (`packages/dartclaw_runtime/lib/src/runs/run_status_bucket.dart`) as the only decision of a record's status group and "waiting on you", `RunsListQuery.waitingCount()` for a count, and `RunsPage` with `navGroup` `work` (rendering under Extensions until the Work group exists). Rationale: these seams became concrete in S06's execution. Interpretation: reuse them; never re-derive the waiting rule or a second count. Traced from: S06. Date: 2026-11-26.
- **Runs nav entry and live refresh contracts**: two tests list the nav entries exactly and already include Runs: `packages/dartclaw_runtime/test/web/sidebar_feature_visibility_test.dart` and `test/web/system_pages_test.dart`. The Runs list's live refresh (`refreshPageContent('runs-content')` in `dc_tasks_controller.js`) depends on `task_status_changed` frames and on `workflow_sidebar_update` frames carrying `runId`; the page returns only the `#runs-content` fragment when `HX-Target` ends in `#runs-content`. Rationale: these were fixed in S06's execution. Interpretation: update those two tests when the Work group moves Runs, and keep the frame fields the refresh needs when consolidating lists. Traced from: S06. Date: 2026-11-26.
- **Waiting on you also counts interrupted tasks and paused runs**: PRD FR5 (amended 2026-12-01, review Finding 25) widens the rail count to tasks in review or interrupted (workflow child tasks included) and runs awaiting approval or paused. Rationale: both sit idle until the operator resumes or retries. Interpretation: the count stays `RunsListQuery.waitingCount()` over `runStatusBucket`'s waiting statuses, so the widening lands in the classifier alone; after a restart an interrupted child task and its paused run count once each (PRD Decisions Log). Traced from: PRD amendment. Date: 2026-12-05.

## Implementation Observations

#### DRIFT
- ambiguous-intent: TI08 says `taskSseRoutes` "takes the count source as one parameter". The route already takes the task and workflow services the count is read over, so it builds `RunsListQuery(tasks:, workflows:)` from them instead of taking a second, separately wired source that could disagree with them; no wiring line is added | Stale targets: this FIS (TI08, Impact ledger "Service wiring") | –
- ambiguous-intent: TI09 says the controller writes the count "from sidebar-state". Its only client reader (`refreshSidebarTaskState`) hung off `tasksControllerApi.onAfterSwap`/`onHistoryRestore`, which nothing calls, so the dead hooks went and the browser takes the count from the stream frames alone (the `connected` frame covers every load and navigation, because the stream reconnects with the Work group). `GET /api/tasks/sidebar-state` still answers `{"waitingCount": n}` | Stale targets: this FIS (TI09) | –
- ambiguous-intent: TI01's Verify proves the session-route builder through `session_routes_test.dart`, but that suite builds its own builder and cannot see `server.dart`'s wiring. The proof is `test/server_test.dart` "the session routes render the rail with the Work group count over the composed services", which composes `DartclawServer` and archives a chat; it fails with the two wiring lines removed | Stale targets: this FIS (TI01 Verify) | –

ASSUMPTION: The Work group's `<nav>` hosts the `dc-tasks` controller (stream only, no page initialisation), so OC02's "stays current while a page is open" holds on every page with the rail, not only on chat, runs and task pages that host the controller in their content. – a rule that only work pages stream the count drops `data-controller` from the `workNav` fragment.
ASSUMPTION: Waiting on you is inserted after the last registered entry whose href is `/runs` or `/workflows` (`sidebar.dart#_builtInWorkHrefs`), so a later `work` page follows it (scenario S04). – a registry-level ordering rule would replace the href set.
ASSUMPTION: The client's path-based nav marking (`dc_shell_controller.js#syncSidebarNavActiveState`) now stands down when the server marked an entry (`aria-current`): a path match cannot tell `/runs?status=waiting` from `/runs`, and would mark Workflows on `/workflows/<runId>`. Found on screen (Runs and Waiting on you both highlighted after a chip press); `test/static/sidebar_nav_marking_test.dart` failed before the fix. – removing the client fallback entirely would make the server the only authority.
ASSUMPTION: Scenario S06's "run is approved" is driven in tests as a repository status change plus `WorkflowRunStatusChangedEvent` (`test/runs/waiting_records_test_support.dart#setRunStatus`), because `WorkflowService.lifecycleOnly` cannot run the continuation `resume` starts. The browser proof resolved a real review task through `POST /api/tasks/<id>/review` instead. – a resumable fake workflow service would let the test call `resume`.
ASSUMPTION: Deleted with the Tasks list as code that only rendered into it: the running-card progress and event updaters and their `TASK_EVENT_ICON_CLASSES` mirror in `dc_tasks_controller.js` (and `task_event_icon_map_test.dart`), `statusPillTemplate` and its `statusPill` fragment, `TaskProgressTracker.currentSnapshot`, the presentation table's `pill` variant, task detail's `actionQuery` plumbing, and the dialog's legacy workflow-picker CSS. – none has another consumer in `lib`.
ASSUMPTION: The smoke-test documents this change made false were corrected minimally (`dev/testing/UI-SMOKE-TEST.md` TC-17, TC-20, TC-26 and the font check's `/tasks` hop; `dev/testing/scenarios/web-ui-visual-smoke-desktop.md` S5 and S6), though the ledger does not list them. Story S13 still owns running the smoke test. – S13 rewriting those cases supersedes these lines.

Wireframe deviations for story S14's `deviations.md`:
- The Waiting on you count sits at the row's right edge (the label flexes), not directly after the label as drawn.
- The current Work entry carries the System panel's 3×16px accent notch with a fill, not a flush left edge, because the rail rows are 6px-rounded (DESIGN.md § Left-edge geometry).
- No Improvements entry yet (story S12 registers it into the group).

Deferred to plan-final verification:
- Full tier `mise check-full` (`--no-full-tier`).

NOTICED BUT NOT TOUCHING: the task stream's `task_event` frame still carries compact preview fields (`iconClass`, `iconChar`, `text`) whose only in-app reader was the removed Tasks list; the frame is a public stream contract outside this story's payload decision, so a later payload change should decide whether they stay.
NOTICED BUT NOT TOUCHING: `GET /tasks` redirects to `/runs` wherever the task service exists, and `/runs` registers only while tasks are shown or the workflow service exists; a host with the task service but neither (the test fixtures `dev.yaml` and `personal-assistant.yaml` without a workflow service) redirects to a 404. `dartclaw serve` composes the workflow service, so it does not occur in use.
- P4 (code review), Routing: Note – `dev/design-system/components.css` § Orchestration `.run-card*` and the `.status-pill` rules have no app consumer now that the Workflows run list and the Tasks list are gone; they stay documented canon components (DESIGN.md, `showcase.html`), so whether they go is a design-system decision.
- P4 (visual review), Routing: Note – DESIGN.md § Mobile sidebar contract prescribes the rail's 3×16px notch for the current entry while § Left-edge geometry says selection carries "no edge, no detached pill"; § Left-edge geometry could cite the rail notch as its exception.

Visual: a fresh reviewer ran `andthen:visual-validation` on the `visual` profile at 1280×800 and 375×667 (Health with System open and the chat list scrolled, Runs with the waiting and All chips, Workflows, run and task detail, the `/tasks` redirect and the New Task dialog, the mobile drawer with System open): pass on every view, no P1–P4 finding, no console errors.

Reviewed: a fresh reviewer ran `andthen:review --quick --fix --auto` against this FIS: no defect, nothing fixed; one P4 note (unused canon `.run-card`/`.status-pill` rules, above). Its rechecks: format, analyze, 339 tests over the story's suites, `mise check` and the TI10/TI11 commands all green. A fresh visual reviewer passed every view with no finding. Open: the two P4 notes above.
