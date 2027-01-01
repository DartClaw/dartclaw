# Scheduling

DartClaw supports periodic tasks via the built-in heartbeat job and cron-style job scheduling.

## Heartbeat

The heartbeat is a built-in scheduled job that checks `HEARTBEAT.md` at regular intervals (default: 30 minutes). A
non-empty checklist runs in a session unique to that cycle; a missing, empty, or unreadable checklist skips the fire
entirely -- it is not recorded as a failure and does not consume a retry.

### Configuration

```yaml
scheduling:
  heartbeat:
    enabled: true              # default; takes effect at runtime, no restart
    interval_minutes: 30       # default; requires a restart
```

`enabled` can be flipped at runtime from the Scheduling page or `PATCH /api/config`, in either direction and from either
boot state. `interval_minutes` requires a restart: a scheduled job's schedule is fixed when the job is registered, which
is the same contract the rest of `scheduling.*` already has.

### HEARTBEAT.md Format

Write a checklist of tasks for the agent to process:

```markdown
- [ ] Check server health at https://status.example.com
- [ ] Review error logs from the last hour
- [ ] Summarize any new GitHub issues in #dartclaw
```

The agent processes the entire checklist in a single turn. Results are logged but not persisted to the main session.

### Heartbeat Lifecycle

1. Read `HEARTBEAT.md` from workspace
2. If present and non-empty, dispatch to a session unique to that cycle, keyed `agent:main:cron:` plus a URI-encoded `heartbeat:<ISO8601>`
3. Otherwise end the fire quietly and stay on schedule

Workspace git sync runs on [its own schedule](workspace.md#git-sync), not on the heartbeat cycle -- turning the
heartbeat off leaves workspace versioning running.

Heartbeat does not curate personal memory. Enable the opt-in `memory-curation` job (`memory.curation.enabled`) when semantic curation is intended; use `memory_observe` for journal-style capture.

## Cron Jobs

Schedule recurring tasks with cron expressions, intervals, or one-time triggers.

The canonical job form uses `id:` and a structured `schedule:` block. The parser also
accepts `name:` as a compatibility alias for `id:`, and a bare cron string (e.g.
`schedule: "0 18 * * *"`) as a compatibility alias for `{type: cron, expression: ...}`.
Prefer the canonical form for new configs.

```yaml
scheduling:
  jobs:
    - id: daily-summary              # canonical key; name: is an accepted compatibility alias
      schedule:                      # structured form is canonical; bare string is an alias
        type: cron
        expression: "0 18 * * *"    # 6 PM daily
      prompt: "Summarize today's activity from the daily log"
      delivery: announce             # announce | webhook | none

    - id: health-check
      schedule:
        type: interval
        minutes: 5
      prompt: "Check system health"
      delivery: none

    - id: remind-dentist              # runs once, then removes its own entry
      schedule:
        type: once
        at: "2026-09-02T15:00:00"     # ISO-8601 instant
      prompt: "Remind me about the dentist"
      delivery: announce
```

A job created, edited or deleted through the `schedule_upsert` tool, the jobs API or the Scheduling page is loaded into
the running server before the write is answered — no restart, and no restart marker. The one exception is a tool
write under `scheduling.mutation.approval: operator`, which is parked until you approve it (below). A hand edit of
`dartclaw.yaml` still needs a restart: file reloads treat the whole `scheduling` section as restart-tier. On a lane
that reads untrusted channel content, turn approval on — or withhold `schedule_upsert` outright via
`agent.disallowed_tools` — see
[Hardening the primary agent for channel work](security.md#hardening-the-primary-agent-for-channel-work).

Channel turns cannot use `schedule_upsert` because jobs do not retain the originating conversation's authority.
A container must have a live harness turn to call the tool. Operators can schedule through the
deployment-authenticated MCP endpoint, the Scheduling page or the jobs API.

### Operator approval for tool writes

```yaml
scheduling:
  mutation:
    approval: operator          # none (default) | operator
```

Under `operator`, a `schedule_upsert` call from a model turn is validated exactly as today but not written: the job body
is parked in `<data_dir>/pending-schedule-changes.json` together with who asked (the MCP caller's identity, or the tool
name for the primary lane) and when, and the tool answers `{"id": ..., "pending": true, "changeId": ...}` instead of
`loaded`. Nothing changes in `dartclaw.yaml` or the running scheduler until you settle the change on the Scheduling
page, where a **Pending Changes** section lists every parked write with Approve and Reject buttons. Approve commits the
parked body through the same write path an unparked write takes, so the job is live when the toast appears; Reject
discards it. Both need an admin session. A parked change survives a restart. Approval re-checks only what host state
can have changed since parking — a one-time instant that has since passed, or a job id that has since become a
built-in — and refuses with the reason while leaving the change pending for an explicit Reject.

The pending list shows the full body being authorized: schedule, prompt or task title and description, task acceptance
criteria and auto-start choice, delivery, model, and effort. Parking accepts at most 100 changes or 1 MiB of compact
serialized UTF-8 JSON, whichever is reached first. A full queue refuses the new tool request and preserves every
existing request. A legacy file already over either limit still loads with a warning and remains settleable; new
requests stay refused until settlements bring it within both limits.

Approval removes the pending record durably before reporting success. If that removal fails after the config write,
DartClaw restores the previous `scheduling.jobs` value and reloads the resulting YAML. The error names any rollback or
runtime reload failure instead of claiming that the approval was cleanly rejected.

The mode gates the tool alone. The jobs API and the Scheduling page are authenticated operator surfaces and always
commit directly, whatever the key says. The default `none` keeps every surface as it was.

### Interrupted runs

On a verified PostgreSQL installation, each firing has a stable operation ID. The scheduler records execution
and delivery separately before calling the worker or receiver. A completed prompt can still have an uncertain
delivery. A queued step continues against a matching definition after restart. A prompt job stays queued while it
waits for a free worker, so stopping the server during that wait loses and holds nothing. A step interrupted after
dispatch holds that job until the operator supplies independent evidence. A failed prompt can retry automatically
only when the runner can prove the failure came before provider dispatch, such as a turn refused by the concurrency
cap, the daily budget, loop detection or worker startup, or a prompt blocked by an inbound guard.
When its retries run out, that fire settles as failed and the next one runs on schedule. A lost response can
hide a completed action even when the run reports zero tool calls. A turn that is cancelled, stalls or
exceeds its time limit also holds the job. It delivers nothing, never retries automatically, keeps a
one-time entry and raises the failure alert with the cause.

Before starting a restored database, compare its queued work and one-time entries with records kept outside
the backup. Hold anything that might have reached a receiver, including sends after capture. Remove only an
unchanged one-time definition that a receipt proves was consumed. If the backup predates a fire and the
outcome is unknown, stay offline. A missing reply leaves room for a late effect. Confirm a matching receipt
or prove both non-execution and exclusion of late completion before explicitly resuming. Recording the
disposition alone sends nothing. Keep `pending-schedule-changes.json` with that configuration so parked
proposals still require approval.

### One-time jobs

A `once` job has one scheduled instant. After the fire settles, the scheduler unloads the job and removes its
matching `scheduling.jobs` entry. If the instant passes during downtime, the server checks for outstanding
work tied to that exact definition. It keeps the entry for queued delivery or operator recovery and removes
an expired entry with no matching work as missed. A saved delivery resumes without rerunning the prompt.

Through the tool, the API and the page, a one-time job is written by passing `at` instead of `schedule`. Exactly one of
the two is accepted, and `at` must be an ISO-8601 instant in the future.

### Delivery Modes

| Mode | Behavior |
|------|----------|
| `announce` | Every open web page shows a notification that names the job and links to the run's conversation, and the result is sent to active DM peers whose rows omit `domains` or have no loaded row. The text is also recorded in each DM session it reached, so that session's next turn re-reads it from the transcript (that turn starts a fresh provider conversation). |
| `webhook` | Result POSTed to a configured URL |
| `none` | Result logged but not delivered |

An announcement counts as delivered when it reaches at least one open web page or one DM peer. If nobody is there, the
fire settles as undelivered: DartClaw logs a warning, does not send the result again, and runs the job at its next slot.
The result stays in the run's conversation. Turn on **Show background runs** in Runs, look for **not delivered**, and
open the row. Built-in callback jobs such as the knowledge inbox keep their result in the server log only. A DM send
that failed after it was attempted may still have arrived, so it holds the job as described under
[Interrupted runs](#interrupted-runs).

### Per-Job Model and Effort Overrides

Individual jobs can override the global `agent.model` and `agent.effort` settings:

```yaml
scheduling:
  jobs:
    - id: daily-summary
      schedule:
        type: cron
        expression: "0 18 * * *"
      prompt: "Summarize today's activity"
      delivery: announce
      model: claude-haiku-4-5 # override model for cost savings
      effort: low             # override effort level — passed verbatim to provider (Claude: low|medium|high|xhigh|max; Codex: low|medium|high|xhigh)
```

If not specified, the job inherits the global `agent.model` and `agent.effort` values.

Each scheduled job runs in its own session, isolated from user conversations.

### Run a job on demand

Run a configured prompt job immediately from the Scheduling page, the HTTP API, or the CLI:

```bash
dartclaw jobs run daily-summary
```

An on-demand run uses the same isolated cron session, retry policy, delivery mode, and failure alerts as a scheduled
fire. For a recurring job it does not change the timer or pause state, so paused jobs can be tested while remaining
paused. A job created or edited through the API is runnable at once.

Only one execution of a job can run at a time. A second request is rejected, and a scheduled fire that lands while an
on-demand run is active is skipped; the next recurring fire remains on schedule. For a one-time job the on-demand run
*is* its fire: the job is unloaded and its entry removed, so the pending instant never arrives.

### Run records

With PostgreSQL storage, `dartclaw serve` keeps one durable record per fire of a prompt job -- a config job, the
heartbeat, or a built-in prompt job such as `memory-curation` -- scheduled or on demand. A record holds the job id, start
and end time, status (`running`, `completed` or `failed`), the cron session of the last attempt, the last attempt's
error, and input, output, cache-read and cache-write token totals summed over every attempt. A fire that is retried is
still one record: it reads `completed` if a later attempt succeeds, and `failed` with the last error once every attempt
has failed.

Only a fire with a prompt to run is recorded. A heartbeat fire with no checklist, a fire skipped because the job is
paused or still running, and shell, task and callback jobs leave no record. A fire waiting for a free worker gets its
record once it has one. An unexpected error during that wait raises the failure alert, leaves no record and keeps the
fire queued: a recurring job retries it at its next slot, a one-time job on demand or at the next start. If the server stops while a fire runs, the
next `dartclaw serve` start marks that record `failed` with no end time and the error "The server stopped before the
fire finished.", so a failed fire stays visible after a restart. If that fire then runs again, its record starts over
and shows the outcome of the new run. Records are kept without limit. A record that cannot be
written is logged as a warning and the job runs as usual. The verified server counts each provider attempt under `cron:<id>`.
Standalone runs keep no schedule records.

Each fire shows on the runs list (`/runs`) as kind **Scheduled run** once **Show background runs** is on. It links to the
conversation holding the result, or to Scheduling when that conversation is gone, and a result nobody received reads
**not delivered**. It also has a row on the runs list's Metrics tab (`/runs/metrics`) and in `dartclaw metrics`, with its
tokens only: its human interventions and its time read n/a. See [Run outcome metrics](tasks.md#run-outcome-metrics).

### Dreaming

Turn on Dreaming in **Settings → Memory** and restart DartClaw. Scheduling distinguishes the saved setting from
the loaded job. One `dreaming` job runs daily at 03:00 in the server's local time zone. Scheduling shows the actual
next fire with its zone and the last outcome. Pause stops the timer. **Run now** and `dartclaw jobs run dreaming`
work while paused, and only **Resume** re-enables timer fires. An overlapping request starts no duplicate fire.

Dreaming reviews newly completed exchanges in eligible active conversations, including tool-free discussions. Each
completed range becomes progress for that conversation and audience only when its private review or validated empty
result commits. Earlier originals may resolve references and do not count as new progress. A new completion can make
an earlier preview stale. Results stay private. Use **Memory → Reviews** to inspect and decide on proposed changes.
Proposals stay there after the daily reset archives their conversation. An exchange after the review makes one stale.
For retained notes without a proposal, see **Handoff notes** in Reviews. In Slack or Google Chat,
use [`/session-summary saved`](context-engine.md#publish-a-decision-from-its-thread) in the original conversation.

Journal makes observations from daily logs. Separately enabled curation can change canonical memory within its own
scope. Both can stay off when running Dreaming.

One fire may consider 24 sources, dispatch four model calls, supply 96 KiB of input and reserve 6,144 output tokens,
with a one-minute deadline. If the remaining budget cannot cover the next call, the next fire resumes with that conversation. A call reviews at most 12 new exchanges and may consult four earlier exchanges from that
conversation. On PostgreSQL, Dreaming follows each completed answer to its
original request even when unrelated transcript data separates them by more than 8 MiB. A conversation with
32 protected receipts defers new proposals until space opens. An interrupted fire resumes after the range saved
with its review. The background worker yields to foreground work when they need
the same worker capacity. Automatic extraction requires a tool-denied Claude worker and uses pinned Haiku 4.5.
Before each call the fire reserves
US$0.45 against its US$1.80 ceiling. The [provider's native cap](https://code.claude.com/docs/en/cli-reference) backs
the reservation at the process boundary. Run history reports only provider-supplied costs and usage and says
`unavailable` for amounts it cannot establish.

An empty fire makes zero model calls. A scan that finds nothing still records the covered exchanges. Other outcomes
show refused, deferred or interrupted work. An interrupted or invalid range leaves its cursor unchanged. The next fire
can continue after the most recent committed range. The [Runs](#run-records) page includes Dreaming fires under
**Show background runs** and links back to Scheduling. History stores counts, usage, reported cost and status.
Originals, source IDs, findings and proposal values stay out of the record.

### Memory journal

The opt-in journal supplies today’s admitted daily-log records from the selected private corpus in a bounded prompt.
Its only DartClaw tool is `memory_observe`. Ambiguous legacy records remain available for operator inspection.

### Memory curation

`memory.curation.enabled` registers a built-in `memory-curation` prompt job on `memory.curation.schedule` (default
`0 3 * * *`, after the journal's 22:00 default so a run sees that night's observations). It behaves like every other
built-in prompt job: pause and resume it from the Scheduling page, run it on demand with `dartclaw jobs run
memory-curation`, and observe the run in the server logs and its [run record](#run-records); the built-in job's delivery is `none` and is
not configurable.
A refused `memory_apply` change set is logged at WARNING by `MemoryApplyService` with the failure kind and reason (for
every caller, not only this job), so a run that proposes nothing acceptable is visible without reading the model's reply.

Each fire composes its own prompt from a bounded snapshot of the current corpus, and the entries in that snapshot are
the only ones the run may change. A `memory_apply` call from the run naming any other entry is refused as a whole set,
with the offending operation reporting that its target or source was not in the bounded snapshot — the run cannot
rewrite entries it was never shown. The scope covers only that run: an ordinary `memory_apply` caller is unaffected.

While `memory.curation.enabled` is set, a `scheduling.jobs` entry claiming the `memory-curation` ID is refused at config
load as a duplicate job ID, the same way `memory-journal` is.

### Shell jobs

For Slack, the built-in [history feed](slack.md#history-feed) imports channel history and thread replies when `channels.slack.history_feed` is enabled.

A `type: shell` entry runs a command instead of a model turn. It exists for a credentialed data feed the agent only
reads — a process holding a token that fetches data on a schedule — so the feed lives on the scheduler the deployment
already runs, with the same cron and interval schedules, `enabled`, `retry.*`, failure alerting and on-demand run as
every other job.

```yaml
scheduling:
  jobs:
    - id: mail-feed
      type: shell
      schedule: "*/15 * * * *"
      command:
        - /usr/local/bin/hey
        - mail
        - --json
      env:
        FEED_TOKEN: mail-api-key
      output: mail.json
      timeout_seconds: 60
      retry:
        attempts: 2
        delay_seconds: 30
```

**The command.** `command` is an argument vector, executable first and by absolute path — no shell is involved, so
nothing is quoted, word-split or glob-expanded. There is no `stdin`, no `PATH` knob and no streaming output. The
command runs with the data directory as its working directory.

**The credential.** Each `env` value names a `credentials.<name>` entry — never the secret itself. Only an
`api_key` entry with a non-empty value can be presented; an entry that is absent, is a `github-token`, or resolves to
an empty value is refused, and the whole job is skipped with the reason in the log. The resolved value reaches the
child process and nothing else: it is not written back to `dartclaw.yaml` and never appears in the job's logged
result. The child sees only the named credentials plus a minimal environment (`PATH`, `HOME`, `TZ` and similar) —
the server's own `*_TOKEN`, `*_API_KEY` and `*_SECRET` variables are stripped before the credential is overlaid.

**The output.** Set `output` to a relative path under `<data_dir>/feeds/` or to `inbox:<name>.evidence.jsonl` for
a drop in the knowledge inbox. The inbox target takes one filename with a non-empty stem and no path separator,
colon, or NUL. The parser refuses absolute paths and paths that escape `feeds/`. On a clean run stdout atomically
replaces the destination. The file is owner-only on POSIX and inherits the data directory's ACLs on Windows.
The agent reads files under `feeds/` with `file_read`. The inbox ingests evidence drops on its next pass.

**When a fire fails.** A non-zero exit, a timeout, stdout over 16 MiB, stdout that is not valid UTF-8, an unwritable
output, an exit-0 run whose output pipe another process still holds open two seconds later (a backgrounded helper
with inherited stdio), **and an exit-0 run that wrote nothing to stdout** all fail the fire. Each is retried per `retry.*` and then
raises the usual failure alert, and none of them writes a file: the previous run's feed stays exactly as it was. Zero
bytes is deliberately in that list — a legitimately empty payload is still `[]` or `{}`, and silently replacing a good
feed with an empty file would give the agent an authoritative-looking empty answer with no alert. The logged result of
a good run names the byte count and the exit code, never the document.

`timeout_seconds` defaults to 300. A command that outruns it is terminated (SIGTERM, then SIGKILL) and the fire fails.

**No one-time schedule.** A shell job must be recurring — cron or interval. A one-time (`at:`) job removes its own
entry from `dartclaw.yaml` once its instant is behind it, and a shell entry is the operator's to write and remove, so
`at` on a `type: shell` entry is refused at parse and the entry is not loaded. Every other job kind still takes it.

**File-only.** A `type: shell` entry exists only by editing `dartclaw.yaml`. Every write surface refuses one — the
jobs API, the Scheduling page and the `schedule_upsert` tool — so the kind is unreachable from chat. The Scheduling
page lists a shell job as a run-only row: it can be run on demand, not edited or deleted. Because `scheduling` is a
restart-tier section, a hand edit is applied at the next restart.

**Trust and limits.** The command is operator-declared configuration carrying the same trust as `credentials.*`: no
guard runs over it, and nothing validates what it does. A containerized agent lane does not see the host data
directory, so a feed under `<data_dir>/feeds/` is readable by host-lane agents only; there is no `feeds/` mount
convention for containers. Use snapshots for shell jobs that write to the inbox. A later fire replaces a drop still
waiting at the same filename. [Worked evidence feed](recipes/04-knowledge-inbox.md#worked-example-commit-history-as-evidence)

## Scheduled Task Jobs

To schedule reviewable tasks (instead of prompt jobs that run and deliver immediately), add a job with `type: task` to `scheduling.jobs`. The task goes through the standard [review flow](tasks.md#review-workflow) when it runs and lists on the runs list (`/runs`).

```yaml
scheduling:
  jobs:
    - id: daily-maintenance-review
      type: task
      schedule: "0 9 * * 1-5"
      enabled: true
      task:
        title: Daily maintenance review
        description: Review maintenance items and prepare a code change if needed.
        acceptance_criteria: Tests stay green and the worktree is ready for review.
        auto_start: true
```

Task jobs take a cron schedule only, identify by `id` (rather than `name`) and do not use the `delivery` or `prompt` fields. See [Tasks](tasks.md) for the task lifecycle, worktree behavior, and the full task job schema.

## Session Maintenance

When configured, session maintenance runs as a built-in scheduled job alongside user-defined cron jobs.

### Configuration

```yaml
sessions:
  maintenance:
    mode: warn               # warn | enforce
    prune_after_days: 30     # archive inactive sessions (0 = disabled)
    max_sessions: 0          # cap active sessions (0 = unlimited)
    cron_retention_hours: 168 # clean orphaned cron sessions (0 = disabled)
    schedule: "0 3 * * *"   # cron expression ("" or disabled = off)
```

### Pipeline

Maintenance runs three stages in order:

1. **Prune stale** — archive sessions with no activity for `prune_after_days`
2. **Count cap** — archive the oldest sessions when count exceeds `max_sessions`
3. **Cron retention** — delete cron sessions whose job is no longer configured and older than `cron_retention_hours`

Protected sessions (main, active channel, active cron) are never pruned.

### Modes

| Mode | Behavior |
|------|----------|
| `warn` | Log what would happen but don't modify sessions |
| `enforce` | Apply archival and deletion |

Set `schedule: ""` to disable automated maintenance entirely.

### CLI

Run maintenance manually without a running server:

```
dartclaw sessions cleanup           # uses config mode
dartclaw sessions cleanup --dry-run # force warn mode
dartclaw sessions cleanup --enforce # force enforce mode
```

Offline cleanup protects enabled channels, loaded recurring jobs under their effective workspace keys
and sessions with unsettled schedule effects. After a job is removed or spent, its isolated session expires
under cron retention. Daily and idle reset rotate only nonempty reusable job sessions and retain their workspace.
Use `--dry-run` to check the proposed changes before applying them.
