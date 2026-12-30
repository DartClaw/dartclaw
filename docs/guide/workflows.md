# Writing Custom Workflows

DartClaw workflows are multi-step agent pipelines defined in YAML. Each step runs one or more agent turns, optionally passes structured data to the next step, and can be gated on human review or conditional expressions.

Every workflow step runs as an `AgentExecution`, DartClaw's shared runtime record for provider, model, session, workspace, and token-budget state. The task and workflow surfaces look the same to operators.

This guide walks through a progressive refinement process – from a single rough step to a production-ready pipeline. The built-in `implement-plan` and the [starting points](#starting-points) `code-review` and `propose-improvements` are worked examples of the fully matured end state.

## Schema-Aware Editing

The repository publishes `schemas/workflow.schema.json` for schema-aware editors and YAML language servers. Configure
the editor's YAML schema mapping for workflow files to use that repository-relative path. It flags unknown keys, wrong
value types, invalid enum members and fields used on the wrong step type before a run starts. The schema accepts the
same aliases and shorthand forms as the workflow parser. Rules that depend on a whole definition, including unique
IDs, reference resolution and gate expressions, are checked by `dartclaw workflow validate <path>`.

The repository file belongs to the version you have checked out. For the schema of the DartClaw you have installed, run
[`dartclaw workflow schema`](cli-reference.md#workflow-schema) and save its output.

---

## The "Handwave" Philosophy

> "I can handwave a step I don't quite know how to do yet with an AI approximation that mostly works. As I understand the problem space better, it's very easy to drop the AI step for a deterministic one that always works."
> – Sam Schmidt (Shopify Roast)

Start with agent steps for everything. Use them until you understand the problem. Then progressively replace them with deterministic alternatives – gate expressions, structured extraction, pre-workflow scripts that inject file lists or diffs. AI steps are prototypes. The goal is to shrink the "handwave" surface over time.

---

## 7-Step Progressive Refinement

### Step 1: Start Broad

Begin with a single agent step and observe what happens. Don't over-engineer the first version.

```yaml
name: review-code
description: Review code for quality and security issues
variables:
  TARGET:
    required: true
    description: What to review

steps:
  - id: review
    name: Code Review
    prompt: |
      Review {{TARGET}} for code quality, security vulnerabilities,
      and potential improvements. Be specific and actionable.
```

Run it, read the output, and watch where the agent succeeds and where it struggles. The first version won't be perfect – that's expected.

### Step 2: Identify Boundaries

Split at natural phase transitions once you see the agent doing conceptually distinct work in one step.

```yaml
project: '{{PROJECT}}'

steps:
  - id: review
    name: Code Review
    prompt: |
      Review {{TARGET}} for code quality, security, and improvements.
      List your findings with severity (critical/major/minor).
    outputs:
      verdict:
        format: json
        schema: verdict

  - id: remediate
    name: Remediate Findings
    prompt: |
      Fix the issues identified in this review:
      {{context.verdict}}

      Only address identified issues. Run tests after each fix.
    inputs: [verdict]
```

Common split points: research → design → implement → verify, or plan → execute → review.

### Step 3: Add Conditional Gates

Use `entryGate` when a step should skip cleanly on a false condition. Use an explicit `approval` step for human checkpoints.

```yaml
project: '{{PROJECT}}'

  - id: remediate
    name: Remediate Findings
    entryGate: "review.status == accepted"   # skip when review was not accepted
    prompt: |
      Fix the issues identified in this review:
      {{context.verdict}}
    inputs: [verdict]
```

Condition expressions reference previous step IDs (`stepId.key operator value`) or bare context keys. Compound expressions use `&&`:
```yaml
entryGate: "review.status == accepted && review.findings_count <= 3"
```

### Workflow Project Binding

When a workflow targets a repository-backed project, declare it once at the top level:

```yaml
project: '{{PROJECT}}'
```

The executor resolves project binding in this order:

1. Workflow-level `project:` for eligible steps.
2. `null` when the step is intentionally project-agnostic.

In practice:

- Project-discovery and project-mutating steps inherit the workflow project automatically: an agent step with no `allowedTools`, a step whose `allowedTools` include `file_write` or `file_edit`, a map step, and a step declaring a `format: path` output.
- A read-only step (`allowedTools` with neither write tool) stays unbound, even when the workflow declares a project, unless it declares a `format: path` output or an `improvement_proposals` output. A bound read-only step reads the checkout, and a change it makes there fails the step as a read-only violation.
- Per-step `project:` is rejected at parse time; workflow-level `project:` is the only declaration. The same applies to per-step `review:`, which was removed – model human checkpoints with dedicated review or `approval` steps and gate expressions instead.

### Step 4: Add Structure

Declare each context-write key under `outputs:` with `format: json` to enforce structured handoffs between steps. Structure makes downstream steps reliable – instead of parsing free text, they receive validated data.

```yaml
  - id: review
    name: Code Review
    prompt: |
      Review {{TARGET}} for code quality, security, and improvements.
    outputs:
      verdict:
        format: json
        schema: verdict     # built-in preset – adds output format instructions automatically
```

Without `format: json`, the agent produces free text and downstream steps must parse it themselves. With `schema: verdict`, the step automatically receives instructions to produce a JSON object with `pass`, `findings_count`, `findings`, and `summary` fields.

> **Output-key naming:** the key here is `verdict`, not `review_report_path`. They carry different shapes — `verdict` is the structured pass/findings object above, whereas `review_report_path` is reserved for a review-**report path** (the `review_report_path` preset). See [Review Output-Key Convention](#review-output-key-convention) for the full mapping.

### Workflow Context: What `inputs` and `outputs` Actually Do

Every workflow run has one persistent workflow context: a key-value map that survives from step to step.

A step's `inputs:` declaration plays four roles at once:

- **Dependency contract** – the validator requires every key listed under `inputs:` to be produced upstream by some earlier step's `outputs:` (or be a workflow `variables:` entry). A step that reads a key no producer declares fails validation before the run starts.
- **Auto-framing source** – when `auto_frame_context` is enabled (the default), the engine appends each declared input key as `<key>\n{value}\n</key>` after the prompt body, unless the prompt already references the key (via tag, `{{context.key}}`, or `{{key}}`). This guarantees the agent always sees the declared state even when the authored body is pure prose.
- **Skill-only body** – for steps with `skill:` and no `prompt:`, the resolved input values are formatted into a compact markdown summary (`## Pretty Name` per key) that becomes the prompt body. Auto-framing then skips those same keys to avoid double-rendering.
- **Template substitution** – `{{context.key}}` in authored prompts resolves from the same input values, and the post-step extraction turn receives them alongside outputs so structured-output schemas can reference upstream context.

`outputs:` is the symmetric counterpart: the map's keys are the canonical declaration of which keys the current step writes back into workflow context after it finishes, and each entry's value carries the per-output `format`/`schema`/`source`/`description` configuration.

The common pattern is:

```yaml
steps:
  - id: discover-plan-state
    name: Discover Plan State
    skill: dartclaw:discover-andthen-plan
    workflowVariables: [FEATURE]
    # prompt omitted – the skill activation line plus auto-framed variables forms the body.
    outputs:
      plan:
        format: path
      story_specs:
        format: json
        schema: story_specs

  - id: summarize
    name: Summarize Plan
    inputs: [plan, story_specs]
    prompt: Read the plan and summarize the stories still to run.
    outputs:
      plan_summary:
        format: text
```

Important details:

- Repeating a key in a later step's `outputs:` is valid when that step intentionally replaces the canonical value. For example, a remediation loop can output `validation_summary` again so downstream review steps see the refreshed result.
- Workflows may emit step-scoped aliases such as `review-code.findings_count`. Those aliases make gates and downstream references exact when multiple sources need distinct counts. Declare them as keys under `outputs:` with the dotted form (`review-code.findings_count: { format: json, schema: non_negative_integer }`).
- For `format: path`, describe the intended locality in the output description. Artifact-producing steps normally emit workspace-relative paths, and a path a step emits is the path downstream steps get. When a step emits no usable path, the host captures one from that step's artifacts directory instead, selected by the output's own `pathPattern`/`preferPatterns` — the captured value is absolute. This applies uniformly to every `format: path` output, `review_report_path` included; see [Review Output-Key Convention](#review-output-key-convention).

The runtime also writes metadata keys automatically:

- `<stepId>.status`
- `<stepId>.tokenCount`
- step-type-specific bookkeeping under `_loop.*`, `_approval.*`, and `_map.*`

The host reserves `outputs`, `step_outcome`, `_workflow.git.execution_surface_hold`, and
`_workflow.git.approved_candidate` as declared output names. The Git approval records live outside step data.
Ordinary underscore outputs and workflow variables remain available.

Agent steps receive a workflow output contract automatically. A dedicated no-tools structured finalization turn after the main work turn emits a strict execution envelope `{ "outputs": { ... }, "step_outcome": { ... } }`. Declared model-derived keys appear under `outputs`; `step_outcome` is omitted when the step sets `emitsOwnOutcome: true`. The envelope is the only source for declared outputs: assistant prose, JSON fences and inline `<workflow-context>` blocks are inert text. A run persisted before the 0.25 envelope format must be re-run under 0.25.

The finalization turn restarts the Claude process. A work turn that left subagents running in the background (Claude Code's `Agent` tool runs them that way by default) is held open until they report and the CLI's own notification turn ends, bounded by the step's turn timeout, so the restart cannot kill them; the step log then shows `Turn boundary held: N background task(s)` and the held turns' tokens count toward the step. A shell command left running in the background is not waited for. Skill prompts need no `run_in_background: false` workaround.

Only steps that set `emitsOwnOutcome: true` use the inline step-outcome tag as their designed channel. End the final assistant message with:

```text
<step-outcome>{"outcome":"succeeded|failed|needsInput","reason":"..."}</step-outcome>
```

This is separate from declared domain outputs: `step_outcome` (or the inline tag for an `emitsOwnOutcome` step) tells the engine what the step *meant*, while the envelope's `outputs` object carries domain data. `failed` can trigger `onFailure` handling (`fail`, `continue`, `retry`, `pause`). `needsInput` normally moves the run into an approval-style hold; `onFailure: continue` is the explicit opt-in for best-effort advisory steps that should record the hold reason and advance. When a step's declared outputs fail validation too, its error carries both the reason the step reported and the validation failure.

Workflow runs also have an approval-resolution policy. `workflow.approvals: manual` is the default and preserves the hold behavior. `auto-on-stall` auto-resolves `needsInput` stalls but still pauses at explicit `type: approval` steps. `auto` auto-resolves both. No policy applies to the step that produces the [pull request handoff](#pull-request-handoff): its `needsInput` fails the run. Auto-resolved gates are recorded in private context under `_approval.auto_resolved.<stepId>` with the policy and reason. This policy is separate from `headless`: standalone runs set task review to auto-accept, but they do not skip approval gates unless `workflow.approvals` or `--approvals` says so.

### Reference Forms at a Glance

Templates in `prompt:`, `project:`, and similar fields resolve through four distinct namespaces:

| Form | Source | If missing |
|------|--------|-----------|
| `{{VARIABLE}}` | Top-level `variables:` declared on the workflow | Throws `ArgumentError` at start time |
| `{{context.key}}` | Workflow context – values written by prior steps' `outputs:` keys, plus auto-written metadata | Empty string with a warning log |
| `{{map.*}}` | Current iteration inside a `mapOver` / `foreach` controller (see [Fan-Out](#fan-out)) | Raises on shape errors; metadata refs always resolve |
| `{{workflow.*}}` | Render-only workflow system variables injected by the engine for per-run state | Throws `ArgumentError` at render time |

Common trap: `{{review_report_path}}` is **not** the same as `{{context.review_report_path}}`. Without the `context.` prefix the engine treats it as a variable lookup and throws if `review_report_path` isn't a declared variable. **Always use `context.` to read another step's output.**

The current workflow system namespace exposes `{{workflow.runtime_artifacts_dir}}`, an absolute path to the run's engine-managed runtime-artifacts directory. The engine creates that root and its `reviews/` subdirectory before the first step renders. `workflow` is reserved alongside `map` and `context`.

The host creates a directory for each workflow task attempt at `<runtime-artifacts>/steps/<taskId>` before its first turn and exposes it as **`DARTCLAW_STEP_ARTIFACTS_DIR`**. Retries, loop occurrences and foreach items each get their own directory, so fallback capture cannot pick up a file left by an interrupted attempt. Built-in review steps pass `--output-dir "$DARTCLAW_STEP_ARTIFACTS_DIR"` to their skill so the engine can capture the report directly. Custom workflows can reference the same variable in `prompt:` to write artifacts into a directory the host cleans up with the run's other runtime artifacts. The host sets this path in the process environment and prompt text cannot change it.

The full reference grammar – indexed lookups, field access on map items – lives in [Template References](workflows-reference.md#template-references).

#### Step-Prefixed References (`{{context.<stepId>.<key>}}`)

Step-prefixed context keys come from two mechanisms, consistent everywhere (top-level steps, parallel groups, loop bodies, and `mapOver` / `foreach` iterations):

1. **Auto-injected metadata.** The executor writes `<stepId>.status`, `<stepId>.tokenCount`, `<stepId>.branch`, and `<stepId>.worktree_path` for every step unconditionally (the branch/worktree values are empty when the step has no worktree, so `{{context.X.branch}}` resolves uniformly regardless of step type). You can read these without declaring anything – `{{context.lint.status}}` works for any step whose id is `lint`.

2. **Author-declared aliases.** Declare the step-prefixed key explicitly under `outputs:`, e.g. `outputs: { review_report_path: { format: path }, review-code.findings_count: { format: json, schema: non_negative_integer } }`. Under the hood this is just a flat context key that happens to have a dot in its name. Use this pattern to disambiguate when more than one step emits the same generic key – `code-review.yaml` does this for `findings_count`, which is written by both `review-code` and `re-review`.

There is **no automatic step-prefix aliasing** in iteration overlays. Inside a `foreach`, sibling child steps read each other's outputs via the declared bare keys (e.g. `{{context.story_result}}`) – the per-iteration overlay isolates iterations from each other, but it does not auto-alias outputs under the writing step's id. If a child step wants to expose its output under a step-prefixed key, declare that key in its own `outputs:` block.

The aggregate that a map/foreach controller exports to the outer workflow context is a list of per-iteration objects keyed by child step id (`story_results[i].implement.story_result`). That post-iteration shape is separate from how bare keys resolve inside the iteration.

#### Review Output-Key Convention

Review steps emit several distinct datum types, and the canonical key name encodes which type a downstream step will read. Pick the key by concept — do not reuse a name whose shape differs from what you produce. The most common mistake is binding `review_report_path` to a structured verdict object: `review_report_path` carries a review-report **path**, not a findings array.

| Concept | Canonical key | Datum type / preset | Produced by |
|---------|---------------|---------------------|-------------|
| Review report location | `review_report_path` | Review-report path (`review_report_path` preset) | `andthen:review` and `andthen:architecture --mode review` steps, and the `aggregate-reviews` step (bare, post-aggregate) |
| Total findings | `findings_count` | Non-negative integer (`findings_count` preset) | The same review / aggregate steps |
| Auto-remediable gate value | `gating_findings_count` | Non-negative integer (`gating_findings_count` preset) | The same review / aggregate steps; read by the remediation loop's `entryGate`/`exitGate` |
| Structured pass/findings object | `verdict` (or `review_verdict`) | `{pass, findings_count, findings[], summary}` (`verdict` preset) | The built-in review steps, whose non-gating findings feed the [follow-up draft](#follow-up-draft-from-review-findings), and custom review steps that want the inline object instead of a report path |

`review_report_path` resolves like every other `format: path` output. The review step writes its report into `$DARTCLAW_STEP_ARTIFACTS_DIR` (via `--output-dir`); when it emits no usable path, the engine captures the newest matching file from that per-step directory and writes an absolute value to context. When the step *does* emit a path that exists and is inside the workspace, that path is what downstream steps read — a path a step names is honoured, not second-guessed. A path that escapes the workspace is never used, and with nothing in the step's artifacts directory to capture, the step fails naming that path — no unrelated workspace file is substituted for it. A clean review that leaves no report (zero findings) gets a durable diagnostic stub materialized in the same directory, so downstream steps always have a report path; a review that reports findings but leaves no report fails loudly.

The counts a review reports (`findings_count`, `gating_findings_count`) are the integers it emitted under their schema. The host never recomputes one by counting a `verdict`'s findings; a declared count key that carries no integer fails schema validation.

Parallel source review steps prefix every key with their step id (`<source-step-id>.review_report_path`, etc.); the `aggregate-reviews` step's own outputs and single-review workflows keep the bare canonical names. Prefixing is **enforced**, not just conventional: a source step feeding an `aggregate-reviews` step that declares a bare (or mis-prefixed) review key fails validation, with a message naming the step and the required `<stepId>.`-prefixed form. Reviews that each feed their own fix step need no aggregator, as in the built-in `implement-plan`: each review keeps its prefixed keys, its re-review inside the loop writes the same keys, each fix step's `entryGate` reads its own review's count, and the loop enters on `a.gating_findings_count > 0 || b.gating_findings_count > 0` and exits on `a.gating_findings_count == 0 && b.gating_findings_count == 0`. The built-in remediation loops gate exclusively on `gating_findings_count` keys — never on a `verdict` field. This convention is contract-locked in `built_in_workflow_contracts_test.dart`.

> **Migration:** the review-report-path key was previously named `review_findings`. That name is retired — a workflow declaring a `review_findings` output is rejected at parse time, naming `review_report_path` as the replacement. Rename `review_findings` → `review_report_path` (and `<stepId>.review_findings` → `<stepId>.review_report_path`).

#### Follow-Up Draft from Review Findings

Findings below the gating severity (`medium`, `low`) never trigger remediation, so they would otherwise stay in a report file. When an `implement-plan` run, or a run of a copied [`code-review`](#starting-points), **completes** with such findings, the host creates one task in `draft` that lists them (severity, location, description), with the run page path and the run's `TARGET` / `FEATURE` / `BRANCH` / `PR_NUMBER` inputs. It is an ordinary task: nothing runs until you start it from its task page, and it is not tied to the run's review or merge flow. The run page shows "N follow-ups" linking to it, `GET /api/workflows/runs/<id>` returns `followUpTaskId`, and the "finished" chat post carries one line, "N follow-ups → <task page link>".

- Only a review's final verdict counts: a review whose own `gating_findings_count` is above 0 was remediated, and the re-review's verdict replaces it. In a custom workflow that also reviews each `foreach` item, an item whose review needed a remediation loop contributes nothing; item reviews and a later review otherwise merge into the same draft, and a finding both report is listed twice. The built-in architecture reviews declare no `verdict`, so their non-gating findings stay in their reports.
- A run with nothing to list, and a run that fails or is cancelled, creates no draft. If creating the draft fails, the run still completes and the failure is logged with the run id.
- A custom review step takes part by declaring a `verdict` output next to its `gating_findings_count` (the same step-prefix rule applies), as a top-level step, inside a loop, or as a direct child of a foreach. `critical` and `high` findings gate, the same rule the review prompt states; there is no switch to turn the draft off.

#### Aggregating Parallel Reviews

Use `type: aggregate-reviews` when parallel review steps should feed one remediation step; when each review gets its own fix step, skip it (see [Review Output-Key Convention](#review-output-key-convention)). The step is deterministic and runs in the Dart host through `aggregate_step_runner.dart`; it does not create an agent task.

The YAML shape is fixed:

```yaml
name: review-aggregation-example
description: Aggregate parallel review reports before remediation
steps:
  - id: plan-review
    name: Review Full Implementation
    skill: andthen:review
    parallel: true
    prompt: '--mode gap --auto --output-dir "$DARTCLAW_STEP_ARTIFACTS_DIR" {{context.plan}}'
    outputs:
      plan-review.review_report_path: review_report_path
      plan-review.findings_count: findings_count
      plan-review.gating_findings_count: gating_findings_count

  - id: review-aggregate
    name: Aggregate Review Findings
    type: aggregate-reviews
    aggregateReviews: [plan-review]
    outputs:
      review_report_path: review_report_path
      findings_count: findings_count
      gating_findings_count: gating_findings_count

  - id: remediation-loop
    name: Remediation Loop
    type: loop
    maxIterations: 3
    entryGate: "gating_findings_count > 0"
    exitGate: "gating_findings_count == 0"
    steps:
      - id: remediate
        name: Remediate Findings
        skill: andthen:implement-fix
        prompt: "--auto {{context.review_report_path}}"
        outputs:
          remediation_summary: remediation_summary
      - id: re-review
        name: Re-review
        skill: andthen:review
        inputs: [remediation_summary]
        outputs:
          review_report_path: review_report_path
          findings_count: findings_count
          gating_findings_count: gating_findings_count
```

Each parallel source review step prefixes **all** of its output keys with its own step id – `<source-step-id>.review_report_path`, `<source-step-id>.findings_count`, `<source-step-id>.gating_findings_count`. Each source step writes its report into its own `$DARTCLAW_STEP_ARTIFACTS_DIR`, and the host captures each one from that per-step directory, so parallel sources never collide. Use the uniform prefixed form on every source step; do not fall back to a bare `review_report_path` or a hand-named per-skill variant.

The aggregator's own `outputs:` keys must be exactly `review_report_path`, `findings_count`, and `gating_findings_count` – the canonical post-aggregate keys the validator requires and the remediation loop reads. The aggregator sums each source's `<source-step-id>.findings_count` and `<source-step-id>.gating_findings_count`, reads each source's captured (absolute) report path, then writes one merged markdown report at `{{workflow.runtime_artifacts_dir}}/reviews/aggregated-<aggregator-step-id>.md`. Each source report becomes a `# <source-step-id>` section; missing report paths produce a short placeholder section. The output preset names come from `schema_presets.dart`, so use the shorthand shown above instead of spelling out schemas manually.

### Workflow Run Statuses and Retry

Workflow runs now distinguish three operator-visible non-success states:

- `Paused`: paused by an operator or held at a failed execution unit by `onError: pause`.
- `Awaiting approval`: blocked on an explicit approval step or a step that emitted `needsInput` without `onFailure: continue`. A `foreach`-nested remediation loop that exhausts with `onMaxIterations: escalate` also lands here – always, regardless of whether any story depends on the blocked one (a leaf or single-story plan pauses too), so an escalated residual is never shipped in a completed run.
- `Failed`: a step, gate, or runtime failure stopped execution.

Use **Retry** in the workflow detail UI or `dartclaw workflow retry <runId>` to resume a failed run from its checkpoint. If a top-level loop reached its iteration limit and failed, correct the failure and start a fresh run. An error-policy `Paused` run uses `dartclaw workflow resume <runId>`; it keeps the error reason and retries the failed unit. `Awaiting approval` also uses `resume`, which resolves its pending decision. A step with `onError: continue` stays failed in the step list even if independent work completes the run; a success-gated dependent step does not treat it as success.

`onFailure` handles model-declared failure, failed/rejected tasks and post-task validation, including its bounded retry. `onError` handles non-zero/unstartable bash and task creation/wait errors: omission/`fail` stops the run, `pause` holds it for resume, and `continue` records the failed step and goes on to the next step of the owning unit (the run, a loop body, or a `foreach` item). Resume retains earlier successful linear/loop steps and settled parallel/foreach work, including outputs and accounted usage. It cannot undo side effects from the failed attempt.

The [bounded workflow example](workflows-reference.md#onfailure-and-onerror-policies) joins host Claude permission
posture, additive token accounting and the accounting stop that takes precedence over both continuation policies.

Two resume semantics to know before reaching for `resume`:

- **The definition is frozen at run start.** `resume` and `retry` re-execute the definition snapshot stored with the run – editing the workflow YAML (or a skill prompt referenced by it) has no effect on an in-flight run. To pick up a definition fix, cancel and start a fresh run.
- **A run started before 0.25 that already has failed `foreach` items does not resume on 0.25.** A `foreach` run persists a typed failure kind per settled item, and 0.25 decides resume behaviour from that kind rather than from the failure text. A *failed* item stored before that change cannot be classified — a promotion conflict restored as an ordinary failure would leave its dependent stories permanently undispatchable — so `resume` fails with a message naming the change and asking for a fresh run. Items that are blocked or cancelled restore as they always did, so a pre-0.25 run with no failed items resumes normally. Let an affected run finish on the older release, or start it again on 0.25.
- **Blocked vs failed stories resume differently.** In a story fan-out (`foreach`), a *blocked* story (e.g. an escalated remediation loop) re-runs its full pipeline from scratch on `resume` – land manual fixes on the integration branch or in the spec, not on the abandoned story branch. A *failed* story is **not** re-run by `resume`; if the run paused because an open story depends on a failed one, resume will immediately re-pause on the same hold – cancel and start a fresh run after resolving the failure.

### Step 5: Narrow to Determinism

Replace agent steps with deterministic alternatives where patterns are clear. If the "list affected files" step always runs `git diff --name-only`, replace the agent step with a pre-workflow shell script and inject the result as a variable.

```yaml
variables:
  AFFECTED_FILES:
    required: false
    description: >
      Pass as: $(git diff --name-only HEAD~1)
      Skips the file-discovery step if provided.
```

#### Host-side Bash steps on Windows

`type: bash` steps use Git Bash on native Windows. Install Git for Windows and ensure `bash.exe` is on `PATH` before
running a workflow that contains them. If it cannot be found, the step fails explicitly with
`bash steps require Git Bash on Windows`; it never reports an empty success. POSIX hosts keep their existing shell
behavior. See the [workflow reference](workflows-reference.md#bash-steps) for the step fields.

Or narrow step scope with `allowedTools` – a research step probably doesn't need write access:

```yaml
  - id: research
    name: Research
    allowedTools: [file_read, web_fetch]   # no write tools, no shell (canonical names)
    prompt: |
      Explore the codebase and understand {{TARGET}}.
```

### Step 6: Budget and Restrict

Add cost and token limits once you understand consumption patterns.

```yaml
stepDefaults:
  - match: "implement*"
    provider: claude
    turn_timeout: 1800
  - match: "review*"
    model: claude-opus-5

steps:
  - id: plan
    name: Plan
    turn_timeout: 900     # per-agent-turn override
    ...
```

`stepDefaults` entries use glob patterns (`*` matches any sequence). The first matching entry wins. Per-step fields override defaults. For one-shot agent steps, timeout precedence is per-step `turn_timeout` → matching `stepDefaults.turn_timeout` → `governance.turn_limits.turn_timeout`. All three feed the same turn-level wall-clock timer. Bash and approval steps use their separate `timeout` field.

For workflow execution, use a dedicated workflow workspace instead of relying on the main interactive workspace behavior files. Built-in workflows automatically use a workflow-scoped `AGENTS.md`, and operators can override that behavior with `workflow.workspace_dir`:

```yaml
workflow:
  workspace_dir: /path/to/custom-workflow-workspace
```

When `workflow.workspace_dir` is unset, DartClaw materializes a built-in workflow workspace under `<dataDir>/workflow-workspace/`. Workflow steps use that dedicated workspace, not the main interactive `workspace/` behavior files. The workspace's `AGENTS.md` is DartClaw-managed: it is created on first use, and an untouched copy is auto-refreshed when a DartClaw upgrade ships a new template. Once you edit it, your version is preserved across all subsequent runs (tracked via a sibling `AGENTS.md.dartclaw-managed.json` marker). To own the workspace entirely, point `workflow.workspace_dir` at a directory of your own – DartClaw never writes to or refreshes a custom workspace.

### Step 7: Iterate with Multi-Prompt

Use multi-prompt steps to refine output format within a single step boundary – rather than adding more steps.

```yaml
  - id: review
    name: Code Review
    prompt:
      - |
        Review {{TARGET}} for code quality and security.
        List all findings.
      - |
        Now format your findings as a structured JSON object with fields:
        pass (boolean), findings (array), summary (string).
```

Each prompt in the list is a separate turn in the same agent session. Use this when you need the agent to produce a specific format but don't want a dedicated formatting step.

### Native Structured Output and Bounded Step Execution

Workflow agent steps execute as bounded prompt chains on one leased harness worker. The main prompt, follow-ups, and finalizer stay on that worker while DartClaw preserves the task/session lifecycle and workflow observability.

Codex keeps a compatible live thread through its finalizer. The finalizer retains its step's admitted inputs and
runs with an empty tool grant. On Claude, a finalizer that must restart uses the verified durable handle saved by
its work turn. When `continueSession` carries a durable Claude or Codex handle, DartClaw requires matching
workflow scope and complete coverage of the eligible exchanges before opening it. The provider receives only the
active request. An ordinary continuation without a native handle can rebuild from bounded, completed exchanges
under its current step grant.

After upgrading, a saved native ID requires a host record of its eligible history. A workflow with an older ID,
a changed grant, or an unavailable provider session fails the continuation before sending the request. Use a new
workflow run if a required native session cannot be verified. The failed run and its transcript remain available
for inspection.

There is no workflow-level or per-step `executionMode` switch. Workflow agent steps use the guarded harness path.

Each running one-shot acquires a single-use worker lease against its provider's `pool_size`. This gives workflows the same
hard background limit as other execution. The lease is the
authority; an availability snapshot may guide parallel dispatch but cannot expand capacity.

Workflow agent steps default to `type: agent` when `type:` is omitted. Read-only behavior is now derived from `allowedTools`: if a step declares an allowlist and omits `file_write`, DartClaw marks the task read-only and blocks file mutations. File-backed review steps that must write report artifacts include `file_write`; ordinary inspection-only review steps leave it out.

JSON outputs now support two output modes, with `format: json` + `schema` defaulting to native structured output:

```yaml
steps:
  - id: review
    name: Review
    prompt: Review {{TARGET}}
    outputs:
      verdict:
        format: json
        schema: verdict
```

Rules:

- `format: json` plus `schema` selects provider-enforced structured extraction. The mode is inferred – there is no authoring key for it.
- When `format: json` has no `schema`, the parser rejects the configuration – `schema` is required for JSON outputs.
- Structured extraction applies to `outputs:` map entries. When a step's declared outputs need model-derived values, the standard path is a dedicated no-tools structured finalization turn: after the main work turn finishes, the runner asks the provider for a strict execution envelope `{ "outputs": { ... }, "step_outcome": { ... } }` (`step_outcome` omitted when the step sets `emitsOwnOutcome: true`). `outputs` holds the declared domain values; `step_outcome` carries the engine-owned semantic outcome. This finalizer turn runs even if the main turn also emitted a legacy inline block.
- Declared outputs come only from the validated execution envelope. Inline `<step-outcome>` parsing is limited to `emitsOwnOutcome` steps.
- File and path outputs stay claims until the host validates them after finalization: existence, containment, and argument safety all run in Dart. A claim that passes is used as written; a claim that names nothing that exists inside the workspace falls through to the step's artifacts directory (see [Review Output-Key Convention](#review-output-key-convention)) and, failing that, fails the step. A claimed `succeeded` outcome cannot bypass a missing required file artifact.
- Inline schemas on structured JSON outputs should set `additionalProperties: false` on every object node for Codex compatibility.

### Parallel Steps

Use `parallel: true` on contiguous steps when they are independent and can run concurrently.

This is only for sibling steps with no ordering edges between them. If work items depend on each other, keep the YAML step sequence simple and express the per-item dependency graph in a `mapOver` / `foreach` collection with `id` and `dependencies`; the engine will only dispatch the ready subset.

- Keep the group contiguous.
- Keep the inputs independent.
- DartClaw saves each step's result and counts its tokens as it finishes. The results enter the workflow context in definition order once the whole group finishes.
- Do not use `parallel: true` to model prerequisite chains or staged waves.

This pattern is ideal for review fan-out, independent research, and summary generation.

### Fan-Out

Use a `foreach` controller (`type: foreach` + `map_over` + per-item `steps:`) when a workflow should iterate over a JSON array in context: an ordered sub-pipeline executed in sequence per array item.

This is map shorthand, not loop syntax.

Dependency-aware fan-out is a separate contract from `parallel: true`:

- `parallel: true` means authored sibling steps are fully independent.
- Dependency-aware `foreach` means the iterated items form a DAG and only dependency-ready items may run concurrently.

When you need dependency-aware scheduling, the iterated value must be an object array where every item carries:

- `id`: non-empty string used for dependency references
- `dependencies`: array of prerequisite item ids; use `[]` for root items

The runtime validates dependency-aware collections before creating any tasks. Duplicate ids, missing `id`, missing `dependencies`, non-list `dependencies`, and unknown dependency ids all fail fast. Scalar arrays and opaque object arrays with no `dependencies` field remain dependency-free and do not need the graph-shaped payload.

When an item fails under the controller's `onFailure` (any policy but `continue`; `fail` is the default), what happens next depends on whether items share a checkout. A serial `foreach` – an `inline` or `shared` worktree, or `max_parallel` 1 (the default) without `per-map-item` promotion – starts no further item: items already in flight settle, the rest are cancelled, and the step fails. A `per-map-item` scope keeps starting items that do not depend on the failed one; when only its dependents remain, a waiting dependent holds the run for approval, and with none the step fails.

Key fields:

- `mapOver` (`map_over`): context key with the source array
- `maxParallel` (`max_parallel`): upper bound on concurrent iterations

Map-aware templates reference `{{map.item}}`, `{{map.index}}`, `{{map.display_index}}`, `{{map.length}}`, and indexed context values such as `{{context.items[map.index]}}`. `map` is the only iteration prefix.

`foreach` is the only collection-iteration shape. A step that declares `map_over` without per-item steps is a
validation error naming `foreach_steps`; express one-step-per-item work as a `foreach` with a single child step.
In promotion-aware `per-map-item` runs, dependents wait for prerequisite item ids to reach the promoted set, not
merely the completed set.

#### `foreach` Per-Item Sub-Pipelines

Use `type: foreach` when each item needs multiple authored substeps that run in order.

```yaml
- id: story-pipeline
  name: Per-Story Pipeline
  type: foreach
  map_over: stories
  outputs:
    story_results:
      format: json                      # the controller's single aggregate key
  steps:
    - id: implement
      prompt: Implement {{map.item.spec_path}}
      outputs:
        story_result: story_result        # preset shorthand
    - id: verify
      outputs:
        verify_summary:
          format: text
        verify_findings_count: findings_count   # preset shorthand
```

`foreach` has two scopes:

- The controller step's `outputs:` exports the final aggregate to the main workflow context. In this example, later top-level steps read `{{context.story_results}}`. A `foreach` controller emits exactly one aggregate value, so its `outputs:` map must declare exactly one key – the validator rejects multiple keys as a `contextInconsistency` error. Because the `foreach` aggregate is built by the runtime rather than extracted from an agent response, `format: json` on the controller does not require a schema; schemas still apply to child-step JSON outputs.
- The child steps' `outputs:` keys are written into a per-iteration overlay so sibling child steps can reference earlier work during that same item.

Within one iteration, child step outputs are readable via their declared keys (e.g. `{{context.story_result}}`). There is no automatic step-id prefixing in the overlay – if you want a disambiguated `<stepId>.<key>` form, declare it explicitly under the writing step's `outputs:` block (see [Step-Prefixed References](workflows-reference.md#step-prefixed-references)).

The final aggregate exported by a `foreach` controller is a list of per-item objects keyed by child step id. For the example above, one entry in `story_results` looks like:

```json
{
  "implement": {
    "story_result": "..."
  },
  "verify": {
    "verify_summary": "...",
    "verify_findings_count": 0
  }
}
```

In other words:

- child step `outputs:` keys control the shape inside each per-item result
- controller `outputs:` controls the top-level exported aggregate key

**Nested `foreach` is not supported.** The parser rejects a `foreach` controller inside another `foreach`'s `steps:` list. If you need per-item work that itself fans out over a sub-collection, flatten it: have the outer step emit a denormalized list whose items already combine the two axes, or run the second fan-out as a subsequent top-level step that consumes the aggregated result. Only one iteration context is active at a time, so no outer-vs-inner scoping rules apply.

#### Prefer field access over the whole-item blob

`{{map.item}}` renders the current iteration item – a JSON blob when it's a Map, `toString()` otherwise. That's a reasonable catch-all, but it duplicates information when the iteration item already points at a file on disk (a spec path, an artifact path) and can clutter the prompt. Reach for field access instead when you only need one attribute:

```yaml
# Noisier – full story record dumped into the prompt
prompt: |
  Story {{map.display_index}}/{{map.length}}:
  <story>{{map.item}}</story>

# Leaner – skill reads the spec body from the mounted spec file itself
prompt: |
  Implement story {{map.display_index}}/{{map.length}} per
  {{map.item.spec_path}}.
```

Field access supports up to 10 dot segments after `item.` (`{{map.item.a.b.c.d.e.f.g.h.i}}`). Going deeper throws a template error at resolve time – the cap is a guardrail against typo-driven infinite paths, not a shape constraint, and in practice story/spec records stay at 1-2 levels. Array-typed fields render as a markdown bullet list (`{{map.item.acceptance_criteria}}` → `- item one\n- item two\n…`), so a list is automatically the "end of the line" for a path.

### Workflow-Owned Git Lifecycle

Workflows can now own git promotion/publish semantics directly through `gitStrategy`:

```yaml
gitStrategy:
  integrationBranch: true
  worktree:
    mode: auto             # or shared / per-task / per-map-item
  publish:
    enabled: true
  cleanup:
    enabled: true                                   # default; set false to retain worktrees + branches for debugging
  artifacts:
    commit: true                                    # default true if ≥1 artifact-producing step
    commitMessage: "chore(workflow): artifacts for run {{runId}}"
```

Key runtime behavior:

- `integrationBranch: true` creates a workflow-owned integration branch from `BRANCH` (or project default branch).
- Existing workflow definitions that still use `bootstrap: true` continue to load as a deprecated alias, but new definitions should use `integrationBranch`.
- Workflow-owned steps use task `reviewMode: auto-accept`; model human checkpoints with dedicated review or `approval` steps.
- `worktree: auto` resolves to `per-map-item` for parallel map/foreach scopes, to `shared` for every other scope (serial map/foreach included) when `integrationBranch: true`, and otherwise to `inline`.
- Omitted `gitStrategy.promotion` is inferred from the resolved worktree mode: `merge` for per-map-item isolation, `none` for inline/shared execution.
- `worktree: shared` reuses one workflow-owned worktree across serial phases. Without an integration branch it works on `BRANCH` itself. Git checks a branch out once, so while another checkout holds `BRANCH`, yours included, or when `BRANCH` is no local branch, the worktree gets a branch of its own from there, `dartclaw/task-wf-<token>`. `{{context.<stepId>.branch}}` names the branch a step ran on.
- `worktree: per-map-item` isolates mapped story implementation branches while enabling promotion into the integration branch.
- Dependency-aware `mapOver` / `foreach` collections validate ids and dependency metadata before dispatch; unknown IDs fail fast.
- In promotion-aware `per-map-item` runs, dependents wait on the promoted set, not just the completed set. Promotion conflicts keep downstream items undispatched until retry / resume.
- Publish runs deterministically at workflow completion (`publish.status`, `publish.branch`, `publish.remote`, `publish.pr_url`, and `publish.warnings` for what a successful delivery left undone) rather than relying on task-accept side effects.
- Promotion and publish stop at `awaitingApproval` when committed or pending changes touch an
  [execution surface](tasks.md#review-workflow), before committing pending files, merging or pushing. The run shows
  the operation, destination, relevant worktrees and held paths. In connected mode, review the changes and approve
  through the run page, the HTTP API or a channel approval button. A channel post offers approval only when it shows
  the whole path list; otherwise it gives the path count and the run page. Approval covers the Git revisions and
  pending files for that operation and destination. Resume retries delivery without rerunning completed work. A changed candidate
  that still touches an execution surface prompts a fresh review. Agent tools and automatic approval policies cannot release the hold.
  See [standalone recovery](#standalone-cli-zero-server) for runs without a server.
- Workflow publish requires one push URL for the displayed remote. To inspect the configured destination before
  approving, run `git remote get-url --push --all <remote>` in the source checkout. GitHub token credentials use HTTPS.
- If Git review reports a split index, run `git update-index --no-split-index` in the named worktree and retry.
- For a project with a GitHub `remote`, deterministic publish uses the project's configured `github-token` credential for both branch push and PR creation. It does not depend on `gh auth login` or ambient SSH state. A project with a `localPath` pushes and opens its pull request [through its checkout's `origin`](projects-and-git.md#workflow-owned-promotion-and-publish). Under `pr.strategy: github-pr`, a publish that hands off a pull request and ends without a pull request URL fails the run, in connected and standalone runs alike.
- A step's own pull request: `gitStrategy.publish.pullRequest` names the step output publish opens the pull request from, in place of the last task's title and prompt. See [Pull request handoff](#pull-request-handoff).
- When a run completes with blocked (recoverable) stories – e.g. an ordinary (unmarked) `needsInput` story with no open dependent – the PR body lists them under an **Unresolved items** heading, naming the blocked story ids, so a green-looking PR never silently omits a story. The settle digest reports the same blocked rows. (An *escalated* remediation exhaustion never reaches this completed-with-blocked state: it always pauses the run for review first, regardless of dependents.)
- `cleanup.enabled` (default `true`) removes workflow-owned worktrees and deletes the workflow's local branches – the workflow-root branch (`dartclaw/workflow/<runToken>`), the integration branch (`.../integration`), any per-task story branches, and the branch a shared worktree got for itself – when the run reaches a terminal status (completed, cancelled, or failed). It deletes a branch only when nothing would be lost: every commit on it is on `BRANCH`, on `origin`'s copy of it, or on the branch a completed run's publish pushed. Any other branch stays, whatever the outcome, and the log names it and the reason. So a failed or cancelled run keeps the commits it made. `workflow retry` of a failed run creates a removed worktree again on the branch it had. A run with `promotion: rebase` keeps its story branches, because the integration branch holds their changes in new commits. Uncommitted changes of a completed or cancelled run go with the worktree; a failed run keeps them (below). An inline run's project checkout, and the branch it had checked out unless that is the integration branch, are never touched. Set `false` to retain them for post-mortem inspection; operators are then responsible for manual cleanup. An unconfirmed connected stop preserves worktrees regardless of this flag.
- A failed run keeps every worktree that holds uncommitted changes, untracked files included, whatever made it fail: a step, a loop limit, or a commit Git could not make, for example with a signing key that cannot prompt. The run's error names the paths, and `workflow retry`, where the run allows it, continues in them. Otherwise commit or copy what you need there, then remove each with `git worktree remove --force <path>`. Until then no cleanup removes them, [startup reaping](projects-and-git.md#stale-worktree-reaping) included. Cancelling a run you retried removes them, unless its last landing or publish failed. Files Git ignores do not count, and a worktree with nothing uncommitted is removed.

#### Pull Request Handoff

The built-in `implement-plan` ends on a `ship` step that runs
`andthen:ship --auto --no-push --output-dir "$DARTCLAW_STEP_ARTIFACTS_DIR"` (AndThen 1.5.0 or later). Ship commits the
close-out, pushes nothing and opens no pull request. It writes a handoff into the step's artifacts dir:
`pull-request.json` (`schemaVersion`, `base`, `head`, `headSha`, `title`, `body`, `attachments`) and each screenshot,
recording and SVG it captured, which the body references as `![alt](path)`. The step's `pull_request` output is that
file's absolute path, and `gitStrategy.publish.pullRequest: pull_request` hands it to publish.

Publish reads and validates the handoff before anything leaves the machine, and fails the run with a message naming the
field when it is invalid:

- `schemaVersion` is `"2"`; `base`, `head`, `title` and `body` are non-blank strings;
- `headSha` is the full lowercase commit ID ship prepared; regenerate older handoffs using AndThen 1.5.0 or later;
- `attachments` is a list of at most 50 `{path, alt}` entries, `alt` a non-blank string or `null` for a recording;
- each `path` is relative, has no `..` segment, space or `#`, ends in `.png`, `.gif`, `.jpg`, `.jpeg`, `.svg`, `.mp4`,
  `.mov` or `.webm`, and resolves to a regular file inside the handoff folder. DartClaw limits each file to 10 MiB.

Publish requires the branch and its pending changes to match the prepared commit on every attempt. A mismatch stops
before push. Review the current branch, regenerate the handoff at the retained `pull-request.json` path and retry the
workflow, or start a fresh run. Publish pushes the exact commit and opens the pull request with DartClaw's header
and any **Unresolved items** first, then ship's body with its `![alt](path)` references intact. The pull request's head is
the branch publish pushed; a handoff whose `head` names another branch is a warning.

**When the handoff is missing.** No approval can supply it. So when the step whose output `publish.pullRequest` names
ends `needsInput`, the step and the run fail, whatever the step's `onFailure` and the run's approval policy. A `failed`
outcome follows `onFailure` as in any other step. The run's error carries the step's own reason, so a `ship` that stops
says why. A run that still reaches publish with an empty handoff fails before anything is pushed, and the error names
the step and the reason it recorded.

**Pull request base.** The pull request targets the branch the run's `BASE_BRANCH` variable names. When the start leaves
it empty, or the workflow does not declare it, the base is the project's default branch: `branch:` in the project's
config or, for a `localPath` project that sets none, the default branch its `origin` names, never the branch the checkout
is on. DartClaw reads that from the checkout's recorded `origin/HEAD`, else asks the remote. When neither names a branch,
or the remote does not answer within 30 seconds, a run that may publish is refused at the start and asks for
`BASE_BRANCH`, or for `git remote set-head origin <branch>` in a workflow that does not declare the variable. A run with no registered project uses
`tasks.worktree.base_ref`. For a workflow that declares `BASE_BRANCH`, DartClaw writes the resolved base to it at start,
so the ship step's prompt can pass it on as `PR base: {{BASE_BRANCH}}`. A start with a malformed branch name is refused, naming `BASE_BRANCH` and the value.

Before anything is pushed or held for review, publish fails the run when:

- the handoff's `base` is not the run's base; the message names both
- the remote does not have the base, checked on every push, with or without a handoff; the message names the base and
  the remote

When the base is missing, push it and retry the workflow. Publish fetches the base from the remote and checks the
run's changes against it for [execution surfaces](tasks.md#review-workflow). When the base gains commits while a publish
is held, an approval of the earlier state no longer applies and the run holds again. A run that ends locally never
checks the base, and one whose start already decides that never looks one up: `BASE_BRANCH` stays as the start gave it.

A project cloned with the default `clone.strategy: shallow` may lack the commit where the start branch and the base
parted; publish then fails with `no merge base`, with nothing pushed. Use `clone.strategy: full` to publish against a
base that has diverged from the start branch.

Once the pull request exists, publish stages the final body and digest-matched copies of the attachments in a fresh
host temp directory. There it runs
`gh pr edit <number> --repo github.com/<owner>/<repo> --body-file <that file> --attach <path>#<alt>` (`--attach <path>`
for a recording), which uploads each file and rewrites its reference to the uploaded asset. Publish removes the temp
directory after the upload attempt.
`gh` runs with the project's `github-token` credential in `GH_TOKEN`, never on the command line, and needs to be on
`PATH` at version 2.99 or later, the first with `--attach`. An attachment failure never fails delivery: when `gh` is
missing or older, fails, or a file changed after validation, the pull request stays, publish removes the reference to
each file not uploaded from the body (after a partial failure it reads the pull request's body to see which uploaded),
and records each under `publish.warnings` with its reason.

When publish holds for execution-surface review, the hold lists the attachments, and the approved candidate includes a
digest of `pull-request.json` and of each attachment, so publish delivers the handoff that was approved; a changed
handoff needs a fresh review. Ship leaves the `pr` of a kept bundle's `shipped` marker null for the caller, and
DartClaw does not set it.

A custom workflow may instead name an output holding a `{title, body}` object, which publish opens with no attachments.

#### Publish Choice and Local Ending

A workflow with `gitStrategy.publish.when` lets each run either publish or end locally. DartClaw evaluates the
condition once and records the answer as `publish.choice`, which steps can read, so a step that only prepares the
delivery is skipped by the same decision:

```yaml
variables:
  PUBLISH:
    required: false
    description: Publish the result
    default: "true"
gitStrategy:
  integrationBranch: true
  publish:
    enabled: true
    when: PUBLISH == true
steps:
  # ...
  - id: ship
    entryGate: publish.choice == publish
```

A **local ending** commits the work, moves `BRANCH` forward to it in the local repository and completes the run with
`publish.status` `local`. Nothing is pushed and no pull request is opened. `BRANCH` only ever moves forward, and
uncommitted changes in the checkout stay as they are. When it cannot move, the run still completes, the work stays
committed on the branch that `publish.branch` names, and `publish.local_reason` says why. `dartclaw workflow status`
and the summary of a standalone run print both, as `Branch:` and `Kept local:`. The work stays there when:

- `BRANCH` gained commits during the run, or is not a local branch
- uncommitted or ignored files in the checkout conflict with the result
- the result changes an [execution surface](tasks.md#review-workflow), which a person must review first
- the run has no integration branch, and its [shared worktree](#workflow-owned-git-lifecycle) got a branch of its own

Review that branch and merge it yourself, or publish it in a later run, as
[`implement-plan`](#implement-plan--run-a-plan-or-one-story) shows. When Git cannot commit the work at all, the run
fails and [keeps its worktree](#workflow-owned-git-lifecycle).

**Projects with a `remote`** only publish, under `serve` and standalone alike. DartClaw works in its own clone of them,
where a local ending would leave the work out of sight. The host states this at start as `publish.local_ending`
(`available` or `unavailable`), which the condition can read. A run there that still chooses a local ending fails as
soon as the choice is made. A project with a `localPath`, and a standalone run in the current directory, can end
locally, also when the checkout has an `origin`.

A `localPath` project without an `origin` can only end locally, and so can a standalone run with no registered
project in a checkout without one. An `--inline` start, and one whose values already make the condition false, such as
`PUBLISH=false` on `implement-plan`, need no `origin`. Any other start of a workflow that publishes is refused there
before a run exists, `PUBLISH=auto` included.

**Inline runs** (`--inline`) of a workflow that publishes always end locally, whatever the condition says, because they
have no branch of their own to publish. The work is on the branch the checkout stands on when the run ends, which
`publish.branch` names, and `publish.local_reason` records the reason. On a detached `HEAD` no branch holds the work:
`publish.branch` is absent and `publish.local_reason` says so. On a project with a `remote` the start is refused.

#### File-Based Artifact Contract

Artifact-producing skills write artifacts to disk and emit workspace-relative paths under their `outputs:` block, never inline content. Workflow steps downstream read the paths via `file_read`. This lets parallel agent steps see each other's files through the filesystem rather than inline serialization.

The built-in `implement-plan` reads artifacts that already exist: its discovery step emits the paths of the plan, the PRD and the story specs, and an empty `story_specs.items: []` makes the `foreach` iterate zero times (see [`implement-plan`](#implement-plan--run-a-plan-or-one-story)).

#### Artifact Auto-Commit

`gitStrategy.artifacts.commit` enables an automatic `git add && git commit` on the workflow branch for every path-shaped output a step produces. The commit fires after the producing step completes and **before** any downstream map/foreach step creates per-map-item worktrees, so the worktrees inherit the files through the normal `git worktree add` path.

Defaulting truth table:

| Workflow contents | `worktree` | Default `commit` | `commit: false` allowed? |
|---|---|---|---|
| ≥1 artifact-producing step | `per-map-item` | `true` | **No** – validator error |
| ≥1 artifact-producing step | `shared` | `true` | Warning only |
| ≥1 artifact-producing step | `inline` / absent | `true` | Yes |
| No artifact-producing step | any | `false` | Yes (no-op) |

#### Agent-Resolved Merge Conflicts (`merge_resolve`)

When a `per-map-item` foreach runs multiple story branches in parallel, two stories can touch the same files, producing a promotion conflict on the integration branch. The `merge_resolve` feature lets DartClaw invoke an LLM-driven skill to resolve those conflicts in-place, retry promotion, and – when all attempts are exhausted – either serialize the remaining queue or fail fast. It requires `promotion: merge` and activates only when `enabled: true` is set. See [Workflow-Owned Git Lifecycle](#workflow-owned-git-lifecycle) above for the surrounding `gitStrategy:` block.

```yaml
gitStrategy:
  integrationBranch: true
  worktree:
    mode: per-map-item
  promotion: merge

  merge_resolve:
    enabled: true
    max_attempts: 2
    token_ceiling: 100000
    escalation: serialize-remaining
```

**Configuration fields**

| Field | Type | Default | Range / Values | Notes |
|---|---|---|---|---|
| `enabled` | bool | `false` | `true`, `false` | Must be `true` to activate; requires `promotion: merge` |
| `max_attempts` | int | `2` | `1`–`5` | Bounded retry attempts per conflict |
| `token_ceiling` | int | `100000` | `10000`–`500000` | Per-attempt token budget; enforced by the harness |
| `escalation` | enum | `serialize-remaining` | `serialize-remaining`, `fail` | Action when `max_attempts` is exhausted |

Each attempt runs the `dartclaw:merge-resolve` skill, so the provider that runs it needs the [`dartclaw` plugin](andthen-skills.md#the-dartclaw-plugin), and the steps must run on the host. Otherwise the run fails before its first step.

The previous `verification:` sub-block (`format` / `analyze` / `test`) was removed in 0.16.4; a stale YAML carrying it now fails validation as an unknown field under `gitStrategy.merge_resolve`. Verification is resolved by `dartclaw:merge-resolve` from project conventions (`CLAUDE.md`, `AGENTS.md`, contributor docs, `pubspec.yaml`, `pyproject.toml`, `package.json`, etc.) plus unconditional no-conflict-marker and `git diff --check` checks. When the project declares no verification commands, the skill records that limitation in its output surface and falls back to the marker / `git diff --check` checks alone.

**Escalation modes**

- **`serialize-remaining`** (default): when `max_attempts` is exhausted, DartClaw drains all in-flight foreach iterations (cancelling their tasks), re-queues them with `max_parallel: 1`, and places the failing iteration at the head of the new serial queue. Exactly one `WorkflowSerializationEnactedEvent` is emitted on the workflow event bus per serialize-drain transition (one per merge-resolve-enabled foreach step that escalates). Serial re-runs have full access to the integration branch history and proceed one-at-a-time, eliminating the conflict source.

- **`fail`**: propagates the conflict immediately – the iteration is marked failed, and the workflow transitions to `failed`. All per-attempt artifacts remain available for forensic review.

**What you'll see – per-attempt artifacts**

Every resolution attempt (successful, failed, or cancelled) produces exactly one structured artifact. The artifact contains 9 normative fields plus 2 optional timestamp fields (`started_at`, `elapsed_ms`) when populated:

| Field | Type | Notes |
|---|---|---|
| `iteration_index` | int | 0-based foreach iteration index |
| `story_id` | string | Story id from the collection item (empty if unknown) |
| `attempt_number` | int | 1-indexed |
| `outcome` | enum | `resolved`, `failed`, or `cancelled` |
| `conflicted_files` | list[string] | Relative paths the promotion attempt reported as conflicting, refreshed on each re-conflict |
| `resolution_summary` | string | Prose from the skill explaining resolution decisions; empty string if none |
| `error_message` | string \| null | Populated when `outcome != resolved`; `null` otherwise |
| `agent_session_id` | string | Links to the agent execution record for forensic detail |
| `tokens_used` | int | From harness usage report |

##### Limitations

**`disableSkillShellExecution` org-policy limitation** – when the `disableSkillShellExecution` security policy is enabled in `dartclaw.yaml` (or applied via org policy), the merge-resolve skill cannot execute git operations via `!` bang commands. As a result, `merge_resolve` cannot function under that policy. If your deployment has `disableSkillShellExecution: true`, leave `enabled: false` (or omit the `merge_resolve:` block entirely).

**Wrong-but-clean merge** – verification is best-effort. It catches whatever `format`, `analyze`, and `test` can catch – but semantic mistakes that pass all three checks slip through. If the skill produces a resolution that compiles, lints, and passes tests but is logically incorrect, verification will not detect it. Treat `merge_resolve` as a time-saving automation for mechanical conflicts, not as a correctness oracle.

### Inline Loops

Use inline loop blocks in `steps:` when remediation or validation must repeat in-place.

```yaml
steps:
  - id: analyze
    name: Analyze
    prompt: Analyze gaps

  - id: remediation-loop
    name: Remediation Loop
    type: loop
    maxIterations: 3
    onMaxIterations: fail
    exitGate: "re-review.findings_count == 0"
    steps:
      - id: remediate
        name: Remediate
        prompt: Apply fixes
      - id: re-review
        name: Re-review
        prompt: Verify fixes

```

Execution follows authored order: `analyze -> remediation-loop`.

`onMaxIterations` controls what happens when the loop reaches its hard cap before `exitGate` passes:

- `fail` (default): fail the loop. For a top-level loop the run fails, and its error names the loop, any gating-finding counts its `exitGate` reads and the branch that holds the work. Correct the failure on that branch and start a fresh run; `retry` and `resume` are refused. For a nested `foreach` loop this fails that item.
- `fail-and-push`: top-level loops only. As `fail`, but a run that chose [publishing](#publish-choice-and-local-ending) first pushes its branch, without a pull request.
- `continue`: top-level loops only. The workflow advances to the next step, commonly a deterministic verification gate.
- `escalate`: `foreach`/`map`-nested loops only. The item records `needsInput`/blocked and the foreach controller **always** pauses the run for review – both when a still-open dependent needs the blocked item and, topology-independently, when the blocked story is a leaf or the plan has a single story (no dependent anywhere). An escalated exhaustion is an explicit "a human must look" signal, so it never advances-and-digests. The pause reason names the blocked story and reports the residual gating-finding count and the review report path when the loop context carries them.

The push of `fail-and-push` passes the same checks as any publish: [execution surfaces](tasks.md#review-workflow), a
single push URL, and a [pull request base](#pull-request-handoff) that exists on the remote. The run is `failed` whatever
the push does; it never waits for approval. When the push is held for review or refused, the error gives the held paths
or the cause, and the branch stays local. A run that ends locally, an `--inline` run included, pushes nothing.
`workflow.cleanup.delete_remote_branch_on_failure: true` deletes the branch pushed here from the remote again, while the
local branch stays. It only deletes branches the run created (`dartclaw/…`), never a `BRANCH` of yours that it pushed.

A task that ends `cancelled` (run teardown) is treated as interrupted, not failed, at every scope while the run is still running: a plain step or top-level loop body pauses the run at its checkpoint, a `foreach`-nested loop or direct foreach child leaves its iteration unsettled and pauses after in-flight siblings drain, a `map` item settles in no index set, and a parallel-group member pauses the run even when sibling branches genuinely failed (their restart state is kept). The run does not transition to `failed` and worktrees are not cleaned up for a teardown. `dartclaw workflow resume` re-runs the interrupted step from its persisted checkpoint (loop cursor, completed-sub-step set, or unsettled item). `onFailure: retry|continue` and `onError: continue` never act on a teardown-cancelled task – retrying or continuing would dispatch new work mid-teardown.

After a server crash, a task left `running` becomes `interrupted`. A running workflow with such a child pauses
before recovery can repeat the step. A workflow also pauses if an ordinary step ended before the workflow
saved its outcome. Check for external changes and surviving workers before resuming. Queued attempts that
never started are cancelled before the workflow schedules replacements from its saved checkpoint.

Connected `workflow pause` holds the checkpoint, cancels this run's queued and running agent tasks and waits for a
running `bash` step to finish. Pause success confirms those executions have stopped, so you can edit the inline
checkout or shared worktree. A failed pause names the tasks whose stops DartClaw could not confirm. This includes host providers whose helpers can outlive the managed
process. Send a fresh resume request after pause succeeds or the same server confirms a later container teardown.
Restarting the server leaves an unconfirmed hold blocked. A recovered run with task history cannot establish a
connected checkout handoff. Resume preserves the checkout, completed steps
and settled items, and starts only interrupted work with fresh task IDs. In standalone mode, wait for the owner
process to exit before editing.

### Skill-Aware Steps

Add `skill:` when a step should lean on a provider-visible native skill.

- If the step also has a prompt, the skill instruction is prefixed before the prompt.
- If the step has no prompt, the skill activation line is still a valid body; declared inputs and workflow variables are rendered through the normal auto-framing path.
- Skill references are validated at workflow-run preflight against the selected provider's visible skill list. The YAML can load before a provider is installed; a missing skill fails the run before any step dispatches. For a `dartclaw:<skill>` reference preflight checks the `dartclaw` plugin instead: installed, enabled, at DartClaw's version and with a skill of that name ([The plugin check](andthen-skills.md#the-plugin-check)).
- Checking third-party skills can run a separate model request before the first step enters the queue. DartClaw allows up to two minutes for that request and 15 seconds per local authentication or plugin check.
- To catch an unresolvable skill ref (e.g. a typo) *before* running, use `dartclaw workflow validate <file> --skills`. It probes each step's provider for the referenced skill and reports unresolvable refs as warnings (step id + skill + provider). For a `dartclaw:` skill the warning is the failed plugin check, with the commands that fix it, or the skills the plugin has when it has none of that name. The probe is opt-in and best-effort: it never changes the structural verdict or exit code, and it degrades to an informational note when the provider CLI is missing or the probe fails. See the [CLI reference](cli-reference.md#workflow-validate).

`SKILL.md` frontmatter is not a workflow configuration surface. DartClaw does not read third-party skill metadata, and built-in workflow prompts and output schemas are authored directly in workflow YAML:

```yaml
- id: quick-review
  name: Quick Review
  skill: andthen:review
  inputs: [spec_path, story_result]
  outputs:
    quick_review_summary:
      format: text
    quick_review_findings_count:
      format: json
      schema: non_negative_integer
```

At runtime the provider loads the skill body through its own native skill mechanism. DartClaw only adds the provider-specific activation line and passes the authored prompt, inputs, variables, and output contract to the step.

For the workflows DartClaw ships, per-step prompts and output schemas are now inlined explicitly in the workflow YAML rather than relying on skill frontmatter defaults, so the resolved behavior is visible without inspecting each skill's `SKILL.md`.

#### Auto-Framed Context Inputs

After template substitution and before the schema-driven output contract is appended, the engine auto-appends `<key>\n{resolved value}\n</key>` blocks for every step `inputs` entry and workflow-level `variables:` entry that the authored prompt does **not** already reference. Detection rules:

- **Tag detection** – if the prompt already contains `<key` (any attribute), the key is left alone.
- **Reference detection** – if the template prompt contains `{{context.key}}` or `{{KEY}}`, the key is left alone.
- Tag names normalize `.` → `_`, so a dotted context key like `plan-review.findings_count` becomes `<plan-review_findings_count>…</plan-review_findings_count>`. An author using the normalized form in the prompt body also suppresses injection.

Before (hand-wrapped):

```yaml
prompt: |
  Review the plan.

  <prd>
  {{context.prd}}
  </prd>

  <plan>
  {{context.plan}}
  </plan>
```

After (let the engine frame):

```yaml
prompt: "Review the plan."
inputs: [prd, plan]
```

To opt a single step out:

```yaml
- id: custom-step
  auto_frame_context: false
  prompt: "…"
```

**Interaction summary** – what the agent actually sees depending on how the step is authored. The first four rows cover prompt-authoring combinations and flow directly from the Detection rules above. The last two rows cover skill-only steps, where the prompt body is either the provider-native skill activation line alone or that line plus a markdown summary of declared `inputs`:

| Authoring choice | What the agent sees |
|---|---|
| `inputs: [plan]` + prompt references `{{context.plan}}` | Value interpolated inline; no extra `<plan>` block appended |
| `inputs: [plan]` + prompt contains `<plan>…</plan>` by hand | Manual block preserved; no auto-frame added |
| `inputs: [plan]` + prompt never mentions `plan` | `<plan>\n{value}\n</plan>` auto-appended after the prompt body |
| `inputs: [plan]` + `auto_frame_context: false` + no reference | Value not rendered – dependency is declared but silent |
| `skill: foo` + no `prompt:` + inputs declared | Markdown `## Pretty Name` summary of each `inputs` entry follows the skill activation line; auto-framing skips those keys to avoid duplication (workflow `variables:` are still auto-framed) |
| `skill: foo` + no `prompt:` + no inputs | The skill activation line is the prompt body; workflow `variables:` are still auto-framed |

### Exit Gates

Loops use `exitGate` to decide when to stop.

- `exitGate` uses the same simple comparison syntax as other gate expressions.
- `maxIterations` is always a hard circuit breaker.
- A closing cleanup, summary, or handoff step goes after the loop, as an ordinary step.

### Step-Level `entryGate` (Skip When False)

Any step – not just loop bodies – can declare an `entryGate`. When the expression evaluates false the executor **skips** the step (fires a `StepSkippedEvent`, advances the cursor) and continues. One exception: a `foreach` controller's own `entryGate` is not evaluated – put it on the controller's first per-item step instead. `entryGate` skips; it never pauses. To pause the run on a condition, put an `entryGate`-guarded `type: approval` step ahead of the step you want to hold.

```yaml
- id: plan-review
  skill: andthen:review
  entryGate: "plan_source == synthesized"   # skip when upstream reused an existing plan
  ...
```

Gate syntax accepts both bare-key (`prd != null`) and dotted-output (`plan-review.findings_count > 0`) references. The grammar is two-level **OR-of-AND**: split on `||` into OR groups, split each group on `&&`, then evaluate leaf comparisons; `&&` binds tighter than `||`. Parentheses, NOT, and deeper nesting are not supported. Null-literal comparisons are supported: missing keys and empty values are considered null, so `prd != null` evaluates true only when an actual path string is present. Lists, maps, nulls, and empty strings can also be checked with unary `isEmpty` / `isNotEmpty`.

Examples:

```yaml
# AND-only: all conditions must hold
entryGate: "plan_source == synthesized && plan-review.findings_count == 0"

# OR-of-AND: either group satisfies
entryGate: "plan_source == synthesized || plan-review.gating_findings_count > 0"

# Empty-list check without relying on string conversion
entryGate: "story_specs.items isEmpty"
```

Typical uses: reuse-existing branches (skip a review step when the upstream artifact was reused), conditional remediation (only run when findings > 0), and feature-flagged steps.

### Step Defaults

Use `stepDefaults` to apply pattern-based defaults without repeating configuration on every step.

```yaml
stepDefaults:
  - match: "review*"
    model: claude-opus-5
  - match: "*"
    provider: claude
```

The first match wins. Explicit per-step values still override defaults.

### Inspecting Resolved Workflows

`dartclaw workflow show <name>` prints the authored YAML of the definition that `workflow run` starts with the same `--project` and `--var` values. `--var PROJECT=<id>` selects the project just as it does for `run`. With neither, a server uses the default project, and `--standalone` uses no project's own definition, because such a run works in the current checkout: `{{PROJECT}}` then shows `_local`. In or inside the data directory there is no local repository to work in, so a standalone run uses the default project too. A project that does not exist is refused with the message `run` gives.

Add `--resolved` to emit the merged form: `stepDefaults` applied, each `--var` value substituted in the prompts, and every agent step's provider, model and effort filled in, for steps inside a `foreach`, loop or parallel group too. Role aliases such as `@executor` are replaced by what the config sets for the role. `{{PROJECT}}` takes the run's project; any other `{{VAR}}` without a `--var` value stays as written. The emitted YAML round-trips through the parser, so it is itself a valid workflow definition:

```bash
dartclaw workflow show implement-plan --resolved
dartclaw workflow show implement-plan --resolved --step plan-review
dartclaw workflow show implement-plan --resolved --var FEATURE=dev/specs/checkout
dartclaw workflow show implement-plan --resolved --json        # each value with its source
dartclaw workflow show implement-plan --standalone              # bypass the server
dartclaw workflow show implement-plan --project my-app          # the definition that project's runs use
```

`--json` prints the YAML under `yaml` and the definition's origin under `definition`: `source` is `project`, `instance` or `builtIn`, and `path` is the file, or `null` for a built-in read from the binary. With `--resolved` it adds `steps`, one entry per agent step:

```json
{
  "yaml": "...",
  "definition": { "name": "implement-plan", "source": "project", "project": "my-app", "path": "/src/my-app/workflows/implement-plan.yaml" },
  "stepValues": "configured",
  "steps": [
    {
      "id": "implement",
      "name": "Implement Story",
      "provider": { "value": "codex", "source": "roleDefault", "role": "executor" },
      "model": { "value": "gpt-5.6-sol", "source": "roleDefault", "role": "executor" },
      "effort": { "value": null, "source": "providerDefault" }
    }
  ]
}
```

| `source` | The value comes from |
|---|---|
| `step` | The step's own field |
| `stepDefault` | The first matching `stepDefaults` entry |
| `roleDefault` | `workflow.defaults.<role>`. `role` names the role that supplied it, which is `workflow` when the role the step asks for leaves the value unset |
| `providerDefault` | `agent.provider`, `agent.model` or `agent.effort`. `agent.model` applies only to a step on `agent.provider`. A `null` value leaves the choice to the harness |

A step with `continueSession` runs on the provider set for the step that opened the session, whatever its own fields say. Its `provider` then carries `fromStep` with that step's id, and `source` says where that step got the value.

Provider, model and effort are the configured values, not what a harness reported using; `stepValues: "configured"` and the comment at the top of the resolved YAML say so. A server reads `workflow.defaults.*` at startup and keeps them until restart, so a connected `show` reports the values its next run uses, not a later config edit. `--standalone` reads the config on every call. For the values recorded on an executed step's task, read its entry in `dartclaw workflow status <run-id> --json`, where `model` or `effort` is `null` when the step left it to `agent.model`, `agent.effort` or the harness.

`show` spawns no provider process, takes no standalone lease and does not probe provider skill availability. Install AndThen or any other referenced skill provider-side before running workflows that reference those skills. Missing refs are reported by the run preflight before step dispatch.

---

## Workflow Triggers

A workflow run is an authored definition plus a set of variable values. DartClaw exposes three server-backed ways to
start one: the agent-facing `workflow_run` tool, the web UI launch forms, and the GitHub pull-request webhook. All three
converge on the same workflow service. A fourth, server-free path – the [standalone CLI](#standalone-cli-zero-server) –
runs the engine in-process for local and CI use.

### Where definitions come from

A workflow name resolves in this order, for every trigger:

1. **The run's project** – a YAML in `<project directory>/workflows/` of a project configured under `projects:`. It applies only to runs bound to that project: the project named at start (`--project`, the API's `project`, the form's project picker), else the `PROJECT` variable, else the default project. A standalone run that names no project works in the current checkout, so it uses no project's own definition, whichever checkout that is.
2. **The instance** – a YAML in `<data_dir>/workflows/custom/`. It applies to every run and replaces a built-in of the same name.
3. **Built-in** – `implement-plan`, the one definition built into DartClaw, read from the binary, or from the checkout when DartClaw runs from one. Nothing is copied to the data directory.

Versions before 0.32 kept copies of the built-ins in `<data_dir>/workflows/built-in/`. That directory is no longer read, and the first command that loads definitions says so once. To keep an edit you made there, move the file to a project's `workflows/` or to `<data_dir>/workflows/custom/`. The directory can then be deleted.

So a project that keeps its own `implement-plan.yaml` gets that file for its runs while other projects keep the built-in. A name only one project declares cannot be started for another project. `dartclaw workflow list` and the Workflows page show a project's own definition as a separate entry labelled with the project.

A project's own definition that fails to load stops every start and `workflow show` of that name for that project. The error names the file and what is wrong with it, and neither the instance's definition nor the built-in runs in its place. The same holds when an edit breaks a definition that loaded before. A file whose YAML cannot be parsed declares no name, so its file name stands in for it: name the file after its workflow. Fix or remove the file and try again; no restart is needed. Other projects are unaffected. An instance definition that fails to load does not stop a start: a server keeps the version it loaded before a bad edit, and otherwise the built-in of the same name is used.

#### Starting points

`code-review` and `propose-improvements` are starting points: definitions you copy and own, not built-ins. Until you copy one, starting it fails as an unknown workflow. The files are in the DartClaw repository under [`plugin/workflows/`](../../plugin/workflows/). Copy one from a checkout of the version you run, then commit it:

```bash
mkdir -p <project directory>/workflows
cp <dartclaw checkout>/plugin/workflows/code-review.yaml <project directory>/workflows/
```

The copy applies to that project's runs. For a run without a project configured under `projects:`, such as a standalone run in the current checkout, copy the file to `<data_dir>/workflows/custom/` instead. A running server finds a new file at its next restart.

The directory of a `remote:` project is DartClaw's clone, `<data_dir>/projects/<id>/`. DartClaw fetches there without updating the checked-out files, so once the definition is pushed, run `git pull` in the clone and restart.

The [`dartclaw:workflow` skill](#write-and-update-your-own-workflow-with-the-skill) can write the copy for you, with the changes you ask for.

### Write and update your own workflow with the skill

The `dartclaw:workflow` skill writes the definition file for you. It comes with the `dartclaw` plugin, so [install the plugin](andthen-skills.md#install) in Claude Code or Codex first. The skill also needs `dartclaw` or `dartclaw-workflow` on your `PATH`, because it takes the schema and the validation from the DartClaw you have installed. Call it in the checkout the workflow is for, as `/dartclaw:workflow <request>` in Claude Code or `$dartclaw:workflow <request>` in Codex:

```text
/dartclaw:workflow run dart test and have an agent fix failures, at most three rounds
```

The request can be:

- a description of the workflow you want
- a [starting point](#starting-points) to copy, with or without changes; ask what you can start from to see the list
- a variation of `implement-plan`, such as an extra check before the pull request
- an existing definition to change, or to bring up to the current schema; the skill rewrites that file and shows the diff
- a definition to validate only; nothing is written

It writes one file and never starts a run. Its reply names the file and the command that runs it. It asks about what the request leaves open; with `--auto` in the request it takes its own recommendation and says which.

Where the file goes depends on the checkout:

| Checkout | File | Takes effect |
|---|---|---|
| Set up by `dartclaw init --workflow` (`.dartclaw/dartclaw.yaml` with `data_dir: .`) | `.dartclaw/workflows/custom/<name>.yaml` | With the next `--standalone` command |
| No `.dartclaw/dartclaw.yaml` | `<checkout>/workflows/<name>.yaml` | Only for a project configured under `projects:`. A server finds a new file when it starts |

In any other layout the skill asks where to write. `propose-improvements` runs only on a server, so move it to `workflows/` in a configured project if the skill wrote it to `.dartclaw/workflows/custom/`. For a `remote:` project, get the file into DartClaw's clone as described in [Starting points](#starting-points).

A variation that keeps the name `implement-plan` replaces the built-in for the runs that find your file ([Where definitions come from](#where-definitions-come-from)), and your file does not follow the built-in when you upgrade DartClaw. Under a new name, both stay available.

**Validation.** The skill runs `dartclaw workflow validate` on the file and corrects it, at most three times. If the last run still reports errors, the reply quotes them and says the definition is not usable. The file stays where it is, so fix or remove it: a start of that name fails, except that the built-in of the same name runs when the file is in `workflows/custom/`. Validation has two limits:

- It does not check that the skills the definition names are installed. The run does that before its first step, and [`workflow validate --skills`](cli-reference.md#workflow-validate) does it on request.
- It does not make a `bash` step safe. A [`bash` step](workflows-reference.md#bash-steps) is trusted code: it runs on the host with the permissions of the user that runs DartClaw. The reply shows the full script of each `bash` step the skill wrote or changed. Read it before you start the workflow.

### Standalone CLI (zero-server)

You can run a workflow from the command line without standing up the full server. This is the lowest-friction path for trying workflows, local iteration, and CI.

Standalone execution requires no PostgreSQL service, SQLite library, or database connection settings. Both
`dartclaw-workflow` and `dartclaw workflow --standalone` keep execution records in
`<data_dir>/standalone/execution.json`, with sessions, turn recovery and KV state beside it. Related task and
execution changes commit together through a locked, atomic checkpoint replacement. Invalid checkpoints refuse to
open and are never replaced with empty state.

Run, status, runs, pause, resume, retry and cancel use that same file store. A running standalone owner observes persisted
pause/cancel status from a separate CLI process every 250 ms. It then ends an agent step's turn and exits. A running
`bash` step finishes first, or reaches its `timeout`, and only then does the owner exit. In both cases the step's result
is not recorded. `resume` starts the interrupted step over and keeps completed `foreach` items and child steps.
In a [parallel group](#parallel-steps), each step with a saved result keeps its outputs and counts once toward the
token budget. For example, if the owner dies after saving `plan-review` while `architecture-review` is running,
only `architecture-review` starts over. A step that wrote a file or called an external service before the owner
saved its result can repeat that action. Make those actions safe to repeat.

Connected commands continue to use the server's PostgreSQL state, so the two stores stay separate: `workflow runs --standalone` lists the file store without a server, and connected `workflow runs` never lists standalone runs. Existing SQLite or PostgreSQL histories are left untouched and are not imported.
Workflow definitions and run artifacts keep their existing `<data_dir>/workflows/` locations. Back up the whole
data directory with the standalone processes stopped.

Only one standalone execution process may own a data directory at a time. Parallel steps within its workflow remain
supported, and separate CLI processes can still inspect, pause or cancel it. A second execution command refuses
while the owner is active, naming its process and run. Standalone startup never recovers other runs automatically.

`workflow status <run-id> --standalone --json` reports the owner: `owner.active` says whether a process holds the data
directory, `owner.pid` and `owner.runId` say which one and what it runs. A run that is `running` with `owner.active`
`false` lost its owner. One `workflow resume <run-id> --standalone` continues it at the interrupted step and keeps the
steps and `foreach` items that had settled. The command first ends the agent processes the dead owner left running on
Linux and macOS, so they stop writing to the checkout. It does not end a `bash` step's processes, or an agent in a
container. The interrupted step starts over, and edits it had already made stay in its checkout.

```bash
dartclaw init --workflow      # write a minimal standalone config (data dir: ./.dartclaw)
dartclaw workflow run --standalone implement-plan --var FEATURE=dev/specs/checkout
```

`dev/specs/checkout` is a plan directory: write it with `andthen:plan` and commit it first (see [`implement-plan`](#implement-plan--run-a-plan-or-one-story)).

`dartclaw init --workflow` asks for the provider, auth method, agent model and config folder. When the enabled content guard uses Codex, the wizard asks for a guard model unless one is already saved. To script setup, pass `--non-interactive`, `--provider`, `--auth-claude`/`--auth-codex`, and `--model-claude`/`--model-codex`. For an enabled Codex guard without a saved model, also pass `--content-guard-model`. Use `--no-content-guard` to disable the guard. On completion, setup prints the `workflow run --standalone` command for your config location.

`--standalone` builds the workflow engine in the current process — on the same composition root `dartclaw serve` uses, assembled headlessly — and bypasses any running server, without starting the HTTP server. Execution capacity is provisioned only for the providers the definition actually references, so an unreferenced logged-out provider does not block the run. It still uses the same `WorkflowService.start(...)` lifecycle as connected runs, so the resolved approval policy is persisted on the run and honored after resume. Without `--config`, standalone workflow commands first look for `.dartclaw/dartclaw.yaml` in the current directory, which is the path written by `dartclaw init --workflow`; pass `--config <path>/dartclaw.yaml` or set `DARTCLAW_CONFIG` only for custom locations. Put instance custom definitions in `<data_dir>/workflows/custom/` and run them by name. Files directly under the legacy `<data_dir>/workflows/` drop path still load for one release with a deprecation warning that names `workflows/custom/`. Built-in definitions referencing `andthen:*` skills still require AndThen installed for the selected provider, and `dartclaw:*` skills the `dartclaw` plugin; a missing skill or plugin is reported by the run preflight before any step dispatches.

Standalone runtime commands append diagnostics, including warnings, to `logging.file` or `<data_dir>/logs/workflow.log` when unset. The file receives records at `logging.level`, which defaults to `INFO`. The terminal shows workflow progress, command errors, and runtime records at `SEVERE` or above.

Standalone mode composes workflow infrastructure only: task, session and turn persistence, provider execution, skills, guards and repository operations. Its executor leaves unrelated queued tasks untouched. It does not initialize DartClaw personal-memory services, run memory preflight or indexing, expose memory tools, or add memory retrieval hints to prompts. Existing personal-memory data is left untouched, even when invalid. Provider-native tools, installed plugins and project instructions remain available.

A standalone run publishes like a connected one: it pushes the branch and, under `pr.strategy: github-pr`, opens the pull request through the GitHub REST API with the project's `github-token` credential. A publish whose workflow hands off a pull request (`gitStrategy.publish.pullRequest`) under `github-pr` fails when it ends without one, as it does for a project whose checkout's `origin` is not a `github.com` repository, so an unattended run never exits 0 with its pull request missing.

`resume`, `cancel`, `pause`, and `retry` accept the same `--standalone` (with `--force`), reaching the engine through the same headless composition and the same `WorkflowService` the server uses. `cancel` and `pause` only transition persisted run state, so they configure no provider capacity and start no provider process. This closes the zero-server loop: when a `workflow run --standalone` pauses at an `approval` step, `dartclaw workflow resume <run-id> --standalone` drives it forward to completion without ever starting `dartclaw serve`, and `dartclaw workflow cancel <run-id> --standalone --feedback "…"` records a rejection. Invalid-state attempts (retrying a non-`failed` run, resuming a finished one) surface the engine guard as a clean message + non-zero exit. A `running` run left by a killed process waits until you resume it. See the [CLI reference](cli-reference.md#workflow-resume) for the full command surface.

An [execution-surface hold](#workflow-owned-git-lifecycle) during promotion or publish requires connected mode for in-run approval.
Standalone prints the held operation, branch and paths and exits 2 when it reaches the hold. `workflow status --standalone`
shows the same recovery guidance. Standalone `resume` refuses the hold. Review the work in the workflow repository,
using `git worktree list` to find its checkout. Save your commits and pending changes before cancelling, because
cleanup can remove workflow branches and worktrees. You can finish the reviewed Git operation manually or start a fresh
connected run. The server uses a separate run store and cannot resume the standalone run.

`--inline` runs any definition on the **current branch** with no workflow-owned integration branch, worktree, or merge-back – it overrides the definition's git strategy (`integrationBranch: false` + `worktree: inline`) at run time, and [ends locally](#publish-choice-and-local-ending): it pushes nothing, and a project with a `remote` refuses it. It applies identically in standalone and connected mode through the single `WorkflowService.start(...)` seam, so you no longer need a duplicate `*-inline` definition just to flip git behavior. Multi-story inline runs (e.g. `implement-plan --inline` on a plan directory) execute stories one at a time in the shared checkout – concurrency is clamped to 1 automatically. `--inline` is orthogonal to `--allow-dirty-localpath`: it changes git strategy only and does not relax the dirty-tree guard. See [CLI operations](cli-operations.md#inline-runs---inline) for examples.

### Agent workflow tools

In chat, ask the agent to list available workflows or start a named definition with its required variables. The agent
calls `workflow_list` and `workflow_run`; required-variable validation and the returned run location come from the same
workflow service used by the API and web forms. See [Web UI and API](web-ui-and-api.md#orchestration-and-content-mcp-tools)
for the schemas.

A run started by a channel turn inherits its admitting allowlist row. When that row has `domains`, the steps
read as that reader, cannot use owner memory, and run `context_research` with shared scope. Work that a step starts
inherits the same row. [Channel readers](context-engine.md#channel-members)

A run started from chat posts its started, awaiting-approval and finished or failed messages back to where it was
started, using its original thread or plain messages in the original unthreaded conversation. A refusal at delivery
produces no post or edit on another route. If the original agent, provider, execution policy or workspace
changes, the run stays available for inspection and cannot continue or send notices through that binding.
The same refusal applies to old channel runs without evidence of the original binding.
A run started anywhere else (the web form, the API, the CLI, a schedule) posts to the channel named by
`workflow.chat_notifications`, one thread per run, or nowhere when that block is not set. See
[Workflow run notifications](configuration.md#workflow-run-notifications).

### Approving from chat

`workflow_status` and the run action tools use the current admitted conversation to find a chat-started run.
Actions also require a live admin sender. A workflow step inherits its original Reader and may check status within
that scope.

A threaded awaiting-approval post on Google Chat or Slack carries **Approve** and **Reject** buttons. Approve resumes
the run. Reject cancels it. Use the run page or API to cancel with feedback.
After changing or removing a configured run destination, buttons on its previous posts are refused on restart. A gate that names a `revise` step (see [Request changes](#request-changes)) adds a third button, **Request changes**: on Slack it opens a modal and on Google Chat a dialog with a feedback field, and only an admin sender gets the form. A click must match the bound post and route. Only a sender listed
under `governance.admin_senders` can resolve an approval. A refusal leaves the buttons in place. Slack sends an
ephemeral reply and Google Chat receives a click response addressed privately to the clicker. An
empty `admin_senders` list lets every sender resolve an approval (recorded as `channel`, not `admin`), which in a group
channel means every member can approve or reject runs, so list the approvers before you rely on buttons in a shared space. See
[Governance](governance.md#admin-senders). Each button works once: after a resolution, from any surface, the post is
edited to say who resolved it and when ("Approved by Ana at 14:05 UTC"), and a run that ends with the approval
unresolved (an approval timeout) edits it to "No longer pending". WhatsApp and Signal posts have no buttons.

The agent can do the same from a chat turn with `workflow_resume`, `workflow_cancel` and `workflow_request_changes` (all take `run_id`; cancel also
takes an optional `feedback`, request changes a required one) and read a run's state with `workflow_status`. The write tools need a live chat turn from an
admin sender, so they are refused in web chat, scheduled turns, any call with the shared gateway token and the turns of a task or
workflow step (even one an admin started: an approval gate is for a human, never the agent resolving its own work), and a bound
agent has them only if its `tools` list names them. Resolving from the run page or the HTTP API needs no admin sender.
Every resolution from a button, a tool or the web is written to the audit log (guard `RunApprovalGate`).

### Request changes

Where a gate names a `revise` step, a reviewer who finds the plan weak can ask for changes instead of rejecting the run: the run goes back to that step with the feedback, runs the steps after it, and pauses at the same gate again, up to the gate's `maxRevisions` (default 3). Every step completed before the `revise` step is kept. The run page shows one feedback field beside Approve and Reject: Request changes requires it, and Reject records it as the optional reason; Slack opens a modal and Google Chat a dialog from the post's **Request changes** button; WhatsApp and Signal use the `workflow_request_changes` tool; `POST /api/workflows/runs/<id>/request-changes` takes `{"feedback": "..."}`. At the limit the post and the page say so and offer only Approve and Reject. No built-in workflow has a gate; add one to a custom workflow (see [`approval` Steps](workflows-reference.md#approval-steps) for the YAML).

Every round of a gate is kept. Each approve, reject and request for changes is stored as one
[review feedback](tasks.md#review-feedback) row with who resolved it, the run, the step, the gate's revision round and
the trimmed feedback, whether it came from the run page, the API, the CLI, a chat button or an agent tool. A
resolution from the run page, the HTTP API or the connected CLI records resolver `admin` with surface `web`. A Slack or
Google Chat button records its channel and sender, as `admin` when a non-empty `governance.admin_senders` lists the
sender and as `channel` otherwise. `workflow_resume`, `workflow_cancel` and `workflow_request_changes` record an
`agent` row with the chat turn's channel and sender, and a `workflow.approvals` policy approval (`auto`) records
`system`. An approval timeout and a standalone (`--standalone`) run keep none. `<step>.approval.feedback` holds only the
latest round, so read every round with `dartclaw feedback list --run <id>`. The row is written with the gate's update:
if it cannot be written, the resolution does not take effect and the gate stays pending with its timeout.

### Web launch forms

The web UI's **Workflows** page (`/workflows`, in the rail's **Work** group) lists the loaded definitions and renders a launch form for each; runs themselves are listed on the runs list (`/runs`). Forms collect the workflow's declared variables (text inputs for free-form fields, project pickers for variables that resolve to a known project) and submit via HTMX.

Two server endpoints back the form:

| Endpoint | Body | When to use |
|----------|------|-------------|
| `POST /api/workflows/run-form` | `application/x-www-form-urlencoded` | HTMX form submission from the web UI |
| `POST /api/workflows/run` | JSON: `{"definition": "<name>", "variables": {...}, "project": "<id>"}` | Scripted invocation (curl, CI, automation) |

Both return `{"ok": true, "runId": "<id>"}` on success and render the same per-definition error chip on failure. The HTMX form targets a definition-scoped error region so a validation failure does not reload the page.

If the workflow definition declares a `PROJECT` variable and the form does not supply one, the request is rejected at the validation stage – pick a project in the form, pass `project: <id>` in JSON, or set a default value in the definition's `variables:` block.

### GitHub pull-request webhook

When `github.enabled: true` is set in `dartclaw.yaml`, the server mounts a webhook handler at the configured `github.webhook_path` (default `/webhook/github`). Configure GitHub to POST PR events to that URL and the server will translate them into workflow runs.

**Configure the webhook:**

```yaml
github:
  enabled: true
  webhook_secret: ${GITHUB_WEBHOOK_SECRET}
  webhook_path: /webhook/github
  triggers:
    - event: pull_request
      actions: [opened, synchronize]
      labels: [needs-review]            # optional – empty list means no filter
      workflow: code-review
```

Every trigger must name its `workflow`. When the section is enabled and a trigger lacks it, or there is no trigger, startup stops with an error naming the key. The example starts `code-review`, so the repository's project needs its copy of that [starting point](#starting-points) first; a delivery whose workflow neither the project nor the instance has is answered `404 DEFINITION_NOT_FOUND`.

See the [configuration reference](configuration.md#full-config-reference) for the full field list (the `github:` block).

**HMAC verification:** every inbound request must carry an `x-hub-signature-256: sha256=<digest>` header signed with `github.webhook_secret`. Requests with a missing, malformed, or mismatched signature are rejected with HTTP 403 and emit a failed-auth event for audit.

**Event matching:** only `x-github-event: pull_request` is currently processed; other event types are ignored. The handler checks each entry in `triggers:` in order and dispatches the first trigger whose `event`, `actions`, and `labels` all match the inbound payload. A trigger with an empty `labels:` list matches any label set; otherwise the PR must carry every listed label.

**Variables injected into the workflow run:**

| Variable | Source |
|----------|--------|
| `TARGET` | PR title |
| `PR_NUMBER` | PR number |
| `BRANCH` | PR head ref |
| `BASE_BRANCH` | PR base ref |
| `PROJECT` | Resolved project ID (when the repo maps to a configured project) |
| `REPO` | `owner/name` (set when the workflow does not declare `PROJECT`) |

If the matched workflow declares a `PROJECT` variable and the inbound repository cannot be uniquely mapped to a configured project, the webhook returns HTTP 400 `PROJECT_RESOLUTION_FAILED` without starting a run. If that project's own definition of the workflow [fails to load](#where-definitions-come-from), it returns HTTP 422 and starts no run. If the workflow declares `BRANCH`, or publishes and declares `BASE_BRANCH`, a PR branch name DartClaw does not accept there, for example one with a `#`, returns HTTP 400 `INVALID_INPUT` naming the variable. A start whose preconditions do not hold, for example on a checkout with uncommitted changes, returns HTTP 409 `WORKFLOW_PRECONDITION_FAILED` with the reason. A delivery refused with either can be redelivered once the cause is fixed.

**Duplicate suppression:** the handler refuses to start a second run for the same `(PR number, workflow)` pair while an earlier run is still active. This prevents back-to-back `synchronize` events on a busy PR from stacking parallel runs.

To wire it up end-to-end, expose the server publicly (or via a tunnel for local testing), point a GitHub repository webhook at `https://<host>/webhook/github`, paste the same value into both `github.webhook_secret` and the repository's webhook secret field, and pick `application/json` as the content type.

---

## Shipped Workflows as Worked Examples

`implement-plan` is built in. `code-review` and `propose-improvements` are [starting points](#starting-points): their sections describe the file as shipped, and your copy may differ.

### Project Check Gates

Commit executable scripts at `.dartclaw/checks/fast` and `.dartclaw/checks/full` to opt in to either tier. `implement-plan` and `code-review` run each script from the step's workspace root, which is the project checkout or a workflow worktree. Exit 0 passes. A missing script records a skip unless the implementation workflow has already taken over the full tier. A script without execute permission fails with its path in the error.

Have scripts print failures only. The Bash runner keeps the first 64 KB of stdout and of stderr. Scripts must set any variables they need beyond `security.bash_step.env_allowlist`. The workflows allow 30 minutes for `fast` and 120 minutes for `full`.

| Workflow | Gate placement |
|----------|----------------|
| `implement-plan` | `fast` after each story is implemented and before promotion. `full` on the merged branch after remediation and before `ship`. |
| `code-review` | `full` after remediation. |

On failure, `andthen:triage --auto` receives stdout and stderr as untrusted data and the workflow reruns the script. Each rerun requires an executable script and exit 0. The workflow attempts up to three repairs. A story check that still fails holds for approval. A failing end check stops the run before publishing. A timeout or runner error (`exitCode: -1`) goes directly to the applicable hold or failure.

These workflows require host task execution. When tasks resolve to container execution, skill preflight rejects every skill reference before any step runs, because container steps carry no skills. To run these workflows on a deployment with isolation enabled, set `tasks.execution: host`. See [AndThen skill availability](andthen-skills.md#user-scope-plugins).

`implement-plan` passes `--no-full-tier` to `andthen:exec-plan` only when the Bash probe sees an executable full check. If the script the probe found is missing at the end gate, the gate fails and triage can restore it. These runs require a successful full check before shipping. A probe that cannot run fails the workflow.

Each run keeps the workflow definition it started with. If an older run skipped verification unexpectedly, start a fresh run to use the current check-gate definition.

`dartclaw init --workflow` includes the following entries in a new `.dartclaw/.gitignore`. Add both to an existing allowlist before committing the scripts so Git carries them into new worktrees.

```gitignore
!checks/
!checks/**
```

### `implement-plan` – Run a Plan or One Story

Implements an AndThen plan that already exists, or one story of it, then reviews and checks the result, and publishes it or leaves it on your branch. `andthen:plan` writes the plan: run it on a PRD, a requirements file or a description, and it leaves a directory holding `plan.json` and one spec per story. Commit that directory to the branch the run starts from, because the steps work in worktrees cut from it. That is `BRANCH`, else the project's `branch:`, or the checked-out branch for a `localPath` project that sets none and a standalone run with no registered project. A server run on a project with a remote starts from `origin/<branch>`, so push the commit too.

`FEATURE` selects what runs:

```bash
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout                 # every open story of the plan
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout/s02-payment.md  # one story
```

`PROJECT`, `BRANCH` and `BASE_BRANCH` are optional. `BRANCH` is where the work starts from, and `BASE_BRANCH` the branch the pull request targets (default: the project's default branch, see [Pull request base](#pull-request-handoff)). `MAX_PARALLEL` caps how many stories run at once (default 2). `PUBLISH` decides whether the run publishes (default `auto`, see below).

**Input.** The first step, `discover-plan-state`, runs `dartclaw:discover-andthen-plan`. It is the only step that judges the input, and it emits five values:

| Output | Plan directory | Story spec |
|---|---|---|
| `plan` | the plan's `plan.json` | the `plan.json` the spec's `**Plan**:` header names |
| `prd` | the document the plan's `prd` names, empty when it names none | the same |
| `story_specs` | the stories to run, each with its `id`, `spec_path` and `dependencies` | that one story, with no dependencies |
| `run_scope` | `plan` | `story` |
| `review_target` | the `plan.json` | the story's spec |

A plan start leaves out `done` and `skipped` stories. A `done` dependency counts as satisfied. When no story is left to run, `story_specs` is empty, no story step runs, and the run continues with the plan-level steps. A story start on a `done` story does the same.

Discovery refuses anything else, which fails the run before any story starts. The reason names the path or story and ends "implement-plan accepts the directory of an AndThen plan or the spec file of one story in it." It refuses:

- free text, a PRD or another document that is not a story's spec, a `plan.json` file (pass its directory), and a path that does not exist or lies outside the project
- a directory without a readable `plan.json`, or a plan whose `prd` names a missing file
- a plan with a story to run that has no spec yet; `andthen:plan` writes it
- a plan with a story to run that depends on a `skipped` one, directly or through others: edit its `dependsOn`, or reopen the skipped story
- a story's spec that no story of its plan names, a `skipped` story, and a story with a dependency that is not `done`

**Steps.**

1. `discover-plan-state` checks `FEATURE` as above.
2. `check-gate-probe` looks for an executable `.dartclaw/checks/full`, so each story can leave the full checks to the end of the run (see [Project Check Gates](#project-check-gates)).
3. `story-pipeline` runs `implement` (`andthen:exec-plan`), `fast-check` and `fast-check-fix-loop` for each story, in dependency order.
4. `plan-review` and `architecture-review` run side by side on everything the branch changed, judged against `review_target`. `plan-review` calls `andthen:review` with no `--mode`, so the review picks its own lenses: code, gap, security when its trigger fires, and outcome when a PRD governs the target.
5. `remediation-loop` runs only when a review reports gating findings, up to 3 times. `remediate` fixes the `plan-review` report and `remediate-architecture` the `architecture-review` report, each only while its own review gates. Then `re-review` and `re-architecture-review` review again. The loop ends when both report 0 gating findings; findings still open after the third pass fail the run (see below).
6. `full-check` and `full-check-fix-loop` run the project's full check on the finished branch.
7. `ship` runs `andthen:ship --auto --no-push` on the plan with `BASE_BRANCH` as the pull request's base, only when the run publishes. It commits the close-out, removes the plan's files once every story is `done` or `skipped`, and writes the [pull request handoff](#pull-request-handoff).

**Publish or end locally.** `PUBLISH` decides how the run ends, and the run context records the result as `publish.choice`:

| `PUBLISH` | Plan directory | Story spec |
|---|---|---|
| `auto` (default) | publishes | ends locally; publishes on a project with a `remote` |
| `true` | publishes | publishes |
| `false` | ends locally | ends locally |

```bash
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout --var PUBLISH=false
```

A run that publishes pushes its branch after `ship` and, under `pr.strategy: github-pr`, opens the pull request `ship` prepared against `BASE_BRANCH`. A base the remote does not have, or a handoff `ship` wrote for another base, [fails the run before the push](#pull-request-handoff). A [local ending](#publish-choice-and-local-ending) skips `ship`, so the plan's files stay, and moves the branch the run started from forward to the finished work. A project with a `remote` only publishes: `PUBLISH=false` fails the run there right after `discover-plan-state`, before any story starts. An `--inline` run always ends locally, whatever `PUBLISH` says, and is refused on such a project.

`ship` stops the run while a story the pull request covers is open. When the pull request's base branch does not hold the plan yet, that is every story of the plan. So to publish a single story of a plan that lives on a feature branch and has other open stories, name that branch in `BASE_BRANCH`:

```bash
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout/s02-payment.md \
  --var BRANCH=feat/checkout --var BASE_BRANCH=feat/checkout --var PUBLISH=true
```

Against the default branch, that run does the story's work and then fails at `ship`. The feature branch must be on the remote.

**Publish finished work in a later run.** To publish work that a run ended locally, start `implement-plan` again on the same plan with `PUBLISH=true` and `BRANCH` set to the `publish.branch` that run recorded. `dartclaw workflow status <run-id>` prints it as `Branch:`.

```bash
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout --var BRANCH=main --var PUBLISH=true
```

When every story is `done`, the run implements nothing. Both plan-level reviews, the remediation loop and the full check run again as in a first run, because no run reuses an earlier review. Then `ship` hands off, and one pull request opens with the finished work when the run's project has a `localPath` and `pr.strategy: github-pr` ([example](projects-and-git.md#workflow-owned-promotion-and-publish)). A run with no registered project only pushes the branch.

**When a story fails**, the run stops before `plan-review`. With `MAX_PARALLEL` 1 the stories share one checkout, so no further story starts and the run fails. With a higher value, the default included, each story has its own worktree and stories that do not depend on the failed one still run. Then a story waiting on it holds the run for approval, and with none the run fails. Resume does not clear that hold: cancel the run, resolve the failure and start a fresh one.

**When the reviews do not converge**, gating findings are still open after the third pass and the run fails before `full-check` and `ship`. Its error names `remediation-loop`, the gating findings per review and in total, and the branch that holds the work, which stays in the local repository. A run that publishes also pushes that branch, without a pull request, and the error says whether it was pushed, held for review or refused ([`fail-and-push`](#inline-loops)).

`dartclaw workflow status <run-id> --json`, with `--standalone` for a standalone run, holds what you need to finish by hand under `contextJson.data`:

| Key | Value |
|---|---|
| `plan-review.review_report_path`, `architecture-review.review_report_path` | the latest report of each review |
| `<review>.findings_count`, `<review>.gating_findings_count` | the latest counts, for both reviews |
| `review.reviewed_revision` | the commit the last review read; empty when its checkout held uncommitted changes or Git could not read it, and absent in an `--inline` run |
| `git.final_revision` | the commit the branch pointed at when the run ended, after any push |
| `publish.branch`, else `git.final_branch` | the branch that holds the work; both absent when all of it is on `BRANCH` and nothing was published |

A completed run records the same keys. When the two revisions differ, the branch gained commits after the last review.

`retry` and `resume` are refused. Correct the findings on the branch, then start a new run with that branch as `BRANCH`. It reviews the result again, also when every story is `done`.

Notable patterns:
- **Judge input once**: discovery classifies `FEATURE` and later steps read its outputs, so no other step reads the raw value.
- **File-backed story specs**: `implement` receives `{{map.item.spec_path}}` and reads the spec from its checkout. Every path in `story_specs` must exist on disk, or the discovery step fails.
- **Dependency-aware stories**: `id` and `dependencies` let the `foreach` start ready stories side by side and hold back a story until the stories it depends on are promoted.
- **Inline prompts and schemas**: the definition spells out each step's `prompt:` and `outputs:` in the workflow YAML instead of relying on skill frontmatter.
- **Dedicated workflow workspace**: steps use the workflow workspace's behavior files, not the main interactive workspace.
- **Runtime review reports**: reviews write to `--output-dir "$DARTCLAW_STEP_ARTIFACTS_DIR"`, so reports stay out of the project worktree. [Review Output-Key Convention](#review-output-key-convention) covers how the host finds them.
- **Follow-up draft**: the plan review's non-gating findings become one draft task (see [Follow-Up Draft from Review Findings](#follow-up-draft-from-review-findings)).

Role usage:
- `@workflow`: `discover-plan-state`, `fast-check-triage`, `full-check-triage`, `ship`
- `@executor`: `implement`, `remediate`, `remediate-architecture`
- `@reviewer`: `plan-review`, `architecture-review`, `re-review`, `re-architecture-review`

### `code-review` – Review And Remediate Loop

A review workflow that routes the initial review and re-review directly through `andthen:review`, and loops through remediate → re-review up to 3 iterations only when the initial review reports gating findings. The full project check runs after the remediation loop.

Notable patterns:
- **Inputs-only review prompts**: the workflow passes target identifiers and prior outputs; diff discovery and review method stay inside the review skill.
- **Runtime review reports**: review and re-review reports are written to `$DARTCLAW_STEP_ARTIFACTS_DIR` via AndThen's `--output-dir` flag, and captured by the host from each step's own directory — keeping transient reports out of the worktree and out of the model's path claims.
- **Role-based model defaults**: `stepDefaults` references `@workflow`, `@executor`, and `@reviewer` instead of hardcoding provider/model pairs in YAML.
- **Review routing**: both reviews call `andthen:review` with no `--mode`, so the review picks its own lenses.
- **Bounded remediation**: the remediation loop stops on success or after `maxIterations: 3`.
- **Fixes on `BRANCH`, or beside it**: the fixes are committed to `BRANCH`, or to a branch of the run's own while your checkout is on `BRANCH` ([shared worktree](#workflow-owned-git-lifecycle)). The re-review reads that branch, and `workflow status` and the summary of a standalone run name it as `Branch:`. Merge it yourself.
- **Follow-up draft**: the final review's non-gating findings become one draft task, linked from the run page (see [Follow-Up Draft from Review Findings](#follow-up-draft-from-review-findings)).

Role usage:
- `@reviewer`: `review-code`, `re-review`
- `@executor`: `remediate`, `full-check-triage`

### `propose-improvements` – Improvement Proposals

A propose-only workflow that turns a project's recurring review corrections and failures into one reviewable change per pattern. It is a serve workflow: it needs the hosted PostgreSQL store, so `--standalone` refuses it. See [Improvement Proposals](#improvement-proposals).

Notable patterns:
- **Propose-only by construction**: its one agent step, `propose`, runs `dartclaw:propose-improvements` with `allowedTools: [file_read, improvement_signals]` and `gitStrategy.publish.enabled: false`. The host, not the step, writes every branch, pull request and draft.
- **Read-only project binding**: the `improvement_proposals` output binds the step read-only to `PROJECT`'s checkout (`worktree: inline`), so the model reads the files it proposes to rewrite.

Role usage:
- `@planner`: `propose`

### Improvement Proposals

The improvement workflow reads two kinds of signal for one project. The first is
[review feedback](tasks.md#review-feedback) of resolver kind `admin`: reviews and gate rounds from the web UI, the CLI,
the HTTP API, and channel senders listed in a non-empty `governance.admin_senders`. The second is host-recorded
failures (failed runs and steps, task errors, task retries), each by its kind, run, step and time, never its
error text. It never reads chat feedback from other senders or an `agent` row, so what an agent wrote through its own tools
never feeds a proposal. A pattern becomes a proposal only when at least 3 distinct runs cite it, and each proposal
becomes one of three outcomes: a pull request, an issue draft or a patch draft. You resolve them in the improvement
inbox ([Resolving improvement proposals](#resolving-improvement-proposals)). To see whether a merged change helped,
compare interventions and tokens before and after the merge with `dartclaw metrics` over two ranges:

```bash
dartclaw metrics --project acme --since 2026-10-01T00:00:00Z --until 2026-11-01T00:00:00Z
dartclaw metrics --project acme --since 2026-11-01T00:00:00Z
```

Once the project has its copy of the `propose-improvements` [starting point](#starting-points), start one run per project by hand, optionally over a time range; nothing in DartClaw starts it for you:

```bash
dartclaw workflow run propose-improvements --var PROJECT=acme
dartclaw workflow run propose-improvements --var PROJECT=acme --var SINCE=2026-11-01T00:00:00Z --var UNTIL=2026-11-20T00:00:00Z
```

The web launch form, `POST /api/workflows/run` and the `workflow_run` MCP tool start it the same way.

- **Inputs**: `PROJECT` (required), and `SINCE` / `UNTIL` (optional ISO-8601). With no `SINCE`, the window starts after the project's last completed improvement run (its watermark); with no `UNTIL`, it ends now.
- **Signals**: the step reads them only through the `improvement_signals` tool: `admin` review feedback and host-recorded failures (failed runs and steps, task errors, task retries) for the project. It is never granted `feedback_list`, and a step's `allowedTools` bound DartClaw's own MCP tools on every provider.
- **Evidence bar**: the host decides, not the model. A proposal stands only on at least 3 distinct runs, all among the signals the run was supplied. A pattern with fewer is held back and gains runs across later runs; an open proposal for the same pattern and target blocks a duplicate; a rejected pattern needs 3 runs newer than the rejection.
- **Targets**: a project file is `workflows/<name>.yaml` (directly in `workflows/`) or a file under `.claude/skills/<skill>/` or `.agents/skills/<skill>/` other than a `dartclaw-*` skill; any other path is refused as `path_not_allowed` before the intake. An AndThen skill is `andthen:<name>`. Only config-declared projects load their `workflows/*.yaml`. A merged change takes effect once the project directory holds it, so pull there after merging; a new file also needs a restart.

When the run completes, each accepted proposal is published once:

| Target | Outcome |
| --- | --- |
| Project file outside an execution surface (a skill under `.agents/skills/`), `github-pr` project with a usable `github-token` | One pull request from branch `dartclaw/improve/<proposal id>` into the default branch, with one commit changing only the target file. Its body states the problem, the fix and each cited run, linked to `/workflows/<id>` or `/tasks/<id>` (under `server.baseUrl` when set). |
| AndThen skill | An issue draft: title line, problem, fix, skill and cited runs. Nothing leaves the machine; file it yourself. |
| Project file the host cannot publish | A patch draft: title line, problem, fix, cited runs, the reason, and a unified diff that `git apply` applies to the base ref. |

A patch draft's reason is `held_path` (the target is an [execution-surface](tasks.md#review-workflow) path, held before pushing: every `workflows/<name>.yaml` and `.claude/skills/` target), `no_pr_strategy` (no project record, a strategy other than `github-pr`, no github.com remote, or the zero-server lane), `credential_unusable` (the project's GitHub credential is missing or incompatible) or `publish_failed` (the push or the pull request failed). No proposal fails the run, the project checkout keeps its HEAD, branch and working tree, and no `dartclaw/improve/*` branch is left in it.

The run report is stored with the run under `contextJson._improvement`, read through `GET /api/workflows/runs/<id>` or `dartclaw workflow status <id> --json`. It lists `raised` proposals (target, cited runs, and the PR URL or draft kind and reason, or `published: null` with the error in `detail` when publishing failed, which does not fail the run), `held_back` patterns with their run count, `duplicates` naming the open proposal and the new citing runs, and `refused` patterns with their reason (`path_not_allowed`, `invalid`, `not_supplied`, `not_distinct`, `no_signals_supplied`). A completion resumed after a crash publishes only what is still unpublished and sets `repeated`. A failed run stores no proposal and moves no watermark.

A second start on a project whose improvement run is still `pending`, `running`, `paused` or `awaitingApproval` is refused, naming that run: HTTP 409 `WORKFLOW_PRECONDITION_FAILED`, an inline form error, `precondition_failed` from `workflow_run`, and a non-zero CLI exit. A bad window, a runtime with no PostgreSQL store, or a remote-backed project that cannot be fetched (a GitHub remote whose credential is missing or unusable, for example; as for any workflow start on that project) is refused the same way, with its reason as the message, before a run exists.

### Choosing Defaults

`implement-plan` and the two [starting points](#starting-points) draw on these four workflow roles (only `propose-improvements` uses `@planner`, and it uses no other):

| Role | Typical work |
| --- | --- |
| `@workflow` | discovery and general coordination |
| `@planner` | improvement proposals, and planning steps in custom workflows |
| `@executor` | implementation, remediation, and state updates |
| `@reviewer` | document, code, and gap review |

A role without its own setting inherits the `workflow` role's, and that role inherits `agent.provider`, `agent.model` and `agent.effort`. With no `workflow.defaults`, every role therefore runs on your configured provider and model. A model is inherited only on the provider it was set for: a role that names only another provider runs on that harness's own default model until you give it one. The same holds for a step: `model: "@executor"` on a step that runs on another provider than the `executor` role does not take that role's model.

Recommended presets:

- Claude-first: `workflow=claude/sonnet`, `planner=claude/opus`, `executor=claude/sonnet`, `reviewer=claude/opus`
- Codex-first: `workflow=codex/gpt-5.6-sol` (effort `medium`), `planner=codex/gpt-5.6-sol` (effort `high`),
  `executor=codex/gpt-5.6-sol` (effort `high`), `reviewer=codex/gpt-5.6-sol` (effort `medium`)
- Mixed: `workflow=claude/sonnet`, `planner=claude/opus`, `executor=codex/gpt-5.6-sol`, `reviewer=claude/opus`

Configure these in `workflow.defaults` in your config. The `model` fields accept shorthand such as `claude/opus` or `codex/gpt-5.6-sol`, which automatically populate the sibling provider field. Effort sits beside `model` as
`workflow.defaults.<role>.effort`; planner, executor and reviewer inherit the workflow role's effort when unset. On Codex,
keep one model across roles and vary effort per role: a smaller model in the executor or reviewer seat trades
correctness for speed, which is a test-fixture trade rather than a production one.

### Built-In Skill Library

The built-in and the starting points use skills from two plugins that you install in the provider that runs them.

**`dartclaw` plugin**:

- `dartclaw:discover-andthen-plan` – input check and story list for `implement-plan`
- `dartclaw:merge-resolve` – agent-assisted workflow promotion conflict resolution
- `dartclaw:propose-improvements` – recurring-pattern proposals for `propose-improvements`
- `dartclaw:workflow` – [writes and updates your own workflows](#write-and-update-your-own-workflow-with-the-skill); you call it yourself, no workflow names it

**`andthen` plugin**:

- `andthen:exec-plan` – spec execution / implementation driver
- `andthen:review` – implementation, code, security, and outcome review
- `andthen:architecture` – architecture review in `implement-plan`
- `andthen:implement-fix` – remediation loop driver
- `andthen:triage` – failure investigation
- `andthen:ship` – close-out and pull request handoff in `implement-plan`

No shipped workflow runs `andthen:plan`; you run it to write the plan `implement-plan` takes.

Install both for the provider you run. `code-review` needs only `andthen`, and `propose-improvements` only `dartclaw`. The `dartclaw` plugin must be at DartClaw's version, which each run checks before its first step; see [The DartClaw Plugin](andthen-skills.md#the-dartclaw-plugin) for the install and update commands. For AndThen skills DartClaw uses the exact authored name when visible, with a `<plugin>-<name>` fallback for legacy Codex skill installations. User-scope plugins are supported on host execution; see [AndThen Skills](andthen-skills.md#user-scope-plugins) for settings inheritance and isolation.

### Resolving improvement proposals

The improvement workflow's proposals wait in **Improvements** (`/improvements`, the last entry of the Work group) on a
server whose task store is PostgreSQL. Each one closes one of three ways:

- **Pull request**: merge it on GitHub to approve the proposal, or close it without merging to reject it. The inbox reads
  each open PR's state from GitHub whenever either tab opens, with the project's `github-token`; there is no approve
  button in DartClaw. A PR GitHub no longer finds reads "PR not found", and **Dismiss** clears it as rejected.
- **Issue draft** (a change to an AndThen skill): open **View draft**, copy it, file it in the AndThen repository
  yourself, then press **Mark as filed**, optionally with the issue URL. DartClaw holds no AndThen credential and files
  nothing.
- **Patch draft** (a project with no GitHub PR strategy): apply the diff under **View patch** yourself, then press
  **Mark as applied**.

A proposal its run is still publishing reads "Publishing…" and offers no action until the run ends. One whose
publishing ended without a pull request or draft reads "Not published", with the error from its run report when the run
stored one, and offers only **Dismiss**.

**Dismiss** rejects a draft or an unpublished proposal after a confirmation in its row. A rejected pattern is proposed again only once 3 runs newer than the
rejection cite it. The strip at the top of the inbox reads the approval rate, approved ÷ resolved with both counts;
open proposals never count.

## Reference

For field tables, resolver details, schema presets, template grammar, and discovery payloads, see [Workflow Reference](workflows-reference.md).

## Tips

- **Keep prompts focused** – a step that does too much produces inconsistent output. Split at responsibility boundaries.
- **Use `inputs` to document dependencies** – even when the validator doesn't enforce all references, explicit inputs make the data flow clear.
- **Use a workflow workspace for execution behavior** – prefer `workflow.workspace_dir` when review/implementation steps need a stable, minimal behavior surface that is separate from the main interactive workspace.
- **Start without `stepDefaults`** – add them once you know the per-step patterns. Premature defaults add configuration debt.
- **Test with small examples** – run the workflow on a minimal input before using it on a large codebase. The plan step output shape determines what map steps can access.
