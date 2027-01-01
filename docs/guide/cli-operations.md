# CLI Operations

The full `dartclaw` CLI has two execution modes for workflow operations. The separate `dartclaw-workflow` binary
always runs standalone, with workflow verbs at the root. It omits `serve`, the nested `workflow` group, and the
server-status command; its `status` command inspects workflow runs. It has no API client, `--server`, or `--token`
option. Existing `--standalone` flags are accepted and ignored.

Examples in this page use `dartclaw` as the command name. If you are running from a source checkout, use `build/bin/dartclaw` after `bash dev/tools/build.sh`, or replace `dartclaw` with `dart run dartclaw_cli:dartclaw`.

- `connected mode` is the default. Commands talk to a running DartClaw server over the loopback API.
- `standalone mode` is explicit. Commands run local logic in-process without using the server API.

## Operator Recovery

Run the full CLI with the intended `--config`. Protect the console and any redirected output. Use the serving administrator
credential for connected inspection. If ownership is unverified, the process is alive but ordinary requests must wait.
Inspect the daily token estimate, index state, retrieval coverage, pending imports and outstanding IDs separately.
Incomplete metering can understate actual use. The live administrator’s retrieval status covers readable workspaces and
conversations, plus the vectors for both and for shared evidence in hybrid mode. It reports `incomplete` for a stale
index or missing vectors and `unavailable` when a workspace or projection failed at startup or a required check fails.
Offline, lexical status covers the owner's memory index only and hybrid status is `unavailable`. Individual counts in search inspection cover your own principal. A pending import may await proof
of a write or completion of archiving.

```bash
dartclaw status
dartclaw status --operation 'schedule:<id>'
dartclaw status --offline
dartclaw status --offline --operation 'schedule:<id>'
dartclaw status --offline --restore
```

Connected inspection sends the ID in an authenticated request body. `no_match` means that owner found no record.
For unavailable details check storage readiness and administrator access. Use `--offline` to read the verified local
installation without a server request. For a replacement, follow the [recovery inventory](postgresql.md#back-up-and-restore)
first. Check subsequent revocations, one-shot triggers and remote effects independently.

For a known metered attempt, query `status --operation 'usage:<id>'`. A missing reading is a budget gap.
It provides no dispatch evidence. A turn reservation alone has no conflict. Inspect the matching provider
operation for a dispatch boundary, even when a new turn is eligible.

### Record a disposition

Stop all writers. Use the original runtime role and protected instance files on the local machine. Save the JSON
from the selected operation as `expected` in a private file. Copy the full view, including the target fingerprint,
phase and revision. Compare receiver evidence with the protected target and attempt before certifying it.
Supply a regular file readable only by the operator (mode 0600). Keep the ID and evidence out of URLs, shell history,
tickets and logs. Replace the empty object below with the saved view.

```json
{"expected": {}, "action": "confirm", "receipt": "receiver-confirmation-reference"}
```

```bash
dartclaw resolve --input /protected/disposition.json
dartclaw status --offline --operation 'schedule:<id>'
```

| Owner | Disposition and proof |
|---|---|
| `schedule` | `hold` quarantines the selected queued phase. `confirm` records a matching execution or delivery receipt. Settling execution without its result authorizes no delivery. |
| `workflow` | `hold` quarantines a ready slot. `confirm` requires the receiver receipt and the executor’s JSON `result` object. Use `{}` only for terminal cleanup or a skipped commit. |
| `task` | Verify each step separately. Supply the original worker outcome, matching Git revision or pull request URL. Disk conflicts require the owner's file checks. |
| `channel`, `provider` | Confirm a native message or a provider action with its own receiver evidence. Neither receipt certifies the other. |
| `review`, `attachment`, `import` | Use `verify` to check the original file, removal, journal witness or destination through the owner. Missing or conflicting proof keeps the hold. |

For workflow confirmation use the output recorded by the receiver. A publish result requires `status`, `branch`,
`remote`, `prUrl`, and string lists for `heldPaths` and `warnings`. Include `heldCandidate` when `status` is `held`.
For a local landing (`land`), supply only `{"keptReason": null}` if the base contains the work. If the work
stayed on the integration branch, supply the recorded nonempty reason as `keptReason`.
For a shell step include `success` and the complete `outputs`. Prefix the step's own record with its ID:
`<step>.status`, `<step>.exitCode`, `<step>.tokenCount` and, on success, `<step>.workdir`. Add each output the step
declares under its bare name. `resolve` refuses a successful result that lacks one. A failure includes its error in
both the result and `<step>.error`.
If recovery or resume flags an unreadable prior confirmation, inspect the operation again and confirm the corrected
output with the original receipt. The receiver stays fenced during repair.

For a lost verification reply, resubmit the original protected input. Review and attachment records retain the
verified outcome while the target still matches. If the conversation of a pending review was deleted, the first reply
reports the outcome and no record remains for a repeat. Imports accept the same disposition until the claim advances
again or is archived.

For a proven absence use `{"expected": {}, "action": "no-effect", "excludedLateCompletion": true}` only when
the prior action did not occur **and** the receiver excludes late completion. Workflows also require a receipt of
the exclusion. A timeout, empty target or missing dispatch reply alone is inconclusive. Keep conflicts held.
`resolve` never sends. After negative proof, select the newly inspected resumable schedule with `"action":"resume"`
to make the original eligible for its scheduler. For other owners use the original authorized retry or resume path.

After rotating a PostgreSQL login, refresh the configured reference and repeat `status --offline`. Keep the old login
retired. A refusal leaves the input in the protected directory for inspection. Check exit status before accepting any
output. `no_match` is a completed lookup. Unavailable details mean the authority could not answer.

Inspect the same ID after a lost connection. Check the disposition, revision and receipt fingerprint against
independent evidence. For an exact comparison compute SHA-256 over compact UTF-8 JSON
`[owner,id,receipt]` using the captured coordinates and the original protected receipt. Submit the original evidence again only if it matches the receiver’s record. The owner returns the existing outcome.
Keep conflicting evidence for investigation. Never submit a guessed result or use a new ID to bypass the hold.

## Connected Mode

Connected mode is the default for `workflow run`, `workflow status`, `workflow runs`, `workflow pause`, `workflow resume`, and `workflow cancel`.

How it works:

- The CLI resolves the server address from `--server`, then the configured port, then `localhost:3333`.
- It authenticates with `gateway.token` or the persisted `gateway_token` file.
- It uses the HTTP API for command execution and SSE for workflow progress streaming.

Connected mode is the right choice when you are already running `dartclaw serve` and want the CLI to match the server’s workflow, project, task, and session state.

## Standalone Mode

Standalone mode is available for workflow execution, lifecycle control, status inspection, and run listing:

```bash
dartclaw workflow run implement-plan --standalone --force --var FEATURE=dev/specs/checkout
dartclaw workflow run implement-plan --standalone --json --var FEATURE=dev/specs/checkout
dartclaw workflow resume <run-id> --standalone
dartclaw workflow cancel <run-id> --standalone --feedback "wrong approach"
dartclaw workflow status <run-id> --standalone
dartclaw workflow runs --standalone
```

`implement-plan` takes the directory of a plan `andthen:plan` wrote, or the spec file of one story in it, such as
`dev/specs/checkout/s02-payment.md`. See [`implement-plan`](workflows.md#implement-plan--run-a-plan-or-one-story).

Use standalone mode when:

- no server is running
- you want a one-off local workflow execution
- you want workflow state in local files without a database

`workflow run --standalone` performs a safety check. If the server is already running on the resolved loopback port, the CLI aborts unless you add `--force`.

### Standalone lifecycle control

`resume`, `cancel`, `pause`, and `retry` also accept `--standalone`, using `<data_dir>/standalone/execution.json` without a database or server. When a run pauses at an `approval` step (exit `2`), `dartclaw workflow resume <run-id> --standalone` records the approval and drives the run to its next settle point (completed / failed / next pause), rendering the same step-progress output as the original run. `cancel --standalone` records the optional `--feedback` as an approval rejection and transitions the run to `cancelled`.

These commands reuse `workflow run --standalone`'s safety guard: they abort against a reachable server unless `--force` is added. The engine's state-transition guards apply: retrying a non-`failed` run, or resuming a finished one, prints a reason and exits non-zero. Commands execute only the requested run, so a new command never recovers another process's active run. To continue a `running` run left by an abruptly killed process, use `resume <run-id> --standalone`. [`workflow status --standalone --json`](cli-reference.md#workflow-status) shows whether a run still has an active owner.

### Settle-time digest and step outcomes

A standalone run is legible at the console. When a step fails or holds, the live progress line carries its reason inline — `failed — <reason>` for a hard failure, `blocked (recoverable): <reason>` for a recoverable hold — so you never have to open `context.json` to learn why a step stopped. In `--json` mode the `workflow_step_completed` and `map_iteration_completed` payloads carry additive `outcome` and `reason` fields alongside the existing keys.

When a run settles (completed / paused / awaiting-approval / failed / cancelled), a per-story digest prints: one row per step with its final status, reason, tokens and duration, followed by the branch that holds the run's work and why it stayed local (`Branch:` and `Kept local:`, each when recorded), then the concrete next-action commands for this run id (`resume` / `cancel` / `retry --standalone`). In `--json` mode the same digest is emitted as a single structured `workflow_run_digest` object — a per-story array, the optional `publishBranch` and `publishLocalReason`, and `nextActions` — parseable without scraping human text.

**Blocked vs failed.** A `foreach` story that emits `needsInput` (for example, "Docker Desktop must be started…") is recorded as **blocked** — a recoverable, retryable hold — distinct from a hard **failed**. When a still-open story depends on a blocked or failed story, the run pauses for a human (exit `2`) and the pause message names both the blocker and the blocked-on dependent. When nothing still-open depends on it, independent stories continue; a blocked item is then reported in the settle-time digest rather than pausing the whole run, and a failed one fails the run once they settle, unless the `foreach` sets `onFailure: continue`.

### Inline runs (`--inline`)

`workflow run --inline <name>` runs any existing definition on the **current branch** — no workflow-owned integration branch, no worktree, no merge-back. It overrides the definition's git strategy at run time (`integrationBranch: false` + `worktree: inline`), so you don't need a separate `*-inline` copy of a workflow just to flip the git behavior.

```bash
# Standalone: run on the checked-out branch, work lands directly there
dartclaw workflow run implement-plan --standalone --inline --var FEATURE=dev/specs/checkout

# Connected: the CLI sends inline:true; the server applies the same override
dartclaw workflow run implement-plan --inline --var FEATURE=dev/specs/checkout
```

- `--inline` applies identically in standalone and connected mode (one shared seam in `WorkflowService.start`).
- Multi-story workflows (`implement-plan --inline` on a plan directory) run stories **sequentially** in the shared checkout — concurrency is clamped to 1 automatically, so you never have to pin a parallelism variable by hand.
- A workflow that publishes ends an inline run locally: nothing is pushed, and `publish.local_reason` in the run context says so. On a project with a `remote`, where DartClaw works in its own clone, the start is refused ([Publish choice and local ending](workflows.md#publish-choice-and-local-ending)).
- `--inline` is **orthogonal** to `--allow-dirty-localpath`: it only changes git strategy and does not relax the dirty-tree guard. Inline mutates the live checkout by design, so the guard still refuses a tree that is already dirty unless you also pass `--allow-dirty-localpath`.
- In connected mode the run mutates the **server's** project checkout on its current branch — be deliberate about where the server is pointed.

## Headless CI Usage

`workflow run` is already blocking and headless-friendly:

- exit `0` = completed
- exit `1` = failed
- exit `2` = paused or cancelled

Use `--json` when you want machine-readable progress. Connected mode streams server-backed SSE events; standalone mode emits the same high-value lifecycle events directly from the local executor.

The recipes below run `code-review`, a [starting point](workflows.md#starting-points) and not a built-in. Commit a copy
as `workflows/code-review.yaml` in the repository under test, and register the CI checkout as the project the recipes
name:

```yaml
projects:
  my-project-id:
    localPath: ..   # the repository, relative to .dartclaw/dartclaw.yaml
```

Use `localPath`, not `remote`: DartClaw reads definitions at startup, before a fresh runner has cloned a `remote`
project. Check out a branch, because a run without `BRANCH` refuses a `localPath` project on a detached `HEAD`.

### Standalone one-shot run

Use this when your CI job only needs a single local run and does not need a long-lived server:

```bash
dartclaw workflow run code-review \
  --standalone \
  --json \
  --var TARGET="Review pull request #42 for regressions and missing tests" \
  --var PR_NUMBER=42 \
  --var PROJECT=my-project-id
```

### Workflow-only binary

The same one-shot run uses flat commands with the workflow-only installation:

```bash
dartclaw-workflow run code-review \
  --json \
  --var TARGET="Review pull request #42 for regressions and missing tests" \
  --var PR_NUMBER=42 \
  --var PROJECT=my-project-id

dartclaw-workflow resume <run-id>
dartclaw-workflow cancel <run-id> --feedback "wrong approach"
dartclaw-workflow status <run-id>
```

`--force` keeps the live-server safety override. The safety probe still aborts against a reachable server, including
an authenticated health endpoint. `init` always takes the workflow setup track and never offers to launch a server.

### Connected mode in automation

Use this when the pipeline needs server-backed lifecycle control (`pause`, `resume`, `cancel`) or when multiple commands should share the same live runtime state:

```bash
dartclaw serve >dartclaw.log 2>&1 &
dartclaw workflow run code-review --json \
  --var TARGET="Review pull request #42 for regressions and missing tests" \
  --var PR_NUMBER=42 \
  --var PROJECT=my-project-id
```

### Pause conditions

Standalone mode auto-accepts normal step review gates, but explicit workflow `approval` steps still pause the run and return exit code `2`. Runs can also pause for runtime-managed recovery paths such as `promotion-conflict` or deterministic publish recovery, and cancelled runs also return exit code `2`. For CI:

- avoid `approval` steps in non-interactive workflows
- clear the gate server-less with `dartclaw workflow resume <run-id> --standalone` / `dartclaw workflow cancel <run-id> --standalone`
- or run the server and use connected `workflow resume` / `workflow cancel`

### GitHub Actions example

Configure the provider and sandbox before using Codex in CI:

```yaml
agent:
  provider: codex

providers:
  codex:
    executable: codex
    sandbox: workspace-write
```

```yaml
- uses: actions/checkout@v4
  with:
    ref: ${{ github.head_ref }}
    fetch-depth: 0   # the review diffs against the base branch
- name: Run DartClaw workflow
  env:
    ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
    CODEX_API_KEY: ${{ secrets.CODEX_API_KEY }}
  run: |
    dartclaw workflow run code-review \
      --standalone \
      --json \
      --var TARGET="Review pull request #${{ github.event.pull_request.number }} for regressions and missing tests" \
      --var PR_NUMBER="${{ github.event.pull_request.number }}" \
      --var PROJECT="${{ vars.DARTCLAW_PROJECT_ID }}"
```

When using Codex in CI, prefer `CODEX_API_KEY` and set the least-permissive sandbox that still fits the workflow.
Restrictive Codex sandbox behavior on native Windows is not qualified by the 0.21 smoke profile; do not treat the
example as cross-platform sandbox parity.

## Authentication

Connected commands resolve auth in this order:

1. the `--token` global flag, when provided
2. no auth header when `gateway.auth_mode: none`
3. `gateway.token` from config
4. persisted `gateway_token` in the data directory

The CLI never prints the raw gateway token in user-facing error output.

## Global Flags

Two global flags matter for operational usage:

```bash
dartclaw --config /path/to/dartclaw.yaml status
dartclaw --server localhost:4000 workflow runs
```

- `--config` overrides config discovery.
- `--server` overrides the connected loopback server address for API-backed commands.

Per-command `--json` remains local to individual command surfaces.

## Decision Guide

| Situation | Recommended mode |
|---|---|
| Server already running and you want live runtime state | Connected |
| You need workflow SSE progress and lifecycle control | Connected |
| You want task/config/project/session/trace/job operations | Connected |
| No server is running and you want a local workflow run | Standalone |
| You need direct local workflow DB inspection | Standalone |

## Common Flows

After a connected pause succeeds, you can edit the inline checkout or shared worktree and send a new resume request.
If pause fails with an unconfirmed stop, the message names the affected tasks. Resume requires confirmation that
they stopped. If the running server later confirms container removal, send a new resume request.

```bash
# Run a workflow against the live server
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout

# Inspect and control active workflow runs
dartclaw workflow runs
dartclaw workflow pause <run-id>
dartclaw workflow resume <run-id>
dartclaw workflow cancel <run-id> --feedback "Needs rework"

# Use the CLI as a headless operations surface for a running instance
dartclaw tasks list
dartclaw projects list
dartclaw config show
dartclaw sessions list
```
