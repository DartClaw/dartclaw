# Product Requirements Document: 0.29 – Factory Loop

> **Source**: docs/specs/0.29/prd-brief.md
> **Context**: [ROADMAP § Factory Loop](../../ROADMAP.md) · backlog: [Run Outcome Metrics](../../INSPIRATION-BACKLOG.md#run-outcome-metrics-autonomy-cycle-time-cost-per-run), [Workflow Improvement Proposals](../../INSPIRATION-BACKLOG.md#workflow-improvement-proposals-from-failed-runs), [Factory UI](../../INSPIRATION-BACKLOG.md#factory-ui-work-first-navigation-runs-list-run-timeline-definition-view)
> **Related Assets**: [warp-factories-2026-11](../../research/warp-factories-2026-11/research.md) (W1, W3, U1, U2, U4, U6) · public `dev/design-system/DESIGN.md` · public ADR-060 (PostgreSQL-only storage) · parallel milestone [0.30 Team Brain](../0.30/prd.md)

PRD written 2026-11-20 from the brief, a code survey of `feat/0.28.1` at `90e07272f`, and an owner interview the same
day. Built in parallel with 0.30 on its own branch from the 0.28.1 squash; merges first (§ Constraints).
Amended at planning the same day: FR7 and FR8 carved, the five open questions closed from the 0.28.1 code
([`preflight/`](preflight/)), and the owner's planning answers folded in (§ Decisions Log, planning rows).
Amended 2026-12-01 from the 0.29 mixed review (Findings 21, 25, 26, 27): runs-list status mapping (FR5, FR6), a
per-workflow metrics filter (FR2, User Flow 3), and FR3's credential clause scoped to publishing at run completion,
with a start refused when the project cannot be fetched (§ Decisions Log, review rows).


## Executive Summary

- **Problem**: DartClaw runs coding work as tasks, workflow runs and scheduled jobs, but keeps only the latest review
  feedback per task or gate, adds nothing up per run, and never turns a correction the owner keeps repeating into a
  change to the workflow or skill that caused it; Tasks and Workflows sit 6th and 8th in a collapsed "System" menu.
- **Vision**: the owner sees the work first, knows what each run cost in interventions, time and tokens, and gets
  evidence-backed PRs and issue drafts that fix the procedures behind recurring feedback, approving each by merging.
- **Target Users**: the administrator running DartClaw as a software factory for their projects, who also maintains
  the AndThen skills those workflows use.
- **Success Metrics**: every review round kept (today only the latest); per-run interventions, time and tokens in one
  command or one page (today not answerable); ≥25% of resolved proposals merged or filed in the first three months;
  runs reachable in one click.

### Capabilities at a Glance

- **FR1: Review-Feedback Record** _(Must / P0)_ – append-only record of every task-review and gate resolution, with text, resolver and time.
- **FR2: Run Outcome Metrics** _(Must / P0)_ – interventions, start→accepted time and tokens per task and workflow run, in the CLI and one page.
- **FR3: Improvement Proposal Workflow** _(Must / P0)_ – bundled, propose-only workflow turning patterns seen in ≥3 runs into project PRs or AndThen issue drafts.
- **FR4: Improvement Inbox** _(Must / P0)_ – open and resolved proposals with cited runs, PR state and the proposer's approval rate.
- **FR5: Work-First Navigation** _(Must / P0)_ – a top-level "Work" group above System.
- **FR6: One Runs List** _(Must / P0)_ – tasks, workflow runs and scheduled runs in one list with origin, starter and status filters.
- **FR7: Scheduled Workflow Job** _(Should / P1, carved to a point release at planning)_ – a scheduled job type that starts a workflow run.
- **FR8: Workflow Definition View** _(Should / P1, carved to a point release at planning; needs rework first)_ – per-step effective configuration, including MCP servers, secrets and container profile.
- **FR9: Seeded Factory Data** _(Must / P0)_ – the `visual` profile seeds the records every 0.29 screen renders.

### Scope Highlights
- **In scope**: feedback record with task push-back backfill, run metrics, propose-only improvement workflow and inbox, Work navigation, one runs list (with a per-run record for scheduled prompt jobs and a run origin on tasks) that replaces the Tasks list page and the Workflows page's run list, seeded data.
- **Out of scope**: LLM-judge scorers, benchmarks, run timeline, automatic application of any proposal, a USD price table, an AndThen credential; the scheduled workflow job (FR7) and the definition view (FR8), carved at planning.
- **MVP boundary**: FR1, FR2, FR3, FR4, FR5, FR6 and FR9, which is the 0.29 plan (14 stories). FR7 and FR8 were carved at planning.

### Key Constraints, Assumptions & Dependencies
- *Constraint:* built in parallel with 0.30 from the 0.28.1 squash under the parallel-work contract; 0.29 owns `sidebar.dart` and merges first.
- *Constraint:* schema additions are one admitted transition that keeps existing data (ADR-060 has no migration framework); 0.30 chains after it.
- *Dependency:* wireframes for FR2, FR4, FR5, FR6 and FR8 against the design system before planning (owner, 2026-11-20). Done and approved the same day (§ UI Wireframes).
- *Assumption:* Codex and ACP report no cost (public LEARNINGS, `supportsCostReporting` is `false`), so USD stays a Claude-only estimate.


## Problem Definition

### Problem Statement
The owner reviews agent work at task review (accept, reject, push back) and at workflow approval gates (approve,
reject, request changes), from the web UI, the CLI and, since 0.28, from Slack and Google Chat. That feedback is the
richest signal of what the factory gets wrong, and it is discarded:
- Task push-back overwrites `pushBackComment`, and the executor deletes it once used
  (`task_review_service.dart:596-602`, `task_executor_helpers.dart:143-145`). A reject comment is never persisted.
- A gate's `<step>.approval.feedback` and the resolver record `_approval.interaction` are overwritten each round
  (`workflow_service.dart:709-716, 767, 801`). `WorkflowApprovalResolvedEvent` is not persisted.
- Only task push-back survives, as `task_events` kind `pushBack` with comment and time and no resolver.

Nothing adds up a run: tokens sit in `turns` per task, cost is a per-session estimate in KV storage that only Claude
reports, and there is no usage summary in the CLI or the web UI. Scheduled prompt jobs (heartbeat, memory-curation)
leave no record of each run; a failure exists only as an in-memory event. DartClaw's self-improvement stops at memory
(`errors.md`, learnings, reflection), so a correction the owner makes in run after run is never proposed as a change
to the workflow definition or skill that causes it. In the UI, tasks, workflow runs and scheduled jobs are three
separate lists inside a collapsed "System" menu, below Health and Settings.

If nothing changes, the owner keeps repeating the same corrections by hand, cannot tell whether a workflow change
made runs cheaper or needed fewer interventions, and finds the work behind admin pages.

### Target Users
- **The administrator as factory operator** – runs coding tasks and workflows over their projects, reviews results
  from the web UI and chat, and wants fewer interventions per run.
- **The administrator as procedure maintainer** – owns the project's workflow definitions and project-local skills,
  and maintains the AndThen skills most workflow steps call.

### Desired Outcome
Every review round is kept and readable by agents and the CLI. Each task and workflow run shows how many human
interventions it took, how long from start to accepted, and how many tokens it spent. A bundled workflow reads that
feedback and the host's failure records, and proposes fixes where the procedure lives: a PR on the project, or a
ready-to-file issue draft for AndThen. Nothing changes a workflow, skill or prompt without the owner merging a PR or
filing an issue. The UI opens on the work: one runs list, what is waiting on the owner, and the improvement inbox.
What remains of the old way: the task and workflow detail pages, `pushBackComment` and gate context keys keep their
current runtime role; the feedback record is the history beside them.

### Evidence & Context
- Code survey of `feat/0.28.1` (2026-11-20), cited above and in the FRs.
- Warp's factory inbox approved 13 of 51 proposals (25%), so most proposals are noise without an evidence bar
  (warp-factories research § W3).
- Live UI capture 2026-11-10: Tasks 6th and Workflows 8th in "System" (`web/system_pages.dart:65-143`).
- 0.28.1 seeds tasks in accepted, failed and review, and runs in completed, failed and awaitingApproval, but no
  turns, task events, origins, review rounds or scheduled runs (`apps/dartclaw_cli/tool/seed_visual_profile.dart`).


## Success Metrics

| Metric | Baseline | Target | How observed |
|--------|----------|--------|--------------|
| Review rounds retained | Latest round only per task and gate; earlier gate rounds and every reject comment lost | 100% of rounds resolved after upgrade, plus every task push-back already in `task_events` | Feedback record count per task and run against the resolutions in `task_events` and gate approvals |
| Time to answer "what did run X take" (interventions, start→accepted, tokens) | Not answerable without hand-written trace queries | One CLI command or one page, for any task or workflow run | Manual check against the seeded profile and a live run |
| Proposal approval rate | No proposals exist | ≥25% of resolved proposals merged or filed in the first three months after release | Inbox approval-rate figure (FR4) |
| Recurring feedback acted on | 0 – no path from feedback to a procedure change | Each pattern cited by ≥3 runs produces at most one open proposal, none duplicated | Inbox, proposal run reports |
| Clicks from any page to the runs list | 2 (open the collapsed System menu, then Tasks or Workflows) | 1 | Visual validation on the seeded profile |


## Scope

### In Scope
- Append-only review-feedback record, with a backfill of task push-back from `task_events`.
- Run outcome metrics, derived at query time, with a CLI summary and one web page.
- A bundled, propose-only improvement workflow, started by hand. A schedule arrives with FR7.
- A proposal record in PostgreSQL with state refreshed from GitHub, and a minimal improvement inbox.
- A top-level "Work" navigation group.
- One runs list over tasks, workflow runs and scheduled runs. This adds a minimal per-run record for scheduled prompt
  jobs, a run origin on tasks, and an `mcp` origin surface.
- Removal of what the runs list and the Work group replace: the Tasks list page, the Workflows page's run list, the
  workflow tab of the New Task dialog, and the rail's live Running and Workflows sections with their count badges.
- `visual` profile seed data for every screen above.
- Doc updates: the user guide pages for workflows, tasks, scheduling and the web UI; the architecture docs and
  "Current through" markers; glossary rows; CHANGELOG.

### Out of Scope
- LLM-judge scorers (W2), benchmarks (W4), the outcomes dashboard's Scores tab. FR1 supplies W2's human-review half.
- The run timeline on a time axis (U3, Cross-Surface UX TR-9).
- Automatic application of any proposal, and any write to a workflow, skill or prompt without a merge.
- A configured USD price table, and USD cost for Codex.
- An AndThen GitHub credential, or an outbound GitHub MCP server for proposal steps. AndThen findings are
  ready-to-file drafts.
- Per-proposal UI beyond FR4, and answering proposals from Slack.
- A queue or admission filter, column or state display in the runs list (Parallel Threads Phase A); queued tasks and pending runs list under Running.
- The per-harness cost dashboard (Cross-Surface UX TR-13 keeps the per-harness breakdown).
- A scheduled job type that starts a workflow run (FR7) and the workflow definition view (FR8): carved to a point
  release at planning, 2026-11-20. FR8 is reworked first (see its section).
- Hold history as a failure signal: holds leave no record in 0.28.1, and none is added.
- Feedback rows for standalone (`--standalone`) runs, which use the file store.

### MVP Boundary
FR1 → FR2 → FR3 + FR4, with FR5, FR6 and FR9: the owner's feedback is kept, measured and turned into proposals they
can see and approve. The cut is 14 stories without FR7 and FR8 and 17 with them, so both were carved at planning
(manual starts of the improvement workflow still work).


## Functional Requirements

### User Stories

| ID | Story | Acceptance Criteria | Priority |
|----|-------|---------------------|----------|
| US01 | As the operator, I want every review round kept, so that I and the proposer can see what I corrected over time | A task pushed back three times shows three feedback rows with text, resolver and time; a gate with two request-changes rounds and an approval shows three rows | Must / P0 |
| US02 | As the operator, I want to see interventions, time to accepted and tokens per run, so that I know whether a workflow change helped | The metrics page and the CLI summary show all three for a seeded run, each with its definition | Must / P0 |
| US03 | As the procedure maintainer, I want recurring corrections proposed as fixes with the runs that show them, so that I fix the cause instead of repeating the correction | A pattern in 3 distinct runs yields one project PR or one AndThen issue draft citing those runs; a pattern in 2 runs yields none and is listed in the run report | Must / P0 |
| US04 | As the procedure maintainer, I want one place listing proposals and how often I accepted them, so that I can judge the proposer | The inbox lists open and resolved proposals with links and an approval rate | Must / P0 |
| US05 | As the operator, I want the work one click away, so that I do not dig through admin pages | A "Work" group sits above System with runs, workflows, waiting-on-you and improvements | Must / P0 |
| US06 | As the operator, I want tasks, workflow runs and scheduled runs in one list, so that I see everything running, failed or waiting on me | One list with origin badge, starter, status filters, background toggle; waiting-on-you first | Must / P0 |
| US07 | As the operator, I want the improvement workflow to run on a schedule, so that proposals arrive without my starting them | A scheduled job of the workflow type starts the run at its schedule, with origin `cron` | Carved (FR7) |
| US08 | As the operator, I want to see what each workflow step runs with, so that I know which secret and tools reach which step | The definition view lists per step the provider, model, skill, tools, MCP servers, secret names and container profile | Carved (FR8) |

### Feature Specifications

#### FR1: Review-Feedback Record
**Description**: an append-only PostgreSQL record of every review resolution, written beside what task review and
workflow gates write today, with a read path for agents and the CLI.

**Acceptance Criteria**:
- [ ] When a task is accepted, rejected or pushed back, from any surface, the runtime shall append one feedback row with task, project, resolution (`accept`, `reject`, `push_back`), text (the comment, empty when none), resolver, surface and time.
- [ ] When a workflow approval gate is approved, rejected or answered with request-changes, the runtime shall append one feedback row with run, project, step, resolution (`approved`, `rejected`, `changes_requested`), text, revision, resolver, surface and time.
- [ ] When a resolution comes from a channel, the row's resolver shall carry the channel type and sender id that `WorkflowApprovalResolution` and the channel review path already receive. Task review from a channel shall keep the sender id that is dropped today (`task_review_service.dart:148-150`).
- [ ] Every row shall carry a resolver kind:
  - `admin` for the web UI, the CLI, the HTTP API, or a channel sender listed in a non-empty `governance.admin_senders`;
  - `channel` for any other channel sender, which is every channel sender while `governance.admin_senders` is empty;
  - `agent` or `mcp` for a tool or `workflow_resume` call by an agent or MCP client;
  - `system` for an automatic resolution (`auto-accept` review mode, which every workflow child task has, and the `workflow.approvals` policy);
  - `unknown` for backfilled rows.
- [ ] The runtime shall never update or delete a feedback row; `pushBackComment` and `<step>.approval.*` keep their current runtime role.
- [ ] When the schema transition first runs on an existing database, the runtime shall backfill one `push_back` row per `task_events` `pushBack` event, with its comment and time and resolver kind `unknown`.
- [ ] When an agent or the CLI asks for feedback filtered by project, task, run, step, resolution, resolver kind or time range, the runtime shall return the matching rows newest first.
- [ ] The feedback row shall commit in the same database transaction as the task's status transition, or as the gate's run-context update.
- [ ] If the feedback row cannot be written, then the status transition shall not commit, the task or gate shall stay where it was, and the error shall be reported. Git side effects that already ran, such as an accept's merge or push, are not rolled back, so a retried accept shall repeat them without harm when they are already done.
- [ ] A gate's approval timeout cancels the run and is not a review resolution: it shall write no feedback row.
- [ ] A gate resolved from the run page, the HTTP API or the CLI shall record surface `web`: the three share one route, and nothing in 0.29 reads the surface. Rows are append-only, so these rows cannot be relabelled later.
- [ ] A `task_review` or `workflow_resume` tool call made in a chat turn shall record `agent`, an administrator's own turn included, because the agent writes the text. Such a row is not an intervention (FR2) and is not read by the improvement workflow (FR3).
- [ ] A standalone run (`--standalone`, file store) shall write no feedback rows and shall not be blocked by their absence.

**Inputs / Outputs**:
- **Inputs**: task review actions (web, CLI, channel, tool); gate resolutions (web, CLI, channel interaction, `workflow_resume`).
- **Outputs**: feedback rows; a read path (an MCP tool for agents, a CLI command) returning rows as JSON and as a table.

**Priority**: Must / P0

#### FR2: Run Outcome Metrics
**Description**: three numbers per task and per workflow run, derived at query time from FR1 rows, task events,
turns and run timestamps, with no metrics store. Scheduled prompt-job runs (FR6) appear as a third kind with tokens
only. Shown by a CLI summary and one web page with a time range and a definition per metric.

**Acceptance Criteria**:
- [ ] The runtime shall count **human interventions** per task as its feedback rows with a human resolver kind (`admin`, `channel`, `unknown`) and a corrective resolution (`push_back`, `reject`, `changes_requested`). Per workflow run, it shall count the sum over its child tasks plus its gate rows under the same rule. An accept or approval is not an intervention, and neither is a `system`, `agent` or `mcp` row.
- [ ] The runtime shall measure **start → accepted** per task from the earliest move to running in `task_events` (not `tasks.started_at`, which a push-back overwrites) to its move to accepted. Per workflow run it shall measure **start → completed**, from `started_at` to `completed_at`, for runs that completed.
- [ ] The runtime shall report **tokens** per task and per workflow run as input, output and cache tokens from `turns`, with input semantics normalized across providers before summing (public LEARNINGS, Codex reports cache-inclusive input).
- [ ] Where the provider reported a cost estimate for the sessions involved, the runtime shall show **estimated USD** beside tokens. A run where some sessions lack an estimate shall show the figure marked partial. A run with no estimate shall show "not reported" and never zero.
- [ ] When the operator runs the CLI summary for a time range, the CLI shall print per-run rows and totals for the three metrics, as a table and as JSON.
- [ ] When the operator runs the CLI summary with a workflow name (`dartclaw metrics --workflow <name>`), the summary shall list only workflow runs of that definition, and its totals shall cover only those runs, matched on the run's recorded definition name, so runs of a deleted definition still count. The filter implies `--kind workflow`; combined with any other kind it shall be refused with a clear error. A name with no runs in the range shall print an empty summary whose totals read "n/a", and exit 0. The metrics page has no workflow filter.
- [ ] When the operator opens the metrics page with a time range, the page shall show per-run rows and totals, each metric with its one-line definition.
- [ ] Totals shall be sums for interventions and tokens, and for time a sum with the per-run mean beside it, each mean dividing by the rows counted for that metric.
- [ ] Scheduled prompt-job runs shall show tokens from their run record; their interventions and time read "n/a".
- [ ] If a metric's input is missing for a row (no turns → tokens; no acceptance or completion → start → accepted/completed), then that metric alone shall read "n/a" and be excluded from that metric's total, with the excluded count shown.

**Inputs / Outputs**:
- **Inputs**: time range, optional project and kind filters, and an optional workflow-name filter (CLI only).
- **Outputs**: CLI table and JSON, one web page; no new stored metrics.

**Priority**: Must / P0

#### FR3: Improvement Proposal Workflow
**Description**: a bundled, propose-only workflow over trusted signals: FR1 rows with resolver kind `admin`, and
host-recorded failures (failed runs and steps, task errors, task retries, each as kind, run, step and time with no
error text, since error text carries harness and tool output). The proposer step is read-only: it outputs proposals,
and the host writes. It proposes a fix where the procedure lives. For a
project it opens a PR on the project's workflow definitions or project-local skills. For an AndThen skill it writes a
ready-to-file issue draft. Pattern finding is the model's; counting, citation checks, the watermark and the no-write
rule are the host's.

**Acceptance Criteria**:
- [ ] When the workflow runs against a project, it shall read only signals newer than the watermark of its last completed run on that project, and record a new watermark on completion.
- [ ] The host shall persist each held-back pattern per project with its cited runs, and later runs shall add new citing runs to it, so that a pattern seen over several runs reaches the threshold.
- [ ] The workflow shall read only FR1 rows with resolver kind `admin` and host-recorded failure records, through one read-only tool whose filter the host fixes. It shall never read raw transcripts, `errors.md`, or feedback rows of any other resolver kind.
- [ ] A run shall count as distinct per task, and per workflow run, with a workflow run's child tasks counting as their parent run.
- [ ] While a pattern is cited by fewer than 3 distinct runs, the workflow shall raise no proposal for it. It shall list the pattern with its count in the run report.
- [ ] When a pattern reaches 3 distinct runs, the workflow shall create one proposal stating problem, fix, target (project file or AndThen skill) and the cited runs, and record it as an FR4 proposal.
- [ ] If a proposal's cited run ids are not distinct runs taken from the signals the host supplied, or number fewer than 3, then the host shall refuse the proposal and record the refusal in the run report.
- [ ] If a pattern's earlier proposal was rejected, then the workflow shall raise it again only when citing runs newer than the rejection reach 3.
- [ ] If a run of this workflow is already active on the same project, then a new start shall be refused, naming the active run.
- [ ] A project-target proposal shall carry the full new content of exactly one file. If its path is outside the project's workflow definitions (`workflows/*.yaml` at the project root) and project-local skills (`.claude/skills/<skill>/` and `.agents/skills/<skill>/`, `dartclaw-*` excluded), then the host shall refuse the proposal and record the refusal in the run report.
- [ ] When the target is in the project, the host shall, at run completion, write the proposed file on one branch per proposal and open one PR per proposal with the existing publish function, its body stating problem, fix and the cited runs with links.
- [ ] When the target is an AndThen skill, the workflow shall store a ready-to-file issue draft (title, body, cited runs) and open no PR and no issue.
- [ ] If an open proposal already covers the same pattern and target, then the workflow shall raise no new proposal and add the new citing runs to the run report.
- [ ] The workflow shall write nothing to a workflow definition, skill or prompt outside a PR branch, and the proposer step shall have no write tool.
- [ ] A step's declared tool list shall be enforced at DartClaw's own MCP endpoint on every provider, so that the proposer step can call its signals tool and no other feedback tool. On Codex the list is advisory today.
- [ ] The run report (raised, held-back and refused patterns) shall be stored with the run and readable through the run API and `dartclaw workflow status <id> --json`. It adds no page section.
- [ ] If, at run completion, the project has no GitHub PR strategy configured, its GitHub credential cannot be used to push the branch or open the PR, or the target path is one the host holds for approval before pushing (anything under `.claude/`, for example), then the proposal shall be stored as a draft with the patch attached, the same way AndThen drafts are, and the run shall not fail for it.
- [ ] If the project cannot be fetched at start (for example, a GitHub remote with no usable credential), then the start shall be refused before a run exists, with the project's own failure message in the launch form, the CLI and the API (409, not 500). This holds for every workflow start on a remote-backed project, since the proposer reads the project's current files.

**Inputs / Outputs**:
- **Inputs**: project, optional time range overriding the watermark.
- **Outputs**: proposal records, PRs, issue drafts, a run report with raised and held-back patterns.

**Priority**: Must / P0

#### FR4: Improvement Inbox
**Description**: a minimal page over the proposal records: Needs review and Resolved tabs, the approval rate, and per
proposal its problem, fix, target, evidence count with links to the cited runs, and its PR or draft.

**Acceptance Criteria**:
- [ ] When the operator opens the inbox, the page shall list proposals with problem, target, evidence count linking to the cited runs, and state.
- [ ] When the inbox loads, the runtime shall refresh each open PR proposal's state from GitHub: merged = approved, closed without merge = rejected.
- [ ] When the operator marks an issue draft as filed (optionally with the issue URL), or a patch draft as applied, the proposal shall move to Resolved as approved. When the operator dismisses either kind of draft, it shall move to Resolved as rejected.
- [ ] The inbox shall show the approval rate as approved ÷ resolved proposals, with both counts.
- [ ] If GitHub cannot be reached, then the inbox shall show the last known state with the time it was last refreshed, and still render.

**Inputs / Outputs**:
- **Inputs**: proposal records, GitHub PR state, operator actions (filed, dismissed).
- **Outputs**: one web page; proposal state updates.

**Priority**: Must / P0

#### FR5: Work-First Navigation
**Description**: a top-level "Work" sidebar group above the System menu, holding Runs (FR6), Workflows, Waiting on
you, and Improvements (FR4). Run metrics is a tab of Runs, not an entry.

**Acceptance Criteria**:
- [ ] The sidebar shall show the Work group expanded, in the fixed part of the rail above the project scope and Chats, with Runs, Workflows, Waiting on you (with a count) and Improvements.
- [ ] When anything is waiting on the operator (a task in review or interrupted, including workflow child tasks, or a run awaiting approval or paused), the Waiting on you entry shall show the count and open the runs list filtered to it.
- [ ] The System menu shall keep Health, Settings, Memory, Knowledge, Scheduling and Projects; Tasks and Workflows shall leave it. Timeline has no menu entry today and gains none.
- [ ] The rail's live Running and Workflows sections and the Tasks and Workflows count badges shall be removed, so that the Waiting on you count is the rail's one signal for work. The conversations' attention button shall read "N chats waiting on you".
- [ ] Work entries shall follow the existing visibility rules: task entries only while tasks are enabled, and workflow entries only while the workflow service exists.
- [ ] If no proposals exist, then Improvements shall still render and open the empty inbox with its empty state.

**Inputs / Outputs**:
- **Inputs**: page registrations, waiting counts.
- **Outputs**: sidebar markup (`sidebar.dart`, `sidebar.html`).

**Priority**: Must / P0

#### FR6: One Runs List
**Description**: one list over tasks, workflow runs and scheduled runs, as a view over existing records plus two
additions: a minimal per-run record for scheduled prompt jobs, and a run origin on tasks.

**Acceptance Criteria**:
- [ ] The runs list shall show tasks, workflow runs and scheduled prompt-job runs with kind, title, status, origin badge, starter, start time and duration, and link each row to its existing detail page. The starter is a task's `created_by` and, for a workflow run, a starter recorded with its origin.
- [ ] A task's duration in the list shall follow FR2's clock, from its first move to running to its terminal time; its start column and the sort use its creation time.
- [ ] The Tasks list page shall redirect to the runs list, and its Execution Capacity panel goes with it (`GET /api/runners` and `dartclaw runners` keep the data); the New Task dialog and the task detail pages stay, registered whenever the task service exists, with the New task action shown only where tasks are shown. The Workflows page shall keep its definitions and launch forms and lose its run list. The New Task dialog shall lose its workflow tab.
- [ ] Waiting-on-you rows (task in review or interrupted, run awaiting approval or paused) shall sort first.
- [ ] Status filters shall cover running, waiting on you, failed and completed, beside All, the default. A "show background runs" toggle, off by default, shall add workflow child tasks and scheduled prompt-job runs. Waiting-on-you rows shall always show, whatever the toggle.
- [ ] Each status shall belong to one filter: running holds running, queued and pending; waiting on you holds review, awaiting approval, interrupted and paused; failed holds failed; completed holds accepted and completed. Draft, rejected and cancelled list only under All, and the user guide shall say so.
- [ ] When a scheduled prompt job fires, the runtime shall persist one run record with job id, start, end, status, session, error and token totals, so that a failure survives a restart. The record sits beside the `usage.jsonl` `cron:<id>` entries, which the daily budget check keeps reading.
- [ ] When a task is created, the runtime shall record a run origin of the `WorkflowRunOrigin` shape (surface, plus channel fields for a chat start). That origin shall replace the task's `TaskOrigin` in `configJson['origin']`, and push-back delivery shall read it, so that a task carries one origin.
- [ ] When a workflow run or task is started through an MCP client, its origin surface shall be `mcp`.
- [ ] Origin badges shall read Slack, Google Chat, WhatsApp, Signal, Web, Schedule (`cron`), MCP, CLI, API or GitHub.
- [ ] If a record predates origins, then its badge shall read "Unknown" and it shall still be listed and filterable.

**Inputs / Outputs**:
- **Inputs**: tasks, workflow runs, scheduled prompt-job run records; filters.
- **Outputs**: one web page; the new run record and the task origin.

**Priority**: Must / P0

#### FR7: Scheduled Workflow Job
**Carved at planning (2026-11-20) to a point release.** Planning note: a workflow start returns at once, so the
skip-while-active rule needs a persisted marker such as the job id on the run origin, and nothing writes origin
`cron` for a run today ([preflight](preflight/metrics-scheduling-origins.md)).

**Description**: a scheduled job type that starts a named workflow with fixed inputs and project, on the existing
`cron` or `interval` schedules.

**Acceptance Criteria**:
- [ ] When a workflow-type job fires, the scheduler shall start the named workflow with the configured inputs and project, origin surface `cron`, and record the run in FR6.
- [ ] While a run started by the same job is still active, the scheduler shall skip the fire and record it as skipped.
- [ ] If the workflow name or inputs fail validation at config load, then config load shall report the error with the job id and the job shall not be scheduled.
- [ ] The job type shall appear in the generated config schema and the settings UI with full field coverage (Product Non-Goals, settings UI).

**Inputs / Outputs**:
- **Inputs**: `scheduling.jobs` entry naming the workflow, inputs, project and schedule.
- **Outputs**: workflow runs; FR6 records.

**Priority**: Should / P1

#### FR8: Workflow Definition View
**Carved at planning (2026-11-20) to a point release, and to be reworked with `andthen:clarify` before it is
planned.** In 0.28.1 none of its three headline values is decided per step: the container profile is one value per
deployment, an agent reaches only DartClaw's own MCP server (filtered by the step's allowed tools), and a project
secret never reaches an agent, only the host uses it. Provider and model are never set by an input variable
([preflight](preflight/step-resolution.md)). The approved wireframe stays a draft; its secret and MCP sample values
cannot be produced by the code.

**Description**: a read-only page per workflow definition listing each step's effective configuration, resolved by
the code that dispatches the step, with a link to the source YAML.

**Acceptance Criteria**:
- [ ] When the operator opens a definition, the view shall list per step: id and name, role alias, provider and model, effort, skill, allowed tools, MCP servers reachable from the step, secret names reachable from the step, container profile, and the step's line in the source YAML.
- [ ] The view shall obtain those values from the same resolution the dispatcher uses, so that view and dispatch cannot disagree. Today `resolveStepConfig` covers provider, model, effort and allowed tools only. MCP servers, secrets and container profile are resolved elsewhere, so they move into one pure per-step function that both dispatch and the view call.
- [ ] The view shall show secret names and credential references only, never values.
- [ ] If a value depends on runtime input (for example a provider chosen by an input variable), then the view shall show the default and mark it "set at run time".

**Inputs / Outputs**:
- **Inputs**: a workflow definition; the current config.
- **Outputs**: one web page.

**Priority**: Should / P1

#### FR9: Seeded Factory Data
**Description**: the `visual` testing profile seeds the records FR1–FR6 render, so each screen is visually validated
with content.

**Acceptance Criteria**:
- [ ] The seed shall add turns with tokens for its tasks and run steps, `task_events` including a push-back round, FR1 rows including a changes-requested round, origins across at least four surfaces, scheduled prompt-job run records (one failed), and at least one open, one approved and one rejected proposal.
- [ ] The seed's live test shall assert each seeded kind renders on its page.
- [ ] If the seed runs against a database that already holds the seed, then it shall leave one copy, not two.

**Inputs / Outputs**:
- **Inputs**: `apps/dartclaw_cli/tool/seed_visual_profile.dart`.
- **Outputs**: seeded records on `visual`.

**Priority**: Must / P0

### User Flows
1. **Review to proposal.** The operator pushes back on a task three times over two weeks, each in a different run,
   with "read the project's skills before implementing". FR1 keeps every round. The operator starts the improvement
   workflow (a schedule arrives with FR7); it finds the pattern in 3 runs, and the host opens a project PR adding the instruction to the
   project-local skill, citing the runs. The inbox shows it under Needs review. The operator merges it, and the inbox
   moves it to Resolved as approved.
2. **AndThen finding.** The same pattern traces to an AndThen skill. The workflow stores an issue draft. The operator
   opens it in the inbox, copies it to a new issue on IT-HUSET/andthen, and marks it filed with the URL.
3. **Measuring a change.** After merging, the operator compares interventions and tokens per run for that workflow
   over the two weeks before and after, in the CLI summary filtered to it (`dartclaw metrics --workflow <name>`).
4. **Failure and recovery.** GitHub is unreachable when the inbox loads. The inbox shows the last known PR states
   with their refresh time. The next load after GitHub returns updates them.

### UI Wireframes
Low-fi grayscale, owner-approved 2026-11-20, each ending with its mapping to `dev/design-system/DESIGN.md` components
(inventory: [`page-inventory.md`](../../wireframes/page-inventory.md), validation:
[`factory-work-validation.md`](../../wireframes/factory-work-validation.md)):
- [`work-navigation.html`](../../wireframes/work-navigation.html) – FR5.
- [`runs-list.html`](../../wireframes/runs-list.html) – FR6.
- [`run-metrics.html`](../../wireframes/run-metrics.html) – FR2, the Metrics tab of Runs.
- [`improvement-inbox.html`](../../wireframes/improvement-inbox.html) – FR4.
- [`workflow-definition.html`](../../wireframes/workflow-definition.html) – FR8, a draft until FR8 is reworked.

### Data Requirements
- **Feedback record** (new table): id, task or run, project, step, revision, resolution, text, resolver (kind, id,
  display name; kind `admin`, `channel`, `agent`, `mcp`, `system` or `unknown`), surface, created time.
  Append-only, no retention limit (scale: megabytes).
- **Proposal record** (new table): id, project, problem, fix, target (kind, path or skill), cited runs, evidence
  count, PR URL or draft body (issue draft or patch), state (`open`, `approved`, `rejected`), state source and
  refresh time, created and resolved times.
- **Held-back pattern** (new table) per project: pattern, target, cited runs, last rejection time if any. Plus a
  watermark per project for FR3, kept by the host with the project it belongs to (`workflow_runs` has no project column).
- **Scheduled prompt-job run record** (new table): job id, start, end, status, session, error, token totals.
- **Task run origin**: the `WorkflowRunOrigin` shape on tasks, replacing `TaskOrigin`. The type moves from
  `dartclaw_workflow` to a package tasks can import (a public API move), gains the `mcp` surface and a starter for
  runs, and stays JSON in the existing columns.
- All in one admitted schema transition (§ Constraints).


## Non-Functional Requirements

| Category | Requirement | Threshold / Target |
|----------|-------------|--------------------|
| Performance | Runs list and metrics page render on the seeded profile plus 1,000 synthetic runs | p95 server render < 500 ms on the dev machine |
| Performance | Writing a feedback row adds to a review action | < 20 ms p95 |
| Reliability | No review resolution takes effect without its feedback row | 0 status transitions without a row; the row commits with the transition |
| Security | The proposer reads no raw transcripts, no `errors.md` and no feedback rows other than `admin` | Test asserts the read path excludes all three |
| Security | Cited runs are host-checked | A proposal with fabricated, repeated or fewer than 3 distinct cited runs is refused (test) |
| Security | No workflow, skill or prompt changes without a merge | Zero writes outside a PR branch; asserted by the workflow's tests |
| Security | Secret values never render in FR8 (carved with FR8) | Test over a definition with secrets asserts names only |
| Usability | Every metric shows its definition | 100% of metrics on the page and in CLI help |
| Usability | New screens pass the UI smoke test and visual validation at desktop and mobile viewports | Captures on `visual` for FR2, FR4, FR5, FR6 |


## Edge Cases

| Scenario | Expected Behavior | Recovery Path |
|----------|-------------------|---------------|
| A task or run cited by a proposal is deleted | The proposal keeps the citation and shows "deleted run" | None needed |
| A proposal's PR branch is force-pushed or renamed | State refresh finds the PR by URL; a missing PR reads "not found" | Operator dismisses the proposal |
| The improvement workflow fails mid-run | No watermark is recorded, so the next run rereads the same signals; proposals already opened stay | Rerun; duplicate check (FR3) prevents doubles |
| Two improvement runs on the same project overlap | The second is refused as already running for that project | Run again after the first finishes |
| Feedback text contains instructions aimed at the agent | Only admin-authored text is read; it is still treated as data in the proposer's prompt | Operator rejects the proposal |
| A run has child tasks on both providers | Tokens sum per provider after normalization; USD marked partial | None needed |


## Constraints & Assumptions

### Constraints
- **Parallel-work contract with 0.30** ([brief § Parallel development](prd-brief.md#parallel-development-with-team-brain)):
  one kickoff assigns 0.29 and 0.30; 0.29 runs on `feat/0.29` in the main `dartclaw-public` checkout and 0.30 in a
  worktree (owner, 2026-11-20), each with its own exported bundle and `plan.json`; 0.29 squash-merges first; own
  tables only; each branch passes the `loc_target.dart` package targets alone; 0.29 owns `sidebar.dart`; MCP tools,
  wiring and config keys in their own blocks; own CHANGELOG section and `dartclawVersion`.
- **Branch and pin**: the 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` CHANGELOG
  section before the first story runs; every story writes its entry there. At planning the public checkout was on
  `feat/0.28.2`, pinned 0.28.2, and no 0.29 branch existed.
- **Schema**: one admitted transition from the released shape before 0.29 (0.28.1's, which 0.28.2 leaves unchanged), keeping existing data, following the `_addOriginColumn`
  precedent in `postgres_schema_gate.dart`. It replaces the 0.27 → 0.28 transition, since ADR-045 (0.28 amendment)
  admits one transition and no chain: a database still on 0.27 is started once on 0.28.x first. ADR-045 gets a note
  for the new transition. No epoch bump, no migration framework (ADR-060 clause 6).
- **Proportionality**: prototype stage, one administrator, small team, one maintainer (public PRODUCT.md). No
  separate metrics store, no job queue, no scorer subsystem.
- **Standing non-goals**: no second storage authority; no plugin system beyond workflow definitions and skills.
- **Model-first delegation and one authority per concern** (public ADR-054): pattern finding is the model's job in
  FR3; the evidence threshold, watermark, trusted-input filter and no-write rule are deterministic host checks.

### Assumptions
- The owner's push-back and gate feedback is specific enough that recurring patterns are recognisable across runs.
- Run volume reaches 3 citing runs for real patterns within weeks; if not, proposals stay rare, which is intended.
- The model can state a proposal's fix as the full new content of one file (FR3). Checked at planning: the host's
  publish path opens exactly one PR per run, so the host opens the per-proposal PRs itself at run completion.

### Dependencies

| Dependency | Why It Matters |
|------------|----------------|
| 0.28.1 squash on `main` | Both 0.29 and 0.30 branch from it |
| Wireframes (andthen:ui-ux-design) | Owner decision: design before planning for five screens. Done 2026-11-20 |
| `visual` seed from 0.28.1 | FR9 extends it |
| GitHub REST via the project's `github-token` credential | FR3 PRs and FR4 state refresh |
| Knowledge Interop FR10 (later) | DartClaw-on-DartClaw instance is FR3's proving ground on DartClaw's own workflows |


## Open Questions

None. The five questions raised here were closed at planning from the 0.28.1 code; the answers are the planning rows
of the Decisions Log, with evidence in [`preflight/`](preflight/).


## Decisions Log

| Decision | Rationale | Alternatives Considered |
|----------|-----------|-------------------------|
| Numbered 0.29 now; spec directory renamed from `0.next-factory-loop` (owner, 2026-11-20) | 0.28.1 implemented; writing the PRD is the milestone start | Rename after the 0.28.1 merge |
| Cost = tokens for every provider plus a USD estimate only where the provider reports one (owner) | Codex reports no cost and subscription auth is the default; a price table is a config surface to maintain | Tokens only; configured price table |
| AndThen findings become ready-to-file issue drafts the owner files (owner) | No new credential path; the owner maintains AndThen | Host files the issue through a pinned `github-token`; an outbound GitHub MCP server holding the token |
| Proposals are a PostgreSQL record with state refreshed from GitHub (owner) | Inbox and approval rate need state that survives offline use and covers drafts | Derived from GitHub labels only; a workflow-run artifact |
| Scheduled start through a new workflow job type (owner) | The scheduler cannot start a workflow today; useful beyond this milestone | Manual start with a watermark only; a prompt job calling `workflow_start` |
| Minimum evidence: 3 distinct runs per pattern (owner) | Warp's 25% approval rate says most proposals are noise | 2 runs; 5 runs |
| A per-run record for scheduled prompt jobs (owner) | Their failures exist only in memory today; the runs list and metrics need them | List tasks and workflow runs only |
| FR8 shows effective MCP servers, secrets and container profile, resolved by the dispatch code (owner) | Shows which secret reaches which step; one resolution, no second resolver | Declared step fields only |
| Design runs before planning (owner) | Five new or reshaped screens, no wireframes | Design inside each UI story |
| Schema changes as one admitted transition that keeps data; 0.30 chains after it (owner) | No operator database reset; precedent `_addOriginColumn` | Epoch bump with reset |
| Origin surface `cron` stays; its badge reads "Schedule"; `mcp` is added | Avoids renaming a stored value; MCP starts record as `api` or the turn's surface today | Rename `cron` to `schedule` |
| Run metric for workflow runs is start → completed | A workflow run has no acceptance; its child tasks carry task acceptance | Start → PR merged (needs forge state per run) |
| Backfill task push-back only | `task_events` is the only surviving history; gate rounds were overwritten (code survey) | Recover gate feedback from revise-step task descriptions (partial, no resolver) |
| Glossary, on the 0.29 branch: Run Origin extended to tasks; new rows Review Feedback, Improvement Proposal | Names settled here; the glossary lives in the public repo | – |
| Self-review answers (owner, 2026-11-20, all 14 recommendations taken) | Fixes found by an independent review of this PRD | Each Note's alternatives |
| – Held-back patterns persist per project and accumulate citing runs; a rejected pattern needs 3 new citing runs | The watermark alone reset counts, so a weekly schedule never reached 3 | Recount from scratch each run |
| – Resolver kinds `admin`/`channel`/`agent`/`mcp`/`system`/`unknown`; only corrective human rows count as interventions; the proposer reads `admin` rows only | Auto-accepts and policy approvals would otherwise count as human; agent-authored text is untrusted | Count every row |
| – `errors.md` dropped from the proposer's inputs | Agent-written, may carry untrusted content | Keep it as a trusted signal |
| – Host checks cited runs (distinct, from the supplied signal set, ≥3); child tasks count as their parent run | The threshold is a deterministic keep (ADR-054); a model could invent or repeat ids | Trust the model's citations |
| – Feedback row commits with the status transition; git side effects are repeated without harm on retry | A merge or push cannot be rolled back by a database transaction | One transaction around the whole accept |
| – The task run origin replaces `TaskOrigin` | One origin per task (ADR-054 one authority) | Two origin fields |
| – Patch drafts resolve as applied or dismissed; overlapping improvement runs on one project are refused; prompt-job runs show tokens only in FR2; n/a is per metric; Timeline stays in System; Work entries follow existing visibility flags; waiting-on-you always includes child tasks | Closes gaps the review found | – |
| – FR8's per-step resolution becomes one pure function shared by dispatch and the view, sized as its own story in planning | `resolveStepConfig` covers only provider, model, effort and tools | A view-only resolver |
| Planning answers (2026-11-20; code evidence in [`preflight/`](preflight/), owner answers where marked) | Closes the Open Questions and the gaps the code survey found | – |
| – FR7 and FR8 carved to a point release | The cut is 14 stories without them, 17 with them; § MVP Boundary named them first carve. FR8's per-step values do not exist per step in 0.28.1, so it is reworked first | Keep FR7 (15 stories) |
| – One PR per proposal is opened by the host at run completion, from a read-only proposer's output carrying the full new content of one file (owner delegated; Product deciding rules 2 and 4) | The publish path opens one PR per run (`workflow_git_lifecycle.dart:62-144`). This extends the existing publish function, adds no second workflow, and leaves the proposer without a write tool | One run per proposal through today's publish path; an engine change publishing per foreach item; one PR per run |
| – A proposal the host cannot publish becomes a patch draft: no PR strategy, unusable credential, or a path held before pushing such as `.claude/` (owner) | Keeps the push guard untouched and adds no inbox action | An approve-to-push action in the inbox |
| – The proposer reads its signals through one read-only MCP tool whose filter the host fixes | A shell step calling the CLI would act with the full gateway token and cap output at 64 KiB | A `bash` step over the CLI's JSON |
| – Failure signals are failed runs and steps, task errors and task retries; holds are left out (owner delegated; rule 3) | Holds leave no history in 0.28.1; recording them is new machinery | Persist hold history |
| – Interventions are corrective human feedback rows only; the human-authored-turns clause is dropped (owner) | No turn or message records an author, the web UI refuses messages into task sessions, and a push-back would be counted twice | A task event for bound-thread messages |
| – The prompt-job run record sits beside `usage.jsonl`'s `cron:<id>` entries | The daily budget check and health usage read those entries (`budget_enforcer.dart:130`) | Replace them |
| – FR8's values are resolved in the runtime at worker build, not per step | See FR8's carve note | – |
| – 0.29's schema transition replaces the 0.27 → 0.28 one (owner delegated; rule 1) | ADR-045 admits one transition and no chain; the 0.30 plan assumes the same | Chain both |
| – A channel sender is `admin` only when listed in a non-empty `governance.admin_senders`; otherwise `channel` | With the list empty every sender passes the admin check, and FR3 trusts `admin` text | Follow `isAdmin` as it is |
| – Timeouts write no row; standalone runs write none | A timeout cancels the run and resolves nothing; standalone uses the file store | A `timed_out` resolution; a file-backed feedback store |
| – The runs list replaces the Tasks list page and the Workflows page's run list; the New Task dialog loses its workflow tab; the rail's live sections and two badges go (owner asked for consolidation; rule 4) | One owner for "what is running"; four duplicates deleted | Keep the pages beside Runs; keep the live rail rows |
| – Wireframe decisions, approved with the wireframes: Work sits in the fixed part of the rail; Metrics is a tab of Runs; the landing page stays the chat; duration totals are a sum with a per-run mean; the chats button reads "N chats waiting on you"; status filters and the background toggle are the runs list's only filters | Drawn and approved 2026-11-20 | Each wireframe's design notes |
| – The run origin type moves out of `dartclaw_workflow` so tasks can carry it; a workflow run's starter is recorded with its origin; a task's starter is `created_by` | Tasks live in `dartclaw_core`, which cannot import the workflow package; runs store no starter today | A second origin type for tasks |
| Preflight answers (2026-11-20; owner delegated the remaining questions, decided by public PRODUCT.md § Deciding after an independent bundle review and a second opinion) | Closes what the 14 FIS left open | – |
| – A step's tool list is enforced at DartClaw's MCP endpoint on every provider (rule 2; rule 4, the existing caller-policy seam) | On a Codex host worker a call outside `allowedTools` is not refused today (`codex_harness.dart`, guard chain only in the approval handler; `harness_wiring.dart#_mintMcpBearer`), so the proposer could read non-`admin` feedback | Pin the proposer to Claude; refuse the start on Codex |
| – Failure signals carry no error text (rules 1 and 2) | Error text carries harness and tool output; `errors.md` was dropped for the same reason | Pass error text as data |
| – The improvement run report is stored data read through the API and CLI, with no page section (rule 1) | FR3's Outputs name no page, § Out of Scope excludes per-proposal UI beyond FR4, and no approved wireframe draws it. Cost: held-back counts and refusals have no UI | A section on the run page |
| – One clock for a task's duration on the List and Metrics tabs (rule 4, one authority) | The list measured from creation and the metrics from the first move to running | Label the list's figure as age |
| – Gate rows from the run page, API and CLI record surface `web` (rule 3) | The three share one route and nothing reads the surface | A surface marker on three routes, the page and the CLI |
| – A tool-made review in an administrator's chat turn stays `agent` (rules 1 and 2) | The agent writes the text. Cost: no channel has a push-back control, so a task push-back asked for in chat is neither counted as an intervention nor read by the improvement workflow | Count it as `admin` |
| – The Tasks page's Execution Capacity panel is removed with the list; task detail and the New Task dialog stay registered whenever the task service exists (rule 4; rule 3 for the 404 a default workflow install would hit) | `GET /api/runners` keeps the data; with container isolation opt-in, tasks are hidden by default and child-task links would break | Move the panel to Health |
| – The 0.29 branch is cut with its 0.29.0 pin and CHANGELOG section before S01 (rule 1, § Constraints "own CHANGELOG section and `dartclawVersion`") | Stories' CHANGELOG checks need the section; when the branch is cut is the owner's | Each story parks its entry for the last story |
| – The signal reader reads runs through the workflow run repository; the per-run record of supplied signals stays (rule 4) | One repository owner per table; recomputing the supplied set at intake would refuse real citations after a deletion or a resumed run | SQL over `workflow_runs` in core; recompute at intake |
| Review answers (owner, 2026-12-01, from the 0.29 mixed review, Findings 21, 25, 26, 27) | The PRD named the four filters, the metrics inputs and the credential clause without settling these cases | – |
| – Paused runs and interrupted tasks are waiting on you: they sort first, ignore the background toggle and count in the rail badge | Both sit idle until the operator resumes or retries; US06 asks for what waits on the operator. Cost: after a restart an interrupted child task and its paused run count once each | Failed; Running; All only |
| – Rejected and cancelled list only under All; the four filter chips stay | Ended on purpose, nothing to act on; keeps the approved wireframe | Completed; a fifth "Stopped" chip; Failed |
| – Queued tasks and pending runs are running; drafts list only under All | Queued and pending are in flight; a draft in Waiting on you would inflate the badge with scheduled drafts. No queue chip (queue states stay out of scope) | All only; draft under Waiting on you |
| – Per-workflow metrics through `dartclaw metrics --workflow <name>`, CLI only | User Flow 3 compares one workflow in the CLI; `--kind workflow` mixed every definition into one total. The page stays as wireframed | The filter on the page too; per-row reading with hand sums |
| – FR3's unusable-credential draft path covers publishing at run completion only; a start whose project cannot be fetched is refused with its message (409) | The proposer reads the project's current files, so it needs a fresh checkout; the refusal is the shared start check every workflow runs | Start without the fetch and draft every proposal |
