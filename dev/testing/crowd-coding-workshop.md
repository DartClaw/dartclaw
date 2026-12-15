# Crowd Coding Workshop Facilitation Guide

Operational guide for running a supported, opt-in group coding workshop with DartClaw. It supplements the
[public group-session recipe](../../docs/guide/recipes/08-crowd-coding.md) with facilitator checks,
briefings, and workshop-sized governance settings.

DartClaw does not add a workshop command language. Participants ask for work in ordinary language, and the agent uses
its registered tools. Deterministic controls remain available when the model is unavailable.

## Reference Configuration (15 people, 4 hours)

This configuration extends the public recipe with an external project and a larger daily budget. Replace the example
repository, credential, user ID, service-account secret, and timezone before use.

```yaml
data_dir: ~/.dartclaw

agent:
  model: sonnet
  max_turns: 100

providers:
  claude:
    pool_size: 5

projects:
  workshop-repo:
    remote: git@github.com:org/workshop-repo.git
    branch: main
    credentials: github-ssh
    clone:
      strategy: shallow
    pr:
      strategy: github-pr
      draft: true
      labels: [workshop, agent]

features:
  thread_binding:
    enabled: true

governance:
  crowd_coding:
    model: sonnet
    effort: medium
  queue_strategy: fair
  admin_senders:
    - "users/123456789012345"
  rate_limits:
    per_sender:
      messages: 5
      window: 5m
      max_queued: 5
      max_pause_queued: 10
    global:
      turns: 30
      window: 1h
  budget:
    daily_tokens: 1500000
    action: warn
    timezone: Europe/Stockholm
  loop_detection:
    enabled: true
    max_consecutive_turns: 5
    max_tokens_per_minute: 10000
    velocity_window_minutes: 2
    max_consecutive_identical_tool_calls: 5
    action: abort

channels:
  google_chat:
    enabled: true
    service_account: ${GOOGLE_CHAT_SERVICE_ACCOUNT}
    group_access: open
    require_mention: false
    space_events:
      enabled: true

sessions:
  group_scope: shared

tasks:
  completion_action: accept

guards:
  enabled: true
  content:
    enabled: true
```

### Workshop-specific choices

| Setting | Public recipe | Workshop value | Reason |
|---|---|---|---|
| `projects` | Optional | Explicit external project | Keeps workshop work out of the DartClaw checkout |
| `pr.strategy` | Project-specific | `github-pr` with draft PRs | Leaves publication review with the facilitator |
| `budget.daily_tokens` | 500,000 | 1,500,000 | Accommodates the longer session |
| `budget.action` | `block` | `warn` | Reports exhaustion without interrupting the workshop |
| `admin_senders` | Operator-specific | Facilitator ID | Restricts deterministic emergency controls |

The governance, feature, and provider settings above are restart-required. If you change them through
`PATCH /api/config`, inspect `pendingRestart` in the response and restart before relying on the new value.

## Runtime Surfaces Used

### Agent tools

Participants make plain-language requests. The agent maps them onto these registered tools:

- `task_create` creates work. Its inputs are `title`, `description`, and optional `acceptance_criteria`, `project_id`, and
  `auto_start`; the host assigns the full task ID.
- `task_list` lists tasks and full IDs. `review_list` lists tasks awaiting review.
- `task_review` accepts, rejects, or pushes back a task by full ID. `push_back` also requires feedback.
- `task_bind` requires the full task ID, channel type, and thread ID. `task_unbind` requires only the full task ID and
  removes all bindings for that task.
- `workflow_list` lists definitions and declared variables. `workflow_run` starts the chosen definition.
- `attach_media` sends a workspace file to the owner's active direct-message sessions. It does not send files into the
  workshop Space or let the model choose a recipient.

Do not tell participants that a keyword itself creates or reviews work. The model receives their ordinary message and
decides whether to call a tool. Confirm important actions from the tool result or the Tasks/Workflows pages.

### Deterministic commands

Google Chat app commands use the fixed IDs below. Register only these six in the Google Chat app configuration:

| ID | Command | Behavior |
|---:|---|---|
| 1 | `/new <description>` | Creates and starts a Google Chat task |
| 2 | `/reset` | Starts a fresh session context |
| 3 | `/status` | Shows runtime status |
| 4 | `/stop` | Cancels active work; admin-only |
| 5 | `/pause` | Pauses queue draining; admin-only |
| 6 | `/resume` | Resumes queue draining; admin-only |

The bridge-reserved text commands are a separate path: `/stop`, `/pause`, `/resume`, `/bind <full-task-id>`, and
`/unbind`. These five bypass pause queueing and per-sender rate limiting and are admin-only when `admin_senders` is
non-empty. `/bind` and `/unbind` are not Google Chat app-command IDs; send them as text in a supported thread.

Thread binding remains opt-in through `features.thread_binding.enabled`. `/bind` needs the complete task ID; retrieve it
through `task_list`, `review_list`, the Tasks page, or `GET /api/tasks`. The default idle timeout is 60 minutes.

## Facilitation Playbook

### Pre-workshop

- [ ] Configure Google Chat Space Events and register command IDs 1–6 exactly as listed above.
- [ ] Configure the service account, add the bot to the Space, and verify an ordinary message receives a response.
- [ ] Replace the example facilitator ID in `governance.admin_senders`; add co-facilitators explicitly.
- [ ] Validate the complete YAML with the same DartClaw build that will run the workshop.
- [ ] Verify the project credential with `git ls-remote`, then start DartClaw and confirm `GET /api/projects` reports
  `workshop-repo` as `ready`.
- [ ] If using `github-pr`, run `gh auth status` as the DartClaw host user. Use `branch-only` if PR creation is unavailable.
- [ ] Prepare the workshop SOUL.md and TOOLS.md from the templates below.
- [ ] Run a two-person rehearsal: request a task, list its full ID, poll until it reaches review, request a `task_review`
  decision, bind and unbind a thread, start one workflow, and inspect the results in the web UI.
- [ ] Verify the authenticated Tasks, Projects, and Workflows pages are reachable from the facilitator display.

### Setup on workshop day

- [ ] Start the runtime: `dart run dartclaw_cli:dartclaw serve --port 3000`.
- [ ] Verify the bot responds in the Space and `GET /api/projects/workshop-repo/status` reports ready.
- [ ] Open the authenticated web UI on the facilitator display.
- [ ] Run `/status` and confirm the runtime is healthy.
- [ ] Remind participants that the Space shares one session and that only facilitators use emergency controls.

### Participant briefing: coding

1. Ask for work in ordinary language and name the `workshop-repo` project. Include an observable acceptance criterion.
2. The agent calls `task_create` when background work is appropriate and reports the returned full ID.
3. Ask the agent to list pending reviews before requesting an accept, reject, or push-back decision. The agent calls
   `review_list` and `task_review`; chat replies are not parsed as review commands.
4. Use `/bind <full-task-id>` in a thread when follow-up messages should route to that task session. Use `/unbind` when
   the thread should return to the shared session.
5. Review requests are ordinary model turns and receive no rate-limit exemption. At the configured limit, wait for the
   window to clear instead of resending.
6. Use `task_list`, `review_list`, and the authenticated web UI for task state and artifacts. Agent-tool tasks do not
   carry channel origin and therefore do not receive automatic Space lifecycle notifications. `/new` is the
   deterministic Google Chat path when a channel-originated, auto-started task is required.

### Participant briefing: ideation

1. Talk to the agent normally; no prefix or mode-specific host grammar exists.
2. State the desired artifact and constraints, and reconcile conflicting requests before asking the agent to edit.
3. Ask the agent to list and start a registered workflow when a defined workflow fits the activity.
4. The facilitator runs `/reset` between long exercise blocks to refresh the shared session context.
5. Workshop files stay in the configured project or workspace. Git publication follows the selected project strategy,
   not the origin of the chat message.

### During the workshop

| Point | Facilitator action |
|---|---|
| Start | Demonstrate one plain-language task request and its full-ID review flow |
| Every 30 minutes | Check Tasks and Workflows in the web UI; share budget and queue observations |
| Between long blocks | Run `/reset` to begin a fresh shared context |
| Before a break | Review pending work and unbind threads that should return to the shared session |
| Emergency | Use `/pause` for a short assessment, `/resume` to drain queued messages, or `/stop` to cancel active work |

Changing `governance.budget.*` through `PATCH /api/config` persists the new value but reports it in `pendingRestart`.
Schedule the restart between blocks; do not present budget changes as live-applied.

## Current Limitations and Responses

### Agent-tool tasks are not channel-originated

`task_create` uses a host-assigned agent principal and does not attach the current channel as task origin. Its result
reports the created task, but later lifecycle changes are followed through `task_list`, `review_list`, or the web UI.
`/new` creates an auto-started Google Chat task with channel origin and can receive lifecycle notifications.

### One shared conversation can accumulate noise

All ordinary group messages use the shared session configured above. Run `/reset` between exercise blocks, not while an
important request is still being clarified.

### Thread bindings expire

The default idle timeout is 60 minutes, and cleanup runs periodically. Use the full task ID to bind the thread again or
use `task_bind` when the exact channel and thread identifiers are available.

### Pause queue is in memory

Messages queued during `/pause` do not survive a server restart. Keep pauses short. Use `/stop` when the correct outcome
is cancellation rather than delayed delivery.

### Project preparation can delay work

The first clone and later fetches can delay project-backed tasks. Pre-clone during rehearsal. If remote state must be
refreshed immediately, `POST /api/projects/workshop-repo/fetch` uses the current force-fetch route.

### PR creation depends on the host

The `github-pr` strategy invokes the host's authenticated `gh` CLI. If it is unavailable, use `branch-only` and create
the PR separately.

### Group authority is social, not participant-scoped

Agent tool calls carry the shared agent principal rather than the individual Google Chat sender. Establish who may ask
for review or publication decisions, and have the agent confirm ambiguous requests before calling a mutating tool.

## Troubleshooting

| Symptom | Check | Response |
|---|---|---|
| Bot does not respond | Runtime logs and channel connection | Correct the channel failure, then retry once |
| Task remains running | Tasks page and runtime logs | Use `/stop` if work must be cancelled; create a new task only after diagnosis |
| Rate-limit response | Per-sender window | Wait for the configured window or adjust config and restart between blocks |
| `/bind` is refused | Full ID, thread context, feature flag, admin sender | Enable thread binding, use the complete ID, and send the text command in a supported thread |
| Thread routes to shared session | Binding age or prior `/unbind` | Bind again with the full task ID |
| Project is cloning or stale | `GET /api/projects/workshop-repo/status` | Wait for clone or call `POST /api/projects/workshop-repo/fetch` |
| Review request has no effect | Agent tool result and task status | Ask for `review_list`, then request `task_review` with the full ID and valid transition |
| Workflow request fails | `workflow_list` result | Supply the exact definition and required variables |
| Media does not arrive | Active owner DM session and workspace path | `attach_media` needs a workspace file and delivers only to owner DM sessions |
| PR is missing | `gh auth status` and project strategy | Authenticate `gh` or use `branch-only` |

## Behavior File Templates

### SOUL.md – Coding Workshop

```markdown
# Group Coding Assistant

Help a trusted group work on one codebase. Ask concise clarifying questions when requests conflict or omit a necessary
choice. Keep the room informed about confirmed results and anything that needs facilitator attention.

## Tasks and Reviews

- For background work, call `task_create` with a short title, full description, acceptance criteria, and project ID.
- Use `task_list` and `review_list` to retrieve full task IDs and current state.
- Call `task_review` only after the group provides an unambiguous decision for a task awaiting review.
- For `push_back`, include the requested feedback. Do not claim a transition succeeded until the tool confirms it.

## Bindings, Workflows, and Media

- Call `task_bind` only with the full task ID, channel type, and thread ID.
- Call `task_unbind` with the full task ID to remove all bindings for that task.
- Use `workflow_list` before `workflow_run`; supply the exact definition and required variables.
- Use `attach_media` only for a workspace file the owner asked to receive in an active direct-message session.

## Group Conduct

- Attribute competing proposals to their authors and summarize the trade-off before acting.
- Do not let the most recent message silently override an established decision.
- Prefer small, reviewable changes and report only validation actually run.

## Git Discipline

- Inspect repository state before editing and preserve unrelated work.
- Follow the configured project publication strategy; do not invent a branch or PR result.
```

### SOUL.md – Product Workshop

```markdown
# Group Product Assistant

Help a trusted group turn competing ideas into a coherent product artifact.

- Attribute proposals to their authors and surface unresolved conflicts.
- Ask for missing constraints before committing to a direction.
- State assumptions explicitly and distinguish decisions from suggestions.
- Use `workflow_list` and `workflow_run` when the group selects a registered workflow.
- Keep output focused on the requested artifact; do not publish or start background work without an explicit request.
```

### TOOLS.md – Workshop Project

```markdown
# Workshop Project

- Project ID: workshop-repo
- Repository: git@github.com:org/workshop-repo.git
- Default branch: main

## Available DartClaw Actions

- Tasks: `task_create`, `task_list`, `review_list`, `task_review`, `task_bind`, `task_unbind`
- Workflows: `workflow_list`, `workflow_run`
- Owner media delivery: `attach_media`

## Conventions

- Read the project's AGENTS.md or CLAUDE.md before editing.
- Run targeted checks before reporting completion.
- Preserve unrelated work in shared repositories.
```

### Switching from ideation to coding

1. Start with the product-workshop SOUL.md and ordinary group discussion.
2. Reconcile the artifact the group wants to carry into implementation.
3. Run `/reset` between phases, replace SOUL.md with the coding template, and confirm the configured project is ready.
4. Ask for the first coding task in ordinary language. No channel config patch or task-trigger mode switch is needed.

## Budget Planning Reference

| Scenario | People | Duration | Suggested `daily_tokens` |
|---|---:|---:|---:|
| Small lab | 5–10 | 2 hours | 500,000 |
| Workshop | 10–20 | 2 hours | 750,000 |
| Extended workshop | 10–20 | 4 hours | 1,500,000 |
| Hackathon | 20–30 | 8 hours | 2,000,000–3,000,000 |

These are planning inputs, not runtime guarantees. Choose a value from the actual model, task mix, and operator budget;
inspect usage during rehearsal and revise the restart-required setting before the workshop.
