# Governance

DartClaw's governance subsystem guards against runaway cost, infinite agent loops, and abusive inbound traffic. All five mechanisms — admin senders, rate limits, daily token budgets, loop detection, and the emergency control commands — are **disabled or unlimited by default**, so a fresh install behaves as before until you opt in.

This page covers how each mechanism behaves and how they interact. For the raw YAML field reference and validation rules, see the [governance block in the configuration reference](configuration.md#full-config-reference).

## Admin Senders

Admin senders are user IDs listed under `governance.admin_senders`. They are the only users permitted to invoke the emergency control commands (`/stop`, `/pause`, `/resume`).

```yaml
governance:
  admin_senders:
    - "users/123456789012345"   # Google Chat sender ID
```

**Default behaviour**: when the list is empty, every sender is treated as an admin. This matches the single-user dev experience, but in a group channel it makes every member an admin: anyone who can message the bot can then run `/stop`, change the shared wiki and approve or reject workflow runs. List your admins before you add DartClaw to a group channel. Once you add at least one ID, non-listed senders lose admin powers.

**What admin sender status grants**:

- Exemption from `governance.rate_limits.per_sender.*` checks.
- Permission to invoke reserved commands without rate-limit blocking.
- Permission to change the shared wiki and knowledge graph from a channel turn (`wiki_write`, `kg_add`, `kg_invalidate`). A turn by any other sender is refused, and every channel-origin attempt is audited with its channel and sender (guard `KnowledgeWriteGate`). A task or workflow step started from a channel message acts as that message's sender, so a non-admin cannot reach these tools by asking the agent to create a task or run a workflow. Web chat, scheduled turns and the gateway token are not gated, and neither are the memory tools. See [Context Engine Mode](context-engine.md#channel-members).
- Permission to resolve a workflow run's approval from chat: the Approve and Reject buttons on a run's approval post, the Request changes form a gate that names a `revise` step adds, and the `workflow_resume`, `workflow_cancel` and `workflow_request_changes` agent tools. A click or tool call from any other sender is refused, the post keeps its buttons, and every attempt is audited with its channel, sender, run and step (guard `RunApprovalGate`). A task or workflow step is not that sender even when an admin started it: the three tools refuse the turns of delegated work, so an agent cannot resolve a gate on its own. The run page and the HTTP API are not admin-gated, because the caller is already signed in; they are audited too. See [Workflows](workflows.md#approving-from-chat).
- Permission to accept, reject or push back a task from chat: the Accept and Reject buttons on its Google Chat review card and the agent's `task_review` tool. A click or tool call from any other sender is refused and the task stays in review; every attempt is audited with its channel, sender and task (guard `TaskReviewGate`). Slack posts no review buttons, so there the tool is the only path. A task or workflow step is refused even when an admin started it, and that refusal is audited under the same guard. Web chat, scheduled turns and the gateway token are not gated. The review's feedback row records a listed sender's click as resolver kind `admin`; with an empty list every click is admitted but recorded as `channel`, and a `task_review` call is always `agent` (see [Tasks](tasks.md#review-feedback)). See [Google Chat](google-chat.md).

**What it does *not* grant**:

- Exemption from the daily token budget — budgets apply server-wide regardless of who sent the turn.
- Exemption from loop detection.
- Exemption from the `governance.rate_limits.global.turns` ceiling, which counts all turns across all senders.

The exemption is intentionally narrow so a misbehaving admin still cannot bankrupt the day's token budget.

## Rate Limits

Two independent sliding-window limiters protect inbound traffic and total agent work:

| Limit | Scope | What it bounds |
|-------|-------|---------------|
| `governance.rate_limits.per_sender.{messages, window}` | One sender | Inbound messages per sliding window per sender |
| `governance.rate_limits.global.{turns, window}` | All senders | Agent turns per sliding window across the whole server |

```yaml
governance:
  rate_limits:
    per_sender:
      messages: 10        # 0 = unlimited
      window: 5m
    global:
      turns: 30           # 0 = unlimited
      window: 1h
```

Either limit set to `0` disables that side. Per-sender limits are evaluated first; admin senders bypass the per-sender check but still contribute to the global turn count. Window durations are minute-granular and accept `m` and `h` suffixes; a bare integer is read as minutes (see [configuration reference](configuration.md#full-config-reference)).

When a sender exceeds the per-sender limit, the message is rejected before any agent work starts. When the global cap is reached, new turns are blocked until the window slides.

## Daily Token Budget

On a verified server, `governance.budget` checks the day's committed input and output tokens across all
sessions. The local calendar day comes from admission, even when a provider replies after midnight.
Each metered attempt counts once, including separate evidence calls and temporary turns. Temporary
turns contribute to the instance total without a durable session link or message content.

An incomplete total includes the known spend. The daily summary counts missing, partial and estimated
attempts separately. Check an interrupted attempt's original identity before posting a verified reading.
A failed budget read stops admission. Checks reserve no tokens, so parallel work can exceed the limit.
Use a provider spending limit if you need a hard ceiling.

```yaml
governance:
  budget:
    daily_tokens: 250000   # 0 = unlimited
    action: block          # block | warn
    timezone: "UTC+1"
```

The budget resets at midnight in the configured timezone. Both fixed UTC offsets (`UTC`, `GMT`, `UTC+N`, `UTC-N`) and IANA timezone names like `Europe/Stockholm` are accepted — see the configuration note on `governance.budget.timezone` in the [configuration reference](configuration.md#full-config-reference). IANA names are DST-aware: the offset is resolved for each reset instant, so the reset follows daylight-saving transitions automatically. Only the fixed `UTC±N` forms do not adjust for DST. An unrecognized value falls back to UTC with a warning.

**Actions**:

- `block` — once the day's token total reaches the cap, subsequent turns are refused until the next reset.
- `warn` — turns continue, but an alert is emitted once the cap is exceeded. The day's warning fires once: if it
  was already spent at 80%, reaching 100% is silent.

A soft warning is emitted at 80% of the cap regardless of `action`. The warning is deduplicated through the
persisted daily aggregate marker, so it survives a server restart — restarting does not re-arm the day's warning.

Daily budgets apply to everyone, including admin senders. This is deliberate: emergency overrides exist for control flow (`/stop`), not for spending.

## Loop Detection

`governance.loop_detection` watches for runaway agents that keep taking turns without making progress. Three independent heuristics run in parallel; each fires when its own threshold is crossed:

```yaml
governance:
  loop_detection:
    enabled: false
    max_consecutive_turns: 5
    max_tokens_per_minute: 10000
    velocity_window_minutes: 2
    max_consecutive_identical_tool_calls: 5
    action: abort           # abort | warn
```

| Heuristic | Trigger |
|-----------|---------|
| **Consecutive autonomous turns** | More than `max_consecutive_turns` turns without human input. An inbound message from a user or a scheduled job's fire resets the counter. When a job calls another agent, that agent's turns still count. |
| **Token velocity** | Tokens spent inside the last `velocity_window_minutes` exceed `max_tokens_per_minute * velocity_window_minutes`. |
| **Identical tool calls** | Same tool invoked with the same arguments more than `max_consecutive_identical_tool_calls` times in a row. |

Each threshold can be disabled individually by setting it to `0`. When `enabled: false`, none of them run.

**Actions**:

- `abort` — the current turn is cancelled and a `loop_detected` alert is emitted on the SSE event stream.
- `warn` — the agent keeps running, but the alert is still emitted so an operator can intervene.

Loop detector state is in-memory and resets on server restart. Set thresholds high enough to tolerate normal agent behaviour — for example, a long-running code-changing task may legitimately make many similar tool calls in sequence — and tune downward only after observing the alerts in practice.

## Emergency Control Commands

Three reserved commands give an admin sender immediate control over the server, regardless of which channel they arrive on:

| Command | Effect |
|---------|--------|
| `/stop` | Cancels every task currently in `running` or `queued` state, cancels all active turns, and emits an `emergency_stop` SSE broadcast. Tasks already in `draft`, `review`, or `accepted` states are untouched. |
| `/pause` | Sets a server-wide pause flag. Inbound messages from any sender are held in a bounded per-sender queue instead of starting agent work. |
| `/resume` | Atomically clears the pause flag and returns the original messages to the normal queue in arrival order. Consecutive messages can share one turn when their sender and route match. |

These commands bypass the per-sender rate limiter — a paused server can always be resumed by an admin. They are server-wide: there is no per-task or per-channel scope. Non-admin senders who invoke them get a permission-denied response and the agent state is unchanged.

`/stop` is reflected in the audit log and on the SSE event bus, so operators can see who triggered it and what was cancelled. Re-running the agent afterwards is a manual decision — there is no automatic restart.

## See also

- [Configuration § Full Config Reference](configuration.md#full-config-reference) — full YAML field reference and validation rules
- [Tasks](tasks.md) — per-task `tokenBudget` overrides supplement the global daily budget
- [Web UI & API](web-ui-and-api.md) — SSE event stream where governance alerts surface
- [Security](security.md) — guard chain, authentication, and isolation (governance and guards are complementary layers)
