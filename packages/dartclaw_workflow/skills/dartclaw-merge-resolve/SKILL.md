---
name: dartclaw-merge-resolve
description: Resolve a story-branch merge conflict against the integration branch via mechanical merge + LLM-driven semantic resolution + verification, committing all-or-nothing.
argument-hint: ""
disable-model-invocation: true
---

# DartClaw Merge Resolve

LLM-driven merge conflict resolution for DartClaw story-branch worktrees. Runs exclusively via the bang (`!`) operator — no Dart-side git logic.

> **DC-NATIVE SKILL — SCOPE NOTE** (ADR-025): This skill implements DartClaw-internal plumbing (agent-resolved merge). It is workflow-internal: the host invokes it by slash command, it is hidden from the interactive menu and never model-invoked (`disable-model-invocation: true`; `user-invocable: false` would make Claude Code refuse the slash form). Bang-operator (`!command`) semantics are identical on Claude Code and Codex.

## INPUTS — Environment Variables

The following env vars are injected by the host on process spawn. `$VAR` expands at runtime against the process environment via the bang operator.

### Required

- `MERGE_RESOLVE_INTEGRATION_BRANCH` — full branch name to merge into the story branch (e.g. `feat/0.16.4`)
- `MERGE_RESOLVE_STORY_BRANCH` — current story branch name (used in log/commit messages)
- `MERGE_RESOLVE_TOKEN_CEILING` — per-attempt token budget (informational; harness enforces the ceiling)

## FAIL-FAST: Required Env Vars

Before doing anything else, check that the three required env vars are set:

```
!sh -c 'test -n "$MERGE_RESOLVE_INTEGRATION_BRANCH" && echo ENV_OK || echo ENV_MISSING_INTEGRATION_BRANCH'
!sh -c 'test -n "$MERGE_RESOLVE_STORY_BRANCH" && echo ENV_OK || echo ENV_MISSING_STORY_BRANCH'
!sh -c 'test -n "$MERGE_RESOLVE_TOKEN_CEILING" && echo ENV_OK || echo ENV_MISSING_TOKEN_CEILING'
```

If any required var is unset (output contains `ENV_MISSING_*`), terminate immediately with:
- `merge_resolve.outcome`: `"failed"`
- `merge_resolve.error_message`: `"MERGE_RESOLVE_INTEGRATION_BRANCH unset"` (or the appropriate var name)
- `merge_resolve.resolution_summary`: `""`
- **Do not proceed** to any git operations.

## STEP 1 — Detect Conflict State

Run both commands to understand the current state:

```
!git status --porcelain
!git diff --name-only --diff-filter=U
```

The paths `!git diff --name-only --diff-filter=U` returns are the files to resolve in STEP 3. They are not an output: the workflow host records the conflicted set from its own promotion attempt.

## STEP 2 — Mechanical Merge

Attempt a mechanical merge of the integration branch:

```
!sh -c 'git merge "$MERGE_RESOLVE_INTEGRATION_BRANCH" --no-edit && echo MERGE_OK || echo MERGE_FAIL'
```

- If output is `MERGE_OK`: no conflict markers were produced — proceed directly to **STEP 4** (verification).
- If output is `MERGE_FAIL`: conflict markers were produced — proceed to **STEP 3** (semantic resolution).

**Note**: `!git merge "$MERGE_RESOLVE_INTEGRATION_BRANCH" --no-edit` is the canonical merge invocation. Do NOT use `git merge --abort`, `git reset --hard`, or `git clean -fd` — cleanup is plumbing's responsibility.

## STEP 3 — LLM-Driven Semantic Resolution

For each file listed by `!git diff --name-only --diff-filter=U`:

1. Read the file content to locate all conflict markers (`<<<<<<<`, `=======`, `>>>>>>>`).
2. For each conflict region, reason about which side's changes should be preserved, merged, or synthesized. Treat integration-side edits as already-accepted sibling work. Never discard integration-side edits merely to favor the story branch. Combine independent additions, such as distinct list entries. Supersede integration-side work only with concrete project evidence; if the semantics remain ambiguous, fail without committing. Record the rationale for `merge_resolve.resolution_summary`.
3. Rewrite the file with all conflict markers (`<<<<<<<`, `=======`, `>>>>>>>`) removed and the resolved content in place.
4. After editing all files, run: `!git diff --name-only --diff-filter=U` — if any paths remain, repeat for those files.

Accumulate reasoning notes throughout; these become `merge_resolve.resolution_summary`.

## STEP 4 — Verification

Run the project's applicable verification commands — formatting, static analysis / linting, type checks, tests — using whatever invocations the project documents (CLAUDE.md, AGENTS.md, contributor docs, `pyproject.toml`/`pubspec.yaml`/`package.json` scripts, etc.). All applicable checks must pass; pre-existing failures unrelated to this merge must be explicitly recorded in `merge_resolve.resolution_summary`. If the project documents no verification commands, fall back to markers + `git diff --check` only.

## STEP 5 — Internal Remediation Loop

When any verification check fails:

1. Identify the offending file(s) from the failure output.
2. Edit the file(s) to fix the issue (reformatting, resolving analysis errors, fixing test failures).
3. Re-run the **entire** verification step (STEP 4).
4. Repeat until all checks pass or the token budget (`MERGE_RESOLVE_TOKEN_CEILING`) is exhausted.

**Token ceiling exhaustion**: If you detect that you are approaching the token ceiling and verification is still failing, terminate with:
- `merge_resolve.outcome`: `"failed"`
- `merge_resolve.error_message`: `"token_ceiling exceeded at <stage>"` where `<stage>` is one of `format`, `analyze`, `test`, or `marker-resolution` (whichever was active when the budget ran out)
- `merge_resolve.resolution_summary`: whatever partial reasoning was produced
- **Skip the commit step entirely — do not proceed to STEP 6.**

## STEP 6 — All-or-Nothing Commit

**Only reach this step after the entire verification chain (STEP 4) has passed; the only failures allowed are pre-existing ones recorded in `merge_resolve.resolution_summary` as STEP 4 requires.**

Run exactly one commit:

```
!git add -A
!git commit -m "merge: resolve conflicts from $MERGE_RESOLVE_INTEGRATION_BRANCH into $MERGE_RESOLVE_STORY_BRANCH"
```

After a successful commit, emit the final output (STEP 7) with `outcome: "resolved"`.

**Absolute prohibition**: On any failure or cancellation path, do NOT invoke `git merge --abort`, `git reset` (any form), or `git clean` (any form) via the bang operator. These operations are plumbing's responsibility. The skill must never run them.

## STEP 7 — Emit Structured Output

Emit all three output fields on **every** terminal path. If a previous attempt failed, correct the named
failure before returning; only name a path for a file that already exists on disk.

`merge_resolve.outcome` is a closed enum: exactly `resolved`, `failed`, or `cancelled`. Any other value,
or an omitted field, fails the attempt with the key named — it is never interpreted as a failed resolution.

`merge_resolve.error_message` is a string or JSON `null` — never the four-character string `"null"`.

### Success path (`outcome: "resolved"`)

```
merge_resolve.outcome: resolved
merge_resolve.resolution_summary: <non-empty prose: what was resolved and why>
merge_resolve.error_message: null
```

### Failure path (`outcome: "failed"`)

```
merge_resolve.outcome: failed
merge_resolve.resolution_summary: <whatever partial reasoning was produced; "" only if none>
merge_resolve.error_message: <non-empty: e.g. "token_ceiling exceeded at format", "MERGE_RESOLVE_INTEGRATION_BRANCH unset">
```

### Cancellation path (`outcome: "cancelled"`)

```
merge_resolve.outcome: cancelled
merge_resolve.resolution_summary: <partial reasoning; "" only if none>
merge_resolve.error_message: cancelled by harness
```

Also end the final assistant message with one semantic step-outcome marker so
the workflow executor does not need to infer from task lifecycle:

```
<step-outcome>{"outcome":"succeeded","reason":"merge resolved and committed"}</step-outcome>
```

Use `succeeded` for the success path and `failed` for failure or cancellation
paths; keep the reason short and consistent with `merge_resolve.error_message`
when one is present.

## OPERATIONAL NOTES

- **Bang-operator semantics**: `$VAR` expands at runtime against the spawned-process environment on both Claude Code and Codex. Do not template-substitute env-var values at manifest time.
- **Exit codes**: exit codes from `!command` are not directly readable in skill prompts. All branching uses output-encoded status (`&& echo OK || echo FAIL` pattern), never bare `if !cmd; then`.
- **Cross-harness**: this prompt uses only bang operator + `$VAR` expansion + structured-output declaration — constructs supported identically on Claude Code and Codex.
- **Per-attempt latency**: aim for decisive action; p95 < 2 minutes; hard cap via `MERGE_RESOLVE_TOKEN_CEILING`.
