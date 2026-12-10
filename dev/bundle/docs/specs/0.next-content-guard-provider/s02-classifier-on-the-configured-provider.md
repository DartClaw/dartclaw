# S02: Classifier on the Configured Provider

**Plan**: dev/bundle/docs/specs/0.next-content-guard-provider/plan.json
**Story-ID**: S02

## Feature Overview and Goal

**Intent**: The content classifier authenticates on a second login no DartClaw check watches, which silently blocked every guarded boundary for 53 days on the owner's deployment; this story makes it run on the configured provider's own credential and spawn environment, refuses at startup a provider that cannot classify, and deletes the second transport and its config key.

**Expected Outcomes**:

- [OC01] Every classification presents the content-guard provider's own credential and spawn environment, resolved fresh for that classification, on a Claude or a Codex provider.
- [OC02] A deployment whose content-guard provider cannot classify does not start, and its one error line names the key or executable to fix.
- [OC03] The API transport, `guards.content.classifier` and the classifier's own environment policy are gone; an old config still loads with a warning naming the replacement, and Settings and the config API show and edit the provider and model.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes in a dartclaw-public checkout of the milestone branch, which the owner numbers and cuts from `main` when work starts (`plan.json` sharedDecisions "Before S01 runs (owner)"), so read each one relative to that checkout's root (`../dartclaw-public/packages/x` is `packages/x` there). Proof and Verify targets are therefore public-root-relative (`packages/...`, `docs/...`, `dev/...`). Paths starting `docs/` are in the private repo and arrive in the exported bundle under `dev/bundle/docs/`; a bare `s01-…` path is the sibling FIS beside this one.

- `docs/specs/0.next-content-guard-provider/plan.json` – sharedDecisions "Classifier contract" (S01's `CliContentClassifier`, `ClassifierEnvironment`, `content_classification_contract.dart`; model defaulting and family refusals are this story's) and "Codex latency outcome" bind verbatim.
- `docs/specs/0.next-content-guard-provider/prd.md#fr1-provider-consumer-classification` – provider selection, per-classification environment, `haiku` default, Codex home and credential-health path, `environment` failure.
- `docs/specs/0.next-content-guard-provider/prd.md#fr3-startup-refusal-of-an-unclassifiable-provider` – the four refusals, their order constraint, the disabled-guard exemption.
- `docs/specs/0.next-content-guard-provider/prd.md#fr4-one-transport-migrated-config` – deletions, the removed-key warning text, `auth: api_key`, restart mutability, clearable model.
- `docs/specs/0.next-content-guard-provider/prd.md#fr6-content-guard-health-row-and-card` – only the Settings guard summary clause; the row and card are story S03's.
- `docs/specs/0.next-content-guard-provider/prd.md#fr7-codex-latency-gate` – the branch this story applies from S01's record.
- `docs/specs/0.next-content-guard-provider/prd.md#fr8-documentation-and-governance-records` – the docs this story owns are listed in TI10; the failure alert and health row docs are story S03's.
- `docs/specs/0.next-content-guard-provider/prd.md#edge-cases` – the vendor-login, containerized-Claude and rotation rows.
- `docs/specs/0.next-content-guard-provider/prd.md#decisions-log` – non-zero exit, warn-and-ignore, Codex refusal on a failed gate.
- `../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md#d0--provider-consumer-locked-down-spawn` – why the probe builder and not the spawn builder, no lease, the data-directory working directory; D1–D3 below it are binding and not reopened.
- `s01-locked-down-cli-classifier.md` – its Implementation Observations hold the Codex p95 that TI06 reads.
- `../dartclaw-public/dev/design-system/DESIGN.md` with `../dartclaw-public/dev/guidelines/VISUAL-VALIDATION-WORKFLOW.md` – design contract for the Security tab's Content Guard summary card, which reuses `GuardConfigItem` rows (no wireframe, owner 2026-12-09); this story owns its guard-enabled and guard-disabled states.


## Acceptance Scenarios

- **S01 [OC01] [runtime] A Claude deployment classifies on its stored setup-token, and a rotated token is presented next time**
  - **Given** `agent.provider: claude`, no `guards.content.provider`, no `guards.content.model`, the guard enabled with `fail_open: false`, a setup-token stored by `dartclaw auth claude`, no `ANTHROPIC_API_KEY`, and the provider's executable a stand-in that records its arguments and environment and answers `safe`
  - **When** a guarded `web_fetch` result is classified, the stored token is then replaced, and a second result is classified
  - **Then** both classifications pass; each spawned the `claude` provider's executable with model `haiku`, in a directory under the data directory, carrying the token stored at that moment in `CLAUDE_CODE_OAUTH_TOKEN` (the first token, then the replacement) and no `ANTHROPIC_API_KEY`

- **S02 [OC01,OC03] An explicit provider with `auth: api_key` receives its key through the provider authority**
  - **Given** `agent.provider: codex`, `guards.content.provider: claude-work`, `providers.claude-work` with a stand-in Claude executable and `auth: api_key`, an Anthropic API key in `credentials`, and `guards.content.model: sonnet`
  - **When** content is classified
  - **Then** the spawn runs `claude-work`'s executable with model `sonnet` and the API key in `ANTHROPIC_API_KEY`, and no Codex credential or `CODEX_HOME` reaches it

- **S03 [OC01] [runtime] A Codex deployment classifies through its dedicated store** _(ships when S01's recorded p95 is at or below 15 s; otherwise S14 replaces it)_
  - **Given** `agent.provider: codex` with a stand-in Codex executable, a Codex subscription stored by `dartclaw auth codex`, and `guards.content.model: gpt-5-mini`
  - **When** content is classified
  - **Then** the spawn runs the Codex executable as the Codex family with model `gpt-5-mini` and `CODEX_HOME` pointing at the dedicated store, prepared through the refresh gate, and returns the stand-in's label

- **S04 [OC01] A provider credential that cannot be presented fails the classification as `environment`**
  - **Given** the guard enabled with `fail_open: false`, and the content-guard provider a Codex entry with `auth: subscription` and nothing stored
  - **When** content is classified
  - **Then** no classifier process is spawned, the content is blocked, the classification failure carries reason code `environment`, and the Codex store refusal reaches the credential-health writer as it does for a probe (logged as severe while no monitor is bound)

- **S05 [OC02] [runtime] An ACP content-guard provider stops startup, before its executable is read as Claude**
  - **Given** the guard enabled and a registrar-declared provider `claude-code-acp` whose binary is named `claude-code-acp`, reached once as `agent.provider` with no `guards.content.provider` and once as `guards.content.provider`
  - **When** the runtime starts
  - **Then** startup exits non-zero with one error naming `guards.content.provider` and the provider id, saying ACP providers cannot classify; no classifier is built and no `guards.content.model` or executable error is reported instead

- **S06 [OC02] [runtime] A content-guard provider whose executable does not resolve stops startup**
  - **Given** the guard enabled and `agent.provider: claude` with `providers.claude.executable: claude-missing`, which is on no `PATH` entry of the runtime's environment
  - **When** the runtime starts
  - **Then** startup exits non-zero with one error naming provider `claude` and executable `claude-missing`

- **S07 [OC02] A Codex content-guard provider with no model stops startup**
  - **Given** the guard enabled, the content-guard provider a Codex entry whose executable resolves, and no `guards.content.model`
  - **When** the runtime starts
  - **Then** startup exits non-zero with one error naming `guards.content.model`

- **S08 [OC02] A `guards.content.provider` naming no provider entry stops startup**
  - **Given** the guard enabled and `guards.content.provider: claud`, with no `providers.claud` entry and no registrar declaring it
  - **When** the runtime starts
  - **Then** startup exits non-zero with one error naming `guards.content.provider` and the value `claud`

- **S09 [OC02] A disabled guard runs none of the refusals**
  - **Given** `guards.content.enabled: false`, `agent.provider` an ACP registration, and `guards.content.provider: claud`
  - **When** the runtime starts
  - **Then** startup proceeds past security wiring, no content-guard error is logged, and no content scan exists

- **S10 [OC03] A config still setting the removed key loads with one warning naming the replacement**
  - **Given** a `dartclaw.yaml` with `guards.content.classifier: anthropic_api`, `agent.provider: claude`, and `providers.claude.auth: api_key`
  - **When** the config loads
  - **Then** loading succeeds with exactly one warning naming `guards.content.provider` and `providers.<id>.auth: api_key`, and the loaded config carries no classifier value (the guard then runs on the resolved provider as S01 and S02 state)

- **S11 [OC03] Settings and the config API edit the provider and a clearable model**
  - **Given** a running server whose config sets `guards.content.model: sonnet`
  - **When** the operator opens the Security tab's guard editor and reads `GET /api/config`, then clears the model through the editor and, separately, sends `PATCH /api/config` with `guards.content.model: null` and `guards.content.provider: claude-work`
  - **Then** the editor and the config API expose `guards.content.provider` and `guards.content.model` and no `guards.content.classifier`; both clears remove `guards.content.model` from `dartclaw.yaml`, and the provider change is accepted as restart-required

- **S12 [OC03] [runtime] The Settings guard summary shows the provider and model**
  - **Given** the guard enabled with `agent.provider: claude` and no `guards.content.provider` or model, and separately the guard disabled
  - **When** the operator opens the Security tab
  - **Then** the Content Guard summary shows a Provider row `claude` and a Model row `haiku` and no Classifier or API key row; with the guard disabled both rows read `-`
  - ASSUMPTION: a disabled guard shows `-` rather than configured or default values, because only wiring resolves the provider and model – an owner preference for configured values would change it.

- **S13 [OC02] A content-guard provider with no `providers` entry is resolved only through `agent.provider`**
  - **Given** a config with no `providers` section, `agent.provider: claude` and no `guards.content.provider`, the `claude` executable resolving
  - **When** the runtime starts
  - **Then** the guard is wired on `claude` and startup proceeds; the missing-entry refusal of S08 applies only to an explicitly set `guards.content.provider`

- **S14 [OC02] A Codex content-guard provider is refused when the latency gate failed** _(only when S01's recorded p95 exceeds 15 s)_
  - **Given** the guard enabled and the content-guard provider a Codex entry with `guards.content.model` set
  - **When** the runtime starts
  - **Then** startup exits non-zero with one error naming `guards.content.provider` and saying Codex classification is not supported in this release


## Structural Criteria

- **SC01** No code, schema, generated reference, prompt-surface row or architecture document names `AnthropicApiClassifier`, `ClaudeBinaryClassifier`, a classifier-owned environment policy, `contentGuardClassifier`, `contentGuardApiKeyConfigured`, `claude_binary` or `anthropic_api`; only the tolerated-key row, its tests, CHANGELOG history, ADRs, `DECISIONS.md` and user docs describing the removal may.
- **SC02** The classifier path takes no `ExecutionCoordinator` lease and passes through no guard chain.
- **SC03** The runtime and CLI test suites pass on a host with no `claude` or `codex` executable on `PATH`.
- **SC04** `schemas/dartclaw.schema.json`, the generated region of `docs/guide/configuration.md` and the config advisory golden match `ConfigMeta`.
- **SC05** The docs and records TI10 lists describe the provider-consumer classifier (PRD FR8: user guides, CHANGELOG breaking entry with the Codex migration, glossary row, architecture docs).


## Scope & Boundaries

### Work Areas
- `dartclaw_kernel` config: `security_config.dart`, `config_parser_security.dart`, `config_meta/governance_fields.dart`, `config_meta.dart#ConfigMeta.toleratedLegacyKeys`, barrel exports, and the deleted `anthropic_api_classifier.dart`, `claude_binary_classifier.dart` with their tests.
- `dartclaw_runtime` wiring: `runtime/security_wiring.dart#SecurityWiring._wireContentGuard`, `runtime/service_wiring.dart` (`_wireSecurity`, `_providerProbeEnvironment`), `runtime/harness_wiring.dart` (the declared-entry merge).
- `dartclaw_runtime` web and config surfaces: `config/config_serializer.dart`, `templates/guard_config_summary.dart`, `runtime/service_wiring_builder.dart`, `server_deps.dart`, `server.dart`, `web/web_routes.dart`, `web/dashboard_page.dart`, `web/pages/settings_page.dart`.
- Generated artifacts: `schemas/dartclaw.schema.json`, `docs/guide/configuration.md` generated region, `packages/dartclaw/test/goldens/config_advisory_baseline.txt`.
- Docs and records listed in TI10; the stale `ClaudeBinaryClassifier` comment in `packages/dartclaw_core/lib/src/harness/claude_protocol.dart`.

### What We're NOT Doing
- The classifier spawn, its flag sets, label validation, reason codes and the outcome observer – story S01 owns them; this story constructs `CliContentClassifier` and adapts the environment.
- The failure event, alert, `/health` row and Health page card – story S03.
- A `--version` probe or any classification at startup to prove the provider works – FR3 asks only that the executable resolve; a present but broken binary surfaces through story S03's failure signals.
- Hot reload of `guards.content.*` – the fields stay restart-tier (FR4).
- Editing ADR-009 or ADR-054's text – ADRs are records; story S01 retargets ADR-054's template row.
- Accepting an explicit `guards.content.provider` that is neither a `providers.<id>` entry, a registered provider, nor the `agent.provider` id (S08, S13).
  - ASSUMPTION: the `agent.provider` id counts as an entry because the runtime already implies one for it (`../dartclaw-public/packages/dartclaw_runtime/lib/src/runtime/harness_wiring_provider_support.dart`), so `guards.content.provider: claude` on a default config behaves exactly like leaving it unset; any other id with no entry is refused – an owner ruling that every explicit id needs an entry would drop the `agent.provider` exemption.


## Architecture Decision

**Approach**: `SecurityWiring` stays the one place the content guard is built, now from `resolveProviderTarget` over the registrar-declared provider entries that the composition root computes before security wiring, with the refusals running there before any classifier exists; each classification's environment is the composition root's `_providerProbeEnvironment`, injected as a closure and adapted to `ClassifierEnvironment`. See ADR: `../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md`.
**Why this over the floor**: The floor – keep building the classifier from config alone in `security.wire` and add the refusals after `_wireHarness`, where `ctx.registeredProviderEntries` is set – fails FR3's "checked with `ResolvedProviderTarget.isRegistered` before family resolution": a config-only target reads an ACP binary as Claude or Codex and cannot build a Codex classifier with no model, while `HarnessWiring.wire` captures `security.contentScan` and `contentGuard` by value, so the refusal must precede construction.
**Flow**:
1. `ServiceWiring.completeWithExecution`, before `_wireSecurity`: declared entries = the first-claim merge of `registrar.declare(config)` over `harnessRegistrars`. `HarnessWiring._registrarProviderEntries` and this computation call one merge function; `HarnessWiring` keeps its own declare and activate (`declare` is synchronous and I/O-free by contract).
   ASSUMPTION: calling `declare` a second time is safe because the contract makes it pure – a registrar whose `declare` gains side effects would require passing the one declaration into `HarnessWiring` instead.
2. `SecurityWiring` receives the declared entries and a `Future<ProviderProbeEnvironment> Function(String providerId)`; `_wireContentGuard` returns at once when the guard is disabled, else resolves the provider id (`guards.content.provider`, else `agent.provider`), then the target, then refuses in order: registered (ACP), explicit id with no `providers` entry, unresolvable executable, Codex-latency refusal (S14, conditional), Codex with no model, a family neither Claude nor Codex.
   ASSUMPTION: a non-registered provider whose resolved family is neither Claude nor Codex is refused with one severe line naming `guards.content.provider` and the family, exit code 1, rather than reaching `CliContentClassifier`'s construction-time `ArgumentError` (FR3's one actionable error line; the model switch needs a third arm anyway) – no such deployment is known, so the test is one TI04 case.
3. It resolves the model (`guards.content.model`, else `haiku` for Claude), creates `<dataDir>/content-classifier`, and builds `CliContentClassifier` → `ContentScan` → `ContentGuard`; it exposes the resolved provider id and model for the Settings summary.
4. At classification time the injected closure resolves the target with `ctx.registeredProviderEntries`, which harness wiring has set by then.


## Constraints & Gotchas

- **Constraint**: The default config enables the content guard (`SecurityConfig.contentGuardEnabled` defaults to `true`), so the executable refusal now runs in every test that wires `SecurityWiring` or a runtime with defaults, and exits wherever `claude` is not on the wiring environment's `PATH` – the Linux release lane included. Workaround: such fixtures either disable the guard or inject an environment whose `PATH` resolves a stand-in; never weaken the refusal (SC03, TI09).
- **Constraint**: Deregistering a `ConfigMeta` field makes a config still carrying it a boot failure (`_sweepConfigPaths` refuses unknown paths). Workaround: add a `ToleratedLegacyKey` row for `guards.content.classifier` with `announcedBySweep: true` (the parser site that read it is deleted, so the sweep must speak), extend the literal set in `packages/dartclaw_kernel/test/config_meta_test.dart`, and add a row under `docs/guide/configuration.md` § Deprecated Keys, which that test gates. The PRD's precedent, `_warnRemovedAgentOrchestrationConfig`, is the same mechanism with a parser-site advisory (`announcedBySweep: false`); with no parser site left, the sweep row alone gives the one warning S10 requires. ASSUMPTION: the sweep row's advisory satisfies the owner's "warn and ignore" decision – a requirement for a parser-site message would add one and flip the row to `announcedBySweep: false`.
- **Constraint**: A spawned stand-in executable is how runtime proofs observe the real spawn (S01–S03). Workaround: a `#!/bin/sh` script written into the test's temp directory and placed on the injected `PATH` or set as `providers.<id>.executable`, recording argv and environment to a file and printing a label; it runs on macOS and Linux.


## Implementation Plan

### Implementation Tasks

- **TI01** `guards.content.provider` (nullable string, restart) and a nullable `guards.content.model` replace `guards.content.classifier` in `SecurityConfig`, the parser, `ConfigMeta`, the serializer and the config API; the removed key is a sweep-announced tolerated row; generated artifacts are regenerated
  - Nullable-field pattern: `packages/dartclaw_kernel/lib/src/config_meta/agent_fields.dart#agent.model`. Regenerate per `dev/guidelines/KEY_DEVELOPMENT_COMMANDS.md` § Generated Artifacts; the advisory golden's regeneration is in `packages/dartclaw/test/config_advisory_baseline_test.dart`'s header.
  - **Verify**: `packages/dartclaw_kernel/test/security_config_test.dart#a removed guards.content.classifier loads with one warning naming its replacement` – loading S10's YAML yields exactly one warning containing `guards.content.provider` and `providers.<id>.auth: api_key`, the parsed `SecurityConfig` has a null provider and model when unset and the configured ones when set; `cmd: dart run packages/dartclaw_kernel/tool/generate_config_schema.dart --check && dart run dev/tools/render_config_reference.dart --check && dart test packages/dartclaw/test/config_advisory_baseline_test.dart` exits 0
  - **SATISFIES**: S10, SC04

- **TI02** The composition root computes the registrar-declared provider entries before security wiring, through the one first-claim merge `HarnessWiring` also reads, and hands them to `SecurityWiring`
  - **Verify**: `packages/dartclaw_runtime/test/runtime/content_guard_provider_wiring_test.dart#an ACP provider reached through agent.provider or guards.content.provider refuses startup` – built through `ServiceWiring` with a fake `HarnessRegistrar` declaring `claude-code-acp` (pattern: `packages/dartclaw_runtime/test/runtime/harness_registrar_test.dart`), both arms exit with code 1 before harness wiring, the one severe line names `guards.content.provider` and the id, and no executable or model error appears
  - **SATISFIES**: S05

- **TI03** `SecurityWiring` builds `CliContentClassifier` from the resolved content-guard target (family, executable, model with the Claude `haiku` default, `<dataDir>/content-classifier`) and the injected probe-environment closure adapted to `ClassifierEnvironment`, disposed per classification; it exposes the resolved provider id and model
  - The closure is `service_wiring.dart#_providerProbeEnvironment`, the same one the skill-introspection and auth probes use; adapt `ProviderProbeEnvironment` (`dartclaw_workflow`) to the kernel `ClassifierEnvironment` in the runtime.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/content_guard_provider_wiring_test.dart#classification spawns the content-guard provider with its own credential` – through the composition root with the stand-in executable: S01's two classifications record `haiku`, a working directory under the data directory, the first then the replaced token in `CLAUDE_CODE_OAUTH_TOKEN` and no `ANTHROPIC_API_KEY`; S02's spawn records `claude-work`'s executable, `sonnet` and the key in `ANTHROPIC_API_KEY` with no `CODEX_HOME`; S03's records the Codex family, `gpt-5-mini` and the dedicated `CODEX_HOME` (only while TI06 ships Codex; store fixture pattern: `packages/dartclaw_runtime/test/runtime/workflow_probe_environment_test.dart#storeCodexSubscription`); S13's config with no `providers` section wires on `claude`
  - **SATISFIES**: S01, S02, S03, S13

- **TI04** Startup refuses an explicit unknown id, an unresolvable executable and a Codex provider with no model, after the ACP check, each with one severe line and exit code 1 (pattern: `security_wiring.dart#SecurityWiring.wire`'s container refusals), and runs no check while the guard is disabled
  - Executable resolution is a `PATH` lookup on the wiring environment (pattern: `packages/dartclaw_workflow/lib/src/workflow/bash_step_runner.dart#_resolveExecutableLookup` over `PlatformCapabilities.executableSearchCandidates`), not a spawn.
  - ASSUMPTION: "does not resolve" means no `PATH` candidate (or the given path) exists; a present but broken binary is left to story S03's failure signals – an owner wanting a `--version` probe at startup would add one here.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/security_wiring_content_scan_test.dart#refuses a content-guard provider that cannot classify` – for S06, S07 and S08 the injected `exitFn` receives 1 and the severe line names respectively `claude` and `claude-missing`, `guards.content.model`, `guards.content.provider` and `claud`; for S09 wiring completes with a null `contentScan` and no severe line
  - **SATISFIES**: S06, S07, S08, S09

- **TI05** A probe environment the provider authority refuses fails the classification under the fail policy without spawning, and a Codex store refusal reaches the credential-health writer
  - Depends on TI03; the `environment` reason code is S01's mapping of an environment-provider throw.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/content_guard_provider_wiring_test.dart#an unpresentable credential blocks with reason environment` – with S04's config the scan blocks, its failure reason carries `environment`, the stand-in recorded no spawn, and the credential-health sink (or, unbound, a severe log line) received the Codex store refusal for that provider id
  - **SATISFIES**: S04

- **TI06** The Codex latency outcome in S01's Implementation Observations is applied: at or below 15 s nothing is added; above 15 s a Codex-family content-guard provider is refused in the step 2 position of § Architecture Decision Flow, and the run stops with `BLOCKED: owner fix decision on Codex classification latency (p50 …, p95 …)` before the story is marked complete
  - **Verify**: `inspect: s01-locked-down-cli-classifier.md#implementation-observations` – the recorded p95, CLI version and date decide the branch; above 15 s, `packages/dartclaw_runtime/test/runtime/security_wiring_content_scan_test.dart#refuses a Codex content-guard provider while the latency gate is failed` also exits 1 naming `guards.content.provider`
  - **SATISFIES**: S03, S14

- **TI07** `AnthropicApiClassifier`, `ClaudeBinaryClassifier` with its environment policy, their tests and barrel exports are deleted, and every caller of the removed field and classes is migrated
  - Search case-insensitively for each SC01 literal before starting; besides the files the Work Areas name, `apps/dartclaw_cli/test/commands/serve_command_test.dart`, `packages/dartclaw_kernel/test/config_validator_test.dart`, `packages/dartclaw_kernel/test/support/config_dispositions.dart`, `packages/dartclaw_runtime/test/web/settings_form_test.dart` and `packages/dartclaw_runtime/test/web/pages/task_detail_test.dart` name them.
  - **Verify**: `cmd: test -z "$(git grep -n -i -e AnthropicApiClassifier -e ClaudeBinaryClassifier -e anthropic_api_classifier -e claude_binary_classifier -e contentGuardClassifier -e contentGuardApiKeyConfigured -- packages apps schemas dev/architecture dev/state/PROMPT-SURFACES.md) $(git grep -n -e claude_binary -e anthropic_api -- 'packages/*/lib' 'apps/*/lib' schemas dev/architecture dev/state/PROMPT-SURFACES.md)"` – exits 0
  - **SATISFIES**: SC01

- **TI08** The Settings guard summary shows Provider and Model rows from the resolved pair, which flows from `SecurityWiring` through the path `contentGuardApiKeyConfigured` took (that flag and the API key row retired), and the guard editor and config API carry `guards.content.provider` with a clearable model
  - The guard editor renders `settings_page.dart#guardRegistryFields` from `ConfigMeta`, so TI01's fields reach it with no template edit.
  - **Verify**: `packages/dartclaw_runtime/test/templates/guard_config_summary_test.dart#content guard summary shows the resolved provider and model` – enabled: Provider `claude`, Model `haiku`, no Classifier or API key item; disabled: both `-`; and `packages/dartclaw_runtime/test/api/config_api_guard_editor_test.dart#guards.content.model clears and guards.content.provider is restart-tier` – S11's editor render, `GET`, both clears and the `PATCH` behave as stated
  - **SATISFIES**: S11, S12

- **TI09** Every test that wires security or a runtime with the default config passes with no `claude` or `codex` on `PATH`
  - **Verify**: `cmd: env PATH="$(dirname "$(command -v dart)"):/usr/bin:/bin" dart test --reporter=failures-only packages/dartclaw_runtime apps/dartclaw_cli` – exits 0; run it after confirming neither `claude` nor `codex` lives in that `dart` directory, `/usr/bin` or `/bin`
  - The two testing profiles that set `agent.provider: codex` with no `guards.content.model` (`dev/testing/profiles/workflows/data/dartclaw.yaml`, `dev/testing/profiles/conversation-loop/temporary_conversation.yaml`) would exit 1 after this story; set `guards.content.model` to each profile's `agent.model`.
  - ASSUMPTION: the profiles keep the guard on with the Codex model rather than disabling it, so they exercise Codex classification – disabling the guard there is the alternative if their model cannot classify.
  - **SATISFIES**: SC03

- **TI10** The docs and records this story falsifies describe the shipped wiring
  - `docs/guide/security.md` and `docs/guide/configuration.md`: `guards.content.provider`, the `haiku` default and Codex's required model, Claude and Codex only, the four refusals, the removed key; `CHANGELOG.md` breaking entry with the migration, including that a Codex deployment with the guard on now classifies through Codex and must set a Codex `guards.content.model` (or point `guards.content.provider` at a Claude entry), and that a leftover `haiku` fails every classification; `dev/state/PROMPT-SURFACES.md` rows of the deleted classifiers removed; `dev/architecture/security-architecture.md` with `diagrams/security-call-sites.svg`, and `configuration-architecture.md`; `dev/state/UBIQUITOUS_LANGUAGE.md` § Guarding & Audit row "content classifier" (no "classifier provider" synonym); `packages/dartclaw_runtime/AGENTS.md` § Security wiring (a null scan now means only a disabled guard) and `packages/dartclaw_kernel/AGENTS.md`'s outbound-HTTP line (no kernel classifier calls `httpRequest` any more).
  - **Verify**: `cmd: test -z "$(git grep -n -e 'classifier: claude' -e 'classifier: anthropic' -- docs/guide dev/architecture)$(git grep -n guards.content.classifier -- dev/architecture)" && git grep -q guards.content.provider -- docs/guide/security.md && git grep -q guards.content.provider -- docs/guide/configuration.md && git grep -q guards.content.provider -- CHANGELOG.md && git grep -qi 'content classifier' -- dev/state/UBIQUITOUS_LANGUAGE.md && dart test packages/dartclaw_kernel/test/config_meta_test.dart --plain-name "every accept-set row is in the operator guide inventory"` – exits 0; `security.md` names `guards.content.provider` and the refusals
  - **SATISFIES**: SC01, SC05

- **TI11** The classifier path takes no lease and no guard chain
  - **Verify**: `cmd: test -z "$(git grep -n ExecutionCoordinator -- packages/dartclaw_runtime/lib/src/runtime/security_wiring.dart)"` – exits 0, and the `CliContentClassifier` construction in `_wireContentGuard` takes no lease, coordinator or `GuardChain` argument
  - **SATISFIES**: SC02

## Implementation Observations

### Codex latency branch (TI06)

S01's record (p95 6.5 s on `gpt-6-luna`, codex-cli 0.175.0, 2026-12-10) is at or below 15 s, so nothing was added: a Codex content-guard provider wires, and the only Codex-specific refusal is the missing model.

### Decisions

- ASSUMPTION: `SecurityWiring` takes `providerProbeEnvironment` as a required constructor parameter, so no construction can build a classifier with no credential path; tests that classify nothing pass a closure that throws – an owner preferring an optional parameter with a fail-closed default would make it nullable.
- ASSUMPTION: `DartclawRuntime` exposes the wired scan as `@visibleForTesting contentScan`, so the composition-root proofs classify through the real wiring rather than a test seam – S03 may read it for its end-to-end proof.
- ASSUMPTION: `Process.start` resolves a bare executable name on the test process's own `PATH`, not the spawn environment's, so the composition-root proofs name their stand-ins by absolute path; the startup executable check still resolves a bare name on the wiring environment's `PATH`, which `security_wiring_content_scan_test.dart` proves with an injected one – a classifier that should resolve on the spawn environment's `PATH` would need `runInShell` or its own lookup in S01's classifier.
- ASSUMPTION: `wireTestSecurity` (`harness_wiring_fixture.dart`) turns the content guard off unless the caller supplies a probe-environment builder, and the `SecurityWiring`, headless and standalone-CLI tests that classify nothing set `contentGuardEnabled: false`, per § Constraints & Gotchas; `harness_wiring_test.dart#wired logical-agent sessions apply the configured content guard` now classifies through a stand-in answering `prompt_injection` under `fail_open: true`, so only the verdict can block (checked: answering `safe` fails it) – before, it passed on `/bin/echo` through the deleted binary classifier.
- ASSUMPTION: `.dartclaw/dartclaw.yaml`, the config `dev/tools/dartclaw-workflows/run.sh` uses, is Codex with no content-guard model like TI09's two profiles, so it gets `guards.content.model: gpt-5.5` (its `agent.model`); `temporary_conversation.yaml` sets no `agent.model`, so it gets `gpt-6-luna`, the Discovered Requirement's deployment model – the owner may prefer `guards.content.enabled: false` there.
- ASSUMPTION: the CHANGELOG entry opens a `## [0.29.1] - 2026-12-10` section although the version is not yet pinned: shipped sections are records, and `dev/tools/check_versions.sh` reads the heading only at release, where preparation re-dates it – the owner may prefer to hold the entry until the pin.
- ASSUMPTION: scenario S13 (no `providers` section) is proven inside the S01 composition test, whose config has no `providers` section and wires on `claude`, rather than as a separate test.
- ASSUMPTION: the content guard still wires (and its refusals still run) under `guards.enabled: false`, as before this story, because the same scan serves `web_fetch` and outbound MCP results, not only the guard chain.

#### DRIFT

- spec-stale: SC01/TI07's Verify `test -z "$(…) $(…)"` can never exit 0 – the literal space between the two substitutions makes the string non-empty – and its pathspecs `'packages/*/lib'` / `'apps/*/lib'` match no file (git pathspec `*` without `:(glob)` matches `lib` only as a whole path, per `LEARNINGS.md`). Run instead as two `git grep` calls with `':(glob)packages/*/lib/**'` and `':(glob)apps/*/lib/**'`: both print nothing.
- spec-stale: TI09's restricted `PATH` (`dart`'s directory, `/usr/bin`, `/bin`) has no `node`, which the runtime's controller tests need, and Homebrew's `node` directory also holds `codex`. Run with a directory holding only a `node` symlink appended (`.agent_temp/s02-node-shim`).

### Deferred to plan-final verification

- Full tier (`mise check-full`): run with `--no-full-tier`, so it is left to the plan run on the combined revision. The fast tier (`mise check`) ran whole and passed, as did `dart test dev/fitness` (+122) after the kernel barrel edit.

### Verification notes

- The fast tier's format step later failed only on `packages/dartclaw_workflow/test/workflow/{built_in_workflow_contracts_test.dart,workflow_builtin_implement_prd_test.dart}`, uncommitted edits of another session in the shared worktree; its other steps re-ran green on the final tree (`dart analyze --fatal-infos` no issues, `arch_check` 18/18, `server_test.dart` +31), and `dart format` reports no file of this story.
- `embedded_assets_test.dart` failed twice in the restricted-`PATH` runtime suite because the gitignored generated library held `build/bridge-embed` assets from an earlier embed; `dart run dev/tools/embed_assets.dart` cleared it (+1). Not this story's.

### Review

- Note (visual, P4): with the guard disabled, the Content Guard card still shows the green `Fail-closed` badge beside `Enabled: No` (`guard_config_summary.dart`, behaviour unchanged by this story). Routing: Note – render it muted or `-` while disabled if the owner wants.

Reviewed: one fresh reviewer (`andthen:review --quick --fix --auto`) – 0 Fix, 3 Note: F1 no on-screen check of the S12 card, closed by a fresh `andthen:visual-validation` reviewer (pass in 8 of 9 state × viewport × theme cells, disabled/mobile/dark not captured; one P4 above, open); F2 two stale "not configured" null-scan dartdocs (`outbound_mcp_pool.dart`, `web_fetch_tool.dart`) and F3 `configuration.md` not pointing at the refusals, both fixed after review as doc tidies. Open: the P4 badge note.

### Noticed but not touching

- NOTICED BUT NOT TOUCHING: `dartclaw init` writes only `guards.content.enabled` (`apps/dartclaw_cli/lib/src/commands/init/setup_apply.dart`), so an operator who picks Codex and keeps the default guard on gets a config `dartclaw serve` refuses until `guards.content.model` is set (inferred from the code; the refusal line names the fix). Which model `init` should write, or whether it should ask, is an owner decision. Routing: owner, via the plan run's triage.

## Discovered Requirements

- **Title**: Codex latency record is for `gpt-6-luna`. **Description**: S01 measured p50 4.5 s, p95 6.5 s (n=20, codex-cli 0.175.0, 2026-12-10) on `gpt-6-luna`; the sharedDecision "Codex latency outcome" resolves to: Codex classification ships, no Codex-family startup refusal. **Rationale**: the plan named no model; the shell's `DARTCLAW_LIVE_CODEX_MODEL=GPT-6.1-Luna` is refused by codex-cli 0.175.0 on a ChatGPT login. **Interpretation**: the owner confirmed (2026-12-10) `gpt-6-luna` is the model a Codex deployment puts in `guards.content.model`, so the record stands; use it in examples where a Codex model is shown. **Traced from**: S01/TI07. **Date**: 2026-12-10.
- **Title**: CHANGELOG names the agent-visible failure text. **Description**: since S01, a failed classification's `failureReason` is the reason wire name alone, so `web_fetch`'s failure text ends in the code (e.g. `Content classification failed — unexpected`) rather than the exception text; this story's breaking CHANGELOG entry says so. **Rationale**: S01 deferred the CHANGELOG entry, since the PRD places it with S02/S03. **Interpretation**: one line in this story's entry; S03 adds only its own alert and health items. **Traced from**: S01/TI02. **Date**: 2026-12-10.
