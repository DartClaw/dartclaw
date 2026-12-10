# Product Requirements Document: Content Guard as a Provider Consumer

> **Source**: ../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md
> **Context**: [ROADMAP § Content Guard as a Provider Consumer](../../ROADMAP.md) · owner deployment feedback item 11 (2026-12-08)
> **Related Assets**: public [ADR-065](../../../../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md) (D0–D5, the design) · ADR-054 (one authority per concern) · ADR-053 (credential health) · ADR-037 (ACP gets no DartClaw credential) · ADR-057 (exhaustive alert mapping)

PRD written 2026-12-09 from ADR-065, a code survey of `feat/0.29` at `8338b897d`, and an owner interview the same day.
Patch milestone after 0.29, numbered when work starts. The design lives in ADR-065; this document states what must be
true when the milestone ships and cites the ADR decision behind each requirement rather than restating it.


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

### Scope Highlights
- **In scope**: provider-consumer classifier for Claude and Codex, locked-down spawn, startup refusals, deletion of the API transport and `classifier` key, failure event, alert, health row, Health page card, docs.
- **Out of scope**: per-turn provider routing, ACP classification, a canary classification, a configurable timeout, changes to credential health.
- **MVP boundary**: all of FR1–FR8 together (ADR-065 D5: D0–D4 ship together); only the Codex half of FR1/FR2 may drop out, through FR7.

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

### Out of Scope
- Per-turn provider routing (ADR-065 Alternative 1).
- ACP classification (D2, Alternative 4).
- An hourly canary classification (Alternative 6; revisit only if a failure goes unnoticed between real classifications).
- A configurable classification timeout or a per-family timeout (owner, 2026-12-09: FR7 gates Codex instead).
- Changes to credential health or the vendor-login exemption (D4).
- Flipping `/health` top-level status on classifier failure (owner, 2026-12-09).

### MVP Boundary
FR1–FR8 ship together. If FR7's measurement fails, the milestone ships Claude-only classification with Codex refused at startup, and the owner decides the Codex fix separately.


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
| Term "content classifier" for the provider-consuming classifier; no "classifier provider" synonym | Matches ADR-065 and existing `ContentClassifier`; glossary row added in FR8 | "content-guard model", "classifier backend" |
