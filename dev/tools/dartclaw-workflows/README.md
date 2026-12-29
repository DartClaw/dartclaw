# DartClaw Maintainer Workflows

`run.sh` runs DartClaw's own workflows on this checkout, with a DartClaw built from it and without a server.

## Run

From the repository root:

```bash
# Implement every open story of a plan, or one story whose dependencies are done
bash dev/tools/dartclaw-workflows/run.sh implement-plan dev/specs/<version>
bash dev/tools/dartclaw-workflows/run.sh implement-plan dev/specs/<version>/s01-<slug>.md

# The same, reviewed by Codex and Claude Code in parallel
bash dev/tools/dartclaw-workflows/run.sh implement-plan-multi-agent dev/specs/<version>

# Review and fix changes that already exist; say what to review and against what
bash dev/tools/dartclaw-workflows/run.sh multi-agent-review 'the changes on this branch versus main'
```

| Workflow | What it does |
|----------|--------------|
| `implement-plan` | The built-in. Implements the stories, reviews code and architecture, fixes the findings and runs the full project check ([details](../../../docs/guide/workflows.md#project-check-gates)). |
| `implement-plan-multi-agent` | `implement-plan` with two code reviews, Codex and Claude Code. Codex fixes and Claude Code re-reviews. |
| `multi-agent-review` | Only the review, fix and full-check part, on changes that already exist. Always runs on the current branch. |

Options of `workflow run`, such as `--json`, go after the target. Every other `workflow` command works too:

```bash
bash dev/tools/dartclaw-workflows/run.sh workflow list
bash dev/tools/dartclaw-workflows/run.sh workflow runs --standalone
bash dev/tools/dartclaw-workflows/run.sh workflow status <run-id> --standalone
bash dev/tools/dartclaw-workflows/run.sh workflow resume <run-id> --standalone
```

## Where the work ends up

| | Default | `--worktree` (`implement-plan*` only) |
|---|---|---|
| Works in | this checkout, on the current branch, one story at a time | worktrees under `.dartclaw/worktrees/`, stories in parallel |
| Starts from | the files as they are | the last commit, so commit the plan first |
| A plan ends with | the work on your branch, nothing pushed; close the plan with `andthen:ship` | the branch pushed to `origin`, no pull request |
| One story ends with | the work on your branch, nothing pushed | your branch moved forward to the result, nothing pushed |

- **Default:** commit or unstage your own changes first. The run edits the live checkout, and `implement-plan` commits uncommitted plan files together with whatever is staged.
- **`--worktree`:** `-v MAX_PARALLEL=<n>` sets how many stories run at once (default 2). `-v PUBLISH=true` or `-v PUBLISH=false` overrides [whether the run pushes](../../../docs/guide/workflows.md#publish-choice-and-local-ending).

## Safety

`.dartclaw/dartclaw.yaml` is for maintainers only. Codex runs with `danger-full-access` and no approval gate, and results are accepted automatically, so a runaway workflow can change any file on the machine. For anything else use a [testing profile](../../testing/README.md).

## Set up

Log in to `codex` and `claude`, and install the [`andthen` plugin](../../../docs/guide/andthen-skills.md) in both. Then install the `dartclaw` plugin from this checkout:

```bash
claude plugin marketplace add "$PWD" && claude plugin install dartclaw@dartclaw
codex plugin marketplace add "$PWD" && codex plugin add dartclaw@dartclaw
```

Claude Code runs the plugin from this checkout, so an edit under `plugin/skills/` needs no reinstall there. Codex caches it by version, so reinstall it after an edit:

```bash
codex plugin remove dartclaw@dartclaw && codex plugin marketplace remove dartclaw && codex plugin marketplace add "$PWD" && codex plugin add dartclaw@dartclaw
```

## Change a workflow

- **Steps:** `.dartclaw/workflows/custom/` holds `implement-plan-multi-agent.yaml` and `multi-agent-review.yaml`. The first is a copy of the built-in, `packages/dartclaw_workflow/lib/src/workflow/definitions/implement-plan.yaml`: carry a change to the built-in over by hand.
- **Models:** `workflow.defaults` in `.dartclaw/dartclaw.yaml`. The two custom workflows set the models of their Codex and Claude Code reviews in their own files.
- **Project checks:** `.dartclaw/checks/fast` and `.dartclaw/checks/full`.

## How it builds

`run.sh` builds DartClaw when its sources have changed, uncommitted edits included, and keeps each build under `.agent_temp/dartclaw-workflows/` for 14 days after its last use. A run keeps its own build, so it can safely edit DartClaw's source.

To use an installed DartClaw, or live source without a build, run this from the repository root; both find `.dartclaw/dartclaw.yaml` themselves:

```bash
dartclaw workflow run --standalone --inline implement-plan -v FEATURE=dev/specs/<version>
dart run dartclaw_cli:dartclaw workflow run --standalone --inline implement-plan -v FEATURE=dev/specs/<version>
```
