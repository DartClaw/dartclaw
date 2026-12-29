# DartClaw Testing — Profiles, Scenarios, and Smoke Tests

This directory hosts everything needed to run DartClaw against pre-configured environments:

- **`profiles/`** — pre-configured DartClaw environments and command runners. Server profiles include seeded data and
  a `run.sh`; Windows-native profiles use PowerShell. Used by `UI-SMOKE-TEST.md`, by scenario files, and by two
  automated gates: the local `linux` release gate in `dev/tools/release_check.dart` runs `container/run.sh --ci --built`, and
  `dev/tools/test_workspace.sh` runs `conversation-loop/visual_checks_test.sh`.
- **`scenarios/`** — AI-native acceptance scenarios. Markdown files with YAML frontmatter that describe full-system interactions (browser + API + governance) in natural language. Run via the `test-scenario` skill — see `scenarios/README.md`. The native-Windows qualification procedures (`windows-*.md`) carry no frontmatter and are run by hand from PowerShell.
- **`UI-SMOKE-TEST.md`** — the canonical 34-case UI smoke test, run against the `plain` profile.

## Profile Quick Reference

Select checks using the [experimental-stage testing scope](../guidelines/TESTING-STRATEGY.md#verification-scope-at-the-experimental-stage).
The profile inventory is not a requirement to run every suite. Full accessibility and device/zoom qualification is
opt-in. Some `conversation-loop` cases still bundle strict audits with functional checks; their exit status and
receipts retain that meaning. Report scoped functional evidence separately rather than relabelling a failed run.

| Profile | Port | Run command | Purpose |
|---|---|---|---|
| `plain` | 3335 | `bash dev/testing/profiles/plain/run.sh` | Minimal seeded data, no channels. Backs `UI-SMOKE-TEST.md` and `scenarios/session-lifecycle.md`. |
| `channels` | 3336 | `bash dev/testing/profiles/channels/run.sh` | WhatsApp, Signal, Google Chat and Slack channels (Slack off until the owner enables it), with the custom `approval-demo` workflow whose approval gate the run-loop scenarios answer. Hardware pairing flow and Slack setup are documented in [the manual channel checklist](channel-e2e-manual.md). |
| `governance` | 3337 | `bash dev/testing/profiles/governance/run.sh` | Tight governance limits + budget seeding. Backs the governance-enforcement scenario. |
| `visual` | 3338 | `bash dev/testing/profiles/visual/run.sh` | Desktop and mobile visual smoke profile. Seeds PostgreSQL before serve with accepted, failed and review tasks, completed, failed and awaitingApproval workflow runs with step tasks, a push-back round and gate rounds (the gated runs use the custom `approval-demo` workflow), run origins, `daily-summary` and `test-job` prompt-job runs, turns, and three improvement proposals linking their proposer run, so the runs list, metrics page and improvement inbox render seeded content. |
| `workflows` | 3333 | `bash dev/testing/profiles/workflows/run.sh` | Codex-first workflow execution against the `DartClaw/workflow-test-todo-app` fixture repo. Publish runs need a GitHub token; `run.sh` takes `GITHUB_TOKEN`, else the fixture askpass file, else `gh auth token`. |
| `workflow-contract` | n/a | `bash dev/testing/profiles/workflow-contract/run.sh` | Fast deterministic workflow contract checks. Use while iterating on workflow YAML, gates, output contracts, and resolver behavior. |
| `workflow-live` | n/a | `bash dev/testing/profiles/workflow-live/run.sh --canary <name>` | Explicit live workflow integration canaries and full sweep. Codex requires the installed AndThen plugin; the runner copies and enables it in a hermetic `CODEX_HOME`, installs the `dartclaw` plugin there from the checkout, then runs fail-fast provider/model preflight (`--skip-preflight` to skip). Captures logs and summarizes warning patterns. |
| `conversation-loop` | n/a | `bash dev/testing/profiles/conversation-loop/run.sh --case <name>` | Browser and process-boundary conversation journeys. `run.sh --help` lists the cases. `visual_checks.sh`'s `assert_layout_canon` measures the live app against the layout canon (desktop control heights, 40px topbar, composer anchoring, 44px touch targets, overflow, alignment, placeholder leaks); review its retained screenshots against the accepted design reference. |
| `container` | 3341 | `bash dev/testing/profiles/container/run.sh` | Real container isolation end to end: a turn runs inside a container, the container holds no provider credential, and a task tool is served over the MCP bridge. SIGKILL leaves the turn container running; restart reclaims it and its generated state. Reports a stated skip when no container runtime answers. |
| `container --ci` | 3342 | `bash dev/testing/profiles/container/run.sh --ci` | Runs from source. The Lima release gate adds `--built` to exercise its fresh candidate executable. Boots a config declaring `container.enabled: true` and asserts the server enabled container isolation; under `true` a missing runtime, engine or bridge exits the server instead of downgrading, so the boot fails. An absent runtime is a failure, not a skip. Injects SIGKILL and three decoys, then proves restart reclaims only the owned labelled decoy. Issues no model turn and needs no credential. |
| `container coding` | 3343 | `bash dev/testing/profiles/container/coding.sh` | Runs `implement-plan` on the story spec of each fixture (Dart, Node, Python, Rust, Go) in workspace containers, building each fixture’s recipe image by default; `DARTCLAW_CODING_IMAGE` selects an already-built image for all fixtures. `--provider claude\|codex` and `--fixture dart\|node\|python\|rust\|go` select runs; `--baseline` records install/test failures without accepting placement, credential or cleanup failures. Uses a DartClaw credential store named by `DARTCLAW_CONTAINER_DATA_DIR` or `ANTHROPIC_API_KEY` / `CODEX_API_KEY`. Records task placement, command exit/output, Dart lockfile diffs and Codex rollout observations under `.agent_temp/container-coding/`. |
| `windows-runtime` | 3340 | `./dev/testing/profiles/windows-runtime/run.ps1 -ArtifactPath <zip> -SkipProviders` | Native Windows x64 release smoke: server, Web UI, PostgreSQL lexical storage/search, and file-watch reload. Claude and Codex turns are optional compatibility layers. Writes the layered report to `.agent_temp/windows-runtime-smoke.md`. |

## Evidence and milestone records

Keep reusable runners and test instructions under `dev/testing/`. Version-specific qualification ledgers and milestone
runbooks live beside the plan in `dev/specs/<version>/`. Preserve the results in the PRD under the
[spec lifecycle](../guidelines/SPEC-LIFECYCLE.md).
Scenarios under `scenarios/` stay durable and carry no version or ledger-row references.

Store run artifacts under `.agent_temp/`. Record the command, environment, tested revision and working-tree changes,
exit status, and artifact paths. Distinguish focused evidence from full-suite results, working-tree results from
committed-candidate results, and deferred checks from passes. Preserve failed attempts when recording a later fix.
Use [Key Development Commands](../guidelines/KEY_DEVELOPMENT_COMMANDS.md) for repository gates and
[Release Preparation](../guidelines/RELEASE_PREPARATION.md) for release requirements rather than duplicating them in ledgers.

## Running profiles

Each Unix server profile resolves the repo root from `dev/testing/profiles/<name>/run.sh`, copies its seed data to a
writable temp directory by default, and starts `dartclaw_cli` in `--dev` mode. Set `DARTCLAW_<PROFILE>_DATA_DIR`
(e.g. `DARTCLAW_VISUAL_DATA_DIR=/tmp/visual`) to persist those server-profile states across runs. Command and
Windows-native profiles document their own inputs in the table and linked scenario.

The `plain`, `channels`, `governance`, `visual`, and `container` launchers use `DARTCLAW_POSTGRES_URL` when set. Otherwise
they start a disposable PostgreSQL 14 database through Docker or Podman and remove it when the launcher exits. Supply
a dedicated PostgreSQL 14+ database through that variable when you need state to survive a restart, including when
using a persistent `DARTCLAW_<PROFILE>_DATA_DIR`. The `workflows` profile persists its data by default and requires the
variable. The Windows runtime smoke also requires it and expects a native PostgreSQL service. Do not point concurrent
profiles at the same database: the serving interlock and seeded data are profile-specific.
Existing persistent data directories keep their copied YAML; add `database.url: ${DARTCLAW_POSTGRES_URL}` there if the
copy predates 0.27.

The `workflow-contract` and `workflow-live` profiles are command profiles rather than server profiles. They do not bind a port. Use them as the workflow validation ladder:

```bash
bash dev/testing/profiles/workflow-contract/run.sh
bash dev/testing/profiles/workflow-live/run.sh --canary step-isolation
bash dev/testing/profiles/workflow-live/run.sh --canary user-plugins
bash dev/testing/profiles/workflow-live/run.sh --canary implement-plan
bash dev/testing/profiles/workflow-live/run.sh --full
```

Do not use the workspace-root `dart test -t integration` command as a workflow gate. The root has no default `test/` directory, and integration-tagged suites are skipped by default unless run with `--run-skipped` against explicit files.

The Windows runtime profile is release-ready only when its artifact-mode verdict is `supported`. `-SkipProviders` stays
explicit and uses a startup-only stub so the deterministic core layers run without credentials. Omit it to revalidate
live Claude and Codex compatibility after relevant integration changes. See `scenarios/windows-runtime-smoke.md`.

`-ArtifactPath` is the release-qualification mode. It validates that the archive has no SQLite runtime asset and uses
a native PostgreSQL 14+ service for storage/search. `-SourceDir` remains useful for diagnosis but does not qualify the
release artifact. Use artifact mode unless you have a reason not to.
The `windows-x64-host` layer reports `skipped` on an arm64 Windows host, which alone keeps that host from ever
reaching a release-ready verdict.

Scoop qualification is defined separately in `scenarios/windows-scoop.md`. Keep install/update/uninstall audits separate
from the deterministic tag workflow; local reports belong under `.agent_temp/`.

### Container coding qualification

`container/coding.sh` qualifies workspace placement and coding mechanics through fixture `implement-plan` runs.
The runner copies `fixtures/project-instructions.md` into each disposable project's `AGENTS.md` and `CLAUDE.md`
before the first commit. The instructions direct review and ship to the FIS before tool selection. A phase that reruns
acceptance installs into its own container and records install and test in separate tool results.

An auth-clean container can lack provider-native AndThen skills and access to linked-worktree Git metadata.
The fixture records these limitations and uses visible source and actual test results for the phase's required
artifacts and structured outcome. The production workflow requires the operator-installed
[AndThen plugin](../../docs/guide/andthen-skills.md).

## Scenarios

Scenarios live under `scenarios/`; runner scenarios reference profiles by name and port in their YAML frontmatter, while
the native-Windows procedures (`windows-*.md`) are run by hand from PowerShell. The `test-scenario` skill (at `.claude/skills/test-scenario/`) parses the frontmatter, verifies or starts the required profile, drives browser + API steps, and produces a structured pass/fail report.

Run a scenario by name (resolved under `dev/testing/scenarios/`) or by path:

```
/test-scenario session-lifecycle
/test-scenario dev/testing/scenarios/session-lifecycle.md
```

See `scenarios/README.md` for the scenario file format, sub-scenario conventions, and screenshot evidence layout.

## `.gitignore` Convention

**The `visual` seed is a canonical memory workspace, and must stay one.** It is the only profile that seeds
`workspace/memory/`, so it is the only one a memory-dialect change can break. 0.25 replaced the boot-time
`LegacyMemoryMigrator` with a fail-fast preflight, and the seed — still in the preview dialect, because the
migrator had been silently converting it on every run — stopped booting: `Memory preflight: failed / Stage:
legacy-dialect-detected`. It was converted by running the shipped upgrade path, `v0.24.2` once against a copy,
and the committed workspace is that output. A future change to the memory dialect has to convert this seed in
the same commit, or the profile stops starting.

`dev/testing/.gitignore` strips runtime artifacts (sessions, tasks, kv.json, search.db, etc.) from every profile by default, then re-includes the `visual` profile's seeded corpus because that profile relies on committed fixture data to render scenario-critical pages. New profiles inherit the strip-by-default behavior — add explicit `!profiles/<name>/...` re-includes if a profile needs committed seed data.
