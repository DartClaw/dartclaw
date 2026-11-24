# 0.29 preflight: FR3 publish path and input read path

Written 2026-11-20 17:44 CET. Read-only research against `dartclaw-public` at `7f3b80fba` (0.28.1). Every line
reference is read with `git show 7f3b80fba:<path>`. The checkout itself is on `feat/0.29` (HEAD `93b2df644`, which
differs from `7f3b80fba` only in `safe_process.dart`) and holds another session's uncommitted container-isolation
edits, so the working tree was not used for evidence. Paths are relative to `dartclaw-public`. "Inferred" marks a
claim I reasoned to and did not read.

## Q1. One PR per proposal from one run

### The publish path today

- Bundled definitions: `implement-prd` and `implement-story` set `gitStrategy.publish: {enabled: true, pullRequest: pull_request}`
  (`packages/dartclaw_workflow/lib/src/workflow/definitions/implement-prd.yaml:27-34`, `implement-story.yaml:23-25`);
  `code-review` sets `publish.enabled: false` (`code-review.yaml:27-31`).
- Model: `WorkflowGitStrategy.publish` (bool) and `publishPullRequest` (one context key holding `{title, body}`)
  (`packages/dartclaw_workflow/lib/src/workflow/workflow_definition.dart:1090-1096`). Validation: `pullRequest` needs
  `publish.enabled` and a step that declares that output key (`validation/workflow_git_strategy_rules.dart:89-107`).
- Integration branch: created once per run at start when `integrationBranch: true`
  (`workflow_git_lifecycle.dart:15-59`), named `dartclaw/workflow/<runToken>` or `.../integration` for per-map-item runs
  (`workflow_git_port.dart:2-5`); the host creates it from the project's base ref
  (`packages/dartclaw_runtime/lib/src/runtime/service_wiring_workflow.dart:116-134`). Child tasks take it as `_baseRef`
  (`workflow_task_factory.dart:178-181`); map-item worktrees use branch `dartclaw/task-<taskId>`
  (`packages/dartclaw_runtime/lib/src/task/worktree_manager.dart:357`) and promote into the integration branch by
  `merge` by default (`step_config_policy.dart:43-51`).
- Publish runs **once, at run completion**: `_completeRun` calls `_runDeterministicPublish` only when
  `gitStrategy.publish == true` (`workflow_executor.dart:1000-1009`). `runDeterministicPublish` resolves **one** branch
  (the integration branch, else `BRANCH`), reads **one** authored PR from the single `publishPullRequest` key, makes
  **one** `publishWorkflowBranch` call and writes single-valued `publish.status/branch/remote/pr_url/error` context keys
  (`workflow_git_lifecycle.dart:62-144`).
- Host side of the callback (`service_wiring_workflow.dart:159-196`): connected runs go to
  `publishWorkflowBranchWithProjectAuth` (`:495-545`): push (local or credentialed, `:522-535`), then
  `_finishWorkflowPublish` opens the PR only when `resolvedProject.pr.strategy == PrStrategy.githubPr` (`:540`), and
  records branch and PR as artifacts of the run's **last** task (`:379-456`). The zero-server lane
  (`localFallbackDir != null`) passes a `prCreator` only when supplied; "production leaves it to the operator" (`:279-283`).
- Before push, publish inspects the candidate; if the branch changes an execution-surface path it returns `held` and
  the run goes to awaiting approval (`workflow_git_support.dart:636-670`, `workflow_git_candidate.dart:60-106`,
  `workflow_executor.dart:1010-1023`). The paths are `.mcp.json`, `.envrc`, `.vscode/tasks.json`,
  `.vscode/settings.json`, `mise.toml`, and anything under `.claude/`, `.codex/`, `.husky/`, `.githooks/`,
  `.github/workflows/` (`packages/dartclaw_runtime/lib/src/task/execution_surface.dart:5-13`).
- PR creation: `PrCreator.create` POSTs `/repos/<owner>/<repo>/pulls` with head = branch, base =
  `project.defaultBranch`, `draft` and `labels` from the project's `PrConfig` (`packages/dartclaw_runtime/lib/src/task/pr_creator.dart:73-166`).
  An authored body is scrubbed and gets a host header naming the task (`:179-187`). It has no GET; FR4's state refresh
  needs new code (`:112-158` is the only request).

### Who holds `github-token`

- Credentials live in `config.credentials` (`CredentialsConfig`); a `github-token` entry is `CredentialType.githubToken`
  (`packages/dartclaw_kernel/lib/src/credentials_config.dart:8-9,82-84,106`).
- `PrCreator` is built with `config.credentials` in the host (`packages/dartclaw_runtime/lib/src/runtime/task_wiring.dart:173`)
  and puts the token only into its own `Authorization` header (`pr_creator.dart:95-109`), after checking a github.com
  remote, a `credentialsRef`, and a present github-token entry (`:80-101`).
- Pushes get the token through a host-built git env (`git_credential_env.dart:41-80`), applied to host git subprocesses.
- Bash steps get an allowlist-sanitized env (`bash_step_runner.dart:166-176`, allowlist `workflow_runner_types.dart:301-313`).
- Inferred: no agent harness receives the token. I did not trace every provider spawn env.

### Can one run open N PRs today?

No, through the workflow publish path. Exactly one publish per run, one branch, one PR (evidence above). Two other
routes were checked:

- **Child tasks**: a workflow child task never pushes or opens a PR on accept. `isWorkflowOwnedGitTask => workflowRunId != null`
  (`packages/dartclaw_core/lib/src/task/task.dart:333`) excludes it from the accept-push path
  (`task_review_service.dart:267-272`), and workflow tasks are auto-accepted (`workflow_task_factory.dart:192`).
- **Standalone tasks through `task_create`**: an agent with `task_create` can create project-bound standalone tasks
  (`packages/dartclaw_runtime/lib/src/mcp/task_tools.dart:29-93`). Each one opens its own PR when it is accepted
  (`task_review_service.dart:381-412,507-521`). That is N PRs with no host change, but a second agent writes each
  change, the PR only opens on a separate human accept, the PR body is the task description (`pr_creator.dart:168-177`),
  and nothing links the PR to a proposal record. It does not meet FR3, so I rejected it.

### Smallest host change for N PRs, two shapes

**A. Publish per foreach item (engine change).**
- `WorkflowGitStrategy` gets a field naming a foreach step whose items publish separately (`workflow_definition.dart:1080-1213`,
  parser `workflow_definition_parser.dart:709-784`, validator `workflow_git_strategy_rules.dart:89-107`).
- `runDeterministicPublish` loops over that step's item tasks. Each item uses its own branch (`dartclaw/task-<id>`) and
  its own authored PR from the item's output, and writes per-item `publish.*` results.
- The callback signature already takes an arbitrary `branch` and `pullRequest` (`workflow_turn_adapter.dart:194-202`).
  `_recordWorkflowPublishArtifacts` would have to attach to the item's task instead of the last one
  (`service_wiring_workflow.dart:429-456`).
- The foreach must run `promotion: none`, which an explicit setting allows (`step_config_policy.dart:43-47`). The empty
  integration branch is then not published. Inferred: GitHub refuses a PR with no commits.
- Complication: the hold model holds one candidate per run (`context.executionSurfaceHold`, single value,
  `workflow_git_lifecycle.dart:101-112`). N `.claude/` proposals would need N holds.
- Complication: FR3's checks must run before the foreach, so they need a mid-run host step or tool. A completion hook
  would run too late.

**B. Host publishes each recorded proposal (runtime-only change; my pick).**
- The proposer step is read-only and emits a typed `proposals` output with problem, fix, target, cited ids and a patch.
- A host hook at run completion (precedent below) checks each proposal, stores it, and for each accepted project
  target:
  - creates `dartclaw/improve/<proposalId>` from the base ref (helper exists, `ensureWorkflowLocalBranch`,
    `service_wiring_workflow.dart:124-132`);
  - applies the patch in a temp worktree and commits;
  - calls the existing public `publishWorkflowBranchWithProjectAuth(branch:, pullRequest:)`
    (`service_wiring_workflow.dart:495-545`), which already picks PR or branch-only by `pr.strategy` (`:540`).
- The definition sets `publish.enabled: false`, so the gitStrategy publish is unused.
- Costs:
  - The patch is written by the model and can fail to apply. Inferred: this is less reliable than edits made in a worktree.
  - A `held` result (a `.claude/` path) needs handling outside the run-hold flow, because that function passes no
    `approvedCandidate` (`:505,527,534`).
  - The no-write rule becomes structural: the proposer step has no write tool, and only the host writes, only to the
    proposal branch.

### Fallback: one PR per run, one commit per proposal

- Needs no git host change. `integrationBranch: true` plus `publish: {enabled: true, pullRequest: <key>}` gives one
  authored PR per run (`workflow_git_lifecycle.dart:88-100`, `pr_creator.dart:117-120`).
- One commit per proposal comes from either of two existing mechanisms:
  - a foreach over proposals whose edit step declares the edited file as a `format: path` output, with
    `artifacts.commit: true` and a templated `commitMessage` (`workflow_artifact_committer.dart:172-222`; inferred
    that it fires once per iteration);
  - per-map-item worktrees with `merge` promotion, which give one merge commit per item (`step_config_policy.dart:48-51`).
- FR4 consequences:
  - One PR's merged or closed state resolves all N proposals together, so per-proposal approve and reject is lost.
  - The approval rate counts one merge as N approvals.
  - Proposal rows share one PR URL.
  - FR3's "one PR per proposal" criterion is not met.

### How the host knows a project has no GitHub PR strategy

- `Project.pr` is a `PrConfig`. Its `strategy` defaults to `branchOnly` (`packages/dartclaw_kernel/lib/src/project_runtime.dart:126-137,206`),
  and an unknown YAML value also falls back to `branchOnly` (`:115-121`). Publish (`service_wiring_workflow.dart:540`) and
  task accept (`task_review_service.dart:510`) both test `== PrStrategy.githubPr`.
- `githubPr` is not enough by itself. `PrCreator.create` also needs a github.com remote, a `credentialsRef`, and a
  present github-token entry (`pr_creator.dart:80-101`). If those are missing, publish **fails the run**
  (`service_wiring_workflow.dart:416-422` then `workflow_executor.dart:1005-1008`) instead of falling back.
- Projects with no remote publish locally (`service_wiring_workflow.dart:522-528`). The zero-server lane never opens
  PRs in production (`:279-283`).
- FR3's draft fallback therefore needs an up-front predicate (inferred composition): no project record, or
  `pr.strategy != githubPr`, or `describeProjectAuth(project)` not compatible (`pr_creator.dart:80`), or a run outside
  `serve`.

## Q2. Read path for the workflow's inputs

### Mechanism 1: DartClaw MCP tools served to a step's agent

- Interface: `McpTool` with `name`, `description`, `inputSchema`, a required `access` (read/write) and `call`
  (`packages/dartclaw_core/lib/src/harness/mcp_tool.dart:7-53`). `ContextualMcpTool.callWithContext` receives a
  transport-established `McpCallerContext` (authority, session, task, agent, turn) (`packages/dartclaw_runtime/lib/src/mcp/mcp_server.dart:58-96`).
- Registration happens in one place, `_registerMcpTools` (`packages/dartclaw_runtime/lib/src/runtime/service_wiring_mcp_tools.dart:5-166`),
  before start (`mcp_server.dart:176-186`). It is one global surface shared by every agent
  (`service_wiring_mcp_tools.dart:96-97`).
- Each own tool needs a `CanonicalTool` value (`canonical_tool.dart:8-97`) and an entry in the literal canonical map
  (`harness_wiring.dart:559-593`). An unmapped tool falls to `mcp_call`, and the container bridge never exposes
  `mcp_call` tools (`container/gateway/mcp_bridge_surface.dart:113-123`).
- Limiting a step to named tools: a step's `allowedTools` is a strict allowlist of canonical names, enforced by
  `TaskToolFilterGuard` (`packages/dartclaw_kernel/lib/src/task_tool_filter_guard.dart:5-66`; closed on an empty list
  for workflow surfaces, `harness_wiring.dart:1150-1152`). Docs: `docs/guide/workflows-reference.md:132-162`.
  - In containers, the same allowlist becomes the bridged MCP grant (`harness_wiring.dart:1299-1330`; test
    `packages/dartclaw_runtime/test/runtime/harness_wiring_bridged_grant_test.dart:251-272`).
  - Host workflow workers get **no** `/mcp` caller policy. Only logical agents do (`harness_wiring.dart:260-268`), so
    `tools/list` shows a step every tool and enforcement happens at the provider hook.
  - Codex treats the allowlist as advisory (`docs/guide/workflows-reference.md:162`). Inferred: on Codex a step could
    reach DartClaw tools outside its `allowedTools`.
- `/mcp` is off in headless (standalone) runs (`harness_wiring.dart:626-627,669`).
- Working example: `workflow_status` is a read-only own tool (`mcp/workflow_run_control_tools.dart:129-174`),
  registered at `service_wiring_mcp_tools.dart:64`, mapped at `harness_wiring.dart:577`, and used by the `eng-bot` agent
  (`dev/testing/profiles/channels/data/dartclaw.yaml:77-90`). No bundled or repo workflow **step** calls an own MCP tool
  today (grep over `*.yaml` and `packages/dartclaw_workflow/skills/**`).

### Mechanism 2: a `type: bash` step calling the `dartclaw` CLI

- A bash step runs on the host through `SafeProcess` with a sanitized env (`bash_step_runner.dart:108-176`). Defaults:
  workdir `<dataDir>/workspace`, timeout 60 s (`:143`), stdout capped at 64 KiB (`:25`). Declared outputs are extracted
  from stdout as `text`, `json` or `lines` (`:400-420`).
- Working example: `verify-all` in `.dartclaw/workflows/custom/implement-story-inline.yaml:169-177` (text output).
  JSON extraction is covered by `packages/dartclaw_workflow/test/workflow/bash_step_runner_test.dart:645-667`.
- The CLI is a connected HTTP client (`apps/dartclaw_cli/lib/src/commands/connected_command_support.dart:18-39`). It
  reads the token from `--token`, else `gateway.token`, else the data-dir `gateway_token` file (`:90-111`), so a bash
  step that runs it acts with full deployment authority. `HOME` is allowlisted, so the default config resolves. JSON
  output exists for `workflow runs` (`workflow/workflow_runs_command.dart:14,29`), `workflow status`
  (`workflow_status_command.dart:57`), and `tasks list|show` (`tasks/tasks_list_command.dart:8`, `tasks_show_command.dart:5`).
- No step calls the connected CLI today. The only CLI call in a workflow skill is the offline `workflow validate`
  (`packages/dartclaw_workflow/skills/dartclaw-validate-workflow/SKILL.md:14`).

### Where failure records live today

| Signal | Where | Evidence |
|---|---|---|
| Run failure | `workflow_runs.status` (`failed`), `error_message` | `packages/dartclaw_core/lib/src/storage/schema_identity.dart:280-285`, `workflow_executor.dart:976-983` |
| Step outcome | `workflow_runs.context_json` keys `<step>.status`, `step.<id>.outcome`, `<step>[i].status` | `bash_step_runner.dart:263,436`, `foreach_iteration_runner.dart:617,1235` |
| Step to task | `workflow_step_executions` (`workflow_run_id`, `step_index`, `step_id`, `step_type`, `map_iteration_index`) | `schema_identity.dart:241-245` |
| Step retry (`onError: retry`) | only logged; each attempt is a **new child task** (new uuid) for the same step | `step_dispatcher.dart:280-290`, `workflow_definition.dart:139-155` |
| Task retry | `tasks.retry_count`, `max_retries`; `config_json.lastError`, failure kind; `task_events` `statusChanged` with trigger `retry-in-progress` then `retry` | `schema_identity.dart:246-251`, `task_budget_policy_failure.dart:62-84` |
| Task error | `task_events` kind `taskError`, details `{message}` | `packages/dartclaw_core/lib/src/task/task_event.dart:4-48`, `task_budget_policy_failure.dart:54` |
| Turn error | `turns.is_error`, `error_type` | `schema_identity.dart:271-274` |
| Hold (publish or execution surface) | **current state only**: `context_json['_workflow.git.execution_surface_hold']`, run status `awaitingApproval`, `_approval.pending.stepId`; task holds in `config_json._executionSurfaceHold`, removed on resolve | `workflow_output_contract.dart:22`, `workflow_run_control_tools.dart:176-179`, `task_review_service.dart:255-263` |
| Step events | `WorkflowStepCompletedEvent` (outcome, reason), `WorkflowRunStatusChangedEvent`: **not persisted**; no events table exists | `packages/dartclaw_core/lib/src/events/workflow_events.dart:34-124`; table list in `schema_identity.dart` |

- `workflow_runs` has **no project column**. The project is `variables_json.PROJECT` (`workflow_git_lifecycle.dart:165-167`).
- Inferred: hold history is lost once a hold resolves, and step retries can only be derived by counting child tasks per
  `(workflow_run_id, step_id)`.

### Recommended read path: one host-filtered read-only MCP tool

- Shape: e.g. `improvement_signals(project)`. The host fixes the filter (FR1 rows with resolver kind `admin`, plus the
  failure records above, newer than the project watermark), takes no resolver-kind argument, and records the signal ids
  it returned against the calling run.
- The run is found from the caller's session: session, then `agent_executions`, then task, then
  `workflow_step_executions` (`mcp_server.dart:58-80`, `harness_wiring.dart:289-295`, `schema_identity.dart:238-249`;
  inferred join).
- Cost:
  - one tool class, one registration line, one `CanonicalTool` value, one canonical-map entry, and a docs table row;
  - works in container lanes once mapped;
  - Claude enforces the step allowlist; on Codex it is advisory;
  - the model decides whether to call the tool.
- Reusing FR1's general feedback tool is unsafe for FR3, because there the admin filter would be an argument the agent
  chooses. The NFR test "read path excludes all three" needs a filter the host fixes.
- Bash + CLI cost:
  - FR1 already promises a CLI command; failure records would need a new HTTP endpoint and a new CLI command;
  - the step always runs, and the supplied ids land deterministically in run context, which is its advantage;
  - it carries the full gateway token, needs `dartclaw` on the host `PATH` and a running server, hits the 64 KiB cap,
    and does not work in standalone runs (inferred);
  - a bundled definition in `dartclaw_workflow` would depend on the CLI binary.
- A third option is a new host step type that loads signals into context. It is deterministic and needs no token, but
  it adds DSL surface (a new `WorkflowTaskType`, `workflow_definition.dart:456-484`) and a port, because
  `dartclaw_workflow` depends only on kernel and core (`packages/dartclaw_workflow/pubspec.yaml`).

### Where FR3's deterministic checks can live

- **No existing step type fits.** `aggregate-reviews` is fixed-purpose (`aggregate_step_runner.dart:13-58`), and `bash`
  reaches host data only through the CLI.
- **Precedent for a host hook at run completion:** the follow-up draft. `collectFollowUpFindings` reads typed step
  outputs by preset name, and `createFollowUpDraft` writes a host record with a derived id, so a resumed completion does
  not duplicate it (`follow_up_draft.dart:12-70,105`, called at `workflow_executor.dart:1030,1049-1062`).
- **My pick: a hook keyed on a `proposals` output preset.** It runs every check:
  - distinct runs, with child tasks counted as their parent;
  - citations taken from the ids the read tool recorded;
  - a minimum of 3;
  - held-back pattern rows;
  - duplicate open proposals;
  - a rejection cut-off.

  It then stores proposals and drafts, publishes per Q1-B, and writes the watermark last. A run that fails earlier
  writes no watermark, which matches the FR3 Edge Case row.
- **Alternative: an MCP "record proposal" tool.** It gives the model immediate refusal feedback. But the model can skip
  it, any agent with the grant can call it (so it must check that the caller is an improvement-workflow run), and
  publishing from inside a tool call cannot handle a hold.
- **Not found:** an existing "one active run per project" guard. Grep in `workflow_service.dart` found none, so FR3's
  start refusal is new code over `variables_json.PROJECT`.

## Contradictions with the FR3 text and PRD

1. **One PR per proposal.** "Through the host's existing publish path, one PR per proposal" and the § Assumptions line
   are false today: the path makes one PR per run (`workflow_executor.dart:1000-1009`, `workflow_git_lifecycle.dart:81-100`).
2. **`.claude/` holds.** Project-local Claude skills sit under `.claude/`, an execution-surface path, so any PR touching
   them holds for in-DartClaw approval before the push (`execution_surface.dart:5-6`, `workflow_git_support.dart:659-669`).
   FR3 and US03 do not mention this approval before the PR exists. `.agents/skills/` and `<project>/workflows/` are not
   protected.
3. **Workflow-definition targets.** Project workflow definitions load from `<project checkout>/workflows/`, and only for
   config-defined projects at startup (`service_wiring.dart:1367-1369`, `project_definition_paths.dart:4-6`). This
   repo's own definitions live in the instance custom dir `.dartclaw/workflows/custom/` (`service_wiring.dart:1362`).
   For the DartClaw-on-DartClaw proving ground (§ Dependencies), the target path differs.
4. **Failure records are partial.** "Host-recorded failures (failed steps, retries, holds, task errors)" assumes records
   that are partly missing: holds keep no history, step events are not persisted, and step retries exist only as extra
   child tasks (table above). Error texts (`taskError.message`, `lastError`) are host-recorded but carry harness or tool
   output (inferred), so they are not more trusted than data.
5. **No project column.** `workflow_runs` has none (`schema_identity.dart:280-285`). The per-project watermark, the
   active-run refusal, and the parent-run mapping all key on `variables_json.PROJECT` unless the admitted transition
   adds a column.
6. **Fallback undercuts FR4.** The one-PR fallback breaks FR4's per-proposal state, approval rate and US04 (Q1
   fallback above).
7. **Credential failure fails the run.** FR3's last criterion ("no GitHub PR strategy configured") misses the case of
   `githubPr` with an unusable credential, which today fails the run instead of producing a draft
   (`pr_creator.dart:80-101`, `workflow_executor.dart:1005-1008`).

## Unknown

- Whether the artifact committer fires once per foreach iteration.
- How Codex enforces DartClaw MCP tool calls against a step's `allowedTools`.
- Whether any provider spawn path can expose the github token.
- How a publish hold's context is cleared after resume.

These were not traced to the line.
