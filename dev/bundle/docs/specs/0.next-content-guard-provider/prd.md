# Product Requirements Document: 0.29.1 – Content Guard as a Provider Consumer, and Workflow Fixes

> **Source**: ../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md
> **Context**: [ROADMAP § Content Guard as a Provider Consumer](../../ROADMAP.md) · owner deployment feedback item 11 (2026-12-08)
> **Related Assets**: public [ADR-065](../../../../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md) (D0–D5, the design) · ADR-066, ADR-067, ADR-068, ADR-070 (Part B) · ADR-054 (one authority per concern) · ADR-053 (credential health) · ADR-037 (ACP gets no DartClaw credential) · ADR-057 (exhaustive alert mapping)

PRD written 2026-12-09 from ADR-065, a code survey of `feat/0.29` at `8338b897d`, and an owner interview the same day.
Patch milestone after 0.29, numbered when work starts. The design lives in ADR-065; this document states what must be
true when the milestone ships and cites the ADR decision behind each requirement rather than restating it.
Part B (FR9–FR18, added 2026-12-11) records the workflow and runtime changes 0.29.1 also ships.


## Executive Summary

- **Problem**: The content-guard classifier authenticates on its own `claude` CLI login, which no DartClaw check watches; when that login lapsed on the owner's deployment, every guarded boundary failed closed for 53 days of use across ten weeks, with one log line per block as the only trace.
- **Vision**: The classifier presents exactly the credential of the provider it is configured with, runs on Claude or Codex, and a failing classification is on screen (alert, `/health` row, Health page card) from the first failure.
- **Target Users**: The instance administrator who runs a guarded deployment, first of all the maintainer's own.
- **Success Metrics**: time from first classifier failure to an operator-visible signal: 53 days → the same classification · classifier auth paths outside the provider system: 2 → 0 · provider families that can run the guard: Claude → Claude and Codex.

### Capabilities at a Glance

- **FR1: Provider-Consumer Classification** _(Must / P0)_ – `guards.content.provider` (default `agent.provider`) supplies the classifier's credential and spawn environment through the existing provider authority.
- **FR2: Locked-Down Classifier Spawn** _(Must / P0)_ – a one-shot, lease-free, capability-free CLI spawn per classification for Claude and Codex, killed on timeout.
- **FR3: Startup Refusal of an Unclassifiable Provider** _(Must / P0)_ – ACP, a missing executable, a Codex provider with no model or a `guards.content.provider` naming no entry stops startup with an error naming the key or executable.
- **FR4: One Transport, Migrated Config** _(Must / P0)_ – `anthropic_api` and `guards.content.classifier` are deleted; a config still setting the key loads with a warning.
- **FR5: Failure Event and Alert** _(Must / P0)_ – every classification failure fires an event that maps to a throttled critical `content_classifier_failure` alert.
- **FR6: Content-Guard Health Row and Card** _(Must / P0)_ – `/health` and the Health page show last pass, last failure, consecutive failures and a reason code; Settings shows provider and model.
- **FR7: Codex Latency Gate** _(Must / P0)_ – Codex classification ships only if its measured p95 is within the 15 s timeout.
- **FR8: Documentation and Governance Records** _(Must / P0)_ – user guides, CHANGELOG (breaking), prompt-surface and ADR-054 template rows match the shipped behaviour.

Part B – workflow and runtime changes:

- **FR9: Publish Opens the Pull Request the Workflow Promised** _(Must / P0)_ – publish opens the `andthen:ship` handoff's pull request with its attachments, standalone runs too under `pr.strategy: github-pr`, and a promised pull request that is missing fails the run (ADR-066).
- **FR10: Built-in Pipelines Match AndThen 1.5.0** _(Must / P0)_ – `ship --auto --no-push`, full-lens feature reviews, the architecture review back beside the code review.
- **FR11: Bash Steps Run Where the Story Changed the Tree** _(Must / P0)_ – step workspace as working directory, real exit code and output on failure, load-time shape check, refusal in agent workspaces under container isolation (ADR-068).
- **FR12: Foreach Failure Semantics** _(Must / P0)_ – `onError: continue` runs the item's next child; a serial foreach stops starting items after one fails.
- **FR13: Long Agent Turns Are Not Cut Short** _(Must / P0)_ – an in-flight tool call or an outstanding background subagent holds the stall clock; the output ceiling bounds one line, not the turn's total.
- **FR14: Workflow Definitions Are Execution Surfaces** _(Must / P0)_ – changes under `workflows/` and `.dartclaw/workflows/` are held for review.
- **FR15: Run Cleanup Leaves the Operator's Checkout Alone** _(Must / P0)_ – cleanup never targets an inline run's checkout or branch.
- **FR16: Operator-Facing Errors, Logs and Audit** _(Must / P1)_ – one-line config errors, standalone log rendering and terminal level, blocked command in the guard audit, quieter expected notices.
- **FR17: Built-in Check Gates over Project Scripts** _(Must / P0, scheduled)_ – optional `.dartclaw/checks/{fast,full}` gates (ADR-067).
- **FR18: Connected Pause Stops In-Flight Agent Tasks** _(Must / P0, scheduled)_ – pause stops the run’s agent work before its checkout can be reused (ADR-070).

### Scope Highlights
- **In scope**: provider-consumer classifier for Claude and Codex, locked-down spawn, startup refusals, deletion of the API transport and `classifier` key, failure event, alert, health row, Health page card, docs; Part B workflow and runtime changes (FR9–FR18).
- **Out of scope**: per-turn provider routing, ACP classification, a canary classification, a configurable timeout, changes to credential health.
- **MVP boundary**: all of FR1–FR8 together (ADR-065 D5: D0–D4 ship together); only the Codex half of FR1/FR2 may drop out, through FR7. Part B requirements are independent of FR1–FR8 and of each other.

### Key Constraints, Assumptions & Dependencies
- *Constraint:* the classifier spawn takes no `ExecutionCoordinator` lease, because classification runs inside a turn that holds one (ADR-065 D0).
- *Constraint:* `dartclaw_kernel` cannot import `dartclaw_runtime` or `dartclaw_core`, so the resolved environment and the failure sink reach kernel code as injected closures.
- *Assumption:* `claude --safe-mode` keeps setup-token and OAuth auth working (claude 2.1.340 `--help`: "Auth, model selection, built-in tools and plugins, and permissions work normally"); verified in the milestone.
- *Dependency:* the content guard is wired before harness wiring, while registered-provider entries (the ACP check's input) are only known after it (`service_wiring.dart` `_wireSecurity` runs before `_wireHarness` sets `ctx.registeredProviderEntries`).


## Problem Definition

### Problem Statement
`SecurityWiring._wireContentGuard` builds one of two hardcoded Anthropic classifiers. The default, `ClaudeBinaryClassifier`, spawns `claude --print` with its own environment policy that strips every credential except `ANTHROPIC_API_KEY`, so a `dartclaw auth claude` setup-token never reaches it and it authenticates on the CLI's interactive login. That login lapsed on the owner's deployment after 2026-09-25. With `guards.content.fail_open: false`, every classification from 2026-09-28 to 2026-12-08 blocked: the weekday briefing ran without mail or calendar for ten weeks and two new agents were blocked on their first run. Nothing an operator looks at showed it: jobs completed, credential health checked the stored token (fine), and the cause (`OAuth session expired`, on stdout) was not in the logged error. The same structure is a second spawn-environment builder beside the provider authority (an ADR-054 Rule 2 breach) and a vendor lock: a Codex-only deployment cannot run the content guard. If nothing changes, the next lapse is silent again, and the 0.29 workaround is renewing the CLI login by hand.

### Target Users
- The instance administrator, who configures providers once, expects guarded boundaries (`web_fetch`, search results, `network_class: public` MCP results, agent-boundary content) to work while the providers' agents work, and needs to see when they do not.

### Desired Outcome
A guarded deployment has one credential and one spawn environment per provider: the classifier fails only when the provider's own agents would fail for the same credential, and when it fails for any reason the administrator sees it on the Health page, in `/health` and, where an alert target is configured, as one throttled critical alert. A Codex-only deployment runs the content guard. What remains of the old way: nothing — the API transport, the `classifier` key and the classifier's own environment policy are deleted, and an old config loads with a warning.

### Evidence & Context
- Owner deployment: 53 days with verdicts, all blocks, 2026-09-28 to 2026-12-08 (ADR-065 § Context).
- Credential health reported `checked 1 provider, 0 degraded` throughout, because the classifier's login is not a provider credential.
- 0.29 ships only the classifier's stdout-in-error and closed-stdin fixes (ROADMAP entry).


## Success Metrics

| Metric | Baseline | Target | How observed |
|--------|----------|--------|--------------|
| Time from the first failed classification to an operator-visible signal | 53 days, never surfaced (owner deployment) | The same classification: health row and Health page card update on it; the alert fires on it where an alert target is configured | Integration test driving one failed classification; on the owner deployment, the Health page after a forced failure |
| Classifier authentication paths outside the provider system | 2 (CLI interactive login; `ANTHROPIC_API_KEY` for `anthropic_api`) | 0 at ship | Code: no classifier-owned environment policy or API client remains |
| Spawn-environment builders | 2 (`ClaudeBinaryClassifier.environmentPolicy`, `provider_resolution.dart`) | 1 at ship | Code: classifier environment comes from `buildProviderProbeEnvironment` |
| Provider families that can run the content guard | Claude only | Claude and Codex at ship (Codex subject to FR7) | Tests per family; FR7 measurement record |
| Auth-caused classifier failures on the owner deployment after upgrade | 100% of classifications for 53 days | 0 in the first week after upgrade | Content-guard health row: consecutive failures 0, no `content_classifier_failure` alert |


## Scope

### In Scope
- `guards.content.provider`, optional `guards.content.model` with a Claude-family default (ADR-065 D0, D1).
- Classifier spawn for Claude and Codex with the D0 flag sets, neutral working directory, nesting-variable strip, closed stdin, stdout-first errors and kill on timeout.
- Startup refusal (non-zero exit) for an ACP provider, an unresolvable executable, a Codex provider with no model and a `guards.content.provider` naming no entry (D1, D2, D3).
- Deletion of `AnthropicApiClassifier`, `anthropic_api`, `guards.content.classifier` and `ClaudeBinaryClassifier.environmentPolicy`; classifier-neutral home for the prompt, frame and label set in `dartclaw_kernel` (D0, D3).
- Classification-failure event, critical `content_classifier_failure` alert through the existing throttle, content-guard row on `/health`, Health page card, Settings guard summary showing provider and model (D4).
- Codex latency measurement and gate; `--safe-mode` behaviour check (ADR-065 Implementation Notes).
- User guides, CHANGELOG, `PROMPT-SURFACES.md` rows, ADR-054 template row, glossary row for the content classifier.
- Part B: workflow publish and pull request (ADR-066), built-in pipelines, bash steps (ADR-068), foreach failure, turn limits, execution surfaces, run cleanup, operator errors, logs and audit, check gates (ADR-067), and connected operator pause (ADR-070).

### Out of Scope
- Per-turn provider routing (ADR-065 Alternative 1).
- ACP classification (D2, Alternative 4).
- An hourly canary classification (Alternative 6; revisit only if a failure goes unnoticed between real classifications).
- A configurable classification timeout or a per-family timeout (owner, 2026-12-09: FR7 gates Codex instead).
- Changes to credential health or the vendor-login exemption (D4).
- Flipping `/health` top-level status on classifier failure (owner, 2026-12-09).
- Part B: running bash steps or git inside a container (ADR-068 Alternative 1; the Standing Workflow Container milestone, ADR-069); finishing and recording an interrupted agent step (ADR-070); a stall limit tied to step-level `turn_timeout`.

### MVP Boundary
FR1–FR8 ship together. If FR7's measurement fails, the milestone ships Claude-only classification with Codex refused at startup, and the owner decides the Codex fix separately. FR9–FR16 are implemented on `feat/0.29.1`; FR17 ships with 0.29.1 if it lands before release. FR18 is required for 0.29.1.


## Functional Requirements

### User Stories

| ID | Story | Acceptance Criteria | Priority |
|----|-------|---------------------|----------|
| US01 | As the administrator of a Claude deployment authenticated with `dartclaw auth claude`, I want the classifier to use that same setup-token, so that a lapsed CLI login can no longer block every guarded boundary | With no CLI interactive login and a valid stored setup-token, a classification of safe content passes | Must / P0 |
| US02 | As the administrator of a Codex-only deployment, I want to run the content guard, so that fetched and public-MCP content is scanned there too | With `agent.provider` a Codex entry and `guards.content.model` set, classifications run through `codex exec` and return one of the four labels | Must / P0 |
| US03 | As an administrator, I want a failing classifier to show on the Health page and raise an alert, so that I find out at the first failure, not weeks later | One failed classification sets the health row's last failure, consecutive failures and reason code, and fires one critical alert to a configured target | Must / P0 |
| US04 | As an administrator upgrading with an old config, I want a clear message about the removed key and a clear refusal when my provider cannot classify, so that I can fix the config in one step | Loading a config with `guards.content.classifier` logs a warning naming the replacement; an ACP provider stops startup with an error naming `guards.content.provider`, an executable-less one with an error naming the provider id and executable | Must / P0 |

### Feature Specifications

#### FR1: Provider-Consumer Classification
**Description**: The classifier is a consumer of one configured `providers.<id>` entry and authenticates with that provider's resolved credential and spawn environment (ADR-065 D0, D1).

**Acceptance Criteria**:
- [ ] When `guards.content.provider` is set, the content classifier shall classify with that provider entry.
- [ ] When `guards.content.provider` is unset, the content classifier shall classify with the `agent.provider` entry.
- [ ] When a classification runs, the content classifier shall take its environment from `buildProviderProbeEnvironment` for its provider, awaited and disposed per classification, so a credential stored or rotated after startup is the one presented.
- [ ] When `guards.content.model` is unset and the provider is Claude-family, the content classifier shall use `haiku`.
- [ ] When the provider is Codex-family, the content classifier shall prepare the dedicated `CODEX_HOME` through the refresh gate, and a Codex store refusal shall reach credential health as it does for probes.
- [ ] If the probe environment cannot be built (credential refusal, store refusal), then the classification shall fail with reason code `environment` under the configured fail policy (FR5).

**Inputs / Outputs**:
- **Inputs**: `guards.content.provider`, `guards.content.model`, `agent.provider`, `providers.<id>` (including `auth`), stored credentials.
- **Outputs**: one spawn per classification carrying the provider's credential; no other credential source.

**Priority**: Must / P0

#### FR2: Locked-Down Classifier Spawn
**Description**: Each classification is one CLI spawn that holds no capability beyond returning a label, takes no lease and passes no guard chain (ADR-065 D0).

**Acceptance Criteria**:
- [ ] When a Claude-family provider classifies, the spawn shall run `claude --print --safe-mode --tools "" --strict-mcp-config --no-session-persistence --model <model>` with the provider's executable.
- [ ] When a Codex-family provider classifies, the spawn shall run `codex exec --ephemeral --sandbox read-only --skip-git-repo-check --ignore-user-config -m <model> --output-schema <schema>`, where the schema admits exactly the four labels.
- [ ] When any classification spawns, it shall run on the host in a working directory under the data directory that DartClaw owns, with `CLAUDECODE`, `CLAUDE_CODE_ENTRYPOINT` and `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` removed from its environment, and with stdin closed.
- [ ] When a classification spawns, it shall take no `ExecutionCoordinator` lease.
- [ ] When the spawn exits non-zero, the raised error shall carry stdout ahead of stderr.
- [ ] If a classification exceeds the timeout, then the child process shall be killed before the failure is reported.
- [ ] When the model's answer is one of `safe`, `prompt_injection`, `harmful_content`, `exfiltration_attempt`, the classification shall return it; the prompt, untrusted-content frame and label set shall have one classifier-neutral owner in `dartclaw_kernel`.
- [ ] If the answer is anything else, then the content shall be blocked regardless of `guards.content.fail_open`, and the failure shall be reported with reason code `invalid_label` (FR5).

**Inputs / Outputs**:
- **Inputs**: content truncated to `guards.content.max_bytes`, resolved environment, model, timeout (15 s).
- **Outputs**: a label, or a failure with a reason code; no session files, no tool calls.

**Priority**: Must / P0

#### FR3: Startup Refusal of an Unclassifiable Provider
**Description**: A deployment whose content-guard provider cannot classify does not start, so it never runs unguarded or all-blocked without saying so (ADR-065 D1–D3; owner, 2026-12-09: non-zero exit).

**Acceptance Criteria**:
- [ ] While `guards.content.enabled` is true, if the content-guard provider is a registrar-owned ACP registration (checked with `ResolvedProviderTarget.isRegistered` before family resolution), then startup shall exit non-zero with an error naming `guards.content.provider`.
- [ ] While `guards.content.enabled` is true, if the content-guard provider's executable does not resolve, then startup shall exit non-zero with an error naming the provider id and its executable.
- [ ] While `guards.content.enabled` is true, if the content-guard provider is Codex-family and `guards.content.model` is unset, then startup shall exit non-zero with an error naming `guards.content.model`.
- [ ] While `guards.content.enabled` is true, if `guards.content.provider` names no `providers.<id>` entry, then startup shall exit non-zero with an error naming the key.
- [ ] While `guards.content.enabled` is false, none of these checks shall run.

**Inputs / Outputs**:
- **Inputs**: resolved content-guard provider target, registered-provider entries, `guards.content.*`.
- **Outputs**: a running guard, or a non-zero exit with one actionable error line.

**Priority**: Must / P0

#### FR4: One Transport, Migrated Config
**Description**: The CLI spawn is the only classifier transport (ADR-065 D3; owner, 2026-12-09: warn and ignore the removed key).

**Acceptance Criteria**:
- [ ] The system shall have no `AnthropicApiClassifier`, no `anthropic_api` value, no `guards.content.classifier` field and no classifier-owned environment policy.
- [ ] When a config sets `guards.content.classifier` (any value), config loading shall add a warning that names `guards.content.provider` and `providers.<id>.auth: api_key` and ignore the key.
- [ ] When a provider entry sets `auth: api_key`, the classifier spawn shall receive the key through the provider authority like the provider's agents.
- [ ] When `guards.content.provider` is changed, the change shall take effect on restart (restart mutability, like the other `guards.content.*` fields).

**Inputs / Outputs**:
- **Inputs**: YAML config, Settings form.
- **Outputs**: config warnings; the Settings form and config API expose `guards.content.provider` instead of `guards.content.classifier`, and both let `guards.content.model` be cleared (the field becomes optional; today it is a non-null `String` defaulting to `haiku`).

**Priority**: Must / P0

#### FR5: Failure Event and Alert
**Description**: Every classification failure is announced on the event bus and becomes one throttled critical alert (ADR-065 D4).

**Acceptance Criteria**:
- [ ] When a classification fails and the content is blocked (fail-closed), the system shall fire a classification-failure event.
- [ ] When a classification fails and the content passes unscanned (`fail_open: true`), the system shall fire a classification-failure event marked as passed unscanned.
- [ ] When the classifier returns an unrecognised label, the system shall fire a classification-failure event with reason code `invalid_label`.
- [ ] When a classification-failure event fires, alert classification shall map it to a critical `content_classifier_failure` alert, and repeats shall be collapsed by the existing `AlertThrottle` with no new counter or threshold.
- [ ] The event and the alert shall carry the provider id, the reason code and the outcome (blocked or passed unscanned), and never the CLI's output; the full error goes to the server log.
- [ ] Reason codes shall distinguish at least: `timeout`, `exit_nonzero`, `invalid_label`, `spawn`, `environment`.
- [ ] When a classification fails, the failure text any call site returns to the agent (`web_fetch`, public MCP results, the content guard) shall carry only the reason code, never the CLI's output, because a Codex error echoes the prompt with the untrusted content in it; the server log line carries the detail, cut to its last 4 KiB.

**Inputs / Outputs**:
- **Inputs**: a failed classification at any `ContentScan` caller (content guard, `web_fetch`, public MCP results).
- **Outputs**: a `DartclawEvent`, an alert where `alerts` has a target, a server-log line with the full error.

**Priority**: Must / P0

#### FR6: Content-Guard Health Row and Card
**Description**: The classifier's recent state is visible without reading logs (ADR-065 D4; owner, 2026-12-09: Health page card; top-level status unchanged).

**Acceptance Criteria**:
- [ ] While the content guard is wired, `/health` shall include a content-guard row with provider id, last pass time, last failure time, consecutive failures and last reason code.
- [ ] When a classification passes, the row shall set last pass and reset consecutive failures to 0; when one fails, it shall set last failure, increment consecutive failures and set the reason code.
- [ ] The row shall carry no CLI output, because `/health` is unauthenticated.
- [ ] The `/health` top-level `status` shall stay derived from worker state alone.
- [ ] While the content guard is wired, the web UI Health page shall show a content-guard card with a status badge and the row's fields, following the Pub/Sub card's layout.
- [ ] The badge shall read failing while consecutive failures is above 0, ok after a pass, and "no classifications yet" (with empty times) before the first classification; the row is in memory and starts empty on restart.
- [ ] The Settings page guard summary shall show the content-guard provider and model in place of the classifier name.
- [ ] While the content guard is disabled, neither the row nor the card shall appear.

**Inputs / Outputs**:
- **Inputs**: classification outcomes.
- **Outputs**: `/health` JSON row, Health page card, Settings summary rows.

**Priority**: Must / P0

#### FR7: Codex Latency Gate
**Description**: Codex classification ships only if it fits the existing 15 s timeout (ADR-065 Consequences; owner, 2026-12-09).

**Acceptance Criteria**:
- [ ] Before Codex classification ships, Codex classification latency shall be measured with codex-cli 0.174.0 or the version then installed, on at least 20 classifications of representative content, and recorded with p50 and p95.
- [ ] If the measured p95 is at or below 15 s, Codex classification shall ship as specified in FR1–FR2.
- [ ] If the measured p95 exceeds 15 s, then a Codex-family content-guard provider shall be refused at startup like ACP (FR3), and the measurement shall go to the owner for a fix decision.

**Inputs / Outputs**:
- **Inputs**: a configured Codex provider with a stored credential.
- **Outputs**: a measurement record in the story's FIS; the ship-or-refuse outcome.

**Priority**: Must / P0

#### FR8: Documentation and Governance Records
**Description**: Docs and governance records describe the shipped classifier.

**Acceptance Criteria**:
- [ ] `docs/guide/security.md` and `docs/guide/configuration.md` shall describe `guards.content.provider`, the model default, the supported families, the refusals, the failure alert and the health row, with no mention of `anthropic_api` or `guards.content.classifier` except as removed.
- [ ] `CHANGELOG.md` shall carry a breaking entry for the removed key and transport, with the migration, including the provider-default change for Codex deployments: one with the guard on now classifies through Codex, so it must set a Codex `guards.content.model` (or point `guards.content.provider` at a Claude entry), and a leftover Claude model name such as `haiku` makes every classification fail.
- [ ] `dev/state/PROMPT-SURFACES.md` shall list the classifier prompt once, at its neutral home, with the new spawn sites and the unrecognised-label rule.
- [ ] ADR-054's template row for `anthropic_api_classifier.dart` shall point at the neutral home.
- [ ] `dev/state/UBIQUITOUS_LANGUAGE.md` shall define "content classifier" in Guarding & Audit.
- [ ] `dev/architecture/security-architecture.md` and `configuration-architecture.md` shall match the shipped wiring.

**Inputs / Outputs**:
- **Inputs**: shipped behaviour of FR1–FR7.
- **Outputs**: updated docs.

**Priority**: Must / P0

### Part B – Workflow and Runtime Changes

0.29.1 also ships the workflow and runtime changes below, from deployment feedback on 0.29.0 (owner, andthen-studio and SecondBrain runs) and the decisions in ADR-066, ADR-067, ADR-068 and ADR-070. They are independent of FR1–FR8 and of each other. Each requires tests that fail without it. The classifier plan covers FR1–FR8. FR18 has a [separate plan](../connected-workflow-pause/plan.json). `CHANGELOG.md` § 0.29.1 has the user-facing detail. FR9–FR16 are implemented. FR17 and FR18 are scheduled.

#### FR9: Publish Opens the Pull Request the Workflow Promised
**Description**: Workflow publish, standalone or connected, opens the pull request `andthen:ship --no-push` hands off, under the project's `pr.strategy` (ADR-066, superseding the 0.16.4 push-only standalone choice).

**Acceptance Criteria**:
- [x] When `gitStrategy.publish.pullRequest` names a `pull-request.json` handoff, publish shall validate it before pushing (`schemaVersion` `"1"`, non-blank `base`/`head`/`title`/`body`, at most 50 attachments, each a relative image or video of at most 10 MiB inside the handoff folder) and fail the run naming the field.
- [x] When the pull request opens, publish shall upload the handoff's attachments with `gh pr edit --attach`; if `gh` is missing, older than 2.99 or fails, then the pull request shall stay, the file shall be unlinked from the body and recorded under `publish.warnings`.
- [x] When a standalone run (`dartclaw-workflow run`, `dartclaw workflow run --standalone`, their `resume` and `retry`) publishes a project with `pr.strategy: github-pr`, it shall open the pull request through the same `PrCreator` connected runs use (`POST /repos/{owner}/{repo}/pulls`, the `github-token` credential, `draft` from `pr.draft`); a `branch-only` project shall get none.
- [x] If the strategy is `github-pr`, the workflow hands off a pull request and publish would succeed with an empty `publish.pr_url`, then publish shall fail naming the project, the strategy and the pushed branch, and the run shall exit non-zero.
- [x] When publish fails, the run's context shall keep `publish.status`, `publish.branch`, `publish.remote` and `publish.error`.

**Priority**: Must / P0

#### FR10: Built-in Pipelines Match AndThen 1.5.0
**Description**: `implement-story` and `implement-prd` run AndThen 1.5.0's ship and review contract, with the architecture review back beside the code review.

**Acceptance Criteria**:
- [x] The built-ins' `ship` step shall run `andthen:ship --auto --no-push --output-dir "$DARTCLAW_STEP_ARTIFACTS_DIR"`, so ship commits and publish opens the pull request (FR9).
- [x] The feature-level review and re-review shall pass no `--mode`; per-story reviews keep `--mode gap,code,security`.
- [x] `andthen:architecture --mode review` shall run beside `integrated-review` / `plan-review` under its own keys, with `remediate-architecture` and `re-architecture-review`; the remediation loop shall run while either review gates; `review-aggregate` is removed.
- [x] When a story fails in `implement-prd`, the run shall stop before `plan-review` (`story-pipeline` `onFailure: fail`), as FR12 specifies.

**Priority**: Must / P0

#### FR11: Bash Steps Run Where the Story Changed the Tree
**Description**: A `bash` step runs in the step's workspace, keeps its failure data, is shape-checked at load, and does not run agent-written code on the host under container isolation (ADR-068).

**Acceptance Criteria**:
- [x] When a bash step runs in a workflow with a project, its working directory shall be the workspace an agent step at the same position would use (checkout inline or `per-task`, the shared worktree, or the `foreach` item's worktree); a relative `workdir` shall resolve against it and stay inside it. A definition without a project keeps `<data_dir>/workspace` (breaking).
- [x] If a bash step's worktree scope has no worktree yet, then the step shall fail naming the cause.
- [x] When a bash step exits non-zero, `<id>.exitCode` shall be the command's code and `<id>.stdout`/`<id>.stderr` its captured output (64 KB each); `-1` shall mean only that no trustworthy exit status exists. A later step may read `<id>.status`, `.exitCode`, `.stdout`, `.stderr`, `.error` through `inputs:` without the bash step declaring them.
- [x] When a definition is validated or loaded, a template substitution inside caller-owned quotes or in `eval`, a nested shell, a heredoc or command substitution shall be a validation error naming the step.
- [x] While workflow steps run in containers (the host's `WorkflowSkillPreflightConfig.stepsRunInContainer`), a bash step whose workspace is a checkout or worktree shall fail before it starts with exit code `-1` and an error naming the cause; a bash step in a run without a project shall still run (ADR-068, until the Standing Workflow Container milestone lifts it).

**Priority**: Must / P0

#### FR12: Foreach Failure Semantics
**Description**: A failure inside a `foreach` either lets the item continue to its next child when the author asked for that, or stops the controller from starting more work in a shared checkout.

**Acceptance Criteria**:
- [x] When a direct `foreach` child with `onError: continue` fails, the item shall record the failure and run its next child; the item's outcome follows its remaining children.
- [x] When an item hard-fails under the controller's `onFailure` (any policy but `continue`) in a serial foreach (effective `max_parallel` 1, the default, or an `inline` or `shared` worktree, without `per-map-item` promotion), the controller shall cancel the items not yet started, let in-flight items settle and fail the step without an approval hold.
- [x] While the foreach fans out with `per-map-item` worktrees, an item failure shall leave independent items running and hold the run for a dependent, as before.

**Priority**: Must / P0

#### FR13: Long Agent Turns Are Not Cut Short
**Description**: Turn limits bound a turn by what it holds and how long it runs, not by tool calls or background subagents it is still waiting on or how much it has written.

**Acceptance Criteria**:
- [x] While a tool call has started and not completed (Claude `tool_use`/`tool_result`, Codex `item/started`/`item/completed`), `governance.turn_limits.stall_timeout` shall not fire; the stall clock shall restart when the last in-flight call completes, and `turn_timeout` shall still end the turn.
- [x] While the Claude harness reports a background task outstanding (a non-`local_bash` task still listed, or one whose notification turn has not started), `stall_timeout` shall not fire; the stall clock shall restart when none remains, and `turn_timeout` shall still end the turn.
- [x] The 16 MiB provider output ceiling shall bound only the bytes held in one unterminated line; a turn whose completed lines total more than 16 MiB shall complete.

**Priority**: Must / P0

#### FR14: Workflow Definitions Are Execution Surfaces
**Description**: Workflow YAML in a checkout is code the host runs, so a change to it needs a person's review like `.claude/` or `.github/workflows/`.

**Acceptance Criteria**:
- [x] When an automatic task accept, workflow promotion or publish carries a change under `workflows/` or `.dartclaw/workflows/`, it shall hold the change for review through the one execution-surface path list.
- [x] When an improvement proposal targets `workflows/<name>.yaml`, it shall become a `held_path` patch draft instead of a pull request.

**Priority**: Must / P0

#### FR15: Run Cleanup Leaves the Operator's Checkout Alone
**Description**: Cleanup removes only what the run created (deployment feedback: an inline run's cancel targeted the user's own checkout and branch).

**Acceptance Criteria**:
- [x] When a run reaches a terminal status, cleanup shall not remove an inline step's project checkout or delete the branch checked out there; it shall still delete the run's integration branches and its own worktrees.

**Priority**: Must / P0

#### FR16: Operator-Facing Errors, Logs and Audit
**Description**: What an operator reads is one actionable line at the right level, and an audit record says what was blocked.

**Acceptance Criteria**:
- [x] If a config value fails validation, then `dartclaw` and `dartclaw-workflow` shall print `Invalid configuration in <path>: <reason>` and exit 1, with no stack trace.
- [x] While a standalone `run`/`resume`/`retry` draws its live status line, each log record shall print whole above it; with no `logging.level` set the terminal shall show WARNING and above while `logging.file` keeps INFO; `--json` and non-TTY runs keep records on stderr.
- [x] When the guard chain blocks a `shell` call, the audit entry shall carry `command`, redacted by the deployment redactor and then cut to 2048 characters, and the block shall log at WARNING; a guard that throws or times out shall still log SEVERE.
- [x] When a Claude turn calls `Skill`, `ToolSearch` or `StructuredOutput`, the unmapped-name notice shall log at FINE; any other unmapped name shall still warn (ADR-016).
- [x] When discovery reports an optional `story_specs` item field (`parallel`, `wave`, `phase`, `risk`, `status`, `spec_source`, `spec_confidence`) as null, schema validation shall not warn; a set value shall still be type- and enum-checked.
- [x] `docs/guide/workflows.md` and `cli-reference.md` shall state that standalone `workflow pause` aborts the step in flight, drops its result and that `resume` re-runs it.

**Priority**: Must / P1

#### FR17: Built-in Check Gates over Project Scripts (scheduled)
**Description**: The built-ins gate on optional project check scripts `.dartclaw/checks/{fast,full}` (ADR-067; scheduled into 0.29.1 by the owner, 2026-12-11). Specified as its own one-story plan in the public bundle, `dev/bundle/docs/specs/check-gates/`.

**Acceptance Criteria**:
- [ ] When a project commits an executable `.dartclaw/checks/full`, `implement-story` and `implement-prd` shall run it after plan-level remediation and before `ship`, and `code-review` after remediation, from the step's workspace root; when it commits `.dartclaw/checks/fast`, `implement-prd` shall run it in each story's workspace after the story's remediation loop. Timeouts are fixed: 30 minutes for `fast`, 120 for `full`.
- [ ] When a gate exits non-zero, `andthen:triage --auto` shall receive the script's stdout and stderr framed as untrusted data and the script shall re-run, at most 3 times; triage steps are pinned to `onFailure: fail` without retries.
- [ ] If a per-story gate is still failing after 3 tries, then the run shall hold for a person as an exhausted story remediation does; if the end gate is, then the run shall fail, `ship` shall not run and no pull request shall open. A timeout or a script that cannot start (`exitCode -1`) shall skip triage and go straight to that hold or failure.
- [ ] If a check script is missing, then its gate shall record a skip unless the implementation probe saw an executable full check. If that full script is missing at the end gate, the gate shall fail naming its path and enter the bounded repair loop. A script that exists but is not executable shall also fail its gate naming its path.
- [ ] When `.dartclaw/checks/full` is executable, the built-ins shall pass `--no-full-tier` to `andthen:exec-plan`; otherwise they shall not.
- [ ] In 0.29.1 the three AndThen workflows require host task execution. When the stock runtime places tasks in containers, skill preflight shall report the unavailable AndThen skills before dispatch. FR11 still refuses host Bash in agent workspaces under isolation. ADR-069 schedules containerized Bash and Git for a later release.
- [ ] A host probe failure shall stop the implementation workflow before `exec-plan` or `ship`. After a terminal end-check failure, retry shall never advance to shipping or completion without a successful check.
- [ ] When `dartclaw init --workflow` writes `.dartclaw/.gitignore`, it shall include `!checks/` and `!checks/**`.
- [ ] DartClaw shall commit `.dartclaw/checks/fast` (`exec mise check`) and `.dartclaw/checks/full` (`exec mise check-full`); its four `.dartclaw/workflows/custom/*-inline.yaml` copies shall stay, because each differs from its built-in by more than the gate (owner, 2026-12-11), and shall run the built-ins' gate steps, with `verify-gate.sh` deleted.

**Priority**: Must / P0

#### FR18: Connected Pause Stops In-Flight Agent Tasks (scheduled)

A successful connected `workflow pause` gives the operator a checkpoint and a checkout safe to inspect or edit (ADR-070).

**Acceptance Criteria**:

- [ ] When an operator pauses a connected run, the runtime shall hold it at its checkpoint and cancel its queued and running agent tasks, including parallel children, through the existing task lifecycle. Queued tasks shall be prevented from starting, and tasks belonging to other runs shall continue.
- [ ] When reporting a connected pause as successful or dispatching replacement work on resume, the runtime shall first confirm that every interrupted execution has stopped. A `cancelled` task row alone is insufficient. Verify both inline and shared checkouts by keeping the old execution active after its task row becomes `cancelled` and issuing a concurrent resume.
- [ ] If the operator requests resume while stop confirmation is outstanding, the runtime shall refuse that request immediately and tell the operator to retry after stop confirmation. Only a new resume request may restart work.
- [ ] If the runtime cannot confirm a stop, then it shall keep the run `paused` at its checkpoint and report the affected task ID to the operator as a pause failure.
- [ ] When task completion races with pause, pause shall win. The workflow shall discard results from interrupted tasks so they cannot settle a step or item, publish workflow outputs, or advance the checkpoint.
- [ ] When the connected run resumes after an operator pause, the workflow shall re-run the interrupted work with fresh task IDs, preserve completed steps and settled items, and retain edits already written to the checkout.

**Priority**: Must / P0

### User Flows
1. **Upgrade, Claude with setup-token**: administrator upgrades; config has no `guards.content.provider`; classifier uses `agent.provider` and its stored token; first `web_fetch` passes; Health page card shows a last pass.
2. **Upgrade, old config**: config sets `guards.content.classifier: anthropic_api` and the provider has `auth: api_key`; startup logs the removed-key warning; classifier runs through the CLI with the key.
3. **Failure**: the provider's credential is revoked; the next classification fails closed; one critical alert reaches the configured target; the Health page card shows consecutive failures 1 and reason `exit_nonzero`; the administrator runs `dartclaw auth claude`; the next classification passes and the counter resets.
4. **Refusal**: `agent.provider` is an ACP agent; startup exits non-zero naming `guards.content.provider`; administrator sets it to a Claude entry or disables the guard.

### UI Wireframes
- None. The Health page card follows the existing Pub/Sub card; the Settings summary reuses `GuardConfigItem` rows (owner, 2026-12-09). Validated visually in the runtime story.


## Non-Functional Requirements

| Category | Requirement | Threshold / Target |
|----------|-------------|--------------------|
| Performance | Classification latency stays within the existing timeout | Claude: unchanged from today's `claude --print`; Codex: p95 ≤ 15 s (FR7) |
| Reliability | A timed-out classification leaves no child process | 0 orphaned classifier processes after a timeout (test asserts kill) |
| Security | The classifier spawn holds no capability beyond its answer | No tools, no MCP servers, no hooks/plugins/user settings, no session persistence (FR2 flags); working directory not mounted into any container |
| Security | Unauthenticated and agent-facing surfaces carry no classifier output | `/health` row, event detail and the failure text returned to the agent contain only provider id, timestamps, counters and reason code |
| Usability | Every refusal and migration message names the key to change | 100% of FR3/FR4 messages name `guards.content.provider`, `guards.content.model` or the provider executable |


## Edge Cases

| Scenario | Expected Behavior | Recovery Path |
|----------|-------------------|---------------|
| Classifier provider differs from the agent provider and uses a vendor login with no stored credential | Credential health shows `unknown`, no credential alert (DECISIONS § vendor-login exemption); a lapse shows through FR5/FR6 only | Administrator stores a credential or renews the login |
| Containerized Claude deployment with no host `claude` binary | FR3 executable refusal: startup exits non-zero | Install the binary on the host or disable the guard |
| Credential rotated while running | Next classification resolves the new credential (per-classification environment) | None needed |
| Alerts disabled (`alerts.enabled: false`, the default) | No alert; health row and Health page card still update | Configure an alert target |
| Many concurrent classifications with Codex | Each prepares its environment through the refresh gate; no lease is taken | None needed |


## Constraints & Assumptions

### Constraints
- ADR-065 D0–D5 are settled; this milestone does not reopen them.
- No `ExecutionCoordinator` lease for the classifier spawn; cost bounds stay `max_bytes`, the 15 s timeout and one call per scanned span (ADR-054 carve-out).
- `dartclaw_kernel` imports neither `dartclaw_core` nor `dartclaw_runtime`: the environment and the failure sink are injected.
- Content-guard wiring precedes harness wiring, and the ACP check needs registered-provider entries known only after harness wiring; the runtime story places the FR3 refusal where both are known, before the server serves.
- Breaking config changes are acceptable at prototype stage (PRODUCT.md § Proportionality); the CHANGELOG flags them.

### Assumptions
- (from review) The Health page badge semantics in FR6, the clearable `guards.content.model` in FR4, and the Codex migration note in FR8 were added at self-review to close gaps the interview left; strike any that is wrong.
- `--safe-mode` keeps setup-token and OAuth auth (claude 2.1.340 `--help`); the kernel story verifies it against a real login before relying on it.
- The owner deployment runs Claude with a `dartclaw auth claude` setup-token; its upgrade is the first real-use check.
- Deployments in use run Claude or Codex as `agent.provider`; none relies on `anthropic_api` without a host `claude` binary (ADR-065 Consequences).

### Dependencies

| Dependency | Why It Matters |
|------------|----------------|
| `buildProviderProbeEnvironment` (`runtime/provider_resolution.dart`) | The one environment authority the classifier consumes |
| `AlertThrottle`, `alert_classifier.dart` exhaustive switch (ADR-057) | The new event must be mapped or the build fails |
| `HealthService` late setters (`slackReporter` pattern) | Where the content-guard row is injected |
| claude CLI ≥ 2.1.339 (`--safe-mode`), codex-cli 0.174.0 (`--ignore-user-config`, `--output-schema`) | Flags the locked-down spawn depends on |


## Open Questions

- Does `codex exec --output-schema` accept a schema whose root is a bare string `enum`, or does it require an object root (for example `{"label": <enum>}`), and does `codex exec` write only the final message to stdout? The kernel story settles it by running codex-cli 0.174.0 and records the answer.
- Does `claude --print --safe-mode` with a `CLAUDE_CODE_OAUTH_TOKEN` setup-token and no interactive login classify successfully? The kernel story settles it before FR2's Claude flag set is final.


## Decisions Log

| Decision | Rationale | Alternatives Considered |
|----------|-----------|-------------------------|
| ADR-065 D0–D5 adopted as the design | Accepted by the owner 2026-12-08 | See ADR-065 § Alternatives |
| Unclassifiable provider → startup exits non-zero (owner, 2026-12-09) | Running unguarded or all-blocked without saying so is the failure class this milestone removes; matches container wiring | Start with guard off plus alert; start and block everything |
| Codex p95 > 15 s → Codex refused, owner decides the fix (owner, 2026-12-09) | No new config key (PRODUCT § Deciding rule 4); the measurement informs the fix | Per-family default timeout; `guards.content.timeout` key |
| Health page gets a content-guard card (owner, 2026-12-09) | The outage was invisible because nothing on screen showed it; `/health` JSON alone is not looked at | `/health` JSON only |
| Removed `guards.content.classifier` → warn and ignore (owner, 2026-12-09) | Matches how removed delegation keys load today (`_warnRemovedAgentOrchestrationConfig`); the guard still runs on the resolved provider or FR3 refuses | Hard config error |
| `/health` top-level status unchanged by classifier failures (owner, 2026-12-09) | Health Status is worker lifecycle by definition (UBIQUITOUS_LANGUAGE); Slack and Pub/Sub rows do not flip it either | Degrade top-level status on consecutive failures |
| Agent-facing failure text carries the reason code only (owner, 2026-12-10, planning) | Planning found `web_fetch` returns the scan's failure text to the agent, and a Codex error echoes the prompt with the blocked content in it | Pass the detail minus the prompt echo (a per-CLI scrubber over CLI text) |
| No design step before planning (owner, 2026-12-09) | Card and summary reuse existing patterns; visual validation in the runtime story | `andthen:ui-ux-design` first |
| Unrecognised label blocks regardless of `fail_open` and reports `invalid_label` | ADR-065 D0: anything outside the enum fails closed (ADR-054's one exemption); D4: it must count as a failure, or a broken contract reads as 100% blocks and 0 failures | Treat as a classifier error under the fail policy |
| Standalone publish uses `TaskWiring`'s `PrCreator` when none is injected (owner, 2026-12-10, ADR-066 D1) | Run, resume and retry all compose through `stageHeadless`; one creator per composition | Build a `PrCreator` in each CLI entry point |
| A promised pull request that is missing fails publish (ADR-066 D3) | An unattended run's exit code is the signal its caller reads | Warn and exit 0 |
| Under container isolation, bash steps in agent workspaces refuse (owner, 2026-12-10, ADR-068) | A host bash step would run agent-written code outside the boundary | Allow and document; run bash in a container now (ADR-069 later) |
| Serial foreach stops dispatch on failure; `per-map-item` fan-out keeps running independent items (2026-12-10, from andthen-studio feedback) | Items sharing a checkout would build on a failed item's partial work; isolated worktrees do not. Consequence: `implement-prd` with `MAX_PARALLEL: 1` fails instead of holding for a dependent | Stop dispatch for every foreach |
| Connected operator pause cancels in-flight agent tasks in 0.29.1 (owner, 2026-12-11, ADR-070, FR18) | The previous attempt must stop before another can write to the same checkout | Keep running and discard the result, refuse resume until natural completion, or finish and record the result |
| Pause keeps aborting the step in flight; docs corrected (2026-12-10) | Abort-over-completion is the designed task-wait contract; letting it finish needs a new run status | A "pause requested" status |
| Outstanding background tasks count as work in flight for the stall clock, bounded by `turn_timeout` (owner, 2026-12-11, TD-152) | Measured on Claude 2.1.345: the CLI sends no periodic status during the hold (a 70 s silent gap; `task_progress` comes once per tool start), a background subagent's model output does not stream, and a command it backgrounds reports nothing until it ends. The harness is the one authority on the outstanding set (ADR-054) and reports its count; Codex never holds a turn boundary, so it has no equivalent case. Cost: a hung background subagent holds the turn until `turn_timeout` | Periodic provider task-status progress (none exists); hold only while the boundary is held; a separate longer stall budget for background work |
| Output ceiling bounds one unterminated line only (2026-12-10) | Completed lines are not retained, so total volume costs no memory | Raise the cumulative cap |
| Guard block logs at WARNING (2026-12-11) | A block is the guard working; no recorded decision for SEVERE; alerts already rate it a warning; guard failures still log SEVERE | Keep SEVERE |
| Improvement proposals targeting workflow YAML become patch drafts (2026-12-11) | One execution-surface list (ADR-054); a proposal-only exception would be a second authority | Keep opening pull requests |
| Term "content classifier" for the provider-consuming classifier; no "classifier provider" synonym | Matches ADR-065 and existing `ContentClassifier`; glossary row added in FR8 | "content-guard model", "classifier backend" |
