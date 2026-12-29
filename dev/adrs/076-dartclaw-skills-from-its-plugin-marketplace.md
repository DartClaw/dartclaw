# ADR-076: DartClaw's Skills Install From Its Own Plugin Marketplace

**Status:** Accepted 2026-12-25 for 0.32 (D3 amended 2026-12-25: preflight refuses a skill name the plugin does not have)
**Deciders:** DartClaw team (owner decision, 2026-12-25)

**Supersedes:** [ADR-040](040-andthen-skills-via-canonical-name-resolution.md) §5 (the skills bundled in the binary and copied by `SkillProvisioner`), and with it item 4 of [ADR-026](026-skill-reference-validation-via-harness-introspection.md). The rest of ADR-040 stands: AndThen skills keep their canonical names and stay operator-installed.
**Related:** [ADR-027](027-claude-harness-setting-sources-default.md) (user plugins reach spawned Claude Code sessions), [ADR-041](041-framework-agnostic-workflow-engine-generic-output-validation.md) (the engine stays generic), [ADR-047](047-embedded-binary-assets.md) (embedded assets), [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) (one authority per concern).

## Context

A harness finds a skill in the user's home, in the project tree of its working directory, or in an installed plugin. DartClaw's data directory is none of these. So the binary carried its skills, copied them to the data directory at each start, linked them into every configured project and copied them into every task worktree. That took about 790 lines of code, wrote into users' checkouts and showed nobody which version was in use.

AndThen's skills already arrive as a plugin the operator installs. A plugin at user scope is visible on the host from every checkout and worktree with nothing copied.

A plugin can be missing, disabled or from another DartClaw release. The existing preflight asks a harness for its skill names, which cannot show a version.

Observed on 2026-12-25 with Claude Code 2.1.353 and codex-cli 0.177.4:

- Both CLIs report a plugin's version and whether it is enabled as JSON (`claude plugin list --json`, `codex plugin list -m dartclaw --json`). Neither shape is a documented contract.
- Codex's model-answered skill list shows plugin skills marked `disable-model-invocation: true`. Claude Code's does not. The skills DartClaw's workflows use carry that mark.
- Asked to run a plugin skill that does not exist, both harnesses say so and end the turn normally.

## Decision

**The DartClaw repository is a plugin marketplace for Claude Code and Codex. Its plugin `dartclaw` carries DartClaw's skills, the operator installs it, and a run that uses one starts only when the plugin is installed, enabled and at exactly the binary's version.**

- **D1 – Layout and names.** The plugin lives in `plugin/`, with the marketplace manifests at the repository root. Definitions and the engine name a skill `dartclaw:<skill>` on both harnesses. The three version fields follow DartClaw's version, and `dev/tools/check_versions.sh` fails when one differs.
- **D2 – The plugin check.** Preflight checks each provider that runs a `dartclaw:` skill, for a step or for the engine's merge resolution, after the provider login check and before any step. It fails, in this order, when an isolation setting hides user plugins, or the plugin is not installed, at another version or disabled. The error carries that harness's recovery commands, pinned to the release tag, or the setting to change. `workflow validate --skills` reports the same text as a warning.
- **D3 – One name rule for both harnesses.** A `dartclaw:` reference resolves only to its authored name, so a hyphenated copy left by an older version never runs in the plugin's place. That name must be one the plugin has. The plugin is at the binary's version, so the binary's own list decides: `dev/tools/embed_assets.dart` generates it from the `plugin/skills/` directories, names only. An unknown name fails preflight after the plugin check, naming the step and the skills the plugin has. The Codex `ns:skill` to `ns-skill` alias still serves other namespaces.
- **D4 – Owners.** `CliSkillIntrospector` is the only reader of plugin state, and `workflow_skill_preflight.dart` holds the only check. The engine knows no plugin id, version, skill name list or command: `buildWorkflowSkillPreflightConfig` in `dartclaw_runtime` supplies them (ADR-041).
- **D5 – Where the state is read.** Under the provider's own probe environment, with one exception. With a stored Codex subscription it is read from the operator's Codex home, because the dedicated home mirrors the plugin but not the marketplace record `codex plugin list` needs. Claude Code entries at project or local scope do not count, because the check does not run in the run's project.
- **D6 – Refused placements.** These cannot see user plugins, and preflight refuses them: container steps (every skill, before any probe), a Claude provider with `inherit_user_settings: false`, a Codex provider with `use_system_codex_home: false` and no stored subscription, and ACP providers.

## Consequences

- The binary writes no skill into a data directory, a checkout or a worktree. The code that did so has an empty list to work from and can be deleted.
- Users install one more plugin per harness and update it after every DartClaw upgrade. A forgotten update stops the next run before any step.
- `merge_resolve` in a custom workflow worked in container steps through the worktree copies. It now needs host execution, as AndThen's skills already did.
- A misspelled `dartclaw:` name fails before any step. Dispatched, it would end the turn normally, and the host reads no prose for it (ADR-054).
- A source checkout that gains, loses or renames a skill needs `embed_assets.dart` run again, or preflight judges by the old list.
- A vendor that changes its `plugin list` JSON breaks the check. It then fails with the raw output instead of guessing a state.
- Codex caches a plugin by version, so an edit under `plugin/skills/` reaches a live Codex step only after a reinstall. Claude Code runs a plugin added from a folder from that folder, so the edit reaches it at once, and the check judges such a plugin by the version in the folder.

## Alternatives Considered

1. **Keep the skills in the binary and copy them** – rejected. It matches the binary's version by construction and works in containers and isolated sessions, but keeps the copying code and the writes into users' checkouts. The built-in workflow needs AndThen's plugin anyway, so it gains nothing in those placements.
2. **Ship them in IT-HUSET's marketplace** – rejected: the plugin's version must follow DartClaw's release, so it belongs in the same repository and tag.
3. **Accept a range of plugin versions** – rejected: releases move in lockstep and nobody has asked for a range. An exact match needs no compatibility policy.
4. **Require the skill in the harness's list as well** – rejected. Claude Code's list omits these skills, so every run there would fail. Doing it for Codex alone would put one vendor's listing behaviour into the engine.
5. **Check at `serve` startup** – rejected: it would start vendor CLIs for workflows that may never run, and preflight already fails before any step.

## References

- `packages/dartclaw_workflow/lib/src/skills/cli_skill_introspector.dart`, `packages/dartclaw_workflow/lib/src/workflow/workflow_skill_preflight.dart`, `packages/dartclaw_runtime/lib/src/runtime/workflow_skill_preflight_config.dart`, `dev/tools/check_versions.sh`.
- [Workflow Architecture § 11.1](../architecture/workflow-architecture.md#111-skill-resolution-and-preflight), operator guide [The DartClaw Plugin](../../docs/guide/andthen-skills.md#the-dartclaw-plugin).
