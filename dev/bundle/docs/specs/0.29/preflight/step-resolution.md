# 0.29 preflight: where a workflow step's MCP servers, secrets and container profile are resolved

Written 2026-11-20 17:43 CET. Code read at `dartclaw-public` `7f3b80fba` (release 0.28.1), exported read-only with
`git archive`. Every `path:line` is relative to `dartclaw-public` at that commit. "Inferred" marks claims not read
directly.

Branch note: the public checkout is on `feat/0.29`, one commit past 0.28.1 (`93b2df644`, a behaviour-preserving
`SafeProcess` reorder), plus uncommitted edits from another session that implement ADR-064 "Container Isolation Is
Opt-In" (`dev/adrs/064-container-isolation-opt-in.md`, untracked) and touch `execution_policy_resolver_test.dart`,
`security_wiring.dart`, `container_posture.dart` (renamed to `container_runtime_selection.dart`). That work changes
the container-profile answer below in FR8's favour (see §3.3).

## 0. Answer in short

- `resolveStepConfig` (workflow, T2) resolves provider, model, effort, allowedTools, and also maxTokens, maxRetries,
  timeoutSeconds, turnTimeoutSeconds. The workflow tier then turns that into a `Task` row whose `configJson` holds
  model, effort, allowedTools, readOnly, needsWorktree and git settings. That row is the only hand-off.
- **None of MCP reach, secrets or container profile is decided per step, and none of them is decided in
  `dartclaw_workflow`.** All three are decided in `dartclaw_runtime` (T3), when the task executor picks up the queued
  task and the execution coordinator builds a worker:
  - container profile: `ExecutionPolicyResolver.resolveForTask` from `TaskExecutor._executionPolicyForTask`. Workflow
    tasks never declare a `securityProfile`, so this is **one value per deployment** (the task lane).
  - MCP reach: `HarnessWiring.createWorker` closure: `_bridgedMcpToolsFor` for container workers, a minted `/mcp`
    bearer plus the `TaskToolFilterGuard` allowlist for host workers. It is a function of (execution policy, step
    allowedTools, the deployment's registered tool set, `agent.disallowed_tools`).
  - secrets: `buildProviderSpawnEnvironment` overlays **one provider credential per provider**, resolved from live
    env and subscription-store state at each spawn. A project's `credentialsRef` (for example `github-token`) **never
    reaches the agent**: the host uses it for git operations on the step's behalf.
- So the logic can't become one function in `dartclaw_workflow`. Tier order forbids workflow → runtime, and the
  runtime-side decisions key on the `Task`/`ExecutionRequest`, not on the step. What works without changing dispatch
  behaviour is a two-tier composition. Each decision becomes a pure leaf function that dispatch already calls (after
  extraction), and a composed per-step function in `dartclaw_runtime` calls the same leaves for the view. §6 has the
  details.

## 1. `resolveStepConfig` (dartclaw_workflow, T2)

Signature: `ResolvedStepConfig resolveStepConfig(WorkflowStep step, List<StepConfigDefault>? defaults,
{WorkflowRoleDefaults? roleDefaults})`, at `packages/dartclaw_workflow/lib/src/workflow/step_config_resolver.dart:101-130`.

- **Inputs**: the step, the definition's `stepDefaults`, and the role defaults. Nothing else. No run, no context, no
  config object, no IO. It is pure.
- **Output** `ResolvedStepConfig` (`step_config_resolver.dart:61-81`): provider, model, effort, maxTokens, maxRetries,
  timeoutSeconds, turnTimeoutSeconds, allowedTools. Skill is not in it: the dispatcher reads `step.skill` directly
  (`step_dispatcher.dart:141-143`).
- **stepDefaults**: the first entry whose glob `match` hits `step.id` wins, and entries are not merged
  (`step_config_resolver.dart:106-114`, glob at `:88-93`). Each step field beats the matched default field
  (`:116-128`). Exception: `maxTokens` comes from the step only (`:124`), because `StepConfigDefault` has no maxTokens
  (`workflow_definition.dart:222-257`).
- **Role aliases**: `@workflow`, `@planner`, `@executor`, `@reviewer` (`step_config_resolver.dart:4-13`). An alias in
  provider or model is replaced by the role's configured value (`_resolveAlias`, `:132-148`). A specific role's null
  field inherits `@workflow`'s (`WorkflowRoleDefaults.resolve`, `:39-56`). An alias whose role sets nothing resolves
  to **null**, not to the alias. Dispatch then falls back to `agent.provider` (§2.1).
- **Effort**: step, then stepDefaults, then the role default. The role default applies only when the *provider* field
  is an alias (`:118`, `_resolveEffort` `:152-162`). The doc comment says "provider/model" (`:150-151`), but a step
  whose model alone is an alias does not inherit role effort. Tests cover only the case where both fields are aliases
  (`packages/dartclaw_workflow/test/workflow/step_config_resolver_test.dart:224-250`).
- **Role-defaults source**: `config.workflow.defaults.<role>` mapped by `workflowRoleDefaultsFromConfig`
  (`packages/dartclaw_runtime/lib/src/runtime/workflow_config_support.dart:4-16`). It is snapshotted once at wiring
  (`packages/dartclaw_runtime/lib/src/runtime/service_wiring.dart:800`, passed at `:1292`) and held by `WorkflowService`
  (`packages/dartclaw_workflow/lib/src/workflow/workflow_service.dart:195`, `:1147`). The fields are
  `ConfigMutability.restart` (`packages/dartclaw_kernel/lib/src/config_meta/server_fields.dart:156-162`).
- **Run-time input**: nothing in `resolveStepConfig` depends on workflow variables. Provider and model are parsed as
  literal strings (`workflow_definition_parser.dart:386`, `:907-913`) and never pass through the template engine. A
  `provider: "{{PROVIDER}}"` would reach dispatch as that literal (inferred from those lines and
  `step_dispatcher.dart:137-140`, not run).
- **Callers today** (all pass `definition.stepDefaults` and the same role defaults): dispatch
  (`step_dispatcher.dart:106`), the continue-session root (`workflow_executor_session_helpers.dart:73`), the foreach
  controller and project binding (`foreach_iteration_runner.dart:231-242`), `stepTouchesProjectBranch`
  (`step_config_policy.dart:117`), the skill preflight (`workflow_skill_preflight.dart:28`, `:305`), two validators
  (`validation/workflow_codex_allowed_tools_rules.dart:6`, `validation/workflow_step_type_rules.dart:412-416`), and
  the standalone CLI (`apps/dartclaw_cli/lib/src/commands/workflow/standalone_lifecycle_support.dart:307`, `:312`).

## 2. Path from a step to a running harness

### 2.1 Workflow tier: step to queued Task (dartclaw_workflow, T2)

`WorkflowExecutor._executeStep` in `packages/dartclaw_workflow/lib/src/workflow/step_dispatcher.dart:6-556`.

1. Non-agent types branch off before any resolution: bash (`:64-66`), approval (`:68-83`), aggregate-reviews
   (`:85-87`), loop (`:91-104`).
2. `resolveStepConfig` (`:106`).
3. Effective provider: the continue-session root's provider, else the step's, else
   `_skillPreflightConfig.defaultProvider` (`:136-140`, root rule at `workflow_executor_session_helpers.dart:67-90`).
   `defaultProvider` is `config.agent.provider`
   (`packages/dartclaw_runtime/lib/src/runtime/workflow_skill_preflight_config.dart:6-15`). The same chain is copied in
   `workflow_skill_preflight.dart:295-306` and `standalone_lifecycle_support.dart:300-314`.
4. `_buildStepConfig` → `buildStepConfig` (`workflow_executor_helpers.dart:119-141` →
   `workflow_task_factory.dart:123-194`) writes `configJson`: Claude host permission posture (`:137-155`), model,
   effort, tokenBudget, allowedTools, turnTimeout (`:156-162`), `readOnly` from `stepIsReadOnly` (`:163-166`),
   `needsWorktree` (`:167-173`), `_baseRef` from the `BRANCH` variable or the integration branch (`:174-181`),
   `_workflowGit` (`:182-190`), and `reviewMode` (`:192`). It is pure apart from `run.id` and the context reads at
   `:174-181`. **It writes no `securityProfile`, no MCP setting and no credential.** No source under
   `packages/dartclaw_workflow/lib` mentions `securityProfile` (checked with `rg` on the working tree).
5. Project id: `_resolveProjectId` templates `definition.project` (for example `"{{PROJECT}}"`,
   `definitions/implement-story.yaml:17`) against the run context, gated by `shouldBindWorkflowProject`
   (`workflow_executor_session_helpers.dart:6-57`, `step_config_policy.dart:86-108`).
6. `createWorkflowTaskTriple` inserts AgentExecution, Task and WorkflowStepExecution in one transaction
   (`workflow_task_factory.dart:23-120`). It adds `DARTCLAW_STEP_ARTIFACTS_DIR` to the task as `stepArtifactsEnv`
   (`:56-65`) and strips workflow-only keys, `model` among them (`:84`, `:236-258`). The model lives on the
   AgentExecution instead (`:72`).

### 2.2 Runtime tier: queued Task to worker (dartclaw_runtime, T3)

`TaskExecutor._pollOnceInner` in `packages/dartclaw_runtime/lib/src/task/task_executor.dart:243-381`.

1. Provider: `task.provider`, else the default provider, else the primary lane's provider
   (`_effectiveProviderForTask`, `:396-407`).
2. **Container profile**: `_executionPolicyForTask` → `_taskPolicyResolver.resolveForTask(securityProfile:
   TaskConfigView(task).securityProfile)` (`:301-313`, `:412-415`). `TaskConfigView.securityProfile` reads
   `configJson['securityProfile']` (`packages/dartclaw_runtime/lib/src/task/task_config_view.dart:79-85`). Workflow
   tasks never carry that key (§2.1, step 4), so the profile is `null`. `resolveForTask(null)` selects
   `tasks.execution`, else `container.enabled ? container : host`, with profile `workspace`
   (`packages/dartclaw_runtime/lib/src/execution_policy_resolver.dart:112-134`, `:258-303`). The resolver is built
   with the deployment's `availableContainerProfiles` (`harness_wiring.dart:652-656`; standalone fallback at
   `task_executor.dart:121-122`).
3. Lease: `_executions.acquire(ExecutionRequest(surface: workflow, providerId, policy, allowedTools, artifactsDir,
   spawnEnvironment))` (`task_executor.dart:318-335`). `spawnEnvironment` holds the step-artifacts dir plus the
   merge-resolve branch variables (`packages/dartclaw_runtime/lib/src/task/workflow_one_shot_runner.dart:35-44`;
   variables at `packages/dartclaw_workflow/lib/src/workflow/merge_resolve_coordinator.dart:505-511`). None of them is
   a secret.
4. **Harness selection**: the workflow surface always takes the worker lane
   (`packages/dartclaw_runtime/lib/src/execution_coordinator.dart:221-231`). It never reuses a cached worker, because
   a workflow request counts as execution-scoped (`execution_models.dart:80-81`, `execution_coordinator.dart:381-412`).
   Every workflow task therefore gets a fresh worker from `createWorker` (`execution_coordinator.dart:308-320`). The
   worker identity is (providerId, policy) (`execution_models.dart:34-39`).
5. The persisted container profile is written to `containerJson` at execution start (`task_executor.dart:458-462`).
   The prompt scope is `task` for workflow tasks (`:807-817`).

### 2.3 Worker construction: `HarnessWiring` `createWorker` closure

`packages/dartclaw_runtime/lib/src/runtime/harness_wiring.dart:1074-1246`. Per worker, so per workflow task:

- **Profile check**: the provider entry must allow the profile (`:1075-1084`). Every provider gets the same profile
  list, the deployment's available profiles or `workspace` (`:725-729`). The provider/credential inventory verdict is
  checked at `:1085-1096`.
- **MCP**:
  - The DartClaw MCP URL is global, `http://localhost:<port>/mcp`, and is set only when MCP is enabled: not headless,
    and the gateway is authenticated or loopback without auth (`:626-627`, `:669`).
  - **Host worker**: mints a per-harness bearer (`:1163-1165`, `:260-276`). The caller policy is null for a worker
    with no logical agent (`:266`), so `/mcp` lists the whole registered surface. Calls are then filtered by a
    per-worker `TaskToolFilterGuard(denyEmptyAllowlist: true)` set to the step's allowedTools (`:1150-1157`;
    semantics in `packages/dartclaw_kernel/lib/src/task_tool_filter_guard.dart:84-121`). An undeclared step gets
    native grants `_undeclaredStepNativeGrants` (`:1100-1102`, `:1453-`).
  - **Container worker**: no bearer. It gets a scoped bridge whose grant is `_bridgedMcpToolsFor(allowedTools)`
    (`:1118-1121`, `:1136`): the step's tools normalized to canonical names, minus `agent.disallowed_tools`,
    intersected with the registered semantic tools, and never `mcp_call` (`:1309-1332`, `:1361-1372`).
  - The harness writes exactly one MCP server, named `dartclaw`, into its config: Claude at
    `packages/dartclaw_core/lib/src/harness/claude_code_harness.dart:574-597`, Codex at
    `packages/dartclaw_core/lib/src/harness/codex_config_generator.dart:300-311`.
- **External MCP servers** (`mcp_servers:` config, entries with `credential`, `allowTools`, `surfaceTools`;
  `packages/dartclaw_kernel/lib/src/mcp_servers_config.dart:80-106`) never reach an agent directly. At startup the host
  lists each server's tools live and registers the surfaced ones on its own `/mcp` as `mcp__<server>__<tool>`
  (`packages/dartclaw_runtime/lib/src/runtime/service_wiring_mcp_tools.dart:168-226`, name format at
  `mcp/outbound/outbound_mcp_tool_adapter.dart:11`). Servers that fail to list are skipped (`:228-241`). The pool
  holds their credentials host-side (`:182-190`). The harness adapters map any non-semantic `/mcp` tool to the
  canonical name `mcp_call` (`packages/dartclaw_core/lib/src/harness/claude_protocol_adapter.dart:198-199`,
  `codex_protocol_adapter.dart:298`). So a **host** step reaches external MCP tools only if its allowedTools contain
  `mcp_call`, and a **container** step never does. That conclusion is inferred from the guard and bridge code above,
  not run.
- **Secrets**: `buildProviderSpawnEnvironment(target, registry, baseEnvironment)` (`:1172-1177`;
  `packages/dartclaw_runtime/lib/src/runtime/provider_resolution.dart:161-189`) sanitizes the host environment, which
  strips `*_TOKEN` and similar (`:140-147`), and overlays exactly one provider credential: subscription OAuth, a
  dedicated `CODEX_HOME`, or the API key env vars (`:264-299`). That credential is resolved by
  `CredentialRegistry.resolve(providerId, family)` from `providers.<id>.auth`, the credentials entry
  `anthropic`/`openai`, the env fallbacks `ANTHROPIC_API_KEY` / `CODEX_API_KEY` / `OPENAI_API_KEY`, and a
  subscription-store snapshot (`packages/dartclaw_kernel/lib/src/credential_registry.dart:160-165`, `:205-224`,
  `:249-268`). The registry is rebuilt per use from `Platform.environment` and the subscription store
  (`harness_wiring.dart:228-235`, `:96-102`), so this decision **reads live state on every spawn**.
  `resolve` returns the secret but not the source name for API keys (`credential_registry.dart:48-55`). A
  registrar-owned provider such as ACP presents its own overlay instead (`provider_resolution.dart:177-179`). Request
  extras are sanitized again, and provider-reserved keys removed (`provider_resolution.dart:133-138`).
- **Project credentials** (`Project.credentialsRef`, for example a `github-token`) stay on the host:
  - the freshness fetch at task start (`task_executor.dart:496-518` → `project_service_impl.dart:305`, `:380`, `:613`)
  - run-level publish, push and PR (`packages/dartclaw_runtime/lib/src/runtime/service_wiring_workflow.dart:317-345`,
    `service_wiring_workflow_git.dart:55-85`, `task/pr_creator.dart`, `task/remote_push_service.dart`)

  Remote URL overrides are passed per git invocation (`service_wiring_workflow_git.dart:45-53`). The agent process
  can't read the credential: the spawn env strips token-shaped names, and git credentials are not persisted into the
  checkout. The second half is inferred from the per-invocation `-c remote.origin.url=` override; the clone path was
  not read.

### 2.4 Granularity and purity of each decision

| Decision | Function (package, tier) | Decided per | Pure of (definition, step, config)? |
|---|---|---|---|
| provider, model, effort, allowedTools, retries, timeouts | `resolveStepConfig` (workflow, T2) | step | Yes, given the role-defaults snapshot |
| effective provider fallback | `step_dispatcher.dart:136-140` (workflow, T2), then `_effectiveProviderForTask` (runtime, T3) | step | Yes, plus `agent.provider` and the primary lane's provider |
| readOnly, needsWorktree, project binding | `step_config_policy.dart` (workflow, T2) | step | Mostly. Worktree mode reads a templated `maxParallel` and the map scope (`step_config_policy.dart:24-40`, `:127-`). The project id is templated from run input. |
| container profile | `ExecutionPolicyResolver.resolveForTask` (runtime, T3) | deployment (task lane); never per step | At 0.28.1 a function of the resolved config. An unset `container.enabled` was settled by a Docker/Podman probe at boot (`packages/dartclaw_runtime/lib/src/container/container_posture.dart:22-44`), plus the available profiles. Under ADR-064 (in flight) it is config alone. |
| profile allowed for provider | `createWorker` (`harness_wiring.dart:1075-1084`) | provider (pool entry), same list for all | Startup snapshot |
| MCP server reachable | `createWorker` + `HarnessLaunchOptions.mcpServerUrl` (runtime, T3) | deployment (`/mcp` on or off), then per worker (host bearer or container bridge) | No. Depends on gateway auth state and policy. |
| MCP tools reachable | `_bridgedMcpToolsFor` (container) or `TaskToolFilterGuard` (host, enforced per call) (runtime T3, kernel T0) | worker, keyed by allowedTools | Pure over (allowedTools, denies, registered tool set). The registered set is a live startup snapshot that includes tools listed from external servers. |
| provider credential | `buildProviderSpawnEnvironment` / `CredentialRegistry.resolve` (runtime T3, kernel T0) | provider, per spawn | No. Reads env and the subscription store per spawn. |
| project credential | project service and workflow git wiring (runtime, T3) | project; host-only | Project row (DB) plus `credentials` config |
| bash-step env | `executeBashStep` (workflow, T2) | deployment (`security.bash_step.env_allowlist`) | Config plus host env; always host, never container (`bash_step_runner.dart:108-176`) |

## 3. Tiers

- Order: `T0 kernel`, `T1 core/client/bridge/search`, `T2 workflow, channels, umbrella`, `T3 runtime, acp`, `T4 cli`.
  Imports point strictly down (`dev/package_tiers.txt:9`, `:46-51`).
- `ExecutionPolicy` lives in the kernel (`packages/dartclaw_kernel/lib/src/execution_policy.dart:33`), so workflow
  code may take one as a parameter. `ExecutionPolicyResolver`, the MCP grant, the registered tool set, the gateway
  state and the spawn env are all runtime (T3). `CredentialRegistry` and `TaskToolFilterGuard` are kernel.
- **One function inside `dartclaw_workflow` can't see everything**: it lacks the policy resolver, the registered MCP
  surface, the gateway state and the credential sources. It could only see them through an injected port. Dispatch's
  workflow tier has no use for those answers, so a port would exist only for the view, or it would pull runtime
  decisions forward into `configJson`. The second option is a dispatch behaviour change: credential presence would be
  judged at task creation instead of at spawn.
- `dartclaw_runtime` (T3) imports `dartclaw_workflow` already (`web/pages/workflows_page.dart:3-13`), so a composed
  function in runtime can call both tiers' leaves without breaking the order.

### 3.3 Effect of ADR-064 (in flight on `feat/0.29`, uncommitted, not part of 0.28.1)

Container placement becomes a function of the config file alone. There is no boot probe and no downgrade, per
`dev/adrs/064-container-isolation-opt-in.md` § Decision 1-4. That removes the one non-config input of the profile row
in §2.4.

## 4. Step types and what the view shows for each

`WorkflowTaskType` has exactly six values: `agent`, `bash`, `approval`, `foreach`, `loop`, `aggregate-reviews`
(`packages/dartclaw_workflow/lib/src/workflow/workflow_definition.dart:456-484`). The bundled definitions
(`code-review`, `implement-story`, `implement-prd`) use loop, aggregate-reviews, approval and foreach, plus default
agent steps. None uses bash (`rg` over `definitions/*.yaml`).

| Type | Runs | Suggested view row |
|---|---|---|
| agent | task → worker (§2) | the full row |
| bash | host process via `SafeProcess` with the configured env allowlist; default timeout 60 s (`bash_step_runner.dart:143`, `:166-176`) | "Host shell, no agent". Workdir, timeout, env allowlist *names*. No provider, MCP or container. |
| approval | pause or auto-resolve, no task (`step_dispatcher.dart:68-83`) | "Approval gate". revise target, maxRevisions. |
| foreach | controller with no task of its own (`workflow_definition.dart:590-596`) | "Controller". `map_over`, child steps (each gets its own row), maxParallel ("set at run time" if templated), worktree mode |
| loop | nested-loop controller, only valid as a foreach child (`step_dispatcher.dart:89-104`) | "Loop controller". Its body steps get their own rows. |
| aggregate-reviews | host-side merge of prior review artifacts (`step_dispatcher.dart:593-606`) | "Host aggregation". Source step ids (`aggregateReviews`). |

Agent steps that exist only at run time:

- the merge-resolve step, synthesized per attempt with skill `dartclaw-merge-resolve`, fixed allowedTools and the
  token ceiling as maxTokens (`merge_resolve_coordinator.dart:227-263`). It runs through the same `_executeStep`
  (`:266-278`), so `stepDefaults` globs apply to it.
- `_merge_resolve_preflight`, used by the skill preflight only (`step_config_resolver.dart:164-178`).

The view should show the merge-resolve step as a conditional row when `gitStrategy.merge_resolve.enabled`. That is a
suggestion, not current behaviour.

## 5. The existing Workflows page

- `WorkflowsPage` mounts `/workflows` plus `/workflows/<runId>`, `/workflows/<runId>/steps/<stepIndex>` and
  `.../card` (`packages/dartclaw_runtime/lib/src/web/pages/workflows_page.dart:35-52`). It dispatches on segment
  count, and anything unmatched falls through to the management page (`:55-78`). Routes are mounted on a shelf
  `Router` (`web/web_routes.dart:680-693`). A three-segment `/workflows/definitions/<name>` doesn't clash with the
  two-segment run route, but it needs a declared route and its own branch before the fall-through (inferred from the
  segment matching).
- Definitions are listed from `definitionSource.listSummaries()` (`workflows_page.dart:102-103`, `:143`) into
  `workflowDefinitionViewModels` (`templates/workflow_list.dart:10-34`). Each renders as a card (name, step count, loop
  badge, description, variable chips, an inline Run form) in the fragment `workflowDefinitions`
  (`templates/workflow_list.html:75-129`). The name at `:84` is plain text with no link. The Tasks page reuses the same
  fragment (`templates/tasks.dart:26`).
- A read-only definition already exists over the API: `GET /api/workflows/definitions/<name>` returns the authored
  YAML, and `?resolve=true[&step=]` returns YAML with `stepDefaults` applied
  (`packages/dartclaw_runtime/lib/src/api/workflow_routes.dart:205-238`). `authoredYaml` reads the source file and
  falls back to emitted YAML when there is no `sourcePath` (`workflow_registry.dart:229-239`). That fallback is the
  "link to source YAML".
- **Hang point**: link the card name to `/workflows/definitions/<name>`, a new branch in `WorkflowsPage` with a new
  template. `PageContext` has `workflowService`, `definitionSource` and `config` (`web/dashboard_page.dart:102-130`),
  but nothing that exposes the runtime's policy resolver, MCP surface or credential descriptors. The view needs one new
  dependency for those.

## 6. The smallest refactor that gives one shared resolution

Principle: don't move any decision. Extract each one into a pure leaf that the current dispatch site calls unchanged,
and compose the leaves for the view in runtime.

### 6.1 Workflow tier (T2)

1. Add `resolveEffectiveStepProvider(definition, step, resolved, {roleDefaults, defaultProvider})` beside
   `resolveStepConfig` in `step_config_resolver.dart`. It replaces the three copies of the provider chain:
   `step_dispatcher.dart:136-140` (with `_resolveContinueSessionProvider`, `workflow_executor_session_helpers.dart:67-90`),
   `workflow_skill_preflight.dart:295-306`, and `standalone_lifecycle_support.dart:300-314`. The copies agree today
   (`defaultProvider == config.agent.provider`, `workflow_skill_preflight_config.dart:10`), so behaviour stays the
   same. The dispatch copy also logs a family-mismatch warning, and that log has to stay at dispatch.
2. Fold `WorkflowDefinitionResolver._resolveStep`'s duplicate first-match merge
   (`workflow_definition_resolver.dart:104-140`) onto `resolveStepConfig`. It is a second stepDefaults resolver today,
   behind `?resolve=true` and `workflow show --resolved`, and it ignores role aliases. Folding it is required for "no
   second resolver". The emitted YAML must still keep aliases literal (it round-trips through the parser), so only the
   matching moves, not the alias substitution.
3. The view's step part is `resolveStepConfig` + `resolveEffectiveStepProvider` + `stepIsReadOnly` +
   `shouldBindWorkflowProject` (+ `resolveWorktreeMode`, reported as "set at run time" when `maxParallel` is
   templated). The view can also call `buildStepConfig` itself, which is pure apart from `run.id` and `BRANCH`, to get
   the exact `configJson` dispatch would write, including the Claude host permission posture.

### 6.2 Runtime tier (T3)

4. **Container profile**: there is nothing to extract. The view calls the same `ExecutionPolicyResolver` instance with
   `resolveForTask()`, and shows the exception message when it throws. Being one value per deployment, it is the same
   for every agent step.
5. **MCP reach**: lift the body of `_bridgedMcpToolsFor`/`_servableGrant` (`harness_wiring.dart:1296-1372`) into a
   pure top-level function over (allowedTools, denied tools, servable canonical names). `createWorker` (`:1118`) calls
   it unchanged. Add a pure host-side predicate to `TaskToolFilterGuard` (kernel): the tool-name branch of `evaluate`
   at `task_tool_filter_guard.dart:89-121`, which `evaluate` itself then calls. The view applies it to the registered
   `/mcp` tool names (`server.mcpHandler.toolNames`, `service_wiring_mcp_tools.dart:205`). This gives both sides one
   allow rule. Remove the unused public `workflowBridgedMcpTools` (`harness_wiring.dart:1299-1307`; only test callers,
   `test/runtime/harness_wiring_bridged_grant_test.dart`) or point it at the new function.
6. **Secrets (names only)**: add a name-reporting resolution to `CredentialRegistry` (kernel, public API addition).
   It returns mode (subscription or API key), the credentials entry name or env-var name, or the unavailable reason.
   Make `_overlayProviderCredential` (`provider_resolution.dart:264-299`) consume it, so the injected value and the
   shown name come from one decision. Add, as host-only rows: the project `credentialsRef` when the step binds a
   project, the `mcp_servers.<name>.credential` of each external server the step can reach (host only), and, for bash
   steps, the env allowlist names.
7. **Composed view function** in `dartclaw_runtime`, for example `WorkflowStepEffectiveConfig
   resolveWorkflowStepEffectiveConfig(WorkflowDefinition definition, WorkflowStep step, StepDispatchSnapshot snapshot)`.
   `snapshot` is a value built once by the runtime from the objects dispatch uses: the role-defaults snapshot, the
   preflight config, the task-lane `ExecutionPolicy` or its refusal, the `/mcp`-enabled flag, the registered tool names
   and servable canonicals, `agent.disallowed_tools`, and the credential name resolver. The function is pure over
   (definition, step, snapshot). It must read the **running** snapshot, not the current config file: role defaults
   are restart-mutable, and at 0.28.1 container posture is settled at boot.

### 6.3 Risk to dispatch behaviour

- §6.1 steps 1-2: low. Pure functions, with existing callers swapped one for one. Pinned by:
  - `test/workflow/step_config_resolver_test.dart` (27 tests)
  - `executor_step_config_defaults_test.dart` (11)
  - `executor_continue_session_test.dart` (18)
  - `workflow_task_factory_test.dart` (20)
  - `step_config_policy_test.dart` (12)
  - `step_dispatcher_test.dart` (6)
  - `workflow_definition_resolver_test.dart` (15)

  All in `packages/dartclaw_workflow`.
- §6.2 step 5: low to medium. The grant feeds container authority and the guard. Pinned by:
  - `packages/dartclaw_runtime/test/runtime/harness_wiring_bridged_grant_test.dart` (25)
  - `packages/dartclaw_kernel/test/task_tool_filter_guard_test.dart`
  - `packages/dartclaw_runtime/test/task/task_execution_policy_routing_test.dart`, including "S02 workflow requests
    carry only that step artifacts and merge-resolve variables" at `:382`
  - `test/runtime/security_wiring_container_isolation_test.dart`
- §6.2 step 6: medium. It touches the one place a credential enters a spawn env. Pinned by
  `packages/dartclaw_runtime/test/runtime/provider_resolution_test.dart` and
  `packages/dartclaw_runtime/test/execution_policy_resolver_test.dart` (41, for the policy side). A test still has to
  assert that names render and values don't (PRD NFR row "Secret values never render in FR8").
- Neither side has a test asserting view = dispatch yet. The FR8 story needs one, for example: dispatch a step through
  the fake harness, then compare the task's `configJson` and `ExecutionRequest` with the view's result.

### 6.4 Files a change would touch

- workflow: `step_config_resolver.dart`, `step_dispatcher.dart`, `workflow_executor_session_helpers.dart`,
  `workflow_skill_preflight.dart`, `workflow_definition_resolver.dart`, and the `lib/dartclaw_workflow.dart` barrel.
  Optionally `workflow_definition_parser.dart` and `workflow_definition.dart` for the source line (§7).
- cli: `apps/dartclaw_cli/lib/src/commands/workflow/standalone_lifecycle_support.dart`.
- kernel: `credential_registry.dart`, `task_tool_filter_guard.dart`.
- runtime:
  - `runtime/harness_wiring.dart`, `runtime/provider_resolution.dart`
  - the new composed function, plus wiring that exposes the snapshot (`runtime/service_wiring.dart` or the web
    composition)
  - `web/dashboard_page.dart` (a `PageContext` field), `web/pages/workflows_page.dart`
  - `templates/workflow_list.html` (the link), a new definition template
- docs: the architecture workflow deep-dive, the user guide, CHANGELOG.

## 7. Where the code contradicts FR8's text

1. "Today `resolveStepConfig` covers provider, model, effort and allowed tools only": it also covers maxTokens,
   maxRetries, timeoutSeconds and turnTimeoutSeconds (`step_config_resolver.dart:61-81`). This is minor.
2. "MCP servers, secrets and container profile are resolved elsewhere, so they move into one pure per-step function":
   - They aren't per-step decisions. The profile is per deployment, credentials are per provider at spawn, and MCP
     reach is per worker from (policy, allowedTools, registered tools).
   - They are decided in runtime T3, at worker creation, so they can't move into a workflow-tier function.
   - Moving the decisions themselves would change dispatch: spawn-time credential resolution reads live env and
     subscription state.

   The feasible form is §6: extracted shared leaves plus a composed view function.
3. "for example a provider chosen by an input variable": dispatch has no such case. Provider and model are never
   template-resolved (§1). The values that really are set at run time are the project id (`project: "{{PROJECT}}"`
   plus the Run form's project select), worktree mode from a templated `maxParallel`, the `BRANCH` base ref, and the
   continue-session provider session.
4. "secret names reachable from the step … for example a project's `github-token`": the project credential is never
   reachable by the agent. The host uses it on the step's behalf. The view needs two columns, "in the agent's
   environment" and "used by the host for this step", or the owner picks one meaning.
5. "MCP servers reachable from the step": at most one MCP server ever reaches an agent, DartClaw's own `dartclaw`
   (§2.3). External `mcp_servers` are host-proxied tools, reachable only on host workers with `mcp_call` allowed. The
   view should list reachable *tools* grouped by origin server.
6. "one resolution, no second resolver" (Decisions Log): a second stepDefaults resolver already exists
   (`workflow_definition_resolver.dart:104-140`). It has to be folded in (§6.1 step 2).
7. "the step's line in the source YAML": `WorkflowStep` has no source position. The parser holds a `YamlMap`, which
   carries spans, but discards them (`workflow_definition_parser.dart:29-33`). Definitions without a `sourcePath` have
   no file (`workflow_registry.dart:233-238`). This needs a new parsed field.
8. "Inputs: a workflow definition; the current config": it has to be the *running* configuration snapshot (§6.2 step
   7), or the view can disagree with dispatch after an unrestarted settings save.

## 8. Noticed, not part of the question

- The `_resolveEffort` doc comment says "provider/model", but the code keys on provider only
  (`step_config_resolver.dart:150-162`).
- `HarnessWiring.workflowBridgedMcpTools` has no production caller (`harness_wiring.dart:1299-1307`).

## 9. Unknown or not verified

- ACP (registrar-owned) workers: `AcpHarness.turn` takes `mcpServers` (`packages/dartclaw_acp/lib/src/acp_harness.dart:226-239`),
  but I didn't trace whether ACP agents reach `/mcp` or what credential their overlay presents.
- Whether a project clone ever persists credentials in the checkout's git config (I read only the per-invocation
  override).
- Which model a step with no model gets: probably `agent.model` through `HarnessLaunchOptions.model`
  (`harness_wiring.dart:664`) or a per-provider default. Not traced.
- Whether `PageContext.config` is the running config or the on-disk one. Not traced.
- No tests were run (as instructed). The test counts are `rg -c "^\s*test\("` over the files.
