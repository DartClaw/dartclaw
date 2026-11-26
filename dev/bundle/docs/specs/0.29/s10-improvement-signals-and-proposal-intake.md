# S10: Improvement Signals and Proposal Intake

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S10

## Feature Overview and Goal

**Intent**: The improvement workflow may only turn the owner's own corrections into proposals, and a model left to cite and count its own evidence could invent, repeat or under-count runs. This story builds the host side that makes the evidence bar hold whatever the model writes: one read path over trusted signals whose filter the host fixes, and an intake that decides which proposals stand. Story S11's workflow, the publish step and story S12's inbox all build on it.

**Expected Outcomes**:

- [OC01] For one project, the proposer gets only the owner's `admin` feedback and the host-recorded failures newer than the last completed improvement run there, through one tool it cannot widen. The host remembers which runs those signals came from.
- [OC02] A proposal stands only when the host finds at least 3 distinct runs behind it, all taken from the signals supplied to that run. Patterns below the bar are held back and grow across later runs. An open proposal blocks a duplicate, and a rejected pattern returns only on 3 newer runs. Every refusal and held-back pattern is reported, and the watermark moves only when a run completes.
- [OC03] A stored proposal keeps its pull request or draft, its state, where that state comes from, when it was last refreshed, and when it was resolved. Story S11 records publication through it, and story S12 records resolution.
- [OC04] The `visual` profile holds one open, one approved and one rejected proposal.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout, so read each one relative to that root. Proof and Verify targets are public-root-relative. Paths starting `docs/` are private and arrive in the exported bundle under `dev/bundle/docs/`. The preflight notes cite code at `7f3b80fba` (v0.28.1), so read by symbol.

- `docs/specs/0.29/plan.json` – the `sharedDecisions` "Proposal record and intake", "One admitted schema transition", "One feedback writer and the resolver kinds", "Seed ownership", "A step's tool list is enforced at DartClaw's MCP endpoint" and "Impact ledger, merge rules and checkout" bind this story. This FIS fixes the names the first one asks for (§ Architecture Decision).
- `docs/specs/0.29/s01-review-feedback-record.md#architecture-decision` – this story reads `ReviewFeedback` through `ReviewFeedbackRepository.list` and `ReviewFeedbackFilter`, and appends its tables to the "Admitted transition" list of 0.29 additions. It uses those names unchanged.
- `docs/specs/0.29/s02-task-review-resolvers-and-agent-read-tool.md#architecture-decision` – which resolver kind each task path records. `feedback_list` returns every kind, so it is not the proposer's read path.
- `docs/specs/0.29/s03-gate-review-feedback.md#architecture-decision` – gate rows carry `runId` and `stepId` with no task, and a project from the run's `PROJECT` variable.
- `docs/specs/0.29/prd.md#fr3-improvement-proposal-workflow` – the trusted-signal rule, the watermark, held-back accumulation, distinct runs, the threshold, citation refusal, the duplicate and rejection rules.
- `docs/specs/0.29/prd.md#fr4-improvement-inbox` – the states, kinds, refresh and resolution that this story's record must carry.
- `docs/specs/0.29/prd.md#data-requirements` – the proposal record, the held-back pattern and the per-project watermark.
- `docs/specs/0.29/prd.md#non-functional-requirements` – the two Security rows: the read path excludes transcripts, `errors.md` and non-`admin` rows, and fabricated, repeated or under-3 citations are refused.
- `docs/specs/0.29/prd.md#edge-cases` – a failed run records no watermark, a deleted cited run keeps its citation, and feedback text is data.
- `docs/specs/0.29/prd.md#decisions-log` – the planning rows on the read-only tool, the failure signals (holds left out), and 3 distinct runs with child tasks counting as their parent.
- `docs/specs/0.29/prd.md#fr9-seeded-factory-data` – the three seeded proposal states and the one-copy rule.
- `docs/specs/0.29/preflight/publish-and-inputs.md#where-failure-records-live-today` – where each failure signal lives, and that `workflow_runs` has no project column (the project is `variables_json.PROJECT`).
- `docs/specs/0.29/preflight/publish-and-inputs.md#recommended-read-path-one-host-filtered-read-only-mcp-tool` – the session → task → run join and the four places an own tool touches.
- `../dartclaw-public/dev/adrs/054-model-first-delegation-and-one-authority-per-concern.md#the-carve-out-what-stays-deterministic` – why counting, citation checks, the watermark and the trusted-signal filter are host code.


## Acceptance Scenarios

- **S01 [OC01] [runtime] The signals tool returns the project's trusted signals, mapped to their runs**
  - **Given** hosted PostgreSQL storage and project `acme` with a completed improvement run whose watermark is T. Newer than T are: an `admin` push-back on standalone task A, an `admin` `changes_requested` gate row on workflow run W, a `channel`, an `agent`, a `system` and an `unknown` row, failed workflow run F, a `taskError` event on child task C of run W, and a `retry` transition of task B. Older than T is an `admin` reject on task D. Newer than T in project `beta` is an `admin` row. A held-back pattern "skills not read first" with 2 citing runs is on record, and so is an open proposal "missing migration test".
  - **When** a step of run R, started with `PROJECT=acme`, calls `improvement_signals` with no arguments
  - **Then** the answer holds exactly five signals, oldest first: the push-back (run A, kind `task`), the gate row (run W), F's failure, C's error (run W, task C, its step), B's retry (run B), and nothing else. It also holds the held-back pattern with its count of 2 and the open proposal's pattern and target, `since` T, `until` the read time, and `truncated: false`. The host records for R the runs A, W, F and B, and task C as standing for W.

- **S02 [OC01] [runtime] The read path cannot reach transcripts, `errors.md`, error text or non-`admin` rows**
  - **Given** project `acme` with turns holding transcript text, an `errors.md` in the workspace, feedback rows of every resolver kind other than `admin`, a failed workflow run with an error message, and a `taskError` event whose details hold error text
  - **When** a step calls `improvement_signals` with no arguments, and again with `{"resolver_kind": "channel"}`
  - **Then** the first answer holds no turn text, no `errors.md` content and no row of another kind. Its two failure signals carry kind, run, step and time but no text, so no error text is supplied. The second answers `invalid_request`, because the tool takes no arguments.

- **S03 [OC01] [runtime] The window follows the watermark or the run's override**
  - **Given** project `acme`, where no improvement run has completed, and 600 signals
  - **When** a step of a run without `SINCE` calls the tool, then a step of a run started with `SINCE` and `UNTIL` calls it
  - **Then** the first answer starts at the oldest signal, holds 500, stops on a whole timestamp, and says `truncated: true`. Its recorded read ends at the last supplied signal's time. The second holds exactly the signals inside `SINCE`–`UNTIL`, whatever the watermark.

- **S04 [OC01] The tool refuses a caller it cannot place**
  - **When** `improvement_signals` is called from a chat turn with no running workflow step, from a step whose run has no `PROJECT`, from a run whose `SINCE` is `yesterday`, and on a runtime with no proposal store
  - **Then** it answers `not_a_workflow_step`, `project_missing`, `invalid_window` and `improvement_not_enabled`, records no supply, and stays listed.

- **S05 [OC02] [runtime] Three distinct supplied runs raise one proposal, and completion moves the watermark**
  - **Given** run R was supplied signals from runs A, W and B in project `acme`, read up to time U
  - **When** R completes and its candidate "skills not read first" (target project file `.agents/skills/impl/SKILL.md`, problem, fix, cited `[A, C, B]`, where C is W's child task) passes through the intake
  - **Then** one `open` proposal is stored for `acme` and run R, citing A, W and B (W as a workflow run), with evidence count 3, no kind and no URL yet. The report lists it as raised. The next `improvement_signals` call for `acme` starts after U. Deleting task A afterwards leaves its citation on the proposal.

- **S06 [OC02] Fabricated, repeated and too-few citations do not raise a proposal**
  - **Given** run R was supplied runs A, W and B, with C standing for W
  - **When** its candidates cite `[A, W, X]` with X never supplied, `[A, A, B]`, `[A, W, C]` (C and W are one run), and `[A, B]`, and one candidate has an empty fix
  - **Then** no proposal is stored. The report refuses the first as `not_supplied` naming X, the second and third as `not_distinct`, and the empty-fix candidate as `invalid`. It lists `[A, B]` as held back with count 2. Only that pattern is kept as held back.

- **S07 [OC02] A held-back pattern reaches 3 across runs**
  - **Given** pattern "skills not read first" is held back for `acme` with runs A and B from an earlier completed run
  - **When** a later run, supplied run E, cites `[E]` for the same pattern and target in different words ("Skills  not read FIRST")
  - **Then** one proposal is raised citing A, B and E with evidence count 3, and the held-back pattern is gone. The same candidate against a different target is held back on its own with count 1.

- **S08 [OC02] An open proposal blocks a duplicate**
  - **Given** an open proposal for pattern "skills not read first" and its target in `acme`
  - **When** a later run's candidate for the same pattern and target cites 3 new supplied runs, and a second candidate in the same run repeats it
  - **Then** no new proposal is stored. The report names the open proposal and lists the new citing runs for both.

- **S09 [OC02] A rejected pattern needs 3 citing runs newer than the rejection**
  - **Given** a proposal for pattern P was rejected at time J, and P's earlier citing runs A and B have signals older than J
  - **When** a run cites A, B and two runs whose signals are newer than J, and a later run cites a third run newer than J
  - **Then** the first is held back with count 2, counted since the rejection. The second raises a proposal citing the three newer runs only.

- **S10 [OC02] [runtime] Only a completed run moves the watermark, and the intake is all or nothing**
  - **Given** run R1 read signals for `acme` up to U1 and failed without passing through the intake, and run R2 completes with no candidates
  - **When** the tool is called by a later run, R2's intake is applied, R2's intake is applied again, and, separately, an intake fails while writing its second candidate
  - **Then** the later run's first read still starts at the previous watermark. R2's intake moves the watermark to R2's read end, and the repeat reports `repeated: true` with R2's proposals and stores nothing new. The failed intake leaves no proposal, the held-back patterns as they were, and the watermark unmoved.

- **S11 [OC03] A proposal records its publication once and its resolution once**
  - **Given** two open proposals with no kind
  - **When** the first gets a pull request URL, then a second URL, and the second gets a patch draft body. The first's pull request then refreshes as merged, the second is dismissed, and each is resolved again.
  - **Then** the first is kind `pull_request` with the first URL, state `approved`, state source `github`, remote status `merged`, its refresh time and its resolved time. The second URL and the second resolutions are refused. The second proposal is kind `patch_draft`, state `rejected`, state source `operator`, and its pattern now carries the rejection time. An issue draft marked filed with a URL is `approved` with that URL.

- **S12 [OC04] [runtime] The visual profile seeds three proposal states, once**
  - **Given** a `visual` database, fresh or already seeded by 0.28.1 or by a build of an earlier 0.29 story
  - **When** the seed runs, and runs again
  - **Then** project `visual-demo` holds an open issue draft for an AndThen skill, an approved merged pull request with a github.com PR URL, and a rejected patch draft. Each cites three seeded runs with its problem, fix and target, and each names the same seeded proposer run. Both drafts have a draft body, and both resolved proposals have a resolved time. There is exactly one copy of each after the second run.


## Structural Criteria

- **SC01** Proposals are created in one place: outside tests, only `ImprovementIntake` and the seed tool call `ImprovementProposalRepository.insertProposal`.
- **SC02** The milestone's one admitted transition adds `improvement_proposals`, `improvement_held_patterns` and `improvement_signal_reads` beside the earlier 0.29 additions. None of the three has a foreign key, and no second transition exists.
- **SC03** `improvement_signals` is registered with `McpToolAccess.read`, takes no arguments, and maps to `CanonicalTool.improvementSignals` (stable name `improvement_signals`). Its registration, its canonical entry and its wiring each sit in their own block. The wiring lives in its own file.
- **SC04** The `repository.improvement_proposal` contract group exists, is registered in `contract_groups.json`, and runs in the PostgreSQL gate.
- **SC05** The package size targets and the per-file limit pass when re-measured on the finished tree.
- **SC06** Every document that lists the schema's tables, DartClaw's own MCP tools or canonical tool names, or the glossary states this story's contract: the three tables, `improvement_signals` and its fixed filter, and the Improvement Proposal row.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_core/lib/src/` – new `improvement/improvement_proposal.dart` and `storage/improvement_proposal_repository.dart`; `storage/schema_identity.dart`; `storage/postgres_schema_gate.dart` (story S01's list of 0.29 additions); `storage/task_event_service.dart` (a cross-task read by event kind, if absent); `harness/canonical_tool.dart`; the core barrel
- `../dartclaw-public/packages/dartclaw_core/test/storage/` – `postgres_schema_gate_live_test.dart`, `schema_identity_test.dart`, `contract/repository_contract.dart`, `contract/contract_groups.json`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/` – new `improvement/improvement_signal_reader.dart`, `improvement/improvement_intake.dart`, `mcp/improvement_signals_tool.dart` and `runtime/improvement_wiring.dart`; `runtime/service_wiring.dart` (one construction line), `runtime/service_wiring_mcp_tools.dart` (one block), `runtime/harness_wiring.dart#_ownMcpToolCanonicals` (one line); the runtime barrel
- `../dartclaw-public/packages/dartclaw_runtime/test/` – new `improvement/improvement_signal_reader_postgres_live_test.dart`, `improvement/improvement_intake_postgres_live_test.dart` and `mcp/improvement_signals_tool_postgres_live_test.dart`; `runtime/service_wiring_local_path_bootstrap_test.dart`
- `../dartclaw-public/apps/dartclaw_cli/` – `tool/seed_visual_profile.dart`, `test/tool/seed_visual_profile_live_test.dart`
- `../dartclaw-public/dev/tools/postgres_contract.sh` – the three new live files in the plain lane
- Documents per the ledger below

### Impact ledger
- **Schema**: three new tables, `improvement_proposals`, `improvement_held_patterns` and `improvement_signal_reads` (the per-project watermark is the latest completed read), with their indexes. They are appended to story S01's admitted 0.28.1 → 0.29 transition and to `schema_identity.dart`. No data step, no epoch bump, no foreign key.
- **Packages**: `dartclaw_core` (row types, repository, schema identity and gate, `CanonicalTool.improvementSignals`, contract group, a `TaskEventService` read), `dartclaw_runtime` (signal reader, intake, signals tool, wiring, registration, canonical map), `apps/dartclaw_cli` (seed tool), `dev/tools/postgres_contract.sh`. This corrects the story brief: `dartclaw_kernel` is untouched, because the canonical enum is in core. TI09 re-measures sizes.
- **Service wiring**: `runtime/improvement_wiring.dart` builds the repository, reader and intake on the PostgreSQL task backend, and nothing in the file branch. `service_wiring.dart` gains one line constructing it. `service_wiring_mcp_tools.dart` gains one block, and `harness_wiring.dart` one literal canonical line. No config key.
- **Documents**: `dev/architecture/data-model.md` (the transition's tables, three table rows, retention, "Current through") and `dev/architecture/diagrams/data-entities.svg`; `dev/adrs/045-pluggable-database-backend.md` 0.29 amendment where it lists the transition's tables; `dev/architecture/workflow-architecture.md` (§ 12 Persistence and § 14.3 MCP tools: the signals tool, its fixed filter and the intake); `dev/architecture/control-protocol.md` and `dev/architecture/system-architecture.md` (own-tool tables); `packages/dartclaw_core/CLAUDE.md` (canonical taxonomy) and `packages/dartclaw_runtime/CLAUDE.md`; `docs/guide/agents.md` and `docs/guide/workflows-reference.md` (canonical name lists); `dev/state/UBIQUITOUS_LANGUAGE.md` § Workflow Orchestration row Improvement Proposal; `CHANGELOG.md` 0.29.0 section only. The user guide's improvement-proposal section belongs to story S11. No `sidebar.dart` edit.

### What We're NOT Doing
- The bundled workflow, its proposer prompt, its `allowedTools`, the run-completion hook that calls `ImprovementIntake.accept`, refusing a project path outside workflow definitions and project-local skills (before calling the intake), branches, pull requests, issue-draft and patch-draft bodies, the single-flight start refusal, the run report, and the proposer run's seeded row – story S11.
- The inbox page, the GitHub state refresh, the operator's filed, applied and dismiss actions, and the approval rate – story S12, through this story's repository.
- Hold history as a signal – PRD § Out of Scope. Turn errors, step-event history and `onError: retry` counts are not signals either: each retried step attempt is its own child task, and a failed one already shows as `step_failed`.
- Restricting `improvement_signals` to runs of the improvement definition – it reads only `admin` rows, which `feedback_list` already gives any agent.
- Adding a duplicate's new citing runs to the open proposal's evidence – FR3 puts them in the run report only.
- A CLI command or HTTP route for proposals – no FR asks for one.
- Feedback-row writes – stories S01–S03.


## Architecture Decision

**Approach**: `dartclaw_core` owns the three tables, the row types and one `ImprovementProposalRepository` over all three. `dartclaw_runtime` owns `ImprovementSignalReader`, which places a caller in its run and reads the trusted signals through the repositories that own their tables (one repository owner per table, so no new SQL over `workflow_runs`), `improvement_signals`, a thin `ContextualMcpTool` over the reader, and `ImprovementIntake`, the one place proposals are decided and created. The watermark is not a stored value: it is the read end of the project's latest completed supply.
**Why this over the floor**: the floor is story S02's `feedback_list` plus a run-context or follow-up-draft record. FR3 rules it out: it requires "one read-only tool whose filter the host fixes" (the `feedback_list` filter is an argument), held-back patterns persisted per project, and a proposal record that outlives the run (§ Data Requirements). The Security NFR also requires a test that the read path excludes non-`admin` rows.
**Flow**: proposer step → `improvement_signals` → `ImprovementSignalReader.callingRun` (caller task id, else the running workflow task whose agent execution has the caller's session) → window from run variables or watermark → `read` → `recordSupply` → answer. At run completion (story S11) → `ImprovementIntake.accept(runId, candidates)` → one transaction {per candidate: validate → map citations through the supply → duplicate check → held-back merge and rejection cut-off → `insertProposal` or `upsertHeldPattern`; then `completeSupply`} → report. Story S11 → `setPullRequest` / `setDraft`. Story S12 → `listProposals`, `recordPullRequestState`, `resolveDraft`.

**Names later stories build on** (each fixed here):
- **Row types** in `../dartclaw-public/packages/dartclaw_core/lib/src/improvement/improvement_proposal.dart`, exported from the core barrel:
  - `ImprovementProposal`: `id` (v4 UUID), `projectId`, `runId` (the proposer run), `pattern`, `problem`, `fix`, `target`, `citedRuns`, `evidenceCount`, `kind?`, `url?` (the pull request's URL, or a filed issue's), `draftBody?`, `state`, `remoteStatus?` (the last GitHub answer: `open`, `merged`, `closed`, `not_found`), `stateRefreshedAt?`, `createdAt`, `resolvedAt?`.
  - `ImprovementProposalState`: `open`, `approved`, `rejected`.
  - `ImprovementProposalKind`: `pull_request`, `issue_draft`, `patch_draft`, with getter `stateSource`, which is `github` for `pull_request` and `operator` for both drafts. A null kind means not yet published.
  - `ProposalTarget`: `kind` (`ProposalTargetKind`: `project_file`, `andthen_skill`) and `value` (a project-relative POSIX path, or a skill name).
  - `CitedRun`: `id`, `kind` (`task` or `workflow`), and `signalAt`, the time of its newest supplied signal.
  - `HeldBackPattern`: `projectId`, `pattern`, `target`, `problem` (the latest wording), `citedRuns`, `lastRejectedAt?`, `updatedAt`.
  - `ImprovementSignal`: `id` (`<kind>:<source id>`), `kind` (`feedback`, `run_failed`, `step_failed`, `task_error`, `task_retry`), `run` (a `CitedRun` identity), `taskId?`, `stepId?`, `resolution?`, `failureKind?` (the host's failure-kind key, where one is recorded), `text?` (feedback signals only, cut to 2,000 characters), `at`.
  - `SignalSupply`: `runId`, `projectId`, `readUntil`, `runs` (id → `CitedRun`), `aliases` (child task id → its workflow run id), `readAt`, `completedAt?`.
  - `normalizePattern`: trims, lowercases and collapses whitespace runs. Patterns and targets are always compared through it, and a path additionally drops a leading `./`.
- **Repository** `ImprovementProposalRepository(DatabaseBackend)` in `../dartclaw-public/packages/dartclaw_core/lib/src/storage/improvement_proposal_repository.dart`. Single-statement methods join the caller's transaction. The two resolving methods open their own transaction and must not be called inside another:
  - proposals: `insertProposal` (any state; the intake and the seed only), `getProposal(id)`, `listProposals({projectId, states, runId, limit = 100, offset = 0})` newest first (`created_at`, then `id`), `findOpenProposal({projectId, pattern, target})`;
  - publication (story S11): `setPullRequest(id, {required url})` and `setDraft(id, {required kind, required body})`. Each returns `false` unless the proposal is `open` and has no kind yet. `setDraft` throws `ArgumentError` for `pull_request`.
  - resolution (story S12): `recordPullRequestState(id, {required remoteStatus, required state, required refreshedAt})` applies to an open `pull_request` proposal. `resolveDraft(id, {required state, required at, issueUrl})` applies to an open draft, with `issueUrl` for an issue draft only. Each returns `false` otherwise. Moving to `approved` or `rejected` sets `resolvedAt`. Moving to `rejected` also sets the pattern's `lastRejectedAt` (creating its held-back row with no runs), in the same transaction.
  - held-back patterns: `heldPattern({projectId, pattern, target})`, `listHeldPatterns(projectId)`, `upsertHeldPattern`, `deleteHeldPattern`;
  - supplies: `recordSupply` (an upsert that unions `runs` and `aliases` and keeps the later `readUntil`), `supplyFor(runId)`, `completeSupply(runId, at)` (`false` when it is absent or already completed), and `watermark(projectId)`, the latest `readUntil` among the project's completed supplies, or null.
- **Tables** (TEXT ISO-8601 UTC times, no foreign key):
  - `improvement_proposals`: `id` primary key; `project_id`, `run_id`, `pattern`, `problem`, `fix`, `target_kind`, `target`, `cited_runs_json`, `created_at` TEXT NOT NULL; `evidence_count` bigint NOT NULL; `state` TEXT NOT NULL DEFAULT `'open'`; `kind`, `url`, `draft_body`, `remote_status`, `state_refreshed_at`, `resolved_at` TEXT. Indexes on (`project_id`, `state`), (`run_id`), and (`project_id`, `pattern`, `target_kind`, `target`).
  - `improvement_held_patterns`: `id` primary key (derived from project, pattern and target); `project_id`, `pattern`, `target_kind`, `target`, `updated_at` TEXT NOT NULL; `problem` TEXT NOT NULL DEFAULT `''`; `cited_runs_json` TEXT NOT NULL DEFAULT `'[]'`; `last_rejected_at` TEXT. A unique index on (`project_id`, `pattern`, `target_kind`, `target`).
  - `improvement_signal_reads`: `run_id` primary key; `project_id`, `read_until`, `supplied_json`, `read_at` TEXT NOT NULL; `completed_at` TEXT. An index on (`project_id`, `completed_at`).
- **Reader** `ImprovementSignalReader(WorkflowRunRepository, TaskRepository, AgentExecutionRepository, TaskEventService, ReviewFeedbackRepository)` in `../dartclaw-public/packages/dartclaw_runtime/lib/src/improvement/improvement_signal_reader.dart`. It runs no SQL of its own:
  - `callingRun({sessionId, taskId})` returns the workflow run id and its variables, read through `WorkflowRunRepository.getById`, or null when no running workflow task matches, or when the matches span two runs.
  - `read({required projectId, DateTime? after, required DateTime until})` returns the signals with `after < at <= until`, oldest first, as a batch with `truncated`, `readUntil` and `aliases`. A batch holds at most 500 signals and never splits one timestamp.
  - Signal sources:
    - `feedback`: rows with resolver kind `admin` and this project, read through `ReviewFeedbackRepository.list`. The run is `runId` when present (kind `workflow`), else `taskId`.
    - `run_failed`: `failed` workflow runs whose `PROJECT` is this project, listed through `WorkflowRunRepository.list`, at `completedAt`, else `updatedAt`.
    - `step_failed`: `failed` tasks with a workflow run id, through the task repository, with step id.
    - `task_error`: `taskError` events, through `TaskEventService`.
    - `task_retry`: `statusChanged` events with trigger `retry`, through `TaskEventService`.
  - A task's project is `tasks.project_id`, else its run's `PROJECT`. A task signal's run is the task's workflow run when it has one, and the task otherwise.
- **Tool** `ImprovementSignalsTool` in `../dartclaw-public/packages/dartclaw_runtime/lib/src/mcp/improvement_signals_tool.dart`, named `improvement_signals`. Its input schema has no properties and no additional ones. It reads the run variables `PROJECT` (required) and `SINCE`/`UNTIL` (optional ISO-8601, overriding the watermark and the read time), which story S11's definition declares as inputs. It answers `{"project", "since", "until", "signals": [...], "held_back": [{"pattern", "target": {"kind", "value"}, "problem", "citing_runs", "rejected_at"}], "open_proposals": [{"id", "pattern", "target"}], "truncated"}`. Each signal is `{"id", "kind", "run": {"id", "kind"}, "task_id", "step_id", "resolution", "failure_kind", "text", "at"}`, with absent fields omitted. Its errors are `invalid_request`, `not_a_workflow_step`, `project_missing`, `invalid_window` and `improvement_not_enabled`.
- **Intake** `ImprovementIntake(DatabaseBackend, ImprovementProposalRepository)` in `../dartclaw-public/packages/dartclaw_runtime/lib/src/improvement/improvement_intake.dart`, exported from the runtime barrel. Its call is `Future<ImprovementIntakeReport> accept({required String runId, required List<ProposalCandidate> candidates, DateTime? now})`.
  - `ProposalCandidate` holds `pattern`, `problem`, `fix`, `target` (`ProposalTarget`) and `citedRunIds` (`List<String>`). A project file's content stays with story S11.
  - `ImprovementIntakeReport` holds `runId`, `projectId?`, `repeated` and `outcomes`. `outcomes` is a sealed `ProposalOutcome`, each with `candidateIndex?`:
    - `ProposalRaised(proposal)`;
    - `ProposalHeldBack(pattern, target, count, sinceRejection)`;
    - `ProposalDuplicate(openProposalId, newCitingRuns)`;
    - `ProposalRefused(reason, detail)`, where `ProposalRefusal` is `noSignalsSupplied`, `invalid`, `notSupplied` or `notDistinct`.
  - Rules, in order, inside one transaction:
    - A run with no supply refuses every candidate with `noSignalsSupplied` and writes nothing.
    - A run whose supply is already completed answers `repeated: true`, with a `ProposalRaised` and no index for each proposal of that run, and writes nothing.
    - Otherwise each candidate is handled in input order:
      - empty fields → `invalid`;
      - each cited id is mapped through `runs` or `aliases`: one not found → `notSupplied`, two that map to one run → `notDistinct`;
      - an open proposal for the pattern and target → `duplicate`;
      - otherwise the evidence is the union of the held-back runs and the cited runs. Only runs whose `signalAt` is later than `lastRejectedAt` count. With 3 or more, the proposal is inserted with those runs and the held-back row is deleted. With fewer, the held-back row is upserted.
    - Last, `completeSupply`, so an empty candidate list still moves the watermark.


## Constraints & Gotchas

- **Constraint**: `task_events.timestamp`, `tasks.completed_at` and `workflow_runs.completed_at`/`updated_at` are local ISO strings with no offset, and `task_events.details` can be invalid JSON. – Workaround: the reader filters windows in Dart on times converted to UTC. A read added to `TaskEventService` decodes `details` as `TaskEventService#_eventFromRow` tolerates, with no SQL text-time comparison and no `::jsonb` cast. A SQL prefilter on `kind` (and `LIKE '%retry%'` for status changes) is fine.
- **Constraint**: nested transactions throw `NestedTransactionError`. – Workaround: `accept` opens the one transaction and calls only single-statement repository methods inside it. `recordPullRequestState` and `resolveDraft` open their own, and the seed, which runs inside its own transaction, writes proposals with `insertProposal` alone.
- **Constraint**: PostgreSQL live suites are tagged `integration` and only `bash dev/tools/postgres_contract.sh` runs them. A live file not listed there never runs. – Workaround: add each new live file to the plain lane's lists. Make a write fail by renaming a table away and back, never by dropping it (story S01's gotcha).
- **Constraint**: extending the admitted transition makes a database prepared by an earlier 0.29 build refuse. – Workaround: recreate branch-local databases; `visual` uses a disposable one unless `DARTCLAW_POSTGRES_URL` is set.
- **Constraint**: `harness_wiring.dart` and `service_wiring.dart` are within about 65 lines of the 1650-line limit, and some tests list the full own-tool set or its read subset, `service_wiring_local_path_bootstrap_test.dart` among them. – Workaround: one line in each wiring file, and `improvement_signals` added to each exact full-set list.
- **Constraint**: this FIS binds to names stories S01–S03 deliver. At authoring time the checkout was on `feat/0.28.2` with none of them. – Workaround: run after those stories are on the branch; if a fixed name differs there, use the branch's and record it in Implementation Observations.


## Implementation Plan

### Implementation Tasks

- **TI01** Fresh schemas create the three tables and their indexes with no foreign key, and story S01's admitted transition adds them to a 0.28.1 store as three more entries of its 0.29 additions list, with no data step.
  - Pattern: story S01's entry in the same list. The 0.28.x group in `packages/dartclaw_core/test/storage/postgres_schema_gate_live_test.dart` builds its store by dropping every 0.29 table.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the 0.28.x group passes with its existing cases. A 0.28.x store gains the three tables with no rows, a store missing one of their indexes refuses unchanged, and a fault injected at each new statement rolls back and a retry converges. `cmd: dart test --reporter=failures-only packages/dartclaw_core/test/storage/schema_identity_test.dart` – the three lists agree, and no new `CREATE TABLE` statement contains `REFERENCES`.
  - **SATISFIES**: SC02

- **TI02** The row types and `ImprovementProposalRepository` exist as § Architecture Decision names them, exported from the core barrel with dartdoc on their contract.
  - Pattern: story S01's `ReviewFeedbackRepository` (backend-bound, UTC times, single statements). Depends on TI01.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `[contract:repository.improvement_proposal]` group in `packages/dartclaw_core/test/storage/contract/repository_contract.dart` passes. Every field of each row type round-trips with UTC times. `listProposals` filters and orders newest first with the `id` tie-break. `findOpenProposal` matches through `normalizePattern`. `setPullRequest` and `setDraft` succeed once and refuse a second time or after resolution. `recordPullRequestState` and `resolveDraft` apply each of scenario S11's moves and refuse a non-open proposal or the wrong kind. A rejection sets the held-back row's `lastRejectedAt`, or creates the row. `recordSupply` unions `runs` and `aliases`. `watermark` ignores supplies that are not completed. The group is registered and `contract_groups_check.dart` passes.
  - **SATISFIES**: S11, SC04

- **TI03** `ImprovementSignalReader` places a caller in its workflow run and reads one project's trusted signals as § Architecture Decision fixes.
  - Depends on TI02. The run join is the session's agent executions (`AgentExecutionRepository.list(sessionId:)`) → the running task with that `agentExecutionId` and a workflow run id (task repository) → `WorkflowRunRepository.getById`. See § Constraints & Gotchas on times and `details`.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `packages/dartclaw_runtime/test/improvement/improvement_signal_reader_postgres_live_test.dart` in the plain lane's runtime list passes. Scenario S01's fixture gives exactly its five signals, kinds, runs and aliases. Failure signals carry no text, and a recorded failure kind. Rows of every non-`admin` kind, the other project and those at or before `after` are absent. A deleted task's events and an invalid `details` neither throw nor leak. Six hundred signals give 500 without splitting a timestamp, with `readUntil` at the last supplied. `callingRun` finds the run from a session and from a task id, and returns null for a chat session and for matches in two runs. `` cmd: test -z "$(git grep -n 'workflow_runs' -- packages/dartclaw_runtime/lib/src/improvement)" `` – the reader adds no SQL over `workflow_runs`.
  - **SATISFIES**: S01, S02, S03

- **TI04** `improvement_signals` answers the calling run's signals, held-back patterns and open proposals, records the supply, and refuses as scenario S04 lists, without recording.
  - Pattern: `../dartclaw-public/packages/dartclaw_runtime/lib/src/mcp/task_tools.dart#TaskListTool` (bounded answer) and `#_bindingStoreAbsent` (absent store reported at call time); `ContextualMcpTool` for the caller context. Depends on TI03.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `packages/dartclaw_runtime/test/mcp/improvement_signals_tool_postgres_live_test.dart` in the plain lane's runtime list passes. A caller context whose session runs a step of a `PROJECT=acme` run gets scenario S01's answer, with the keys § Architecture Decision fixes, and `supplyFor` that run holds its runs and aliases. `SINCE`/`UNTIL` give scenario S03's window. A workspace `errors.md`, turn text and error text never appear, and failure signals have no `text` key. `{"resolver_kind": "channel"}` answers `invalid_request`. Each refusal of scenario S04 answers its code and records no supply.
  - **SATISFIES**: S01, S02, S03, S04

- **TI05** `ImprovementIntake.accept` applies § Architecture Decision's rules in one transaction and returns the report.
  - Depends on TI02. Build supplies with `recordSupply` and held-back or rejected history through the repository, so the test drives the intake only.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – a new `packages/dartclaw_runtime/test/improvement/improvement_intake_postgres_live_test.dart` in the plain lane's runtime list passes. It covers each clause of scenarios S05 through S10, read back through the repository: stored proposals, held-back rows, the watermark, each outcome's type and index, and `repeated`. A run with no supply refuses everything and writes nothing. With `improvement_held_patterns` renamed away before an intake whose first candidate raises a proposal and whose second is held back, the intake throws, no proposal is stored, and the watermark is unchanged. Deleting a cited task afterwards leaves the proposal's citation intact.
  - **SATISFIES**: S05, S06, S07, S08, S09, S10

- **TI06** `runtime/improvement_wiring.dart` builds the repository, reader and intake on the PostgreSQL task backend, and none in the file branch. The tool is registered whatever the store, and `_ownMcpToolCanonicals` maps it to the new `CanonicalTool.improvementSignals`.
  - Pattern: story S01's own block in the PostgreSQL branch of `storage_wiring.dart`, and story S02's `feedback_list` registration and canonical line.
  - **Verify**: `packages/dartclaw_core/test/harness/canonical_tool_test.dart` – `CanonicalTool.improvementSignals.stableName` is `improvement_signals`, and `fromName('improvement_signals')` resolves it. `packages/dartclaw_runtime/test/runtime/service_wiring_local_path_bootstrap_test.dart` – the expected own-tool set and the read-access set include `improvement_signals`, and a file-store composition has no intake. `` cmd: test -z "$(git grep -n 'insertProposal(' -- packages apps ':!*/test/*' ':!packages/dartclaw_core/lib/src/storage/improvement_proposal_repository.dart' ':!packages/dartclaw_runtime/lib/src/improvement/improvement_intake.dart' ':!apps/dartclaw_cli/tool/seed_visual_profile.dart')" `` – nothing else creates a proposal. `cmd: dart analyze` – zero issues.
  - **SATISFIES**: S04, SC01, SC03

- **TI07** The `visual` seed adds three `visual-demo` proposals, each with its own fixed id and existence check, inside the seed's transaction. They are an open issue draft for an AndThen skill with its draft body, an approved `pull_request` with a github.com PR `url`, remote status `merged`, a refresh time and a resolved time, and a rejected `patch_draft` with its draft body and a resolved time. Each cites three of the seeded runs. Every one has `runId` `visualImprovementProposerRunId`, a fixed id declared once as a top-level constant in the seed tool; story S11 seeds that run's row.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – `apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart` passes. Its first test asserts each proposal's state, kind, target, cited runs, evidence count, `url`, draft body and `resolvedAt` as above, and that each `runId` equals `visualImprovementProposerRunId`. Its re-seed test asserts one copy of each after a second seed, and after seeding a database that already holds the 0.28.1 fixtures.
  - **SATISFIES**: S12

- **TI08** The documents in the impact ledger state this story's contract:
  - the three tables in `data-model.md` (rows, the transition's list, unbounded retention, "Current through" 0.29) and in `data-entities.svg`, re-rendered in both themes per `dev/architecture/diagrams/README.md`, and in ADR-045's 0.29 amendment;
  - `improvement_signals` with its fixed `admin` and failure filter in each own-tool table and canonical list;
  - the intake's rules and the watermark in `workflow-architecture.md` § 12 and § 14.3;
  - the Improvement Proposal glossary row;
  - an entry in the `## [0.29.0]` section of `CHANGELOG.md`.
  - **Verify**: `` cmd: test "$(git grep -l 'improvement_signals' -- dev/architecture/control-protocol.md dev/architecture/system-architecture.md dev/architecture/workflow-architecture.md packages/dartclaw_core/CLAUDE.md packages/dartclaw_runtime/CLAUDE.md docs/guide/agents.md docs/guide/workflows-reference.md | wc -l)" -eq 7 `` – each document names the tool. `` cmd: test "$(git grep -l 'improvement_held_patterns' -- dev/architecture/data-model.md dev/adrs/045-pluggable-database-backend.md | wc -l)" -eq 2 && git grep -q '^| Improvement Proposal |' -- dev/state/UBIQUITOUS_LANGUAGE.md `` – the tables and the glossary row are in place. `` cmd: sed -n '/^## \[0\.29\.0\]/,/^## \[0\.28/p' CHANGELOG.md | grep -q 'improvement_signals' `` – the entry sits in the 0.29.0 section.
  - **SATISFIES**: SC06

- **TI09** The package size targets and the per-file limit are re-measured after the change. Every touched package passes or carries a reviewed exception note.
  - **Verify**: `cmd: dart run dev/tools/arch_check.dart` – exit 0, with `dartclaw_core`, `dartclaw_runtime` and `dartclaw_cli` within target. `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes.
  - **SATISFIES**: SC05

DECIDED: The watermark is the read end of the project's latest completed supply, held in `improvement_signal_reads` (which also records what each run was supplied), not a separate per-project value – a need to set or reset a watermark by hand would add an operator path over that table.
DECIDED: The calling run is found through the running workflow task bound to the caller's session or task id, and the window override comes from run variables `SINCE` and `UNTIL`, which story S11's definition declares – story S11 choosing other input names changes only the two names the tool reads.
DECIDED: The model cites run ids exactly as the tool hands them out, or a child task's id, which maps to its run. A cited id the supply never held is refused, so an override window cannot cite runs outside it – a need to cite runs from earlier supplies would widen the lookup to the project's completed supplies.
DECIDED: Pattern identity is the model's pattern name, normalized by `normalizePattern`, plus the target. The tool shows held-back patterns and open proposals so a later run can reuse a name – recurring near-miss names would need a host-side similarity rule, which ADR-054 leaves to the model.
DECIDED: A candidate whose evidence stays under 3 distinct runs is reported held back with its count, not as a separate refusal, which meets FR3's "raise no proposal" and "list the pattern with its count" together. Fabricated and repeated ids are refused and add nothing to the held-back record – an owner wish for under-3 proposals to appear as refusals would add a reason value only.
DECIDED: "Newer than the rejection" is measured by each citing run's newest supplied signal time, against the time the proposal was resolved as rejected – measuring by run start time would change one comparison.
DECIDED: A proposal has no kind until story S11 publishes it, and its state source is derived from the kind (`github` for a pull request, `operator` for drafts), not stored – story S12 needing another source would add a column.
DECIDED: Signals are capped at 500 per answer and 2,000 characters per text, sized for one administrator at megabyte scale; a truncated read ends at the last supplied timestamp, so the next completed run continues from there – a project with more signals per run would raise the cap.
DECIDED: Failure text (run error messages, task errors, last errors) is not passed: `text` is set for feedback signals only, and a failure signal carries its kind (with the host's failure-kind key where one is recorded), run, step and time. Those texts carry harness or tool output, and the PRD dropped `errors.md` as agent-written (Product rules 1 and 2).
DECIDED: `improvement_signals` is `McpToolAccess.read`, although it records the supply, because that record is host bookkeeping and the tool changes no work, definition or feedback – a policy that counts any database write as a write would change its access and story S11's grant.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before this story runs, and this story writes its entry into that section, adding no section or version pin. If the top section is not `0.29.0` when this story runs, it stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.

## Discovered Requirements

- **Extend the admitted transition through S01's seams**: S01's 0.28.x → 0.29 transition in `packages/dartclaw_core/lib/src/storage/postgres_schema_gate.dart` takes new tables by appending to `_transitionAdditions`, plus the matching entries in `schema_identity.dart` and the hand-written `requiredTaskTables`/`requiredTaskIndexes` manifest in `database_backend_contract.dart`. `FailingDatabaseBackend.failQueryAfterExecutes` is now an int, so a failure can be injected at each post-DDL query. Rationale: the transition's shape was fixed in S01's execution. Interpretation: append to those lists; never add a second transition. A database prepared by an earlier 0.29 build is refused once the transition grows, so reset or recreate branch-local databases. Traced from: S01. Date: 2026-11-26.
- **Package rules live in `AGENTS.md`, not `CLAUDE.md`**: `packages/dartclaw_core/CLAUDE.md` only imports `@AGENTS.md`; the bullets this FIS assigns to `CLAUDE.md` go in `packages/dartclaw_core/AGENTS.md`. Rationale: the FIS predates the `CLAUDE.md`→`AGENTS.md` split. Interpretation: edit `AGENTS.md`, and run any `CLAUDE.md` grep proof over both files. Traced from: S01 (DRIFT). Date: 2026-11-26.
- **Every workflow child task's automatic accept writes a `system` row**: S02's executor commits one `system`/`system` `accept` row per workflow child task it auto-accepts, carrying the run id, so a run with N child tasks has N such rows besides any person's. Rationale: the executor path's row only became concrete in S02. Interpretation: count or filter by resolver kind wherever a figure means human feedback; never treat row count as review count. Traced from: S02. Date: 2026-11-26.
- **S05 changed the 0.28.x transition's live tests**: the 0.28.x group in `postgres_schema_gate_live_test.dart` now drops both 0.29 tables (`review_feedback`, `prompt_job_runs`) to build its store, expects 13 transition statements, injects query failures after 9 and 13 executes, and builds DDL through `_additionDdl(table)`. The contract's new group line in `postgres_contract.sh` and entry in `contract_groups.json` sit mid-list. Rationale: S05 extended the transition after this FIS was written. Interpretation: update those counts and drop-lists when appending this story's tables; append contract entries at the list end. Traced from: S05. Date: 2026-11-26.
- **Gate rows and their revision**: S03's gate rows carry `runId` and `stepId`, no `taskId`, and `revision` = the gate's revision count after the resolution; timeouts write no row; standalone compositions wire no feedback store (`storage_wiring.dart` keys it on hosted mode). Three code paths read `<step>.approval.revision` with different defaults (`workflowGateRevision` is one). The test fake `RecordingReviewFeedbackRepository` now lives in `dartclaw_testing`. Rationale: the gate row shape was fixed in S03's execution. Interpretation: read a gate's revision from the row, not by re-reading the step context; use the `dartclaw_testing` fake in tests. Traced from: S03. Date: 2026-11-26.

## Implementation Observations

- ASSUMPTION: `ImprovementIntake` takes only the `DatabaseBackend` (no repository) and builds its `ImprovementProposalRepository` on the transaction handed to `accept`'s body, so every intake write is visibly inside that transaction and a fault injected at one of its executes is observable – a need for a caller-supplied repository (a decorating fake, say) would add the parameter back.
- ASSUMPTION: the improvement pieces are reached through `ImprovementWiring.of(StorageWiring)`, memoized per storage wiring, so `service_wiring.dart` gains only the import and stories S11 and S12 reach the same instance from `service_wiring_workflow.dart` and `service_wiring_builder.dart` (both are handed `storage`) without the `service_wiring.dart` lines their FIS forbid; building needs the hosted backend, so `StorageWiring` gains a `hostedTaskBackend` getter in its own block – a composition step without `storage` would need the instance passed instead.
- ASSUMPTION: a pattern is stored in `normalizePattern` form; a target is stored as given (a path's case matters to the publish step) and compared through `ProposalTarget.key`; a held-back row's id is a v5 UUID of project, normalized pattern and target key – a need to show the model's original pattern wording would add a column.
- ASSUMPTION: `failure_kind` is set on `step_failed` only, from the task's recorded `_lastFailureKind`; `task_retry` and `task_error` carry none, because only the latest retry's kind survives on the task – recording a kind per retry event would let retries carry theirs.
- ASSUMPTION: a held-back row keeps only the runs that counted (after the rejection cut-off), and a rejection-only row (no runs) is listed in the tool's `held_back` with its `rejected_at`.
- ASSUMPTION: an empty `citedRunIds` list is an empty field (`invalid`); a window that does not start before it ends (`SINCE` ≥ `UNTIL`, or a watermark ≥ `UNTIL`) answers `invalid_window`; a blank `SINCE`/`UNTIL` variable is absent; `since` is `null` in the answer when neither a watermark nor `SINCE` exists.
- ASSUMPTION: through MCP dispatch, `{"resolver_kind": "channel"}` is refused by the seam's closed-schema check as JSON-RPC `-32602` "Invalid params: unknown argument" before the tool runs; the tool itself answers `invalid_request` for any argument (both asserted in the tool live test) – a requirement that the tool-level code reach dispatch callers would move the check.
- ASSUMPTION: the `step_failed` time is the task's `completedAt`, else `startedAt`, else `createdAt`; a `run_failed` time is the run's `completedAt`, else `updatedAt`. One timestamp holding more than 500 signals is supplied whole, so a watermark can always move.
- `TaskEventService.listByKind(kind, {detailsContaining})` is the new cross-task read; the retry read prefilters with `LIKE '%retry%'` and filters `trigger == 'retry'` in Dart. `InMemoryTaskEventService` (`dartclaw_testing`) and the runs-list test's recording fake implement it.
- The core contract group sits in a sibling `test/storage/contract/improvement_proposal_contract.dart`, called by one line from `repositoryContractGroups`, so the merge with stories appending groups is a one-line union.
- `harness_wiring_bridged_grant_test.dart` lists `improvement_signals` with `feedback_list`: a containerized primary reaches every mapped own tool, this one included.
- Documents beyond the ledger, each made incomplete by the tool: `dev/state/PROMPT-SURFACES.md` (the tool definition row) and `dev/architecture/task-execution-architecture.md` (who reads feedback rows).
- NOTICED BUT NOT TOUCHING: `CHANGELOG.md` § 0.29.0 Added ends with a stale duplicate of the prompt-job run bullet ("… Nothing lists the records yet."), left by an earlier merge. Not removed here so the parallel S07/S08 appends merge cleanly; the plan run should drop it.
- Defect surfaced by review (F2) and fixed under a test that failed first: an `UNTIL` later than the read time became the supply's `read_until`, so a completed run would carry the watermark into the future, refusing later runs as `invalid_window` and skipping every signal recorded before that time. `improvement_signals` now ends the window at the read time; the S03 tool live test asserts it.
- ASSUMPTION: `ImprovementWiring.of` must be called after `StorageWiring.wire` (stated in its dartdoc); called earlier it would keep the empty result for the composition (review F3) – a consumer that needs it before wiring would need the memo to skip the empty case.
- Deferred to plan-final verification: `cmd: bash dev/tools/postgres_contract.sh` (TI01–TI07 Verify) – its vector lane (`postgres_schema_gate_vector_live_test.dart`, pgvector) did not run here. Every plain-lane file ran here against a disposable PostgreSQL 14, plus `contract_groups_check.dart` over the core lane's report.

#### DRIFT
- spec-stale: the FIS's `CLAUDE.md` targets (TI08, ledger) are `packages/dartclaw_{core,runtime}/AGENTS.md`, per the Discovered Requirement; TI08's grep proof ran over `AGENTS.md` | Stale targets: this FIS TI08 | –
- spec-stale: TI05 names renaming `improvement_held_patterns` away to fail the intake "while writing its second candidate"; the first candidate's held-back read already hits that table, so the rename fails before any write. The live test keeps the rename case and adds a `FailingDatabaseBackend(failAt: 3)` fault at the second candidate's upsert (the third execute), asserting no proposal, held-back rows as they were and no watermark move for both | Stale targets: this FIS TI05 | –
- spec-stale: `service_wiring.dart` gains one import line rather than one construction line, and `_registerMcpTools` builds nothing new; the one construction is `ImprovementWiring.of(storage)` (see the ASSUMPTION above) | Stale targets: this FIS § Impact ledger (Service wiring) | –

Reviewed: a fresh reviewer subagent ran `andthen:review --quick --fix --auto` (code lens + Critic) over all 47 changed paths against this FIS; no Chain Attestation claim was disproved. Fixed in the repair round: F1 (`ImprovementWiring.wire` made private behind the memoized `of`). Fixed by the story after review: F2 (future `UNTIL` capped at the read time, test-first). Open as Notes: F3 (ordering contract of `ImprovementWiring.of`, now documented), F4 (stale duplicate CHANGELOG bullet, NOTICED BUT NOT TOUCHING), F5 (declared drift, re-checked and consistent).
