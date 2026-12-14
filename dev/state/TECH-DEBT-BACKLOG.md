# Tech Debt Backlog

<!-- Open items that cannot be fixed without a requirements input or an architecture decision; a fix possible
     now is made now, never logged here. Resolved entries are deleted; milestone PRDs and CHANGELOG are the record.
     Entry shape: `### TD-<next unused number> – {title}` under its severity heading, then `**Impact**`, `**Found**`
     (date and source report, story, or run), `**Affects**` (locations), `**Context**` (the symptom), `**Needs
     decision**` (the named blocker), `**Trigger**`, and `Last reviewed: <date>`. -->

## High
<!-- Severity: blocks correctness, security, or critical workflow. Address with priority. -->

### TD-151 – Agents can write the worktree root and the workspace repository's gitdir

**Impact**: security – a racing container process can redirect host Git in a task worktree; workspace git sync is off under containers
**Found**: 2026-11-19, 0.28.1 review round 3 Finding 13 follow-up (private `docs/specs/0.28.1/prd.md` § Review rounds)
**Affects**: `security_wiring.dart` / `security_profile.dart` (owner-workspace mounts), `task_wiring.dart` (worktree root), `host_worktree_git.dart`, `workspace/workspace_git_sync.dart`, `workspace_skill_linker.dart` (`rev-parse --git-common-dir`, `info/exclude` write)

**Context**: every owner-workspace container mounts all of `<workspaceDir>` read-write, including `.dartclaw/worktrees` and the workspace repository's `.git/`. `runHostWorktreeGit` refuses a tampered worktree before each command, but a process still running in any container can swap a worktree for a symlink or plant a nested repository between check and command. No agent-writable workspace is a project repository: a runtime started from its data directory has no local repository and no `_local` project, and a local-path project inside the owner or a named agent's workspace is refused, so no task, workflow or merge runs host Git in either. Workspace git sync cannot be hardened by Git options because the agent owns its config, so it is not registered under container isolation, which also stops memory and wiki backups there. The skill linker trusts `rev-parse --git-common-dir` from an agent-writable worktree, and at startup from each named agent's workspace, and writes `info/exclude` where it points.

**Needs decision**: a mount layout in which an agent cannot write the worktree root or its own gitlink (worktrees root read-only, each task's worktree its own mountpoint, gitlink read-only), and, only to run git sync under containers again, moving the workspace repository's gitdir into the data dir (with a migration and a nested-repository rule).

**Trigger**: any work on container mounts, worktree layout or workspace git sync.

Last reviewed: 2026-11-20

## Medium
<!-- Severity: maintainability, clarity, or non-critical correctness. Schedule deliberately. -->

### TD-158 – Historical named channel origins cannot continue push-back feedback

**Impact**: An older task can transition to running without sending feedback. A new unpinned session mapping can impede subsequent dispatch.
**Found**: 2026-12-05, 0.30 plan follow-up review, finding 4
**Affects**: `PushBackFeedbackDelivery`, `SessionService` and historical task origins

**Context**: An origin written before the admitting row was stored cannot supply the workspace pin for a named channel session. Current row selection cannot be reconstructed from the recipient.

**Needs decision**: Decide whether a historical origin can continue through an existing validated named session or must be refused. Preserve session mappings on refusal and retain the rule against reconstructing the row.

**Trigger**: When historical tasks need to deliver feedback on named channels.

Last reviewed: 2026-12-05

### TD-159 – Evidence chunks can crowd other records out of a result page

**Impact**: Matching evidence records and their authors can disappear from a full page.
**Found**: 2026-12-05, 0.30 plan review Finding 7
**Affects**: `ComposedSearchBackend`, `PostgresFtsIndex`, `HybridSearch` and the evidence search contract

**Context**: Lexical and hybrid retrieval cap chunks before the composed result deduplicates locators. A long record can use several slots.

**Needs decision**: Choose how one record consumes the lexical and hybrid ranking budgets. Recommend ranking each admitted record by its best chunk before taking the record limit.

**Trigger**: When verifying full evidence search pages against mixed record lengths.

Last reviewed: 2026-12-05

### TD-154 – Evidence identity has no admitted storage size

**Impact**: A permanent write refusal can block later drops from the same source.
**Found**: 2026-12-05, 0.30 plan review Finding 8
**Affects**: `EvidenceDrop`, `EvidenceLocator`, `EvidenceStore` and the evidence primary keys

**Context**: The JSONL parser accepts identities whose combined indexed representation can exceed PostgreSQL's B-tree entry limit. The inbox retains apply failures for retry, including this permanent refusal.

**Needs decision**: Choose a documented combined identity bound that also fits the vector key, or a bounded storage identity that preserves the public locator. Prove a terminal failure quarantines the drop and lets later drops proceed.

**Trigger**: Before accepting feeds with unbounded source-supplied identities.

Last reviewed: 2026-12-05

### TD-155 – Cursor recovery can reassign earlier Slack evidence labels

**Impact**: Restoring a cursor after a label change can change the audience for earlier records.
**Found**: 2026-12-05, 0.30 plan review Finding 10
**Affects**: `SlackHistoryFeed`, `EvidenceStore` and Slack feed label configuration

**Context**: Replay uses current labels and the evidence append contract replaces changed labels. The Slack guide describes this combined recovery and reconfiguration behavior.

**Needs decision**: Set a Slack replay policy that preserves already-ingested labels while ordinary append drops retain their update contract.

**Trigger**: When qualifying cursor recovery across a feed-label change.

Last reviewed: 2026-12-05

### TD-156 – Retained evidence can be withheld without a startup warning

**Impact**: An operator can lose evidence in research results after disabling the inbox and miss the diagnostic.
**Found**: 2026-12-05, 0.30 plan review Finding 11
**Affects**: `evidenceWithheldNotice`, S11 scenario 8 and PRD FR7

**Context**: The diagnostic checks whether inbox ingestion is enabled. Disabling ingestion leaves evidence available to search, so unsupported synthesis can still withhold it.

**Needs decision**: Reconcile the PRD's provider-based diagnostic with S11's inbox-disabled silence. Recommend reporting the provider capability directly without adding a database check to doctor.

**Trigger**: When reconciling the 0.30 research-provider diagnostics.

Last reviewed: 2026-12-05

### TD-153 – Codex classifier retries can exceed the content check deadline

**Impact**: availability – a timed-out classifier blocks even benign content under the default fail-closed policy.
**Found**: 2026-12-11, 0.29.1 classifier release qualification.
**Affects**: `CliContentClassifier`, `ContentScan`, and the live classifier benchmark.

**Context**: three 20-sample `gpt-6-luna` runs on Codex CLI 0.175.0 and 0.177.0 recorded p95 of 42.0–52.3 s. Eleven of 60 checks exceeded 15 s. Both slow calls in a separate trace reported HTTP 429. Six benign probes on 0.177.4 finished in 3.0–4.2 s, which leaves performance under shared load unqualified. The owner accepted this limitation for 0.29.1.

**Needs decision**: after comparing verdict accuracy and latency at lower reasoning effort and available speed tiers under representative shared load, decide whether to retain the 15 s deadline or offer a longer bounded deadline for Codex-only deployments. Keep fail-closed as the default. Make qualification assert the chosen p95 target, because the current benchmark only prints it.

**Trigger**: before changing classifier defaults or extending the deadline.

Last reviewed: 2026-12-14

### TD-150 – Nothing produces `TaskStatus.interrupted`; a task left `running` stays `running`

**Impact**: correctness – orphaned tasks never settle; a reserved status and its UI are unreachable
**Found**: 2026-10-20, architecture-doc verification (task-execution-architecture.md § status table)
**Affects**: `packages/dartclaw_core/lib/src/task/task_status.dart`, `TaskExecutor` (dispatches `queued` only), `server.dart` startup, task detail and list templates, CLI workflow progress

**Context**: `interrupted` has transitions (`running → interrupted → queued | cancelled`), labels, a task-detail banner ("The previous run stopped unexpectedly…") and CLI handling, but no code transitions into it. Nothing at startup or after a lost turn moves a `running` task with no active turn anywhere, so a task orphaned by a crash or restart (or by TD-149) stays `running` until someone cancels it.

**Needs decision**: add the producer (for example startup recovery: `running` tasks with no live turn → `interrupted`) or delete the status, its edges and its UI.

**Trigger**: crash-recovery work on tasks, or TD-149.

Last reviewed: 2026-10-20

### TD-149 – Push-back moves a task to `running` and nothing runs it

**Impact**: correctness – a pushed-back task without a channel origin is stuck; the push-back counter never counts
**Found**: 2026-10-20, architecture-doc verification (task-execution-architecture.md § 6.3)
**Affects**: `packages/dartclaw_runtime/lib/src/task/task_review_service.dart` (`push_back` → `running`), `TaskExecutor`, `Task.transition` (`pushBackCount`), push-back delivery in `service_wiring.dart`

**Context**: 0.12 decision D19 made push-back `review → running` with the feedback delivered as a new turn. Today delivery runs only when the task has a chat run origin, and it starts the turn on the origin's channel session, not through `TaskExecutor`, so nothing moves the task back to `review` afterwards. A task created in the web UI or API gets no turn at all. `TaskExecutor` dispatches `queued` tasks only, and its prompt composer already consumes `pushBackComment`, which only a `queued` re-run would reach. `Task.transition` increments `pushBackCount` only on `review → queued`, so the count stays 0 and the task page's three-push-backs warning never shows.

**Needs decision**: keep D19 and give the running task a completion path (and count push-backs on `review → running`), or reverse D19 to `review → queued` so the executor re-runs the task with the comment.

**Trigger**: any push-back or task review work.

Last reviewed: 2026-10-20

### TD-119 – Logical-agent session cancellation lacks caller-to-child causality

**Status**: Scheduled for Knowledge Interop & Steward Phase A (`0.next-knowledge-interop`). TD-110's dispatch seam landed in 0.25 (story S19), so the co-design partner now exists: build the typed caller-aware context on it rather than alongside it.
**Impact**: cancelled/timed-out callers can leave a child holding a worker
**Found**: 2026-08-09, 0.24 logical-agent session retrospective
**Affects**: inbound MCP dispatch context, `sessions_spawn`, `sessions_send`, logical-agent session ownership, turn cancellation

**Context**: A session tool creates and awaits a child session without receiving the caller session/turn identity. Caller cancellation therefore cannot identify its child, and the MCP server's 120-second `Future.timeout` returns without cancelling the underlying child future. A global “cancel active child” shortcut is unsafe with concurrent callers.

**Decision**: Add typed caller-aware MCP call context, a parent-turn → child-turn registry, and exact-child cancellation on parent cancellation or MCP timeout. Prove child-first completion, parent-first cancellation, timeout, sibling isolation, and exactly-once worker release. Build the typed context on the shipped MCP dispatch seam (`McpProtocolHandler`, 0.25), which already resolves the caller's authority, session and agent ids per dispatch.

**Target**: Knowledge Interop & Steward Phase A (`0.next-knowledge-interop`).

### TD-116 – One-shot workflow agents lack project/server-specific MCP curation

**Status**: Open – needs a requirements decision on a project-config MCP curation surface
**Impact**: security/attack-surface gap
**Found**: during 0.19 one-shot review runs; recorded 2026-08-07 (memory graduation)
**Affects**: one-shot codex/claude spawn paths (workflow one-shot runner, provider CLIs)

**Context**: One-shot review/implement agents lack a DartClaw config surface for project/server-specific MCP curation. Provider-wide isolation controls already exist: Claude's `inherit_user_settings: false` and Codex's `use_system_codex_home: false` can exclude the operator's global configuration. The remaining gap is selecting which inherited MCP servers a project may use.

**Candidate**: Knowledge Interop & Steward Phase A (`0.next-knowledge-interop`, flagged 2026-08-07). Decide at its PRD re-scoping whether the per-project/server MCP curation surface rides that milestone.

### TD-106 – Investigate deeper Codex restriction surface

**Candidate**: Knowledge Interop & Steward Phase A (`0.next-knowledge-interop`) – flagged 2026-09-03 as part of the guarded-dispatch debt sweep.
**Impact**: security hardening; provider capability gap
**Found**: 2026-05-14 21:22 CEST, complete-discover-project-split remediation FIS
**Affects**: Codex workflow task execution, MCP server scoping, profile config, `shell_environment_policy`

**Context**: Codex CLI currently has no native per-tool allowlist equivalent to Claude permission patterns. `allowedTools` is advisory for Codex, while read-only sandbox and approval policy carry the actual enforcement. A stronger restriction surface may exist through MCP server scoping, profile config, or shell environment policy, but that requires provider-specific investigation.

**Fix**: Research Codex-supported restriction levers, choose a minimal enforceable mapping for DartClaw workflow tool categories, and add contract tests plus a pinned-binary matrix showing which command, file-change, MCP, and web-search operations actually emit approvals.

**Trigger**: Need to run non-read-only Codex workflow steps with a narrowed tool surface, or upstream Codex adds a stable per-tool allowlist/profile capability.

Last reviewed: 2026-05-18

### TD-095 – Runtime-artifacts subdirectory ownership convention

**Impact**: design coupling
**Found**: 2026-04-30 S80 mixed-review remediation
**Affects**: `packages/dartclaw_workflow/lib/src/workflow/workflow_executor_helpers.dart`

**Context**: `WorkflowExecutor` pre-creates `<runtime-artifacts>/reviews/` so the current built-in `dartclaw-review --output-dir "{{workflow.runtime_artifacts_dir}}/reviews"` steps satisfy AndThen's existing output-directory precondition. This works for S80, but it couples the engine to one consumer's subdirectory convention. A future user-authored workflow that uses `{{workflow.runtime_artifacts_dir}}/screenshots` with a tool that requires the directory to exist would need its own preflight convention or a broader engine policy.

**Current state**: Acceptable for S80 because the FIS explicitly requires the built-in review steps to use `/reviews`, and changing them to the root would be a re-spec rather than a remediation.

**Fix**: Decide the runtime-artifact subdirectory ownership contract before adding another consumer: either consumers must create their own subdirectories, or workflow YAMLs should pass the runtime-artifacts root directly and let artifact filenames disambiguate.

**Trigger**: adding a second runtime-artifacts consumer, introducing architecture/e2e/screenshot artifacts, or revising the S80 `/reviews` convention.

Last reviewed: 2026-05-18

### TD-051 – Task accept flow is coupled to review transitions

**Impact**: feature friction and lifecycle rigidity
**Found**: 0.14.1 workshop polish plan review (2026-03-24)
**Affects**: `packages/dartclaw_runtime/lib/src/task/task_executor.dart`, `packages/dartclaw_runtime/lib/src/task/task_review_service.dart`, `packages/dartclaw_core/lib/src/task/task_status.dart`

**Context**: Task completion currently flows through `running -> review`, and the real accept-side effects live in `TaskReviewService`: local merge, project-backed push/PR creation, artifact persistence, and cleanup. This works well for manual review, but it makes "auto-accept on completion" awkward because acceptance behavior is not exposed as a reusable lifecycle operation. The state machine does permit `running -> accepted`: `reviewMode: auto-accept` (and `worktree-only` on a task without a worktree) takes it directly from `TaskExecutor`, without `TaskReviewService`'s accept side effects, so any future simplification must either preserve the current review hop or refactor the lifecycle model deliberately.

**Current resolution for 0.14.1**: Keep the existing lifecycle and implement the simple path (`running -> review -> accepted` via immediate system accept) rather than expanding the state machine.

**Future fix**: Extract acceptance side effects into a shared accept service or method callable from both manual review and system-driven accept flows. Re-evaluate whether a direct `running -> accepted` transition is worth the broader lifecycle, UI, and SSE changes only when there is a stronger product reason than workshop polish.

**Trigger**: Any future work on auto-accept, review policy variants, approval automation, or task lifecycle simplification.

Last reviewed: 2026-05-18

### TD-134 – Two write-path halves remain: the load sweep is blind below an entry key, and a section PATCH still replaces wholesale

**Impact**: a typo inside an operator-named entry is accepted silently at load; a partial section write deletes the entries it omits
**Found**: 2026-08-20, during the 0.25 config constraint-evaluator work. **Narrowed 2026-08-28** once the entry-shape half was closed.
**Affects**: `DartclawConfig.load`'s unknown-key sweep (`packages/dartclaw_kernel/lib/src/config_accept_set.dart`, `config_parser.dart`), `ConfigWriter`, `PATCH /api/config`

**Closed on 2026-08-28**: the declared entry shape now has a production consumer. `ConfigValidator` descends into every `objectMap` / `objectList` field and judges each entry's *declared* keys through the one `FieldConstraints` evaluator, on the same single validation pass, so a per-entry key that decides placement or posture (`agent.agents.<id>.execution`, `providers.<id>.approval`) is refused at write time instead of at the next boot. The bespoke per-trigger checks in `_validateGitHubRequirements` were deleted as a second answer to the same question — they also refused a config the loader accepts, since `event` and `workflow` default when omitted.

**What remains, and why each is its own decision:**

1. **The load sweep stops at a registered path rather than descending into it**, because `ProviderEntry.options` absorbs unnamed `providers.<id>` keys by design and `dartclaw init` writes `auth_method` / `model` there — descending would refuse a config DartClaw writes itself. So `providers.claude.pool_sizee` and `agent.agents.x.toolz` are still accepted silently at load. `ConfigValidator` is a write-path authority (the config API, the settings form, `ConfigWriter`) and is not consulted by `DartclawConfig.load`, so the entry-shape pass does not reach this.
2. **Undeclared keys inside an entry are accepted, deliberately.** No `ConfigEntryShape` declares whether an entry is closed, and several are open on purpose. Refusing them needs a per-entry openness axis on the shape — the same declaration (1) needs.
3. **A section `PATCH` still replaces the whole YAML node**, so a write of `providers` deletes every entry it does not carry. Validating an entry's contents cannot see an entry that is absent; refusing this needs either merge semantics for object-valued sections or a comparison against current state, neither of which the validator has.

**Needs decision**: whether `ConfigEntryShape` gains a per-entry openness declaration — which would close (1) and (2) together by letting the load sweep descend exactly as far as a shape says it may — and separately whether a partial `PATCH` of an object-valued section merges rather than replaces.

Last reviewed: 2026-08-28

## Low
<!-- Severity: cosmetic, minor consistency, or opportunistic cleanup. Address when convenient. -->

### 0.23 release-close decision debt

| Ledger | Deferred cleanup | Reason |
|---|---|---|
| D02 | Resolve seven remaining app-owned CSS shadows | Seven app-owned shadows remain; deleting them needs a page-by-page ownership decision so live-only behavior is not lost. |
| D04 | Define an orphan/unstyled-class scanner contract | An orphan/unstyled-class scanner needs an exemption contract for JS hooks, state classes and third-party markup. |
| D15 | Stabilize knowledge total-page semantics | Stable total-page semantics need a product decision and service-query correction. |
| D16 | Define legal effort/provider metadata values | Legal effort/provider value sets require product decisions and `FieldMeta.allowedValues` changes. |
| D17 | Define an effective-default metadata contract | `FieldMeta` has no effective-default surface, so settings cannot truthfully display defaults without a metadata contract change. |
| D29 | Retire ignored task SSE icon fields | Removing `iconChar` and `compactEventIconChar` needs an API-compatibility ownership decision; all UI consumers already ignore them. |
| C01 | Repair the light foreground ladder | `.delivery-badge` is 3.62:1 and existing 10–12px badge/code pairings remain below AA; repairing them requires coordinated foreground-ladder re-spacing rather than isolated retunes. |
| C02 | Retone the fifth identicon gradient | `.identicon--5`'s second `--sky` stop measures 2.31:1 against its initials; the gradient needs a coordinated design retone. |
| C05 | Inject deterministic time into relative-date tests | The same-year test can go vacuous early each year; a deterministic fix needs an injected `now` contract across shared callers. |
| C08 | Reconcile the dialog-tab selector contract | Canon's descendant `.dialog .tabs` rule is gate-pinned while the intended direct-child contract needs a specification amendment. |
| C10 | Unify live-task timestamp formatting ownership | Live task polling still writes raw ISO values; changing it needs one owner for server/local formatting across the update path. |
| C11 | Define the restart-required dispatch contract | A listener exists but no producer dispatches `restart-required`; defining the trigger is a product/runtime contract decision. |
| RP01 | Bound audit-dashboard reads | The dashboard polls and fully scans every retained audit partition. A cap changes filter/pagination completeness, while caching or indexing adds state; define the supported event volume and whether the dashboard promises full retained-history queries before choosing the mechanism. |

**Chat & Session Experience candidates (flagged 2026-08-07)**: the UI-canon rows above (C01, C02, C08, C10, C11) touch the same surfaces and canon that Chat & Session Experience (`0.next-chat-and-sessions`) reworks — decide take-or-defer at its PRD time, alongside the decided items below.

#### Decided 2026-08-07 (operator) – awaiting scheduling, raise at Chat & Session Experience planning (`0.next-chat-and-sessions`)

| Ledger | Decision |
|---|---|
| D13 | Link-style chips never carry a selected state. Switch the knowledge-hub layer filter from `a.chip` + unstyled `aria-current` to the canon tabs pattern (as the workflow-list status filter already does). Zero canon change; selection vocabulary belongs to tabs and toggle chips. |
| D14 | Add a muted/disabled status-dot variant to the canon status ladder; stop mapping disabled to idle. |
| C06 | Dedupe repeated-poll outage feedback to one persistent toast per failing poll source, cleared on recovery. Polling cadence unchanged. |
| C09 | Amend canon with a keyboard/ARIA disclosure primitive (native button/details-summary + `aria-expanded`), aligned with the tool-call disclosure card, and apply it to workflow-step disclosure. |

### TD-117 – Working-directory / project-template resolution re-derived at ≥4 sites

**Status**: Open – needs an architecture decision (consolidate into one resolved-once value)
**Impact**: individual sites are patched; duplication invites regressions
**Found**: during 0.18/0.19 standalone fixes; recorded 2026-08-07 (memory graduation)
**Affects**: workspace-root, session-binding, and artifact-commit template-resolve sites; task-executor preflight

**Context**: Effective working directory / project-template resolution is derived independently at four-plus sites with subtly different fallback logic (unset `{{PROJECT}}` null-resolution was fixed site-by-site). Structural consolidation is needed to stop whack-a-mole fixes.

### TD-096 – Workflow runtime-artifacts retention and garbage collection

**Impact**: operational cleanup
**Found**: 2026-04-30 S80 mixed-review remediation
**Affects**: `<data_dir>/workflows/runs/<runId>/runtime-artifacts/`

**Context**: S80 intentionally keeps per-run runtime artifacts for post-mortem inspection and does not purge them. That is useful during the experimental phase, but long-lived operators running many workflows can accumulate review reports and merge-resolve attempt JSON indefinitely.

**Current state**: Acceptable for S80 because retention policy was explicitly out of scope and runtime artifacts are useful for debugging.

**Fix**: Add an operator-visible retention policy for workflow runtime artifacts, either as a configurable age/count-based cleanup job or as documented manual cleanup guidance backed by a CLI command.

**Trigger**: operator reports of `<data_dir>/workflows/runs/` disk-usage growth, first 0.16.5+ multi-tenant operator, or a runtime-data retention policy pass.

Last reviewed: 2026-05-18

### TD-093 – Runtime-artifacts claims lose tie-breaks to colliding worktree-relative files

**Impact**: edge-case artifact resolution
**Found**: 2026-04-30 S80 mixed-review remediation
**Affects**: `packages/dartclaw_workflow/lib/src/workflow/context_extractor.dart`

**Context**: `_fileSystemOutputRoots` checks the worktree before the runtime-artifacts root. For `review_report_path` claims that are relative paths, a stale colliding worktree file such as `reviews/foo.md` can win over the actual runtime-artifacts file. The built-in happy path asks agents to emit absolute paths, so this is only exposed by stale or malformed relative claims.

**Current state**: Acceptable for S80; absolute runtime-artifacts claims and runtime-root-relative claims are covered, and no concrete operator failure exists.

**Fix**: For output keys that preserve runtime-artifacts roots, try the runtime-artifacts root before the worktree; alternatively document the tie-break rule if worktree-first remains intentional.

**Trigger**: operator report of a remediation step reading a stale worktree review report, or any context-extractor refactor that touches `_fileSystemOutputRoots`.

Last reviewed: 2026-05-18

### TD-092 – Revisit `ArtifactCommitResult.skippedPaths` after runtime-artifact cleanup

**Impact**: API cleanup
**Found**: 2026-04-30 S80 mixed-review remediation
**Affects**: `packages/dartclaw_workflow/lib/src/workflow/workflow_artifact_committer.dart`

**Context**: S80 removed the runtime-artifact advisory skip path, leaving `ArtifactCommitResult.skippedPaths` mostly useful only for general failure reporting. The FIS explicitly left the keep-vs-drop choice to implementer judgment.

**Current state**: Acceptable for S80; production failure paths still populate `skippedPaths`, and tests still inspect it.

**Fix**: On the next artifact-committer API cleanup, decide whether `skippedPaths` remains a generally useful failure-detail field. Drop it only if no production caller or test still relies on the value.

**Trigger**: workflow artifact committer refactor, resolver result-shape cleanup, or repeated confusion around skipped path semantics.

Last reviewed: 2026-05-18

### TD-087 – `WorkflowService.dispose()` / `cancel()` perform `O(allTasksEver)` task scans

**Impact**: perf – slow shutdowns at scale
**Found**: 2026-04-30 deeper code review of `dartclaw_workflow` (H29)
**Affects**: `workflow_service.dart:556-579, 434-446`

**Context**: `dispose()` iterates `_activeExecutors.keys` then calls `_taskService.list()` over every task ever and filters; `cancel()` follows the same pattern. For any nontrivial deployment this is `O(allTasksEver)` per shutdown / cancel. Compounds because `dispose()` then waits on every executor to finish *after* signalling cancellation – slow shutdowns under load.

**Fix shape**: introduce `taskRepository.listByWorkflowRunIds(Iterable<String>)` (or equivalent indexed query); replace the broad list-and-filter pattern. Alternative: maintain a per-run task-id set in memory.

**Trigger**: a deployment with >10k tasks experiences slow `dartclaw serve` shutdown or a per-run cancel taking visible wall time; or any storage-side index refresh.

**References**: 2026-04-30 deeper code review consolidated report (H29).

Last reviewed: 2026-05-18

### TD-081 – `_resolveReapWorkingDirectory` orphan-task fallback uses `_projectDir` (the runtime directory)

**Impact**: bounded operational risk – orphan reaping for true-orphan tasks
**Found**: 2026-04-30 0.16.4 sub-plan inventory (originally documented inline in `phase-22-s37-s39-implementation-notes-2026-04-21.md` §"Open residual gaps")
**Affects**: orphan-turn detection / reaper paths around `WorktreeManager` / project-dir resolution

**Context**: `_resolveReapWorkingDirectory` falls back to `_projectDir` (the runtime directory) when no project binding is recoverable for an orphan task. The full fix encodes `projectId` into the worktree path scheme so the reaper can recover the correct project dir without a fallback. Explicitly out of scope per S37 boundary; documented inline rather than booked.

**Fix shape**: encode `projectId` into the worktree path scheme; teach the reaper to parse it; remove the `_projectDir` fallback.

**Trigger**: orphan-task reaping observed using the wrong project dir in production; or any worktree-path-scheme refactor.

Last reviewed: 2026-05-18

### TD-075 – Codex token-accounting follow-up (model-switch tax)

**Impact**: accounting precision
**Found**: 2026-04-30 0.16.4 sub-plan inventory (`final-gap-closure-ledger.md` Part 13 – TOKEN-EFFICIENCY F4 + F5)
**Affects**: Codex harness token accounting; cross-ref TD-066

**Context**: `continueSession` chains under Codex are not measured against the model-switch tax (Codex re-charges for state when the model changes mid-chain). The numbers are likely small but unmeasured.

**Fix shape**: Add token-tax measurement in the cross-harness consistency suite (private FIS `s43-token-tracking-cross-harness-consistency`). This fits alongside any TD-066 work on the Task model.

**Trigger**: TD-066 schema migration or a user reports unexplained token accounting drift on Codex.

**References**: `dartclaw-private/docs/specs/0.16.4/prd.md` § Carry-over Tech Debt → Closure-ledger explicit deferrals (TOKEN-EFFICIENCY F4).

Last reviewed: 2026-05-18

### TD-066 – Workflow token metrics live on `task.configJson` with `_workflow*` underscore-prefixed keys

Promoted: 0.17 planning candidate
Last reviewed: 2026-05-18

**Impact**: architectural smell – accounting state mixed with declarative config
**Found**: Workflow E2E test + runtime code review (2026-04-28; finding M11)
**Affects**: `packages/dartclaw_core/lib/src/task/task.dart` (configJson surface), `packages/dartclaw_workflow/lib/src/workflow/foreach_iteration_runner.dart` and `packages/dartclaw_runtime/lib/src/task/task_executor.dart` (writers), `packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart` `_tokenMetric` helper (reader), preserved-artifact JSON schema downstream of S25.

**Context**: Per-step workflow token accounting (`_workflowInputTokensNew`, `_workflowCacheReadTokens`, `_workflowOutputTokens`) is stored on `Task.configJson` with underscore-prefixed keys to keep them out of the canonical config surface. Mixing accounting state with declarative config is a real smell – convention-by-prefix instead of type system, no compile-time enforcement that readers go through the right helper, and refactoring is hand-wavy because every consumer has to know the prefix dance.

**Fix shape**: introduce a dedicated `Task.tokenMetricsJson` (or a sibling KV record) carrying the typed metrics. Phased migration: dual-write to both surfaces for one release, switch readers, drop the underscore-prefixed keys. Touches the `Task` model + repository schema, every writer (`TaskExecutor`, `ForeachIterationRunner` token bookkeeping), every reader (the test helper, the artifact-payload assembly in S72's `WorkflowExecutionRecorder`, any future analytics surface), and a small migration to delete legacy fields after readers cut over.

**Why deferred**: invasive cross-cutting refactor; wrong-sized for a remediation slot in 0.16.4 (S73's scope is already broad and mixes runtime + skill-doc + YAML changes). Better as a focused FIS in a future milestone where the `Task` model is naturally being touched.

**Source review**: `docs/specs/0.16.4/prd.md` (private repo) § Carry-over Tech Debt → Advisory DECIDE items, finding M11.

**Trigger**: when the `Task` model is being touched for an unrelated reason, or when a third writer/reader of the per-step metrics surface needs to be added (the third call site is the signal that the prefix convention has officially outgrown its space).

### TD-029 – Global template loader remains process-global

**0.16.5 disposition**: **Carry forward (S23 triage decision).** `TemplateLoaderService` already exists as a real class in `packages/dartclaw_runtime/lib/src/templates/loader.dart`; the seam (class-vs-singleton) is the load-bearing piece and that already shipped. Adding the `@Deprecated('use injected TemplateLoaderService')` annotation to the global `templateLoader` getter would emit `deprecated_member_use_from_same_package` at every consumer site, cascading under `dart analyze --fatal-infos` – out of scope for housekeeping. Defer the deprecation push to a natural caller-migration window.

**Impact**: testability and coupling
**Found**: 0.4 review (AS-6)
**Affects**: `packages/dartclaw_runtime/lib/src/templates/loader.dart`, template rendering call sites

**Context**: The old `late` initialization footgun has been reduced: the loader now uses a nullable backing field, throws a clearer `StateError`, and tests can call `resetTemplates()`. The `TemplateLoaderService` class shape exists; what remains is migrating render call sites away from the `templateLoader` global getter.

**Fix**: Add `@Deprecated('use injected TemplateLoaderService')` to the global getter and migrate `composeServer` / page-render call sites to receive an injected instance. The cascading caller migration is the bulk of the work.

**Trigger**: Next time template loading or server boot wiring (`server_composition.dart`, `lib/src/web/pages/`) is materially refactored – the deprecation push then rides along with the natural caller-touching work instead of becoming its own cascade.

Last reviewed: 2026-05-18

### TD-143 – `dartclaw config get` is not on the one config schema source

**Impact**: wrong answer for a registered key, no data loss
**Found**: 0.25 S10/S11 ledgers; verified 2026-09-05 on `feat/0.25.1`
**Affects**: `apps/dartclaw_cli/lib/src/commands/config/config_get_command.dart`, `ConfigSerializer.toJson` (`/api/config`)

**Observed**: the command uses `ConfigMeta.fields` only to translate a YAML path to a JSON key, then looks the value up
in the `/api/config` JSON, which emits a fixed per-channel subset. A registered-but-unemitted key prints
`Unknown config key`, and neither type nor reload tier is ever printed. S10's acceptance scenario was amended to
`_meta.fields` and `config set`; the `config get` half was assigned to S11 and never decided.

**Needs decision**: answer from the registry (`_meta.fields`, value read from wherever the runtime holds it) or widen
`ConfigSerializer` to every registered key. Either changes what `/api/config` promises.

Last reviewed: 2026-09-05

### TD-145 – `/api/goals` is half-surfaced

**Found**: 0.25 deletion gate (the audit's "dead" claim was falsified, so the subsystem was preserved); verified 2026-09-05
**Affects**: `packages/dartclaw_runtime/lib/src/api/goal_routes.dart`, `templates/tasks.html` goal `<select>`

**Observed**: the API is the only creation and deletion path, so the tasks page's goal select is empty on a fresh
install until someone POSTs a goal.

**Needs decision**: product – give goals a first-class surface, or retire the subsystem deliberately.

Last reviewed: 2026-09-05

### TD-146 – `TaskFailureReason.turnFailure` is one retry-dedup key for every non-completed turn

**Found**: 0.25 S02 ledger; verified 2026-09-05
**Affects**: `packages/dartclaw_runtime/lib/src/task/task_failure_kind.dart`, `task_executor.dart` (the `turnFailure`
call site), `task_budget_policy_failure.dart` (the dedup compare)

**Observed**: retry dedup compares `TaskFailureKind.key` – two consecutive failures under one key stop the retry loop –
and the executor maps every non-completed turn outcome to `turnFailure`, so a timeout followed by an unrelated stream
failure dedupe as one reason. The 0.25 typed-failure work moved the key write to where it is read; it did not split the
kind.

**Needs decision**: which turn outcomes are distinct retry reasons (a taxonomy over `TurnOutcome.status`).

Last reviewed: 2026-09-05
