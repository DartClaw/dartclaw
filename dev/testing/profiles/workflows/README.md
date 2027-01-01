# Workflow Testing Profile

Run generic DartClaw workflows against the dedicated workflow-test-todo-app repository:
`https://github.com/DartClaw/workflow-test-todo-app`.
This profile provides a pre-configured environment with custom workflow workspace, governance budgets, guard rails, and a Codex-first workflow configuration.

The `run.sh` script handles config templating (absolute paths for `data_dir` and `workflow.workspace_dir`) and supports both CLI and server modes.

Set `DARTCLAW_POSTGRES_URL` to a dedicated, empty PostgreSQL 14+ database before serving or running a workflow. This profile
keeps its data across commands, so it does not create a disposable database.

The first server start creates the installation in `.agent_temp/testing/workflows-profile/` (the working directory) and
copies the tracked `data/` seed into it. `DARTCLAW_WORKFLOWS_DATA_DIR` selects another directory, which must be new or
already installed when the server starts. The installation and its database belong together: replace both to start over.
Until then, `run.sh` commands other than the server use the seed.

## Built-In Workflow Source

This profile reads the one built-in workflow, `implement-plan`, in place from this checkout
(`packages/dartclaw_workflow/lib/src/workflow/definitions/`). An edit there applies on the next read, and no copy is
written to the profile's data directory.

`code-review` and `propose-improvements` are starting points in `plugin/workflows/`, which the profile does not load.
After the first installation, copy one into the working directory and restart the server:

```bash
custom="${DARTCLAW_WORKFLOWS_DATA_DIR:-.agent_temp/testing/workflows-profile}/workflows/custom"
mkdir -p "$custom"
cp plugin/workflows/code-review.yaml "$custom/"
```

Do not copy into the fixture
repository: `fixture.sh check` fails on the extra file and `fixture.sh reset` deletes it. The copy does not follow later
edits to `plugin/workflows/`, so delete it when done.

If you need profile-specific workflow behavior, add a separate profile with intentional checked-in overrides instead of editing the generic fixture snapshot.

## Fixture Preflight

The `workflow-test-todo-app` repository lives under `projects/` in the working directory. The server clones it when it is missing. To clone it yourself, start the server once first, because an installation needs an empty directory:

```bash
git clone https://github.com/DartClaw/workflow-test-todo-app.git \
  .agent_temp/testing/workflows-profile/projects/workflow-test-todo-app
```

Reset it before every smoke or publish run:

```bash
bash dev/testing/profiles/workflows/fixture.sh reset
```

That command removes known smoke-generated artifacts, verifies the boundary instructions committed in the fixture repo's own `AGENTS.md` / `CLAUDE.md`, and fails if any fixture drift remains. Treat unexpected fixture drift as a setup problem, not as workflow evidence.

## Provider Setup

This testing profile is configured to use Codex explicitly:

- `agent.provider: codex` with `agent.model: gpt-5.6-sol`
- `workflow.defaults.*` pinned to Codex models for workflow/planner/executor/reviewer roles
- `providers.codex.approval: never` to avoid Codex approval deadlocks on non-interactive workflow turns
- `providers.codex.sandbox: danger-full-access` so Codex-side sandboxing does not block the workflow profile

Before running the profile, make sure Codex is available and logged in. **The profile uses your existing
subscription login — it seeds no credential store of its own.** With nothing in the instance store, DartClaw
selects no credential and the Codex spawn inherits your `~/.codex`, login and plugins included:

```bash
codex --version
codex login status          # this is the whole prerequisite
export GITHUB_TOKEN="ghp_..."   # only for clone/fetch/push/PR against the fixture repo
```

Do **not** run `dartclaw auth codex` against this profile's data dir. Seeding a dedicated store switches the
provider onto DartClaw's own `CODEX_HOME`, which is a different code path with its own setup — exercising the
credential store is a separate concern from exercising workflows, and mixing them makes a workflow failure
ambiguous between the two. The credential store has its own coverage in `dartclaw_core`
(`test/harness/codex_environment_test.dart`) and its operator documentation in
[`docs/guide/security.md`](../../../../docs/guide/security.md) § Setting Up Subscription Authentication.

An API key is the alternative where no subscription login exists: `export CODEX_API_KEY="sk-..."`. With neither
a login nor a key, the profile still boots and serves, but no turn can run.

`credentials.openai.api_key` in the profile reads `CODEX_API_KEY`.
`credentials.github-main` reads `GITHUB_TOKEN` and is the supported path for clone/fetch/push/PR automation against the workflow-test-todo-app repository.

## CLI Mode

Current CLI behavior is split:

- `workflow list`, `workflow validate`, `workflow run --standalone`, and `workflow runs --standalone` are local CLI execution paths
- `workflow run` without `--standalone`, plus `workflow runs`, `workflow status`, `workflow pause`, `workflow resume`, and `workflow cancel`, are server-backed operations

If you want lifecycle controls and the `/workflows/<run-id>` UI, start the server first and use the connected commands against that live instance.

### Capture mode guidance

When you need `workflow run ... --json` output for a scenario, prefer a dedicated foreground shell plus `tee`:

```bash
workflow_cli run implement-plan ... --json | tee /tmp/workflow-run.jsonl
```

Background redirection from the agent shell is currently non-authoritative. Use it only after you have reproduced it in a normal terminal outside the agent shell.

### CLI helper

Use `run.sh workflow ...` directly. It already renders the temporary runtime config and launches the CLI in source mode:

```bash
workflow_cli() {
  bash dev/testing/profiles/workflows/run.sh workflow "$@"
}
```

### List available workflows

```bash
workflow_cli list
workflow_cli list --json
```

### Validate a workflow definition

```bash
workflow_cli validate path/to/workflow.yaml
```

### Execute a workflow locally

Use `--standalone` when you explicitly want an in-process local run with no server dependency:

```bash
workflow_cli run implement-plan --standalone \
  -v 'FEATURE=<directory of a committed fixture-repo plan>'
```

### Execute A Plan Or One Story (`implement-plan`)

The `implement-plan` workflow implements an existing AndThen plan in the fixture repository, or one story of it. `FEATURE` is the plan's directory, or the spec file of one story; discovery fails the run on anything else. It runs: discover plan state → check-gate probe → per-story foreach pipeline (implement → fast check and its fix loop) → plan review and architecture review in parallel → remediation loop → full check and its fix loop → ship, with deterministic publish handled by `gitStrategy`. All orchestration is declared in the workflow definition; no hidden runtime steps are synthesized.

```bash
# Every open story of the plan
workflow_cli run implement-plan \
  -v 'FEATURE=<directory of a committed fixture-repo plan>'

# One story
workflow_cli run implement-plan \
  -v "FEATURE=<path to a story's spec in a committed fixture-repo plan>"
```

The fixture repository ships no plan. `dev/testing/scenarios/workflow-implement-plan-publish.md` § S2 seeds one per start on a scenario branch; pass that branch as `BRANCH`.

### Review a PR (`code-review`)

Copy the starting point first ([Built-In Workflow Source](#built-in-workflow-source)).

```bash
workflow_cli run code-review \
  -v 'TARGET=Review pull request #42 for workflow trigger surface regressions and missing tests' \
  -v 'PR_NUMBER=42' \
  -p workflow-test-todo-app
```

### With project scoping

Add `-p <project-id>` to run coding steps in a project worktree:

```bash
workflow_cli run implement-plan \
  -v 'FEATURE=...' \
  -p my-project-id
```

### CLI exit codes

| Code | Meaning |
|------|---------|
| 0 | Workflow completed successfully |
| 1 | Workflow failed |
| 2 | Workflow paused for approval or manual recovery, or was cancelled |

Press `Ctrl+C` once to cancel gracefully, twice to force exit.

## Server Mode (Web UI + API)

Start the server for web UI monitoring, approval handling, or API-based triggering:

```bash
bash dev/testing/profiles/workflows/run.sh
```

Opens on port 3333 (override with `--port <N>`). Auth token: `devtoken0` (in `data/gateway_token`).

### Verify

```bash
TOKEN=$(cat dev/testing/profiles/workflows/data/gateway_token)
curl -s -H "Authorization: Bearer $TOKEN" \
  http://localhost:3333/api/workflows/definitions | jq 'length'   # expect 1, plus one per copied definition
```

### Connected CLI against the running server

With the server running, these commands use the live instance state:

```bash
workflow_cli run implement-plan \
  -v 'FEATURE=<directory of a committed fixture-repo plan>'

workflow_cli runs
workflow_cli runs --definition implement-plan
workflow_cli status <run-id>
workflow_cli pause <run-id>
workflow_cli resume <run-id>
workflow_cli cancel <run-id>
```

### Web UI

Open http://localhost:3333 — the **Runs** page (`/runs`) lists workflow runs with status filters; the **Workflows** page holds the definitions and their launch forms. A run's page has:
- Run detail with step pipeline, shared context viewer, and approval controls when a workflow definition uses approval steps
- Per-step expansion with conversation transcripts and artifacts

### API trigger

```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  http://localhost:3333/api/workflows/run \
  -d '{"definition": "implement-plan", "variables": {"FEATURE": "..."}}' | jq
```

### Workflow controls

```bash
# Pause / Resume / Cancel
curl -sX POST -H "Authorization: Bearer $TOKEN" http://localhost:3333/api/workflows/runs/<id>/pause
curl -sX POST -H "Authorization: Bearer $TOKEN" http://localhost:3333/api/workflows/runs/<id>/resume
curl -sX POST -H "Authorization: Bearer $TOKEN" http://localhost:3333/api/workflows/runs/<id>/cancel
```

## Scenario Coverage

One live scenario covers the built-in, which publishes through `ship`. It drives real runs to a clean `completed` state on tiny seeded plans, then closes the published PRs as cleanup. Its job is the operator-facing surface — the Web UI and the connected CLI → server → SSE path — not the engine mechanics:

- `dev/testing/scenarios/workflow-implement-plan-publish.md` — runs `implement-plan` end to end on a plan directory (`MAX_PARALLEL=2`, two thin stories so the parallel per-story path executes) and on a story's spec, verifies the workflows list, the run detail page, live progress and a clean completion state, then closes the published PRs

Engine mechanics — per-task/per-story worktree creation, branch push, GitHub PR creation and PR diff contents — are **not** re-asserted here. They are owned by the automated integration test `packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart` (its plan-start and story-start cases), which runs the same workflow against this same repository with a real harness, distinct per-story worktrees, real `gh pr create`, and automatic PR cleanup. Run it with `dart test --run-skipped -t integration`.

Cancellation and operator-interruption coverage should live in explicit, named cancellation scenarios rather than in the live completion scenario.

The seeded plans are deliberately tiny known-defect fixes, so the workflow output stays narrow and repeatable.

The workflow testing profile sets `tasks.completion_action: accept` so workflow-owned tasks do not stall in manual review during unattended scenario runs.
It also sets `projects.workflow-test-todo-app.credentials: github-main`, so publish scenarios need a GitHub token in config: the server reaches GitHub over the REST API with a bearer token (`pr_creator.dart`) and never shells out to `gh`, so a `gh` keyring session is invisible to it. `run.sh` resolves the token for you — `GITHUB_TOKEN` from the environment, else the fixture-local askpass file, else `gh auth token` — mirroring what `workflow_e2e_integration_test.dart` already does, so an operator who is logged in with `gh` needs no manual export.

## Available Workflows

`implement-plan` is built in; the other two need the copy step above.

| Workflow | Use case | Required variables | Optional variables |
|----------|----------|--------------------|--------------------|
| `implement-plan` | An existing plan, or one story of it | `FEATURE` | `PROJECT`, `BRANCH`, `MAX_PARALLEL` |
| `code-review` | PR or branch review | `TARGET` | `BRANCH`, `PR_NUMBER`, `BASE_BRANCH`, `PROJECT` |
| `propose-improvements` | One pull request for recurring review findings (server only) | `PROJECT` | `SINCE`, `UNTIL` |

## Configuration

- **Token budget**: 5M daily tokens
- **Loop detection**: Enabled
- **Guards**: Enabled
- **Workflow workspace**: `data/workflow-workspace/` — fixture-specific agent instructions injected into workflow steps
- **Turn timeout**: inherits `governance.turn_limits.turn_timeout` (1800s). It is a
  whole-turn wall-clock deadline, not an idle timer — streamed output does not
  refresh it. Long turns on the pinned reasoning models do not fit the old 600s
  default; they died mid-run as
  `Codex turn exceeded 0:10:00.000000`. Progress silence is enforced separately by
  `governance.turn_limits.stall_timeout` (5m, cancels).

## Directory Structure

```
data/
  dartclaw.yaml           # Config template (paths templated at runtime by run.sh)
  gateway_token           # Auth token (server mode only)
  workflow-workspace/     # Behavior files injected into workflow step execution
    AGENTS.md             # Fixture-specific instructions for workflow agents
    TOOLS.md              # Tool/command reference
  workspace/              # Behavior files for interactive chat sessions
```
