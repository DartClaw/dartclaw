# AndThen Skills

DartClaw's built-in workflow, `implement-plan`, references AndThen-owned skills by canonical logical names such as `andthen:exec-plan`, `andthen:review`, and `andthen:ship`, and so does the `code-review` [starting point](workflows.md#starting-points). `implement-plan` runs a plan that already exists, so write one with `andthen:plan` in your coding agent first and pass its directory, or one story's spec, as `FEATURE` (see [`implement-plan`](workflows.md#implement-plan--run-a-plan-or-one-story)).

Install the single `andthen` plugin at version 1.5.0 or later for the provider that runs workflows. Both use its core skills. `implement-plan` also needs the `dartclaw` plugin, installed the same way ([The DartClaw Plugin](#the-dartclaw-plugin)). AndThen calls a story's spec a Feature Implementation Specification (FIS).

`andthen:exec-plan` runs `andthen:simplify-code` on each story's changes inside the `implement` step. There is no separate built-in simplify step.

DartClaw does not clone AndThen, run AndThen's installer, or create DartClaw-branded copies of AndThen skills. Install AndThen for the provider you run workflows with, then DartClaw resolves the canonical workflow reference to the provider-native skill name:

| Provider | Canonical reference | Provider-native name |
|---|---|---|
| Codex | `andthen:exec-plan` | `andthen:exec-plan` for a native plugin; `andthen-exec-plan` for a legacy skill installation |
| Claude Code | `andthen:exec-plan` | `andthen:exec-plan` |

Unknown providers use the authored skill name exactly.

## User-Scope Plugins

Project-scope installation is optional. On the direct host path, Claude Code inherits user settings and enabled plugins by default, including workflow steps with declared tools. `providers.claude.inherit_user_settings: false` opts into project-only settings. An omitted `allowedTools` policy inherits the harness tool surface; an explicit list restricts it, and `allowedTools: []` permits no ordinary tool calls. Native skill activation remains available for nonempty lists, and inherited native deny rules can further restrict permitted tools. User settings and plugin code are trusted: the allowlist filters ordinary tool callbacks; it does not sandbox plugin hooks or activation-time [skill shell preprocessing](https://code.claude.com/docs/en/skills#inject-dynamic-context).

Codex uses the operator's `CODEX_HOME` (default `~/.codex`) unless a dedicated subscription home or explicit isolation applies:

- A stored Codex subscription uses DartClaw's dedicated credential home and mirrors the operator home's enabled-plugin settings, plugin cache, and skills. It never copies the operator's authentication into that home. Payload symlinks are skipped, and destination paths must stay inside the dedicated home.
- Without a dedicated subscription, `providers.codex.use_system_codex_home: false` selects a temporary home with authentication but without user plugins. Skill preflight uses the same isolation and removes its temporary home after the probe.
- Containers retain their separate settings and credential boundary; host plugin inheritance applies to host execution.

Container steps therefore carry no skills, neither AndThen's nor DartClaw's. When workflow steps resolve to container execution (`container.enabled: true` without `tasks.execution: host`), preflight refuses every skill reference before dispatch. Run workflows that use skills with host execution.

Skill preflight checks the effective provider environment before dispatch. Codex uses the exact authored name when it is visible, then the legacy hyphenated name when available. A `dartclaw:` reference has no such fallback: [the plugin check](#the-plugin-check) decides it.

## The DartClaw Plugin

DartClaw's own skills come from the `dartclaw` plugin. The DartClaw repository is the marketplace it installs from, for Claude Code and for Codex. Workflows name each skill `dartclaw:<skill>` on both:

- `dartclaw:discover-andthen-plan` reads the plan or story `implement-plan` is given.
- `dartclaw:merge-resolve` resolves a merge conflict when a workflow turns on [`gitStrategy.merge_resolve`](workflows.md#agent-resolved-merge-conflicts-merge_resolve). DartClaw starts it itself, so no step names it.
- `dartclaw:propose-improvements` finds the patterns for the [`propose-improvements`](workflows.md#propose-improvements--fix-recurring-mistakes) starting point.
- `dartclaw:workflow` [writes and updates your own workflows](workflows.md#write-and-update-your-own-workflow-with-the-skill). You call it yourself in Claude Code or Codex, and no workflow names it.

### Install

Install the plugin in every harness that runs one of these skills, at the version `dartclaw --version` (or `dartclaw-workflow --version`) prints. Run the commands as the user that runs DartClaw. Replace `<version>`, as in `v0.32.1`.

Claude Code:

```bash
claude plugin marketplace add DartClaw/dartclaw@v<version> && claude plugin install dartclaw@dartclaw
```

Keep the default user scope. DartClaw does not count an install at project or local scope.

Codex:

```bash
codex plugin marketplace add DartClaw/dartclaw@v<version> && codex plugin add dartclaw@dartclaw
```

With a stored Codex subscription (`dartclaw auth codex`), install it in your own Codex home as shown. DartClaw reads the plugin's state there and mirrors the plugin into the home its workers use.

If you run DartClaw from a source checkout, add the checkout's path as the marketplace instead of `DartClaw/dartclaw@v<version>`. Claude Code then runs the plugin from that folder, so an edit under `plugin/skills/` needs no reinstall there, and the version that counts is the one now in the folder. Codex caches a plugin by version, so reinstall it there after such an edit.

### Update after a DartClaw upgrade

The plugin must be at exactly DartClaw's version, so update it in each harness after every DartClaw upgrade. The commands replace the marketplace because it points at the old release.

Claude Code, where removing the marketplace also uninstalls the plugin:

```bash
claude plugin marketplace remove dartclaw && claude plugin marketplace add DartClaw/dartclaw@v<version> && claude plugin install dartclaw@dartclaw
```

Codex:

```bash
codex plugin remove dartclaw@dartclaw && codex plugin marketplace remove dartclaw && codex plugin marketplace add DartClaw/dartclaw@v<version> && codex plugin add dartclaw@dartclaw
```

DartClaw 0.31 and earlier wrote its skills into the data directory and your projects. After upgrading from one of those versions, run [`dartclaw workflow cleanup-skills`](cli-reference.md#workflow-cleanup-skills) once to remove them.

### The plugin check

Before the first step of a run, DartClaw checks the plugin in each provider that runs a `dartclaw:` skill, whether a step names it or merge resolution needs it. Other providers are not checked. If the plugin is not installed, does not load, is at another version or is disabled, the run fails before any step, and the error holds the commands to run or the reason the harness gives:

```text
Plugin dartclaw@dartclaw is not installed for provider "claude"; 0.32.1 is required. Run `claude plugin marketplace add DartClaw/dartclaw@v0.32.1 && claude plugin install dartclaw@dartclaw`. Needed by: dartclaw:discover-andthen-plan, dartclaw:merge-resolve.
```

| The error says | What to run |
|---|---|
| `Plugin dartclaw@dartclaw is not installed for provider "<provider>"; <version> is required.` | The install commands |
| `Plugin dartclaw@dartclaw does not load on provider "<provider>" (<what Claude Code reports>).` | Fix what the reason names, such as a folder that moved. If the plugin came from a release, run the update commands |
| `Plugin dartclaw@dartclaw is <installed version> for provider "<provider>"; <version> is required.` | The update commands |
| `Plugin dartclaw@dartclaw is disabled for provider "<provider>".` | Claude Code: `claude plugin enable dartclaw@dartclaw`. Codex: `codex plugin add dartclaw@dartclaw`, which also enables a disabled plugin |
| `Provider "<provider>" hides user plugins, so plugin dartclaw@dartclaw is not visible.` | Nothing; change the provider setting the error names (see [Limits](#limits)) |
| `Unknown skill "dartclaw:<skill>" in step "<step>". Plugin dartclaw@dartclaw <version> has no such skill.` | Nothing; correct the name in the workflow to one of the skills the error lists |

The last one appears only when the plugin itself passes. DartClaw knows which skills the plugin has at its own version, so a misspelled `dartclaw:` name does not depend on what the harness answers.

To see the same text without starting a run, use [`dartclaw workflow validate <file> --skills`](cli-reference.md#workflow-validate).

### Limits

- **Containers.** Container steps carry no skills. When workflow steps run in containers, a run that uses any skill fails before its first step. Set `tasks.execution: host`, or turn container isolation off.
- **Claude Code without user settings.** `inherit_user_settings: false` on a Claude provider hides user plugins, so a run that uses a `dartclaw:` skill there fails before its first step. That holds even when the project's own `.claude/settings.json` enables the plugin. Set `inherit_user_settings: true`.
- **Codex with an isolated home.** `use_system_codex_home: false` on a Codex provider without a stored subscription hides user plugins too, and the run fails the same way. Set `use_system_codex_home: true`.
- **ACP agents.** DartClaw reads plugins only from Claude Code and Codex, so a `dartclaw:` skill on an ACP provider is refused before the first step.

In a project repository, DartClaw hides these entries through `.git/info/exclude`. It leaves the exclude file of a named
agent's workspace alone, so if you keep that workspace in git, the `dartclaw-*` entries show as untracked; add them to
its `.gitignore`. When `.claude`, `.agents` or their `skills` directory is a symlink, DartClaw logs a warning and does not
write through it.

## Diagnostics

When a workflow references an AndThen skill that is not installed for the effective provider, validation names the canonical reference, the provider, and the provider-native name. Check that the plugin is enabled in the settings scope used by that provider; an explicit isolation option can hide an otherwise installed user plugin.

Legacy `andthen:` configuration keys in `dartclaw.yaml` are ignored with warnings. They no longer control any active clone, cache, network, or source-management behavior.
