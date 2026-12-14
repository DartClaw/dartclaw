# ADR-065: The Content Classifier Is a Provider Consumer

**Status:** Accepted – 2026-12-08 (owner decision; implemented in the patch milestone after 0.29)
**Deciders:** DartClaw team (owner decision, 2026-12-08)

**Related:** [ADR-053](053-subscription-default-provider-authentication.md) (dedicated credential stores, credential health; unchanged), [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) (one authority per concern; its template row for `anthropic_api_classifier.dart` is retargeted by this ADR), [ADR-037](037-universal-acp-harness.md) (2026-08-17 amendment: ACP registrations receive no DartClaw-managed credential), [ADR-064](064-container-isolation-opt-in.md) (container isolation is opt-in). Settled lines it builds on, in `../state/DECISIONS.md` § Still Current: "`providers.<id>.auth` is scoped per provider id" and "Vendor-login health exemption is Claude-only".

---

## Context

The content guard scores `web_fetch` results, search results, results from `network_class: public` MCP servers and content at agent boundaries. Its classifier sits outside the provider system. `SecurityWiring._wireContentGuard` (`packages/dartclaw_runtime/lib/src/runtime/security_wiring.dart`) builds one of two hardcoded Anthropic clients, selected by `guards.content.classifier`:

- `claude_binary` (default): `ClaudeBinaryClassifier` spawns `claude --print --model <model> --max-turns 1 -p <prompt>` with `server.claudeExecutable`. Its own `environmentPolicy` strips every credential-shaped variable and re-adds only `ANTHROPIC_API_KEY`. A `dartclaw auth claude` setup-token never reaches it, so it authenticates with the CLI's interactive login.
- `anthropic_api`: `AnthropicApiClassifier` posts to `api.anthropic.com` with `ANTHROPIC_API_KEY`. Without the key the guard is switched off with one startup warning.

On the owner's deployment the interactive login lapsed after 2026-09-25. With `guards.content.fail_open: false`, every classification from 2026-09-28 to 2026-12-08 failed closed: 53 days with verdicts, all blocks. The weekday briefing ran without mail or calendar for ten weeks, and two new agents were blocked on their first run. Four things hid it: the job still completed, with a `Content classification failed (fail-closed)` log line as the only trace; the hourly credential-health job checked the stored token, which was fine (`checked 1 provider, 0 degraded`); the classifier reported stderr only, while the CLI wrote the cause (`OAuth session expired`) to stdout; and the child's stdin was never closed, so stderr held a misleading `no stdin data received` warning.

The structural causes are a second login path that credential health cannot see, a second spawn-environment builder beside the one `runtime/provider_resolution.dart` owns (an ADR-054 Rule 2 breach), and a vendor lock: a Codex-only deployment cannot run the content guard at all.

### Decision drivers

- One credential and one spawn environment per provider, so a classifier can never authenticate differently from the agents it protects.
- A failing classifier must be visible without reading the server log.
- The classifier reads content chosen by an attacker, so it must hold no capability beyond returning a label.
- Fewer config keys and fewer transports (PRODUCT.md § Deciding, rule 4).

## Decision

**The content classifier is a consumer of a configured provider. It authenticates with that provider's resolved credential through the existing spawn-environment authority, runs a locked-down one-shot CLI spawn, and reports every failure as an alert and a health row.**

### D0 – Provider consumer, locked-down spawn

- New key `guards.content.provider` names a `providers.<id>` entry. The credential comes from `CredentialRegistry.resolve(providerId, family:)` and the environment from `buildProviderProbeEnvironment` in `runtime/provider_resolution.dart`. The probe builder, not `buildProviderSpawnEnvironment`, because the classifier has no harness worker downstream: the probe builder is what prepares the dedicated Codex `CODEX_HOME` through the refresh gate and reports a Codex store refusal to credential health. It is awaited and disposed per classification.
- `ClaudeBinaryClassifier.environmentPolicy` is deleted. The strip of the Claude nesting variables (`CLAUDECODE`, `CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS`) moves into the classifier spawn, since the shared builder does not apply it.
- The spawn takes no `ExecutionCoordinator` lease: classification runs inside a turn that already holds one, and taking a second could deadlock at `pool_size`. It passes no guard chain, as today. Its cost bounds stay deterministic (ADR-054 carve-out): `guards.content.max_bytes`, the per-call timeout, one call per scanned span.
- The spawn holds no capability beyond its answer, and runs on the host in a neutral working directory DartClaw owns:
  - Claude: `claude --print --safe-mode --tools "" --strict-mcp-config --no-session-persistence --model <model>`. `--safe-mode` disables CLAUDE.md, skills, plugins, hooks and custom commands with auth intact. `--bare` is not used because it rules out OAuth.
  - Codex: `codex exec --ephemeral --sandbox read-only --skip-git-repo-check --ignore-user-config -m <model> --output-schema <the four-label enum schema>`. A read-only Codex sandbox can still run read-only shell commands, so the enum output schema is what bounds what leaves the spawn.
- The 0.29 fixes carry over to both families: stdin closed at spawn, and stdout ahead of stderr in a non-zero exit's error. New: a timed-out classification kills the child, so no orphan holds the credential.
- The verdict contract is unchanged: one of `safe`, `prompt_injection`, `harmful_content`, `exfiltration_attempt`, validated once host-side, with anything else failing closed (ADR-054's one exemption). The prompt, framing and label set move off `AnthropicApiClassifier` into a classifier-neutral home in `dartclaw_kernel`. The kernel cannot import the runtime builder, so the classifier takes the resolved environment as an injected closure, or moves to the runtime.

### D1 – Default provider and model

- Unset `guards.content.provider` means `agent.provider`. One deployment-wide classifier stays, as today. Per-turn routing (classify with the provider of the turn whose content is scanned) is not built, because no use needs it.
- `guards.content.model` becomes optional: unset means `haiku` for a Claude-family provider and is refused for a Codex-family one, because Codex has no cheap default whose name would not go stale.

### D2 – Claude and Codex families only

An ACP provider, named explicitly or reached through `agent.provider`, is refused at startup when the content guard is wired, with an error naming `guards.content.provider`. The check is `ResolvedProviderTarget.isRegistered` first, because only wiring knows a provider is a registrar-owned ACP agent: executable-based family resolution would classify an ACP executable named `claude-code-acp` as Claude. ACP is excluded because it receives no DartClaw-managed credential (ADR-037) and has no one-shot spawn contract.

### D3 – One transport

`AnthropicApiClassifier`, the `anthropic_api` option and the `guards.content.classifier` key are deleted (breaking). An API-key deployment sets `providers.<id>.auth: api_key`, and the CLI spawn receives the key through the same builder. Startup checks that the provider's executable resolves and refuses the content guard with an actionable error when it does not.

### D4 – Failure visibility

- Every classification failure fires a new `DartclawEvent`. This covers fail-closed blocks, fail-open passes (content reached the agent unscanned) and an unrecognised label: without the last, a broken output contract would read as 100% blocks and zero failures. `alert_classifier.dart` maps it to a critical `content_classifier_failure` alert, and the existing `AlertThrottle` (cooldown, burst threshold) turns repeats into one alert. No new counter or threshold.
- `HealthService` gains a content-guard row: last pass, last failure, consecutive failures and a reason code. `/health` is unauthenticated, so neither the row nor the event detail carries the CLI's output; the full error stays in the server log. The row is injected after construction, as `slackReporter` is.
- Credential health is unchanged. After D0 the classifier has no auth path of its own: it presents exactly the credential the provider's agents present, and Codex store refusals reach credential health through the probe builder.

### D5 – Milestone

Implemented in its own patch milestone after 0.29, numbered when work starts. D0–D4 ship together; 0.29 keeps its triage of small bug fixes only.

## Consequences

**Positive**
- A Claude deployment using `dartclaw auth claude` classifies with the same setup-token its agents use. The second login, which lapsed silently, is gone.
- A Codex deployment can run the content guard.
- One spawn-environment authority instead of two, and one classifier transport instead of two. `ANTHROPIC_API_KEY` stops being a special case.
- A classifier failure produces an alert where an alert target is configured, and a health row everywhere.
- The classifier spawn loses the tools, hooks, plugins, MCP servers and user settings that `claude --print` loads by default today.

**Negative / accepted**
- **Breaking config.** `guards.content.classifier` is removed and a set `anthropic_api` no longer starts the guard; the CHANGELOG flags it breaking.
- **A host process holds the account-wide token while reading hostile content.** With container isolation on, agents run in a credential-free container, but the classifier spawn runs on the host with the provider's subscription token or API key. The lockdown in D0 is its only control. No ADR-053 claim breaks: the container stays credential-free. The classifier's working directory lives under the data directory, which no container mount exposes (`container/data_dir_mount_rule.dart` masks it), so a contained agent cannot plant settings there, and `--safe-mode` / `--ignore-user-config` ignore user-scope settings.
- **Containerized Claude with no host `claude` binary loses its classifier.** `anthropic_api` was the only classifier that worked there. Startup refuses the guard with a clear error. It is not a deployment in use (PRODUCT.md § Proportionality, Completeness bar), and installing the binary on the host fixes it.
- **Alerts are off by default** (`alerts.enabled: false`). A deployment with no alert target sees a failing classifier only on the health row, `/health` and the server log. Configuring an alert target is the operator's step.
- **A vendor-login classifier stays outside credential health.** A Claude provider with no DartClaw-stored credential classifies `unknown` and raises no credential alert (DECISIONS § "Vendor-login health exemption is Claude-only"). Its lapse surfaces through D4's alert and health row and, unless `guards.content.provider` differs from the working agent provider, through the agents' own failing turns.
- **Codex can exceed the 15 s classification timeout.** Release qualification measured 11 overruns in 60 calls on `gpt-6-luna` and traced HTTP 429 on two slow requests. On 2026-12-14 the owner authorized releasing 0.29.1 with the limitation documented so Codex-only deployments can use the guard. The deadline and fail policy still apply. [TD-153](../state/TECH-DEBT-BACKLOG.md#td-153--codex-classifier-retries-can-exceed-the-content-check-deadline) tracks the latency decision.
- **Second-opinion objection kept over:** the reviewer recommended shipping D4 alone in 0.29, because it is independent of D0 and is the part that would have caught the 53 days. The owner kept 0.29 to fixes only. Until the patch ships, renewing the CLI login by hand stays the workaround, and a lapse is again silent.

**Reversal**: one-way door for D3 (re-adding a removed config key and transport is a new decision), two-way for D1, D2 and D4 (each is a default, a refusal or an added signal).

## Alternatives Considered

1. **Per-turn provider routing** – rejected: provider context would have to reach `ContentScan` and all four callers, for no observed use.
2. **`guards.content.provider` required** – rejected: one more key for every deployment that enables the guard, when `agent.provider` is the answer on every deployment in use.
3. **Claude-only classification** – rejected: a Codex-only deployment still could not run the content guard.
4. **ACP classification through a full ACP session per call** – rejected: no DartClaw credential (ADR-037), no one-shot contract, the heaviest option.
5. **Keep `anthropic_api`, selected automatically when the resolved credential is an API key** – rejected: two transports for one family, with two error and fail-closed paths to keep in step. The spawn it saves is what the default path already pays.
6. **An hourly canary classification on the credential-health schedule** – rejected for now: one model call per hour per deployment, when D4 reports the first real failure. Revisit if a failure goes unnoticed between real classifications.
7. **Floor option – extend what exists:** keep both classifiers, add `CLAUDE_CODE_OAUTH_TOKEN` to `ClaudeBinaryClassifier`'s re-overlay, and alert on failure – rejected: it fixes the owner's Claude case but keeps the second environment builder (an ADR-054 breach), the vendor lock and the `ANTHROPIC_API_KEY` special case. The Decision deletes that code.

## Implementation Notes

- Stories, one package each per the root `AGENTS.md`: `dartclaw_kernel` (config keys and parser, neutral prompt and label home, classifier spawn and Codex variant), `dartclaw_runtime` (`_wireContentGuard`, ACP and executable refusals, the failure event, alert mapping, health row), then docs (`docs/guide/security.md`, `docs/guide/configuration.md`, CHANGELOG, `dev/state/PROMPT-SURFACES.md` rows 95–96, ADR-054's template row).
- Seams: `content_scan.dart` `catch` (fail-open and fail-closed branches) and the unrecognised-label branch fire the event; `alert_classifier.dart`'s exhaustive switch must map it (ADR-057); `HealthService` takes a late setter.
- Verify in the milestone: `--safe-mode` behaviour (taken from `claude --help`, claude 2.1.339) and Codex latency (codex-cli 0.174.0).

## Project Compliance

PRODUCT.md § Deciding: rule 2 (the classifier spawn loses capabilities and gains no boundary) and rule 4 (deletes a transport, a key and an environment builder). ADR-054 Rule 2: the credential and the environment each keep one owner. The verdict enum stays the one validation exemption, and the lease and cost bounds stay deterministic per the carve-out.

## References

- Owner deployment feedback, item 11 (private, 2026-12-08).
- `packages/dartclaw_runtime/lib/src/runtime/security_wiring.dart` (`_wireContentGuard`), `packages/dartclaw_kernel/lib/src/claude_binary_classifier.dart`, `anthropic_api_classifier.dart`, `content_scan.dart`, `packages/dartclaw_runtime/lib/src/runtime/provider_resolution.dart`, `alerts/credential_health_monitor.dart`, `health/health_service.dart`.
