# Tasks

DartClaw's task system is for reviewable background work. A task carries a title, description and explicit execution declarations, then stops in a review state before the final outcome is accepted.

## Core Concepts

### Lifecycle

```text
draft -> queued -> running -> review -> accepted
                     |          |-> rejected
                     |          |-> running    (push back)
                     |          |-> queued     (start again)
                     |          `-> failed
                     |-> accepted              (reviewMode: auto-accept)
                     |-> interrupted -> queued (manual restart)
                     `-> failed -> queued      (retry or manual restart)

draft, queued, running, interrupted -> cancelled
queued -> failed                               (project setup refused before dispatch)
```

`accepted`, `rejected` and `cancelled` are final. Push-back moves a review task to `running` with operator feedback
attached (see [Review Workflow](#review-workflow)).

On server startup, tasks left `running` become `interrupted`. Checkout alone cannot establish whether a worker
started or what it changed. DartClaw leaves the outcome open and does not retry automatically. Check the timeline,
worktree and external effects before you start the task again or cancel it. For a workflow step, inspect the
[parent run](workflows.md) and its stop confirmation first.

Starting a failed task — from the task page or `POST /api/tasks/<id>/start` — re-queues it as a fresh attempt: the
retry counter resets to zero and the previous run's recorded error and error summary are cleared, so the restarted run
gets the task's full `maxRetries` budget again and shows no leftover failure text while it runs.

## Creating Tasks

### Web UI

Open **Runs** in the rail's **Work** group and use **New task**; the **New Task** dialog holds the task form alone (start a workflow from the **Workflows** page). `/tasks` redirects to the runs list. The form supports:

- title
- description
- acceptance criteria
- optional goal
- `autoStart`
- advanced overrides such as model and token budget
- whether the task needs an isolated git worktree

`autoStart: true` queues the task immediately. Otherwise it remains in `draft` until started manually.

A finished workflow run whose final review left findings below the gating severity also creates one `draft` task listing them. The run page and the "finished" chat post link to it as "N follow-ups"; open it from there and start it like any draft, or leave it. It is not attached to the run's review or merge flow. See [Follow-Up Draft from Review Findings](workflows.md#follow-up-draft-from-review-findings).

### API

```http
POST /api/tasks
Content-Type: application/json

{
  "title": "Refactor the auth middleware tests",
  "description": "Tighten rate-limit and cookie coverage without changing behavior.",
  "acceptanceCriteria": "All auth tests pass and analyzer stays clean.",
  "autoStart": true,
  "configJson": {"needsWorktree": true}
}
```

Tasks can also be linked to a goal with `goalId`.

### Project Targeting

Tasks can target a specific project. When creating a task, set `projectId` to route it to the correct repository:

```http
POST /api/tasks
Content-Type: application/json

{
  "title": "Refactor auth middleware",
  "description": "Refactor the middleware without changing behavior.",
  "projectId": "my-app",
  "autoStart": true,
  "configJson": {"needsWorktree": true}
}
```

- If `projectId` is omitted, the task targets the **default project** (first project with `default: true`, or the first external project, or `_local`).
- The web UI's **New Task** dialog includes a project selector dropdown showing all registered projects with status indicators.
- Tasks targeting external projects get auto-fetch before worktree creation and push-to-remote on accept. Tasks targeting `_local` use local merge.

Project targeting selects the source checkout and optional task worktree. It does not assign a named agent workspace or
change a workspace storage principal. The task execution directory and the managed `data_dir/agents/<id>/workspace`
binding are different authorities: the former is where the task runs; the latter owns a configured agent's behavior,
skills, memory, and logs.

See [Projects & Git](projects-and-git.md) for project setup, auto-fetch behavior, and accept workflows.

### Per-Task Overrides

When creating a task (via API or web UI), you can set per-task overrides in `configJson`:

| Key | Type | Default | Purpose |
|-----|------|---------|---------|
| `model` | `string` | global `agent.model` on `agent.provider`, else the harness default | Model override for this specific task |
| `tokenBudget` | `int` | goal budget, else `tasks.budget.default_max_tokens` (unbudgeted by default) | Maximum total token spend; task auto-fails if exceeded (`budget` is a deprecated alias). Per-task budgets are independent of the server-wide [daily token budget](governance.md#daily-token-budget) |
| `needsWorktree` | `bool` | `false` | Whether the task runs in an isolated git worktree |
| `artifactExtensions` | `list<string>` | all modified files | Extensions to retain when collecting files from a non-worktree task, for example `['.md']` |
| `reviewMode` | `string` | `mandatory` | `auto-accept`, `mandatory`, or `worktree-only` |

```http
POST /api/tasks
Content-Type: application/json

{
  "title": "Deep security audit of auth module",
  "description": "Analyze all auth code paths for vulnerabilities.",
  "projectId": "my-app",
  "autoStart": true,
  "configJson": {
    "model": "opus",
    "tokenBudget": 500000
  }
}
```

The web UI's **New Task** dialog exposes these as "Advanced" fields.

## Execution Model

Tasks acquire per-provider worker leases from the execution coordinator, separate from the fixed primary lane used for main user/channel turns. For a full comparison of background tasks and logical-agent sessions, see [Agents](agents.md).

- `providers.<id>.pool_size` is a hard concurrent lease limit shared with other background execution
- the primary lane is never acquired by the task executor
- tasks default to the neutral `workspace` container profile unless an operator declares another profile
- `GET /api/runners` and `dartclaw runners` report execution state through lease-derived worker metrics

### Container Profile Routing

Tasks default to the neutral `workspace` profile. An operator may instead declare `securityProfile: "restricted"`
as a top-level field on the authenticated `POST /api/tasks` request. The declaration is intentionally unavailable
to channel and model-facing task creation surfaces. `configJson.securityProfile` is host-reserved and rejected.

These profiles apply when POSIX container isolation is available. Native Windows keeps task routing and worktree
behavior but cannot activate these container profiles; enabling containers fails closed with POSIX/WSL remediation.

| Declaration | Profile | Mounts |
|-------------|---------|--------|
| Omitted or `workspace` | `workspace` | `/workspace:rw`, `/project:ro`, `/projects:ro` |
| `restricted` | `restricted` | No workspace, project or clone mount; runs in `/tmp` |

A task worktree lives under the workspace (`/workspace/.dartclaw/worktrees/<taskId>/` in the container), so it is the
writable checkout. See [Projects & Git § Container Integration](projects-and-git.md#container-integration) for what
each mount holds.

The task executor requests a worker for the task's exact provider and effective execution policy. A declared
`restricted` task will only run on a `restricted`-profile runner. Workers start lazily; each task container is
dedicated to that task execution and destroyed when its turn ends.

`GET /api/tasks/<id>` reports the execution's resolved container profile under
`agentExecution.containerJson`, for example `{"profile":"workspace"}`. That field is absent for host execution.
Workflow work and finalizer turns also retain their tool arguments and results in `GET /api/traces?taskId=<id>`.

A container task can only run on a provider whose container execution DartClaw mediates – `claude` and `codex`.
An ACP provider runs on the host only: set the scalar `tasks.execution: host`, or the task lane is refused before it
starts rather than quietly running unisolated. A declared container profile cannot be combined with host execution.

The former `research` input selected `restricted` implicitly. It is now refused on every creation and scheduled
input path so that upgrading cannot silently widen an existing boundary. Declare `securityProfile: "restricted"`
through the authenticated API when that boundary is required. Pre-upgrade stored
`research` rows fail before dispatch with the same remediation.

## Worktree Isolation

Set `configJson.needsWorktree` to `true` to run a task inside an isolated git worktree created from its target project.
Set it to `false` to run in the workflow or project workspace. The web form always sends this declaration. Legacy
`coding` input is refused with this declaration named so an upgrade cannot silently drop isolation.

- **External projects**: worktree branches from `origin/<branch>` in the project clone (fetched first). On accept, the branch is pushed to the remote (and a PR created if configured).
- **`_local` project**: worktree branches from the local base ref. On accept, `MergeExecutor` merges locally (squash by default).
- Worktrees live at `<data_dir>/workspace/.dartclaw/worktrees/<taskId>/`
- `tasks.worktree.base_ref` chooses the base branch (`_local` tasks only; external projects use their configured `branch`)
- `tasks.worktree.stale_timeout_hours` (default 24) is the age at which startup removes the worktree of a missing or
  terminal task; a failed task's worktree stays for inspection until then
- `tasks.worktree.merge_strategy` chooses `squash` or `merge` for accepted `_local` work

The agent runs with the worktree as its working directory; no guard currently restricts file access to that checkout (the global `FileGuard` still blocks sensitive paths). See [Projects & Git](projects-and-git.md) for the full worktree lifecycle and accept flow.

## Review Workflow

When execution finishes, the task enters `review` with artifacts attached:

- **Accept**: finalizes the task and, when it has a standalone worktree, merges it into the base ref (`_local`) or
  pushes its branch and opens a PR if configured (external project), then removes the worktree
- **Reject**: closes the task without re-queueing it and removes its worktree
- **Push Back**: requires a comment, moves the task to `running`, and keeps its worktree

The task page's review bar has one **Comment** field beside the three buttons. Push Back requires it. Accept and Reject
store it as the review's comment if you fill it in.

For tasks started outside chat, the next available task worker runs the revision in the same task session.
A task started in chat gets a new turn in its original conversation once the current turn finishes, with the
original Reader and agent binding. A successful revision returns to review under the usual review policy.
A failed channel turn leaves the task `interrupted`. If the turn succeeds but its reply cannot be delivered,
the server logs a warning and keeps the result in review.

You can review the task again once it returns to `review`. Cancelling a chat revision stops its turn and
withholds any unsent reply. Other turns in that conversation continue. Messages already delivered remain visible.

### Review feedback

Every accept, reject and push-back is kept as its own review feedback row: the resolution, the comment (empty when
none was given), who resolved it, the task's project and run, and the time. Who resolved it is a resolver kind, the
surface it arrived on, and an id where the surface has one:

| Where the review came from | Kind | Surface | Id |
|---|---|---|---|
| Web UI | `admin` | `web` | none |
| HTTP API, or `dartclaw tasks review` | `admin` | `api`, or `cli` | none |
| Google Chat card button | `admin` if you list the sender in `governance.admin_senders`, otherwise `channel` | `googlechat` | the sender |
| The agent's `task_review` tool during a turn, your own chat turns included | `agent` | the turn's channel, or `mcp` for web chat | the sender, or the MCP caller |
| `task_review` from an MCP client running no turn | `mcp` | `mcp` | the MCP caller |
| `tasks.completion_action: accept`, `reviewMode: auto-accept` (every workflow child task), `worktree-only` without a worktree | `system` | `system` | none |

With an empty `governance.admin_senders` every sender can still press the card buttons, but none of them is recorded as
`admin`. A `task_review` call is `agent` even in your own chat, because the agent wrote the feedback. An `agent` row
counts as no human intervention in the [run metrics](#run-outcome-metrics), and the improvement workflow does not read
it. Rows are never
changed or deleted, deleting the task keeps them, and earlier rounds stay after a later push-back overwrites the comment
the agent sees. The row is written in the same database step as the status change, so if it cannot be written the
review does not happen: the task page shows an error, the API answers 500, the tool answers `action_failed`, the card
reports an error, and the task stays in `review`; an automatic accept fails the task instead, with the error in its
summary. A held or refused attempt records nothing. Retrying an accept is safe: a merge that already landed is not
applied twice, and a project task keeps the pull request its first attempt opened. List the rows with
[`dartclaw feedback list`](cli-reference.md#feedback-list), [`GET /api/feedback`](web-ui-and-api.md#review-feedback)
or the `feedback_list` tool. Standalone workflow runs keep no feedback. The 0.29 upgrade backfilled earlier push-backs
with resolver kind `unknown`. DartClaw 0.30 preserves those rows. The [improvement workflow](workflows.md#improvement-proposals)
reads the `admin` rows of a project and proposes a change for a correction that recurs across runs.

`tasks.completion_action: accept` automatically accepts a task that reaches `review`, except when its worktree
changes an execution surface. The check includes committed branch changes, tracked edits and untracked files,
case-insensitively, at the repository root:

- `.claude/`, `.codex/`, `.husky/`, `.githooks/`, `.github/workflows/`
- `workflows/` and `.dartclaw/workflows/`, where DartClaw loads workflow definitions from a checkout, because a
  workflow's `bash` steps run on the host
- `.mcp.json`, `.envrc`, `.vscode/tasks.json`, `.vscode/settings.json`, `mise.toml`
- any added or changed symlink, at any depth

Deletions and both ends of a rename count for the listed paths. `CLAUDE.md` and `AGENTS.md` alone do not hold a task.
A held task stays in `review`; its detail page names the paths and the API includes them in
`configJson._executionSurfaceHold.paths`. Review the diff, then use **Accept** in the web UI, the review API, or a
channel review button. An agent's `task_review` accept is automatic for this rule and cannot release the hold, even
in your admin chat. Slack has no task review buttons, so a person must open the task page or use the API instead of
asking the agent to accept its own execution-surface changes. A merge conflict or push failure also leaves the task
in `review`.

The task detail page combines:

- recent session messages (from the execution transcript, not the full history)
- structured diff output when available
- raw or rendered artifacts
- review controls

## Diff Review and Merge Conflicts

Worktree-backed tasks attach a structured diff artifact for review. Tasks without a worktree attach files modified since
their start time, optionally narrowed by `artifactExtensions`. If the final merge hits conflicts, DartClaw preserves a
`conflict.json` artifact and keeps the task in review so the operator can resolve the worktree manually.

## Agent Tool Surface

The agent manages tasks through seven MCP tools rather than through chat commands. Each is a strict-schema call: an
argument the schema does not name is rejected before the tool runs.

| Tool | Accepts | Returns |
|---|---|---|
| `task_create` | `title`, `description`, optional `acceptance_criteria`, `project_id`, `auto_start` | the new task's full ID, title and status |
| `task_list` | optional `status`, `limit` (max 200, default 50) | matching tasks with full IDs, plus whether the listing was truncated |
| `review_list` | no arguments | the tasks awaiting review, oldest first, with full IDs |
| `task_review` | `task_id`, `action` (`accept`, `reject`, `push_back`), `feedback` (required for `push_back` only) | the task's full ID, title and new status |
| `task_bind` | `task_id`, `channel_type` (a registered channel that threads: `googlechat`, `slack`), `thread_id` | the task, channel and thread identifiers, and whether the binding was created |
| `task_unbind` | `task_id` | how many bindings were removed |
| `feedback_list` | optional `project_id`, `task_id`, `run_id`, `step_id`, `resolution`, `resolver_kind`, `since` and `until` (ISO-8601 date-times), `limit` (max 200, default 50) | review feedback rows, newest first, in the `GET /api/feedback` row shape, plus whether the listing was truncated |

Both listings emit full task IDs, so an ordinal reference in the conversation ("accept the second one") resolves
against `review_list`'s order rather than against an ID prefix. `task_review` acts on the full ID only.
`feedback_list` takes the filters of `dartclaw feedback list` except relative times, and returns every resolver kind;
without a feedback store (standalone runs) it answers `feedback_not_enabled`.

What these tools cannot do:

- **`task_create` cannot set a security profile, container profile, mount, placement, provider, model or token
  budget.** A task profile can only be declared as the top-level `securityProfile` field of an authenticated
  `POST /api/tasks` request. The scalar `tasks.execution` YAML key selects host or container mode for the lane; it
  does not declare a profile. No model-facing tool argument spells either setting.
- **`task_create` cannot choose a creator.** The task's `createdBy` is host-assigned.
- **`task_create` called during a channel message records that message as the task's origin.** The origin holds the
  channel, conversation, sender and any admitting allowlist row. The task posts back to that conversation and its
  turns inherit the row's reader, including its `domains`. The sender determines whether the task can change shared
  knowledge (see [Governance](governance.md#admin-senders)). A task created from web chat records `web` with its
  session, from a scheduled turn `cron`, and from a client running no turn `mcp`.
- **Work tools from chat are scoped to the admitted conversation.** `task_list`, `review_list` and `feedback_list`
  include only work in that scope. `task_review`, `task_bind` and `task_unbind` also require a live admin sender
  ([Governance](governance.md#admin-senders)). A delegated step can read within its inherited scope and cannot act
  as a human reviewer. Owner management uses the authenticated operator route.
- **`task_bind` takes the thread identity explicitly.** In chat that identity must match the current thread. The
  `/bind` command uses the thread the message arrived in.

- **`task_bind` binds a thread, not a group, and `channel_type` accepts only a registered channel that threads
  (Google Chat and Slack).** A binding is keyed by the per-message thread identity that inbound routing reads from the
  channel, and only those channels send one: a Slack thread is named `<conversation ID>:<thread timestamp>`, a Google
  Chat thread by its resource name. Naming any other channel (WhatsApp, Signal) fails the tool's schema, because a
  binding needs a thread identity. The choices are read at each call, so they follow the
  channels that are enabled.

  An authenticated operator can bind a free thread to a non-terminal task. If two tasks claim the same thread
  concurrently, only one succeeds. In chat, `task_unbind` leaves every binding intact if any belongs to another
  thread. A reply stays in the incoming conversation and gives its agent the task ID for context. The channel
  determines history, reader permissions and execution policy. The binding itself grants no access to the task
  transcript. To constrain who can create bindings in a shared channel, deny the write tool in a guard rule or
  leave it out of the agent's allowlist.
- **`task_review` with `push_back` reports the transition to running.** Follow the task timeline for the outcome.

Every call is guard-evaluated and audited at the MCP dispatch seam; a blocked call comes back as a tool error with no
side effect. Guard coverage differs per provider — Codex interception remains approval-routed, so a Codex deployment's
coverage depends on its configured approval mode (see [Security](security.md)).

The seven are also canonical tool names, so an agent or workflow-step allowlist must name them explicitly; allowing
`mcp_call` alone does not grant them.

## Automation and Scheduling

Recurring tasks are scheduled using `type: task` jobs under `scheduling.jobs`. This is the unified model — both prompt-based jobs and task-based jobs live in the same `scheduling.jobs` list.

```yaml
providers:
  claude:
    executable: claude
    pool_size: 3

tasks:
  worktree:
    base_ref: main
    stale_timeout_hours: 24
    merge_strategy: squash

scheduling:
  jobs:
    - id: daily-maintenance-review
      type: task
      schedule: "0 9 * * 1-5"
      enabled: true
      task:
        title: Daily maintenance review
        description: Review maintenance items and report changes that are needed.
        acceptance_criteria: Findings identify each affected component and its next action.
        auto_start: true
```

Scheduled task jobs do not expose the standalone worktree declaration. Use a workflow or create a standalone task
through the API or web form when the turn must run in an isolated worktree.

Task jobs can also override `effort` at the job level:

```yaml
scheduling:
  jobs:
    - id: quick-analysis
      type: task
      schedule: "0 10 * * *"
      effort: low
      task:
        title: Quick analysis
        description: Run a lightweight daily analysis.
```

See [Scheduling](scheduling.md) for the broader scheduler model.

## Goals and Observability

- Tasks can be grouped under goals for planning and reporting
- the runs list (`/runs`) lists tasks with what waits on you first, and the rail's **Waiting on you** entry counts the tasks in review or interrupted and runs awaiting approval or paused; `GET /api/runners` and `dartclaw runners` report lease-derived worker utilization
- task detail pages expose recent session messages plus artifacts for operator review

### Run outcome metrics

`dartclaw metrics` ([CLI reference](cli-reference.md#metrics)), `GET /api/metrics/runs`
([API](web-ui-and-api.md#run-metrics)) and the runs list's **Metrics** tab (`/runs/metrics`,
[Web UI](web-ui-and-api.md#features)) show, for each top-level task, workflow run and scheduled prompt-job fire created
in a time range (the last 30 days by default), four figures derived when you ask, with nothing stored:

| Metric | Definition |
|---|---|
| Human interventions | Push-backs, rejections and change requests by a person on the task, or on a workflow run's child tasks and gates; accepts, approvals and agent, MCP or automatic resolutions do not count. |
| Start → accepted | A task from its first move to running until accepted; a workflow run from start to completed. |
| Tokens | Input (cache reads excluded), output, cache-read and cache-write tokens of every turn, counted the same way for every provider. |
| Estimated USD | The provider's own estimate; partial when some turns reported none, "not reported" when none did or when a scheduled fire's session holds more than that fire's one turn. |

Interventions are [review feedback](#review-feedback) rows whose resolver is `admin`, `channel` or `unknown` (backfilled)
and whose resolution is `push_back`, `reject`, `rejected` or `changes_requested`. A task's time starts at its first move
to running, so a push-back round does not reset it, and only an accepted task has one; a workflow run has one only once
completed. A workflow run's child tasks are summed into the run's row, so they are never rows of their own and never
counted twice. Prompt-job fires show tokens only, and none while still running. Codex reports no cost, so its turns
make a row's USD `partial` or `not reported`, never `$0`. A scheduled job's fire reads `not reported` unless its session
holds only that fire's one turn, because a session's cost covers every turn on it and no fire's share is recorded. A
configured job keeps one session across its fires, so this holds from its second fire on, from its first when that
fire was retried, and from its first after an upgrade from 0.28, whose session already holds earlier turns.

A metric whose input is missing (no turns for tokens, no acceptance or completion for time) reads n/a for that row
alone and is left out of that metric's total, which reports how many rows it excluded. Totals are sums; time also shows
the mean over the rows it counted. The metrics need PostgreSQL storage, where review feedback is kept.

## Configuration Summary

These task-specific runtime keys come from `DartclawConfig`:

- `providers.<id>.pool_size`
- `tasks.execution` (`host` or `container`)
- `tasks.completion_action` (`review` or `accept`)
- `tasks.budget.default_max_tokens`, `tasks.budget.warning_threshold`
- `tasks.artifact_retention_days`
- `tasks.worktree.base_ref`
- `tasks.worktree.stale_timeout_hours`
- `tasks.worktree.merge_strategy`
- `scheduling.jobs` (with `type: task` entries for scheduled recurring tasks)

See also [Configuration](configuration.md), [Scheduling](scheduling.md), and [Web UI & API](web-ui-and-api.md).
