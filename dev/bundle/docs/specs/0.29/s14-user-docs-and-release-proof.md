# S14: User Docs and Release Proof

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S14

## Feature Overview and Goal

**Intent**: Stories S01–S13 each documented the facts their own change made false. Nobody has yet told the operator the milestone's story as one: keep every review round, measure each run, turn recurring corrections into proposals, find the work in one place. The milestone's record (CHANGELOG, glossary, markers, wireframe deviations) is scattered across thirteen stories' notes, and nothing has proven the finished branch releasable as a whole. Release preparation needs all three before it can tag the release.

**Expected Outcomes**:

- [OC01] An operator reading the user guide finds each 0.29 capability described as shipped, on the page that owns it and reachable from the guide index: the review feedback record, run metrics, the runs list and Work navigation, prompt-job run records, the improvement workflow and the inbox. The guide names no story and promises nothing of the carved scheduled workflow job or definition view.
- [OC02] The milestone's record is complete for release preparation: the `## [0.29.0]` CHANGELOG section, the glossary, every architecture doc's "Current through" marker and the wireframe deviations. Each item only release preparation can do is named.
- [OC03] The finished 0.29 branch passes the release check on the development checkout. Any size breach is trimmed or carries a reviewed exception note.


## Required Context

Paths starting `../dartclaw-public/` are public-repo files as seen from this repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout. Its Verify targets are relative to the public root and run from that checkout. Paths starting `docs/` are in this repo and arrive in the exported bundle under `dev/bundle/docs/`. They also resolve read-only at `../dartclaw-private/docs/`.

- `docs/specs/0.29/prd.md#in-scope`: the doc-update bullet, and the removals the guide must describe.
- `docs/specs/0.29/prd.md#out-of-scope`: FR7 and FR8 are carved. Proposals are never applied automatically, and AndThen findings are drafts the owner files.
- `docs/specs/0.29/prd.md#user-flows`: flows 1–3 are the narrative the guide pages must let a reader follow.
- `docs/specs/0.29/prd.md#fr5-work-first-navigation` and `docs/specs/0.29/prd.md#fr6-one-runs-list`: the runs list and Work group behavior that no earlier story put in the guide.
- `docs/specs/0.29/prd.md#constraints`: own CHANGELOG section; the package targets each branch passes alone.
- `docs/specs/0.29/plan.json`: the `sharedDecisions` "Impact ledger, merge rules and checkout".
- The `### Impact ledger` of each FIS `docs/specs/0.29/s01-…` to `s13-…`. These are the documents each earlier story owns, and this story does not rewrite them.
- `docs/wireframes/deviations.md`: the table format and its highest row number (44). Rows 21, 23, 28 and 34 describe views that 0.29 removes.
- `../dartclaw-public/docs/guide/README.md`: the index rows this story updates.
- `../dartclaw-public/dev/state/UBIQUITOUS_LANGUAGE.md#overloaded-terms`: the row format, and the header's one-sentence, under-200-character rule.
- `../dartclaw-public/dev/guidelines/KEY_DEVELOPMENT_COMMANDS.md#ci-equivalent-gate`: the commands TI12 runs.
- `../dartclaw-public/dev/guidelines/RELEASE_PREPARATION.md#release-preparation` and `#pre-tag-gates`: what release preparation owns (§ Constraints & Gotchas).


## Acceptance Scenarios

- **S01 [OC01] The guide index leads to every 0.29 capability**
  - **Given** `docs/guide/README.md`
  - **When** the operator scans the Features table
  - **Then** the Tasks row names the review feedback record and run metrics, the Workflows row names the improvement workflow and its proposals, the Scheduling row names per-fire run records, and the Web UI & API row names the Work navigation, the runs list, the Metrics tab and the improvement inbox. Each row links to its page as today.

- **S02 [OC01] A reader follows review feedback to a merged proposal and a measured change**
  - **Given** the guide's Tasks and Workflows pages
  - **When** the operator reads from tasks.md § Review Workflow onwards, as in PRD user flows 1–3
  - **Then** § Review Workflow says that every accept, reject and push-back is kept with its resolver. It says how to read the rows (`dartclaw feedback list`, the `feedback_list` tool), and it links to the improvement workflow. It says a review made through the agent's tool in chat is kept as an `agent` row, which counts as no human intervention and which the improvement workflow does not read.
  - **And** the Improvement Proposals section of workflows.md opens with what the workflow reads. That is feedback of resolver kind `admin` (web, CLI, API, and channel senders listed in a non-empty `governance.admin_senders`) and host-recorded failures, each by its kind, run, step and time and never its error text. It never reads chat feedback from other senders or an `agent` row. The opening then names the 3-run evidence bar, the three outcomes (pull request, issue draft, patch draft) and where proposals are resolved (the inbox, "Resolving improvement proposals"). It ends with how to compare interventions and tokens before and after a merge: `dartclaw metrics` over two ranges.
  - **And** tasks.md § Goals and Observability names the three metrics with their definitions, the Metrics tab and `dartclaw metrics`.

- **S03 [OC01] Gate review rounds are documented where gates are**
  - **Given** workflows.md § Approving from chat and § Request changes
  - **When** the operator reads how a gate is resolved
  - **Then** one paragraph says how gate rounds are kept:
    - every approve, reject and request-changes is kept as one feedback row with its resolver, from the run page, the API, the CLI, a chat button or an agent tool;
    - a resolution from the run page, the HTTP API or the CLI records resolver `admin` with surface `web`;
    - a `workflow.approvals` policy approval records `system`;
    - an approval timeout and a standalone (`--standalone`) run keep none;
    - the rows are read with `dartclaw feedback list` for the run.

- **S04 [OC01] The runs list and the Work group are documented as the place to find work**
  - **Given** web-ui-and-api.md
  - **When** the operator looks for running, failed or waiting work
  - **Then** § Features has one Work block covering Runs, its Metrics tab, Waiting on you and Improvements. For Runs it says:
    - tasks, workflow runs and scheduled runs share one list, with kind, title, status, origin badge (Slack, Google Chat, WhatsApp, Signal, Web, Schedule, MCP, CLI, API, GitHub, or Unknown for records that predate origins), starter, start time and duration;
    - waiting-on-you rows sort first;
    - the filters are running, waiting on you, failed and completed. "Show background runs", off by default, adds workflow child tasks and scheduled runs, and waiting rows always show;
    - each row opens its existing detail page.
  - **And** the same block says that `/tasks` now opens the runs list, that the Workflows page keeps its definitions and launch forms, and that the New Task dialog creates tasks only. It says Metrics and Improvements exist only on PostgreSQL storage.
  - **And** § Web Pages lists `GET /runs`, `GET /runs/metrics`, `GET /improvements`, and `GET /tasks` as a redirect to `/runs`.

- **S05 [OC01] Scheduled runs appear where runs are listed, and the improvement workflow is started by hand**
  - **Given** scheduling.md and workflows.md
  - **When** the operator reads what a prompt-job fire leaves behind
  - **Then** scheduling.md says each fire shows on the runs list as kind Scheduled run with "Show background runs" on, linking to Scheduling. It also shows on the Metrics tab with tokens only, and its interventions and time read n/a.
  - **And** workflows.md says the improvement workflow is started by hand, from the launch form, `dartclaw workflow run`, the API or the workflow tools. No page offers a schedule for it. Its run report is read through `GET /api/workflows/runs/<id>` and `dartclaw workflow status <id> --json`, and only projects declared in config load their `workflows/*.yaml`, at startup.

- **S06 [OC01] The guide names no story and promises no carved scope**
  - **Given** every page under `docs/guide/`
  - **When** this story completes
  - **Then** no page carries a story id (`S01`…) or an FR id, and no page describes a scheduling job type that starts a workflow run or a per-step workflow definition view.

- **S07 [OC02] The 0.29.0 CHANGELOG text lists every user-visible change**
  - **Given** the entries that stories S01–S12 wrote into the `## [0.29.0]` top section of `CHANGELOG.md`
  - **When** this story completes
  - **Then** that section is the one 0.29.0 text. It has `### Added`, `### Changed`, `### Removed` and `### Fixed` groups as needed and one entry per user-visible change:
    - the review feedback record with its read paths (`dartclaw feedback list`, `GET /api/feedback`, `feedback_list`) and gate rounds;
    - run metrics (`dartclaw metrics`, `GET /api/metrics/runs`, the Metrics tab);
    - prompt-job run records;
    - the run origin on tasks (`RunOrigin`, the `mcp` surface, the `surface` marker);
    - the runs list;
    - the Work navigation;
    - the improvement workflow (`propose-improvements`, the `dartclaw-propose-improvements` skill, `improvement_signals`);
    - a step's `allowedTools` enforced at `/mcp` for DartClaw's own tools on every provider;
    - the improvement inbox.
  - **And** each breaking change is marked `(breaking…)`, as 0.28.2 does. These are the `allowedTools` enforcement at `/mcp` (a Codex step that called a DartClaw tool outside its list is now refused), the `/tasks` redirect, the Workflows page's run list, the New Task dialog's workflow tab, the rail's Running and Workflows sections and badges, the Tasks list's Execution Capacity panel, the task stream's removed fields and its `execution_capacity` frame, the removed `TaskOrigin` and `WorkflowRunOrigin` types, and the upgrade path: a 0.27 store starts once on 0.28.x, and read-only commands refuse a 0.28.x store until `serve` has run.
  - **And** no entry names a story or FR id, and no shipped section changes.

- **S08 [OC03] [runtime] The finished branch passes the release check**
  - **Given** the 0.29 branch with every story's change and this story's edits
  - **When** the CI-equivalent gate's commands run in order on the development checkout, and then the integration suites TI12 names
  - **Then** each command exits 0. The format check changes nothing. `dart analyze --fatal-infos` reports no issues. The workspace tests, `postgres_contract.sh` and the integration suites pass with positive test counts. The architecture check, the fitness suite and `git diff --check` pass.
  - **And** the UI smoke test's latest findings cover every case in `dev/testing/UI-SMOKE-TEST.md`, with no open P1 or P2 and no FAIL.


## Structural Criteria

- **SC01** The glossary carries the 0.29 terms. It has the rows Review Feedback, Prompt-Job Run and Improvement Proposal, and a Run Origin row naming tasks, `RunOrigin`, `mcp` and the starter. Overloaded Terms has a "Waiting on you" row. In Conversation & Session it means a chat with an attention event blocked on the owner, the "N chats waiting on you" button. In Task & Review it means a task in review or a workflow run awaiting approval, the Work group's count and the runs list's filter. Each row is one sentence under 200 characters. The glossary changelog has one dated line naming the 0.29 additions.
- **SC02** Every `dev/architecture/*.md` reads `**Current through**: 0.29.0`. Before its marker moves, each doc that no 0.29 story edited is checked against the 0.29 changes and corrected where it is false.
- **SC03** The wireframe deviations are recorded in the bundle copy `dev/bundle/docs/wireframes/deviations.md`. It has one row per deviation that stories S06, S07, S09, S12 and S13 recorded, numbered from 45. Each Area cell names the wireframe file and state. Rows 21, 23, 28 and 34 carry a dated 0.29 correction.
- **SC04** `dev/tools/arch_check.dart` and the per-file limit pass on the finished tree. Each breach is trimmed or carries a reviewed exception note.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/docs/guide/`: `README.md`, `tasks.md`, `workflows.md`, `web-ui-and-api.md`, `scheduling.md`
- `../dartclaw-public/CHANGELOG.md`: the `## [0.29.0]` top section only
- `../dartclaw-public/dev/state/UBIQUITOUS_LANGUAGE.md`: the Overloaded Terms row and the changelog line, plus any missing 0.29 row
- `../dartclaw-public/dev/architecture/*.md`: the 13 "Current through" markers, and corrections in the four docs no 0.29 story edited
- `../dartclaw-public/dev/bundle/docs/wireframes/deviations.md` (bundle copy)
- On a size breach only: the breaching file, `dev/tools/arch_check.dart#_libLocCeilings` or `dev/fitness/allowlist/max_file_loc.txt`

### Impact ledger
- **Schema**: none.
- **Packages**: none, unless a size check forces a behavior-preserving trim under the owning story's tests. No MCP tool, service wiring, config key, route, or `sidebar.dart` or `sidebar.html` edit.
- **Documents**: as in Work Areas. This story's doc edits get no CHANGELOG entry of their own, because they ship no behavior.
- **Corrections to the plan's Impact sentence**:
  - Deviations land in the bundle copy, not in the private file.
  - The glossary work is the Overloaded Terms row, the changelog line and a presence check of the rows stories S01, S04, S05 and S10 own. Prompt-Job Run (story S05) is a fourth row the scope did not list.

### What We're NOT Doing
- Restating what the earlier stories' ledgers own: `cli-reference.md`, `agents.md`, `workflows-reference.md`, `andthen-skills.md`, `architecture.md` and `governance.md` in the guide, the architecture docs' content, `DESIGN.md` and `dev/testing/`. A false statement found there is fixed at that home. Nothing is copied into the five pages.
- Any guide text for FR7 (scheduled workflow job) or FR8 (definition view): both are carved (PRD § Out of Scope). Deviations of `workflow-definition.html` are not recorded either.
- New screens, UI changes or captures: stories S06–S13 own them. This story changes runtime code only for a size trim, or for a P1 or P2 that a smoke re-run finds in a page its own diff touched.
- Editing a shipped CHANGELOG section.
- SDK docs: `docs/sdk/` names none of the changed types (story S04 checked).
- **Release-preparation follow-ups**. Each needs the release tag, the private repo or a clean committed candidate, and implementation has none of them:
  - Tag 0.29.0 on the pin and CHANGELOG section the branch cut made.
  - Apply the bundle `deviations.md` changes to private `docs/wireframes/deviations.md` (`diff` the two files) before the bundle is re-exported or removed, because the exporter deletes `dev/bundle/`.
  - Update private `CLAUDE.md` § DartClaw Skills from "4 DC-native built-in skills" to five, adding `dartclaw-propose-improvements` (story S11).
  - Update private `docs/ROADMAP.md` and `docs/specs/feature-comparison.md`.
  - Run the release gates `release_check.sh` owns (receipts, `build`, `linux`, `ci`, `doc-cuts`). Run the pre-tag live provider and workflow checks for the changed workflow paths, `propose-improvements` among them, and the provider, container and browser integration files.


## Architecture Decision

**Approach**: This story reconciles the guide rather than rewriting it. Each 0.29 capability keeps the home its story gave it (table below). This story writes only the passages no story owned: the runs list, gate rounds, scheduled runs on the runs list and Metrics tab, the loop's opening and the index rows. It links the pages along user flows 1–3, then records the milestone and runs the CI-equivalent gate on the finished branch.
**Why this over the floor**: The floor leaves the guide as thirteen stories left it. PRD § In Scope rules that out ("the user guide pages for workflows, tasks, scheduling and the web UI"), and so does the story scope ("describe … as shipped"). Story S03 and story S06 left their user-facing behavior to this story, and story S07 left the narrative here.

**Homes fixed here**:

| Capability | Home | Written by | This story adds |
|---|---|---|---|
| Task review rounds, resolvers, read path | tasks.md § Review Workflow | S01, S02 | link to the improvement workflow; the `agent`-row rule (scenario S02) |
| Gate rounds | workflows.md § Request changes | – | the paragraph (scenario S03) |
| Metric definitions | tasks.md § Goals and Observability | S08 | the Metrics tab and runs list pointers |
| Runs list, Work group, Metrics tab, Improvements entry | web-ui-and-api.md § Features (one Work block), § Web Pages | S07, S09, S12 | the Runs entry, the block's order, the four routes |
| Run origin | web-ui-and-api.md run origin passage | S04 | – |
| Prompt-job run records | scheduling.md | S05 | runs list and Metrics tab pointers |
| Improvement workflow, inbox | workflows.md Improvement Proposals, "Resolving improvement proposals" | S11, S12 | the loop's opening (scenario S02); scenario S05's start, report and project-loading lines, where missing |

**Where the record lands**:
- **CHANGELOG**: every entry goes into the `## [0.29.0]` top section of `CHANGELOG.md`, merged with what earlier stories wrote there.
- **Deviations**: in the bundle copy `dev/bundle/docs/wireframes/deviations.md`, which the exporter copies into the bundle, in its table format, dated with `date +%Y-%m-%d`.


## Constraints & Gotchas

- **Constraint**: The hand-overs sit in the `## Implementation Observations` of the bundle copies `dev/bundle/docs/specs/0.29/s01-…` to `s13-…`: wireframe deviations and names that changed at execution. – Workaround: read all thirteen before TI01. A delivered name wins over its FIS, and the docs use it.
- **Constraint**: The FIS `DECIDED:` lines that name a wireframe deviation are seeds too, beside the Observations. They are story S06's "so far" on review rows, story S09's per-run Tokens figure and its "210.0K" token format, and story S12's PostgreSQL condition on Improvements and its empty-tab copy. – Workaround: TI10 records each one that shipped.
- **Constraint**: `RELEASE_PREPARATION.md` says a story never re-runs a release gate, while this story's scope asks for the full release check. – Workaround: TI12 runs the CI-equivalent gate's individual commands on the development checkout, as `KEY_DEVELOPMENT_COMMANDS.md` prescribes before a shared branch is pushed. `release_check.sh` and its receipts stay with release preparation, which reuses this evidence through its ledger.
- **Constraint**: A `git grep` over `dev/` or `docs/` also matches the bundle (LEARNINGS). A doc Verify must fail on the tree before the change. – Workaround: exclude `':!dev/bundle'` except where the bundle is the target, and dry-run each doc Verify before editing. At authoring, every presence clause in TI01–TI05 and TI08 failed on `276a4583c`.
- **Constraint**: Another session may hold uncommitted edits in the checkout. – Workaround: touch only this story's hunks, and commit by path.


## Implementation Plan

### Implementation Tasks

- **TI01** The guide index's Features rows name the 0.29 capabilities, as scenario S01 states.
  - **Verify**: `cmd: git grep -q -i 'review feedback' -- docs/guide/README.md && git grep -q -i 'run metrics' -- docs/guide/README.md && git grep -q -i 'improvement workflow' -- docs/guide/README.md && git grep -q -i 'run record' -- docs/guide/README.md && git grep -q -i 'work navigation' -- docs/guide/README.md && git grep -q -i 'runs list' -- docs/guide/README.md && git grep -q -i 'improvement inbox' -- docs/guide/README.md` – each row carries its capability
  - **SATISFIES**: S01

- **TI02** tasks.md reads as shipped. § Review Workflow links the kept rounds to their read path and to the improvement workflow and says an agent's tool review is an `agent` row, and § Goals and Observability points to the Metrics tab, the runs list and `dartclaw metrics`. § Creating Tasks › Web UI describes the task-only New Task dialog.
  - **Verify**: `` cmd: git grep -q -F 'feedback list' -- docs/guide/tasks.md && git grep -q -F 'workflows.md#improvement-proposals' -- docs/guide/tasks.md && git grep -q -F '/runs/metrics' -- docs/guide/tasks.md && git grep -q -i -E 'agent.? row' -- docs/guide/tasks.md && test -z "$(git grep -n -e '`/tasks` shows' -e 'Open `/tasks`' -- docs/guide/tasks.md)" `` – the links and the `agent`-row rule exist, and no removed view is described
  - **SATISFIES**: S02

- **TI03** workflows.md carries the gate-rounds paragraph of scenario S03 and the loop's opening of scenario S02, and states scenario S05's start, report read path and project-loading limit.
  - Depends on stories S11 and S12's sections. Their heading slugs are the delivered ones.
  - **Verify**: `cmd: git grep -q -F 'feedback list' -- docs/guide/workflows.md && git grep -q -F 'dartclaw metrics' -- docs/guide/workflows.md && git grep -q -i 'approval timeout' -- docs/guide/workflows.md && git grep -q -F 'admin_senders' -- docs/guide/workflows.md && git grep -q -F '#resolving-improvement-proposals' -- docs/guide/workflows.md && git grep -q -i -E 'surface .?web' -- docs/guide/workflows.md && git grep -q -i 'error text' -- docs/guide/workflows.md && git grep -q -i -E 'agent.? row' -- docs/guide/workflows.md && git grep -q -E 'workflow status .{1,12} --json' -- docs/guide/workflows.md && git grep -q -F 'workflows/*.yaml' -- docs/guide/workflows.md` – the gate rows and their `web` surface, the measured change, the timeout rule, the trusted-feedback rule with its no-error-text and no-`agent`-row limits, the report read path, the project-loading limit and the link to the inbox passage are stated
  - **SATISFIES**: S02, S03, S05

- **TI04** web-ui-and-api.md § Features has the Work block and § Web Pages has the four routes, as scenario S04 states. Labels and badge names are the delivered ones (story S06's badge set).
  - **Verify**: `` cmd: git grep -q -F '| `GET /runs` |' -- docs/guide/web-ui-and-api.md && git grep -q -F '| `GET /runs/metrics` |' -- docs/guide/web-ui-and-api.md && git grep -q -F '| `GET /improvements` |' -- docs/guide/web-ui-and-api.md && git grep -q -F '| `GET /tasks` |' -- docs/guide/web-ui-and-api.md && git grep -q -i 'show background runs' -- docs/guide/web-ui-and-api.md && git grep -q -i 'origin badge' -- docs/guide/web-ui-and-api.md `` – the routes and the Runs entry exist
  - **SATISFIES**: S04

- **TI05** scheduling.md says where a prompt-job fire shows, as scenario S05 states.
  - **Verify**: `cmd: git grep -q -F '/runs' -- docs/guide/scheduling.md && git grep -q -i 'background runs' -- docs/guide/scheduling.md && git grep -q -i 'metrics' -- docs/guide/scheduling.md` – both pointers exist
  - **SATISFIES**: S05

- **TI06** No guide page names a story or FR id or describes carved scope.
  - Depends on TI01–TI05.
  - **Verify**: `cmd: test -z "$(git grep -n -w -E 'S[0-9]{2}|FR[0-9]+' -- docs/guide)" && test -z "$(git grep -n -i -E 'definition view|workflow job|type: workflow|workflow-type job|on a schedule.{0,40}improvement|improvement.{0,60}(on a schedule|nightly|weekly)' -- docs/guide)"` – no match. Clean at authoring, so this guards the change.
  - **SATISFIES**: S06

- **TI07** The `## [0.29.0]` section of `CHANGELOG.md` is complete, as scenario S07 states.
  - Read the section as stories S01–S12 left it first, and merge rather than duplicate. Follow the 0.28.2 section's entry shape: a bold lead, a dash, then a link to the guide section.
  - **Verify**: `` cmd: s="$(awk '/^## \[/{n++} n==1' CHANGELOG.md)"; case "$(printf '%s\n' "$s" | head -1)" in '## [0.29.0]'*) ;; *) echo 'BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin'; exit 1;; esac; for k in 'feedback list' '/api/feedback' 'feedback_list' 'gate round' 'dartclaw metrics' '/api/metrics/runs' 'Metrics tab' 'prompt-job' 'RunOrigin' 'runs list' 'Waiting on you' 'Execution Capacity' 'execution_capacity' 'propose-improvements' 'dartclaw-propose-improvements' 'improvement_signals' 'allowedTools' 'improvement inbox' '0.28.x' '(breaking'; do printf '%s\n' "$s" | grep -q -i -F -- "$k" || { echo "missing: $k"; exit 1; }; done; test -z "$(printf '%s\n' "$s" | grep -n -w -E 'S[0-9]{2}|FR[0-9]+')" `` – the top section is 0.29.0, every story's change is present and no id appears. `cmd: test "$(awk '/^## \[0\.28\.1\]/{f=1} f' CHANGELOG.md)" = "$(git show v0.28.1:CHANGELOG.md | awk '/^## \[0\.28\.1\]/{f=1} f')"` – the shipped sections are unchanged
  - **SATISFIES**: S07

- **TI08** The glossary carries the 0.29 terms, as SC01 states. Missing rows are added in their owning story's section.
  - **Verify**: `cmd: git grep -q '^| Review Feedback |' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q '^| Prompt-Job Run |' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q '^| Improvement Proposal |' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q -E '^\| Run Origin \|.*RunOrigin' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q -i -E '^\| Waiting on you \| Conversation & Session \|.*\| Task & Review \|' -- dev/state/UBIQUITOUS_LANGUAGE.md && git grep -q -E '^- [0-9]{4}-[0-9]{2}-[0-9]{2}: .*Waiting on you' -- dev/state/UBIQUITOUS_LANGUAGE.md` – the rows, the overload and the changelog line exist
  - **SATISFIES**: SC01

- **TI09** All 13 architecture docs read `**Current through**: 0.29.0`. First check `architecture-governance.md`, `configuration-architecture.md`, `context-map.md` and `session-state-architecture.md` against the 0.29 changes, and correct any false statement.
  - **Verify**: `` cmd: test -z "$(grep -L -F '**Current through**: 0.29.0' dev/architecture/*.md)" `` – no doc lacks the marker
  - **SATISFIES**: SC02

- **TI10** The bundle `deviations.md` records the 0.29 deviations, as SC03 states. Each Area cell names the wireframe file and state, and a capture ID where story S13 has one. Each row has a Canonical value.
  - **Verify**: `` cmd: f=dev/bundle/docs/wireframes/deviations.md; grep -q -E '^\| 45 \|' "$f" && for w in runs-list.html run-metrics.html work-navigation.html improvement-inbox.html; do grep -E '^\| (4[5-9]|[5-9][0-9]) \|' "$f" | grep -q -F "$w" || exit 1; done && test "$(grep -E '^\| (21|23|28|34) \|' "$f" | grep -c -F '0.29')" -eq 4 `` – rows from 45 cover all four wireframes, and the four stale rows are corrected
  - **SATISFIES**: SC03

- **TI11** The package size targets and the per-file limit pass on the finished tree. A breach is trimmed without changing behavior, under the owning story's tests. Otherwise it gets a dated "Reviewed necessity" note above `_libLocCeilings` with the re-measured target and what the growth carries, as the 0.28 notes do. A file over the limit gets an entry in `allowlist/max_file_loc.txt` with its rationale.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0; `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes
  - **SATISFIES**: SC04

- **TI12** The release check passes on the finished branch, as scenario S08 states. It runs after TI01–TI11, in the order of `KEY_DEVELOPMENT_COMMANDS.md` § CI-Equivalent Gate, starting with `dart pub get --enforce-lockfile`, then the mascot lockfile, then `embed_assets.dart`. A failure is fixed at its cause, never skipped.
  - The milestone's UI smoke evidence is story S13's run. If this story's diff touched a template, static asset or design-system file, re-run the cases for those pages on `plain` with the `andthen:visual-validation` skill. Rewrite those cases' entries in story S13's smoke findings file, so it stays the one complete record.
  - **Verify**: `cmd: dart format --line-length=120 --output=none --set-exit-if-changed .`; `cmd: dart analyze --fatal-infos` – "No issues found"; `cmd: bash dev/tools/test_workspace.sh --separate-fitness`; `cmd: bash dev/tools/postgres_contract.sh`; `cmd: dart test --run-skipped -t integration --reporter=failures-only packages/dartclaw_runtime/test/runtime/server_builder_integration_test.dart` – positive pass count; `cmd: dart run dev/tools/arch_check.dart`; `cmd: bash dev/tools/fitness/run_all.sh`; `cmd: git diff --check`; `` cmd: f="$(ls -t .agent_temp/visual-validation/findings-*-smoke.md | head -1)" && test "$(grep -o -E '^### TC-[0-9]+[A-Z]?' dev/testing/UI-SMOKE-TEST.md | sort -u)" = "$(grep -o -E '^### TC-[0-9]+[A-Z]?' "$f" | sort -u)" && test -z "$(grep -n -E '\[P[12]\]|— FAIL' "$f")" `` – every smoke case has an entry, with no open P1 or P2 and no FAIL
  - **SATISFIES**: S08


DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before story S01 runs, and every story writes its entry into that section; this story completes it (TI07) and leaves tagging and release receipts to release preparation. If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.
DECIDED: Wireframe deviations land in the exported bundle copy of `deviations.md`, in its own table format, because implementation cannot write the private repo and a branch-local copy is diffable against the canonical file. Release preparation applies the diff. – An owner preference for Implementation Observations as the hand-off would move TI10's rows there and change its Verify path.
DECIDED: "The full release check" means the CI-equivalent gate's commands on the development checkout. `release_check.sh` receipts, the build, the Lima `linux` gate, `ci` and `doc-cuts` stay with release preparation, as `RELEASE_PREPARATION.md` assigns them. – An owner decision that this story produces release receipts would replace TI12's commands with `release_check.sh --version 0.29.0 --local` on a clean committed candidate, which also needs the pin.
DECIDED: "All tests including integration" covers the workspace tests, the PostgreSQL live suites through `postgres_contract.sh` (where every 0.29 live test sits), and the fake-harness composition suite `server_builder_integration_test.dart`. Integration files that need a provider login, a container engine or Chrome go to release preparation's pre-tag gates, because an unattended run on this host cannot prove them and `RELEASE_PREPARATION.md` selects them per changed surface. – An owner requiring them here would add their `--run-skipped -t integration` runs to TI12 and their credentials to the run's environment.
DECIDED: Story S13's UI smoke run is the milestone's smoke evidence, re-run here only for pages this story's diff touches, following release preparation's reuse rule. – A UI change landing after story S13 by another route would need a full re-run on `plain` before TI12 closes.
DECIDED: Every architecture doc's marker moves to `0.29.0` here, in the full-version form 0.28.0 and 0.28.1 used, because the story scope assigns the markers to this story rather than to the version-bump commit. – A release-preparation rule that markers move only with the bump would leave TI09 as the check of the four untouched docs only.
DECIDED: The glossary gains an Overloaded Terms row for "waiting on you" rather than a term row in one context, because the same words name the chats button and the work count. – A decision to rename one of the two in the UI would remove the row.
DECIDED: This story's guide edits get no CHANGELOG entry, because they document behavior whose entries already exist. – An owner rule that guide restructures are logged would add one line.
DECIDED: Code and documents were read at `276a4583c` on `feat/0.28.2`. Stories S01–S13 are assumed delivered with the names and headings their FIS fix (`RunsPage`, `/runs`, `/runs/metrics`, `/improvements`, the Improvement Proposals section, `dartclaw feedback list`, `dartclaw metrics`). – A name changed in their execution renames the reference here and in the Verify lines, and the executor re-reads each on the 0.29 branch.

## Discovered Requirements

- **Branch is cut and clean; the uncommitted-edits constraint no longer holds**: `7ef40decf` committed the 0.29.0 pin (`version.dart`, every pubspec, the packaging pins, the schema `$id`) and opened `## [0.29.0] - 2026-11-26` in `CHANGELOG.md`; story runs execute in a clean per-story worktree, so no other session's edits sit in `CHANGELOG.md`, `DECISIONS.md`, the executor files, `version.dart` or the pubspecs. Rationale: the FIS was authored while those edits were uncommitted in the shared checkout. Interpretation: commit this story's files whole by path; the `git apply --cached` workaround is unnecessary. Touch `version.dart` and the pubspecs only where this story's own scope needs it. Traced from: S01 and S04 Drift Notes. Date: 2026-11-26.
- **Runs list wireframe deviations are recorded**: S06's FIS `## Implementation Observations` lists its wireframe deviations (empty-state copy, pager shown only past one page, status labels by bucket, header layout). Rationale: S06 recorded them for the release's deviations list. Interpretation: copy them into the deviations record rather than re-deriving them from screens. Traced from: S06. Date: 2026-11-26.
- **Work group wireframe deviations**: S07 recorded: the Waiting on you count sits at the row's right edge; the current entry carries the notch plus a fill; no Improvements entry until S12. The `/api/tasks/events` stream payload changed (waiting count on frames) and `/tasks` now answers 302 to `/runs`. Rationale: recorded in S07's Implementation Observations for the release's deviations list. Interpretation: copy them into the deviations record. Traced from: S07. Date: 2026-11-26.
- **Deviations and behaviour changes to document from S09, S11, S12**: S09 and S12 list their wireframe deviations in their FIS `## Implementation Observations` (S09 also: a long count line wraps below the toolbar at 1280). S11 enforces a worker's declared `allowedTools` at `/mcp` for every host worker that declares a list, not only workflow steps, and adds the serve-only `propose-improvements` workflow and its `dartclaw-propose-improvements` skill. S09 refuses a bad metrics range with 400 plus an `hx-status:400:inherited` override, a second 4xx policy beside `HTMX-GUIDELINES.md`'s 200-fragment rule, which also does not yet name `wantsFragmentFor`. S12 reads PR state through `PrCreator.readPullRequestState` (5 s timeout) and adds two lines to `service_wiring.dart` (declared drift from SC03). Rationale: recorded during S09, S11 and S12's execution. Interpretation: copy the deviations; describe the `allowedTools` scope as built; leave the 4xx policy as an owner decision named in the release notes rather than rewriting the guideline. Traced from: S09, S11, S12. Date: 2026-11-26.
- **S13's consolidated deviation list, open P3s and one owner decision**: S13's FIS `## Implementation Observations` ends with `#### Wireframe deviations` (C01–C16, each naming the story that recorded or decided it) and `#### Open P3 findings (not fixed)`. S13 also changed `POST /api/inbox/<id>/read` and `POST /api/attention/read` to answer 200 with `accepted:false`, code `ALREADY_READ`, where they answered 409 (stale revision still 409); it is documented in `docs/guide/web-ui-and-api.md` and the 0.29.0 CHANGELOG's new `### Fixed` section, and its code review left it open as the owner's call. Render p95 at 1,000 synthetic runs: `/runs` 261 ms, metrics 301 ms. Rationale: recorded during S13's execution for this story. Interpretation: use S13's C01–C16 list as the deviation source (it supersedes re-reading S06/S07/S09/S12 for the same rows; add only rows it lacks, such as S09's count line wrapping below the toolbar at 1280); do not record the P3s as deviations or fix them (this story changes runtime only for a P1/P2 in its own diff); the drawer chat-row links' 20px hit area stays an open P3, as S13 read "control" in the 44px rule as the Work and System entries; name the `ALREADY_READ` status change, like S09's 4xx policy, as an owner decision for release notes rather than rewriting it. Traced from: S13. Date: 2026-11-26.

## Implementation Observations

- ASSUMPTION: the `## [0.29.0]` CHANGELOG section also takes the three user-visible branch changes no story wrote an entry for (`dartclaw init` provisioning PostgreSQL, `fd85bdd7d`; the Homebrew formula's recommended `postgresql@18`, `c58c374aa`; HTMX and `hx-sse` 4.0.2, `34430b102`, whose commit message defers its entry to the 0.29 section), because scenario S07 makes the section "the one 0.29.0 text" with one entry per user-visible change – an owner rule that the section lists only the milestone's stories would drop the three entries.
- ASSUMPTION: the 0.28.2 entry shape (bold lead, dash) is applied to the breaking entries only, as 0.28.2 itself does, and breaking entries lead their group; the other entries keep the prose the stories wrote, with a guide link added where one was missing – an owner rule that every entry takes a bold lead would restyle the whole section.
- ASSUMPTION: the removed `TaskOrigin` and `WorkflowRunOrigin` types moved from the run-origin entry's SDK clause into a new `### Removed` entry marked breaking, the one removal not already carried by a breaking Changed entry; the removed views stay in the Work-group entry, which is breaking and describes them as replaced – an owner preference for every removal under `### Removed` would split that entry.
- ASSUMPTION: S13's C13 item "Raised reads relative time in Needs review and a date in Resolved" is not recorded as a deviation: `improvement-inbox.html` draws exactly that ("Raised 2 days ago" under Needs review, "Raised 13 Nov" under Resolved), as S12's ASSUMPTION says. S06's "status labels by bucket" (named in this FIS's Discovered Requirements) has no recorded wireframe difference in S06's list or S13's C01–C16, so it gets no row either – a wireframe drawing those differently would add a row.
- ASSUMPTION: the glossary rows Review Feedback, Prompt-Job Run, Improvement Proposal (owned by S01, S05, S10) and the older Worktree row were cut to under 200 characters, because SC01 and the glossary header require it and the 0.29 rows were 282–459 characters – the dropped detail (resolution values, held-back patterns, worktree naming) stays in the owning architecture docs and guide pages.
- ASSUMPTION: TI12's smoke-findings Verify reads S13's `findings-2026-11-26-smoke.md`, copied from the plan run's preserved evidence (`<main checkout>/.agent_temp/0.29-s13-visual/`) into this worktree's `.agent_temp/visual-validation/`, because S13's worktree is gone. This story's diff touches no template, static asset or design-system file, so per the FIS DECIDED no smoke case is re-run – a UI change after S13 would need the re-run.
- Context map correction (SC02, an untouched doc): the `task-review` → `workflow-orchestration` note now names the gate rounds written through task-review's one Review Feedback writer and the improvement workflow's read through `improvement_signals`, and the Ubiquitous Language table names **Waiting on you** in both of its contexts, Review Feedback in `task-review` and Run Origin in `workflow-orchestration`. `architecture-governance.md`, `configuration-architecture.md` and `session-state-architecture.md` were checked against the 0.29 changes (no new config key or fitness gate; the only session-facing change, `ALREADY_READ` on the read routes, is not described there) and needed no correction.
- Guide statements false after 0.29, fixed at their home (§ What We're NOT Doing): `architecture.md` § Dashboard Pages (`/tasks` dashboard, `/workflows` run status), `projects-and-git.md` (task form on `/tasks`), `recipes/03-scheduled-task-queue.md`, `recipes/08-crowd-coding.md` and `recipes/_common-patterns.md` (the Tasks page and its harness overview), and `workflows.md` § Approving from chat, which said an empty `admin_senders` "makes every sender an admin" though such a resolution is recorded as `channel`.
- Owner decisions named for the release notes, not rewritten here: (1) S09 refuses a bad custom metrics range with 400 plus an `hx-status:400:inherited` override, a second 4xx policy beside `HTMX-GUIDELINES.md`'s 200-fragment rule, which also does not yet name `wantsFragmentFor`; (2) S13 changed `POST /api/inbox/<id>/read` and `POST /api/attention/read` from 409 to 200 with `accepted:false`, code `ALREADY_READ` (documented in the guide and the 0.29.0 `### Fixed` section).
- Release-preparation follow-ups (§ What We're NOT Doing), left undone: tag 0.29.0; apply the bundle `deviations.md` diff (rows 45–68 and the 0.29 corrections of rows 21, 23, 28, 34) to private `docs/wireframes/deviations.md` before the bundle is re-exported or removed; update private `CLAUDE.md` § DartClaw Skills to five DC-native skills with `dartclaw-propose-improvements`; update private `docs/ROADMAP.md` and `docs/specs/feature-comparison.md`; run `release_check.sh`'s gates and the pre-tag live provider, workflow (`propose-improvements` among them), container and browser checks.
- Red gate fixed at its cause (TI12, `bash dev/tools/fitness/run_all.sh` exit 1 on the branch as merged): `check_no_framework_coupling` found `andthen` literals in `packages/dartclaw_workflow/lib/src/workflow/schema_presets.dart` (the `improvement_proposals` preset's target `enum` and two descriptions, from S11), which ADR-041 forbids in engine source. The preset now takes its target kinds from `dartclaw_core`'s `ProposalTargetKind` (one authority for that vocabulary, ADR-054, instead of a second copy), and the two descriptions say "the other kind" and "`<plugin>:<name>` reference"; the schema's values are unchanged and the skill still names AndThen. Smallest public API change this needs: `improvementProposalsPreset` and `schemaPresetValues` (exported) and `WorkflowDslRules.outputShorthandValues` are `final` instead of `const`. `schema_presets_test.dart` gains an assertion that the enum equals the record's kinds. Not caught earlier because the stories' fast tiers and the plan's merge checks do not run `run_all.sh`.
- Reviewed: a fresh reviewer ran `andthen:review --quick --fix --auto` (code lens) over the story diff against this FIS and returned 1 finding, LOW, fixed: `recipes/_common-patterns.md` named bare `dartclaw runners`, a command group that prints usage; it now names `dartclaw runners list` and `runners show <id>`. It checked the Work-group visibility, runs-list labels and parameters, gate resolvers, signal filter, metrics exclusions, CLI flags, every new anchor, glossary lengths and the CHANGELOG groups against the code and found them true; deviation rows 45–68 were checked for format and file names, not line by line against C01–C16. Nothing open. The framework-coupling fix above landed after that review.

#### DRIFT

- design-changed: § Impact ledger says Packages: none unless a size trim; the story changed `dartclaw_workflow` (`schema_presets.dart`, `workflow_dsl_rules.dart`, one test) to clear the red `check_no_framework_coupling` gate TI12 requires (see the red-gate observation above) | Stale targets: this FIS | –
