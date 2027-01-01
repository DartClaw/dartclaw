# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

When pinning a release, use `## [<version>] - YYYY-MM-DD` with the date from `date +%Y-%m-%d`.
`dev/tools/check_versions.sh` checks the first release heading against the pinned version.
Keep draft notes above it until then. Never use an `Unreleased` heading.
Record each deprecation once, in the release that deprecated the key.
See [Deprecated Keys](docs/guide/configuration.md#deprecated-keys) for the settings still accepted today.

## [0.33.0] - 2027-01-01

### Upgrade and breaking changes

**Installation.** Fresh server setup pairs a separate PostgreSQL database with a protected
`.dartclaw-installation` file. Keep the previous binary and both previous stores together.
[Setup and restore](docs/guide/postgresql.md#fresh-installation-for-033).

**Server storage.** Start a [fresh installation](docs/guide/postgresql.md#fresh-installation-for-033).
PostgreSQL now stores durable conversations and recovery records. Startup and writer recovery read schema
metadata in batches to reduce database round trips. Restore the matching installation marker,
protected attachment directory and workspaces with the database. Serving waits for writer recovery.
Stop the server before enforcing cleanup or rebuilding indexes.
Cleanup reports retained copies by store. Operators can prune managed artifacts after terminal task deletion
under the task age policy and explicitly purge withdrawn Slack evidence by locator and content digest.
Remove `sessions.maintenance.max_disk_mb` from existing configurations. Cleanup ignores this obsolete
setting. Archived history stays available regardless of directory size. Standalone workflow runs still use local files.

**Attachments.** The server keeps original files in a protected `attachments/` directory.
Back it up with the [matching database and installation marker](docs/guide/postgresql.md#fresh-installation-for-033).

**Configuration.** Startup now refuses an unknown key inside a named entry, such as a misspelt
`denied_tools` under `agent.agents.<id>` or a misspelt key in a channel allowlist row. Earlier versions ignored most of
them. The error lists every path. Correct or delete each in `dartclaw.yaml`, then start again. Extra keys under
`providers.<id>` still load. Eight retired entry keys load with a warning
([Deprecated Keys](docs/guide/configuration.md#deprecated-keys)).
`PATCH /api/config` and `dartclaw config set` now merge a map of named entries by name. An entry you leave out stays,
where it used to be deleted. Send `null` to delete one ([Update configuration](docs/guide/web-ui-and-api.md#update-configuration)).
`dartclaw config get` no longer calls a valid key unknown when the server does not report its value.

**Removed settings.** These settings did nothing, or not what their name said. All but the first load with
a warning ([Deprecated Keys](docs/guide/configuration.md#deprecated-keys)).
- `gitStrategy.promotion: rebase` squashed instead. It now fails validation; use `merge` or `none`.
- `projects.<id>.clone.strategy: sparse` made a full clone.
- `usage` and its `usage.jsonl` file. Use `governance.budget.daily_tokens`.
- `search.default_depth`.
- `security.bash_step.extra_strip_patterns` never filtered step output. Use `security.bash_step.env_allowlist` to limit
  what a step sees.
- `channels.google_chat.mention_patterns`, `max_chunk_size` and `response_prefix`, `channels.signal.response_prefix`, and
  `channels.google_chat.quote_reply: native` (use `sender`).

**ACP agents.** Goose and Vibe run on the host, outside DartClaw's guards and containers, so startup is
refused until each `harness.acp.agents.<id>` entry sets `runs_unguarded_on_host: true`. `dartclaw doctor` reports an
entry the server would refuse as a failure. `topology`, `verification`,
`model_provider`, `required_builtins`, `requires_guard_mediation`, `container_isolation_required` and
`container_profile` never protected an agent and are ignored with a warning. `GET /api/providers` no longer returns
`securityClassification` or `validationEvidence`.

**Channel threads.** A chat thread no longer binds to a task. `/bind`, `/unbind`, the `task_bind` and
`task_unbind` tools, the Bound Channels list on the task page and `features.thread_binding.*` are removed. The config key
loads with a warning, and stored task bindings are ignored. Task notices still go to the conversation the task came from,
and a workflow run keeps the thread it opened.

**Google Chat.** Space Events now follow `channels.google_chat.require_mention` (default `true`), as Slack
does: a mention opens a thread, replies in that thread need no mention, also after a restart, and other messages are
dropped. Set `require_mention: false` to keep answering every message. Mentions in a space are now answered when
`bot_user` is unset. [Google Chat configuration](docs/guide/google-chat.md).

**Task goals.** DartClaw removes the `/api/goals` endpoints, a task's `goalId`, the goal field in
the New Task dialog, the goal text in the task prompt, and the `Goal`, `GoalService` and `GoalRepository` types in the
SDK. `POST /api/tasks` ignores a `goalId`. Put shared context in the task description, the project's instruction files
or a workflow. Goals already stored stay in the database or `execution.json`, unread.

**Improvement proposals.** Replace your 0.32 copy of `propose-improvements` with the
[new starting point](plugin/workflows/propose-improvements.yaml) when you update the plugin. Its step edits the
project's own `workflows/*.yaml` and `.agents/skills/`, and the run opens one pull request citing the runs behind each
change. Suggestions for AndThen skills, and for the project's `.claude/skills/`, which Claude Code does not let an
unattended step edit, are in the run's `skill_suggestions` output. The Improvements page, stored proposals, approval rate and
the `improvement_proposals` output schema are removed. The signal window defaults to the last 30 days.
A workflow that publishes but changed no file now completes with `publish.status: unchanged`, with no push and no pull
request, where it used to fail.

**Command line.** List commands print full IDs you can pass to `show`.
- `dartclaw --config X service ...` acts on the instance X names; it used to ignore X.
- `dartclaw-workflow validate` and `cleanup-skills` read the same config as `run`, including `./.dartclaw/dartclaw.yaml`.
- `init --launch background` and `--launch service` wait for the server and exit 1 when it does not come up.
- `sessions messages --limit N` shows the newest N, not the oldest. It and `tasks list` refuse an invalid `--limit`.
- `rebuild-index --json` prints failures as `{"error": ...}`. `config set` prints `Applied` or `Saved (restart required)`.

**Removed endpoints.** Nothing in DartClaw called these.
- Tasks: `POST /api/tasks/<id>/checkout`, `GET /api/tasks/<id>/artifacts` and `/artifacts/<id>`,
  `/api/tasks/<id>/bindings`, `GET /api/tasks/sidebar-state`, `GET /api/agent-executions/events`.
- Settings and scheduling: `POST /api/settings/git-sync/toggle`, `GET /api/settings/runtime`,
  `POST /api/scheduling/jobs/<name>/toggle`, `PUT /api/scheduling/jobs/<name>`, `/api/scheduling/tasks`,
  `/api/config/guards` (`/api/config/guards/test` stays).
- Other: `GET /api/channels/pairing-counts`, `GET /api/memory/status`, `POST /api/memory/prune`,
  `POST /api/sessions/<id>/turn/stop`, `GET /api/sessions/<id>/export` (use `POST`).

**SDK.** Types and events nothing used are removed from `dartclaw_core` and its siblings:
- Memory and tasks: `MemoryEntry`, `parseMemoryEntries`, `MemoryCorpusFileMutation`, `MemoryCorpusMutation`,
  `MemoryCorpusService.updateFiles`, `TaskLegacyRefusal`, `taskTypeStoragePlaceholder`, `TaskEventKind.fromName` (use
  `values.byName`).
- Events: `WorkflowCliStallEvent`, `OutboundMcpGovernanceEvent`, `ContextResearchMetricsEvent`, `StepSkippedEvent`,
  `WorkflowSerializationEnactedEvent`, `CompactionCaptureEvent`, `ContainerStartedEvent`, `ContainerStoppedEvent`.
- Pages and decoders: `DashboardPage`, `PageRegistry`, `PageRouteDeclaration`, `DashboardNavigationExclusion`,
  `TurnTraceSummary.fromJson` and `TurnLimitBreach.fromJson`.
- Server hooks: `DartclawServer.registerDashboardPage`, `registerGuard`, `registerChannel` and `onEvent`, with the
  sidebar's Extensions group. `registerTool` stays.
- Other: `CompactionCaptureStatus`, `ContextResearchMetrics`, `ContextResearchMetricsSink`,
  `WorkflowLegacyIterationStateFailure`, `ChannelResponse.replyToMessageId`, `GoogleChatRestClient.deleteMessage`, and
  the `trigger` and `timestamp` arguments of `AgentExecutionRepository.update`.

**WhatsApp pairing.** `POST /whatsapp/pairing/code` and `GowaManager.requestPairingCode` are removed. Pair by QR code.

**Task events.** `task_event` frames on `/api/tasks/events` no longer carry `iconChar`. Use `kind` or `iconClass`.

### Server operations and recovery

**Serving.** The server exposes `storage.ready` on [`/health`](docs/guide/postgresql.md#initialize-and-check-readiness).
During recovery ordinary requests receive HTTP 503 and delayed work loses permission to dispatch.

**Operator recovery.** Inspect held IDs while serving, quarantine restored work before startup and
settle a verified outcome with the offline writer. [Operator commands](docs/guide/cli-operations.md#operator-recovery)
and [restore steps](docs/guide/postgresql.md#back-up-and-restore).
Startup verifies required index keys and uniqueness rules. Operators can read Slack evidence digests
while serving. Edits still require the maintenance lock.

**Scheduled jobs.** Past-due one-time jobs keep their matching definitions for recovery. A failed scheduled prompt requires
operator review when the runner cannot rule out provider dispatch. A turn refused by a limit or worker startup
retries, then settles as failed. A cancelled or timed-out turn is held and raises the failure alert.
A scheduled prompt still waiting for a free worker when the server stops runs after the restart.
Its run record then shows that run's outcome, and Dreaming keeps running after a stop in the middle of a start.

**Chat history.** An open chat page no longer slows down as its history grows. It refreshes from
`GET /api/sessions/:id/conversation-state?view=current`, which returns unsettled work and pending approvals. The
response without `view` is unchanged.

**Tool output and shutdown.** Binary tool output no longer blocks a conversation. Stopping the server while a worker starts no longer
waits for that worker's handshake.

**Setup.** Manual setup saves the database reference for `doctor --fix`, checks an exported URL first and can be rerun
before the URL is set. Rerun `init` after `doctor --fix`, before starting the server, to create the workspace
and `ONBOARDING.md`. Inside the instance root, setup accepts only `dartclaw.yaml` as the config path.

**Workflow recovery.** The server checks each result before
confirmation, including every output a shell step declares, and accepts corrected output for an unreadable receipt. Operators can repeat file verification after
a lost reply.

**Retrieval and indexing.** Retrieval status checks readable workspaces and conversations, plus vectors in hybrid mode.
The attention page no longer loads stored request text. Hybrid status counts missing vectors in the database, so
it also works above 65,535 documents.
Index repair, whole-corpus reads, vector rebuilds and run metrics no longer fail above that count.

**Scheduled work and usage.** The verified server tracks [execution and delivery](docs/guide/scheduling.md#interrupted-runs)
separately, retires matching spent one-time definitions on restart and records [daily usage](docs/guide/governance.md#daily-token-budget)
once per admitted attempt. Standalone workflows retain private checkpoints.

**Private reviews.** On a replacement host, reopen an interrupted approval or reversal to check its
workspace receipt. Restore the matching workspace and database together. Dreaming can now review completed
exchanges past the previous 8 MiB scan window on PostgreSQL.

### Conversations, channels and search

**Conversation storage.** On the server, reopening a conversation preserves
message IDs, positions and pinned workspaces. Reset archives the active route and opens its successor in one
transaction. Clearing a web chat retires that lifetime’s history and search results while branch copies stay readable.

**Conversations.** The installed server restores queue edits, verified files and branch links together.
After a restart, it holds unsent follow-ups for you to release or remove. A provider request whose outcome is
unknown stays blocked against duplicate dispatch. Earlier tool output no longer slows each new tool call and reply.
[Conversation and queue state](docs/guide/web-ui-and-api.md#conversation-and-queue-state).

**Channel continuity.** The server keeps run thread bindings, acknowledged paused messages and
admitted event IDs across host replacement. Native reply parts and work notifications record delivery separately.
A missing receiver acknowledgement blocks a duplicate post. [Channel delivery evidence](docs/guide/postgresql.md#channel-delivery-evidence).

**Channel access.** Approving a pairing now asks whether to grant development access. The confirm API takes an
optional `development` boolean and answers with a `notice` when the contact cannot chat. Startup and `dartclaw doctor`
also warn about direct-message rows and `open` access that cannot chat. The Contact/CRM recipe is removed, because channel
conversations cannot write memory. `channels.whatsapp.response_prefix` is now applied: replies start with the instance
name, and an empty value means no prefix. `attach_media` reports `channel_cannot_send_files` where it used to claim
delivery on Slack, Google Chat and Signal, or after a failed WhatsApp upload.

**Search.** The installed server repairs missing conversation and evidence hits from live originals.
Offline rebuild covers all three corpora. Hybrid search keeps keyword matches available while embeddings
catch up. Research accepts an explicit `as_of` and returns host-verified graph intervals and evidence dates.
[Repair search](docs/guide/search.md#postgresql-language-aware-search) · [Check a decision](docs/guide/context-engine.md#read-decisions-and-research-coverage).

**Knowledge.** The server checks complete wiki merges before writing, resumes confirmed imports and keeps same-name originals separately. Evidence locators are limited to 2,048 encoded bytes. Slack history keeps its original audience during replay. [Correct or withdraw a record offline](docs/guide/slack.md#correct-or-withdraw-slack-evidence).

### Tasks and workflows

**Tasks.** When the server restarts, confirmed task results and review decisions survive without repeating
a merge, push or pull request. A channel revision returns to review before its reply is posted.
[Check an interrupted task](docs/guide/tasks.md#after-a-restart).
Startup keeps the stale worktrees of workflow runs, and those that match no task, and logs their paths. Before, a
paused run could lose its only copy of uncommitted work. [Remove one safely](docs/guide/projects-and-git.md#stale-worktree-reaping).
A worktree task with its own `reviewMode: auto-accept` now has its changes merged or pushed before it is accepted. A
conflict, a failed push, an execution-surface change or a project task without changes leaves it in review. Accepting a task of the local repository first commits
what the agent left uncommitted, which the merge used to leave out.
A workflow task's configuration no longer repeats its token counts (`_workflowInputTokensNew`,
`_workflowCacheReadTokens`, `_workflowOutputTokens`). The step record holds them, and older tasks still load.

**Task merges.** Accepting a task no longer stashes or loses your untracked files. A merge that would overwrite an
untracked or ignored file is refused, names the files and leaves the task in review.
When Git refuses the squash commit, for example without an identity or with a failing signer, the checkout is restored, the
reason is shown and other tasks can still merge. A task refused for a conflict can be accepted again after its target
branch has moved.

**Workflows.** Protected servers resume the saved workflow and checkout at the last committed cursor.
Failed server runs keep their local integration branch and recorded worktrees for retry, even when clean.
An interrupted Bash or Git request with an unknown outcome blocks conflicting work until the owner records evidence.
The [run list](docs/guide/web-ui-and-api.md) now returns summaries. Open the run ID for its definition and outputs.

**Workflow budgets.** When a task is cancelled and its token usage is unavailable, a workflow with
`maxTokens` now fails at the interrupted step in every scope. After a temporary read error, `workflow retry`
counts the recovered usage once and checks the budget before repeating the interrupted work.
Before upgrading, use the original version to finish standalone runs waiting for usage from a parallel
group or a `foreach` item. The new version refuses those older checkpoints to avoid repeating work.

**Resume and sync.** Resuming or retrying a server workflow repeats a failed shell step, promotion or publish, where
it used to return the recorded failure. A blocked or conflicted for-each item runs its shell steps again when it starts over. With
`escalation: serialize-remaining`, a conflicted item is promoted again in its serial pass instead of failing on the
recorded conflict. The run metrics page loads session usage in one query. Workspace git sync pushes a branch with no
upstream to `origin` and tracks it; an upstream you configured is kept.

**Skill cleanup.** `workflow cleanup-skills` no longer follows a workspace's Git metadata to edit an
unrelated repository's exclude file. It skips symlinked skill directories and limits exclude edits to configured
project repositories and the current directory's own repository. [Cleanup scope](docs/guide/cli-reference.md#workflow-cleanup-skills).

### Providers, security and scheduling

**Default Claude model.** With no `agent.model` set, DartClaw no longer forces `opus[1m]`. Claude Code picks the
model: the `model` in its own settings, else its default for your account, which is Sonnet for a `claude setup-token`
login. Set `agent.model: claude/opus` to keep Opus.

**Guards and providers.** Claude's `Monitor` and `PowerShell` tools now pass the same shell guards and tool policy as
`Bash`: a policy entry for one covers all three, and read-only tasks refuse PowerShell. Codex
`approval: unless-allow-listed` works again with codex-cli 0.180.0, which rejected every turn. Startup warns when
`agent.max_turns` is set for a provider that ignores it; only Claude enforces it.

**Sign-in.** The login page counts wrong tokens against the same limit as the API: after 5 in a minute from one
address it answers 429. Failed logins, gateway and MCP authentication and webhook verification are recorded in the guard
audit log as `FailedAuth`, with one warning each, up to 20 per minute per source. Slack signature failures used to appear
as `slack_signature`. Google Chat token rejection details are logged at `FINE`.

**Scheduling settings.** Loop detection no longer refuses a healthy recurring job after `max_consecutive_turns` runs.
Agents the job calls still count. An empty `sessions.maintenance.schedule` in `dartclaw.yaml` now turns maintenance off,
as documented. Several setting descriptions are corrected: file reload listens for SIGUSR1, not SIGHUP, and
`dm_scope: per-contact` matches the sender ID each app reports.

### Web interface and notifications

**Settings and task controls.** Slack has its own Settings card and channel page, with access modes, allowlists and pairing
approval. A settings change the server could not start with, such as one that breaks Slack, is refused, also through
`PATCH /api/config`. An `@word` that matches nothing no longer blocks sending. A failed or interrupted task outside a
workflow can be re-queued from its page. A failed WhatsApp disconnect shows its error. "New task" no longer depends on
which channels or jobs are configured. Settings shows the real authentication mode, and Google Chat is "Enabled" where
it claimed to be connected. Session info shows the recorded cost, marked "partial" when some turns reported none.
Removed because they did nothing or were false: the Health Storage card, "Remember this device", grouping by project,
"Mark all read", and Fetch on projects without a remote.

**Refresh, navigation and accessibility.** A background refresh that keeps failing shows one message until it recovers, instead of a new one on
every attempt. Once dismissed, it stays away until the refresh recovers and fails again. A sixth message on screen no
longer freezes the page. Closing a dialog opened from the top bar menu returns focus to the menu button. Browsing the Knowledge page reaches every item, where it used to stop at 50 in each layer. It shows "Page N" in place
of a total that could be wrong, and a count that stops short ends in "+".
A disabled channel has a muted dot, distinct from an idle one. Muted text in the light theme is darker.

**Notifications and pending reviews.** A scheduled `announce` result now shows a notification on open web pages, with a link to
the run. A result nobody received is marked not delivered in Runs. Memory proposals you have not reviewed stay in
Memory → Reviews when a reset or archive ends their conversation. New temporary chat is shown disabled, with the reason,
where the host cannot offer one. Onboarding restarted with `dartclaw init --personalize` on a running server can finish.

### Development notes

**Core storage.** DartClaw core grew from 35,915 to 36,378 lines (+463) to keep writer handover, installation validation and atomic conversation indexing in the existing storage owners. The approved target rises from 32,652 to the measured 36,378 lines. The 10% margin stays in force.

**Channel storage.** Core grew from 39,819 to 40,165 lines (+346) to commit native event identities
with their turns, restore held messages and record a receipt for each outbound part. The maintainer approved raising
the target from 36,378 to the measured 40,165 lines with the existing 10% margin.

**Runtime.** Task recovery grew the runtime from 95,620 to 96,300 lines (+680).
The existing task owners now record dispatches, check Git and file evidence after a restart and commit
channel revisions before posting. The approved target rises from 87,070 to the measured 96,300 lines with the 10% margin.

## [0.32.1] - 2026-12-29

### Changed

- Turn traces and task events retain up to 128 finalized tool calls per turn, up from 64. Longer turns keep
  the first 127 records and the latest one. Raw events and pending calls remain capped at 64 each.

### Fixed

- Claude Code and Codex can stop during startup or when the CLI stops reading input. A process that exits during
  initialization now reports its exit code immediately.
- Claude Code rejects unsuccessful initialization and ignores late background task receipts when collecting
  the next turn's answer and usage.
- Codex no longer waits for its own root thread when a child reports an interaction with it.
  Codex keeps waiting for an active child after a late completion from its previous turn. A missing child
  completion can now produce an explicit error with incomplete usage once inactivity is confirmed.
- Provider startup checks share a 15-second budget. Workflow preflight allows 15 seconds per local authentication
  or plugin check and two minutes for a model request that lists skills. Timed-out probes are terminated.

## [0.32.0] - 2026-12-25

### Upgrade

**Breaking** — `implement-plan` replaces the built-in workflows `implement-prd` and `implement-story`. There is no
alias: a start by either old name fails as an unknown workflow. `implement-plan` runs a plan that already exists, so
write the plan and its specs with `andthen:plan` first, then rename the workflow in your scripts and scheduled jobs.
`FEATURE` is now the directory of an AndThen plan, or the spec file of one story in it.

**Breaking** — An instance custom definition in `<data_dir>/workflows/custom/` now replaces a built-in of the same
name; before, the built-in won. Rename or remove a custom definition that should not take over the built-in's runs.

**Breaking** — An edit kept in `<data_dir>/workflows/built-in/` stops applying: built-in workflows are read from the
binary and that directory is no longer read. The first command that loads definitions says so once and leaves your files
in place. Move an edited definition to a project's `workflows/` or to `<data_dir>/workflows/custom/`.

**Breaking** — `workflow list --json` reports `source` as `builtIn` for a built-in where it reported `materialized`, and
as `instance` or `project` for your own definitions where it reported `custom`. Update scripts that match the old values.

**Breaking** — `implement-plan` is the only built-in workflow. `code-review` and `propose-improvements` are starting
points under `plugin/workflows/`: a start by either name fails as an unknown workflow until you copy the file to the
project's `workflows/` directory or to `<data_dir>/workflows/custom/`. See
[Starting points](docs/guide/workflows.md#starting-points).

**Breaking** — A `github.triggers` entry must name its `workflow`, which no longer defaults to `code-review`, and
`github.enabled: true` needs at least one trigger. DartClaw refuses to start on a configuration that leaves either out,
naming the key, and the config API and the settings page refuse to save one.

**Breaking** — DartClaw's skills come from the `dartclaw` plugin, no longer from the binary. Install it in each harness
that runs workflows, at DartClaw's version, before you run `implement-plan`:

- Claude Code: `claude plugin marketplace add DartClaw/dartclaw@v0.32.0 && claude plugin install dartclaw@dartclaw`
- Codex: `codex plugin marketplace add DartClaw/dartclaw@v0.32.0 && codex plugin add dartclaw@dartclaw`

Update the plugin after every later DartClaw upgrade. In your own definitions, rename `dartclaw-discover-andthen-plan`,
`dartclaw-merge-resolve` and `dartclaw-propose-improvements` to `dartclaw:discover-andthen-plan`,
`dartclaw:merge-resolve` and `dartclaw:propose-improvements`. `dartclaw-validate-workflow` is removed; run
`dartclaw workflow validate`. Container steps no longer carry any skill, so a workflow that uses one, `merge_resolve`
included, needs `tasks.execution: host`. See [The DartClaw Plugin](docs/guide/andthen-skills.md#the-dartclaw-plugin).

**Breaking** — Workflow roles without their own setting follow `agent.provider`, `agent.model` and `agent.effort`. Before,
the `workflow` role ran on `claude` and the `reviewer` role on `claude-opus-5` whatever provider you had configured, so a
Codex-only setup sent every `implement-plan` step to Claude. On a Claude setup the reviewer model changes too: reviews now
run on `agent.model`, or on the harness default when that is unset. To keep the old values, set
`workflow.defaults.workflow.provider: claude` and `workflow.defaults.reviewer.model: claude-opus-5`. See
[Choosing Defaults](docs/guide/workflows.md#choosing-defaults).

**Breaking** — `agent.model` and role models no longer cross providers. `agent.model` reaches only workers on
`agent.provider`, and a workflow role's model only steps and roles on its provider. A task, logical agent or workflow
role on another provider without its own model now runs on that harness's default model, where it was launched with a
model of the first provider. Set the model beside the provider if you want another one.

**Breaking** — `workflow run --no-skill-bootstrap` is removed and fails as a usage error, because no run copies skills any
more. Remove it from your scripts.

### Workflows

- Claude and Codex now report a missing subagent result when provider status confirms work has ended and the expected completion is absent. A status check alone cannot release a partial answer.
- The task budget now gates the final formatting request and its retry. Step receipts preserve fresh input tokens even when cache reads outnumber them.
- Codex reports rejected starts immediately and treats interrupted turns as cancelled. A successful turn waits for its subagents, including resumed ones, so their usage counts against the originating budget. Late guard decisions cannot authorize tools for the next turn.
- A tool call still holds the stall clock when more than 64 calls overlap and its details drop out of history.
- Claude steps no longer wait for a second notification when `SendMessage` returns a resumed agent’s report directly or when Claude delivers a background report mid-turn. If Claude starts a notification turn before returning the launch result, DartClaw waits for the reply.
- `implement-plan` runs a plan's open stories in dependency order, or one story of it, and refuses any other input at its first step. It also refuses a plan in which a story to run depends on a `skipped` one, naming both. Gone with the old workflows are plan and spec authoring, `PLAN_REVIEW` with its plan approval, the per-story review with its remediation loop, and the `dartclaw-discover-andthen-spec` skill. [Built-in workflows](docs/guide/workflows.md#shipped-workflows-as-worked-examples)
- A project can keep its own workflow definitions in its `workflows/` directory. They apply to that project's runs only and win over an instance custom or built-in definition of the same name. A standalone run that names no project works in the current checkout and uses no project's own definition. `workflow list`, `show` and `run`, the workflow API, the MCP workflow tools, the GitHub webhook and the Workflows page all resolve them per project. [Where definitions come from](docs/guide/workflows.md#where-definitions-come-from)
- A project's own definition that fails to load stops every start and `workflow show` of that name for that project, naming the file and its errors, instead of running the instance's definition or the built-in. Fix or remove the file and start again, with no restart. [Where definitions come from](docs/guide/workflows.md#where-definitions-come-from)
- The new `dartclaw:workflow` skill in the `dartclaw` plugin writes, adapts, validates and updates a project's own workflow definition in Claude Code or Codex, and starts no run. `dartclaw workflow schema` prints the installed version's workflow JSON Schema, and `workflow validate` reads the current directory's `.dartclaw/dartclaw.yaml` as `workflow run --standalone` does. [Write and update your own workflow with the skill](docs/guide/workflows.md#write-and-update-your-own-workflow-with-the-skill)
- Built-in workflows are read from the binary, or in place from a DartClaw source checkout, and no copy is written to the data directory. `workflow show` prints the shipped definition as authored, and `init --workflow` no longer writes a `workflows/built-in/` ignore line. [Where definitions come from](docs/guide/workflows.md#where-definitions-come-from)
- `workflow show` prints the definition `workflow run` starts with the same project and variables, takes `--var`, and names the definition's source under `--json`. `--resolved` shows the configured provider, model and effort of every agent step instead of role aliases, and `--json` adds where each value comes from. `GET /api/workflows/definitions/<name>` takes `var` and `format=json` for the same document. [Inspecting Resolved Workflows](docs/guide/workflows.md#inspecting-resolved-workflows)
- `GET /api/workflows/runs/<id>` and connected `workflow status --json` report the provider, model and effort recorded for each executed step.
- `dartclaw_client` sends a list query value as one repeated parameter per item, as `var` needs, instead of the list's string form.
- `dartclaw workflow runs --standalone` and `dartclaw-workflow runs` list the runs of the standalone data directory without a server, newest first, with the `--status` and `--definition` filters. Under `--json` each entry carries the run record and its `project`.
- `dartclaw init` on the workflow track ends by naming `implement-plan` with a `FEATURE` placeholder as the workflow to run.
- Standalone runs recover with one command. `workflow status <run-id> --standalone --json` reports the owning process and run in `owner`, `workflow resume <run-id> --standalone` continues a run whose process was killed and first ends the agent processes it left running, and a refused `run`, `resume` or `retry` names the owning process and run.
- A run interrupted during [parallel steps](docs/guide/workflows.md#parallel-steps) keeps each saved result and counts its tokens once against the run budget. If one of the two `implement-plan` reviews has a saved result, `resume` runs only the unfinished review.
- A run can end without publishing. `PUBLISH` on `implement-plan` (`true`, `false`, default `auto`) decides: by default a plan publishes and one story ends locally, with the work committed on the branch the run started from and nothing pushed. When that branch cannot move forward, the work stays on the integration branch and `publish.local_reason` says why. A project with a `remote` only publishes, and an `--inline` run always ends locally. A `localPath` project without an `origin` can start a run that is sure to end locally (`PUBLISH=false` or `--inline`), where every start used to be refused. A standalone run with no registered project follows the same rule: without an `origin`, a start that may publish is refused instead of failing at the push. A custom workflow declares the same choice with `gitStrategy.publish.when`. [Publish choice and local ending](docs/guide/workflows.md#publish-choice-and-local-ending)
- A run can name the branch its pull request targets: `BASE_BRANCH` on `implement-plan`, or on any publishing workflow that declares it, default the project's default branch. `ship` is told the same base, and the execution-surface check compares against it. A base the remote does not have now fails the run before anything is pushed. So does a pull request handoff that names another base, also in a custom workflow, where it used to be a warning and the pull request opened against the default branch. [Pull request handoff](docs/guide/workflows.md#pull-request-handoff)
- Work a run ended locally can be published by a later run: start `implement-plan` again on the same plan with `PUBLISH=true` and `BRANCH` set to the `publish.branch` the first run recorded. It implements no `done` story, reviews and checks again, and opens one pull request on a project with a `localPath` under `pr.strategy: github-pr`. [`implement-plan`](docs/guide/workflows.md#implement-plan--run-a-plan-or-one-story)
- A workflow run on a project with a `localPath` under `pr.strategy: github-pr` opens its pull request, on the GitHub repository its checkout's `origin` push URL names and with the project's `github-token` credential. Without a `branch:`, such a project's default base is the default branch `origin` names, so a finished plan branch targets it and not itself; when nothing names one, the start asks for `BASE_BRANCH`. Before, it opened none, and a workflow that hands off a pull request failed. [Workflow-owned promotion and publish](docs/guide/projects-and-git.md#workflow-owned-promotion-and-publish)
- A step that should hand off the pull request and ends `needsInput`, such as a blocked `ship`, fails the run with its own reason under every approval policy, where it used to wait for an approval or be approved automatically. A publish that finds no handoff names that step and its reason, and pushes nothing. [Pull request handoff](docs/guide/workflows.md#pull-request-handoff)
- A failed step's error keeps the reason the step reported beside an output validation failure, which used to replace it.
- `--inline` on a project with a `remote` is refused for a workflow that publishes, because DartClaw works in its own clone there.
- The end of a run no longer deletes a local branch that holds commits found neither on the base branch nor on the branch a completed run pushed. Failed and cancelled runs keep their `dartclaw/…` branches; delete them when you no longer need them.
- A run without an integration branch, such as `code-review`, no longer loses its commits when your checkout is on `BRANCH`. Its shared worktree then works on a branch of its own, `dartclaw/task-wf-<token>`, where it used to be on a detached `HEAD` that cleanup discarded. That branch stays after the run while `BRANCH` lacks its commits, a publish pushes it instead of the untouched `BRANCH`, and the `code-review` re-review reads it. [Workflow-owned Git lifecycle](docs/guide/workflows.md#workflow-owned-git-lifecycle)
- `workflow retry` of a failed run whose shared worktree was cleaned up creates it again on its branch. Before, the next step failed because the directory was gone.
- A run stopped between two rounds of a loop resumes at the loop's exit gate, where it used to run the finished round's steps again.
- A run resumed after it opened its pull request completes with that pull request instead of publishing again and failing.
- `workflow status`, and the summary a standalone run ends with, name the branch that holds a completed or failed run's work and, when that work stayed local, why. For a run that publishes nothing, such as `code-review`, they do so when the work is not on `BRANCH`, and `git.final_branch` records it. The `workflow_run_digest` object carries them as `publishBranch` and `publishLocalReason`. [Publish choice and local ending](docs/guide/workflows.md#publish-choice-and-local-ending)
- `workflow list`, `show --standalone` and `validate` judge a definition by the same role defaults and providers as a start. `list` and `show` no longer accept a definition a start refuses, and `validate` no longer refuses `continueSession` on a provider the config does not list. [`workflow validate`](docs/guide/cli-reference.md#workflow-validate)
- A malformed `BRANCH` or `BASE_BRANCH` is refused as the caller's error, naming the variable and the value: `400 INVALID_INPUT` from the workflow API and the GitHub webhook, and a tool error from `workflow_run`. A malformed `BRANCH` used to answer a server error.
- The GitHub webhook answers `409 WORKFLOW_PRECONDITION_FAILED` with the reason when a start's preconditions do not hold, such as on a checkout with uncommitted changes, where it answered a server error. [GitHub pull-request webhook](docs/guide/workflows.md#github-pull-request-webhook)
- With `merge_resolve` enabled, the skill check before the first step asks the provider each `foreach` step's merge resolution runs on. It used to miss one that a `stepDefaults` entry sets by matching that `foreach` step's ID, so a missing skill showed only at a merge conflict.
- A refused `workflow run --standalone`, such as one on a dirty checkout or without a required variable, prints the reason and exits 1 instead of a stack trace and exit 255.
- An API error with status 404 reaches the client as JSON with its own message. The server used to replace it with its "Page Not Found" page, so `workflow run` and `show` of an unknown name reported a missing endpoint and a version mismatch.
- `workflow.cleanup.delete_remote_branch_on_failure` deletes only branches the run created, never a `BRANCH` of yours that the run pushed.
- A run that uses a `dartclaw:` skill checks the `dartclaw` plugin before its first step. If the plugin is not installed, does not load, is disabled, hidden by a provider setting or at another version than DartClaw, the run fails with the reason and what to run or change. A step that names a `dartclaw:` skill the plugin does not have fails the run there too, naming the step and the skills it has. `workflow validate --skills` reports the same as a warning. [The plugin check](docs/guide/andthen-skills.md#the-plugin-check)
- DartClaw no longer writes skills, skill links or Git exclude lines into the data directory, projects or worktrees. `workflow cleanup-skills` removes the ones 0.31 and earlier left, now in the data directory and the named agents' workspaces as well as in projects, and keeps your own skills. Run it once after upgrading. [`workflow cleanup-skills`](docs/guide/cli-reference.md#workflow-cleanup-skills)
- When `implement-plan`'s reviews still have gating findings after the third remediation pass, the run's error names the loop, the finding counts and the branch that holds the work. A run that chose publishing pushes that branch, after the same checks as any publish and without a pull request. `workflow status --json` shows the latest report paths and counts, the commit the last review read (`review.reviewed_revision`) and the branch's final commit (`git.final_revision`). [`implement-plan`](docs/guide/workflows.md#implement-plan--run-a-plan-or-one-story)
- A custom workflow gets the same outcome with `onMaxIterations: fail-and-push` on a top-level loop, and records the commit a step's checkout pointed at with the output source `worktree.head`. [Inline Loops](docs/guide/workflows.md#inline-loops)
- A failed run keeps every worktree that holds uncommitted changes, whatever made it fail, and its error names the paths. Before, cleanup removed them, for example when Git could not commit a story or when a run that ends locally reached its review limit. Commit or copy what you need, then run `git worktree remove --force <path>`. Startup reaping also leaves the worktrees of a run that has not ended, such as one that waited for approval longer than `tasks.worktree.stale_timeout_hours`, and one with uncommitted changes that no task in the data directory owns. A merge-resolve attempt whose resolved branch cannot be promoted keeps its changes and ends the item, and cleaning up an attempt never resets the project checkout. [Workflow-owned Git lifecycle](docs/guide/workflows.md#workflow-owned-git-lifecycle)

---

## [0.31.0] - 2026-12-19

### Upgrade

**Upgrading from 0.30 to 0.31**. Both `serve` and offline `rebuild-index` can upgrade the schema.
[Back up PostgreSQL and the matching files](docs/guide/postgresql.md#back-up-and-restore) first. Include the hidden
memory manifests, session register and `kv.json`. On restart, inspect interrupted tasks and [paused workflow steps](docs/guide/workflows.md) before retrying them.
Queued attempts that never started are retired before replacement. During `/pause`, senders now receive a queue-full
reply as soon as the destination queue runs out of space.

Google Chat now checks the standalone Chat service account for both webhook audience modes.
With `app-url`, ID tokens must include the verified email `chat@system.gserviceaccount.com`.
Task and approval errors target the clicker privately. Commands preserve the event thread in named spaces
and DM sessions, and refuse ambiguous resets. See [Google Chat configuration](docs/guide/google-chat.md#verification-modes).

**Breaking** — [Channel development](docs/guide/governance.md) requires an explicit grant on the admitting DM or group.
Older work without proof of its original binding must be started again from an authorized surface. Knowledge-only
chat can use a bound restricted container agent. Review existing channel grants before restarting.

### Conversations and work

- Google Chat webhook and Workspace Events messages use the same thread for replies, files and edits. Batches retain each speaker and attachment. Task notices, revisions and approvals recheck their original destination. Cancelling a revision stops its pending reply.
- Claude and Codex reuse compatible context. Switching chats or losing a worker can rebuild context from completed exchanges, with the current request sent once. A required native session that cannot be verified stops the workflow before dispatch. Context warnings use the active provider's measured occupancy when available.
- Cold recovery can make one bounded, tool-free call for a cited summary and identifies missing history. [Conversation search](docs/guide/search.md) opens exact originals across retained history and fork copies. Lookup can recover literal matches after an index write fails.
- Reset keeps a bound channel's execution settings and sibling threads. An explicit daily reset hour includes eligible shared threads. Clearing an unkeyed web chat removes its old work and files. A retired branch cannot regain them through an interrupted edit.
- Web, API and channel revisions return to review when work finishes. Concurrent edits preserve the winning version. A late failure cannot requeue cancelled work. A damaged session register blocks destructive writes, and a torn transcript tail leaves earlier originals readable.

### Memory and shared knowledge

- Request a [Session summary](docs/guide/context-engine.md) with Dreaming off. Open exact sources, inspect coverage and reopen saved thread notes without another model call. Unknown gaps are labelled separately from exact counts.
- Enable [Dreaming](docs/guide/scheduling.md#dreaming) in Settings → Memory and restart. Scheduling lets you pause or run the daily job. It retains progress across restarts and reports counts, usage and deferred work. A request outside the 8 MiB scan window can leave a conversation deferred.
- Memory → Reviews and Session summary open the same private change set. Approve or reject it as a whole, check an interrupted save separately from search progress, or preview a reversal under Applied. A competing edit blocks reversal. Retiring the source ends reversal access and leaves saved entries intact.
- Shared knowledge access grants no private memory access. Older automatic records with an uncertain audience remain available for inspection. Inbox merges that would widen access are quarantined.
- [Publish one reviewed fact](docs/guide/context-engine.md#publish-a-decision-from-its-thread) through a separate confirmation in the originating thread. A retry can recover the same receipt. Slack and Google Chat interactions were verified with simulated transports. Native placement, controls and second-account visibility remain unverified.
- `kg_query` now returns currently effective facts when `as_of` is omitted. Research distinguishes validity, invalidation and dated evidence, checks all supplied sources before returning an answer and rechecks access when a source link opens.

---

## [0.30.0] - 2026-12-14

### Added

- Startup and `dartclaw doctor` report channel settings that can expose owner memory, carry private memory across domain sets, or bypass filtered knowledge reads. [Channel exposure warnings](docs/guide/security.md#channel-exposure-warnings)
- The Slack history feed imports channel messages and thread replies as attributed evidence, resuming after restarts. [Slack history feed](docs/guide/slack.md#history-feed)
- `kg_add` accepts domain labels. Named MCP clients can set `gateway.mcp_clients[].domains` so graph reads return only matching or `public` facts. A client with an empty list sees only `public` facts. Changes to client domains take effect at restart.
- `wiki_write` accepts domain labels and keeps existing labels when omitted. Set `knowledge.inbox.domains` to label new wiki pages and facts from inbox extraction. Inbox updates keep a page's stored labels.
- Evidence drops in the knowledge inbox store attributed third-party records with per-record labels. Snapshots retain removed identities as tombstones, append drops keep records they omit, and a malformed drop is quarantined with its line number. [Knowledge Inbox](docs/guide/recipes/04-knowledge-inbox.md#evidence-drops)
- Owner `memory_search` finds live evidence in lexical and hybrid search. `memory_read` opens evidence locators with the full text, original URL and author. Both mark evidence as third-party. [Evidence search](docs/guide/search.md#evidence)
- Shell jobs can publish evidence feed snapshots with `output: inbox:<name>.evidence.jsonl`. [Commit history recipe](docs/guide/recipes/04-knowledge-inbox.md#worked-example-commit-history-as-evidence)

### Changed

- `memory_search` and `memory_read` use the knowledge read authority. Wiki filtering runs before ranking and the result limit. Filtered reads return the missing-record response for hidden wiki or graph records and raw inbox locators.
- Channel allowlist rows can set `domains` to filter graph reads to matching or `public` facts. Filtered rows require a bound agent and token authentication. Scheduled announcements and media attachments skip filtered DMs.
- `dartclaw serve` upgrades the released 0.29 PostgreSQL schema in place, preserves existing records and leaves existing graph facts unlabelled. A database last opened with 0.28.1 must open once with a 0.29.x build before upgrading. [PostgreSQL](docs/guide/postgresql.md#initialize-and-check-readiness)
- Channel-started tasks and workflows inherit their allowlist row's reader. A filtered or unloaded row cannot use owner memory or start a sub-agent session. [Channel readers](docs/guide/context-engine.md#channel-members)
- `context_research` filters shared candidates and citations by the caller's reader. Work delegated by a filtered row uses the same shared records without private memory. The synthesis worker can call no DartClaw MCP tool.
- `context_research` cites visible evidence with its original URL, author and third-party mark when the default harness supports toolless turns. It returns `withheldLayers` when an admitted hit is withheld. With the inbox enabled, startup and `dartclaw doctor` report withholding separately from channel exposure. [Evidence in research](docs/guide/context-engine.md#evidence-and-the-synthesis-provider)
- Research source links recheck visibility as the reader whose research minted them. Removed readers and records that leave view show "This source is no longer available." Pre-upgrade links become public-only when a filtered reader is configured. [Source links](docs/guide/context-engine.md#channel-members)
- The Knowledge Hub shows domain labels or **Unlabelled** on wiki pages, facts and evidence results. Evidence appears only in search results. Wiki lint counts and lists unlabelled pages when a filtered reader is configured. [Knowledge Hub](docs/guide/web-ui-and-api.md)

### Fixed

- Task push-back restores the originating channel session's agent binding and reader from the stored channel row. Feedback for a named agent is skipped if the row is gone or points to a different agent.
- Workflow steps keep their channel attribution when the stored run origin has no reply destination.
- Replies in a thread bound to a task now stay in the incoming channel conversation. The channel agent receives the task ID and continues with the channel’s history and permissions, including while the task is in review. Existing bindings work without rebinding. Task binding responses identify the task by ID and omit the former `sessionKey` (HTTP) or `session_key` (MCP) field. The HTTP binding route returns 409 for a finished task. [Thread binding](docs/guide/google-chat.md#thread-binding)
- `schedule_upsert` refuses schedule changes from filtered or unloaded channel readers. A container can use contextual tools only during a live harness turn. [Tool access for channel lanes](docs/guide/scheduling.md#cron-jobs)

## [0.29.1] - 2026-12-10

### Added

- A failing content classifier is on screen from its first failure. Every failed classification, whether it blocked the content, let it through unscanned under `guards.content.fail_open`, or got an answer that is not a label, raises one critical `content_classifier_failure` alert naming the provider, the reason code (`timeout`, `exit_nonzero`, `invalid_label`, `spawn`, `environment` or `unexpected`) and the outcome, never the CLI's output; repeats collapse through the alert throttle into one summary. Alerts stay off by default and need a target, and a deployment with `alerts.routes` set adds a `content_classifier_failure` route. With or without alerts, `GET /health` carries a `content_guard` object (provider, last pass, last failure, consecutive failures, last reason code) and the Health page shows it as a Content Guard card reading `failing`, `ok` or `no classifications yet`, both absent while the guard is disabled; the row starts empty on restart and the top-level `status` is unchanged ([Security](docs/guide/security.md#failure-alert-and-health-row)). SDK: `ContentClassifierFailureEvent` in `dartclaw_core`; `ContentGuardMonitor`, `HealthService.contentGuardMonitor` and `SecurityWiring.contentGuardMonitor` in `dartclaw_runtime`.
- **Built-in workflows gate on committed project checks.** `implement-story`, `implement-prd` and `code-review` run an optional `.dartclaw/checks/full` after remediation. `implement-prd` also runs `.dartclaw/checks/fast` for each story. Failed checks get up to three triage attempts. `code-review` uses its executor role for triage. An unresolved story check holds for approval, and an unresolved end check stops the run before publish. Missing optional scripts record a skip. A failed implementation probe stops the run. These AndThen built-ins require host task execution, and container task execution refuses them at skill preflight. New `dartclaw init --workflow` setups allow both scripts in Git. [Project check gates](docs/guide/workflows.md#project-check-gates)

### Changed

- **The content classifier runs on a configured provider, and `guards.content.classifier` is removed (breaking, `guards.content.*`)** – each classification is one locked-down `claude --print` or `codex exec` run on the provider `guards.content.provider` names (default `agent.provider`), with that provider's own credential, resolved again for every classification, so there is no second login to keep alive. `guards.content.model` defaults to `haiku` on a Claude provider and must be set on a Codex one. The `anthropic_api` transport and its separate key are gone, and a config still setting `guards.content.classifier` loads with a warning naming `guards.content.provider` and the key is ignored. While the guard is enabled, startup stops with one error line when the classifier's provider is an ACP provider, `guards.content.provider` names no `providers.<id>` entry, the provider executable resolves on no `PATH` entry, or a Codex provider has no `guards.content.model`. A failed classification's text, such as `web_fetch`'s, now ends in a reason code (`Content classification failed — unexpected`) rather than the exception text. The Settings page's content-guard summary shows the provider and model in place of the API-key and classifier rows ([Security](docs/guide/security.md#content-classifier)). **Migration:** an API-key deployment sets `providers.<id>.auth: api_key` on the classifier's provider. A Codex deployment with the guard on now classifies through Codex and must set a Codex `guards.content.model` (for example `gpt-6-luna`), or point `guards.content.provider` at a Claude entry; a leftover `haiku` fails every classification. A containerized Claude deployment needs `claude` on the host `PATH`. SDK: `AnthropicApiClassifier` and `ClaudeBinaryClassifier` leave `dartclaw_kernel`; `SecurityConfig.contentGuardClassifier` is replaced by `contentGuardProvider`, and `contentGuardModel` is nullable.
- **The built-in `implement-prd` and `implement-story` workflows match AndThen 1.5.0** – `ship` runs `andthen:ship --auto --no-push`, so ship commits without pushing and publish opens the pull request it hands off from the reviewed candidate (next entry); `--auto` alone now pushes and opens it from ship. A failed story in `implement-prd` stops the run before `plan-review` (`story-pipeline` is `onFailure: fail`, was `continue`): with `MAX_PARALLEL: 1` no further story starts and the run fails; in a fan-out run stories that do not depend on it still run, then a story waiting on it holds the run for approval, and with none the run fails, so plan-level review and remediation no longer run on a partial plan. `implement-prd`'s `plan-review` and `re-review` and `implement-story`'s `integrated-review` and `re-review` pass no `--mode`, so `andthen:review` resolves the full lens set (code, gap, security when its trigger fires, outcome when a PRD governs the work), where the first review ran the gap lens alone; per-story reviews keep `--mode gap,code,security`. Needs AndThen 1.5.0 or later ([Workflows](docs/guide/workflows.md#implement-prd--story-fan-out)).
- **Workflow publish opens the pull request `andthen:ship --no-push` hands off, screenshots and recordings included** – the built-ins' `ship` step runs `--auto --no-push --output-dir "$DARTCLAW_STEP_ARTIFACTS_DIR"` and outputs the path of the `pull-request.json` it wrote, and `gitStrategy.publish.pullRequest` accepts that path beside a `{title, body}` object. Publish validates the handoff before pushing (`schemaVersion` `"2"`, full commit ID in `headSha`, non-blank `base`/`head`/`title`/`body`, at most 50 attachments, each a relative image or video file of at most 10 MiB inside the handoff folder, symlinks resolved) and fails the run naming the field. It pushes the prepared commit and asks for a fresh handoff if the branch or its pending changes differ. After the pull request opens it stages the body and digest-matched attachments in a host temp directory and uploads with `gh pr edit --body-file --attach` (`gh` 2.99 or later on `PATH`, authenticated by the project's `github-token` through `GH_TOKEN`); `gh` missing, older or failing leaves the pull request, unlinks each file not uploaded from the body, and records it under the new `publish.warnings` key, as does a handoff `base` or `head` other than the pull request's. An approved publish candidate includes the handoff's digest, so a changed handoff needs a fresh review, and the hold lists the attachments ([Workflows](docs/guide/workflows.md#pull-request-handoff)).
- **Standalone runs open the pull request their project's `pr.strategy` asks for** – `dartclaw-workflow run` and `dartclaw workflow run --standalone`, and their `resume` and `retry`, open the pull request under `pr.strategy: github-pr` as connected runs do, through the same `POST /repos/{owner}/{repo}/pulls` call with the project's `github-token` credential and `draft` from `pr.draft`, recording it in `publish.pr_url`; they used to push the branch only, so the pull request the built-ins hand to publish was lost while the run exited 0. A `branch-only` project still gets none. A publish whose workflow hands off a pull request (`gitStrategy.publish.pullRequest`) under `github-pr` now fails, naming the project and the branch it pushed, when it ends without a pull request URL, which a `github-pr` project with no remote does; the run exits 1 with `retry` as its next action ([Workflows](docs/guide/workflows.md#standalone-cli-zero-server), [ADR-066](dev/adrs/066-standalone-publish-opens-the-pull-request.md)).
- **A failed `bash` step keeps its exit code and stdout** – a non-zero exit sets `<id>.exitCode` to the command's own code (was `-1`) and stores captured stdout under `<id>.stdout` beside `<id>.stderr`, capped at 64 KB like success output; `-1` now means only that the step never started, timed out, left process-tree cleanup unconfirmed, or exited 0 with unparseable declared outputs, and a failure still extracts no declared output. A later step may list `<id>.status`, `.exitCode`, `.stdout`, `.stderr` and `.error` in `inputs:` without the bash step declaring them, so a fix step in a loop can read the failing check's output and each re-run's ([Workflows reference](docs/guide/workflows-reference.md#bash-steps)).
- **`onError: continue` on a direct `foreach` child runs the item's next child** – the failed child is recorded (`<id>[<i>].status: failed`, its exit code and output in context) and the item goes on to its next child, so a fix step after a failing `bash` check in a story pipeline runs; the item's outcome follows its remaining children, as in a loop body. It used to fail the item and skip its later children. The default `fail` and `pause` are unchanged ([Workflows reference](docs/guide/workflows-reference.md#onfailure-and-onerror-policies)).
- **A `bash` step runs in the step's workspace (breaking for scripts that relied on `<data_dir>/workspace`)** – its working directory is the one an agent step at the same position would use: the project checkout inline (or `per-task`), the run's shared worktree, or the `foreach` item's own worktree, so a check gate tests the tree the story changed. A relative `workdir` resolves against that workspace and must stay inside it (it used to resolve against `<data_dir>/workspace` and stay inside the data dir). A bash step in a worktree scope that no agent step has created a worktree for yet fails, naming the cause. A definition without `project:`, or whose project resolves to no checkout, keeps `<data_dir>/workspace`. **Migration:** a script path relative to `<data_dir>/workspace`, such as `../workflows/custom/scripts/gate.sh`, becomes relative to the checkout ([Workflows reference](docs/guide/workflows-reference.md#bash-steps)).
- **Under container isolation a `bash` step refuses to run in an agent's checkout or worktree** – bash steps run on the host, so one in the workspace a contained agent changed would run that agent's code, such as a test suite, outside the container. While workflow steps run in containers such a step fails before it starts, with `<id>.exitCode: -1` and an error naming the cause; a bash step in a workflow without a project still runs in `<data_dir>/workspace`, and host mode is unchanged (ADR-068, [Security](docs/guide/security.md#container-isolation)).
- **`dartclaw workflow validate` and workflow load run the `bash` script-shape check** – a template substitution inside caller-owned quotes, or in a command using `eval`, a nested `sh`/`bash`, a heredoc or command substitution, is a validation error naming the step, where it used to pass `validate` and fail only when the step ran. The bundled `multi-agent-review-inline` maintainer workflow drops the `bash` prefix from its verification gate, which this check refused, and the bundled `dartclaw-validate-workflow` skill names the installed `dartclaw workflow validate` command ([Workflows reference](docs/guide/workflows-reference.md#bash-steps)).
- **The built-in `implement-story` and `implement-prd` run an architecture review again** – `andthen:architecture --mode review` on the code the branch changed runs beside `integrated-review` / `plan-review`, each review under its own keys (`architecture-review.*`, `integrated-review.*`, `plan-review.*`). The remediation loop runs while either review reports gating findings and ends when both report none: `remediate` fixes the code review's report and the new `remediate-architecture` the architecture review's, each only while its own review gates, and `re-review` and the new `re-architecture-review` overwrite their review's keys. `ship` reads both reports. The `review-aggregate` step is gone, so these runs no longer write the bare `review_report_path`, `findings_count` and `gating_findings_count` keys. The architecture review declares no `verdict`, so its non-gating findings stay in its report and out of the follow-up draft ([Workflows](docs/guide/workflows.md#implement-story--feature-pipeline)).

### Fixed

- New Codex workflow steps keep their threads in memory, including the follow-up turn that collects structured outputs. DartClaw records the transcript and replays bounded history when `continueSession` starts a fresh thread. Previously saved Codex sessions can still resume by ID. [Workflow guide](docs/guide/workflows.md#native-structured-output-and-bounded-step-execution)
- A connected `workflow pause` cancels the run's queued and running agent tasks and confirms they stopped before you can edit the inline checkout or shared worktree. An unconfirmed stop names the task, blocks resume, and preserves worktrees if you cancel the run. A successful resume creates fresh tasks for interrupted work and keeps earlier results and checkout edits. ([CLI reference](docs/guide/cli-reference.md#workflow-pause))
- A skipped parallel member no longer advances the checkpoint past unfinished siblings. A skipped foreach child keeps its outcome in its item context.
- Connected pause accounts for workers still starting or releasing their checkout access. If container cleanup succeeds later, an explicit resume can consume that confirmation. Each retry gets its own artifact directory, so fallback capture cannot reuse a file from an interrupted attempt.
- Terminal workflow tasks can be deleted after their run completes or is cancelled. A run that can still resume keeps its task records for pause confirmation.

- An explicit `dartclaw init --auth-codex env` switches a pinned Codex guard provider to `CODEX_API_KEY` even if setup already recognized its literal key as API-key authentication. Quick server setup with `--no-content-guard` preserves existing channel settings.
- **Retry stops at an exhausted workflow loop.** A top-level loop that fails at its iteration limit requires a fresh run, so retry cannot advance past a failed project check. [Workflow retry](docs/guide/cli-reference.md#workflow-retry)
- **Implementation workflows preserve the full-check requirement.** If the probe delegates the full tier to a project script and that script disappears, the end gate fails and enters the repair loop. Shipping requires a successful full check. [Project check gates](docs/guide/workflows.md#project-check-gates)
- Workflow skill preflight puts the `tasks.execution: host` instruction before the missing skill list so it stays visible in the CLI's bounded error line. [Project check gates](docs/guide/workflows.md#project-check-gates)
- **Workflow definitions in a checkout are execution surfaces** – an automatic task accept, workflow promotion or publish holds a change under `workflows/` or `.dartclaw/workflows/` for a person's review, as it does `.claude/` or `.github/workflows/`, because DartClaw loads workflow YAML from those folders and runs its `bash` steps on the host. An improvement proposal targeting `workflows/<name>.yaml` now becomes a `held_path` patch draft instead of a pull request ([Tasks](docs/guide/tasks.md#review-workflow)).
- **The bundled `*-inline` maintainer workflows match the 0.29.1 built-ins** – `implement-story-inline`, `implement-prd-inline` and `review-and-remediate-inline` run the architecture review beside the code review with `remediate-architecture` and `re-architecture-review`, pass no `--mode` to the feature-level review and re-review, and drop `review-aggregate`; `implement-prd-inline` adds `PLAN_REVIEW` and stops on a failed story (`story-pipeline` `onFailure: fail`), and `review-and-remediate-inline`'s first review is now `integrated-review`. `multi-agent-review-inline`'s review steps get the `claude:Agent` grant. A contract test fails when an inline copy's steps, skills, flags, gates or output keys drift from its built-in.
- **An invalid config value is a one-line error, not a crash** – `dartclaw` and `dartclaw-workflow` print `Invalid configuration in <path>: <reason>` and exit 1 when the config fails validation (for example `governance.turn_limits.stall_timeout` not below `turn_timeout`), instead of an unhandled `FormatException` with a Dart stack trace.
- **A plan without wave, phase or risk no longer warns per story** – the `story_specs` output schema accepts null for its optional item fields (`parallel`, `wave`, `phase`, `risk`, `status`, `spec_source`, `spec_confidence`), so discovery reporting them as unset no longer logs "Expected string, got null" for every field of every story; a set value is still type- and enum-checked.
- **Work in flight no longer counts as a stall** – while a tool call has started and not yet completed (a long shell command, a subagent, on Claude and Codex), or a Claude subagent started in the background is still running or owes its notification turn, `governance.turn_limits.stall_timeout` does not fire; the stall clock restarts when the last of them ends, and `turn_timeout` still bounds the turn. Long agentic workflow steps were cancelled with "Turn stalled after 300s without provider progress" while a silent tool call or a background subagent was still working.
- **Long turns are no longer killed by total output volume** – the 16 MiB provider output ceiling now bounds only the bytes held in one unterminated line, not everything a turn writes. A healthy turn whose stream-json passed 16 MiB in total failed with "Provider stdout exceeded the 16777216 byte output limit", typically after about 20 minutes of tool results.
- **Claude skill calls no longer log a warning** – `Skill`, `ToolSearch` and `StructuredOutput` evaluate under their `claude:` fallback names by design and now log that at FINE; other unmapped tool names still warn.
- **Inline runs no longer warn at cleanup or diff time** – workflow cleanup deletes only the run branches that exist, so a run that created no integration branch, or one an earlier cleanup already removed, logs nothing. The standalone teardown sweep also skips a run whose workflow sets `gitStrategy.cleanup.enabled: false`, which per-run cleanup already did. An inline step records its checkout as a complete worktree record, so collecting the step's diff no longer fails with `type 'Null' is not a subtype of type 'String'`.
- **Codex logs routine provider diagnostics at FINE** – this includes failed tool calls and each line Codex writes to stderr. When the Codex process exits unexpectedly, one WARNING names the exit code and its last 20 stderr lines.
- **A serial `foreach` stops starting items after one fails** – under the controller's `onFailure` (any policy but `continue`), a foreach whose items share a checkout or run one at a time (`max_parallel` 1, the default, or an `inline` or `shared` worktree, without `per-map-item` promotion) cancels the items not yet started, lets the ones in flight settle, and fails the step. Before, it kept starting independent items in the same checkout and then held the run for a dependent. `per-map-item` fan-out still runs independent items ([Workflows](docs/guide/workflows.md#foreach-per-item-sub-pipelines)).
- **The guard audit records the refused shell command, and a block logs at WARNING** – a blocked `shell` call's `audit-YYYY-MM-DD.ndjson` entry now carries `command`, with secrets masked by the log redaction (built-in patterns plus `logging.redact_patterns`) and cut to 2048 characters, so finding what was blocked no longer means reading the provider transcript. The block's log line moves from SEVERE to WARNING, because the guard worked as designed; a guard that throws or times out still logs SEVERE ([Security](docs/guide/security.md#audit-logging)).
- **Standalone workflow warnings go to the log file.** `dartclaw-workflow` and `dartclaw workflow --standalone` append runtime diagnostics to `<data_dir>/logs/workflow.log`, or to `logging.file` when set. The file uses `logging.level` and omits terminal colors. The terminal displays workflow progress and command errors. Runtime records at `SEVERE` and above print above the interactive spinner or on stderr when piped or using `--json`. The human summary prints `1 step` and `awaiting approval`, and the status table aligns token counts and durations. `LoggingConfig.configuredLevel` exposes the explicit level and `LogService` accepts a terminal sink, level and formatter. [Workflow guide](docs/guide/workflows.md#standalone-cli-zero-server)
- **Run cleanup no longer targets an inline run's project checkout or branch** – an inline step records the checkout and the branch checked out there (often the user's own, such as `feat/0.5`), and cleanup on completion, cancel or failure collected both, running `git worktree remove --force` on the checkout and `git branch --delete --force` on that branch. Only git's own refusals (main working tree, branch checked out) stopped it; cleanup now leaves both out and still deletes the run's integration branches ([Workflows](docs/guide/workflows.md)).
- A failed workflow publish keeps `publish.status`, `publish.branch`, `publish.remote` and `publish.error` in the run's context; the run's failure used to overwrite them with the context from before publish.

- Server and standalone workflow setup ask for a model when an enabled Codex content guard has none and save it in `guards.content.model`. Non-interactive setup accepts `--content-guard-model`, reuses the configured model on reruns, or stops before provisioning or writing files. Setup preserves the enabled guard's explicit provider and its credential when selecting a different agent provider, including when the guard previously used the old primary provider's default executable. `--no-content-guard` explicitly disables the guard.

- The content guard starts the CLI executable checked during startup. First-party Claude spawns drop the host's Codex login path, and Claude probes refuse an unavailable forced credential before starting. A classifier that exits successfully with unreadable output blocks the scan even with `guards.content.fail_open` enabled. Timeout handling waits up to one second for the child to exit after sending SIGKILL and reports when exit cannot be confirmed. Classifier cleanup releases both output pipes.

### Known issues

- **Codex content checks can time out during provider throttling.** In three 20-sample runs with `gpt-6-luna`, 11 checks took longer than the 15-second deadline. By default, a timeout blocks the content and appears in Content Guard health. Codex-only deployments can still use the guard. If you have an authenticated Claude provider, you can select it for content checks while your agents keep using Codex. [Content classifier](docs/guide/security.md#content-classifier)

## [0.29.0] - 2026-12-09

### Added

- Review feedback is kept. Every accept, reject and push-back of a task from the web UI is stored as its own append-only row with the resolution, the comment, resolver kind `admin`, surface `web`, the task's project and run, and the time. The task page's review bar now shows one optional Comment field beside Accept, Reject and Push Back (Push Back requires it), so a reject reason is kept; before, the field sat inside the Push Back disclosure and a reject stored no text. Earlier push-back comments no longer disappear when the next one overwrites the comment the agent sees, and deleting a task keeps its rows. The row commits with the status change, so a review whose row cannot be written does not take effect: the task page shows an error and the task stays in `review`. A retried accept repeats its Git work without harm: a squash merge that already landed commits nothing, and a project task keeps its worktree until the transition commits and reuses the pull request its first attempt opened. `dartclaw feedback list` and `GET /api/feedback` list rows newest first, filtered by project, task, run, step, resolution, resolver kind and time range, as a table or JSON ([Tasks](docs/guide/tasks.md#review-feedback)). Standalone workflow runs keep none.
- Every task review path records who resolved it, under the resolver it really had. The HTTP API records `admin` on `api`, and `dartclaw tasks review` marks its request to record `admin` on `cli`; `POST /api/tasks/<id>/review` answers any other `surface` with `400 INVALID_INPUT`. A Google Chat card click records its sender, as `admin` when `governance.admin_senders` lists it and as `channel` otherwise, so with an empty list every sender may still click but none is recorded as `admin`. The `task_review` tool records `agent` during a turn, with the turn's channel and sender, even in an admin's own chat because the agent wrote the text, and `mcp` with the caller for an MCP client running no turn. `tasks.completion_action: accept`, `reviewMode: auto-accept` (every workflow child task) and `worktree-only` without a worktree record `system`. On every path a review whose row cannot be written does not take effect: the API answers 500, the tool `action_failed`, the card an error, and an automatically accepted task fails with the error in its summary. Agents read the record through the new `feedback_list` MCP tool, with the filters of `dartclaw feedback list` (ISO-8601 times only), newest first and at most 200 rows; without a feedback store it answers `feedback_not_enabled` ([Tasks](docs/guide/tasks.md#review-feedback)). SDK: `resolver` is required on `TaskReviewService.review`, `reviewForChannel` and `TaskActionService.review`, `channelReviewHandler` requires `adminSenders`, `dartclaw_core` exports `systemReviewResolver`, `dartclaw_runtime` exports `webReviewResolver`, `apiReviewResolver`, `channelReviewResolver` (with an optional `displayName`), `toolReviewResolver`, `FeedbackListTool` and re-exports `systemReviewResolver`, and `CanonicalTool.feedbackList` is new.
- Scheduled prompt jobs keep a prompt-job run record (PostgreSQL). Every fire of a prompt job that has a prompt to run, scheduled or on demand, the heartbeat and `memory-curation` included, stores one record with the job id, start and end time, status (`running`, `completed` or `failed`), the cron session and error of its last attempt, and input, output, cache-read and cache-write token totals summed over every attempt. A failed fire is no longer only a log line and an alert: its record reads `failed` after a restart, and a fire cut off by a server stop is marked `failed` with the error "The server stopped before the fire finished." when `dartclaw serve` next starts. A heartbeat fire with no checklist, a skipped fire, and shell, task and callback jobs record nothing; `usage.jsonl` and the daily usage aggregate are unchanged. The 0.28.x schema upgrade creates the empty `prompt_job_runs` table in the same transaction ([Scheduling](docs/guide/scheduling.md#run-records)). The runs list shows them as scheduled runs. SDK: `PromptJobRun`, `PromptJobRunStatus`, `PromptJobRunFilter` and `PromptJobRunRepository` in `dartclaw_core`; `ScheduleService` takes `runRecords:`.
- One runs list at `/runs` shows tasks, workflow runs and scheduled prompt-job runs together: kind, title, status, origin badge (Slack, Google Chat, WhatsApp, Signal, Web, Schedule, MCP, CLI, API or GitHub, and Unknown for a record stored before origins), who started it, start time and duration, each row linking to its task page, its run page or, for a scheduled run, the Scheduling page. Tasks in review or interrupted and runs awaiting approval or paused come first under "Waiting on you", each naming how it waits, the rest follow newest first, 25 to a page. Chips filter to Running (queued tasks and pending runs included), Waiting on you, Failed or Completed; work in any other status (draft, rejected, cancelled) lists only under All. A "Show background runs" toggle, off by default, adds workflow child tasks and scheduled runs, and a child task waiting on you shows either way. A task's duration runs from its first move to running to when it finished, reading "so far" until then (in review too); its Started column stays its creation time. The page refreshes itself when a task or workflow run changes status, and offers New task where tasks are shown and Run workflow where workflows are ([Web UI and API](docs/guide/web-ui-and-api.md#features)). SDK: `PromptJobRunRepository.count` and `TaskEventService.firstRunningTimes` in `dartclaw_core`; `InMemoryPromptJobRunRepository` in `dartclaw_testing`.
- Approval gate rounds are kept as review feedback. Every approval, rejection and request for changes at a workflow approval gate stores one row with the run, the step, the run's `PROJECT`, the gate's revision round, the trimmed feedback and who resolved it: `admin` on `web` for the run page, the HTTP API and the connected CLI; a Slack or Google Chat click's channel and sender, as `admin` when `governance.admin_senders` lists it and as `channel` otherwise; `agent` with the chat turn's channel and sender for `workflow_resume`, `workflow_cancel` and `workflow_request_changes`; and `system` when `workflow.approvals: auto` approves the gate. Earlier rounds no longer disappear when the next one overwrites `<step>.approval.feedback`, which keeps holding the latest round. The row commits with the gate's update, so a resolution whose row cannot be written does not take effect: the run page and API answer 500, a click answers that the approval could not be resolved, the gate stays pending with its timeout, and an `auto` approval fails the run until `retry`. The run page's Reject sends the gate's feedback field as its optional reason (`POST /api/workflows/runs/<id>/cancel` now also reads a form-encoded `feedback`); before, a web reject stored no text. A timeout records nothing, and standalone runs keep none. `dartclaw feedback list --run <id>` lists a run's rows ([Workflows](docs/guide/workflows.md#request-changes)). SDK: `WorkflowApprovalResolver` takes the resolver as an `identity` `ReviewResolver`, which the row stores as-is, in place of its sender id and display name, `WorkflowPersistencePorts` takes `reviewFeedback`, and `WorkflowRunControl` requires `channelResolver`, which receives the click's display name.
- The host side of improvement proposals (PostgreSQL). A new read-only `improvement_signals` MCP tool hands a workflow step its run's project signals, under a filter it takes no arguments to change: the owner's `admin` review feedback and the host-recorded failures (failed runs and workflow steps, task errors and task retries, as kind, run, step and time with no error text) newer than the project's last completed improvement run, or inside the run's `SINCE`/`UNTIL` variables; at most 500 oldest first, with the project's held-back patterns and open proposals. It never reads transcripts, `errors.md`, error text or feedback rows of another resolver kind, and answers `not_a_workflow_step`, `project_missing`, `invalid_window` or `improvement_not_enabled` when it cannot place its caller. An intake then decides which proposals stand: only patterns cited by at least 3 distinct runs, all taken from the signals that run was supplied, with a workflow run's child tasks counting as it; fabricated or repeated citations are refused, smaller patterns are held back and grow across runs, an open proposal blocks a duplicate, and a rejected pattern returns only on 3 newer runs. The project's watermark moves only when a run's intake completes. The 0.28.x schema upgrade creates the empty `improvement_proposals`, `improvement_held_patterns` and `improvement_signal_reads` tables in the same transaction. SDK: `ImprovementProposal`, `HeldBackPattern`, `SignalSupply`, `ImprovementProposalRepository` and `normalizePattern` in `dartclaw_core`, `TaskEventService.listByKind`, and `CanonicalTool.improvementSignals`; `ImprovementIntake`, `ImprovementSignalReader` and `ImprovementSignalsTool` in `dartclaw_runtime`.
- The bundled `propose-improvements` workflow turns repeated review corrections into one reviewable change per pattern (PostgreSQL, `dartclaw serve` only). Start one run per project with `dartclaw workflow run propose-improvements --var PROJECT=<id>`, optionally `--var SINCE=… --var UNTIL=…` (ISO-8601), or from the web form, `POST /api/workflows/run` or `workflow_run`. Its one step, run by the new DC-native skill `dartclaw-propose-improvements`, is read-only: it may call only `file_read` and `improvement_signals`, so it writes nothing and never sees `feedback_list`. When the run completes, the host keeps the proposals that meet the evidence bar and publishes each once: a project file (a workflow in `workflows/*.yaml`, or a file of a project-local skill under `.claude/skills/` or `.agents/skills/`, never a `dartclaw-*` skill) becomes one pull request on its own `dartclaw/improve/<id>` branch, with the problem, the fix and links to the cited runs; an AndThen-skill target becomes an issue draft that nothing sends. A project file the host cannot publish becomes a patch draft with its reason (`held_path` for `.claude/` and other execution-surface paths, `no_pr_strategy`, `credential_unusable` or `publish_failed`) and a diff for `git apply`, and the run still completes; a proposal whose publishing fails outright is reported unpublished with its error while the rest publish. Any other target is refused. The project checkout is never touched. The run report, listing raised, held-back, duplicate and refused patterns with their reasons, is stored with the run under `contextJson._improvement` and read through `GET /api/workflows/runs/<id>` or `dartclaw workflow status <id> --json`. A second start on a project with an active improvement run, a bad window, or a runtime without PostgreSQL is refused up front (HTTP 409 `WORKFLOW_PRECONDITION_FAILED`, naming the active run); so is a start from the API, web form, MCP or CLI on a remote-backed project that cannot be fetched (a GitHub remote whose credential is missing or unusable, for example), with the project's own message instead of a bare 500 ([Workflows](docs/guide/workflows.md#improvement-proposals)). SDK: the `improvement_proposals` schema preset, `WorkflowTurnAdapter.recordImprovementProposals` and `workflowImprovementReport` in `dartclaw_workflow`; `ImprovementRunCompletion`, `ImprovementPublisher` and `ImprovementStartGuard` in `dartclaw_runtime`.
- `dartclaw metrics` adds up each run (PostgreSQL): for every top-level task, workflow run and scheduled prompt-job fire created in a range (the last 30 days by default; `--since`, `--until`, `--project`, `--kind task|workflow|prompt_job`, and `--workflow <name>` for one workflow definition's runs alone, matched on the name recorded on each run so a deleted definition's runs still count), it prints human interventions (push-backs, rejections and change requests by a person; a run counts its gates and its child tasks), start → accepted for a task or start → completed for a run, input, output and cache tokens, and the provider's estimated USD, then the totals, as a table or with `--json` the report `GET /api/metrics/runs` serves. A run's child tasks are summed into its row. A figure whose input is missing reads n/a for that row and is left out of its total, which counts the rows it excluded, and a total that counted no row reads n/a; time totals give the mean over the rows counted. Prompt-job fires show tokens only. USD is marked partial when some turns reported none and "not reported" when none did (Codex), never $0; a scheduled job's fire reads "not reported" unless its session holds only that fire's one turn, since a session's cost covers every turn on it (a job's shared session holds its other fires, its retries and, after an upgrade from 0.28, its earlier turns). Nothing is stored: the figures are derived from review feedback, task status events, turns, run times, prompt-job records and session cost entries when asked, and `dartclaw metrics --help` defines each one ([Tasks](docs/guide/tasks.md#run-outcome-metrics)). SDK: `TurnTraceService.taskSessionTokens` and `TaskSessionTokens` in `dartclaw_core`; `workflowRunProjectId` in `dartclaw_workflow`; `RunMetricsQuery`, `RunMetricsFilter` (with `workflow`), `RunMetricsKind`, `RunMetricsReport`, `runMetricDefinitions` and `runMetricsRoutes` in `dartclaw_runtime`.
- The Runs page has a Metrics tab at `/runs/metrics` (PostgreSQL), showing the figures `dartclaw metrics` prints. Three cards give the range's human interventions, start → accepted time and tokens, each with its total, its per-run figure, its definition always on screen and how many runs it left out and why; the Tokens card adds the in / out / cache split and the estimated USD. Below them, every top-level task, workflow run and scheduled run lists newest first, 25 to a page, with a totals row over the whole range, a link to its page, and n/a with its reason where an input is missing, or "not reported" for USD, never `$0.00`. Range chips (last 7, 30 or 90 days, or a custom span of whole days), a project and a kind narrow it; an invalid custom range is refused naming the field, and an empty range offers the last 90 days. Both Runs tabs keep New task and Run workflow ([Web UI](docs/guide/web-ui-and-api.md#features)).
- An improvement inbox at `/improvements`, the Work group's last entry wherever the workflow service runs on PostgreSQL. It lists the improvement workflow's proposals under **Needs review** and **Resolved**, each with its problem, fix, target, project, the run that raised it and its cited runs (each linked, or "deleted run"). Opening either tab reads every open pull request proposal's state from GitHub with the project's `github-token`, concurrently with a 5-second read timeout: a merged PR resolves it as approved, one closed without merge as rejected, and a missing one reads "PR not found" and can be dismissed. When GitHub cannot be reached the page still renders, with a banner and the last refresh time, which stay after an action until the next load. An issue draft is marked filed (optionally with an `https://` issue URL) and a patch draft applied, which approves it, and either is dismissed after an in-row confirmation, which rejects it; a PR proposal has no approve control. A proposal whose run is still publishing it reads "Publishing…" with no action; one whose publishing ended without a pull request or draft reads "Not published", with the error its run reported, and can only be dismissed, as a rejection, so its pattern returns once 3 newer runs cite it. The page shows the approval rate as approved ÷ resolved with both counts, and a dash while nothing is resolved ([Web UI and API](docs/guide/web-ui-and-api.md#features), [Workflows](docs/guide/workflows.md#resolving-improvement-proposals)). SDK: `PrCreator.readPullRequestState` with `PullRequestStateResult`, `PullRequestStateRead` and `PullRequestStateUnavailable`, and a `readTimeout` constructor parameter, in `dartclaw_runtime`.
- `dartclaw init` provisions PostgreSQL. On a server installation with no database configured, it opens one administrator connection (`DARTCLAW_DATABASE_ADMIN_URL`, otherwise the local server's Unix socket as your OS user), creates the restricted `dartclaw` login role, the database and schema it owns, stores the runtime URL as the named credential `dartclaw-postgres`, writes `database.credential: dartclaw-postgres` and bootstraps the schema, so no `dartclaw doctor --fix` step follows. The administrator connection is never stored or logged. When no local server answers and a Homebrew `postgresql@<major>` (14 or newer) is installed, an interactive `init` offers to start it with `brew services start`. A rerun keeps existing objects, `--reset-database-password` gives a role whose stored connection was lost a new password, and `--no-provision-database` keeps the manual path ([PostgreSQL](docs/guide/postgresql.md#provision-the-database)).

### Changed

- **The one supported schema upgrade now starts from 0.28.x (breaking, PostgreSQL)** – `dartclaw serve` upgrades a database at the released 0.28.x schema in place: it creates the `review_feedback` table and records each earlier task push-back as a row with resolver kind `unknown`, all in one transaction. Until `serve` has run once, the read-only commands (`cleanup`, `workflow status`, `doctor`) refuse a 0.28.x store and name `dartclaw serve`. A 0.28.1 binary still opens an upgraded store. **Migration:** a database still at the 0.27 schema now refuses; start it once with a 0.28.x binary, then with 0.29 ([ADR-045](dev/adrs/045-pluggable-database-backend.md), 0.29 amendment).
- **A declared `allowedTools` bounds DartClaw's own MCP tools on every provider (breaking, `allowedTools`)** – a workflow step's list, or a task's own tool policy, now also applies at `/mcp`: a host worker leased with one is neither listed nor allowed to run a DartClaw tool whose category the list omits (an unmapped tool counts as `mcp_call`), so a Codex step, whose list was advisory, is now refused a DartClaw tool outside its list. A step that declares no list keeps the full set ([Workflow Reference](docs/guide/workflows-reference.md)).
- **The rail opens on a Work group, and the runs list replaces the work views (breaking, `/api/tasks/events`)** – every page's rail shows an always-expanded **Work** group between Search and the project scope: **Runs**, **Workflows** and **Waiting on you**, whose count (tasks in review or interrupted, workflow child tasks included, plus runs awaiting approval or paused) opens the runs list filtered to waiting and stays current while the page is open; a page registered in the group appears there too. Tasks and Workflows leave the System menu, and each entry shows only where its feature is available. `/tasks` now redirects to `/runs`; its Execution Capacity panel is gone (`GET /api/runners` and `dartclaw runners` keep the data). The Workflows page keeps its definitions and launch forms and loses its run list, the New Task dialog loses its Workflow tab, and the rail's live Running and Workflows sections and their two count badges are removed. Task and workflow run detail pages sit under Runs and offer **Back to Runs**. The conversations' attention button reads "N chats waiting on you". On the task stream, `connected`, `task_status_changed` and run-status `workflow_sidebar_update` frames and `GET /api/tasks/sidebar-state` carry `waitingCount` in place of `reviewCount`, `activeTasks` and `activeWorkflows`; the `execution_capacity` frame, the step-completed `workflow_sidebar_update` frame and its `notification` field are gone ([Web UI and API](docs/guide/web-ui-and-api.md#features)).
- The Homebrew `dartclaw` formula installs `postgresql@18` as a recommended dependency; `brew install --without-postgresql@18` skips it for another server ([PostgreSQL](docs/guide/postgresql.md#macos-with-homebrew)).
- The web UI's vendored HTMX and `hx-sse` extension are 4.0.2, unmodified; the local `hx-sse` teardown patch is dropped because 4.0.2 carries the fix.
- Every task now records where it was started, as workflow runs already did: the web form records `web`, `POST /api/tasks` `api`, `dartclaw tasks create` `cli`, a scheduled task `cron`, Google Chat `/new` its space and sender, and `task_create` the calling turn's surface (with channel, recipient, thread, session key and sender for a chat turn). A task or run started by an MCP client running no turn now records `mcp` (a `workflow_run` call with no turn recorded `api`), and a task or run stored earlier reads as `unknown`. The server sets the origin: `POST /api/tasks` drops an `origin` key from `configJson`, so a client can no longer make a task notify, or push back into, a chat it names. The body accepts `"surface": "cli"` and answers any other `surface` with `400 INVALID_INPUT`. A run's origin also names its starter (`operator`, `github` or `agent`); a run started before 0.29 has no `starter` key. Tasks stored by 0.28.1 keep their chat notifications and push-back delivery ([Web UI and API](docs/guide/web-ui-and-api.md#tasks)). SDK: `RunOrigin` in `dartclaw_core`, read through `Task.origin`; `TaskService.create` and `WorkflowTaskService.create` take `origin:`, `TaskCreationService.create` requires it, and `shouldAlertTaskFailure` takes a `RunOrigin`.

### Removed

- **`TaskOrigin` and `WorkflowRunOrigin` are removed (breaking, SDK)** – `RunOrigin` in `dartclaw_core` replaces both, for tasks and workflow runs alike, and keeps reading the JSON both stored ([Web UI and API](docs/guide/web-ui-and-api.md#tasks)).
- **The SQLite → PostgreSQL importer is removed (breaking, upgrade path)** – `dev/tools/migrate_sqlite_to_postgres.py`, its pinned 0.26.1 manifest and fixtures are gone. It refused stores upgraded from before 0.26, which still carry an orphan column, and had no other users. Moving a 0.26.x SQLite installation to PostgreSQL is a fresh start that keeps canonical files; export `kg_facts` with `sqlite3` first to keep the facts for reference ([PostgreSQL](docs/guide/postgresql.md#upgrade-from-a-sqlite-installation), [ADR-060](dev/adrs/060-postgresql-only-storage.md), 2026-12-08 amendment).

### Fixed

- A `retry:` block on a `scheduling.jobs` entry in `dartclaw.yaml`, such as `retry: { attempts: 2, delay_seconds: 120 }` from the shell-job example, no longer makes the job fail to load. A `retry` that is not a map, or an `attempts` or `delay_seconds` that is not an integer, is refused naming the field, and the skip warning for any invalid entry now names the job ([Scheduling](docs/guide/scheduling.md)).
- A logical agent with a `tools:` list and an `output_schema` can return its result on Claude: the agent policy now admits Claude's `StructuredOutput` reply tool without it being listed, as the task tool filter already did while the turn's schema is active. An explicit deny of `claude:StructuredOutput` still blocks it.
- A logical agent's `tools:` list spelled the provider's way (`WebSearch`, `WebFetch`) now admits those tools at the task tool filter too, as `docs/guide/agents.md` says; before, the agent policy passed the call and the filter refused it.
- `dartclaw doctor` no longer fails `config.valid` for a credential reference, such as `search.providers.<id>.credential`, whose entry lives only in the named credential store; the row now validates the config as `dartclaw serve` loads it.
- When the `claude_binary` content classifier's `claude --print` exits non-zero, the error now carries the CLI's stdout, where it reports authentication failures such as an expired login, ahead of stderr. The classifier also closes the child's stdin, so the CLI no longer waits 3 seconds and prints `Warning: no stdin data received in 3s`.
- In the mobile drawer (and on any touch screen), a project's disclosure row in the rail is now 44px tall like the rail's other entries, instead of 30px.
- The Page Not Found page no longer shows a persistent "Inbox updates are unavailable" error or a rail reading "No chats yet": its rail now carries the navigation only, without the conversation list.
- Opening a chat no longer logs `409 (Conflict)` errors for `POST /api/inbox/<id>/read`. The page sends one read boundary at a time, so a second request no longer races the first and is refused as `STALE_CONVERSATION_REVISION`; it does not resend a refused boundary at the same revision on every scroll event, and a read response can no longer move the page's revision back behind a newer snapshot. `POST /api/inbox/<id>/read` and `POST /api/attention/read` now answer `200` (still `"accepted": false`, code `ALREADY_READ`) when the marker already covers the request, instead of `409`; a stale `conversation_revision` is still refused with `409`.

## [0.28.2] - 2026-11-20

### Changed

- **Container isolation is opt-in (breaking, `container.enabled`)** – an unset `container.enabled` now means `false` on every host, and only `container.enabled: true` isolates. Before, `dartclaw serve` probed for Docker or Podman at startup and isolated wherever one answered, falling back to host execution when a check failed. With isolation off, `serve` runs no runtime probe and logs that the agent has full host access and guards are the only boundary. Under `true`, `serve` selects `docker`, then `podman`, and refuses to start when there is no runtime, no bridge binary for the engine architecture, an undeliverable bridge, or a default provider with no credential a container can use; nothing falls back to the host. A `container` value for `agent.execution`, `agent.agents.<id>.execution` or `tasks.execution` without `container.enabled: true` is refused at config load. `dartclaw doctor` reports its container rows as `skip` when isolation is off and `fail` on any refusal when it is on. The `dartclaw init` Full track's "Enable Docker container isolation?" now preselects No, and a track that does not ask leaves an existing `container:` section untouched. **Migration:** write `container.enabled: true` to keep isolation; `dartclaw doctor` then reports what the host is missing. SDK: `ContainerConfig.declaredEnabled` and `ContainerConfig.resolved()` are removed (`enabled` is a non-null `bool` defaulting to `false`, and `withRuntimeBinary` carries the selected runtime); `resolveContainerPosture` is renamed `selectContainerRuntime`; `inferredPostureCredentialGap`, the `validateExecutionPolicySelections` export and the `containerIsolationActive` parameter of `ConfigApplyService` and `buildSettingsSurface` are gone. See [ADR-064](dev/adrs/064-container-isolation-opt-in.md).

### Fixed

- Workflow steps in a `workspace` container can resolve dependencies and no longer try to use Git. Each step runs in a new container whose package cache starts empty, and the task prompt said only that the container has no network access, so agents resolved offline, failed, and reported the project's tests as unrunnable. Workspace task prompts now say that registry variables such as `PUB_HOSTED_URL` point at the read-only mirror and that the dependency install runs online before any build or test. A container task in a worktree is also told that Git stays on the host: it runs no `git`, and DartClaw commits its file changes and does any push or pull request, so a step no longer fails the run trying to commit ([Security](docs/guide/security.md#language-toolchains-in-the-agent-image)).
- Workflow skill preflight no longer passes a skill that a container step cannot use. Preflight asked the host provider which skills it sees, so a run whose steps execute in containers passed with `andthen:*` references, and each step ran without the skill and improvised. A container carries only the DartClaw-native skills, never the operator's plugins. When workflow steps resolve to container execution, preflight and `dartclaw workflow validate --skills` now check references against those skills alone and refuse the run before dispatch, naming `tasks.execution: host` as the fix ([AndThen skills](docs/guide/andthen-skills.md#user-scope-plugins)).
- `dartclaw serve` no longer warns that a workflow step loses `shell` or a file tool in a container. Every step with a tool policy logged `… is allowed host MCP tool "shell", but this deployment registers no such tool – containerized executions will run without it`, on host execution too, and a container step allowing only those tools also logged that it reached no host tools. The provider runs shell and file tools itself, so they are no longer treated as host tools, and nothing about the container tool grant is logged for a step that runs on the host. A tool the host would have served, such as `web_search` with no search provider, is still reported.

## [0.28.1] - 2026-11-20

### Added

- Workspace containers can install public dependencies through a read-only registry bridge with pinned origins, GET/HEAD only, credential stripping and request audit including the query. Containers keep `network:none`; restricted profiles receive no registry access. Ecosystems are `container.registries` records in the instance config: built-ins for pub, npm (bun included), pypi (pip and uv), crates (Cargo) and go, which ships disabled because its proxy fetches any module path. An entry carrying only `enabled` toggles a built-in, any other entry replaces the record or adds an ecosystem, and an invalid record, or one setting a variable DartClaw sets, stops startup ([Security](docs/guide/security.md#package-registries)). Pub and uv lockfiles are rewritten to the loopback mirror URL, and pub re-resolves possibly at newer versions; npm keeps public tarball URLs in its lockfile and skips audit uploads.
- Workspace containers get a package-cache volume at `/var/cache/dartclaw`, writable and executable, removed with the container; the stock image creates it for uid 1000.
- The `visual` testing profile seeds PostgreSQL before serving with accepted, failed and review tasks plus completed, failed and awaiting-approval workflow runs, including step tasks, artifacts and a pending approval message.

### Changed

- **A missing custom agent image now fails startup (breaking, `container.image`)** – only the default `dartclaw-agent:latest` image is built automatically. A custom tag that does not exist stops `dartclaw serve` with the build command to run, and `dartclaw doctor` names it too; before, DartClaw built the stock image under the custom name. Agent images can be extended with the security guide's pinned Dart, Node, Python, Rust and Go recipes, which are for the projects agents work on – DartClaw itself needs none of them – and workspace task prompts direct missing-binary reports to the recipe and `container.image`. **Migration:** an operator who tagged the stock image under another name builds it once with the printed `docker build -t <image> <context>` (or `podman build`), or sets `container.image` back to the default ([Security](docs/guide/security.md#language-toolchains-in-the-agent-image)).
- NetworkGuard allowlist blocks name `guards.network.agent_overrides.<agent>.extra_domains` for agent-scoped calls and `guards.network.extra_allowed_domains` for global calls.
- Automatic task acceptance and workflow promotion/publish now hold execution surface changes for a person's review. Held tasks and runs name the affected paths. Connected workflow approval covers the reviewed changes and their merge or push destination. A changed candidate requires a new review, including under automatic approval policies. Standalone runs report where to recover held work. Agent review/resume tools cannot release these holds. Host commit sweeps disable repository hooks.
- GitHub `Checks` keeps `Check` and `PowerShell scripts`. Workspace tests, fitness and PostgreSQL checks run in the local release gates. The `linux` gate runs the local checks, build and container posture on the same committed candidate in a Lima VM.
- **Slack moves to the Agent messaging experience (breaking, Slack app)** – the shipped manifests declare `features.agent_view` with `agent_description`, replacing `assistant_view`, which Slack retires in February 2027. The thread status now uses Slack's agent sessions: `agents.sessions.setStatus` sets the session `processing` when a turn starts and `active` when it completes, fails or is cancelled, so Slack's "Working..." indicator never outlives the turn (Slack no longer clears it when the reply posts). The custom "is working..." text is gone, because the session API takes none. **Migration:** move a Slack app created from the 0.28.0 manifests to the Agent experience, on the app's **Agent** page or by editing its manifest; Slack cannot undo the move ([Slack](docs/guide/slack.md#moving-an-app-from-an-earlier-release)). Until it moves, Slack may refuse the status calls, which are logged as warnings; replies are unaffected. `SlackWebApiClient.setThreadStatus` is replaced by `setSessionStatus` taking a `SlackSessionStatus`.
- `implement-prd` and `implement-story` now end with an `andthen:ship --auto` step, and the pull request their publish opens carries the title and body that step wrote: intent, outcomes and proof first, ending with AndThen's `## Ship summary` section (PRD, each story's outcomes with their proof, a verdict per review lens), which AndThen Studio's PR page parses. Before, the PR body was the last step's prompt. The ship step also deletes the shipped plan bundle and commits before the push. A custom workflow opts in with `gitStrategy.publish.pullRequest: <output key>`, naming a step output that holds `{title, body}`; publish fails the run when that output is missing or blank.
- The prebuilt binaries are built with Dart 3.14.0 instead of 3.13.0, which brings the 3.13.7 BoringSSL security fixes into their TLS stack. Source builds still need Dart 3.13 or later. On Linux each archive's `lib/` now also holds its executable's AOT snapshot (`libdartaotdartclaw.so`, `libdartaotdartclaw-workflow.so`), which `bin/` loads at start, so keep `bin/` and `lib/` side by side when installing by hand.

### Removed

- **Intel Macs are no longer a release target (breaking, install)** – no `dartclaw-v<version>-macos-x64.tar.gz` or `dartclaw-workflow-v<version>-macos-x64.tar.gz` archive is published, and `brew install dartclaw` on an Intel Mac stops with an architecture requirement. The 0.28.0 archives remain the last Intel Mac build.
- SDK: `PrGhNotFound`, `SessionErrorEvent`, and the Google Chat webhook's direct-dispatch path (`GoogleChatMessageDispatcher`, `GoogleChatWebhookHandler.dispatchMessage` and `responseTimeout`), none of which a running server reached. `sseStreamResponse` and `sessionRoutes` no longer take an `AgentHarness`.
- SDK: `SecurityProfile.workspace` no longer takes `projectDir`; the profile holds only DartClaw-owned mounts.

### Fixed

- A containerized agent could make host Git run commands of its choosing by rewriting its worktree's `.git` gitlink to a gitdir it built, whose config named a clean filter, `diff.external`, `core.fsmonitor` or `gpg.program`; the workflow sweep, candidate preview, artifact commit, task accept, review diff and read-only check all followed it. Host Git in an agent worktree now passes `--git-dir`/`--work-tree` from the project's own worktree record, and refuses with an error naming the worktree when the worktree directory was replaced by a symlink, the gitlink was rewritten, replaced or removed, or the worktree's index holds a nested repository as a gitlink. A read-only task in such a worktree fails instead of skipping its mutation check, and any task whose worktree is refused while its diff is collected fails without a retry instead of reaching review with no artifacts. SDK: `WorkflowGitPort` methods take the worktree's `projectDir`.
- Workspace git sync (`workspace.git_sync`) is no longer registered while container isolation is on, and `serve` logs one warning saying so. It ran plain host Git in the workspace directory, which every agent container mounts read-write, so a planted `.git/hooks/pre-commit`, a `.git/config` command, or a task worktree's rewritten gitlink ran on the host at the next sync. Workspace auto-commit and push, including memory and wiki backups, therefore stop under container isolation, and the git-sync toggle answers `404 NOT_AVAILABLE`.
- Under `dartclaw service install`, which starts `serve` from the data directory, every workspace container could read the whole data directory at `/project`: the credential store, `gateway_token`, logs and sessions. A project's git token also sat in an askpass file under `/projects` for as long as `serve` ran after a fetch or push. Any agent or command running in a workspace container could read them. The data directory as a whole, with its credentials, logs, sessions and gateway token, is now never mounted; only DartClaw-owned subdirectories are. A runtime directory that is or lies inside the data directory, as under `dartclaw service install`, now resolves to the workspace directory; a local-path project or agent execution directory there is left out, and an API-created local-path project there is refused with `LOCAL_PATH_NOT_MOUNTABLE`; a directory that contains the data directory is mounted with the data directory showing empty. Such a runtime has no local repository and no `_local` project: agents can write the workspace's `.git/`, and host Git there would run their hooks and config. A worktree task or workflow without a registered project, or one naming `_local`, now fails before any Git runs and asks for a registered project, without retrying. A worktree task without a project that runs from the default registered project now records it as its project, so its diff and accept use that project's repository instead of failing at accept. A read-only workflow step no longer runs its `git status` mutation check in the agent's workflow workspace, which the agent can write. A local-path project inside the workspace or a named agent's workspace (`<data_dir>/agents/<id>/workspace`) is refused in every setup: the API answers `400` (`LOCAL_PATH_NOT_MOUNTABLE` with container isolation, `INVALID_LOCAL_PATH` without), and a `projects.*.localPath` there is skipped at config load with a warning. One an earlier version saved there is skipped at startup with a warning naming it; its `projects.json` entry is kept, so move the checkout and register it again outside those workspaces. `serve` logs one INFO line for each directory it leaves out or masks. Git credential helpers moved to `<data_dir>/git-askpass/` (0700), which no container mounts. Restart the service so its containers are recreated, and delete any leftover `<data_dir>/projects/.git-askpass-*` files. SDK: `ProjectService.localProject` and `defaultProject` are nullable, `ProjectServiceImpl` takes `localDir: String?`, and `WorktreeManager`, `MergeExecutor` and `DiffGenerator` take `projectDir: String?`; new are `NoLocalRepositoryException`, `isWithinAgentWorkspace`, `AgentWorkspace.managedRootFor` and `AgentWorkspace.managedDirectoryFor`.
- Web chat keeps its turn-status warning visible during HTTP errors. A late poll response can no longer dismiss or restore the warning after a newer result.
- `dartclaw doctor` (`secrets.permissions`) and `dartclaw secrets audit` no longer fail on an instance logged in with `dartclaw auth codex`. The `codex` CLI writes its dedicated home, `<data_dir>/credentials/codex/`, with 0644 files and 0755 directories and recreates them after a chmod, so every one was a finding the operator could not fix (2,773 on one instance). Inside that home only `auth.json` is still judged by its own mode; any other entry is reported only when no owner-only directory between it and the home keeps other users out. The doctor row's remediation for this class now says to make the paths owner-only instead of pointing at `dartclaw secrets set`. `SubscriptionCredentialStore.codexHomeIn` and `codexAuthPathIn` (`dartclaw_core`) resolve that home and its `auth.json` for a credentials directory.
- A successful local squash accept now force-deletes the exact task-owned `dartclaw/task-<taskId>` branch. Default cleanup still keeps cancelled tasks' unmerged commits and uncommitted work.
- Workflow step turns now retain their tool arguments and results in `GET /api/traces`; previously only ordinary tasks wrote turn traces. Task API execution records also name the resolved container profile.
- Container provider errors keep their readable response body: the host negotiates gzip instead of forwarding unsupported compression choices that produced binary error text and PostgreSQL persistence failures. Bundled DartClaw skills in task worktrees are copies, so their paths resolve inside containers without mounting the host skill cache.
- Structured workflow steps can finalize on containerized Codex's existing live session; they no longer require a durable provider session from its auth-clean home. Explicit persisted resume IDs still require durable-resume support.
- Workflow run detail uses compact step disclosures with 44px touch targets on phones.
- Workflow run metrics show the failed and awaiting-approval status colors used on the run list.
- Shared Context on workflow run detail opens and closes from the keyboard with its expanded state exposed to assistive technology.
- On narrow workflow run pages, Shared Context stacks each key above its value.
- A default install (`dartclaw init`, no `container:` section) on a host with Docker or Podman, with only the `claude` CLI login and no stored credential, no longer stops `dartclaw serve` with "has no credential configured", which `dartclaw doctor` had passed. A container cannot use the CLI login, so `serve` now starts in advisory mode without container isolation, with one warning naming the missing credential (`claude setup-token` + `dartclaw auth claude`, `ANTHROPIC_API_KEY`, or `container.enabled: false`). An explicit `container.enabled: true` still refuses to start. `dartclaw doctor` reports `provider.<id>.credential` as `warn` where `serve` will downgrade and `fail` where it will refuse ([ADR-055](dev/adrs/055-container-by-default-posture.md)).
- An integration-branch workflow whose foreach runs one item at a time (`max_parallel: 1`, e.g. `implement-prd` with `MAX_PARALLEL=1`) failed every item at once: `worktree: auto` resolved that scope to `inline`, which tried to check the workflow branch out in the project checkout while the run's shared worktree already held it. It now resolves to `shared`, so the items run one after another in the run's worktree.
- A streamed Slack reply longer than 4,000 characters that needed its closing edit (Markdown formatting, text from before a tool call, or a stream Slack cut off at 12,000 characters) ended in the thread twice: Slack refused the edit with `msg_too_long`, since `chat.update` takes at most 4,000 characters, not the assumed 40,000, and the full reply was then posted after the streamed text. The stream message now gets the reply's first 4,000-character chunk and the rest are posted after it.
- `dartclaw workflow run` printed a failure after the last step, such as a publish failure, as `Failed at step 9/8`; it now prints `Failed after step 8/8`.
- A `PATCH` of `sessions.dm_scope` or `sessions.group_scope` now changes how the next channel message maps to a session; before, the change was saved but took effect only after a restart.
- `GET /api/traces` no longer fails on PostgreSQL; its summary used a SQLite-only date function.
- The daily token budget now counts a turn in the day it was recorded: usage is keyed by the date in `governance.budget.timezone`, which the budget already read. Before, usage used the server's local date, so near midnight a turn could land in a day the budget did not read. Every daily usage total now follows that timezone (default UTC), budget enabled or not, including the `/health` usage figure.
- A web chat turn that runs on a worker lane now streams its text and tool indicators; before, the stream followed the primary harness, showing only the final frame, or another conversation's text while the primary lane was busy.
- The git askpass helper files under `<data_dir>/git-askpass/` that hold a project credential are now readable by the owner only (0600, script 0700).
- A channel post for an execution-surface hold offers Approve, Reject or Request changes only when it shows the whole path list. Before, the post cut the list at 1,000 characters and passed file names unscrubbed while its button approved every held path. An oversized hold, or one whose paths carry characters a channel escapes or styles (`&`, `<`, `>`, `~`, `*`, a backtick, or an invisible bidi or zero-width control), now posts the path count and the run page link. Connected `dartclaw workflow status` lists every held path instead of a 300-character excerpt. `scrubAgentReportedText` moved from `dartclaw_runtime` to `dartclaw_kernel`, beside the new multi-line `scrubAgentReportedBlock`.
- A `github-token` project's askpass helper answers only git's prompts for `https://github.com`. Before, a `remote.origin.pushurl` or `insteadOf` rewrite pointing at another host received the token; that push now fails as an authentication failure.
- Execution-surface review works on repositories with clean filters such as Git LFS or git-crypt. The candidate preview disabled configured filters while the commit sweep ran them, so the approved tree never matched, the first promotion or publish failed with "Git staged a different tree", and the retry needed a fresh approval. The preview now stages through the same filters.
- A guard added with `DartclawServer.registerGuard` now survives a `security.*` hot reload; before, the rebuild dropped it.
- The `dartclaw serve` startup banner lists Slack among the enabled channels.
- Web UI layout: sidebar chat rows no longer show a lone grey square above the title (line 1 carries provider and model), and a sidebar project lines up with the rows under it. Dashboard section headings sit 12px above the block they label instead of nearer the one before it. The Memory corpus card, the Projects cards (no gap between cards, metadata overflowing at phone width), the Session info cost rows, Settings field groups, the archived-conversation notice and the phone chat topbar are laid out consistently. At phone width a Scheduling table row keeps its three actions on one line and the table scrolls sideways, instead of stacking them into a 165px row. A project mark, channel mark, status dot or `SYSTEM` badge no longer sits on a line of its own above the text it belongs to.
- The HTTP request log no longer records the gateway token from a `?token=` sign-in URL or the signed `?t=` knowledge-source link; both are logged as `REDACTED`, as the webhook `secret` already was.
- The `governance.admin_senders` description no longer claims admins are exempt from the token budget; they are exempt from per-sender rate limits and queue caps only.

## [0.28.0] - 2026-11-09

### Added

- Every workflow run records its **run origin** once, at start: where it was started (`web`, `api`, `cli`, `github`, `cron`, or the chat channel type) plus, for a chat turn, the recipient, thread, session key and sender. The run detail and list APIs return it as `origin`. A run an agent starts with `workflow_run` takes it from the turn that called the tool, on the host and container lanes alike, never from tool arguments. `POST /api/workflows/run` accepts a `surface` marker only as `cli`; any other value is `400 INVALID_INPUT`.
- A PostgreSQL store at the released 0.27 schema is upgraded in place on the next `dartclaw serve`: one transaction adds the nullable `workflow_runs.origin_json` column, keeps every existing run, and reads those runs as origin `unknown`. Any other incompatible store still refuses untouched, and `dartclaw workflow status`, `cleanup` and `doctor` refuse the old shape without changing it (ADR-045 amendment).
- MCP tools that opt in can read the originating turn's channel type, recipient, thread, session key and sender (`McpCallerContext.turn`). Every host harness now presents its own host-minted MCP bearer in place of the shared gateway token.
- Slack channel over Socket Mode, in the new `dartclaw_slack` package. Allowlisted DMs and channels talk to a bound agent in threads: a mention opens a thread, each thread is one session, and replies are posted into it as Slack mrkdwn, chunked at 4,000 characters. `/stop`, `/pause` and `/resume` work as Slack slash commands, answered ephemerally; `/bind` and `/unbind` are not registered on Slack, because a slash payload carries no thread. Configure `channels.slack` with `bot_token_credential` and `app_token_credential`, which name `credentials` entries; a literal token is refused at load, and Slack tokens are masked in logs and audit text. The connection reconnects by itself with backoff up to 60 s.
- Every refusal of a reserved command to a non-admin sender, on any channel, is now written to the audit log.
- Slack over the Events API: set `channels.slack.mode: events` with `signing_secret_credential` (a `credentials` entry name) and DartClaw serves signed requests at `channels.slack.webhook_path` (default `/integrations/slack`), exempt from gateway auth only there. Events, slash commands and interactions reach the same dispatch as over Socket Mode. A request without a valid `v0=` signature, or timestamped more than 300 s off, gets `401`, never starts a turn and is written to the audit log (guard `slack_signature`); a body over 1 MiB gets `413`; Slack's retry of an event it already delivered is acknowledged and not processed again. If Slack rejects the bot token at start, signed requests are still acknowledged but start no turn until the token verifies.
- Slack app manifests for both transports (`examples/slack/manifest-socket.yaml`, `examples/slack/manifest-events.yaml`) and a setup guide, `docs/guide/slack.md`, from manifest import to a first DM.
- `dartclaw doctor` adds `slack.credentials`, `slack.auth`, `slack.scopes` and `slack.transport` rows while Slack is enabled: they name a missing or revoked credential, missing or extra scopes, a dead socket, and a likely wrong signing secret. `/health` carries a `slack` object with the transport's state and no secret.
- A workflow run's started, awaiting-approval and finished or failed posts reach the thread that started it on Google Chat and Slack, or one thread per run in the channel set by `workflow.chat_notifications`, and go out as plain messages on WhatsApp and Signal. Task notifications and `/bind` thread on every channel that declares the threaded-notification capability, so Slack threads tasks as Google Chat does.
- With `base_url` set, each wiki and knowledge graph source in a `context_research` packet carries a signed `url` that opens that one source read-only at `GET /knowledge/source`, with no DartClaw login. A link works until the gateway token rotates or it is 30 days old; every failure answers the same 404, and a graph fact's private `source` is never shown.
- A chat-channel turn changes the shared wiki or knowledge graph (`wiki_write`, `kg_add`, `kg_invalidate`) only for a sender in `governance.admin_senders`, on every channel; every channel-origin attempt is audited with channel and sender. Other callers write as before.
- Slack replies to a thread or DM stream in as the agent writes them and end as one message holding exactly the turn's reply, with an assistant status while the turn runs. A stream that cannot start or fails midway still delivers the complete reply once; `channels.slack.streaming: false` keeps chunked posts. Streaming needs the `chat:write` scope and the status `assistant:write`.
- Files posted to the agent in Slack (up to 20 MB each, 5 per message) reach its turn, stored in the session like a web attachment, with text files inlined in the turn context. A refused or failed file is named in the thread and the message text is still processed.
- Images attached in Slack or in the web composer (PNG, JPEG, GIF, WebP up to 5 MiB) reach the model as image input on the Claude Code and Codex harnesses, so the reply can describe them; a harness without image input still receives the image named.
- A workflow run's awaiting-approval post on Google Chat and Slack carries Approve and Reject buttons. A click resolves the run once, only from a sender in `governance.admin_senders` and only with the post's single-use nonce; a refusal is answered to the clicker and leaves the post and its buttons in place, and every resolution, from a button, the `workflow_resume` and `workflow_cancel` agent tools, or the run page and HTTP API (`web`), is written to the audit log (guard `RunApprovalGate`, with `runId` and `stepId`). The post is then edited to name who resolved it and when. `workflow_status` reports a run's state. An empty `admin_senders` makes every sender an admin, so in a group channel every member can approve or reject runs. WhatsApp and Signal posts have no buttons.
- An approval gate can offer **request changes**: name an earlier top-level step in `revise` (and optionally `maxRevisions`, 1 to 10, default 3) and a reviewer can send the run back to that step with feedback instead of rejecting it. The step re-runs with the feedback, the steps after it run, and the run pauses at the same gate again; everything before the step is kept. It works from the run page, `POST /api/workflows/runs/<id>/request-changes`, the `workflow_request_changes` agent tool, a Slack modal and a Google Chat dialog, with the same admin check, nonce and audit as Approve and Reject (the audit entry names the round, never the feedback). Gate conditions now also read a workflow variable when no context value has the name, and `implement-prd` gains an opt-in plan review: start it with `PLAN_REVIEW=true` to approve or revise the plan before any story is implemented.

- A task or workflow step started from a channel message acts as that message's sender: its turns carry the sender's channel and identity, so the admin gate on shared wiki and graph writes holds when work is delegated. Run control (`workflow_resume`, `workflow_cancel`, `workflow_request_changes`) refuses these delegated turns whoever requested them, because an approval gate needs a human, not the agent resolving its own work. `task_create` called during a channel message now records that message as the task's origin, so the task posts its status and review requests back to that conversation.
- The Accept and Reject buttons on a Google Chat task review card now work only for a sender in `governance.admin_senders`; a refused click leaves the task in review, and every click is audited (guard `TaskReviewGate`). Before, any member of the space could accept or reject. The agent's `task_review` tool (accept, reject, push back) applies the same rule to a chat turn and refuses task and workflow-step turns, and `task_bind` and `task_unbind` do the same as the admin-only `/bind` and `/unbind` commands, with a refusal audited like the command's. A refused task or workflow-step turn is audited too, under the same guard. Web chat, scheduled turns and the gateway token are not gated.
- In Slack events mode, a signed event, slash command or interaction that arrives before the bot token is verified now gets `503` so Slack redelivers it, instead of a `200` that lost it.
- A missing or invalid citation source-link token now counts as a failed authentication (failed-auth event, shared rate limit, `429` past it), and the source page ships no command palette or shell scripts.
- Every channel post for a task or workflow run is logged at INFO with its ID, event kind, event time and the delay since the event.
- An `implement-story`, `implement-prd` or `code-review` run that completes with review findings below the gating severity (`medium`, `low`) creates one `draft` task listing them, with the run's inputs and a link back to the run page. The run page shows "N follow-ups" linking to it, `GET /api/workflows/runs/<id>` returns `followUpTaskId`, and the run's finished chat post carries one "N follow-ups → <task page link>" line. Nothing runs until an admin starts the draft from the task page. Built-in review steps now declare a `verdict` output, and the `verdict` preset's `findings` lists every finding rather than none on a passing review. A custom workflow whose steps declare a `verdict` output gets the same draft.

### Changed

- **Breaking:** the built-in implementation workflows are named after their input: `story-and-implement` is now `implement-story` (a feature description or a FIS) and `plan-and-implement` is now `implement-prd` (an existing PRD). Their steps and variables are unchanged. Update `workflow run` invocations, schedules and custom workflow YAML that name them; the next `serve` start removes the old managed copies from `data_dir/workflows/built-in/`. A copy you edited there is kept and still loads under its old name, so delete it.
- **Breaking:** a logical agent's `prompt` (`agent.agents.<id>.prompt`) is now extra instruction appended after its workspace `SOUL.md`, `USER.md`, `TOOLS.md` and `AGENTS.md`, not a replacement for `SOUL.md`. If you used `prompt` to override the persona, move that text into `data_dir/agents/<id>/workspace/SOUL.md`. Under the `restricted` profile the prompt is still the whole persona (the built-in `search` agent is unchanged), and an `output_schema` contract still comes last.
- Slack DM pairing (`dm_access: pairing`) can now be confirmed through the `dm-pairing` routes and the allowlist API, which accept `slack`; before, the code Slack sent could never be approved.
- Bounded request-body reading, trusted-proxy remote-key selection, failed-auth events and the 1 MiB payload limit for webhooks now have one owner in `dartclaw_core`; the GitHub, Google Chat, MCP and gateway-auth routes keep their behavior and status codes.
- `dartclaw doctor`, `dartclaw secrets audit` and setup accept a Slack credential reference whose entry exists only in the credential store (`dartclaw secrets set`); presence is judged by the `slack.credentials` row.
- **Breaking (SDK):** memory tools are served only over `/mcp`. The in-process Claude route (`sdkMcpServers` in `initialize`, answered over the control protocol) is removed with the `onMemory*` and `onContextualMemory*` callbacks on `ClaudeCodeHarness`, `HarnessFactory` and `HarnessFactoryConfig`, so an embedding that runs harnesses without `dartclaw serve` no longer gives them memory tools, and neither does a `serve` with authentication disabled on a non-loopback host, which mounts no `/mcp`. `McpProtocolHandler.scopedTo` and `forHarness` are replaced by `forCaller(McpCaller)`, `TurnAwareMcpTool` is merged into `ContextualMcpTool` (`callWithContext`), and `toolCanonicals` moves to the `McpProtocolHandler` constructor.
- `/mcp` with the shared gateway token, or without a bearer on an authentication-disabled loopback deployment, now runs `context_research` and the memory tools as the owner: it researches and searches the owner's memory plus the shared wiki and knowledge graph, where `context_research` was refused before.
- A host harness that calls a caller-scoped DartClaw tool between turns (`kg_add`, `wiki_write`, `task_*`, `workflow_*`, `schedule_upsert`, `memory_*`, `context_research`) is refused with "Tool requires authenticated caller context". Before, the turn-reading ones ran as the deployment.
- Guards evaluating a `/mcp` call from the gateway token, a named client or a host harness now see the canonical tool name too, as container calls already did, so a tool policy that names `web_search` also matches `brave_search` and `tavily_search` there.
- A `schedule_upsert` call parked for operator approval records its caller (`system`, `agent:<id>`) as the requester, no longer the tool name.
- A Claude tool call denied by a guard now carries the guard's reason to the model (`permissionDecisionReason`), where it saw only a generic "Blocked by hook".
- Agents on every harness can no longer read credential files: `.env` and `.env.*`, `*.pem`, `*.p12`, `*.pfx`, `id_rsa*`, `id_dsa*`, `id_ecdsa*` and `id_ed25519*` files, and the data directory's `dartclaw.yaml`, `gateway_token` and `credentials/` are now `no_access` file-guard defaults; before, the files were readable and `credentials/` and `gateway_token` were unprotected. `.env.example`, `.env.sample`, `.env.template` and `.env.dist` stay readable and writable. A new file-rule level, `allow`, exempts matching paths from every other rule: `guards.file.extra_rules: [{pattern: '**/.env', level: allow}]` makes `.env` readable again. `*.key` and `.kube/config` stay `read_only`.
- **Breaking:** the database size metric is removed: `db_size_bytes` from `GET /health`, `search.dbSizeBytes` from `GET /api/memory/status`, "DB Size" from the health dashboard and "DB size" from the memory dashboard's Search card. It measured a SQLite `search.db` that PostgreSQL storage never creates, so it read 0 B, unknown, or a leftover file's size. For the real figure, ask PostgreSQL (`SELECT pg_database_size(current_database())`). **Breaking (SDK):** `DartclawConfig.searchDbPath` and `HealthService`'s `searchDbPath` parameter are gone.

### Fixed

- `context_research` no longer depends on the built-in `search` agent. It synthesizes on an internal agent that may call no tool and runs wherever the deployment runs its agents. Before, it failed with `Unknown agent: search` once any agent was configured under `agent.agents`, and with container isolation off, the `search` agent's `restricted` profile could not run at all.
- `context_research` now answers from up to 2,000 characters of each matching wiki page. Before, it saw only the 240-character search snippet, which drops the middle of a page whose matches sit near both ends, so answers came back incomplete.
- `context_research` now returns the cited statements its synthesis agent wrote. That agent's reply is held to a JSON schema, and a reply outside it fails the call with the reason. Before, a reply the host could not parse, such as JSON wrapped in a Markdown code fence, was silently replaced by the raw retrieval excerpts, so callers got excerpts instead of an answer.
- `context_research` now works for agents that run on the host and in the owner's own chat. Before, every call from a host-mode agent, such as a channel-bound agent with `execution: host`, failed with "Tool requires authenticated caller context". It now searches that agent's private memory plus the shared wiki and knowledge graph, and the owner's chat searches the owner's memory. `memory_*`, `schedule_upsert` and the shared-knowledge writes called from a host harness now also run as that agent or the owner: memory stays inside the agent's own workspace, and a temporary conversation can no longer write durable knowledge through them.
- A channel-bound agent with a closed `tools` list is now offered only the DartClaw tools that list allows when container isolation is off, and `/mcp` refuses a call to any other. Before, `tools/list` showed it every DartClaw tool, and it tried tools the guard refused (`memory_search`, `Read`) and gave up without calling `context_research`.
- An agent's scheduled memory journal and curation (`memory-journal:<agent>`, `memory-curation:<agent>`) on the host now write into that agent's own memory, marked as journal and curation entries. In 0.27 they wrote into the owner's memory.
- A workflow run on a branch other than the default of a project cloned with the default `shallow` strategy (for example `code-review` with `BRANCH: feat/x`) no longer fails with `invalid reference: origin/<branch>`. The pre-run fetch now writes `origin/<branch>`, which also repairs clones already on disk.
- The run page's loop steps show the loop's actual iteration ("Iteration 1/3"); they showed "Iteration 0/3" whatever ran, because the count was read from the wrong place in the run's context. `buildLoopInfo` now takes the `WorkflowRun`.
- A project added under `projects:` no longer reads as `error` ("clone was interrupted by restart") while its first clone runs at startup; it stays `cloning` until the clone finishes.
- A full `concurrency.max_parallel_turns` cap no longer crashes the task poll. The task stays queued and starts on a later poll. A daily-budget block or loop abort at admission now fails the task without retry instead of escaping as an unhandled error.
- A web chat message deferred on a full turn cap ("Waiting for provider capacity") now starts on its own once a slot frees, without a manual Release. A later message in the same conversation queues behind it instead of overtaking it. A message whose dispatch fails for another reason, such as an exhausted daily budget, is held with the reason instead of blocking every later send until restart.
- A turn rejected by the full turn cap no longer counts toward loop detection's turn chain or the global rate limit. Loop and rate-limit checks now run after the cap admits the turn, so a rate-limited turn waits while holding its slot.
- Channel messages no longer dead-letter after about 3 s of a full turn cap. The turn waits for a free slot, and the inbound message is recorded once rather than once per retry.
- The channel message queue now follows `concurrency.max_parallel_turns` reloads; before, it kept the startup value. A freed queue slot is no longer taken by a second turn alongside its waiter, and stopping the queue while a session waits for a slot no longer raises an unhandled error.
- A queued task or workflow step polled every 2 s behind a full worker pool (`providers.<id>.pool_size`) no longer counts toward loop detection or the global rate limit. Under `governance.loop_detection` action `abort`, such a task could fail as a detected loop without ever running.
- A WhatsApp or Signal reply that fails to send is now retried on its own under `channels.retry_policy`; before, the queue re-ran the whole agent turn, recording the inbound message again and possibly answering twice. A failed turn now gets one apology and is not re-run.
- A `runtimeCwd` injected into `DartclawRuntime.build` or `stageHeadless` now reaches every repository-scoped surface, where it reached only task wiring before: agent spawn directories, project behavior files, the container `/project` mount and the implicit `_local` project. A runtime built for one repository from another directory no longer splits across the two. Without a project service, session and conversation routes no longer treat the process directory as `_local`.
- The file guard's `no_access` rules (`.ssh`, `.gnupg`, `.aws/credentials`, `.netrc` by default) now hold for Claude's `Grep` and `Glob`; before, those searches skipped the guard and could read a protected path. They now evaluate as `file_read`, and a search is refused when the directory it searches is, or lies inside, a `no_access` path. Allowing `file_read` now also admits `Grep` and `Glob`, and denying it withholds them; a policy entry naming `claude:Grep` or `claude:Glob` no longer matches.
- The workflow run page now shows a step's Context Inputs and Outputs for every step type; before, values the run held showed as "(not yet set)". The approval banner now points to the controls above it and names the ones the gate offers, including Request changes on a gate with `revise`.
- A Codex run on a stored ChatGPT subscription now keeps the read denies of your Codex permission profile. DartClaw runs it in its own Codex home, which carried only your plugins and skills, so a profile set in `~/.codex/config.toml` (`default_permissions` with `"**/.env" = "deny"`-style entries) did not apply and the agent's shell commands could read those files. The selector and its `[permissions.*]` tables now travel with the plugin mirror. Setting `providers.codex.sandbox` still replaces the profile for DartClaw's threads, so leave it unset to keep the profile; see [Security](docs/guide/security.md#who-protects-what).
- A file-guard rule naming an absolute path now also holds for a file not created yet beneath a symlinked directory, such as macOS `/var` (really `/private/var`); before, the guard compared the unresolved path and let the write through.
- On macOS, `dartclaw doctor` now sees a running server on the default `host: localhost`. Its port check bound `127.0.0.1` while `serve` listens on `::1`, so it reported the port free, never read the server's `/health`, and skipped `slack.transport`. `init`'s port prompt had the same blind spot. Both now probe the host `serve` binds.
- A `--standalone` workflow run started without `PROJECT` now runs its git strategy (integration branch, promotion, publish) against the repository it was started in. Before, it skipped creating the integration branch, then failed the first coding step with "promotion failed: step has no project binding", leaving that step's commit on a detached worktree. Passing `-v PROJECT=_local` worked around it.
- The automatic session-title agent may now call no tool. It reads the conversation's first exchange, which is untrusted text, and its empty tool list was unrestricted on a host worker, so text in that exchange could steer it into any tool the deployment allows. It still returns its schema-bound title.
- The page a Slack citation links to (`/knowledge/source`) now reads as a document. It shows the page's own title instead of the file name, a quiet line for confidence, provenance and last update instead of the raw YAML frontmatter, and a header saying it is a read-only source from the knowledge base. The authenticated `/knowledge/wiki/` view no longer shows the frontmatter as text either.
- A channel turn's system prompt now tells the agent to write standard Markdown, links as `[label](url)`. An agent that knew it was in Slack sometimes wrote Slack's own `<url|label>` links, which DartClaw escapes so a reply cannot ping `@channel`, so those citation links showed as plain text. A Slack reply now also renders such a link to an `http(s)` address as a link; every other `<…>` form stays escaped text.
- `context_research` now returns status `no_relevant_sources` when it read candidates and none answers the query. It returned `ok` with no statements beside a non-zero source count, which an agent read as a failed search and reported to the user as one.
- `dartclaw serve` no longer stalls on shutdown when the automatic session-title turn is about to start. Shutdown cancelled the turns active at that moment, then waited for the title work, so a title turn that started just after the cancel held shutdown until the provider answered. With a slow provider `serve` hit its 10-second deadline and exited with status 1 without closing storage. Once shutdown begins, a new turn from any `TurnManager` caller (title, channel, scheduled job, logical agent) is refused and never reaches the provider. A session whose title turn is refused keeps its fallback title and is not retried after restart.
- `dartclaw serve` no longer stalls on shutdown when a web message is waiting for another session's running turn. Shutdown waited for that message before cancelling any turn, and only the cancel could free it, so a slow provider ran into the same 10-second deadline and exit status 1. Shutdown now cancels first. The waiting send answers `503 SERVER_STOPPING` and its message is kept as held, to release or remove after restart.

## [0.27.2] - 2026-10-02

### Changed

- Built-in implementation workflows use AndThen 1.0's `andthen:plan` and `andthen:exec-plan`; a skipped story blocks its dependents from runnable discovery.
- Renamed the one-story workflow to `story-and-implement` and removed retired council steps from the maintainer inline workflows. Running these workflows requires the single AndThen 1.0 plugin.
- Review steps permit Claude's independent reviewer passes through the explicit `claude:Agent` tool grant.

## [0.27.1] - 2026-09-29

### Fixed

- Standalone workflows no longer require PostgreSQL. Both CLI entry points persist execution records in a locked JSON checkpoint under `<data_dir>/standalone/`; workflow initialization needs no database URL. Sessions and recovery state are separate from server state, and existing database histories remain untouched.
- Standalone pause, cancel, and approval decisions preserve the latest workflow progress across processes. One active execution runtime per data directory prevents duplicate execution while allowing status and lifecycle commands.

### Changed

- LOC checks now fail only at 10% or more above their recorded targets. Package shrinkage no longer requires rebaselining.

## [0.27.0] - 2026-09-29

### Fixed

- Claude workflow turns now wait for the last background subagent's notification turn even when that agent has already left the active task list.

### Changed

- AndThen 1.0 workflow compatibility: `plan-and-implement` uses `andthen:spec` for PRD breakdown, both pipelines drop retired document-review steps, and `spec-and-implement` rejects written non-FIS input with a pointer to the plan workflow.
- Workflow token usage now distinguishes measured zero from unavailable accounting. Uncapped runs label known totals as incomplete lower bounds; capped runs stop dispatch when required usage cannot be verified.
- Workflow event streams now include the persisted failure cause in connected snapshots, and status changes retain
  their transition cause, so an accounting stop and a retryable execution pause remain distinguishable to live clients.

- Codex launches disable the client-side native question tool and guide new threads to ask for clarification in a final reply. Structured native questions that still arrive produce redacted warning logs with their source and options; DartClaw supplies no answer and keeps the provider's real turn outcome.

- Claude token and cost accounting now includes delegated model usage once per turn, including resumed sessions and workflow follow-ups. Incomplete measurements retain known tokens and expose unavailable cost instead of charging cumulative totals again.

- Host Claude `dontAsk` launches now request native prompts `none` while retaining subprocess credential scrub and
  `PreToolUse` guards. An incompatible CLI is refused before a turn, and workflow records expose the effective posture.

- Agent and global New chat now use the owner workspace without a project. Named projects have explicit chat entry
  points and separate navigation. Eligible idle owner chats can move between general and project context with a
  revision check; history and drafts remain, while the new context applies to future turns. This pre-release change
  uses fresh conversation state and does not migrate existing chats.
- Web chat preserves the visible message position when loading earlier messages and navigating back, and keeps turn
  recovery active after an SSE disconnection.
- The `dartclaw_runtime` LOC ceiling rises from 75,596 to 77,328 under ADR-033 after the general/project context
  implementation measured 75,828 lines. Oversized service and test files were reduced before this reviewed raise;
  the remaining growth owns context validation, revisioned moves, API routes and projections.

- Claude workflow skill preflight now uses the provider's native settings, so plugins configured through
  `providers.<name>.settings` are visible before a step runs.
- Bundled workflow remediation now invokes `andthen:implement-fix`, matching the current AndThen skill contract.
- Workflow task metadata now merges through PostgreSQL without failing on SQLite-only JSON syntax.

- The 0.27 LOC ceilings now reflect the joined tree: core ratchets to 32,367 lines and CLI rebaselines to 14,480.

- Release checks retain commit-bound gate receipts, support local runs, status inspection and resuming unchanged
  candidates, and include PostgreSQL and host builds. Quick checks report incomplete coverage. PowerShell validation
  shares one script between Windows development VMs and CI.

- PostgreSQL verification provisions a disposable pgvector database when no test URL is supplied and includes vector,
  conversation, workspace and interlock suites. Native release builds default to `.agent_temp/native-cache` and verify
  their archive before replacing build outputs.

- PostgreSQL 14+ is now the sole runtime database, with built-in lexical search as the default and pgvector-backed
  hybrid search remaining explicit. Native setup and `doctor --fix` cover an empty schema without administrator
  credentials; `init` leaves a fresh schema for `doctor --fix` and creates an owner-only config. A bounded offline utility
  moves the supported 0.26.1 SQLite records into an empty current schema.
  Runtime packages and release archives no longer carry SQLite.

- Server shutdown now waits for conversation outcomes and pending writes before closing storage, and holds queued
  conversation work instead of starting another turn during shutdown.

- Conversation search now spans authorized owner and configured-agent history, including exact matches outside the
  loaded transcript, with current/global, lifecycle and project scopes and exact-message navigation. One typed catalog
  supplies the Cmd-K and slash palettes with nine built-ins plus authorized provider-native skills; unknown slash text
  remains ordinary provider input, unchanged. Global search controls retain 44px touch targets on mobile.

- Memory dashboard refreshes leave the page in place while a confirmation dialog is open, so a pending prune action
  keeps its trigger.
- Chat history preserves selected tool output across conversation switches and selected message or tool text on reload.
  Message, tool, approval, and recovery controls keep 44px targets at desktop and mobile widths.

- Owner-authorized temporary conversations are implemented for the mediated Codex container row. Their session,
  messages, history, attachments, usage context,
  provider home, browser draft, and replay state stay within process, container, or page memory. They are excluded from
  conversation and memory projections, daily logs, personal memory, shared wiki and KG writes, and knowledge-inbox
  intake. Process logs omit prompt previews. Explicit end revokes the conversation after confirmed shutdown, and
  confirmed export streams a durable Markdown copy.

- Conversations now show their immutable workspace owner separately from revisioned current and next-turn project,
  directory, provider, model and effort context. Changes are authorized and captured at admission, telemetry names its
  session and source, and the one schema-bound automatic title attempt cannot overwrite a manual or newer title.

- The conversation sidebar is now a stable inbox with independent unread, execution, attention, draft and settled
  state. A persistent topbar attention feed links to durable history records and resolves still-pending approvals by
  exact request identity. Settled conversations remain readable and writable, restore on new work, and can be settled
  automatically after a configured idle period.

- Conversation drafts now survive reload with file bytes intact, remain editable while a turn runs, and can be queued,
  stopped, or steered explicitly. Stable submission claims prevent duplicate dispatch across retries and restart, while
  passive browser views reconcile ordered queue and recovery state from one durable session snapshot. A claim a restart
  leaves unconfirmed is reported for review and settles as failed on the next dispatch; it never blocks later sends or
  held queue items.

- Conversation history now loads in bounded, deep-linkable windows and retains grouped tool and approval records across
  reload. Exact live Codex `on-request` and Claude native permission requests can be approved once from ordinary web
  chats; failed inputs can be retried, edited into a linked chat, or forked without changing their source history.

- Named agents now use a fixed host-managed execution home at `data_dir/agents/<id>/workspace`. Setup validates every
  destination before mutation and writes an exact id-only `identity.json` marker before workspace content. Unsafe ids,
  symlinks, mismatched markers, and non-empty unmarked homes are refused without adoption or deletion. The former
  `agent.agents.<id>.workspace` key is a breaking removal: any occurrence is refused, with no replacement path or
  sharing choice. Retained sessions keep their absolute historical binding; if its agent was removed or relocated,
  history remains readable but branch and fork direct the operator to a new conversation.

- Managed named-agent workspaces own their private canonical memory, daily logs, and lexical, vector, and conversation
  projections only when the existing tool policy grants the relevant read or write operations. Ordinary memory tools
  stay within the session's pinned principal. `context_research` combines that caller-private memory with the shared
  wiki and knowledge graph while excluding other principals and the knowledge inbox. Read grants govern retrieval and
  rebuild; write grants govern mutation, journal, and curation work. Startup keeps each eligible workspace independent.

- The owner Memory page and API now inspect, search, and page canonical entries in one selected default, configured,
  or validated retained agent corpus. Entry edits and curated removals check collection and entry revisions, report
  index health separately, and leave source observations, transcripts, audit records, and backups in place.

- Named context-engine clients now have exactly three read tools: `context_research`, `kg_query`, and `kg_timeline`.
  This is a breaking removal of `memory_search` and `memory_read` from that profile. Clients see only the explicitly
  published wiki and knowledge graph, while owner and named-agent research add only the caller's own personal memory.
  Knowledge-inbox files are never research sources, and direct KG results and citations no longer reveal stored private
  source provenance.

- `dartclaw_core` and `dartclaw_runtime` `lib/` LOC ceilings rebaselined for the milestone's backend scope
  (core 31254 → 34710, runtime 68649 → 75596), each cut to the ratchet's own maximum for the measured size.

- The web UI takes a desktop density tier at ≥769px with a fine pointer: buttons and form controls drop from ~37px to
  28px, their small variants to 24px, the topbar from 48px to 40px, chat rail rows to a 30px single line, and chrome
  text to 13px while message bodies stay 14px. Icon-only buttons are borderless at rest and scrollbars are invisible
  at rest. Below 769px or under a coarse pointer every control keeps its 44px touch box.

- Touch targets across the whole web UI are that same 44px on the width-or-coarse-pointer query. They were a separate
  48px regime keyed on width alone, which both disagreed with the design system and left a touch-screen laptop at
  desktop width on 28px targets: generic controls, the topbar menu and theme toggles, tab and pager anchors, login
  inputs, chat rail rows and the task and project dialogs.

- Rebuilt the chat shell and transcript on those components: a 760px transcript column, a 240–420px resizable rail
  (280px default) carrying project lines, an all-projects scope selector and grouping by none, project or status,
  per-turn tool disclosures that stay expanded while running, failed or blocked, and a floating composer whose 28px
  send icon replaces the 44px labelled button.

- The chat visual gate replaces its 20% pixel diff with measured layout assertions at 1440px and 390px — control
  heights, idle composer height, horizontal overflow, column width, and touch-tier floors — plus a pointer hit test.

- Upgraded the web UI to HTMX 4.0.0 and its bundled `hx-sse` streaming extension, with Trellis 0.11.1.
  Adapted navigation, streaming, form feedback, and confirmation handling to the new browser lifecycle.
  The streaming extension includes a local cleanup fix for an upstream unhandled error on close.
  All browser assets continue to load from the DartClaw instance.

- Every form select in the web UI now opens a themed, keyboard-navigable option list built from the app's own menu
  vocabulary; the native element stays the value authority and resyncs on form reset and option rewrites. Text controls
  carry a visible resting boundary, and settings field labels show their restart, reload or read-only tier as a quiet
  marker instead of a pill.

- The composer's project chip and model pill open separate popovers: **Project** (project, directory, a link to Session
  info) and **Provider and model** (provider, model and effort as dropdowns). The model list is what the provider
  reports for the account, discovered at startup without a turn – Claude from its `initialize` models and
  `get_settings`, Codex from `model/list` and an ephemeral `thread/start` – with each model under the provider's own
  name, Default labelled by what it resolves to, and Effort offering exactly the selected model's efforts (locked for
  a model reporting none). The pill and the topbar crumb name the model the same way. Until discovery succeeds the
  pickers offer Default plus any staged value, and a failed provider is retried at most every 5 minutes. A change
  applies to the next turn when it is picked (Directory on Enter or leaving the field), with no Apply button; a refused
  change shows why and the controls return to the applied context. The context diagnostics stay on Session info.
  Queue, its steer caret and send share one 28px control tier, and queued-turn actions rest borderless.

- Enter sends a chat message and Shift+Enter starts a new line; Ctrl/Cmd+Enter still sends. On a touch screen Return
  keeps starting a new line and the send button sends. The composer hint reads *⇧↵ for new line*.

### Fixed

- Dropdown menus and command palettes highlight exactly one row, moved by the pointer and the arrow keys alike, and
  popovers no longer tint or lift under the pointer. A dropdown without room below its trigger opens upward or shrinks
  and scrolls. Clicking inside the slash, `@` or Cmd+K palette keeps keyboard focus in its input.
- Popovers and dropdown menus draw a visible edge, so a dropdown opened inside the composer's Provider and model
  popover no longer merges into it, and both composer popovers keep an even bottom inset. The temporary-chat
  confirmations use the standard dialog frame, and the New Task form spaces its fields again.
- The 404 page's Back to Home button lost its arrow glyph and label centring to the empty-state hero rule.
- Cancelling a turn while the Claude harness was inside a tool call never settled that turn: the stop path tore the
  process down without completing the in-flight turn, so the session lock stayed held for the life of the server and
  every later send hung (the browser showed "Request failed"). Stopping now settles the stranded turn, as Codex already
  did.

- Retired model identifiers no longer ship as defaults: the workflow `reviewer` role defaults to `claude-opus-5`
  instead of the retired `claude-opus-4`, and `dartclaw init` offers `gpt-5.6-sol` instead of `gpt-5`, which a ChatGPT
  subscription cannot serve.
- Codex model recognition now matches by identifier shape, as Claude model recognition already did, instead of an
  enumerated list of vendor model names that went stale on each Codex release. `sessions.model`,
  `sessions.channels.<key>.model` and `governance.crowd_coding.model` no longer raise an unrecognized-model advisory
  for a current Codex model; a malformed identifier still warns and is still kept as configured.
- The inbox and attention endpoints now require operator/admin access, like the other owner conversation endpoints.
- An agent's explicit `context_research` grant is now reachable from a container: the tool carries a canonical name, so
  the bridged-MCP allowlist can admit it instead of denying it as unmapped.
- Workspace maintenance rotates its internal session when an agent binding changes. Conversation vector rebuilds
  include removed but persisted principals, and ordinary agent memory excludes wiki sources.
- Reused attachments retain every submission claim. Steer serializes cancellation and follow-up admission, context
  changes validate retained draft inputs, and edit/fork rejects a stale conversation revision.
- Paged transcript history retains the owning turn's records. Search rejects a result if its authorized snapshot
  changes during retrieval, and attention read markers cannot move backward.
- Temporary search navigation keeps drafts in page memory. Generic deletion uses confirmed temporary teardown;
  Markdown exports contain message text separately from generated lineage and attachment sections.
- Configured-agent containers expose only their workspace and authorized execution path. Attachment deletion rejects
  non-UUID identifiers before filesystem access, including Windows separators.
- Browser qualification rejects accessibility violations and incomplete audits, resolves CSS colors through the
  browser before computing contrast, and starts its channel fixture with the production session-key format.
- Idle global event streams open immediately. Composer controls wrap within the viewport and retain 44px action targets
  at the touch tier.
- Stop and Steer follow the server's cancellable state. Live conversation updates no longer discard pending searches.
- Rail elapsed time for a turn running past an hour reads `1h02m` instead of `62m14s`.
- A queued or held message row no longer pushes its remove button past the right edge at 390px, where the viewport
  clipped it out of reach; the message text ellipsizes instead.
- The chat rail's Archived disclosure takes the density tier's 30px instead of 36px, and its touch floor is canon's
  44px on the width-or-coarse-pointer query rather than 48px on width alone.
- The composer's attach control is a real button; it was a `<label>` carrying `role="button"`, which ARIA does not
  permit on that element. The queued-message list is marked up as a list.
- The chat layout gate asserts 44px targets only at the touch tier, skips controls that are not rendered, and reads
  the send control's stop state from the send button the rebuild folded it into. It also fails a dock control that
  the viewport clips or that something else covers.
- The browser accessibility gate still fails every violation and every other incomplete, but exempts a contrast result
  whose every node reports only that axe could not resolve the element's background, and prints how many it exempted.
  Chat controls that hit-test as topmost and in view, on an opaque ground, were reported that way.
- `dev/tools/test_workspace.sh` runs the renamed conversation-loop visual checks test; it called the pre-rename name,
  which aborted the whole workspace test tier at that line.
- Search displays server errors without a success token instead of remaining on “Searching…”, and uses a consistent
  unavailable state for network failures.

### Release holds

- The 0.27 release remains held until the full repository gate passes on the exact committed candidate with an empty
  worktree, including CI, container, native Windows, and release checks.
- Physical iOS and Android keyboard, safe-area, and paste checks; screen-reader evaluation; owner task and attention
  evaluation; supported-provider live workflows; and temporary Codex EOF and forced-termination checks still require
  their documented release evidence.

---

## [0.26.2] - 2026-09-14

### Fixed

- **Per-session token accounting includes subagents and every model request** – `session_cost:<sessionId>`, the
  `usage.jsonl` rows and the workflow digest's per-step `tokens` under-reported on both harnesses. Claude: the CLI's
  `result` usage covers the main conversation only, so the subagents a step spawns through the `Agent` tool were
  counted nowhere; `ClaudeProtocolAdapter` now credits them from the `assistant` frames carrying `parent_tool_use_id`
  (last frame per message id – earlier frames carry partial counts). On the retained 2.1.270 run this moves the
  step from 38,867 to 70,840 tokens (cache read 1.01M → 1.40M, cache write 189k → 315k). Codex: the adapter read
  `tokenUsage.last`, the most recent model request, so a 566-second step recorded 4,481 tokens; it now credits each
  settled turn with the growth of every thread's cumulative `total` since the previous turn, and `CodexHarness` lets
  usage notifications from the subagent threads a turn spawns through its correlation filter. The retained
  codex-cli 0.154.0 run moves from 4,481 to 312,718 tokens (fresh input 276k, cache read 2.47M, output 36.6k).
  The persisted schema is unchanged; `effective_tokens` follows the corrected buckets, Claude's
  `estimated_cost_usd` stays the provider's reported figure, and Codex's stays null because no price table exists.
  Codex `cacheWriteInputTokens` is now carried into `cache_write_tokens` instead of being pinned to zero.
  The `dartclaw_core` LOC ceiling moves 31254 → 31356 for the added accounting (arch_check log, ADR-033).

---

## [0.26.1] - 2026-09-13

### Changed

- **The workflow finalizer hands Codex the envelope schema** – the schema now travels as `outputSchema` on
  `codex app-server`'s `turn/start`, so the provider constrains the reply to the execution envelope instead of the
  prompt alone asking for it. The host still reads and validates the reply text, and Codex still declares no typed
  structured output. The same gate serves logical agents, so an agent's `output_schema` on Codex is now a strict
  provider-side constraint. The loader already closes every object level of an `output_schema`, so the case left to
  watch is a declared property missing from `required`: OpenAI strict mode requires a complete `required` list, so
  such a schema is expected to fail the turn where it previously ran under host-side validation only.

### Fixed

- **The workflow finalizer re-ask now names the parse defect** – a reply that is not the declared JSON envelope is
  re-asked with the parser's message, its character offset, an excerpt of the reply there, and the count of unclosed
  `{`/`[` when that is the fault. The previous re-ask said only that the envelope was missing, so a Codex model rereading
  its own reply in the same thread repeated the identical unclosed brace. Such a failure now records
  `unparsable_envelope` with the parser's reason instead of `missing_envelope`, which keeps naming an empty reply.

---

## [0.26.0] - 2026-09-13

### Added

- **SQLite and PostgreSQL storage** – SQLite remains the default; PostgreSQL adds an opt-in deployment database with
  explicit schema compatibility gates and language-aware memory, conversation and knowledge-graph search. The same
  owner-scoped storage contracts cover both backends. Conversation search projects chat-facing session messages from
  their existing NDJSON source and follows deletion, archive and resume operations.

- **Verified native packaging** – both existing binaries include the selected native embedding libraries alongside
  SQLite. Release builds verify cached archive sizes and SHA-256 hashes before native compilation, support explicit
  online acquisition, and use one complete library set per target. The model is acquired separately.

- **Retrieval evaluation tools** – a sealed English/Swedish corpus evaluates keyword, vector and hybrid retrieval for
  both searchable corpora and database backends. The harness records quality, timing, isolation and input hashes;
  external fixtures declare their evidence scope explicitly, since a file path and checksum do not establish
  independence. Separate native probes record actual process exit and failure behavior.

- **Search inspection and source provenance** – authenticated `search inspect` exposes bounded memory and conversation ranking evidence. Turn traces retain up to 50 exact returned memory locators per successful search call.

- **Hybrid retrieval activation** – `search.backend: hybrid` shares one configured embedding provider across memory and conversation indexes. `search download-model` acquires the verified local model; `rebuild-index` reuses retained vectors and reports separate unembedded counts. FTS remains the default.

- **Derived vector storage** – SQLite and PostgreSQL retain separate memory and conversation embeddings with owner-scoped ranking, atomic updates and explicit compatibility checks. PostgreSQL hybrid activation requires administrator-provisioned pgvector.

- **Native and explicit HTTP embedding providers** – `dartclaw_search` can lazily load the checksum-verified default
  EmbeddingGemma model in process, call an explicitly configured OpenAI-compatible endpoint with raw inputs, and
  explicitly acquire the frozen default model through verified failure-atomic publication. Provider fingerprints exclude
  paths and credentials, HTTP failures expose no request or response secrets, and native initialization and shutdown are
  bounded.

- **Hybrid search contract boundary** – `dartclaw_kernel` now owns validated vector, embedding and content-free
  diagnostic contracts with stable document/chunk identities. The new T1 `dartclaw_search` package has kernel as its only workspace dependency and uses
  `crypto` for SHA-256 hashing and pinned `llamadart` for local embeddings; concrete storage and canonical corpus mapping remain in core.

- **PostgreSQL operator guide** – configuration, TLS posture, least-privilege provisioning, storage tiers, backups,
  backend switching, and decommissioning are documented in [PostgreSQL](docs/guide/postgresql.md).

- **PostgreSQL serving interlock** – one serving process owns each database. Lost ownership blocks storage until
  reacquisition and revalidation; startup preserves orphan-turn evidence until the active-store gate succeeds.
  Backend switches transfer no data and report inactive stores through a read-only, best-effort probe.

- **Published workflow JSON Schema** – `schemas/workflow.schema.json` describes the strict workflow authoring surface,
  including aliases, shorthand forms and per-step-type fields. It is generated from the parser and validator's shared
  rule source, and the fitness harness rejects drift.

- **PostgreSQL connection security posture** – an opt-in PostgreSQL URL resolves from one environment-substituted
  `database.url` or named generic credential, stays masked on configuration surfaces, and is redacted from text.
  Non-loopback connections with no `sslmode` use `verify-full`, explicit cleartext is refused, and connection lifecycle
  audits carry only safe server identity and the credential reference. Startup warns when the runtime role is a
  superuser and points operators to the two-role least-privilege model.

### Changed

- **Agent-independent hybrid retrieval** – full-text and vector candidates are combined with weighted RRF and
  returned after current-source verification. The interim generative answer judge and `search.relevance_model`
  setting are removed. Search requires only its embedding provider and database, not agent credentials or worker
  capacity. Fresh lexical fallback, explicit tool-policy enforcement and execution-capacity cleanup are retained.
  Runtime/search LOC ceilings ratchet down to 68,666/1,994 after removal (measured 67,166/1,496).
- **Retrieval evaluation contract** – protocol 3 measures useful passage relevance separately from answer
  sufficiency and reports semantic no-match errors as diagnostics. Positive ranking tolerances, zero owner/corpus
  leakage and exact current-source exclusion remain enforced. Original fixtures and failed reports stay historical;
  exposed regression fixtures do not establish unseen acceptance.

- **Reported session cost** – missing provider cost is no longer treated as zero. Session cost is unavailable when
  any turn lacks reported cost, including older records without cost-presence evidence; reported zero remains zero.

- **QMD deprecated** – the opt-in QMD backend still works in 0.26. Built-in hybrid search replaces it; removal is scheduled for the following milestone.

- **Vector storage LOC ceilings** – core measures 31,260 Dart lines and shared testing helpers measure 3,764; their ceilings match those measurements without added headroom.

- **Persisted lexical chunk identities** – memory and conversation rows now store a zero-based `chunk_index`, so
  repeated equal chunks retain their canonical position independently of backend row IDs or text.
- **Search LOC ceiling rebaseline for fusion and synchronization** – `dartclaw_search/lib` measures 1,456 Dart lines
  after adding embedding providers, authenticated fusion and vector reconciliation. The
  ceiling is 1,456 with no added headroom.
- **Outbound MCP plain-HTTP loopback exemption narrowed** – the shared literal rule now accepts only `localhost`,
  `127.0.0.1`, and `::1`; other `127.0.0.0/8` addresses such as `127.0.0.2` require HTTPS when TLS is required.

- Rename the authoritative SQLite store to `dartclaw.db`. Existing `tasks.db` stores are adopted automatically after a WAL checkpoint; startup refuses when both names exist and prints keep/remove guidance.

### Fixed

- Native embedding startup uses the provider's initialization deadline for the backend worker, avoiding an earlier
  dependency timeout during slow Metal shader preparation.

- Fix Windows native embedding backend discovery and release-smoke archive validation.

- Release builds initialize native artifact paths in a supported workflow context. PostgreSQL CI provisions pgvector
  before exercising hybrid rebuilds.
- Search inspection reports unavailable diagnostics instead of a zero when the unembedded count cannot be computed.
  The SDK diagnostic count is nullable; successful inspection responses still contain an integer.
- PostgreSQL startup closes the task pool before releasing serving ownership. Transaction statement cleanup and
  runtime storage teardown preserve the primary operation result or failure when cleanup also fails.
- Native platform evidence validation rejects missing or incorrectly typed archive, model, metric and process facts.
- Shared endpoint validation reduces search to 1,490 lines; its LOC ceiling ratchets down to 1,986.

---

## [0.25.2] - 2026-09-08

### Added

- **Channel conversations bound to a logical agent (`agent: <name>` on an allowlist row)** – a `dm_allowlist` or
  `group_allowlist` entry may name an `agent.agents.<name>` definition: that peer's or group's messages open and
  continue a session keyed by the agent, pinned to the agent's provider, execution mode and container profile, run
  with the agent's tool policy, model and effort (the row's own `model` / `effort` still win) and prompted with the
  agent's `prompt` in place of `SOUL.md` over the task composition – `TOOLS.md`, `AGENTS.md` and the channel origin,
  without the owner's `USER.md` or memory index. A bound turn queues on `providers.<id>.pool_size` capacity rather
  than failing fast and never writes the owner's daily log. `dm_allowlist` now takes the same structured entries as
  `group_allowlist`, so a DM row's `model` / `effort` apply for the first time, and its parse warnings name
  `<channel>.dm_allowlist`. A row naming an undeclared agent refuses the config load rather than routing the peer to
  the primary agent. Web sessions and workspaces are unchanged: a bound persona reads and writes the owner's one
  workspace.
- **Model-free scheduled job (`type: shell`)** – a `scheduling.jobs` entry that runs a command instead of a model
  turn, for a credentialed data feed the agent only reads. It uses the scheduler the deployment already runs: the same
  cron and interval schedules, `enabled`, `retry.*`, failure alerting, on-demand run and Scheduling-page row as every
  other job. A one-time (`at:`) schedule is refused for this kind alone: such a job removes its own entry, and a shell
  entry is the operator's to write and remove. `command` is an argument vector with an absolute executable (no shell, no quoting, no `stdin`); each `env`
  value names a `credentials.<name>` api-key entry whose value reaches only the child process and neither
  `dartclaw.yaml` nor the logged result; stdout replaces `<data_dir>/feeds/<output>` atomically, with owner-only
  permissions on POSIX and inherited directory ACLs on Windows.
  A non-zero exit, a `timeout_seconds` overrun (default 300), stdout over 16 MiB or not valid UTF-8, an unwritable
  output, an output pipe another process still holds open two seconds after exit, and an exit-0 run that wrote
  nothing all fail the fire and leave the previous feed file intact. The kind is
  file-only: the jobs API, the Scheduling page and `schedule_upsert` all refuse a write touching one, so it exists
  only by editing `dartclaw.yaml`. A containerized agent lane does not see the host data directory and therefore
  cannot read `feeds/`. See [Scheduling § Shell jobs](docs/guide/scheduling.md#shell-jobs).

- **Operator approval for tool-written jobs (`scheduling.mutation.approval`)** – under `operator`, a `schedule_upsert`
  call from a model turn is validated as before but parked instead of written: the job body, the requester (the MCP
  caller's identity, or the tool name) and a timestamp go to `<data_dir>/pending-schedule-changes.json`, and the tool
  answers `pending: true` with a `changeId` instead of `loaded`. The Scheduling page lists every parked change and
  settles it behind the admin gate: Approve commits through the same write path an unparked write takes and loads
  the job at once, Reject discards it. Approval re-checks only a one-time instant that has since passed and a job id
  that has since become a built-in. The jobs API and the Scheduling page keep committing directly; the default `none`
  changes nothing. Recommended over `agent.disallowed_tools: [schedule_upsert]` for a lane reading untrusted channel
  content – see [Scheduling § Operator approval for tool writes](docs/guide/scheduling.md#operator-approval-for-tool-writes).

### Changed

- **Core LOC ceiling rebaseline for the full-text index seam** – `dartclaw_core/lib` measures 27,943 Dart lines
  after replacing `MemoryService` with the `DatabaseBackend`-based SQLite index, memory projection and exact
  reconciler validation. The ceiling is set to the measured value with no headroom.
- **Core LOC ceiling rebaseline for SQLite schema compatibility** – `dartclaw_core/lib` measures 27,812 Dart lines
  after adding the required-object manifests, transactional schema gate and derived-index rebuild/refusal path while
  retiring the temporal-KG and memory-index additive repairs. The ceiling is set to the measured value with no
  headroom; the later PostgreSQL backend owns its separate rebaseline.
- **Built-in workflows no longer pass `--council` to `andthen:review`.** AndThen 1.0 retired the flag, so the
  `integrated-review-council` and `plan-review-council` steps in `spec-and-implement` and `plan-and-implement` are
  gone; each pipeline's gap review feeds the aggregator alone. A multi-perspective pass is the optional
  `andthen-some:council` skill, which a custom workflow may add as a second aggregate source (the maintainer inline
  variants do); the built-ins never require the satellite.

- **Probe environment ownership (breaking, SDK)** – `buildProviderProbeEnvironment`, `SkillProbeEnvironmentBuilder`,
  and `AuthProbeEnvironmentBuilder` return `ProviderProbeEnvironment` with an environment map and `dispose()`.
  CLI skill and auth probes release temporary provider homes in `finally`.
- **Runtime LOC ceiling raised for the channel agent binding** – `dartclaw_runtime/lib` measures 65,871 Dart lines
  after the bound dispatch, the SOUL stand-in, the load-time refusal, the row-preserving allowlist writes and the
  worker-lane reservation landed; the ceiling is re-cut to `_maxCeilingFor(measured)`, 67,371, and the necessity is
  recorded in `dev/tools/arch_check.dart` (ADR-033).
- **Runtime LOC ceiling raised for the scheduling approval gate** – `dartclaw_runtime/lib` measures 65,676 Dart lines
  after the pending-change store, the seam's park/approve/reject and the Scheduling page's pending section; the
  reviewed ceiling is 65,700. The proportional band and the automatic downward slack ratchet are unchanged.
- **`providers.<id>.pool_size` defaults to `2`** (was `1`). A scheduled or task turn that spawns a logical agent
  holds one worker lease and its child needs a second; with one lease the child failed on every fire, and the built-in
  `search` agent means every deployment has a logical agent. Two is a ceiling, not a target – workers still spawn
  lazily. `pool_size: 1` remains an explicit choice.

### Fixed

- Workflow progress stays inside the workflow page and is removed when navigating to another page.

- **Standalone workflows no longer initialize personal memory.** Headless startup skips memory preflight, indexing,
  search and self-improvement, and workflow harnesses receive no DartClaw memory callbacks or retrieval hints.
  Invalid personal-memory data cannot block standalone workflow execution, and unrelated queued tasks stay queued.
  Connected runtime memory is unchanged.
  **SDK:** `DartclawRuntime.searchDb` is now nullable and absent in headless mode.

- **Claude write grants on Windows** – native drive roots use Claude's POSIX permission-pattern syntax, while
  unsupported UNC roots add no wildcard grant.
- **Codex parent-turn correlation** – background subagent answers and turn completions no longer replace or
  prematurely finish the parent response. The harness filters response notifications by the active thread and turn
  before accumulating text or settling the result. Live workflow tests now reject failed or cancelled child tasks
  even when the enclosing run reaches `completed`.
- Task controls remain active after live refreshes. Cancelling a running task uses the page's HTMX action instead of
  a native form submission that fails the origin check.
- **Taskless workflow step progress** – the workflow detail page, run API, SSE snapshot, and sidebar now read bash,
  aggregate, and approval status from persisted workflow context data through one shared projection. Taskless steps no
  longer remain `Pending` after completion, failure, or cancellation, and successful runs report the correct
  completed-step count.
- **Workflow finalization** – finalizer prompts carry a skeleton of the root envelope (both `outputs` and
  `step_outcome`) plus the complete persisted JSON schema, and explicitly require the envelope at the response root,
  using the provider's structured-output tool when supplied. The finalizer turn ceiling rises from 2 to 4: Claude Code
  submits the envelope as a `StructuredOutput` tool call and each schema rejection costs a turn, so one slip exhausted
  the old ceiling with `error_max_turns` before the host's re-ask could run.
- **Thread-binding persistence at shutdown** – lifecycle cleanup is serialized and drained before shutdown
  completes; `ThreadBindingLifecycleManager.dispose()` now returns a future that callers must await. Bound-message
  routing also awaits its activity-timestamp write.
- Claude workflow steps no longer lose subagents left running in the background when the work turn ends. Claude
  Code 2.1.x runs `Agent` in the background by default and ends the turn's `result` while they run; the finalizer
  turn then restarted the process for its `--json-schema`, killing them, and the envelope reported the step's
  reviewers or implementers as stopped. The harness now holds a turn open while the CLI's
  `background_tasks_changed` inventory lists a task other than a background shell and completes it on the
  notification turn the CLI runs once they report, bounded by the step's turn timeout; the held results' token
  usage is charged to the turn. A backgrounded shell command is not waited for. The CLI has no flag, setting or
  environment variable that makes `Agent` foreground by default (checked against 2.1.263), so skill prompts need
  no `run_in_background: false` workaround. Live proof: `workflow-live/run.sh --canary background-subagent`.
- Claude workflow steps honor `inherit_user_settings` even when they declare tools, restoring user-scope plugins
  under the default setting. Explicit empty workflow tool lists deny ordinary tool calls; omitted lists retain
  the inherited harness surface, and native denies and DartClaw guards remain in force.
- Projectless inline tasks resolve relative `format: path` claims against their persisted execution workspace.
  Worktrees retain precedence, and path traversal and symlink escapes remain rejected.
- Codex skill and auth probes honor explicit `use_system_codex_home: false` without a stored subscription,
  matching worker isolation instead of preflighting against ambient user plugins.
- Dedicated Codex subscription homes mirror capabilities from the operator's custom `CODEX_HOME`, falling back to
  `~/.codex`. Authentication remains separate; payload links are skipped, copy/prune destinations stay within
  the dedicated home, and a source/destination collision cannot mirror onto itself.
- Bound channel conversations retain their agent identity and execution policy through pause replay, Google Chat
  feedback, and Signal alternate sender IDs. Invalid `agent` values fail config loading, and the generated schema
  accepts structured allowlist rows.
- Shell-job diagnostics redact injected credentials before reaching failure logs or alerts. File-only enforcement
  preserves duplicate shell rows, and feed paths reject Windows-style traversal.
- Schedule approvals serialize settlement and keep failed persistence consistent with config. The approval panel
  exposes task instructions and execution overrides, including the schedule on mobile. Pending requests are bounded
  to 100 entries or 1 MiB of serialized data; existing over-limit queues remain available for settlement.

- **Allowlist writes keep structured rows** – adding or removing an entry through the config API or the settings
  page, and confirming a DM pairing, wrote back a plain id list and silently dropped every structured
  `group_allowlist` row. Writes now edit the stored rows by id, and the API and page still answer ids.
- **A bound group has no `main` twin** – the startup and config-change pre-creation of group sessions carries the
  row's `agent`, so the titled session is the one the group's messages land in; the config-change path now parses
  rows through the one allowlist parser instead of extracting ids by hand.
- **A `scheduling.jobs` entry written with an inline collection no longer breaks the next job write** – `ConfigWriter`
  handed `YamlEditor` the `YamlMap`/`YamlList` nodes it had read back, and the editor re-emitted any that were
  flow-style (`task: {title: T, description: D}`, `command: ["a", "b"]`) at column 0, failing every later create,
  update or delete through the API, the tool or the Scheduling page with `Failed to produce valid YAML`. The one write
  seam now hands the editor plain collections, so such an entry is rewritten in block style and the file stays valid.
- **`agent.disallowed_tools` and `agent.max_turns` reach the Claude process** – both were sent only as fields of
  the SDK `initialize` handshake, which the protocol has never carried, so Claude offered the withheld tools and
  ignored the turn cap on every lane; the guard skipped the primary lane too because it evaluates nothing without an
  agent identity. The deny list is now a `--disallowedTools` spawn flag (canonical names mapped to the native ones:
  `shell` → `Bash`, `file_edit` → `Edit` and `NotebookEdit`, …), the cap is `--max-turns`, and the guard's global
  layer binds the main agent as well. A workflow finalizer's `maxTurns: 2` is therefore enforced for the first time.
- **A logical agent's `output_schema` is handed to a provider that can enforce it** – the schema was checked only
  after the turn, on the assistant text, so a conforming object inside a ```` ```json ```` fence was rejected as
  `parse` and the result discarded. The logical-agent turn now carries the schema when the leased harness supports
  structured output (Claude, `--json-schema`) and the host validates the returned payload as before; the workflow
  step runner uses the same single gate (`outputSchemaWhenSupported`). A provider without structured output (Codex)
  still has to answer with one bare JSON value.
- **A session's continuity can be reset while other sessions are busy** – the coordinator refused whenever *any*
  worker was busy, so a logical agent spawned from a scheduled or task turn and then discarded always logged
  `Cannot reset session continuity while a relevant runner is busy`, and an announce's continuity reset failed
  while another job ran. The refusal now applies only when the session being reset is itself active or acquiring;
  otherwise the runner clears its own state for that session and asks the harness, which answers for its process:
  Claude's returns untouched for a session it is not serving, Codex's drops that session's thread while another
  session's turn runs.
- **A Claude turn's stored message is the final assistant message, not the working notes** – Claude's terminal
  `result` line carries the last assistant message, and the adapter dropped it, so the stored message, the daily-log
  record and every `delivery: announce` text was the concatenation of all text blocks the model wrote between tool
  calls. The Claude harness now reports that final text, as Codex already did, on every lane; the live stream to the
  web UI is unchanged, so a reloaded page shows the final message where the stream showed the interleaved blocks.

### Security

- **Claude's native `WebFetch` and `WebSearch` are withheld when DartClaw serves the guarded MCP `web_fetch` and
  `web_search`** – the suppression relied on the same dead handshake field, so the native tools (no SSRF policy, no
  ContentGuard) were reachable on every Claude host turn and inside containers. They now go through the spawn flag.

## [0.25.1] - 2026-09-05

### Added

- **`dartclaw-workflow`** ships beside `dartclaw` for standalone workflow hosts and CI. Its flat commands are
  `run`, `list`, `show`, `validate`, `status`, `cancel`, `pause`, `resume`, `retry`, and `cleanup-skills`, plus
  workflow-only `init`, `rebuild-index`, and `help`. `--standalone` is accepted and ignored; `--force` and
  `--no-skill-bootstrap` work without it. The binary excludes the server, channel ingress, web UI and API client;
  it has no `serve`, nested `workflow`, `workflow runs`, or server-status command (`status` reports workflows).
  Install with `brew install DartClaw/dartclaw/dartclaw-workflow`, `scoop install dartclaw/dartclaw-workflow`,
  or the separate platform tarball/Windows ZIP.
  macOS arm64, Dart 3.13.2, source `5f6a80577e65f90c9683668a52842c638dc5bba1`: full executable 30,767,120 bytes,
  workflow executable 21,098,096 bytes (31.43% smaller); bundles including SQLite 32,472,720 and 22,803,696 bytes.
  This retires the stale 2026-06 size figure. The build test finds all 16 excluded library markers in the full
  executable and none in the workflow executable.

- `dartclaw doctor` re-runs setup, credential-storage, server, container and Windows checks. `--fix` creates only
  missing workspace, sessions and logs directories; any failing row exits `1`, otherwise `0`. `--json` emits
  `{version, config_path, server, checks: [{id, status, summary, detail?, remediation?, fixable, fixed?}], summary: {pass, warn, fail, skip}}`.

- **Release-pinned config schema** at `https://raw.githubusercontent.com/DartClaw/dartclaw/v<VERSION>/schemas/dartclaw.schema.json`,
  declared in the artifact's `$id`. `dartclaw init` adds a YAML language server modeline to new configs;
  `dartclaw config schema` prints the same schema offline, and `--out <path>` writes it to a file.

- **`sessions.reset_hour: -1` turns the daily reset off** – the key now accepts `-1` beside `0`–`23`, and no daily
  timer is armed for it, so main, channel and cron sessions keep their history until an idle timeout or maintenance
  archives them. A reload in either direction takes effect without a restart. The generated description now says the
  reset archives the session and restarts it under the same key, rather than reading as housekeeping.

- **One-time scheduled jobs are writable through the seam** – `schedule_upsert`, `POST`/`PUT /api/scheduling/jobs` and
  the Scheduling page's job form accept `at` (an ISO-8601 instant in the future) as the alternative to `schedule`, and
  write `schedule: {type: once, at: <the instant>}`. Exactly one of the two is accepted. The job fires once and then
  removes itself — unloaded and its `scheduling.jobs` entry deleted — whatever that fire's outcome, and an entry whose
  instant passed while the server was down is reported missed in the log and removed at the next composition.

### Changed

- **A human-facing turn names the channel it arrived on** – primary-scope system prompts carry a host-rendered
  `## Channel` section beside `## User Context` with the channel, whether the conversation is direct or a group, and
  the sender's display name (else the sender identifier, JSON-encoded so it cannot forge a section). Task and
  restricted prompts are unchanged. Breaking for SDK embedders: `TurnDispatcher` now takes `channelType` and
  `groupJid`, and `TurnManager.reserveTurn`/`startTurn` take an optional `origin` record.

- **`dartclaw status` probes the server** – reports `running` with server version, uptime and live `Harness:` state, `not running` for connection refusal, or `unreachable` with the failure message. It names the probed URL and preserves local evidence and report exit code `0`.
- **Connected-command failures use stderr and distinct exit codes** (breaking, CLI) – `3` for unreachable transport, `4` for HTTP 401/403, `5` for other 4xx, `6` for 5xx, and `1` for other failures. Scripts reading errors from stdout or branching only on `1` must adapt; workflow outcome code `2` is unchanged.
- **Destructive CLI commands share confirmation** (breaking, CLI) – `sessions delete`, `jobs delete` and `projects remove` require `--yes`/`-y` or terminal confirmation on stderr. A non-terminal invocation without the flag refuses with exit `1` and sends no request; `projects remove` previously proceeded in that case.

- **A job written through the scheduling seam runs without a restart** – `ScheduleMutationService` now loads what it
  wrote into the running `ScheduleService` before answering, so the `schedule_upsert` tool, the jobs API and the
  Scheduling page all report a job the scheduler actually holds. Config-declared jobs are composed by one function
  boot wiring and the live applier share, and are diffed by id against the loaded set: added jobs are armed, changed
  ones re-armed with their pause state kept, removed ones unloaded without re-arming an in-flight fire. Built-in jobs
  are never touched, and an id one of them owns is refused `409 CONFLICT`. No `restart.pending` marker is recorded for
  `scheduling.jobs`, and the restart banner, form badge, `Restart to run` row badge and footer sentence are gone from
  the Scheduling page. A hand edit of `dartclaw.yaml` still reports `scheduling` as restart-tier — that is unchanged.
- **`pendingRestart` is gone from the scheduling job and task responses** (breaking, API) – `POST`/`PUT`/`DELETE
  /api/scheduling/jobs` and `/api/scheduling/tasks` no longer return the key, and `schedule_upsert` answers `loaded`
  in place of `pending_restart` and its restart note. `PATCH /api/config` keeps `pendingRestart` for its own
  restart-tier fields. Every schedule refusal from `schedule_upsert` now reports `invalid_schedule` with the offending
  `field`, replacing `invalid_cron`.
- **Dead SDK surface removed and one duplicated key list retired** (breaking, SDK) – `SafeProcess.gitStart` had no
  caller and is gone (`runGit` is the one git seam); `ConfigNotifier.nonReloadableKeys` is private, and the
  server-change detection reads the same map. `ConfigNotifier.register` now refuses a watch key whose first segment
  names no declared config section (`ArgumentError` naming the key); such a watcher used to be admitted and never fired.
- **The reload summary names restart-required sections** – a config edit that touches only restart-tier sections is
  logged as `restart required for: <sections>` instead of "no reloadable changes detected".
- **`rebuild-index --json` drops the `unchanged` field** (breaking, CLI JSON) – it was a constant `false`, never a
  measurement; the rebuild always republishes, so consumers should stop reading the key.
- **The merge-resolve step's outcome is a schema-enforced contract** – `merge_resolve.outcome` is declared as an enum
  over `resolved`, `failed` and `cancelled` on the structured envelope, and an attempt whose skill reports no outcome or an
  unknown one is recorded as a contract failure naming the key, then re-attempted within the existing attempt budget,
  instead of being written down as `failed` by default. `merge_resolve.error_message` is declared string-or-null the
  same way, and the conflicted-files list on the attempt record comes from git rather than from the skill's own claim.
- **An unhardened primary lane is reported at startup when a channel carries untrusted content into it** – with
  container isolation active, `agent.execution` unset or `host`, and `agent.disallowed_tools` empty, the primary
  agent runs on the host with every tool and nothing said so. `dartclaw serve` now logs one WARNING naming
  `agent.execution: container`, `agent.disallowed_tools` and `docs/guide/security.md`
  § *Hardening the primary agent for untrusted channels*. It fires only when a channel resolves `enabled: true`, so
  web-only deployments stay quiet, and only while container isolation is available — the existing
  "Container isolation disabled" warning already owns the other posture.

### Fixed

- **Thread binding is keyed by a thread on every path that writes one** – `/bind` in a WhatsApp or Signal group used
  to store a binding under the group JID, report success, and route nothing: the inbound router only ever resolves
  `metadata['threadName']`, which only Google Chat sends. `/bind` and `/unbind` now answer
  `Cannot bind — this message is not in a thread.` there, `task_bind` and `POST /api/tasks/<id>/bindings` accept only
  `googlechat` as the channel, and bindings persisted under a group JID are dropped (with a warning) the next time
  the store loads. `task_unbind` also reports its removal count only after the deletion is on disk.

- **Containers leaked by an abnormal exit are reclaimed at the next start** – every created container carries a
  `dartclaw.data-dir` label for its data dir. `dartclaw serve` reclaims labelled containers at boot and again after
  releasing leases at graceful shutdown, logging each reclaim as a warning. Older containers without the label
  are untouched: list them once with `docker ps -a --filter name=dartclaw-<hash>-` and remove verified owned names
  with `docker rm -f <container-name>`. Two servers must not share a data dir.

- **An announced scheduled result is recorded where the owner read it** – `delivery: announce` sent its text to every
  DM channel session's peer but wrote nothing back, so the next turn in that DM had no record of it and the model
  denied having sent it. Each session the announce reached now holds the result as an assistant message
  (`jobId`/`origin: announce` metadata) and has its provider continuity reset, so that session's next turn starts cold
  and replays the transcript; a session busy with a turn keeps the record and replays it at its next natural cold
  start. A target whose send failed records nothing. One redacted daily-log record is written per fire that reached at
  least one target — cron turns otherwise stay out of the daily log.

- **CLI failure and deletion targets remain exact** – workflow stream-error guidance preserves the API failure class for exit codes; `jobs delete` encodes names as one URL segment, including literal percent escapes and slashes.

- **`jobs delete` no longer requests a restart** – successful deletion prints `Deleted job <name>.`.

- **A symlinked `dartclaw.yaml` survives a config write** – `ConfigWriter` renamed its temp file onto the config path,
  which replaced a symlink with a regular file and silently detached the instance from the file the operator versions.
  It now resolves the link and writes through to the target; the `.bak` copy stays beside the link.
- **A tolerated `guards.*` key names its replacement at startup** – `guards.input_sanitizer` logged the generic
  `Unknown guards config key` line, so nothing told the operator what replaced it. The guards parser now emits the
  tolerated row's advisory (`Ignoring guards.input_sanitizer: …`) instead.

- **A byte-identical memory-corpus replacement no longer commits** – `MemoryCorpusService.changeSelected` bumped
  `Collection-Revision` before comparing the replacement with what was stored, and `MEMORY.md` renders that revision
  into its own bytes, so the no-op guard could never fire. The nightly `memory-pruner` job, which always hands the
  authority a rebuilt corpus, therefore committed one empty revision bump per night (visible as an empty vault commit
  with `workspace.git_sync`). The authority now compares the replacement at the current revision and bumps only when
  the content differs; a prune that archives and dedupes nothing leaves the revision and the derived index alone.
- **A refused `memory_apply` change set is visible in the server log** – the apply result reached only the calling
  model, so a scheduled `memory-curation` run whose every proposal was refused logged as a clean `completed` fire.
  `MemoryApplyService` now logs one line per result carrying a `failure` block, from any caller: refused and
  failed-commit sets and a committed set whose derived-index reconciliation degraded log at WARNING, a stale
  expected revision at INFO. The line names the outcome, the caller's source locator, the failure kind and stage,
  the bounded reason, and the operation count. A clean commit and an exact no-op log nothing.
- **The macOS LaunchAgent pins its working directory** – the generated plist carried no `WorkingDirectory`, so
  launchd started `dartclaw serve` at `/`. DartClaw treats cwd as its local project root, and git plus the spawned
  harness walked the whole filesystem on every start, which surfaced the macOS privacy prompts for `~/Downloads` and
  removable volumes. The plist now sets `WorkingDirectory` to the instance directory, matching the systemd unit.
  Re-run `dartclaw service install` to regenerate an existing definition.
- **Non-ASCII request bodies are sent as UTF-8** – the shared one-shot HTTP helper wrote bodies through
  `HttpClientRequest.write`, which encodes latin1 when the content type names no charset and throws above U+00FF, so a
  Tavily search query or a classified page containing text outside Latin-1 failed before it was sent. Bodies are now
  written as UTF-8 bytes; the Anthropic classifier, PR creation, webhook delivery and the project probes share that
  path instead of each carrying its own request loop.
- **Restarting a failed task is a fresh attempt** – starting a task out of `failed` was a bare status transition, so the
  task kept the previous run's retry counter, its `lastError` and `errorSummary`, and the failure kind the
  automatic-retry dedup compares against. A task that had retried before failing permanently therefore compared its
  first *new* failure against the previous run's kind and could stop retrying on that attempt, and the task detail
  surface narrated the previous run's terminal failure while the restart was running. A manual start, from the task
  page or `POST /api/tasks/<id>/start`, now resets the retry count to zero and clears all three markers. Automatic
  retries are unchanged.
- **Built-in workflow skills invoke again on current Claude Code** – the shipped `dartclaw-discover-andthen-plan`,
  `dartclaw-discover-andthen-spec` and `dartclaw-merge-resolve` skills declared `user-invocable: false`, which Claude Code
  now enforces by refusing the `/skill` line the harness sends for every skill step ("Ask Claude to use the skill for
  you"), so discover and merge-resolve steps answered without a single tool call. They now declare
  `disable-model-invocation: true`: the host's slash invocation works, and the skills stay out of the interactive menu
  and out of Claude's auto-invocation.

### Security

- **The Bash-env credential strip covers the subscription token** – the Claude `PreToolUse` hook removed only
  `ANTHROPIC_API_KEY` from a model-supplied Bash `env` map, so `CLAUDE_CODE_OAUTH_TOKEN`, the credential a
  subscription-auth host deployment actually carries, passed through. Both names are now removed in one pass and the
  log line names what was stripped. This covers a model-supplied `env` map only; it does not change what a child
  process inherits from the spawn environment.

- **Google Chat slash commands now run behind the shared inbound gate** – `/new`, `/reset`, `/status`, `/stop`,
  `/pause` and `/resume` were dispatched before `ChannelInboundGate.evaluate` on both slash-command shapes
  (`MESSAGE + message.slashCommand` and `APP_COMMAND + appCommandMetadata`), so an unpaired DM sender, a sender
  `dm_access` denied, or anyone in a space outside `group_access`/`group_allowlist` could archive a session, create a
  task, or read the status card. Both shapes now evaluate the same gate through one decision switch before the
  command reaches the executor; a refused sender gets `{}` and, in pairing mode, a pairing code instead. Mention
  gating is the single exempt outcome — a registered slash command names the app explicitly, so `require_mention:
  true` no longer has to be spelled with an `@mention` for a command to run, matching prior behaviour. `/status`
  keeps the 0.25.0 treatment on the message path: it is still answered by the slash-command handler ahead of the
  reserved-command exemption predicate, and is still rate-limited and pause-queued when it arrives as plain text.
  `/stop`, `/pause` and `/resume` keep their existing `governance.admins` check; `/new`, `/reset` and `/status` gain
  none, because each acts only within the session the sender's own messages already reach.

- **Google Chat Space Events traffic now runs behind the shared inbound gate** – the Pub/Sub path
  (`GoogleChatSpaceEventsWiring`) handed every delivered message to `ChannelManager` with no access check at all, and
  `WorkspaceEventsManager` subscribes to every space the bot is a member of rather than to `group_allowlist`. With
  `space_events.enabled`, any message in any such space became a model turn regardless of `group_access`,
  `group_allowlist` or `dm_access`. The path now evaluates `ChannelInboundGate` with the mention stage switched off –
  delivering un-mentioned traffic is the feature's purpose – and drops refused messages before the display-name
  lookup, the typing indicator and dispatch; a refused message is acked, not nacked, since a redelivery would only
  be refused again. `CloudEventAdapter` now resolves the space kind through the same `resolveSpaceType` seam the
  webhook path uses, passing `fallback: 'SPACE'` explicitly, so the current-API `DIRECT_MESSAGE` spelling is
  classified as a DM on both paths; previously the adapter re-derived it and carried the raw spelling into
  metadata. `GoogleChatSpaceEventsWiring` now requires its `channel`, the source of the access configuration.

## [0.25.0] - 2026-09-01

### Added

- **Google Chat/runtime LOC ceilings rebalanced for channel ownership** – absorbing the existing Space Events and OAuth
  implementation and relocating the WhatsApp JID helper leave Google Chat at 6,009 Dart lines and runtime at 63,203.
  The reviewed ceilings are 6,409 and 63,603 respectively, exactly 400 lines above each measured package. This is a
  package-boundary move, not duplicated growth; the proportional band and automatic downward slack ratchet are unchanged.
- **Runtime LOC ceiling rebaselined after C2 web migration** – the server-rendered task, workflow, guard-editor, and
  channel-detail surfaces measured 64,206 runtime Dart lines before cleanup and 63,825 after 381 behavior-preserving
  lines were removed. The prior 63,167 ceiling was infeasible without count-gaming or risky API expansion, so the
  reviewed ceiling is 64,225: exactly the existing 400-line proportional band above the accepted tree. The band and
  automatic downward slack ratchet are unchanged.

- **Task and workflow creation dialogs are server-rendered (Web UI)** – the Tasks page now opens one modal with
  independent New Task and Run Workflow forms. Task creation posts form data to `/tasks/create`; workflow launch keeps
  the existing `/api/workflows/run-form` contract. The JSON task API is unchanged, and both task entry points now share
  `TaskCreationService` for validation and persistence. The former client-side form construction and submission code is
  removed.
- **The container bridge remains a standing zero-dependency package** – `dartclaw_bridge` was deliberately not absorbed
  into core: keeping its graph structurally hook-free preserves `dart compile exe` cross-compilation for Linux x64 and
  arm64, and a fitness gate now rejects any production dependency before a build hook can enter that graph.
- **Structured output and provider sessions now cross the guarded turn layer (breaking, SDK)** – `TurnContext`,
  `TurnRunner.reserveTurn`, `TurnManager.reserveTurn`, and `TurnManager.startTurn` carry the harness contract's optional
  output schema and provider-session inputs. Completed `TurnOutcome`s expose provider-enforced `structuredOutput`, while
  completed, cancelled, and provider-error outcomes expose the provider-reported `providerSessionId`; a guard-blocked
  outcome exposes neither. Harness capability refusals retain their named provider and capability through runner
  settlement, while unrelated exceptions keep the generic turn-failure message. **Migration:** implementations of
  `TurnRunner` or `TurnManager` must add the three optional named parameters, and outcome consumers may read the two new
  nullable fields directly.
- **Google Chat owns its signed webhook ingress (breaking, SDK)** – `GoogleChatWebhookHandler` and its concrete verifier move from `dartclaw_runtime` to `dartclaw_google_chat`; the verifier is renamed `GoogleChatJwtVerifier`, while `SlashCommandHandler` remains runtime-owned behind the channel's `SlashCommandExecutor` interface. `dartclaw_runtime` no longer depends on `dart_jsonwebtoken` or `pointycastle`. The core-owned `FakeGoogleJwtVerifier` remains one shared test authority in `dartclaw_testing` now that both channel and server suites consume it through dev-only dependencies. **Migration:** import the handler and concrete verifier from `package:dartclaw_google_chat/dartclaw_google_chat.dart` and rename concrete `GoogleJwtVerifier` references to `GoogleChatJwtVerifier`.
- **Storage is absorbed into core (breaking, SDK)** – SQLite repositories, FTS5/QMD search, memory pruning, and their tests move from the retired `dartclaw_storage` package into `dartclaw_core`. Import these APIs from `package:dartclaw_core/dartclaw_core.dart`; consumers no longer declare `dartclaw_storage`. On the combined tree, core's LOC warning/hard ceilings rebaseline with zero headroom at `25785`/`25785`, and the workspace package ceiling ratchets to `12`. Because `dart compile exe` does not run sqlite3's native-asset build hook, a core-rooted runtime artifact built that way is unsupported; the zero-dependency bridge package remains the cross-compiled boundary, with S89 owning its contract. Workflow-run persistence remains owned by `dartclaw_workflow`. `WorkflowStepExecutionRepository` is now a kernel port so the core-owned step adapter can share aggregate hydration without a core-to-workflow dependency.
- **Cross-process provider-session resume on the harness turn contract (breaking, SDK)** – `AgentHarness.turn()` replaces the unused `resume` boolean with `providerSessionId` and `requestProviderSessionResume`, `supportsProviderSessionResume` declares availability, and `TurnResult.providerSessionId` reports only an id that a later process can use. Claude enables persistence only for requested resumable sessions and resumes with `--resume`; ordinary turns keep `--no-session-persistence`. Codex uses `thread/resume` only with durable system or dedicated homes and fails without falling back when a rollout is missing. ACP refuses both inputs with a typed capability error. **Migration:** implementations using `implements AgentHarness` must declare `supportsProviderSessionResume` and adopt the two new `turn()` parameters; remove the old `resume` parameter.
- **`dartclaw_kernel` package formation (breaking, SDK)** – the former `dartclaw_models`, `dartclaw_config`, and `dartclaw_security` packages now form one publishable-shaped bottom-tier package for shared data, typed configuration, guards, and deterministic utilities. Consumers import the kernel directly; `dartclaw_core` and other runtime barrels no longer launder kernel symbols. The exact dependency graph keeps the kernel free of upward workspace edges and keeps `dartclaw_runtime` free of ACP while `dartclaw_cli` composes `dartclaw_acp`. The workspace package-count ceiling ratchets from 15 to the verified actual 13.
- **Structured output on the harness turn contract, per provider and refused by name (breaking, SDK)** – `AgentHarness.turn()` takes an opaque `outputSchema` JSON map and `TurnResult` carries the provider-enforced payload on `structuredOutput`, so a caller gets a validated envelope without a second extraction turn and without parsing assistant prose. Capability is declared per provider by `supportsStructuredOutput`, which defaults to **false** on the contract: `ClaudeCodeHarness` returns `true` and puts the schema on the `--json-schema` spawn flag, reading the payload off the terminal `result` event's `structured_output` (the flag is process-level, so a changed schema joins the existing desired-state comparison and costs one restart, and an unchanged one costs none; dropping the schema is equally a change and restarts too, and every restart re-injects the bounded conversation-history replay, so alternating schema-bearing and schema-free turns pays for both); `CodexHarness` and `AcpHarness` return `false`. Codex's `turn/start` does accept an `outputSchema` param, but its app server returns the final assistant message as plain `text` with no field distinguishing a schema-validated payload from ordinary prose — recovering it would mean parsing that text, which is a heuristic, not enforcement evidence — and ACP's `session/prompt` has no schema field at all. A schema handed to either is **refused before any provider work happens**: `AgentHarness.requireStructuredOutputSupport(...)`, called at the entry of every `turn()`, throws the new `UnsupportedHarnessCapabilityException` naming the provider and the capability, because an accepted-but-unenforced schema is indistinguishable from an enforced one at the call site. Claude's structured-output retry exhaustion (`error_max_structured_output_retries`) now ends the turn as an error rather than a successful turn with a null payload. Turns that carry no schema are unchanged on all three harnesses. **Migration:** implementations of `AgentHarness` that use `implements` must declare `supportsStructuredOutput`; `extends` adopters inherit the fail-closed default. Extends [ADR-031](dev/adrs/031-native-first-structured-outputs.md) to the long-lived harness.
- **`dartclaw_acp` package (breaking, SDK)** – ACP runtime, stdio JSON-RPC transport, reverse-call mediation, target validation, config DTOs/parser and harness registration move out of `dartclaw_core` and `dartclaw_config` into one owner. `dartclaw_cli` composes `AcpHarnessRegistrar` through the server's generic registrar seam, while `dartclaw_runtime` retains no ACP dependency or typed branch. The workspace package ceiling moves from 14 to 15 for this extraction only; moving 1,995 production lines out of core ratchets its LOC warning/hard ceilings down from 22,500/22,700 to 20,450/20,650.

- **Published config JSON Schema (`schemas/dartclaw.schema.json`)** – the config field registry is now emitted as a JSON Schema (draft 2020-12) and committed, so a `dartclaw.yaml` gets unknown keys, wrong types, out-of-range numbers and invalid enum values flagged in the editor instead of at boot. Attach it by path — in VS Code, `"yaml.schemas": {"./schemas/dartclaw.schema.json": ["dartclaw.yaml", "**/dartclaw.yaml"]}`, or with a `# yaml-language-server: $schema=…/schemas/dartclaw.schema.json` line at the top of the file. Every shipped example and testing-profile config validates clean against it, including the polymorphic authoring shapes (`typing_indicator: true`, a bare cron `schedule:` string or its mapping form, `window: 5m`). Describing a field grants no write access: read-only fields such as `guards.enabled` and `credentials.*` validate in the file — where they have always been settable — while the config API keeps refusing them, and the reload tier is carried as description text rather than as a schema keyword. The artifact is generated only: regenerate it with `dart run packages/dartclaw_kernel/tool/generate_config_schema.dart`, and `dev/tools/fitness/run_all.sh` fails the build when it has drifted from the registry.

- **Generated operator config reference** – `docs/guide/configuration.md` now projects all 279 accepted schema leaves from the committed JSON Schema, including previously omitted `dev_mode`, `alerts.*`, `security.*`, `usage.*`, `onboarding.*` and `context.*` fields. A curated 56-key core table provides the common starting points without replacing the exhaustive reference. Renderer self-tests, a bidirectional guide-drift check and a production-consumer fitness gate keep the published keys aligned with both the schema and live behavior; regenerate after a schema or core-list change with `dart run dev/tools/render_config_reference.dart`.

- **Task management is an agent tool surface, not a chat grammar** – `task_create`, `task_list`, `review_list`, `task_review`, `task_bind` and `task_unbind` are registered on the guarded MCP dispatch seam, each with a strict closed schema, a guard verdict and one audit entry per dispatch. `review_list` returns the tasks awaiting review **oldest first with full IDs**, so an ordinal reference in the conversation ("accept the second one") resolves inside the model against that listing rather than through a scripted disambiguation dialog, and `task_review` acts on the full ID only — no prefix matching anywhere. No tool widens host authority: none accepts a security or container profile, a mount, a placement, a provider, a model, a token budget or a caller-supplied principal, and `task_create`'s creator is host-assigned. `task_bind` requires an explicit `channel_type` and `thread_id` because a tool call carries no channel context; binding the thread a message arrived in remains the `/bind` reserved command. A `push_back` reports the observed transition and never claims the feedback was delivered. The six also gain `CanonicalTool` entries and servable-map entries, so a containerized primary agent reaches these six exactly as it reaches them on the host; scoped agent, task and workflow-step lanes stay deny-by-default, and `mcp_call` alone still grants none of them. Amends [ADR-016](dev/adrs/016-multi-provider-harness-architecture.md) (canonical taxonomy).

- **Orchestration and content are agent tool surfaces too** – `workflow_run`, `workflow_list`, `schedule_upsert`, `schedule_list`, `attach_media` and `wiki_write` are registered on the same guarded MCP dispatch seam, each with a strict closed schema, a guard verdict and one audit entry per dispatch. None takes a session, channel or caller argument, so the agent starts a workflow or writes a schedule identically from a chat turn and from a scheduled job. Each is a thin adapter over the service that already owns the capability, and adds no second authority: `workflow_run` consumes `WorkflowService.start`'s own required-variable validation, defaults and `PROJECT` fallback; `schedule_upsert` and the six scheduling HTTP handlers now share one `ScheduleMutationService` that owns cron validation, the fresh read of `scheduling.jobs`, the write and the restart marker, so the two surfaces cannot disagree about a cron expression; `wiki_write` goes through `WikiPageStore.writePage`, inheriting slug containment, frontmatter, the sources union and the shrink floor unchanged. `schedule_upsert`'s result states plainly that a written job does not run until the server restarts — `ScheduleService` takes its job list at construction — and `schedule_list` answers what the running server actually loaded rather than what config says. `attach_media` is the one genuinely new host rule: a **symlink-resolved** workspace containment check on both the candidate and the workspace root, so a traversal path, an absolute path outside the workspace, and a link stored inside it that points out are each refused with nothing delivered; the recipient is resolved host-side from the owner's active DM sessions and is not an argument, and an unreachable owner and a failed send are reported as different refusals. Every refusal a tool itself makes is a tool-level error (a JSON-RPC success carrying `isError: true`); JSON-RPC error codes stay with the dispatch seam's authorization and schema layers. All six carry a `CanonicalTool` mapping, so a containerized lane reaches exactly what the host lane of the same kind reaches: your chat turns run as the deployment and get all six on either lane, while a task or workflow turn gets only what its own tool policy names and one with no policy gets none. Withholding them from the container lane would have made the new container-by-default posture a capability regression.

- **`DartclawRuntime` – one composition root, in `dartclaw_runtime` (breaking, SDK)** – `DartclawRuntime.build(config, {…})` (`packages/dartclaw_runtime/lib/src/runtime/`) is now the single entry point that assembles a running DartClaw runtime: storage, security and guards, harness and provider execution, the execution coordinator, tasks, channels, scheduling, the workflow registry/service and the `DartclawServer`, plus the `shutdown()` that tears them all down. A caller that is not `dartclaw serve` boots one without copying application code. `headless: true` composes the same guarded execution, task and workflow stacks while constructing none of the inbound or scheduled surfaces — no `DartclawServer`, channel manager, heartbeat, schedule service or token service — and `runtime.server` is non-null exactly when `headless` is false. A headless build therefore mints and persists no gateway token and advertises no server-hosted MCP endpoint to its harnesses, so their native web tools are not suppressed on the grounds that bridged MCP replaces them. **Migration:** `ServiceWiring` and `WiringResult` are gone; call `DartclawRuntime.build(config, …)` with the same named arguments and read the same fields off the returned runtime, whose `server` is now nullable.

- **`HarnessRegistrar` – composer-supplied harness provider registrations** – `DartclawRuntime.build` accepts `harnessRegistrars: List<HarnessRegistrar>`, so a provider family `dartclaw_runtime` does not name can be contributed by whoever composes the runtime without the server package depending on the package that implements it. A registrar's `declare(config)` runs before execution placement is resolved and `activate(config, factory)` before worker provider entries are computed; harness registration itself goes through core's `HarnessFactory.registerFirstClaim`, and `HarnessRegistration` carries only the four things the factory cannot express (owned provider entries, a declared container profile, a credential overlay, startup warnings). A registrar reaches the runtime only as a constructor argument — no discovery, no global registry. The default is `const []`, which composes byte-for-byte what a build with no registrar composed before: the placement resolver's declared-profile lookup owns nothing, the provider execution inventory receives an empty owned set, spawns take the first-party credential arm, and the effective worker provider entries are `config.providers` alone.

- **A knowledge-inbox merge contract (breaking, SDK)** – a follow-up source on a topic the wiki already covers now updates the stored page's body instead of stacking another `## Supplement from …` section. When the extraction turn names a slug that already holds a page, the host detects that collision deterministically and runs a second, page-scoped **merge turn** – toolless, read-only, single-turn, on its own cron session – that is shown the stored page body and the new synthesis (both JSON-encoded as data) and returns `merge` (`integrated` / `unchanged` / `new`), `integrated_from`, `removed_content` and the merged body. The host keeps every enforcement decision: an unrecognised `merge`, an `integrated_from` naming another page, or an `integrated` with no body quarantines the source with that reason, and slug containment, frontmatter emission, the provenance floor, the `sources` union and the atomic write are unchanged. A new **byte-floor guard** refuses an `integrated` body under `WikiPageStore.mergeShrinkFloor` (0.8) of the stored body while `removed_content` is empty, throwing `WikiPageMergeRefused`; the floor is a compile-time constant reachable by no config key or constructor parameter. Nothing durable is written until the merge is settled, so a refused collision leaves no memory observation and no KG fact either. Supplement-append survives only as the merge-`new` fallback. New exports: `WikiMergeMode`, `WikiPageMerge`, `WikiPageMergeRefused`. **Migration:** `WikiPageStore.writePage` now takes `merge:` and throws `ArgumentError` on a collision without one; `WikiPageOutcome.refreshed` is replaced by `unchanged` and joined by `integrated`. Amends [ADR-029](dev/adrs/029-temporal-knowledge-graph-durable-knowledge-loop.md) (ingestion and lint points).
- **The config field registry now describes the whole surface an operator can write, in prose** – `ConfigMeta` covered 182 fields while whole sections the loader honours were invisible to `dartclaw config get/set`, the config API and the settings UI. It now also registers the supported `container.*` fields, `providers`, `credentials`, `projects`, `agent.agents`, `agent.history.*`, `agent.disallowed_tools`, `harness.acp.agents`, `sessions.model`/`effort`/`channels`, `scheduling.jobs`, `search.providers`, `workflow.cleanup.*`, `dev_mode`, the guard switches and rule extensions under `guards.*`, the channel-package keys (`channels.whatsapp.gowa_*`, `channels.signal.phone_number` and the shared per-channel keys), and the previously boot-YAML-only `alerts.targets` / `alerts.routes`. Every field carries a required non-empty `description`, emitted on `GET /api/config`'s `_meta.fields` beside the existing `mutable`, `type`, `min`, `max`, `allowedValues` and `nullable` keys, which are unchanged. Object-valued fields declare the shape of one entry (`ObjectEntry` / `ValueEntry` / `OpaqueEntry` plus `EntryFieldMeta`), so a consumer can render or validate `mcp_servers`, `github.triggers`, `projects` or `alerts.routes` without hard-coding those paths. Registration describes a key without granting permission to write it: guard enforcement and its rule extensions (`guards.enabled`, `guards.fail_open`, `guards.command.*`, `guards.file.extra_rules`, `guards.network.*` — the guard-editor endpoints keep sole ownership of those writes), credential material (`credentials`, `search.providers`), placement (`container.enabled`, `tasks.execution`) and host-filesystem reach (`projects.allowApiLocalPath`, `projects.localPathAllowlist`) all register `readonly`, so none of them became settable through the API. `andthen`, `delegation`, `tasks.max_concurrent`, `memory_max_bytes`, `guard_audit.max_entries` and `workflow.execution_mode` are recorded in `ConfigMeta.toleratedLegacyKeys` — accepted at load with their existing advisory, never fields. That set has since grown into the accept-set the load sweep consults; its full membership is *Deprecated Keys* in `docs/guide/configuration.md`.
- **`dartclaw service --system`** – every `service` subcommand (`install`, `uninstall`, `status`, `start`, `stop`) now accepts `--system` to manage a boot-started, root-installed service: a LaunchDaemon in `/Library/LaunchDaemons` bootstrapped into the `system` domain on macOS, or a unit in `/etc/systemd/system` wanted by `multi-user.target` with `ProtectSystem=strict`, `ProtectHome=read-only`, `ReadWritePaths=<instance dir>` and `PrivateTmp=true` on Linux. The daemon runs as a named human operator, not as root: the run-as user comes from `SUDO_USER` or `install --service-user <name>`, and install refuses — rather than defaulting to root — when neither resolves or when the named account does not exist on the host. `--service-user` without `--system` is a usage error rather than a silently ignored flag. System scope requires effective uid 0: `install`, `uninstall`, `start` and `stop` refuse before any filesystem write, naming the missing privilege and the `sudo` re-run, and `status` reports `unknown` with the same hint. It also requires an explicit `--instance-dir` or `--config` that resolves to a real config, because `sudo` replaces `HOME` with root's and the default would otherwise name root's instance rather than the operator's. The Linux system unit raises `Restart` to `always`, matching macOS `KeepAlive` and the root daemon it replaces. The two scopes are independent — acting on one leaves the other's unit for the same instance directory untouched — and neither writes a secret into a generated unit file.
- **`workspace.git_sync.interval_minutes`** – workspace git sync now has its own schedule instead of riding the heartbeat cycle. Defaults to `30`, which is the cadence a default install had before, so an existing config needs no change. Restart-required: a scheduled job's interval is fixed when the job is registered.
- **`ServerCoreDeps.resultTrimmer`** – sets the `ResultTrimmer` the MCP `tools/call` dispatch applies. `dartclaw serve` passes the instance registered with `ConfigNotifier`, so `context.max_result_bytes` stays hot-reloadable; an SDK host that leaves it unset gets a fixed 50KB cap.
- **`dartclaw_client` – the HTTP and SSE client is a package (SDK)** – `packages/dartclaw_client/` holds `DartclawApiClient`, the `ApiTransport`/`ApiRequest`/`ApiResponse` seam, `DartclawApiException` and the SSE frame decoder, moved unchanged out of `apps/dartclaw_cli/lib/src/dartclaw_api_client.dart`. It declares **no dependencies at all** — no `dartclaw_*` package, nothing from pub — so a consumer holding a base URI and a bearer token can drive a running server's API and event streams without the runtime, a config file, or a DartClaw data directory. The wire contract is byte-identical: same routes, headers, query encoding, bearer scheme, SSE frame parsing, reconnect policy, and `code`/`statusCode`/`details` error envelope. The `DartclawConfig`- and `TokenService`-derived construction did **not** move — `resolveServerUri` and the former `DartclawApiClient.fromConfig` are now `resolveServerUri` and `apiClientFromConfig` in `apps/dartclaw_cli/lib/src/commands/connected_command_support.dart`, because reading `$dataDir/gateway_token` is a host capability the client tier deliberately lacks. Every connected CLI command family behaves exactly as before.
- **Context-engine mode: named MCP clients read the knowledge surface without the gateway token** – `gateway.mcp_clients` configures named clients, each with its own bearer token, that reach `POST /mcp` and exactly five read tools: `context_research`, `memory_search`, `memory_read`, `kg_query`, `kg_timeline`. Every other registered tool answers a client with the same JSON-RPC code and message an unregistered name gets, so a client cannot enumerate what it may not call — this includes the web-search tools, which are read-classified yet reach third parties on the owner's credentials and are deliberately outside the profile; `web_fetch` is write-classified and excluded either way. `/mcp` now authenticates its own callers rather than sitting behind the gateway auth middleware, carrying the same failed-auth throttle across: the gateway token still reaches the unscoped handler with every tool and the steward audit principal, and a client token reaches a scoped handler audited as `mcp-client:<name>` on both verdicts. A client token grants `/mcp` and nothing else — it mints no session cookie, does not satisfy the `?token=` bootstrap, and the REST API and web UI reject it exactly as they reject an invalid token. Client tokens are `${VAR}` references only; a literal token, an unresolved reference, a duplicate name, two clients sharing a token, a token equal to `gateway.token`, or any client under `auth_mode: none` refuses to start with a message naming the client. A client reads the owner's view: `kg_facts.owner` is a write-authority marker, not a read ACL, so enabling the mode shares the whole knowledge surface with every configured client. Revocation takes effect at restart, and no per-client rate limit or token budget exists — the deployment-wide `governance.budget.daily_tokens` is the only cap on what a client can spend, and `context_research` spends it by running a real model turn. The multi-sender governance knobs (`governance.rate_limits.per_sender.*`, `governance.queue_strategy`, `governance.crowd_coding.*`) are neither reused nor removed here: they gate inbound channel messages keyed by channel peer and all have live consumers. This is not a session-level or per-task restriction — MCP dispatch is not a runner turn — so the bound on a client is the profile plus the base guard chain. See `docs/guide/context-engine.md`.
- **Emergency stop is reachable without a chat channel** – `dartclaw stop` and `POST /api/emergency-stop` run the same sequence a channel `/stop` runs: every active turn cancelled, every running and queued task cancelled, one `EmergencyStopEvent` emitted with the caller recorded. Both require operator/admin access; an unauthenticated request is refused with `403` and cancels nothing. The recorded caller is derived from how the request authenticated, never from anything it claims.
- **A committed testing profile proves the container path end to end** – `dev/testing/profiles/container/` builds the image, boots `serve` with isolation on, drives a real turn, and asserts that the execution's container exists, that it holds no provider credential, and that a task tool was served to it over the MCP bridge. It reports a stated skip, not a failure, when no container runtime answers. The unreferenced `dev/testing/docker/run.sh` is retired into it. It is a profile, not a `dart test` target, and joins no run CI executes unconditionally.

### Changed

- **Guard editing and channel access are server-rendered end to end (Web UI)** – guard rules ship in the first Settings response, and guard mutations, channel modes, mention gating, allowlists and pairing actions now submit to page-owned Trellis/HTMX fragments. The former guard-editor and channel-detail JSON-to-HTML controller layers are retired; the pattern tester remains client behavior. Every registered `guards.*` and `channels.*` field is reachable from its owning surface, while the existing guard, allowlist and pairing JSON API contracts are unchanged.

- **Task and workflow actions now use server-rendered page routes (Web UI)** – task start, cancel and review controls
  submit to page-owned HTMX routes backed by the same action service as `/api/tasks*`; task status and workflow
  definition filters are declared in markup; and workflow SSE updates replace only affected server-rendered step cards,
  whose status presentation now has one Dart authority. The `/api/tasks*` and `/api/workflows*` contracts are unchanged.

- **The memory prune action is server-rendered end to end (Web UI)** – Prune Now uses the shared confirmation dialog and one HTMX POST whose response immediately refreshes the overview and prune history and reports its counts in a toast. The memory controller no longer owns prune request, response or refresh state; it retains file tabs, keyboard navigation, the remembered Raw/Rendered preference and lazy Markdown preview. `POST /api/memory/prune` keeps its path, method, status codes and JSON body unchanged.

- **The scheduling page is server-rendered end to end (Web UI)** – job and scheduled-task forms, mutations and table refreshes now use page-owned Trellis/HTMX fragments. The scheduling controller retains only the cron preview and inline delete confirmation, and scheduled tasks written after startup appear immediately with a `Restart to run` marker until the scheduler loads them. The `/api/scheduling/*` paths, methods, status codes and error codes are unchanged.

- **Workflow provider turns use one guarded harness stack (breaking, SDK)** – the duplicate one-shot provider stack (`WorkflowCliRunner`, its CLI providers and process supervisor) and its dedicated test surface are removed; workflow steps use the guarded harness path. The provider-compatibility startup warning for a missing workflow one-shot implementation is gone with that launch surface. `providers.claude.approval` now reaches every Claude harness lane: `never` selects native `bypassPermissions` and opts host spawns out of subprocess env scrubbing, while DartClaw's guard chain still evaluates every tool call. The restricted container profile continues to refuse that bypass. Codex schema-bearing workflow steps continue to fail at the harness capability gate because app-server offers no typed validated readback; they do not degrade to prose parsing.

- **`/status` is no longer exempt from rate limiting and pause queuing on the channel path (behaviour change)** – on WhatsApp, Signal and the Google Chat Workspace-Events/Pub-Sub path, a `/status` message from a non-admin sender was treated as a reserved command: it bypassed per-sender rate limiting and was delivered during a pause, and was then routed as an ordinary model turn. It is now subject to both. This closes an unthrottled model-turn path any sender could reach by typing one word, which is the case the turn-exemption set exists to prevent. The two remaining exemptions are the admin sender and the reserved-command set. Google Chat deployments using the **registered** `/status` slash command are unaffected: that path answers before the exemption predicate is reached.

- **The projects page is server-rendered end to end (Web UI)** – adding, editing, fetching and removing a project are now ordinary form and button submissions to `/projects`' own routes, answered with re-rendered Trellis fragments. The browser assembles no request body and builds no HTML: `dc_projects_controller.js` drops from 224 lines to the `<dialog>` lifecycle alone, the edit dialog arrives from the server already filled in instead of being copied out of eight `data-project-*` attributes, and a refused change comes back on the control the operator typed into with their entry intact. A refusal with no field to land on (Remove, Fetch) reports as a toast. Both tiers now decide through one `ProjectMutationService`, so `/api/projects*` and the page refuse the same things with the same codes. `/api/projects*` keeps every path, method, status code and error code; the one behaviour change is ordering — a malformed or oversized `PATCH` body is now refused before the `_local`, not-found and config-defined checks, so those cases answer `400`/`413` where they answered `404`/`403`. The empty-projects state moves to the shared empty-state fragment, so it renders the standard `❯_` glyph rather than the claw mark.
- **A dashboard page owns its mutating routes by declaring them (Web UI)** – `DashboardPage.declaredRoutes` lets a page name extra `(method, path)` routes; `web_routes.dart` registers them in the same loop, through the same handler and the same HTML error wrapping as the page `GET`, and `PageRegistry.register` validates them against the reserved patterns and every other page's claims at startup. Adding a mutating route to a page no longer means editing `web_routes.dart`.

- **The runtime package is `dartclaw_runtime` (breaking, SDK)** – `dartclaw_server` is renamed throughout: the
  directory, the pubspec name, the barrel (`package:dartclaw_runtime/dartclaw_runtime.dart`), the release version file
  and every gate key. Only the package identifier changed — `DartclawServer` is still the HTTP server class, and no
  other Dart symbol was renamed. **Migration:** rewrite `package:dartclaw_server/dartclaw_server.dart` imports and the
  `dartclaw_server:` pubspec dependency to `dartclaw_runtime`.
- **`HarnessRegistrar` moves down to `dartclaw_core` (breaking, SDK)** – the generic harness-registration contract
  (`HarnessRegistrar`, `HarnessRegistration`) is owned by `dartclaw_core` instead of the runtime, so an adapter can
  implement it without depending on the runtime tier. `dartclaw_acp` drops its runtime dependency entirely.
  **Migration:** import both types from `package:dartclaw_core/dartclaw_core.dart`.
- **One declared tier order governs package dependency direction** – `dev/package_tiers.txt` states the order once and
  `dev/fitness/test/dependency_direction_test.dart` derives every allowed edge from it: an import or re-export may only
  point at a strictly lower tier, and same-tier edges are forbidden. The two hand-maintained tables that enforced the
  same rule — `arch_check.dart`'s `_expectedWorkspaceDependencies` and the per-edge
  `allowlist/dependency_direction.txt` — are deleted, with no exception mechanism replacing them. The gate also
  reconciles each member's declared pubspec dependencies against its actual imports in both directions and fails on a
  workspace member with no tier, so a dead edge cannot survive a move, an undeclared import cannot ride in on the
  resolver, and a new package cannot go ungoverned.
  `dartclaw_testing` sits on the top tier beside `dartclaw_fitness`, above everything that ships: a `dependencies:`
  entry or a `lib/` import naming the shared test doubles from any shipping package is now an upward edge and fails,
  while the `dev_dependencies:` entry all nine of its consumers use is not an edge and stays legal.
- **Size ceilings are per package and only move down** – every workspace member with a `lib/` carries one recorded LOC
  ceiling in `arch_check.dart`. Growth past it fails, and so does slack of more than the ceiling's **band**
  (`min(400, ceiling ~/ 4)`), so a package that shrinks must lower its ceiling in the same change rather than banking
  the space. The band is proportional under the repo-wide constant and capped by it above, because a flat constant is
  inert in the shrink direction for any package smaller than itself: the 45-line client-tier umbrella could have shrunk
  to zero under a flat 400 and still passed. Every ceiling is re-baselined at the milestone close against the one
  measurement command recorded in `dev/state/LOC-BASELINE-0.25.md`. The `dartclaw_core` and `dartclaw_workflow`
  warn/ceiling band pairs are retired into that model, and the 2026-07-05 "ceilings get headroom" decision is
  superseded.
- **The named constructs of the two defect classes this milestone deleted now fail CI on the PR that reintroduces
  them** – `dev/tools/fitness/check_no_prose_parsing.sh` scans every member's production `lib/`, apps included, for
  the retired prose-parsing, repair-ladder and sentinel constructs: the deleted workflow-output recovery and
  review-count derivation symbols, the `@advisor` mention and review chat grammars, and the literal `'null'` path
  sentinel in the two workflow files that carried it. It is a **named-construct** gate, not a general "is this a prose
  parser?" heuristic — that question needs an exemption list larger than the defect, because code-fence and prefix
  handling is legitimate in the chunking and Markdown paths. So it ships no allowlist at all: every pattern was
  measured at zero before it was added, and a pattern that already matches is a finding against the deletion that did
  not land, never an exemption. Alongside it, `no_second_implementation_test.dart` fails when one public production
  type name is declared in two workspace members; a `typedef X = other.X;` re-alias is a re-export and is skipped by
  the scan rather than exempted. Its allowlist carries six entries against the ten cross-package duplicates the
  milestone began with, and only **two of the six are legitimate** — a port and its adapter sharing the port's name.
  The other four record collisions the milestone did not resolve (`HarnessConfig`, `ReservedCommandHandler`,
  `ValidationError`, `WindowsProcessTreeTerminator`), each naming the rename that would close it; the file is a
  ratchet pinned at its actual size, so it cannot grow while they sit there.
- **A stale allowlist entry fails the gate that owns it** – each fitness gate that consults its allowlist by key
  records which keys it looked up and fails on an entry it never reached: a path that moved or was deleted, a `path:line` whose position
  shifted, an edge that no longer exists. Previously such an entry stopped guarding silently while still granting its
  exception. Twenty-seven entries that had stopped matching anything were removed. The three gates that consult no key
  at all — the bridge and `dartclaw_testing` dependency shapes and the package-cycle scan — assert their allowlist is
  empty instead, since nothing an entry there could waive is ever read.
- **The CLI's shipped command surface is testable** – command registration moves from `bin/dartclaw.dart` into
  `buildDartclawRunner`, so `runner_test.dart` pins the registered family set as an exact set; `main` is dispatch only.
  The application also drops three declared dependencies it does not import.
- **One workflow run renderer drives both lanes (CLI, internal)** – the event → step-progress rendering existed twice: an `EventBus` subscription set for `--standalone` runs and a separate SSE `type` switch for connected ones, so every observability fix had to land twice or silently landed on one lane only. Both now drive one renderer, with the connected lane feeding it through a decoder over the server's frames. Output is unchanged on both lanes: a standalone run prints the same lines and emits the same renderer-authored `--json` frames and settle digest, a connected run prints the same lines and still echoes the server's frames verbatim, and the workflow SSE wire is untouched.
- **`webRoutes` no longer builds a settings surface of its own (Web UI, internal)** – its `configWriter` and `configNotifier` parameters were never passed by any caller, so the surface they fed was always null and the `POST /settings` fallback behind it was unreachable. Both parameters are gone and the route resolves the surface solely from the registered `SettingsPage`, which is how every working path already reached it. No behaviour change; one construction path instead of two.
- **Workflow outputs now have one structured channel (breaking, workflow behaviour)** – declared outputs, including `*_source` keys, come only from the validated execution envelope. DartClaw no longer recovers values from inline `<workflow-context>` blocks, fenced or bare JSON in assistant prose, tool-output lines, or arbitrary Markdown artifacts. Inline `<step-outcome>` parsing remains only for steps that explicitly set `emitsOwnOutcome`; other steps take `step_outcome` from the envelope. Runs persisted before the 0.25 envelope marker must be re-run under 0.25. Retry dedup compares the typed failure value: host-classified failures repeat by kind, while model-declared failures also retain their verbatim reason.

- **The three web-UI form posts read their bodies through the same capped reader (Web UI)** – `POST /login` and `POST /pairing/code` were the last request-body reads in `packages/dartclaw_runtime/lib/` still using an unbounded `readAsString()`; `POST /login` is unauthenticated, so an oversized body was buffered in full before any token was validated. Both now read through `api_helpers.dart`'s `readRequestBody` with an 8 KB cap, joining `POST /settings`, and answer `413 REQUEST_TOO_LARGE` above it. Because the shared reader returns the API's JSON error envelope, a refusal on these HTML form endpoints answers JSON rather than a rendered page; the accepted path is unchanged.

- **Every JSON API route reads its body through one capped reader (API)** – `api_helpers.dart` now declares the only raw body read and the only JSON-object decode helper under `lib/src/api/`; `config_api_routes`, `config_routes`, `google_chat_subscription_routes` and `session_routes_support` each retired a private copy onto it, so a route written by copying its neighbour cannot inherit an unbounded read. (The inbound webhook handlers in the same directory keep their own signature-verified path through `readBounded`, which is capped too.) Two entry points read the whole body unbounded until now and gain the cap every sibling route already had: the ephemeral toggles (`POST /api/settings/heartbeat/toggle`, `POST /api/settings/git-sync/toggle`, `POST /api/scheduling/jobs/<name>/toggle`) and the Google Chat subscription mutations (`POST`/`DELETE /api/google-chat/subscriptions`). Both now answer `413 REQUEST_TOO_LARGE` above 256 KB, refusing at the cap instead of buffering the rest, and a body that is not decodable as UTF-8 answers `400 INVALID_INPUT "request body must be valid UTF-8"` where the unbounded read used to throw out of the handler as a `500`. The shared reader decodes UTF-8 unconditionally, as every other JSON route already did, so a request declaring a different `charset` on these two surfaces is no longer decoded in that encoding – it is answered with the same `400`. They are unchanged on every other path – each route keeps its own content-type handling, empty-body meaning and error messages (the toggles still decode an empty form body to an empty map; the config PATCH and the subscription mutations still answer `400 "Request body must be valid JSON"`). The heartbeat and git-sync runtime side-effects now have one owner, `RuntimeToggleApplier`, shared by the toggle routes and the `PATCH /api/config` change stream, so both surfaces produce the same scheduler and `RuntimeConfig` state; the toggles stay ephemeral and write neither the config file nor `restart.pending`. `POST /api/workflows/run` and `POST /api/workflows/run-form` likewise share one definition resolution, `PROJECT` injection and required-variable validation while keeping their separate encodings and response envelopes – the form route still answers a swappable HTTP 200 fragment, never a 4xx.

- **`dartclaw workflow --standalone` runs on the one composition root (breaking, SDK)** – the zero-server lane had its own service graph (`CliWorkflowWiring`, ~1,170 lines reconstructing most of the composition root, with its own two-phase lifecycle, dispose ordering, turn adapter and auth preflight), so every execution-layer fix had to land twice or silently landed on one lane only. It is deleted. `workflow run/resume/retry/pause/cancel --standalone` now stage the shared root: `DartclawRuntime.stageHeadless(config, …)` assembles storage, projects and the workflow registry and stops, the command resolves its definition and gates the providers that definition references, then `completeForExecution(providers)` provisions capacity for those providers alone — or `completeForLifecycle()` for `cancel`/`pause`, which composes nothing that could dispatch a step. Flags, printed messages, event stream and exit codes are unchanged, connected-by-default still aborts against a reachable server unless `--force` ([ADR-030](dev/adrs/030-connected-by-default-workflow-execution.md)), and the standalone git safety semantics are preserved. Three things converge onto the stronger arm in the process: a standalone workflow turn's `BehaviorFileService` now honours `onboarding.expiry_days` like the connected one; a standalone Codex spawn reports credential health through the deployment's single writer instead of nowhere; and its provider spawns are refused by the credential-gated `ProviderExecutionInventory` the connected lane already used, so an unpresentable credential is refused before the spawn rather than at it. The two `WorkflowTurnAdapter` builders are reconciled into one, with the local-project fallback and the publish strategy as parameters. **Migration:** `CliWorkflowWiring`, `CliWorkflowPrResult` and `CliWorkflowPrCreator` are gone — stage the runtime instead, and inject `PrCreator` (`dartclaw_runtime`) where the standalone PR hook was used. `DartclawRuntime.harness` is nullable (`null` in a workflow one-shot build, which drives no primary lane), `DartclawRuntime.build`'s `logService` parameter is removed (it was never read) and its `port`, `resolvedConfigPath`, `messageRedactor` and `resolvedAssets` parameters are now optional so a headless caller need not supply `serve`-only values.

- **`AgentHarness.turn()` returns a typed `TurnResult` (breaking, SDK)** – the seam every user-facing message crosses returned `Map<String, dynamic>`, and each harness emitted its own key set: `'response'` (assistant text) was ACP-only, so a consumer reading it got a silent `null` on Claude and Codex rather than a compile error. `turn()` now returns `TurnResult` — `stopReason`, `error`, `costUsd`, `sessionTitle`, non-nullable `inputTokens`/`outputTokens`/`cacheReadTokens`/`cacheWriteTokens` defaulting to `0`, and the `isError`/`isCancelled` predicates that hold the runtime's only two load-bearing stop-reason literals. The field set is exactly the union production consumers read; the producer-only keys that had no consumer are gone (`is_error`, now derived; `duration_ms`, which the turn runner already computed from its own clock; ACP's `'response'`, whose text still reaches the caller as `DeltaEvent`s; ACP's `'metadata'`), and no untyped bag replaces them. Cost, session titling, provider error text and cancellation are unchanged on all three providers, as are `turn()`'s parameters. Token accounting is unchanged except at one call site: the context monitor previously distinguished "no usage reported" (a null map value, which left the last known context size standing) from a reported zero (which overwrote it), and the typed non-nullable field cannot. A reported zero is now treated as not reported, so a fully cache-hit Codex turn leaves the last known context size in place instead of resetting it to zero. `UsageEvent.model` is removed with it: its only producer was a `result['model']` read no harness ever satisfied, so the field was unconditionally null and never appeared in `usage.jsonl`. **Migration:** an `AgentHarness` implementation returns `TurnResult` instead of a map, and a consumer reads its fields instead of string keys; `FakeAgentHarness.completeSuccess` takes a `TurnResult` (defaulting to `const TurnResult()`). The package-private Claude wire message previously named `TurnResult` is renamed `TerminalResult`; it is not barrel-exported. New export: `TurnResult` (`dartclaw_core`).
- **Six config writes the runtime used to accept and then discard are now refused (breaking, API)** – the registry declared no upper bound for five knowledge fields whose loader clamps them, and every one of those clamps is silent: `PATCH /api/config` (and `dartclaw config set`, which reaches the same route) returned success, wrote the value to `dartclaw.yaml` and set `restart.pending` for a value the loader threw away at the restart it had just asked for. Each declaration now states the bound the loader applies and the write is refused with a `must be between X and Y` field error instead: `knowledge.inbox.interval_minutes` (1–1440), `knowledge.inbox.max_bytes` (1–52428800), `knowledge.inbox.retry_attempts` (0–10), `knowledge.inbox.processed_retention_days` (0–3650) and `knowledge.wiki_lint.interval_minutes` (1–1440). `tasks.worktree.merge_strategy` joins them from the other direction: it declares `squash`/`merge` as an enumerated type now, so `'bogus'` and `'merge '` are refused rather than accepted and silently defaulted to `squash` at load — that parse site is the one that never trimmed. **No load-path behaviour changes**: every clamp and every membership check stays exactly where it is, so a `dartclaw.yaml` carrying an out-of-range value still boots to the same value it boots to today, with the same (absent) advisory. `workflow.approvals`, `tasks.completion_action` and both `delivery_mode` fields are deliberately *not* enforced on write — their parse sites trim before comparing while the write path compares exactly, so enforcing them would refuse a trailing-whitespace value that works end to end today. The complete set of declarations a parse site also decides, with the ruling applied to each, is pinned as a disposition table in `packages/dartclaw_config/test/config_meta_test.dart` and documented in `dev/architecture/configuration-architecture.md` § 4.
- **`channels.google_chat.pubsub.poll_interval_seconds` accepts values above 60** – the registry declared `max: 60` that `PubSubConfig` never enforced (it applies only `>= 1`, warning `must be >= 1 — clamped to 1`), so the write API refused a value the loader would have honoured. The `max` is dropped, which makes the declaration honest and stops a later derivation of that parse site introducing a clamp at 60 no operator has today. `min: 1` is unchanged.
- **`gateway.auth_mode` describes its two legal values** – it was declared a bare string while the loader accepts only `token` and `none`, so `_meta.fields`, the settings UI and the published schema all presented a two-valued switch as free text. It is now an enumerated declaration over both values. Nothing changes on the write path: the field is `readonly`, and `ConfigValidator` returns the read-only refusal before it reaches any constraint check.
- **The settings form renders from the config field registry (breaking, web UI)** – `/settings` was 31 hand-written `data-field` groups against a registry that now describes 242 fields, so most of what an operator is allowed to change was invisible in the UI and every new key needed someone to remember to write markup for it. The page now projects `ConfigMeta` directly: **this is a coverage expansion, not parity**. Every registered field except the two prefixes another surface owns — `channels.*` (the channel detail pages) and `guards.*` (the guard editor) — renders as a labelled control carrying its registry `description` as hint text and its declared reload tier as a badge, and a new `FieldMeta` entry appears on the page with no template edit. The tab strip grows from 10 tabs to 13 (Knowledge, Tasks and Governance are new) and the panels are a declared section map, not markup. Values arrive **in the first HTML response** — no `GET /api/config` fetch, no skeleton flash, no window where the form looks live but saves nothing — resolved through one chain (the `ConfigSerializer` tree by `jsonKey`, else the persisted YAML value, else unset). `credentials`, `gateway.token` and `github.webhook_secret` render as a presence marker and their values reach no page byte; `readonly` fields — the placement keys, `tasks.execution`, `search.providers`, the `projects` host-reach bounds — render as non-editable facts, and a submitted key the section does not render meets the same refusal `PATCH /api/config` returns. Saving posts form-encoded to a new admin-gated `POST /settings` that shares the whole validate → write → apply pipeline with `PATCH /api/config` through the new `ConfigApplyService`, and answers with the section re-rendered — validator messages inside the offending field's `.form-error` with `aria-invalid` on its control, and the restart banner swapped out of band. `PATCH /api/config` keeps its request and response contract byte for byte. `objectList` / `objectMap` fields (`providers`, `projects`, `mcp_servers`, `agent.agents`, `alerts.routes`, `github.triggers`, …) render read-only from their declared entry shape with a YAML-authoritative note; there is no repeating-entry editor. The six-point server-rendered fragment convention this establishes is written down in `dev/guidelines/HTMX-GUIDELINES.md`.

- **Config reload tiers are declared per section, and the two log-only reload participants are gone (breaking, SDK)** – `ConfigNotifier` now carries one declared `ConfigReloadTier` for every section composed on `DartclawConfig` bar `extensions`, and compares them all. `harness`, `knowledge`, `workflow` and `mcp_servers` were never compared at all, so an edit there left no operator-visible trace; they are now detected and reported as restart-required through the new `ConfigNotifier.restartRequiredSections`, and withheld from the delta so no surface can claim they applied. `governance` and `scheduling` join them: `TurnManager.reconfigure` logged that rate limits and budgets were "updated at next turn" and `ScheduleService.reconfigure` logged that the job list needed a restart, and neither changed anything – both implementations, their registrations, and the `Reconfigurable` interface on both classes are removed. `ConfigNotifier.register` now throws `ArgumentError` for a watch key resolving to a restart-tier section, so a watcher that could never fire is refused rather than sitting dead. New exports: `ConfigReloadTier`, `ConfigNotifier.sectionTiers`, `ConfigNotifier.restartRequiredSections`. `extensions` is deliberately outside the table (no value equality); a section added without a tier now fails the new `config_section_tier_coverage` fitness gate. No `ConfigMeta` field mutability changed, and the eight services that genuinely apply their deltas are untouched.

- **Every inbound MCP `tools/call` is guard-evaluated and audited at one seam (breaking, SDK)** – guard evaluation and audit were wired per tool, on 2 of 13 registered tools, so a tool registered without that plumbing reached the host unenforced and each new tool had to re-do the same three-step dance by hand. `McpProtocolHandler` now intercepts once at its single dispatch site: after caller-policy authorization and schema validation, before invocation, evaluating the composition root's base `GuardChain` at `beforeToolCall` and writing one `AuditEntry` on **both** verdicts – carrying the tool name, the decision, the tool's read/write classification and the principal. The principal is the transport-authenticated caller's authority id, with the steward principal as the fallback when the transport carries none, and the caller's real session and agent ids now reach both the guard context and the audit entry; nothing in the request payload participates in either (the retired KG path passed the literal `system` as the session id, so session-keyed base-chain guards had never matched an MCP dispatch). The seam **fails closed**: a guard block returns a tool error (`isError: true`, never a JSON-RPC error code, so a blocked call stays distinguishable from an unavailable one), and an evaluator that throws or an audit write that fails both refuse the call without running the tool. A `scopedTo` view inherits the same chain and sink, so the least-trusted caller cannot reach an unenforced path, and it is built with the registered-name → canonical map its caller policy authorizes by, so the guard chain judges the same tool identity the policy did (`brave_search` evaluates as `web_search`; the registered name stays on `rawProviderToolName` and on the audit entry). Policy denial, an unknown tool name and a schema rejection still answer with the `-32601`/`-32602` codes they answer with today, before the seam, and are not recorded a second time. **This is new enforcement, not only a new audit trail**: a deployment that has configured `guards.network.allowed_domains` will now see an inbound MCP `web_fetch` to an out-of-allowlist domain refused, where it previously reached the network unchecked — and any base-chain guard keyed on session id starts matching MCP dispatches now that the caller's real session reaches the guard context. Coverage is the **base** chain only: `TaskToolFilterGuard` is per-runner and layered above it and MCP dispatch has no runner, so session read-only mode and per-task tool allowlists are *not* enforced here. `kg_tools` loses its per-tool guard evaluator; its fact-ownership scope check, contradiction branch and their audit entries are unchanged. Closes TD-110 and amends [ADR-009](dev/adrs/009-internal-mcp-server.md). **Migration:** `McpTool` gains a required, undefaulted `access` member (`McpToolAccess.read` / `.write`) – an implementation that omits it fails to compile rather than defaulting into the permissive half of a read/write partition; a third-party outbound MCP adapter reports `write` regardless of what the upstream server does, because the host cannot verify the claim. `KgGuardEvaluator` and the `guardEvaluator:` parameters on `KgAddTool` / `KgInvalidateTool` are removed. New exports: `McpToolAccess` (`dartclaw_core`), `mcpStewardPrincipal` (`dartclaw_runtime`); new builder field: `DartclawServerBuilder.auditLogger`.
- **`errors.md` and `learnings.md` are canonical corpus roles** – the runtime's three "what went wrong" stores now compose instead of each carrying its own mechanism. `errors.md` becomes the canonical `error` role (`CanonicalMemoryError` / `MemoryErrorDocument`), written by `SelfImprovementService.appendError` through the shared corpus authority under one collection revision, with the same CAS retry, lock and Markdown format the learning role already uses; its 50-record cap, and the never-throws contract the failure paths that call it depend on, are unchanged. Errors stay out of the searchable role set and off `memory_observe`'s `role` enum, which still offers `observation` and `learning` only. The recent-errors block injected into a primary prompt is now a bounded newest-first projection capped by the existing `memory.max_bytes` budget that states how many older records it dropped – previously the whole file was read and injected with no cap at all – and no new config key was added for it. **Migration:** a pre-canonical `errors.md` is converted to error records with migration provenance by memory preflight at the next startup, with no operator action; text preceding the first legacy header is preserved verbatim under `memory/legacy/`. `GET /api/memory/files/errors` and `/learnings` still return the raw file bytes, which are now canonical Markdown.
- **Channel config resolves through a switch, not a parser registry (breaking, SDK)** – resolving a channel's typed config depended on whether a bootstrap remembered to call an anti-tree-shaking `ensure…Registered()` before `DartclawConfig.load()`: a process-global parser map, three import side-effects and eleven call sites standing in for a `switch` over three compile-time-known channels, with "config parser not registered" as the failure mode when someone forgot (`config_api_routes.dart` primed 2 of 3 channels and got away with it only because registration was process-global). `dartclaw_runtime` — the lowest package that already depends on all three channel packages — now owns that switch as `resolveChannelConfig<T>(config, channelType)`, parsing `channels.<key>` once per `DartclawConfig` instance behind a per-instance cache, so a config that was never loaded from disk (`const DartclawConfig.defaults()`) resolves exactly as before. `ArgumentError` for `ChannelType.web` and for a mismatched type argument are unchanged, and no channel section's parsing, warning text or defaults changed — only who calls the parser. Because `load()` can no longer prime channel sections, `loadDartclawConfig(...)` is now the single production route to a `DartclawConfig`: it loads and parses all three sections so channel parse warnings still reach `config.warnings`, still print from `status`/`serve`/`cleanup`/`rebuild-index`, and still block a hot reload. `dartclaw_config` keeps one generic seam for out-of-package parsers, `DartclawConfig.parseWithLoadWarnings`, which hands over the live load-warning collector — rebuilding one from `warnings` would silently demote every advisory to blocking. **Migration:** `DartclawConfig.registerChannelConfigParser`, `DartclawConfig.getChannelConfig`, `DartclawConfig.channelConfigProvider`, the `ChannelConfigProvider` interface (`dartclaw_models`/`dartclaw_core`) and `ensureDartclawGoogleChatRegistered` / `ensureDartclawSignalRegistered` / `ensureDartclawWhatsappRegistered` are removed; call `resolveChannelConfig` (`dartclaw_runtime`) instead of `getChannelConfig`, and delete the `ensure…` calls. The top-level extension registry (`registerExtensionParser`, `ensureGitHubWebhookConfigRegistered`) is untouched — it serves out-of-tree deployers, unlike the closed three-channel set. New exports: `resolveChannelConfig`, `loadDartclawConfig` (`dartclaw_runtime`), `DartclawConfig.parseWithLoadWarnings` (`dartclaw_config`).
- **One sidecar process manager (SDK)** – `GowaManager` and `SignalCliManager` each carried their own copy of the spawn, startup-health, teardown and crash-restart machinery, kept in step only by a comment telling the next editor to change both. That machinery now lives once in `SidecarProcessManager` (`dartclaw_core`), which both extend: it owns the shared state, the Windows teardown-ownership tracking, spawn-and-attach, the startup-health poll, the startup abort, the owned-process stop and reset tails, and the exit classification that decides whether an exit earns a restart and at what backoff. Operator-visible behaviour is unchanged on both channels – identical startup, external-service adoption, crash-restart, stop and reset sequences, and byte-identical log and error text per channel – and both sidecar test suites pass unmodified. The genuine divergences are deliberately **not** averaged and stay in each manager: GOWA attaches to an already-running service instead of spawning, clears `_usingExternalService` after the owned-process null check and defers the retry to a later event-loop turn; signal-cli tears down its SSE stream before that check, bumps the lifecycle generation before taking the lock in `stop()`, and starts the retry inline. The base declares the restart-scheduling seam with no default body so neither form can be inherited by accident. The base is an extension point, not a data type: `process`, `generation`, `stopRequested`, `delay`, `healthProbe`, `log`, the `wasPaired`/`restartCount` setters and the lifecycle primitives are non-private so adopters in sibling packages can reach them, and `@protected` is the only thing marking them off-limits to downstream code. New export: `SidecarProcessManager` (`dartclaw_core`).
- **The `dartclaw serve` composition root moved out of the CLI app** – 29 wiring sources and their 42 suites relocated (`git mv`, history preserved) from `apps/dartclaw_cli/lib/src/commands/{,wiring/,workflow/}` and `apps/dartclaw_cli/test/**` into `packages/dartclaw_runtime/lib/src/runtime/` and `packages/dartclaw_runtime/test/runtime/`. `ServeCommand` is now flag/config/asset resolution, the `build` call, the listener bind, the banner, `--connect-channels`, `ReloadTriggerService`, signal handling and `runtime.shutdown()` — nothing else, and nothing under `packages/` imports anything under `apps/`. `workflow_git_support.dart` relocates here rather than in the later workflow-dev-dependency change, so that change is verify-only for this file and keeps only the `credential_preflight.dart` rebind, the `dartclaw_workflow` dev-dependency removal and the gate proving it. New `package:dartclaw_runtime/dartclaw_runtime.dart` exports, all via the `src/runtime/runtime_exports.dart` sub-barrel (the top-level barrel gains no line): `DartclawRuntime`, `HarnessRegistrar`, `HarnessRegistration`, `ExitFn`, `WriteLine`, `ServerFactory`, `formatByteSize`, `scrubAgentReportedText`, `prepareCodexSubscriptionHome`, `configuredProjectDirectory`, `configuredProjectDirectories`, `workflowRoleDefaultsFromConfig`, `ensureWorkflowProjectReady`, `bootstrapWorkflowSkills`, `buildProviderProbeEnvironment`, `buildProviderSpawnEnvironment`, `buildWorkflowSkillPreflightConfig`, `resolveProviderTarget`, `ResolvedProviderTarget`, `resolveCodexVendorExecutable`, and the sixteen `workflow_git_support` members (`WorkflowGitCleanupPlan`, `buildWorkflowCleanupPlan`, `captureAndCleanWorktreeForRetry`, `captureWorkflowBranchSha`, `cleanupWorktreeForRetry`, `commitWorkflowWorktreeChangesIfNeeded`, `ensureWorkflowLocalBranch`, `promoteWorkflowBranchLocally`, `publishWorkflowBranchLocally`, `publishWorkflowBranchWithRemotePush`, `restoreCheckoutBeforeWorkflowBranchDeletion`, `runWorkflowGitCommand`, `runWorkflowGitResolverAttemptUnderLock`, `workflowGitFailureDetail`, `workflowLocalRefExists`, `workflowPushedBranches`). `package:dartclaw_testing` additionally gains `seedCanonicalMemory`: the canonical-memory test fixture had consumers on both sides of the move, so it crossed into the shared testing package rather than being duplicated. No `dartclaw_*` dependency edge changed; `sqlite3` was promoted from a dev to a production dependency of `dartclaw_runtime`, which leaves the AOT graph unchanged because `dartclaw_cli` already carried it.

- **One provider spawn resolution for every lane (breaking, SDK)** – the four executable resolvers, four options lookups and three spawn-environment builders behind the six provider spawn lanes (interactive turn, worker, in-`serve` workflow one-shot, standalone workflow one-shot, and both probe lanes) collapse into `packages/dartclaw_runtime/lib/src/runtime/provider_resolution.dart`. `resolveProviderTarget(config, providerId)` answers one `ResolvedProviderTarget` — executable, options, executable-aware family, and the `harness.acp.agents.<id>` registration when there is one — and `buildProviderSpawnEnvironment` / `buildProviderProbeEnvironment` build every lane's environment from it, sanitize-then-overlay, with the credential overlays now private to that module so no caller can supply a pre-sanitized map. Because the ACP registration travels with the target rather than with the lane, a registration can no longer resolve its binary in one lane and a first-party credential in another. The `dartclaw_runtime` barrel exports the seam as `resolveProviderTarget`, `ResolvedProviderTarget`, `buildProviderSpawnEnvironment`, `buildProviderProbeEnvironment` and `resolveCodexVendorExecutable`; `prepareCodexSubscriptionHome` keeps its name and moves into the same module. The Codex refresh authority resolves its `codex app-server` binary through `resolveCodexVendorExecutable`, which is deliberately blind to `harness.acp.agents` — that drive carries the dedicated `CODEX_HOME`, and an ACP registration must never be pointed at it.

- **`serve` closes its HTTP listener one step earlier during shutdown** – the previous sequence interleaved the listener close between `heartbeat.stop()` and `scheduleService.stop()`; the single-call `runtime.shutdown()` cannot reproduce that, so the CLI closes its listener before calling it. The two are independent (the heartbeat posts turns, the listener accepts HTTP) and closing the listener earlier is the safer direction.

- **Three FR1-named workflow keys are retained, not retired, on verified live use** – `onError` is *not* a duplicate of `onFailure`: `onFailure` branches gate on a **modeled** `failed` / `needsInput` outcome, while a non-zero bash exit or a harness/task error carries no outcome at all, so `onError: continue` is the only path past an engine-level step error. `parallel_group` is not a DSL key (the surface is per-step `parallel: true`, and `parallel_group_completed` is a live SSE wire type), and step `timeoutSeconds` has authors in every maintainer workflow plus three runtime consumers. Step `maxTokens` retires as an **authoring key** only: `WorkflowStep.maxTokens` survives as a host-set field because `merge_resolve_coordinator` carries `gitStrategy.merge_resolve.token_ceiling` through it to `Task.maxTokens`, keeping that ceiling enforced host-side rather than by the agent.
- **The workflow gate grammar is declared once** – the binary (`<key> <op> <value>`) and unary (`<key> isEmpty` / `isNotEmpty`) condition patterns and the `||`/`&&` leaf split now live only on `GateEvaluator`; `validation/workflow_gate_rules.dart` reads the same declarations, so the validator can no longer accept an expression the evaluator rejects. The architecture reference's documented grammar gains the `isEmpty` / `isNotEmpty` production it previously omitted.
- **One git-runner seam (breaking, SDK)** – the six byte-identical git process-runner declarations and the thirteen scattered `SafeProcess.git` call sites across worktree, review, workflow, project, workspace and CLI code now go through one runner: `runGit(...)` in `dartclaw_security`, the only production caller of `SafeProcess.git`. `GIT_CONFIG_NOSYSTEM=1` becomes the seam's **default** rather than a per-site choice, so a newly added call site cannot silently inherit the unsafe posture by omission – the divergence that let the task-accept path stage and commit with system git hooks in band until 0.24.2. The already-documented split is unchanged in effect: automation-owned git paths neutralize system config, and the six paths that did not (`DiffGenerator`, `ProjectServiceImpl` clone/fetch, `RemotePushService` push, `WorkflowWorktreeBinder`'s non-workflow checkout, `TaskReadOnlyGuard`'s mutation check, `WorkspaceGitSync`) keep respecting it through an explicit, rationale-carrying `noSystemConfig: false` at the call site — including the two that sit on automation-owned directories (`WorkspaceGitSync`, `TaskReadOnlyGuard`), which stay outliers because flipping them is a behaviour change rather than a deduplication. Every migrated site's effective value is byte-identical to before; no locking, promotion or publish semantics move. A fitness gate fails the build on any direct `SafeProcess.git` / `SafeProcess.gitStart` call outside that runner under `packages/*/lib` or `apps/*/lib`, so a second runner cannot spawn git without routing through the seam. A shared `RecordingGitRunner` in `dartclaw_testing` replaces the per-suite git-runner closures and recording doubles. **Migration:** the injectable `processRunner:` / `commandRunner:` parameters on the exported `WorktreeManager`, `DiffGenerator`, `TaskReviewService`, `WorkspaceGitSync` and `RemotePushService` now take `GitRunner` – `(List<String> args, {String? workingDirectory, ProcessEnvironmentPlan plan, bool noSystemConfig})` – dropping the dead `executable` parameter and the non-git `Process.run` fallback; the unexported `TaskReadOnlyGuard` changes the same way. Renamed export: `ProjectServiceImpl`'s primitives-returning `GitRunner` is now `ProjectGitRunner`, the only removed name from a barrel. The retired `GitProcessRunner`, `GitStatusRunner`, `CommandRunner` (workspace git) and `WorkflowWorktreeBinder.git` were never exported. New exports: `GitRunner`, `runGit` (`dartclaw_security`), `RecordingGitRunner`, `GitInvocation` (`dartclaw_testing`).
- **One token-budget implementation, two scopes (breaking, SDK)** – the daily/global guardrail and the per-task cap no longer carry a threshold comparison, a percentage and a warn-once rule each. Both now evaluate through one `BudgetEngine` in `dartclaw_runtime`; a `BudgetScope` supplies the limit, the consumption reading and the warn-once cell, and the consumer still decides what a breach means. Operator-visible behaviour is unchanged on every observable path, with one ordering caveat: the per-task warn-once marker is now written before the warning event is emitted, so a marker write that throws suppresses that one warning where it previously did not. The daily budget still warns once per day at 80%, still blocks or warns at 100% per `governance.budget.action`, and still uses the configured timezone for the day boundary; a task still warns once at `tasks.budget.warning_threshold` and still fails non-retryably with a `budget-exceeded` artifact at 100%, resolving its limit through the same `task.maxTokens` → `configJson['tokenBudget']` → `configJson['budget']` → `goal.maxTokens` → `tasks.budget.default_max_tokens` ladder. The two error postures are deliberately preserved and now pinned by tests: the per-task check still fails safe open on a storage failure, the daily check still surfaces it. `governance.budget.*` and `tasks.budget.*` remain separate config sections with exactly their current keys. **Migration:** the `dartclaw_runtime` barrel no longer exports `BudgetCheckResult` or `BudgetDecision` – use `BudgetEvaluation` and `BudgetOutcome` (`under` / `warning` / `exceeded`); `BudgetCheckResult.budget` is `BudgetEvaluation.limit`, and the block-vs-warn decision now comes from the consumer, which receives it as the `blocking` argument of `TurnRunner.budgetWarningNotifier`. `BudgetExhaustedException` is unchanged.
- **A task budgeted only by its goal or by the config default is checked before a turn but not after it** – the pre-turn budget check resolves the full five-rung ladder, while the post-turn overrun check resolves through `TaskConfigView.tokenBudget`, whose ladder stops at `configJson` and returns null for such a task, skipping the check entirely. Three further readers (`task_progress_tracker.dart`, `server.dart`, `web/pages/tasks_page.dart`) are display-only and shorter still. The divergence is pre-existing and is now documented and pinned rather than closed: routing the post-turn check through the canonical ladder would start failing goal-budgeted tasks that complete today, which is a behaviour change and needs its own decision.
- **Alerts decide once: `classifyAlert` owns an alert's type, severity *and* content (breaking, SDK)** – `AlertFormatter` carried ~60 `_body`/`_details` arms over `DartclawEvent`, of which only the classified ones were reachable, and `AlertRouter` held a second severity table that had no credential arm at all – so a burst of `credential_reauth_required` transitions summarised as `[WARNING]` while each individual alert was `[CRITICAL]`. `classifyAlert` now returns `body` and `details` alongside `alertType` and `severity`; the formatter renders that classification into a channel shape and switches on no event type at all; `AlertThrottle` carries the classified severity into its burst-summary callback, and `AlertRouter._summarySeverity` is gone. Every surviving alert type keeps its exact title, body and detail fields, the throttle key stays `eventType:channelType:recipient`, and cooldown/burst semantics are unchanged. The classifier's switch stays wildcard-free and is now the sole `DartclawEvent` exhaustive-consumer target, which is the compile-time gate [ADR-057](dev/adrs/057-workflow-events-stay-in-the-sealed-event-library.md) rests on: an unclassified event has no path to a channel, and no alert body can be an event's runtime type name. `AlertThrottle` and `shouldAlertTaskFailure` are both live on the delivery path and are unchanged. **Operator-visible:** a burst summary now carries the severity of the alerts it summarises, so bursts of `credential_reauth_required`, `credential_contract_break`, `loop_detected` and `emergency_stop` render `[CRITICAL]` where the removed default rendered `[WARNING]`. **Migration:** `AlertFormatter.format` takes `classification:` (from `classifyAlert`) instead of `event:` + `alertType:` + `severity:`; `AlertClassification` is exported from `package:dartclaw_runtime`. `AlertThrottle.shouldDeliver` and its `OnSummary` callback take the classified `AlertSeverity` after the alert type.
- **A workflow step's retry budget is spent on a typed failure the host chose, not on two normalised reason strings (breaking)** – `workflowRetryFailureClass` lowercased each failure reason, stripped a fixed list of exception prefixes (`exception: `, `stateerror: `, `bad state: `, `argumenterror: `, `invalid argument(s): `), cut it at the first `:`, `(` or `[`, and clipped it to 80 characters before comparing two consecutive attempts. It is deleted. `runWithWorkflowRetry` now compares a `WorkflowStepRetryFailure` supplied by its caller, and `step_dispatcher` names the source it knows: a model-declared `failed` outcome (`WorkflowModelDeclaredFailure`, carrying the model's reason verbatim), a post-extraction output-validation failure (`WorkflowOutputValidationFailure`, discriminated by the raising exception's runtime type or by the story-spec validator), or a terminal task status (`WorkflowTaskTerminalStatusFailure`). Equality is exact over that payload, so the deterministic-failure short-circuit fires on **fewer** repeats than before: two reasons that differed only after the first delimiter, and two failures with identical text from different producers, are now distinct and spend the authored budget instead of stopping at two attempts. `maxRetries: N` still means at most `N + 1` attempts, and the retry-feedback prompt still renders the previous attempt's message unchanged. Amends [ADR-028](dev/adrs/028-unified-workflow-step-retry-authority.md) decision 4. **Migration (SDK surface):** `MapStepResult`'s constructor drops its required `success:` and its `error:` parameter for a single `WorkflowFailure? failure`; `success` and `error` remain as getters derived from it, so a reader is unaffected and only a direct constructor call needs updating.
- **A workflow run whose persisted foreach state predates 0.25 refuses to resume (breaking)** – foreach iteration slots now persist a `kind` discriminator beside their message, and the resume path decides on that kind instead of prefix-matching the text. A run started on an earlier release carries failed slots without one, and a promotion-conflict slot restored as an ordinary failure makes its dependent stories permanently undispatchable — so the resume fails instead, with an operator-facing message naming the vocabulary change and instructing a fresh run, and leaves the persisted cursor intact. Cancelled and blocked slots restore as they always did, so a pre-0.25 run with no failed foreach items resumes normally. A blocked slot's `message` also loses its `blocked: ` prefix and now carries the bare step-reported reason — visible to any workflow that reads or gates on the controller's exported aggregate (`{{context.<outputKey>}}[i].message`). **Migration:** let an affected foreach run finish on the previous release, or start it again on 0.25; drop any `blocked: ` prefix match in a custom workflow gate.
- **The architecture fitness suite is its own workspace member** – the repo-wide gates, their fourteen allowlists and the README moved from `packages/dartclaw_testing/test/fitness/` to `dev/fitness/`, a `dartclaw_fitness` pub workspace member that declares no production dependencies. Every rule, threshold and waiver is unchanged, as are `bash dev/tools/run-fitness.sh` and the single call CI already makes into `dev/tools/fitness/run_all.sh`. The one scanned-set change is that the test-LOC and duplicate-fake gates now also cover the suite's own `test/` tree, so the gates do not fall outside their own governance by moving. Hosting repo-wide governance inside a shipped package was one reason `dartclaw_testing` carried dependencies it did not need; a new `fitness_suite_deps_test.dart` pins the member's pubspec at an exact set of top-level keys with exactly `path` + `test` under `dev_dependencies:`, and fails on any `package:dartclaw*` import or export under it, so no gate can reach for production code. A check that needs production types belongs in a `tool/` script in the package that owns them, registered as a `dart run` step in `run_all.sh`. `fitness_smoke_test.dart` is gone – it scanned `dartclaw_testing/lib/**` for a `package:dartclaw_runtime` import, which `dependency_direction_test.dart` already fails on through the declared tier order. Amends [ADR-033](dev/adrs/033-architectural-governance-via-fitness-functions.md).
- **The method-count fitness gate no longer reads an assignment as a declaration** – `_methodLike` accepted a symbol-led method name anywhere, so `final x = (await something)();` and `final items = <String>[];` – any line whose name position holds `=` and whose right-hand side begins with `(` or `<` – counted as a method. A symbol-led name now only counts after `operator`; every other shape the line heuristic recognises is unchanged, and a fixture of counted, uncounted and known-blind-spot lines pins all three sets. All 37 allowlist pins were re-measured: none was under-counted, 36 came down, and the 14 files that now measure at or below the ceiling lost their entries. Of the 456 methods the pins shed, 234 were miscounts and 222 were pre-existing staleness; effective allowlist headroom drops by 363. The ceiling of 40 is unchanged.
- **The method-count fitness gate no longer counts statement-led lines** – `<word> <word>(` also describes `return MapStepResult(…)`, `await failAndReturn(…)`, `throw StateError(…)`, `case PromotionError(:final f)`, `const Failure('…')` and `final Map<K, V> environment;`, so ordinary statements and fields counted as method declarations; the gate had already failed valid code that declared fewer methods than before. A line led by a statement keyword is now never a declaration – matching a strict subset of what matched before, verified over all 821 production sources (0 new matches, 4495 dropped, none of them a declaration). Re-measured, all 23 allowlist entries fell at or under the ceiling of 40 and were removed; the highest file in the repo now measures 29. Of the 1085 counted lines the pins shed, 1070 were miscounts and 15 pre-existing staleness; allowlist headroom drops by 416. The ceiling of 40 is unchanged. The number is a partial count, not a method tally – no getter, constructor or generic return type is visible to it, and `codex_harness.dart` measures 16 against 37 real methods; `dev/fitness/README.md` says so.
- **The shared-fake package is back to core-and-below, and a fake now lives with the port it replaces (breaking, test surface)** – `dartclaw_testing` production-depended on six workspace packages including the Google Chat channel and the workflow engine, so any suite that wanted one shared double pulled most of the graph into its dependency closure; the old shared-model edge was declared in five places and imported by no file at all. Its `dependencies:` block is now exactly `dartclaw_core` and `dartclaw_kernel`, pinned as an exact set by both `dev/tools/arch_check.dart` and the `testing_package_deps` gate, and its dev-dependencies are `test` and `lints`. A double for a port owned above core moved to the package that owns the port, behind a second top-level library that package's barrel does not re-export: `FakeGoogleChatRestClient` is served from `package:dartclaw_google_chat/testing.dart`, and `FakeGitGateway`, `FakeSkillIntrospector` and `FakeProviderAuthPreflight` from `package:dartclaw_workflow/testing.dart` — the `package:http/testing.dart` idiom, so neither package's production surface gains a `Fake*` symbol. `InMemoryWorkflowStepExecutionRepository` returns to `dartclaw_testing` after its port moved to `dartclaw_kernel`, so server and workflow tests import it without an upper-tier dependency. Helpers with a single consuming package moved into that package's own test tree: `WorkflowGitFixture` to `dartclaw_workflow`, `InMemoryAgentExecutionRepository` and `InMemoryExecutionRepositoryTransactor` to `dartclaw_runtime`, and `captureRootLogs` to the `dartclaw` CLI, each with the test that pins it. `FakeGoogleJwtVerifier` remains shared because its core-owned port has consumers in both Google Chat and server suites; those packages depend on `dartclaw_testing` only for tests. Every fake's behaviour is unchanged — the moves are relocations plus import rewrites. **Migration:** import the three relocated workflow doubles from `package:dartclaw_workflow/testing.dart`; import `InMemoryWorkflowStepExecutionRepository` from `package:dartclaw_testing/dartclaw_testing.dart`. The shared barrel also stops re-exporting `AgentExecution`, `AgentExecutionRepository`, `ExecutionRepositoryTransactor`, `GoogleJwtVerifier`, `GoogleChatAudienceConfig`, `GoogleChatAudienceMode`, `GoogleChatRestClient`, `WorkflowStepExecutionRepository` and `WorkflowTaskBindingCoordinator`, which resolve from their owning packages as before.
- **Memory curation is an opt-in scheduled job, not a run-now system action (breaking, config + CLI)** – `MemoryCurationService`'s 596-LOC durable four-state lifecycle, its interrupted-run settlement protocol, and the `SystemAction` abstraction that existed to expose it are deleted. Curation is now a built-in prompt job registered on the `memory.journal` pattern behind two new keys: `memory.curation.enabled` (default `false`) and `memory.curation.schedule` (default `0 3 * * *`, after the journal's 22:00 default so a run sees that night's observations). It gains everything the immutable action never had – a cron schedule, pause/resume, and the ordinary run-now vocabulary – registered, like `memory-journal`, with `delivery: none` and no retry, neither configurable – and each fire composes its own bounded corpus snapshot into its prompt. **A default install no longer carries an always-present `memory-curation` entry**: with `memory.curation.enabled` unset there is no curation job to run on demand from Scheduling, `dartclaw jobs run`, or the API. Like `memory-journal`, the built-in job is not a `scheduling.jobs` entry, so even when enabled it never appears in `GET /api/scheduling/jobs`, `dartclaw jobs list`, or `dartclaw jobs show` – it is visible and pausable on the Scheduling page and runnable with `dartclaw jobs run memory-curation`. With no durable run record, each fire also composes over the full bounded observation window rather than only the observations recorded since the last successful run. **Migration:** set `memory.curation.enabled: true` to keep curation available, and adjust `memory.curation.schedule` if `0 3 * * *` collides with your pruning window. While the key is set, a `scheduling.jobs` entry claiming the `memory-curation` ID is refused at config load as a duplicate job ID rather than accepted and shadowed.
- **A curation run can only change entries its own snapshot showed it** – the bounded-reference guard moved out of the retired curation service into `MemoryApplyService.apply`, where every `memory_apply` caller lands. While a run scope is registered for the calling session, an operation whose `targetId` or `sources[].id` names an entry outside that run's snapshot refuses the **whole** change set before any mutation, with that operation reporting `was not included in the bounded snapshot` and the rest reporting that the proposal was rejected; the collection revision is unchanged. The scope is released when the run's turn ends, so it never constrains a later turn on the same session. `memory_apply` calls made without an active run scope – every ordinary caller – behave exactly as before; the tool's schema, CAS semantics, audit records, and index-reconciliation reporting are unchanged.
- **`GET /api/memory/status` no longer returns a `curation` object, and `409 RESERVED_SYSTEM_ACTION` is gone (breaking, API)** – the status projection keeps `collection`, `promptIndex`, `observations`, and `index` unchanged and drops the curation lifecycle block; the Memory dashboard's "Semantic curation" card and its **Curate now** button go with it. `GET /api/scheduling/jobs` and `GET /api/scheduling/jobs/<name>` return only configured jobs, with no `type: system_action` rows, no `lifecycle`/`index` fields on them, and no `mutable: false`. No scheduling create, edit, delete, or toggle request can return `409 RESERVED_SYSTEM_ACTION` any more – the code is removed. **Migration:** run curation through `POST /api/scheduling/jobs/memory-curation/run` (unchanged) once `memory.curation.enabled` is set, and read a run's outcome from the job's delivery and the server logs.
- **The heartbeat is a scheduled job, and `scheduling.heartbeat.interval_minutes` now requires a restart** – the separate heartbeat timer loop is gone; the checklist runs as the built-in `heartbeat` job on `ScheduleService`, keeping its interval schedule, its per-cycle isolated session, its background worker policy, and its "skip the fire when `HEARTBEAT.md` is missing or empty" behaviour (a skipped fire is still not a failure and consumes no retry). `scheduling.heartbeat.enabled` keeps its `live` tier and is unaffected. The interval loses hot-apply because `ScheduleService` has no live job-definition mutation path and adding one is out of scope – restart is already the declared contract for the rest of the scheduling surface (`PATCH /api/config` rejects `scheduling.jobs`; the job CRUD routes write `restart.pending`). Heartbeat turns are now labelled with the scheduler's `cron` source and `cron:heartbeat` agent name instead of `heartbeat`, so usage reports and guard audit rows for them move under the cron vocabulary, and a failed heartbeat turn now fires `ScheduledJobFailedEvent` (alert-routable) rather than only writing a severe log line. A fire that overlaps a still-running one is skipped rather than started concurrently. Removed exports: `HeartbeatScheduler` (from `package:dartclaw_runtime`); the builder's `heartbeat` member is gone (and the builder itself with it, below).
- **A workspace still holding the preview memory dialect is refused at startup instead of converted** – `dartclaw serve` and `dartclaw rebuild-index` no longer carry the one-time dialect converter. A workspace that carries no canonical corpus state and whose `MEMORY.md` lacks the canonical header (or that holds `MEMORY.archive.md`, `learnings.md`, or dated `memory/YYYY-MM-DD.md` files with no `MEMORY.md` at all) exits non-zero before any search index or QMD boundary opens, leaving every file byte-identical, and the message names the detected paths. A canonical workspace whose index was damaged keeps the corpus authority's own recovery message instead. **Migration:** start DartClaw 0.24.2 once against the workspace to complete the conversion, then upgrade again. Canonical workspaces are unaffected: the startup preflight still reconciles supported stopped-runtime edits and still produces the manifest that gates index reconciliation. Removed exports: `LegacyMemoryMigrator`, `MemoryPreflightStatus.migrated`, and `MemoryCorpusService.updateFiles(prepareLegacyCanonical:)`; the surviving preflight is `MemoryPreflight` in `package:dartclaw_core`.
- **Workflow persistence and asset materialization moved to the packages that own them (breaking, SDK)** – `WorkflowStepExecutionRepository` now lives in `dartclaw_kernel` beside the value it persists; `WorkflowRunRepository` remains in `dartclaw_workflow`, and the `WorkflowStepExecution` value type it persists moved to `dartclaw_models` (it is held by `dartclaw_core#Task`, and `dartclaw_core -> dartclaw_workflow` would be a cycle). `WorkflowMaterializer` and `WorkflowAssetSourceResolver` moved out of the `dartclaw` CLI binary into `dartclaw_workflow`, so any composition root – not just the CLI – can materialize the shipped built-in workflow YAMLs. Runtime behaviour is unchanged: the same rows are persisted, and materialization keeps its `.dartclaw-managed.json` fingerprint semantics (skip when current, preserve local edits and unmanaged files, remove stale managed files). **Migration:** import `WorkflowStepExecutionRepository` from `package:dartclaw_kernel/dartclaw_kernel.dart` or the workflow re-export – it is no longer exported by `dartclaw_config`, `dartclaw_core`, or the `dartclaw` umbrella. `WorkflowStepExecution` still resolves from `dartclaw_core` and the umbrella through their `dartclaw_models` re-export. `SqliteWorkflowStepExecutionRepository` is unchanged and now exported from `dartclaw_core`. Per [ADR-034](dev/adrs/034-enforced-package-dependency-direction.md).
- **The design-system stylesheets exist once** – `packages/dartclaw_runtime/lib/src/static/{tokens,design-system,icons}.css` were committed copies of `dev/design-system/{tokens,components,icons}.css`, kept in step by a SHA-256 provenance header and a fitness check. `dart run dev/tools/embed_assets.dart` now writes them from canon and they are gitignored, so a canonical edit reaches the served UI and the embedded binary in one step; the sync check and the icon-inventory test are deleted. No CSS rule, served filename, or `/static/*.css` URL changed. **Building from source:** run the generator once after cloning (already required for `embedded_assets.g.dart`) or the served design-system CSS is absent.
- **The macOS service definition refresh is `bootout` → write → `bootstrap`** – reinstalling over an existing LaunchAgent or LaunchDaemon replaced the staged-rename rollback ladder and its eight distinct failure strings with one path. A failed bootstrap of the replacement restores the previous definition, re-bootstraps it, and reports both the bootstrap failure and the restore outcome in a single message.
- **A provider that floods stdout or stderr can no longer exhaust host memory on a live turn** – `ClaudeCodeHarness` and `CodexHarness` now bound each attached process's output at 16 MiB **per stream** – the same ceiling the workflow one-shot path has always enforced, counted on the raw byte stream ahead of the UTF-8 and line decoders so a newline-free flood is refused instead of buffered. Two budgets are held against that ceiling and either one crossing it fails the turn: the bytes the stream holds in a line the process has not terminated, which every line terminator releases and nothing resets, so an unterminated line stays bounded across the turn boundaries the decoders' carry-over buffer outlives; and the bytes the stream has admitted since the harness last entered a turn, so a flood of *terminated* lines – which the first budget keeps releasing – is bounded too. Both are charged after the chunk's own terminators release, so a line is measured whole rather than against whatever headroom preceded it. A harness reused across many turns is never killed for traffic accumulated across them, which is the one thing the one-shot path's per-spawn counter does and a reused process has no equivalent of. On a breach that stream stops being consumed – the other is not silenced by the breach itself, though teardown cancels both subscriptions immediately afterwards, so only diagnostics already delivered reach the harness log – the process is torn down through the confirmed-termination path, and the in-flight turn fails with a message naming the offending stream and the ceiling rather than a bare process-exit code; that message survives onto the failed turn outcome, so a bounded-output kill is distinguishable from an ordinary provider crash. `AcpHarness` does not use this attachment path and remains unbounded.
- **Governance ratchet** – `dev/tools/arch_check.dart` core LOC ceiling raised 21500 → 21600 (warn 21300 → 21560) for the harness-owned output ceiling above. The band stays narrow on purpose: further core claimants are queued for 0.25, so the warn threshold must fire before the next claim spends the ceiling.
- **The tool-result byte cap applies where its documentation always said it did** – `ResultTrimmer` now bounds the text result of every `tools/call` the host dispatches at `context.max_result_bytes` (default 50KB), inserting `...[trimmed N bytes]...` so an oversized result reads as truncated instead of arriving whole. It is no longer reachable from the turn path: nothing caps or reshapes the assistant's own reply. A tool returning more than the cap (for example a large `sessions_spawn` or `context_research` payload) now returns text the model must read as truncated rather than parse as JSON. The cap is the outer bound on every **successful** tool result the host dispatches (a tool's error result passes through), so it also bounds a sub-agent reply that `agent.agents.<id>.max_response_bytes` allows to be larger, a `memory_read` response inside its own 64KB envelope, and a response relayed from a configured outbound MCP server. Raise `context.max_result_bytes` where those matter; the surviving excerpt is head+tail up to 2KB each regardless of how high the cap goes.
- **A task retry is decided by a typed failure kind, not by normalising two message strings** – consecutive task failures were compared by lowercasing each error summary, stripping a fixed list of exception prefixes, and cutting at the first `:`, `(`, or `[`. Two unrelated defects whose messages happened to normalise alike lost their retry, and one defect reworded between attempts got a retry it should not have. Each failure call site now names its own reason, and an unclassified execution exception is discriminated by the exception's runtime type. The previous attempt's kind is persisted as `_lastFailureKind` in the task's `configJson`; `lastError` still carries the human-readable message the retry prompt renders. Every failed turn carries the single `turnFailure` kind, so a task whose turns keep failing consumes at most one retry however the provider words each failure.
- **`SignalConfig.groupAccess` is typed with the shared `GroupAccessMode` (breaking, SDK)** – WhatsApp, Signal and the Google Chat webhook now decide DM access, group access and mention gating through one `ChannelInboundGate` in `dartclaw_core`, so Signal's verbatim copies of the group-access enum and the mention-gating class are gone. Parsed and serialized YAML is unchanged: core's `GroupAccessMode` declares `allowlist`, `open`, `disabled` in the same order, so `channels.signal.group_access` values, `.name` and `.index` all still match. Every gating decision, drop log line and pairing response is unchanged per channel. Removed exports: `SignalGroupAccessMode`, `SignalMentionGating` (both from `package:dartclaw_signal`). **Migration:** use `GroupAccessMode` and `MentionGating`, still re-exported from `package:dartclaw_signal`; `MentionGating`'s constructor names the bot identifier `ownJid` rather than `ownNumber`.
- **`WorkflowExecutionCursor.fromJson` returns null for an unrecognized `nodeType` (breaking)** – it is now a static method returning `WorkflowExecutionCursor?` and logs a warning naming the unrecognized type, rather than throwing out of deserialization. `WorkflowDefinition.fromJson` likewise discards a persisted `nodes` list containing an unrecognized node type and re-derives the graph from `steps`/`loops`, so an old run hydrates for inspection; execution of a re-normalized retired controller then fails with the `foreach_steps` message rather than proceeding.
- **Read-only sessions enforce an allowlist (breaking)** – `TaskToolFilterGuard`'s read-only mode judged shell commands with a mutating-command denylist, so `curl -o`, `dd of=`, `tar -x`, and `python -c "open(...,'w')"` all passed. A command now passes only when every segment resolves to a known read-only binary with no redirect, command substitution, environment-assignment prefix, `sudo`, or unterminated quote; quoting is resolved as a shell resolves it, so an operator cannot be hidden inside quotes or behind a backslash. `find`, `test`, `pwd`, `git status`, `cat`, `grep` and the rest of the shared read-only set still pass; an unrecognized binary now blocks, as do binaries that can write or exec through a flag (`awk`, `sed`, `rg`, `file`, `less`, `sort`, `uniq`, `tree`, `xxd`) – use `grep`/`cat`/`head` for their read-only uses. Read-only mode gates tools and shell commands; it does not gate outbound MCP calls or sub-session spawns. `git` is judged by a per-subcommand allowlist of both the subcommand and every flag it may carry (see the `git` entry under Security below). The read/write/delete command vocabulary is shared with `FileGuard` from one source.
- **The nine channel-specific `retry_policy` leaves are removed (breaking, config and SDK)** – `channels.{google_chat,signal,whatsapp}.retry_policy.{max_attempts,base_delay_ms,jitter_factor}` were parsed into values no production delivery path read. They are no longer registered, so configuration carrying one now fails at load as an unknown field; `SignalConfig.retryPolicy` and `WhatsAppConfig.retryPolicy` are removed. **Migration:** delete the per-channel blocks. The live global `channels.retry_policy.*` policy and `MessageQueue` retry behavior are unchanged.
- **A non-positive `channels.google_chat.max_chunk_size` is reported as invalid at load** – Google Chat now parses the shared channel-config keys with the same parser as WhatsApp and Signal, which advises `Invalid google_chat.max_chunk_size: "0" – using default` instead of accepting the value in silence. The key gains no effect, and neither do `mention_patterns` and `response_prefix`: the three shared keys Google Chat does not implement are parsed and discarded, so outbound chunking stays pinned at 4000 characters, no extra mention pattern is recognised, and no prefix is applied.
- **A duplicate `mcp_servers` entry is refused by the YAML parser** – config load no longer runs its own duplicate-name scan over the raw text, so the refusal reads `YAML parse error in configuration — refusing to start with defaults: Error on line <n>, column <m>: Duplicate mapping key.` instead of `mcp_servers contains duplicate server name "<name>"`. Startup still fails closed, and the message still names the duplicate key and the line it sits on. Deployments matching on the old text must match the new text. Two entry keys that YAML keeps distinct but that name the same server (`1:` and `"1":`) are refused separately, as `mcp_servers.<name> is declared twice`.
- **Task diff artifacts report the status git records** – a file's `status` in `diff.json` (and the badge the task detail page renders from it) now comes from `git diff --name-status` instead of being inferred from its addition/deletion counts. An addition-only or deletion-only edit to an existing file reports `modified` rather than `added`/`deleted`, and a newly added binary file reports `added` rather than `modified`. The artifact's JSON key set is unchanged.
- **Google Chat's seven REST send methods are one `send` (breaking, SDK)** – `GoogleChatRestClient.sendMessage`, `sendMessageWithQuoteFallback`, `sendCard`, `sendMessageInThread`, `sendCardInThread`, `sendMessageToThread` and `sendCardToThread` are replaced by a single `send({spaceName, text, card, threadKey, threadName, quotedMessageName, quotedMessageLastUpdateTime, textWithoutQuote, fallbackOnQuoteFailure})` returning `({messageName, threadName, usedQuotedMessageMetadata})`. Every outbound path issues the same POST it did before, in the same per-space write-queue order, with the same log lines, the same invalid-space refusal ahead of the queue and both quote-retry branches intact. **Migration:** name the axes the call actually uses – `text:` or `card:`, plus `threadKey:` or `threadName:` – and read `.messageName` / `.threadName` off the result. `FakeGoogleChatRestClient` follows: one `onSend` callback replaces `onSendMessage`, `onSendMessageWithQuoteFallback` and `onSendCard`, and the fake now intercepts threaded sends it previously let fall through to the real client.
- **One evaluator decides every config field bound, and the two `memory` keys stop being validator special cases (config API messages)** – `FieldConstraints.evaluate(FieldMeta, Object?)` is now the single answer to whether a value satisfies its field's declaration, returning a sealed `FieldConstraintViolation` (`NullNotAllowed`, `TypeMismatch`, `OutOfRange`, `BlankString`, `ValueNotAllowed`, `ElementTypeMismatch`) that carries the declaration and the offending value and **no message text**, so a consumer that must warn and fall back can share the decision without adopting the API's wording. `ConfigValidator` keeps its signature, its known → writable → constraint ordering, its cross-field rules and every sentence it produced; no per-field bound survives in it, though the cross-field rules still key on path names by design. **Message changes, `memory.max_bytes` and `memory.pruning.archive_after_days` only**: the hand-written `must be a positive integer.` check on those two paths is deleted and their declared `min: 1` and `int_` type decide instead, so *every* refusal for them now uses the standard wording – `must be >= 1, got 0`, `must be an integer, got double`, `cannot be null`, and so on. The same values are refused, and the config file is still left untouched on refusal. Deployments matching on the old text must match the new text. **Fixed alongside**: `ConfigWriter` now narrows a whole-number `double` to `int` before writing any field declared `int_`, so a validator-accepted `port: 3000.0` persists as `3000` instead of `3000.0` – previously it was written verbatim and the loader then fell back to the field's default (or, for the two `memory` keys, refused to load the config at all). Load-time and constructor-time refusals are otherwise unchanged. New exports: `FieldConstraints`, `FieldConstraintViolation` and its six arms.
- **One resolution rule for every `format: path` workflow output (breaking, workflow behaviour)** – a path a step emits is now the path downstream steps read. Extraction previously cross-checked a claim against `git diff --name-only`, gated it on whether the file happened to appear in the worktree diff, and silently retried it with a leading worktree/project segment stripped, so a step that named its artifact correctly could still be handed a different file – surfacing two steps later as a wrong `file_read`. An existing, symlink-contained claim now resolves to exactly that path, whatever its filename and whether or not it is dirty. Where a claim is genuinely unusable (names nothing that exists, or escapes the workspace), resolution falls through to the host-owned per-step artifacts dir (`$DARTCLAW_STEP_ARTIFACTS_DIR`) – the capture that used to be reserved for review reports, now the single unclaimed-artifact source for **every** path output. *Which* file satisfies the output is decided only by what the output declared: `pathPattern` filters the dir's top-level files by basename, `preferPatterns` breaks a tie, most-recently-modified is the last tie-break. No output is recognized as a review to pick a resolution path, and `ContextExtractor` no longer holds a `WorkflowGitPort` or runs any git operation. The enabler is root ordering – the step artifacts dir is now the **first** containment root, ahead of worktree, runtime-artifacts and project data – which reproduces the review-claim tie-break as a consequence of ordering rather than a name-keyed special case; a value resolved under an engine-owned root reaches context absolute, worktree and project-data values stay root-relative. The symlink-resolved containment check is unchanged and is now the only filter standing between a model-authored string and a host path: a claim that resolves outside the workspace is never used; nothing from the worktree is substituted for it, and with nothing in the step artifacts dir to capture, the step fails naming that claim. **Behaviour change to note:** a review step that claims a path which exists inside the workspace now gets that path, where the host previously ignored every review claim; a review that emits no usable claim is captured from its step dir exactly as before. Clean-review stub materialization (zero findings + empty dir) and the honest `MissingArtifactFailure` (findings reported + empty dir) are unchanged. `MissingArtifactFailure.reason` for an unresolvable claim is now `path claimed but not found under an allowed root` (was `path claimed but not present in worktree diff`).
- **A review's findings counts are the integers it emitted (breaking, workflow behaviour)** – `findings_count` and `gating_findings_count` are read only from the schema-enforced values the step emitted under its declared keys. The host no longer scans a `verdict` object's `findings` list, walks nested maps, or falls back to the bare key when a step declares `<stepId>.findings_count`, so a count the model never emitted is never manufactured. A declared count key that carries no integer fails schema validation instead (`requiresStrictSchema` keeps the count keys fatal). **Migration:** a step declaring `<stepId>.findings_count` must emit exactly that key – which the finalizer envelope schema declares, so this is the standard path; only a legacy inline `<workflow-context>` transcript emitting the bare suffix is affected. The bare-suffix alias for the *path* key (`review_report_path`) is unchanged.
- **A config key nothing in DartClaw describes now refuses the boot (breaking, config)** – a top-level section or nested key the field registry does not carry, no registered extension parser owns and no tolerated-legacy row names used to produce an `Unknown config key: …` advisory and be carried into `config.extensions` unread, so a typo went on looking configured while doing nothing. `DartclawConfig.load` now sweeps the assembled document once against `ConfigMeta` — registered paths and the sections that lead to them — and throws a `FormatException` naming **every** offending path in one failure, in the config API's own words (`Unknown config field: '<path>'`, from the one helper `ConfigValidator` also calls). Rejection breadth is exactly the registry's declared breadth, and no wider: a list value is a leaf, a section under a registered extension key is accepted whole, and so is the value of a field that declares an entry shape — `providers.<id>`, `agent.agents.<name>`, `mcp_servers.<name>` and friends keep whatever their own parser accepts, including the open per-entry maps some of them carry on purpose. Nothing inside a list element is inspected. A running server is unaffected by a bad edit — the reload trigger and `PATCH /api/config` both keep the config they are already running and report the failure. **Migration:** delete or correct the named keys. A private deployer keeping a section DartClaw does not own must call `DartclawConfig.registerExtensionParser('<section>', …)` **before** every `DartclawConfig.load` — registration is now required rather than advisory, and `DartclawConfig.extensions` holds only registered sections. Every key DartClaw itself once shipped or still names in its own parser is deprecated rather than unknown and keeps loading with a warning — the complete list is *Deprecated Keys* in `docs/guide/configuration.md`. **Six live keys the registry did not describe are now registered**, so they keep loading: `tasks.budget.warning_threshold` and the shared `channels.retry_policy.jitter_factor` get `ConfigFieldType.double_`, a new fractional scalar type — under `int_` or `string` `ConfigValidator` would refuse a valid `0.2`, which is why they were left out before — while Google Chat's `max_chunk_size`, `mention_patterns` and `response_prefix` plus `channels.signal.response_prefix` are registered as parsed-and-discarded. All six appear in `GET /api/config`'s `_meta.fields`; `OutOfRange.value` widens from `int` to `num` to carry a fractional offender. **One section does change shape:** `channels.<name>` for anything but `whatsapp`, `signal` and `google_chat` used to be stored as an inert channel definition and is now refused — `registerExtensionParser` covers top-level sections only, and nothing has read such a block since `resolveChannelConfig` closed to the three built-in channels.
- **Task security profiles are declared, not inferred (breaking)** – tasks default to the neutral `workspace` profile unless an authenticated API caller declares top-level `"securityProfile": "restricted"`. Legacy `research` input and pre-upgrade rows are refused rather than silently widened. `configJson.securityProfile` is host-reserved, and channel/model-facing task creation cannot express the declaration. **`tasks.execution` collapses from the 0.24 per-category map to one scalar (breaking, config):** a config still carrying `tasks.execution.<task-type>` – the form the 0.24 guides prescribed to keep a task type on the host – refuses the boot with a message naming the scalar replacement rather than being rewritten, because placement is a security decision the host does not make silently. **Migration:** replace the map with `tasks.execution: host` or `container`; a mixed map has no scalar equivalent, so choose the placement every task gets and declare a narrower per-task profile through the task API.
- **The `dartclaw` umbrella is the client tier (breaking, SDK)** – `import 'package:dartclaw/dartclaw.dart'` now yields `dartclaw_client` + `dartclaw_models` and nothing else. It no longer re-exports `dartclaw_core`, `dartclaw_storage`, `dartclaw_whatsapp`, `dartclaw_signal` or `dartclaw_google_chat`, so `AgentHarness`, `Guard`, `MemoryService` and the channel types are no longer reachable through it. **Migration:** depend on `dartclaw_core` (plus `dartclaw_security` / `dartclaw_storage` / a channel package) directly — which is what the four projects under `examples/sdk/` now do. [ADR-008](dev/adrs/008-sdk-publishing-strategy.md) records the decision: the client tier is the publishable set and the runtime packages are deferred, with "fork the runtime" as the documented answer until a real consumer needs an embeddable one. `docs/sdk/` and `examples/sdk/` are rewritten around those two tiers and no longer link pub.dev pages for unpublished APIs.
- **Architecture LOC ceilings re-cut with a wider band** – `dev/tools/arch_check.dart`'s headroom moves 400 → 1500 and every package ceiling is re-cut to measured + band on the tree that merged 0.24.3 (four packages were over: `dartclaw_core`, `dartclaw_kernel`, `dartclaw_workflow`, `apps/dartclaw_cli`). The downward ratchet and the slack failure are unchanged. Recorded in `dev/state/LOC-BASELINE-0.25.md` § Reviewed margin rebaseline.
- **Breaking – turn timeouts have one owner and one config section**: `governance.turn_limits` now carries `stall_timeout` (5m), `stall_action` (`cancel`), and `turn_timeout` (30m); `0` disables either duration, and enabled stall timeout must be shorter than turn timeout. `TurnRunner` enforces both budgets on every lane and records `limit_breach` as `stall` or `turn_timeout`; known tool-approval waits suspend only the stall clock. Provider harness timeouts are derived backstops 60 seconds above the effective turn budget. Agent workflow steps use `turn_timeout` as an override and retain failure/retry behavior, while bash and approval steps keep their existing operation-scoped `timeout`. The previous server timeout, progress-governance section, harness monitor section, serve flag, and agent-step timeout aliases are rejected with replacement guidance. **Migration:** move the old wall-clock value to `governance.turn_limits.turn_timeout`, the old stall values to `governance.turn_limits`, remove harness observation thresholds, and rename agent-step timeout values to `turn_timeout`.
- **Container isolation is the default posture** – a config declaring no `container:` section is resolved once at startup: DartClaw probes for a container runtime (`docker`, then `podman`) and isolates agent execution where it finds one, or starts in advisory mode where it finds none, with a startup warning naming the missing or failed runtime and linking `docs/guide/security.md`. Detection never blocks startup. An explicit `container.enabled: true` is unchanged and still fails closed on every refusal — missing runtime, unusable engine architecture, undeliverable bridge — while the same refusal under an inferred posture downgrades with the diagnosis logged. `podman` is now detected and used; the engine-architecture probe's format field is the one known cross-runtime divergence and a runtime that cannot answer it downgrades rather than failing startup. Cross-section `execution: container` validation moves behind resolution and stays startup-fatal under a resolved-disabled posture; native Windows detection never runs, and ACP's `container_isolation_required: true` admission is untouched. The containerized primary agent's bridged tool grant is unchanged by the new default — web, memory and the six task/review/binding tools, still without the session tools — so turning isolation on by default costs no capability ([ADR-055](dev/adrs/055-container-by-default-posture.md)). **Migration:** an install that must stay on the host lane now has to say so — write `container.enabled: false`. The shipped `examples/dev.yaml` and the `dev/testing/profiles/*` seeds declare it for exactly that reason.
- **Breaking – Google Chat Space Events API ownership moved**: `GoogleChatSpaceEventsWiring`, `googleChatSubscriptionRoutes`, and `resolveSpaceEventsUserOAuthClient` now come from `package:dartclaw_google_chat/dartclaw_google_chat.dart` rather than `dartclaw_runtime`. Runtime construction, route mounting, and `dartclaw google-auth` behavior are unchanged.
- **A review-ready notification says how to respond again**: removing the host-side accept/reject chat grammar removed the only call to action a channel without an interactive card had, so WhatsApp and Signal announced that a task needed review and left the reader nowhere to go. The message now names the task, links it when `server.base_url` is configured, and says the reader can simply ask the agent to accept or reject it. Neither route is a grammar: the host parses no reply, and the conversational route reaches the agent, which decides for itself whether to call the review tool. Google Chat's card is unchanged.
- **`dartclaw_runtime`'s architecture LOC ceiling raised 63603 → 64058** under [ADR-033](dev/adrs/033-architectural-governance-via-fitness-functions.md)'s reviewed-necessity exception, maintainer-accepted: the container boot fixes above add a net 58 lines to that package, and safe reduction was exhausted first. The 400-line band is unchanged, so the ceiling still fails on unreviewed growth. Recorded in `dev/state/LOC-BASELINE-0.25.md` § Reviewed T1 runtime rebaseline.
- **The container-by-default posture applies to `dartclaw serve`, not the zero-server lane.** The posture is resolved once at server startup, so `dartclaw workflow run --standalone` and the other `--standalone` verbs use the posture as written in the file. An undeclared section there means not isolated, exactly as it did before 0.25. Recorded as a scope limit in [ADR-055](dev/adrs/055-container-by-default-posture.md).
- **Breaking – Signal allowlist entries have one validation authority and one spelling**: `validateAllowlistEntry` re-implemented Signal identity and diverged in both directions — stricter on UUIDs (lowercase only, so a mixed-case identifier the channel accepts could not be configured through the API) and looser on phones (anything starting with `+`, so `+abc` was storable and then never matched a sender). It now delegates to the channel's `isValidSignalUuid` / `isValidSignalE164`. `SignalSenderMap.resolve` returns a UUID **lowercased**, and an accepted allowlist UUID is stored lowercased, so the two sides compare in one spelling. **Migration:** a hand-written `channels.signal.dm_allowlist` UUID in any other casing previously matched only while signal-cli reported that sender in the same casing; it now never matches, and config load names the entry with the lowercase spelling to rewrite it as. Rewrite it lowercase. A malformed `+…` entry is named the same way. Inbound envelopes are canonicalized at the wire boundary too, so the sealed-sender fallback matches a lowercase entry whatever casing signal-cli reports.
- **Breaking (SDK) – a lifecycle-only runtime composes no security or harness layer**: `HeadlessRuntimeStaging.completeForLifecycle()` — what `dartclaw workflow cancel` and `pause --standalone` take — used to compose both layers even though nothing it built could dispatch a step, so a `cancel` ran ACP validation subprocesses on a config declaring `harness.acp.agents` and touched the container runtime on `container.enabled`: slow, or failing, because of a misconfiguration the verb has no use for. Those layers are no longer composed, and `DartclawRuntime.executions`, `.resetService` and `.selfImprovement` are now nullable, joining `.harness`, `.server` and `.taskExecutor` in the shape a partial build already had. **Migration:** read them through `requireExecutions`, `requireResetService` and `requireSelfImprovement`, which refuse by name on a lifecycle-only build instead of throwing a bare null error; `DartclawRuntime.build` documents the two build shapes and which fields each leaves null.
- **The structured-output refusal is enforced workspace-wide**: `AgentHarness.requireStructuredOutputSupport` is still a call each `turn()` makes rather than a shape `turn()` imposes — sealing it would break every `implements` adopter — but a new gate, `dev/fitness/test/structured_output_refusal_test.dart`, now fails the build on any concrete harness in any workspace member's `lib/` that declares fewer refusal calls than harnesses. The previous coverage discovered harnesses from `dartclaw_core`'s harness directory alone, so an adapter package's harness could accept an `outputSchema` it cannot enforce and drop it silently.
- **`workspace.git_sync.push_enabled` has one writer**: `WorkspaceGitSync` no longer implements `Reconfigurable`. A persisted `workspace.*` reload reaches it through `RuntimeToggleApplier`, the same authority the ephemeral toggle route and `PATCH /api/config` already used. The persisted write still overrides an ephemeral toggle, but `RuntimeConfig` moves with it, so `GET /api/settings/runtime` no longer reports the value the applier recorded rather than the one in force. **SDK note:** `WorkspaceGitSync` is no longer registrable with `ConfigNotifier`; register `WorkspaceGitSyncReconfigurer` over a `RuntimeToggleApplier` instead.
- **Breaking – four cross-package duplicate type names renamed**: two declarations of one name are two answers with no arbiter, and every importer of both had to carry a `hide`. `dartclaw_core`'s `HarnessConfig` (the SDK options forwarded in the initialize handshake) is now `HarnessLaunchOptions`, leaving `HarnessConfig` to the kernel's `harness.*` config section; its declaration moved to `lib/src/harness/harness_launch_options.dart`. `dartclaw_core`'s `ReservedCommandHandler` typedef is now `ReservedCommandDispatch`, leaving the name to `dartclaw_runtime`'s class. `dartclaw_workflow`'s `ValidationError`/`ValidationErrorType` are now `WorkflowValidationError`/`WorkflowValidationErrorType`, leaving `ValidationError` to the kernel's config validator. `dartclaw_workflow`'s `WindowsProcessTreeTerminator` is now `WindowsProcessTreeKillCommand` — it always was the kill invocation (`Future<ProcessResult>`), not the termination verdict, which keeps core's name. **Migration:** rename the symbol at the use site and delete any `hide` that existed only to disambiguate. `dev/fitness/test/no_second_implementation_test.dart`'s exemption ratchet drops from six to two; both survivors are a port and its adapter sharing the port's name.
- **`CredentialPreflight` moves to `dartclaw_runtime`**: `CredentialPreflight`, `CredentialPreflightException`, `CredentialPreflightResult` and `ProjectCredentialError` are exported from `package:dartclaw_runtime/dartclaw_runtime.dart` instead of living inside the CLI application. Validation behaviour, the printed remediation and the exit-1 path are unchanged. With the workflow git-support layer already relocated, `dartclaw_workflow` no longer declares a dev-dependency on `dartclaw_cli`, and a new fitness gate fails the build on any `packages/*` → `apps/*` edge in either pubspec block.
- **Breaking – an unconfirmed worker teardown reports `crashed`**: the execution coordinator now publishes exactly one terminal event per observed teardown — `disposed` when teardown and root-process termination are confirmed, `quarantined` when they are not, with the worker's runner ID and — wherever a slot can still be withheld — after that withholding (coordinator shutdown has no slot left to withhold and reports the outcome anyway). `runner_state` therefore carries `crashed` for such a worker and `/api/runners` retains it as a tombstone until restart, where both previously reported `stopped` and dropped the runner while admission permanently withheld its slot. No JSON key, SSE type, enum value or status string is added ([ADR-058](dev/adrs/058-report-quarantined-workers-truthfully.md)).
- **Breaking – worktree isolation is declared per task**: `configJson.needsWorktree` is the sole worktree decision. The workflow engine writes `true` or `false` for every step and the New Task form submits the operator's choice. Pre-upgrade stored `coding` rows without the declaration fail with migration guidance instead of running without isolation.
- **Breaking – artifact collection follows produced output**: worktree-backed tasks emit `diff.json`; tasks without a worktree collect files modified since task start, optionally narrowed by `configJson.artifactExtensions`.
- **Breaking – review mode is worktree-scoped**: `reviewMode: coding-only` is replaced by `reviewMode: worktree-only`, which sends tasks declaring `needsWorktree: true` to review and auto-accepts other tasks. The retired value is unknown and therefore safely falls back to review.
- **Breaking – workflow promotion follows produced branches**: a workflow task branch is promoted when a worktree branch exists and the promotion strategy is not `none`.
- **Breaking – `/bind` requires the full task ID**: the `/bind` and `/unbind` reserved commands remain available, but
  prefix matching and candidate-list replies are removed. Retrieve a full ID through `task_list`, `review_list`, the task
  page, or the API.

### Removed

- **Three config surfaces that bought the operator nothing, and the scheduling alias (breaking, config + SDK)** – `guard_audit.max_entries` is no longer parsed, and `container.mounts` / `container.extra_args` are gone from `ContainerConfig`, the field registry, the published JSON Schema and the settings form. The container pair was never readable: `ContainerManager.start` refused a non-empty value outright and `DockerValidator` exited the boot before that, which is what made the shipped `examples/production.yaml` fail startup (see Fixed). With the fields gone there is no config-supplied mount or Docker argument at all, so `DockerValidator` – whose every check read `extraArgs` – is deleted with them. `automation.scheduled_tasks` leaves the supported surface the same way but keeps its capability: the loader still rewrites its entries into `scheduling.jobs` with `type: task` and warns, so the schedule is unchanged; `ScheduledTaskDefinition`, `ScheduledTaskRunner` and cron validation are untouched. Every removed key is an accept-set row, so an un-migrated config warns and boots — the key-to-replacement map is *Deprecated Keys* in `docs/guide/configuration.md`. **Migration:** delete the container keys; move `automation.scheduled_tasks` entries to `scheduling.jobs` with `type: task`; use `guard_audit.max_retention_days`. Removed exports: `DockerValidator`, `ConfigWriter.readAutomationTasks`, `ContainerConfig.extraMounts` and `ContainerConfig.extraArgs`.

- **The settings-form half of `dc_settings_controller.js`** – the `GET /api/config` fetch, the skeleton swap, the JSON-to-control population (`fieldToJsonPath`, `setNestedValue`, `populateSettingsForm`), the client-side mutability summaries, the change-diff payload, `handleFormSave`, `handleToggleChange`, `handleFormCancel` and the load-failure banner with its Retry are gone: the server renders the values and owns the save. What remains is client behaviour — the tab strip, the dirty flag and the unsaved-change confirm on tab switch — now baselined on each control's own server-rendered default rather than a cached JSON config, with Discard as a native `<button type="reset">`. The guard-editor and channel-detail halves of the same file are untouched.

- **`DartclawServerBuilder` (breaking, SDK)** – the ~70-field pass-through cascade between the composition root and `DartclawServer` is deleted along with its `package:dartclaw_runtime` export; the composition root now constructs the `Server*Deps` groups and calls `DartclawServer.fromDeps` directly. The builder's non-copy behaviour is preserved, not dropped: `buildTurns()` is now `composeServerTurns(...)` and the derived `TaskEventRecorder`/`TaskProgressTracker`/`EventBusSseBridge` defaults moved onto the deps groups themselves, while sidebar visibility and system-page registration moved into `composeServer(...)` — both in `lib/src/server_composition.dart`, which is also the sparse-construction seam SDK hosts and tests bind to. **Migration:** an out-of-package host composes a runtime with `DartclawRuntime.build(config, …)` rather than a server directly — `composeServer` and the deps groups are package-local by design and are not exported. The host-supplied-`taskToolFilterGuard` rule is unchanged; it now applies to `composeServerTurns`, and `DartclawRuntime.build` owns the layering for every runner it creates.

- **Unused workflow DSL authoring keys (breaking, workflow YAML)** – the step keys `gate:`, `as:` / `mapAlias:` / `map_alias:`, `max_items:` / `maxItems:`, `outputExamples:`, `gatingSeverity:` and `maxTokens:`, the `stepDefaults` keys `gatingSeverity:` and `maxTokens:`, the inline-loop key `finally:`, and the output keys `resolver:`, `listMode:` / `list_mode:`, `outputMode:` / `output_mode:` and `setValue:` / `set_value:` are deleted from the parser, the validator rules, the resolved-YAML emitter and – except for step `maxTokens`, which survives as a host-set model field (see Changed) – the definition model. A definition declaring any of them is now rejected at load with the unknown-field error naming the block and the key. No shipped or maintainer workflow authored any of them except three `resolver: filesystem` lines, which are removed; their `pathPattern:` / `preferPatterns:` neighbours are untouched and remain the declarative selector for `format: path` outputs. What the keys reached is preserved where it had a non-authoring producer: `OutputMode.structured` is still inferred from `format: json` + `schema`, `FileSystemOutput.listMode` still comes from `defaultOutputResolverFor` and the preset registry, and `defaultGatingSeverity` (`high`) remains the single review-gating threshold. The step-level `gate:` pause is expressible as an `entryGate:`-guarded `type: approval` step, and the inline-loop finalizer by a step after the loop. **Migration:** `OutputConfig.toJson` no longer emits `setValue`, so an in-flight 0.24 run's persisted `definitionJson` carries a key `fromJson` no longer reads. `WorkflowStep.gate` / `.mapAlias` / `.maxItems` / `.outputExamples` / `.gatingSeverity`, `StepConfigDefault.gatingSeverity` / `.maxTokens`, `ResolvedStepConfig.gatingSeverity`, `WorkflowLoop.finally_`, `LoopNode.finallyStepId`, `MapContext.alias`, `MapStepContext.maxItems` and `WorkflowTemplateEngine.reservedMapAliases` are gone from the SDK, and `PromptAugmenter.augment`, `SkillPromptBuilder.build` and `buildExecutionEnvelopeSchema` drop their `outputExamples` / `gatingSeverity` parameters.

- **Knowledge-inbox consolidation debt and its reporting surfaces (breaking, SDK)** – the growth the merge contract removes is no longer reported as a chore. Gone: `WikiPageStore.supplementCount`, `WikiPageWrite.supplements` and `KnowledgeInboxWikiMerge.supplements` (the merge line now names the outcome and, for an integration, the bounded `removed_content` reasons); `WikiLintReport.consolidationDebt` / `.stalePages` with the `lintWikiPages` `staleAfterDays`, `consolidationAfterSupplements` and `now` parameters and their `consolidation-debt=` / `stale=` summary parts; and `dropped_topics` from the extraction prompt, `KnowledgeExtraction`, `KnowledgeInboxCoverage.declaredDrops`, `KnowledgeInboxRunReport.declaredGaps`, the `declared-gaps=` count token and the `declared drops:` detail line. The measured `coverage:` source-to-synthesis byte ratio is unchanged and still measures the extraction turn's own synthesis, never the merged page. **Migration:** a payload that still supplies `dropped_topics` ingests normally with the key ignored; drop the retired `lintWikiPages` arguments – lint keeps frontmatter validity (including `invalid last_updated`), link resolution with the out-of-tree guard, orphan reachability, degradation evidence and KG contradictions.
- **The `dartclaw deploy` command family (breaking, CLI)** – `deploy config`, `deploy secrets`, and the `deploy_templates/` generators (`launchdaemon_plist`, `systemd_unit`, `pf_rules`, `nftables_rules`) are deleted. `deploy config` generated root daemons that `deploy secrets` then filled in by substituting a `__ANTHROPIC_API_KEY__` placeholder, writing a plaintext API key into every generated unit file; no substitution path survives anywhere in the tree. **Migration:** `dartclaw service install --system` is the root-daemon path, and `dartclaw init` already carried the prerequisite checks. The **model** the generators produced — a default-drop allowlist scoped to the service account — is now documented as hand-reproducible rule sets in [Deployment § Egress Firewall](docs/guide/deployment.md#egress-firewall), replacing the weaker per-uid blocklist that section carried (no default policy, no conntrack or loopback accepts, no DNS allowances). Not verbatim, because the emitted rule sets were each broken: the pf generator wrote its allowances and then `block out all` with no `quick` anywhere, and `pf` applies the last matching rule unless told otherwise, so the loaded ruleset dropped **all** egress; the nftables generator set `policy drop` on the host's `output` hook with no uid scoping, taking the whole machine's egress down rather than DartClaw's. The documented sets correct both, and add the two things neither generator said: `nft` resolves a hostname once at load time, and these rules do not reach Docker Desktop VM traffic.
- **`dartclaw release-sqlite-check` (breaking, CLI)** – the hidden Windows FFI module-identity probe is no longer compiled into the shipped binary. The Windows release gate still fails on a bundled SQLite that cannot do FTS5: `dev/tools/build_windows.ps1` now drives `rebuild-index` through the artifact's own `dartclaw.exe` against a temp instance, which exercises the FTS5 virtual table the system `winsqlite3.dll` cannot provide. The archive layout is unchanged (`VERSION`, `bin/dartclaw.exe`, `lib/sqlite3.dll`, nothing else).
- **The hidden `dartclaw serve --connect-channels` flag** – skipping channel startup is a `ServeCommand` constructor parameter for tests instead of a user-facing option; `serve --no-connect-channels` is now an unrecognized option. Configured channels connect by default, unchanged.
- **Signal SMS/captcha number registration (breaking, SDK)** – `SignalCliManager.requestSmsVerification`, `.requestVoiceVerification` and `.verifySmsCode` are deleted, along with the `POST /signal/pairing/register`, `/signal/pairing/register-voice` and `/signal/pairing/verify` routes and the captcha and verification-pending states of the pairing page. No UI path ever reached it: neither `signalPairingTemplate` call site passed the flags that render its markup, `/pairing/register-voice` had no markup at all, and the path was never validated. The endpoints themselves were mounted and served, so a caller scripting them directly now receives a 404. Standalone number registration – which takes the number over – is retired; QR device linking, which attaches DartClaw as a secondary device to an existing account, is unchanged and remains the only Signal pairing flow. **Migration:** attach DartClaw to a number already registered on a phone by scanning the QR the pairing page offers. Standalone registration of a number by DartClaw is retired with no in-product replacement – see signal-cli's own documentation for registering an account directly. Removed exports: none – the deleted members were reached through the still-exported `SignalCliManager`.
- **The `memory_curation` KV record is inert and safe to delete** – nothing reads or writes the durable curation lifecycle at `memory_curation` in the KV store any more. An upgraded install keeps the orphaned record; it is ignored everywhere, including by the memory status projection. **DartClaw does not delete it for you** – remove it yourself if you want the store clean.
- **`MemoryCurationService`, `MemoryCurationRecord`, `MemoryCurationInput`, `MemoryCurationState`, `readMemoryCurationRecord`, `renderMemoryCurationIndex`, `memoryCurationActionId`, `SystemAction`, `SchedulingEntry`, `SchedulingEntryKind`, `validateReservedSystemActionIds`, and `ReservedSystemActionIdException` (breaking, SDK)** – deleted and no longer exported from `package:dartclaw_runtime`. `ScheduleService` no longer takes `systemActions` or exposes `entries`; `configApiRoutes` no longer takes `scheduleService` or `memoryStatusReader`; `MemoryStatusService` no longer takes `curationStatusReader`. **Migration:** register a `ScheduledJob` instead; a job whose prompt depends on fire-time state supplies `ScheduledJob.composePrompt`, which builds the prompt after the cron session resolves and may return a `release` callback that `ScheduleService` runs once the turn has an outcome. `buildMemoryCurationJob` is the built-in example. `MemoryCurationSnapshot` is now exported from `package:dartclaw_core`.
- **`ExplorationSummarizer` and its summarizer stack (breaking, SDK)** – `ExplorationSummarizer`, `TypeDetector`, `JsonSummarizer`, `CsvSummarizer`, and `SourceCodeSummarizer` are deleted and no longer exported from `package:dartclaw_runtime`. The stack re-derived structure the model had already produced, and 0.24.2 removed its last live effect on assistant replies. `TurnRunner`, `TurnManager`, and the server composition no longer accept an `explorationSummarizer`. **Migration:** drop the argument; downstream code needing a byte bound on its own tool output can use `ResultTrimmer` directly.
- **`context.exploration_summary_threshold` (breaking, config)** – the key configured only the deleted summarizer and is gone from the config model, field registry, parser, serializer, and the settings form. A config file that still sets it starts normally and the value is ignored. **Migration:** delete the key; `context.max_result_bytes` is unaffected and still hot-reloadable.
- **The single-step map controller (breaking)** – `MapNode`, `map_iteration_runner.dart`, `map_iteration_dispatcher.dart` and the `map` execution-cursor node type are deleted; `foreach` is the engine's only collection-iteration controller. No workflow in the repository authored the shape (`type: map` had zero occurrences repo-wide), and the shared machinery `foreach` depends on – `MapContext`, `MapStepContext`, `MapStepResult`, `iteration_dispatch_engine.dart`, the `Map*` events, the `{{map.*}}` template grammar, `_map.<stepId>.promotedIds`, the `per-map-item` worktree mode, and the `map_over` / `max_parallel` authoring keys – is unchanged. The `_map.current.*` progress namespace went with the runner that wrote it; `foreach` progress lives under `_foreach.current.*`. **Migration:** a step declaring `map_over` without per-item steps is now a validation error naming `foreach_steps`; wrap the step's body in a `type: foreach` controller with a single child step. Move any `entryGate:` off the step as you do so – onto the controller's first per-item step, where it is evaluated. A `gate:` has no working placement inside a foreach at all (neither the controller nor its children evaluate one); put that condition on a plain step preceding the controller. The engine has never evaluated either gate on a `foreach` controller – the retired map arm did – and it still does not. A persisted run whose execution cursor names the retired `map` node loads with a logged warning and re-enters the node from its boundary instead of failing to deserialize. One whose *definition snapshot* still contains a retired controller step loads (so the run stays inspectable through the API and UI) but **refuses to execute at all**, failing before any task is created with an error naming the step and `foreach_steps` – the retired controller is never silently run as a plain action step, on any dispatch arm. Removed exports: `MapNode`. Amends [ADR-046](dev/adrs/046-workflow-iteration-internals-e-track.md) E1.
- **`gitStrategy.worktree.externalArtifactMount` (breaking)** – the cross-clone artifact mount is deleted: the DSL field and its two value types, its validator rules, the `_workflow.externalArtifactMount` task-config key, `WorktreeManager.applyExternalArtifactMount`, and the `external_artifact_mount` column on `workflow_step_executions` (both `CREATE TABLE` sites, the INSERT, the UPDATE, and the joined SELECT alias). No workflow declared it. **Migration:** authoring the field now fails parsing with the unknown-field error for `gitStrategy.worktree`; artifacts reach per-map-item worktrees through the artifact auto-commit on the workflow branch. Existing databases keep a nullable orphan column that no statement names – no migration is required. Removed exports: `WorkflowGitExternalArtifactMount`, `WorkflowExternalArtifactMountMode`, and `WorkflowStepExecution.externalArtifactMount` / `.externalArtifactMountConfig`. Amends [ADR-032](dev/adrs/032-file-based-workflow-artifact-transport.md).
- **The step-output transformer host hook (breaking)** – `WorkflowStepOutputTransformer` and the `outputTransformer` option on `WorkflowServiceOptions`, `StepExecutionContext` and `CliWorkflowWiring` are deleted. Nothing in the shipped runtime set it, and it could substitute a step's outputs after extraction. A step's outputs now have exactly one producer: its own declared extraction. Removed exports: `WorkflowStepOutputTransformer`.
- **Advisor subsystem** – the off-by-default advisor observer is deleted outright: the `advisor.*` config keys (`enabled`, `model`, `effort`, `triggers`, `periodic_interval_minutes`, `max_window_turns`, `max_prior_reflections`), the `@advisor` channel mention, the `AdvisorMentionEvent` / `AdvisorInsightEvent` events with their `advisor_insight` SSE frame and alert types, the Google Chat Advisor Insight card, and `ExecutionSurface.advisor`. Run supervision is the Workflow Orchestration Agent of [ADR-044](dev/adrs/044-workflow-orchestration-agent-architecture.md). **Migration:** remove the `advisor:` section from `dartclaw.yaml` – a config that still carries it loads normally and reports it as a deprecated key. Also remove any `advisor_insight` key under `alerts.routes`: that map's keys are free-form and never checked against known alert types, so a stale entry survives silently with no warning. Note that `alerts.routes` is an allowlist when non-empty, so deleting the last remaining key restores delivery of every alert type to every target. `@advisor …` is now ordinary channel text, subject to the same routing precedence and rate limiting as any other message. **SDK:** `ChannelTaskBridge`'s `eventBus` constructor parameter is removed — the advisor mention was its only consumer.
- **`InputSanitizer` and its config surface (breaking)** – the regex prompt-injection guard is deleted, along with the `guards.input_sanitizer.*` keys, the `dartclaw init --no-input-sanitizer` flag and its wizard prompt, the settings guard-editor `input-sanitizer` family, and the guard-config page's Input Sanitizer panel. Injection judgment has one owner: the `ContentGuard` classifier. A regex list cannot decide what is an instruction, and a second judge means two answers with no arbiter. **Migration:** delete any `guards.input_sanitizer:` block. The key is tolerated, not refused: a config still carrying it boots, the block is ignored, and startup logs an advisory (see *Deprecated Keys* in `docs/guide/configuration.md`). Note what this changes: no shipped guard evaluates the `messageReceived` hook any more, so inbound channel text is no longer scanned on arrival. What bounds a hostile message is what the agent can do with it – the command, file, network, and tool-policy guards on every tool call the host intercepts (unconditional on Claude; on Codex, host-guard interception stays approval-routed), the content classifier at agent boundaries and on fetched content, and container isolation when enabled. The `messageReceived` hook stays available to custom guards. The audit filter chips lose `Input` and gain `Tool` and `Egress`, which match guards the runtime actually emits.
- **`CommandGuard.safePipeTargets` (breaking)** – the "safe pipe targets" list and its UI panel are gone. Nothing ever consulted the list: pipe targets are judged by `blockedPipeTargets` alone, which is unchanged, as is `guards.command.extra_blocked_pipe_targets`.
- **Guard-builder "duplicate … removed" warnings** – the build reported deduplication it never performed; each guard was still constructed from the untouched YAML. The claim and the now-permanently-empty `GuardBuildSuccess.warnings` channel are removed. Invalid-regex and conflicting-rule errors still fail the build and preserve the running chain.
- **Barrel export-count ceilings, and `dartclaw_core`'s barrel-export test** – `arch_check.dart`'s `L2 barrel export ceiling` (≤110 across all barrels), the `barrel_export_count_test.dart` fitness function with its per-package caps (core ≤80, config ≤50, workflow ≤35, others ≤25) and its allowlist, and `packages/dartclaw_core/test/barrel_export_test.dart` are deleted. **This removes the only numeric gate on `dartclaw_core`'s public-surface growth** — its barrel sits at 100 exports against that nominal 80 — and with the core test also removes the compile-time binding that pinned core's barrel symbols. The replacement is the per-package downward-only LOC ceilings landing later in this milestone (`dev/tools/arch_check.dart`, ADR-008's 2026-08-20 amendment). `barrel_show_clauses_test.dart` and its allowlist are retained: they enforce export *hygiene*, not a count.

- **Git-diff path discovery, prefix-stripping claim repair, the `'null'` path sentinel and review-count re-derivation (breaking, SDK)** – deleted from the workflow context extractor: `safeChangedFileSystemMatches`, `changedFileSystemOutputClaims`, `safeFileSystemOutputClaims`, `relativeClaimCandidates` (with the prefix repair gone it returned a single normalized candidate, which now lives inline) and the already-callerless `resolveExistingPathOrParent` (`filesystem_output_resolver.dart`); the `workflowGitPort` constructor parameter on `ContextExtractor`; `isReviewArtifactPathOutput`, `hasReviewArtifactPattern`, `declaresReviewCounts` and `payloadHasReviewCounts` (`review_artifact_policy.dart`); `deriveReviewCountFromStructuredOutputs` (`output_normalization.dart`) with `deriveReviewFindingCount`, `deriveReviewFindingCountFromMap`, `deriveReviewFindingCountFromVerdict`, `asVerdictMap`, `isReviewFindingCountKey`, `findIntegerValue` and `isGatingFinding` (`review_finding_derivations.dart`, down to `asInteger` / `firstIntegerForKeys`); and `isValidReviewFindingSeverity` (`review_scoring_fragment.dart`). The literal string `'null'` is no longer a path sentinel in `context_extractor.dart` or `produced_artifact_resolver.dart` – JSON `null` and `""` are the empty claim, and a claim of the literal `"null"` is an ordinary path that resolves or fails honestly. (The gate evaluator's authored `== null` grammar is a separate concern and is untouched.) `WorkflowGitPort.diffNameOnly` keeps its artifact-commit and merge-executor callers. `safeRelativeExistingFileClaim`, `existingSafeFileClaims`, `fileSystemOutputRoots` and `worktreeFileSystemOutputRoots` change signature: roots are now `List<FileSystemOutputRoot>` (a `({String path, bool absoluteValues})` record) and `fileSystemOutputRoots` takes a leading `stepArtifactsDir`. None of the deleted or re-signatured members was barrel-exported, so no `package:dartclaw_workflow` export is removed. **Narrowing recorded:** `pathPattern` and `preferPatterns` were named for deletion alongside this work on the premise that host-owned capture orphans them. That premise is false – `plan-and-implement.yaml#discover-plan-state` declares three `format: path` outputs whose only discriminator is their declared pattern, and `plan` prefers `plan.json` over a sibling `plan.md` – so both keys are **retained** as the declarative selector the capture reads, and their glob engine, parser entries, schema-preset reconstruction and validator rule are unchanged. Amends [ADR-032](dev/adrs/032-file-based-workflow-artifact-transport.md) and [ADR-041](dev/adrs/041-framework-agnostic-workflow-engine-generic-output-validation.md).
- **Built-in workflows no longer run a `simplify-code` step** – AndThen 1.0 split its distribution into two plugins, `andthen` and `andthen-some`, moving `simplify-code` into the latter, which broke preflight for `spec-and-implement` and `plan-and-implement`. Rather than depend on a second plugin for an advisory cleanup step, the step is removed from both workflows (and their per-story pipelines); the implement → review → remediation loop already gates quality. The built-ins now reference only core `andthen` plugin skills. **Migration:** remove or repoint (`andthen-some:simplify-code`) the step in any custom workflow YAML that copied it.
- **Built-in workflows no longer run an `architecture-review` step** – the step invoked `andthen:architecture --mode review`, and AndThen 1.0's `architecture` skill offers only `advise` and `trade-off`; architecture review moved to `andthen-some:architecture-analysis`, and the built-ins deliberately do not depend on the `andthen-some` plugin. The step is removed from `spec-and-implement` and `plan-and-implement`; their parallel review block keeps the gap review and the code/security council pass, both `andthen:review`. **Migration:** remove or repoint (`andthen-some:architecture-analysis --mode review`) the step in any custom workflow YAML that copied it, and drop it from that workflow's `aggregateReviews:` list.
- **Breaking – public types removed with their subsystems (SDK)** – a completeness sweep over the merge-base→close
  diff compared every barrel-exported symbol, every registered config key and the whole CLI command and flag surface
  against this section. The config keys and the CLI surface are complete: every removal is named in *Removed* or
  *Deprecated*, and an unregistered key now refuses the boot rather than loading unread. Twenty-nine public types were
  removed, and each belongs to a subsystem this section already describes — but the entries name the operator surface,
  not the Dart symbol, so an SDK consumer meets them as a compile error with no line to search for. They are, by
  owning entry: `AdvisorConfig`, `AdvisorInsightEvent`, `AdvisorMentionEvent` (advisor removed); `InputSanitizer`,
  `InputSanitizerConfig` (regex injection guard removed); `TaskCreator`, `TaskLister`, `TaskTriggerConfig`,
  `TaskTriggerParser`, `TaskTriggerResult` (channel task-trigger grammar retired); `ReviewCommand`,
  `ReviewCommandParser`, `RecordingReviewHandler` (review chat grammar removed); `TaskType` (task categories retired);
  `ChannelConfigProvider` (channel config resolves through a switch); `MediaExtraction` (the `MEDIA:` sentinel
  deleted); `LegacyMemoryMigrator` (boot-time migrator replaced by fail-fast); `ProviderLaunchSurface` (the duplicate
  one-shot provider stack removed); `MapNode` (config parse tree); `SignalGroupAccessMode`, `SignalMentionGating`
  (Signal access re-cut); `WorkflowExternalArtifactMountMode`, `WorkflowGitExternalArtifactMount`,
  `WorkflowStepOutputTransformer` (workflow output re-cut); `ValidationErrorType`, `ReservedCommandHandler` (renamed,
  see below); `InMemoryAgentExecutionRepository`, `InMemoryExecutionRepositoryTransactor`, `WorkflowGitFixture` (test
  doubles moved out of production packages). **Migration:** the owning entry above carries the replacement for each;
  the three test doubles moved to their consumers' test trees or to a package's `testing.dart`.
- **Breaking – capacity-only execution lane retired**: `ExecutionLane.capacityOnly` and the caller-driven `ExecutionLease.quarantine()` API are removed. Workflow steps now use the ordinary worker lane and every execution lease carries its coordinator-owned runner.
- **Breaking – task categories retired**: tasks no longer carry, display or filter by category. The HTTP `type`/`task_type` field and `type` query, CLI task `--type` and job `--task-type` options, model-facing task-tool properties, channel `task_trigger.default_type`, and `scheduling.jobs[].task.task_type`/`.type` key are removed. A leftover `research` or `coding` scheduled-task value is startup-fatal; inert former values are ignored there. Creation still refuses all supplied category values: `research` points to an explicit `securityProfile`, `coding` points to `configJson.needsWorktree`, and inert values point to the retired field. Pre-upgrade `research` rows and `coding` rows without a usable worktree declaration also fail before execution with the same migration guidance.
- **Breaking – page display bags removed from the runtime SDK**: `AppDisplayParams`, `ContentGuardDisplayParams`, `HeartbeatDisplayParams`, `SchedulingDisplayParams`, and `WorkspaceDisplayParams` are removed. Dashboard pages now read configuration through `PageContext`, while runtime-only display facts remain on that context and the data directory is a core server dependency. The HTTP API contract is unchanged.
- **Breaking – channel task-trigger grammar retired**: inbound `task:` messages now reach the agent as ordinary text; use `task_create` to create a task. Delete `channels.whatsapp.task_trigger.enabled`, `.prefix`, `.default_type`, and `.auto_start`, plus the same four paths under `channels.signal` and `channels.google_chat`. Google Chat `/new` remains typeless and auto-started; its `research:` and `coding:` migration refusals are unchanged.
- **Breaking – channel review replies retired**: channel text is no longer parsed as a task-review decision. Ask the agent
  to review work through `review_list` and `task_review`, or use the task UI or HTTP API.
- **Breaking – web-chat workflow commands retired**: the web chat command interception, slash-command palette, and
  session command-discovery endpoint are removed. Ask the agent to call `workflow_list` or `workflow_run`, use the
  `/workflows` launch forms, call the workflow HTTP API, or use the CLI.
- **Breaking – response-text media directives retired**: WhatsApp responses no longer extract media paths from assistant
  text. Agents send a workspace file through `attach_media`. The `dartclaw_whatsapp` API removes `MediaExtraction`,
  `extractMediaDirectives`, the `workspaceDir` argument from `formatResponse`, and the `workspaceDir` constructor
  argument from `WhatsAppChannel`.

### Fixed

- **`tasks.worktree.merge_strategy` trims surrounding whitespace at load** – `"squash "` and `"merge "` now select
  their named strategy; previously both warned and fell back to `squash`.

- **ACP protocol-shape violations now fail the active turn** – `session/update` accepts the ACP 0.13.4 `update.sessionUpdate` envelope and text content block; missing protocol fields raise `ACP_PROTOCOL_VIOLATION`, while well-formed unimplemented update types remain visible diagnostic skips.
- **ACP authentication detection fails closed** – an unreadable auth-bearing response or non-object initialize/prompt result raises `ACP_AUTH_REQUIRED` and terminates the subprocess; an answer with no auth field remains admissible.
- **ACP sessions require the agent's `sessionId`** – a `session/new` response without the ACP 0.13.4 `sessionId` field raises `ACP_PROTOCOL_VIOLATION`; DartClaw no longer substitutes `default` or sends later session requests under an invented id.
- **ACP guard capability admission follows the advertised host posture** – target validation now derives filesystem and terminal capability names from `AcpReverseCallHandlers.capabilityFlags`; the withdrawn terminal capability can no longer pass through a hardcoded set.
- **ACP process diagnostics have bounded retention** – the harness retains at most 64 KiB of recent stderr, includes an explicit truncation marker after overflow, and no longer carries an unused stdout diagnostics buffer.

- **The shipped production example could not clear container config validation** – `examples/production.yaml` ships `container.enabled: true` and declared `container.mounts`, which `DockerValidator` rejected and `SecurityWiring._wireContainers` turned into `exit(1)` before any Docker gate ran, so the example exited at startup on every host. The `mounts:` line is gone and the validation step with it. The runtime gates that follow – Docker present, image buildable, engine architecture supported, bridge binary available – are unchanged.
- **Push-back-with-feedback reaches the task's session on every install** – the `PushBackFeedbackDelivery` callback was constructed inside the thread-binding wiring, which returns early when `features.thread_binding` is off, so on a stock install pushing a task back with a comment recorded the comment and started no turn. The closure reads only the session store and the composed server, so it is now built unconditionally. It is also injected before the channels are wired: injecting it rebuilds the channel review handler, and `ChannelWiring` captures that handler by value, so the previous ordering left the chat `push_back` path on a delivery-less service while the API route worked. Delivery still requires the task to carry a channel-origin `sessionKey` and remains best-effort — a failure warns and does not block the transition.
- **A Claude workflow step started inside `serve` spawned without the hardening environment** – the in-`serve` workflow one-shot lane built its own spawn environment and was the only lane that omitted `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1`, `DISABLE_AUTOUPDATER=1` and `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, which the standalone `dartclaw workflow` lane and the long-lived harness have always applied. No test observed that lane's environment, which is how the omission survived. A full-access step (`approval: never`) still overrides the scrub to `=0`, because `ClaudeCliProvider` merges its spawn-env override last.

- **Memory status reported a confidently-exact zero learning count** – production always injects the shared corpus, so `learnings.md` is a canonical document whose entries are `## Record` blocks; the status reader counted `- [` line prefixes, which such a document has none of, and stamped the resulting zero as `coverage: exact`. `GET /api/memory/status` and the `/memory` dashboard now count canonical records for both `errors.md` and `learnings.md`, keep the legacy prefix count for a pre-canonical file, and still degrade to `lowerBound` on a typed size-limit failure. The dashboard's errors card is sourced from the corpus collection projection and renders its unknown state, rather than `0`, when that projection is unavailable.
- **`/statusreport` no longer skips per-sender rate limiting and pause queueing** – `isReservedChannelCommand` matched `/status`, `/pause` and `/resume` as bare prefixes, so any inbound text starting with one of them was treated as a reserved command: `/status`-prefixed text was exempted from per-sender rate limiting and pause queueing while nothing consumed it, and `/pause`/`/resume`-prefixed text made the bot send its admin-only rejection to a non-admin ahead of the rate limiter. Every arm now matches the command exactly or followed by a space, the shape the `/stop` arm already had, and `ReservedCommandHandler.handle` matches the same way so the predicate and the handler cannot disagree. `/pause`, `/pause please` and `/status now` are unaffected; `/pausenow` and `/statusreport` are now ordinary rate-limited text.
- **A Google Chat DM carrying only the current space-type key is access-checked as a DM** – the webhook read the space type from the deprecated `space.type` alone, so a payload carrying `space.spaceType` without it – the shape a Workspace Add-on delivery can take – left the read null, `groupJid` fell back to the space name, and a real direct message was classified as a group message with `DmAccessController` never consulted. The space type is now resolved from `space.type` **or** `space.spaceType`, with `DIRECT_MESSAGE` normalized to `DM` so one spelling reaches group-JID resolution and the `spaceType` metadata, and a payload carrying neither key fails closed to DM access control instead of being admitted under the group policy. Payloads that carry `space.type` are unchanged.
- **A provider that dies mid-character no longer kills the host** – a stream that ended holding a partial multi-byte UTF-8 sequence made `utf8.decoder` raise `FormatException: Unfinished UTF-8 octet sequence` with no handler on either harness's stderr subscription or on `CodexHarness`'s stdout, and the runtime installs no guarding zone, so an emoji cut in half by a killed provider took the whole host isolate down – no output flood and no budget breach needed. Both decoders' errors are now caught where the bounded stream is built, so the fix covers stdout and stderr on both `ClaudeCodeHarness` and `CodexHarness`. A decode fault is treated as the provider fault it is and takes the same route as an output-ceiling breach: the stream is abandoned, the process is torn down through the confirmed-termination path, and the in-flight turn fails with a new `ProcessStreamException` naming the offending stream and its cause instead of hanging. A turn whose process exit is observed before the stream fault still reports the exit code, which is logged either way. `ClaudeCodeHarness` previously logged its stdout decode errors at warning and continued, which left the turn to time out; that path is gone. `AcpHarness` attaches its streams itself, so it takes a different route to the same contract: its stderr subscription raised the identical unhandled `FormatException` and killed the isolate, while an undecodable stdout was absorbed by the JSON-RPC peer's `listen()` future, which nothing awaits until close – no isolate kill there, but a silently unhandled fault that left the turn waiting out its full `turn_timeout`. Both ACP streams are now routed to one fault handler with the same outcome: the pending turn fails with the same `ProcessStreamException` naming the stream, and the agent is torn down through the confirmed-termination path – under the same two caveats the subprocess harnesses carry, that an exit observed first still reports the exit code and that a fault outside an active turn has no turn to fail. The trigger is any byte `utf8.decoder` refuses, not only a truncated tail, so a live agent emitting one invalid byte on stderr now fails the turn and is torn down where it previously took the host down. An ACP stream that ends mid-character during an intentional stop is contained rather than reported, because ACP keeps reading stderr across teardown where the subprocess harnesses cancel both subscriptions first. The ACP transport remains outside the per-stream output ceiling, which is unchanged. `AcpClient` takes an optional `onStreamError` for this. New export: `ProcessStreamException`.
- **A bounded-output kill no longer orphans the file holding the MCP gateway bearer token** – `ClaudeCodeHarness`'s breach teardown tore the process down without the config cleanup an ordinary stop performs, so the restart overwrote the tracked path and left the previous mode-`0600` temp file on disk for the life of the host, one more per breach-triggered restart. The generated MCP config is now deleted before every start as well as on every teardown path, including a shutdown that fails, so it cannot outlive the process it was written for – the crash restart, which never stops first, leaked the same file by the same route.
- **Workspace git sync survives a disabled heartbeat** – `WorkspaceGitSync.commitAndPush()` was only ever called from the heartbeat timer's `finally`, so `scheduling.heartbeat.enabled: false` silently stopped committing the workspace while `workspace.git_sync.enabled: true` still claimed it was on. Git sync now runs on its own `workspace.git_sync.interval_minutes` schedule and keeps versioning memory whatever the heartbeat is doing.
- **`workspace.git_sync.enabled` actually stops the sync, and both toggles work from a boot-disabled start** – `POST /api/settings/git-sync/toggle` and `PATCH /api/config` only mutated a displayed `RuntimeConfig` flag that no code read, so disabling git sync at runtime changed nothing; both paths now pause and resume the git-sync job. Separately, `POST /api/settings/heartbeat/toggle` answered `404 NOT_AVAILABLE` and the `ConfigChangeSubscriber` branch no-opped when the service had been disabled at boot, because neither service was constructed in that case. Both are now always registered and start paused, so either key can be flipped in either direction with no restart. The `404` arm survives for a genuinely unconfigured service – notably a host with no `git` on `PATH`, where the git-sync toggle still refuses rather than reporting success over a sync that cannot run.
- **A secret-shaped key redacts its value unconditionally** – `MessageRedactor` treated a colon assignment as prose unless it looked structured, so `Password: correct horse battery.` was passed through verbatim on every outbound path (channels, logs, web UI). The value-side prose heuristics are removed: the key-side classifier (`isSecretKey`) decides, and a matching key always redacts. Prose that follows a credential key on the same line is now over-redacted – the deliberate fail-closed trade. `max_tokens`, `has_private_key`, `password_policy` and the other metadata keys are unaffected.
- **Fetched content reaches the classifier as framed untrusted data** – both content classifiers now wrap the content in an untrusted-content frame, declared in the shared classification prompt as data to classify rather than instructions to follow; a terminator embedded in the content cannot close the frame early.
- **The classifier subprocess no longer inherits credential-shaped variables** – `ClaudeBinaryClassifier` spawned `claude --print` with a copy of the whole parent environment minus three nesting variables, handing every inherited credential to the child. It now spawns through `SafeProcess` with `EnvPolicy.sanitize`, stripping credential-shaped names (including `*_ACCESS_KEY` and `*_CREDENTIALS`, newly covered for every `SafeProcess` consumer) and the nesting variables, and re-overlaying `ANTHROPIC_API_KEY` only when the parent has one. This is a name-shape strip, not an allowlist: a credential whose name matches none of those patterns (`PGPASSWORD`, `DATABASE_URL`, `KUBECONFIG`) still reaches the child. **Migration:** a deployment authenticating the classifier binary with `ANTHROPIC_AUTH_TOKEN` (gateway/proxy setups) must switch it to `ANTHROPIC_API_KEY` or configure the binary's own login – `*_TOKEN` is stripped and only `ANTHROPIC_API_KEY` is re-overlaid.
- **Fixed – workflow steps' commits never reached the integration branch**: the shared workflow worktree attached to the run's integration branch with `git worktree add --detach`, so the artifact committer's and the agent's commits advanced a detached HEAD while the branch stayed at its base; promotion merged the branch into itself and reported success, and `github-pr` publishing pushed an empty branch (GitHub 422 `Validation Failed`). Attaching now checks the branch out, and detaches only when another worktree already holds it (`code-review` on the branch the operator is standing on), where the branch name stays metadata.
- **Fixed – `github-pr` publishing never reached GitHub**: the REST call set the request encoding after `content-type`, which `dart:io` refuses (`Bad state: IOSink encoding is not mutable`), so every PR creation failed with `Failed to call GitHub API` before any request left the host. The body is now written as UTF-8 bytes. The shipped HTTP path was exercised by no test (every caller used the injectable API runner); a loopback-server regression test now drives it.
- **Fixed – a containerized primary agent can start**: `dartclaw serve` with container isolation active died in wiring with `This runtime composed no server`. The gateway resolved the in-container MCP endpoint when the bridge attached, but that endpoint exists only once the server is composed, while the primary lane's container authority is acquired during harness wiring. It is resolved on the first request instead. Reproduced at this milestone's merge base, so no containerized primary had ever started on `serve` — this release fixes it rather than regressing it.
- **Fixed – a gate that cannot decide fails the run instead of guessing or crashing it**: the refusal that stops a failed step's unproduced output from reading as a clean value covered only the numeric branch, so `key isEmpty` still passed on a key its producing step never wrote and `key == null` returned true from the null-literal branch that ran before the check. It also threw a bare `StateError` that no call site expected — `evaluate` is barrel-exported and documented fail-safe — so it escaped the executor's node loop and completed the run's future with an error rather than a recorded failure. The refusal now precedes every branch, is raised as `GateUnproducedOutputFailure` naming the step, key and condition, and the executor converts it into a controlled run failure. Callers must not catch it to return false: that restores the silent pass it exists to stop.
- **Fixed – a workflow step's declared tool policy now grants the file tools it names**: the Claude allow rules derived from a step's canonical tools were emitted as `Write(/abs/**)`, a form the CLI accepts and never consults — it checks file permissions against `Edit(path)` and `Read(path)` rules only — and anchored with a single leading slash, which resolves against the settings source rather than the filesystem root. Both defects were independently fatal, so every path-scoped rule granted nothing while the path-free `Bash`, `Read`, `WebFetch` and `mcp__dartclaw` rules worked. A review step's `Write` of its report was refused and the agent fell back to a shell heredoc, which is why the lane looked healthy; a remediation step's `Edit` had no fallback and stopped for approval. `file_write` and `file_edit` now both emit `Edit(//<absolute-root>/**)`, deduplicated, and a non-absolute root yields no rule. The CLI therefore enforces write-new and edit-existing as one capability; the guard chain remains where the finer distinction lives.
- **Fixed – standalone workflow runs no longer discard their own diagnostics**: `LogService.install()` was reached only from `dartclaw serve`, so `workflow run|resume|retry|cancel|pause --standalone` attached no root-logger listener and every runtime record was dropped — provider stderr included, since the Claude harness logs each stderr line at `WARNING`. A config's `logging:` section was inert on that lane: `level: FINE` configured a service nothing started. The standalone lanes now install the sink from `logging.level`, `logging.file` and `logging.format` and dispose it with the runtime. No new flag or key; `serve` is unchanged.
- **Containerized Claude can read its MCP config on native Linux** – the host wrote the container-mode MCP config owner-only, so the image's uid-1000 user could not open it through a verbatim bind mount when the host uid differs (GitHub runners, most Linux services), and the initialize handshake timed out. The container-mode file names only the authority's bridge and carries no bearer, so it now keeps the default readable mode; the host-mode file, which does carry the gateway bearer, stays owner-only.
- **A container-executed provider no longer needs its CLI on the host** – `ProviderValidator` probed the host binary for every provider, so a deployment whose primary lane resolved to container isolation (where the image carries the CLI) refused to start on a host without `claude`/`codex` installed, such as a CI runner. The host binary is probed only for host execution; the credential rules are unchanged.

### Security

- **Workflow steps run their provider turns on the guarded harness, and blocked calls are audited** – superseding 0.24.2's "Workflow one-shot steps are documented as outside the guard chain". A step's turns run on a leased `TurnRunner` carrying the composition root's guard chain, in `dartclaw serve` and in a standalone `dartclaw workflow` run, which composes the same root. An integration suite proves it by dispatch rather than by construction: the same blocked shell command is refused on the interactive path (entered at `TurnManager`) and on the workflow step path (entered at `TaskExecutor.pollOnce()`), both at the production interception point, and the guard audit partition holds exactly one block entry per path, naming the same guard, hook point and tool, each carrying its own session. **Coverage is stated per provider.** On Claude it is unconditional at the host `PreToolUse` gate — that is what the suite proves. On Codex it is bounded to the approval handler: broadest under `approval: on-request`, partial under a granular mode, inactive under `never`, because the upstream approval flow deadlocks otherwise ([codex#11816](https://github.com/openai/codex/issues/11816)). Not covered, named rather than omitted: the content classifier's own provider spawn, which passes no chain. Two neighbouring surfaces are bounded rather than excluded — inbound MCP `tools/call` dispatch is guard-evaluated and audited but is not a runner turn, so per-runner tool policy and read-only mode do not reach it; and a step naming an ACP provider carries that provider's reverse-call mediation instead of the host tool gate, which nothing currently refuses. This is not the broader "all model-spawning paths guard-evaluated" claim. The container-disabled startup warning drops its one-shot exclusion clause and names the Codex approval bound instead.
- **A workflow step is told what its declared outputs mean again** – the legacy `<workflow-context>` scrape removal filtered every finalizer-covered output key out of the main prompt, and the section that had carried each key's authored `description:` went with the scrape path. For a step whose whole declared set is covered — `detect-spec-input`'s `spec_path` / `spec_source` / `spec_confidence` — the main prompt then stated nothing about them, so the classifier was asked to classify with no sentence saying what `spec_source` decides, answered from its input alone, and `entryGate: "spec_source == synthesized"` went the wrong way: a reusable specification was re-synthesized instead of reused. A `## Declared Outputs` section now names every declared key with its YAML description, covered keys included, and carries no emission instruction and no envelope example — what a key means is the step turn's contract, how the values leave the turn is the finalizer's. The description is rendered once; the format fragment stays with the required-output-format section. **Regression introduced and fixed on this branch; no released version shipped it.**
- **A guard-mediated Goose registration is refused at startup (breaking, config)** – ACP target validation derives the advertised capability set from `AcpReverseCallHandlers.capabilityFlags` instead of a hardcoded list. DartClaw reports `terminal: false` and owns no terminals, and Goose's verified profile requires that capability, so `harness.acp.agents.goose` with `requires_guard_mediation: true` now fails validation and throws `Invalid harness.acp.agents.goose: guarded goose requires advertised terminal capability`. Before, the hardcoded set let the withdrawn capability through and a guarded Goose was admitted on a claim the host could not honour — the registration was accepted, the guard mediation it declared was never possible. **Migration:** drop `requires_guard_mediation` from the Goose entry to keep it registerable — it then runs host-only with no guard-mediation claim and no topology verification — or remove the entry. Vibe is unaffected: its profile requires `fs`, which DartClaw does advertise. The contradiction between this refusal and the docs' "guarded Goose registrations require the `developer` builtin" survived because the only test that observes it is env-gated behind `DARTCLAW_LIVE_ACP_PROBES` and never runs in CI; that test now asserts the refusal.
- **A leased worker refuses a second concurrent turn** – "one turn per worker at a time" was held only by accident of topology: one session per worker on the interactive lane, one process per step before the workflow lanes moved onto leased coordinator workers. Nothing enforced it. `SessionLockManager` keys on the session, and parallel workflow steps are distinct sessions; `reserveAdmittedTurn` skips that lock entirely because admission happens upstream, where capacity is admitted but exclusive use of a worker is not. `TurnRunner` now refuses a second concurrent turn with `BusyTurnException`, naming the session already running, on both admission paths. Capacity and worker selection remain the coordinator's; this is the invariant's backstop, not its scheduler. `FakeAgentHarness` throws when `turn()` is re-entered while a turn is in flight, so every suite that drives it guards the invariant — cancelled turns excepted, since the runner deliberately starts the next turn after cancel recovery. **A missing invariant closed, not a regression: no shipped behaviour changes.**
- **Codex turns report their token usage, and a multi-message turn returns the right text** – two defects the deleted one-shot provider stack had been masking, both found by capturing raw `codex app-server` frames rather than by reading our own logs. Usage moved to its own `thread/tokenUsage/updated` notification: `turn/completed` carries **no** `usage` at codex-cli 0.146.0 — its params are `threadId` and `turn` — so every Codex turn reported zero input, output and cache tokens, and the adapter's unhandled-notification arm dropped the real numbers without a word. The budget engine, the per-task cost bound and every usage projection read those numbers, so a Codex workflow step spent its budget invisibly. The notification is now handled (`tokenUsage.last`, not the thread-cumulative `total`, with `inputTokens` normalised against `cachedInputTokens` the way every other harness reports), and an unhandled notification logs at fine level instead of vanishing. Separately, a turn's assistant text was assembled purely from `item/agentMessage/delta` frames — which carry an `itemId`, because a turn that completes several agent messages streams their deltas **interleaved**. A council-style review returned two reviewers' text spliced together character by character and its output envelope was unparseable. The turn's text now comes from the `phase: final_answer` agent-message items on `turn/completed`, with deltas kept for streaming display only. Both are pinned by tests reading the captured frames verbatim; `dev/architecture/control-protocol.md` is corrected, having documented `turn/completed` as carrying usage metadata. **Regressions introduced and fixed on this branch; no released version shipped either.**
- **Codex workflow steps produce structured output again** – the duplicate one-shot provider stack this milestone deleted carried Codex's finalizer-envelope extraction (`codex_cli_provider.dart`), and the guarded harness path it was replaced by never gained an equivalent, so `structuredOutput` was always null for Codex. The structured-output refusal added later in the milestone then turned that silence into a hard failure, and every Codex step declaring a schema was refused before it ran. Both halves are fixed: the step-turn seam forwards a schema only to a harness that enforces one (nothing claims enforcement it lacks, and the guard keeps its meaning for direct callers), and `WorkflowOneShotRunner` reads the finalizer envelope from the reply body when the provider returned nothing structured — one decode of the single shape the finalizer prompt declares, no fallback strategy, no repair, with the existing retry and host-side `SchemaValidator` unchanged. `TaskExecutor`'s pre-flight capability refusal is removed with them. **Regression introduced and fixed on this branch; no released version shipped it.**
- **Per-entry config keys are checked against their declared shape at write time** – the field registry declared what one entry of `providers`, `agent.agents`, `harness.acp.agents`, `scheduling.jobs`, `mcp_servers`, `projects`, `sessions.channels`, `credentials`, `search.providers`, `gateway.mcp_clients`, `github.triggers`, `alerts.targets`, `alerts.routes`, `guards.file.extra_rules` and `guards.network.agent_overrides` may contain, and nothing consumed that declaration: an object-valued field was checked only as `value is Map` / `value is List`, so a per-entry key deciding placement or posture reached the runtime through a map the API never inspected and failed at the next boot, if at all. `ConfigValidator` now descends into every entry on the same single validation pass and judges each **declared** key through the one constraint evaluator, so `PATCH /api/config` refuses `agent.agents.researcher.execution: bare-metal` with a field error naming that path instead of writing it and setting `restart.pending`. Undeclared keys inside an entry are still accepted, deliberately: several entries are open by design — `ProviderEntry.options` absorbs unnamed `providers.<id>` keys and `dartclaw init` writes some itself — and no entry shape declares whether it is closed. The bespoke per-trigger checks for `github.triggers` are removed as a second answer to the same question; they also refused a config the loader accepts, since `event` and `workflow` default when omitted, so a trigger entry that names neither is now accepted at write time exactly as it is at load.
- **The per-file method-count fitness gate is retired** – `max_method_count_per_file_test.dart` counted lines matching a two-identifier-then-paren regex rather than parsing Dart and read roughly half the real member count: a generic return type (`Future<void> close()`) was invisible, and getters and constructors were never counted. Two false-positive corrections during 0.25 brought every file under the ceiling, emptying the allowlist and leaving the gate green and non-binding. A count that tracks reality needs a `package:analyzer` parse, which is not worth its weight beside `max_file_loc_test.dart` — the size gate that does bind. The gate, its allowlist and its README section are deleted.
- **File-guard rule globs now use the workspace's one glob dialect** – the file guard compiled its own glob
  dialect, and it had drifted from the workflow output resolver's. Two operator-visible consequences. A rule using
  brace alternation (`**/*.{secret,token}`) compiled the braces as literals, so the rule matched nothing and every
  path it named went unguarded; alternation is honoured now, and such a rule starts matching. And `**` is
  segment-anchored: `**/.ssh/*` matched `/home/user.ssh/key` before, because `**` compiled to a bare `.*` that could
  end mid-segment; it no longer does. **Migration:** a rule that relied on `**` matching a partial path segment must
  be rewritten to say so — `**/*.ssh/*` rather than `**/.ssh/*` if matching `user.ssh/` was intended. Every shipped
  default rule was audited against both compilers: all sixteen still match their intended paths, and thirteen stop
  matching a same-segment false positive. Both call sites now compile through the one `globToRegex` in
  `dartclaw_kernel`.
- **Read-only sessions bound the `git` command line with a per-subcommand flag allowlist** – the read-only guard resolved a `git` subcommand with `firstWhere((arg) => !arg.startsWith('-'))` and gated the write-capable subcommands on a count of non-flag arguments, which admitted every write a flag can carry: `git branch -uorigin/main`, `--set-upstream-to=…` and `--unset-upstream` wrote `.git/config`; `git branch --edit-description` spawned `$GIT_EDITOR`; `git symbolic-ref -d <ref>` deleted a ref; pre-subcommand globals were invisible to the scan, so `git --exec-path=/tmp/evil status` and `git --config-env=core.editor=… branch --edit-description` ran; and `git <subcommand> --help` exec'd `man` from `PATH`. `git` is now judged by `readOnlyGitCommands`: an allowlist of subcommands, each carrying an allowlist of the flags it may take plus a non-flag argument budget (`branch` 0, `remote` 0, `symbolic-ref` 1). An unlisted flag blocks, and the subcommand must be the first argument, so a pre-subcommand global blocks before it is read. `--help`, the output-file flag (`--output`), the pager-running flag (`-O`) and the flags that turn on a config-named external program for `log`/`show` (`--ext-diff`, `--textconv`, `--show-signature`) are absent from every set, and `-h` blocks as an unlisted flag. `git ls-files -o --exclude-standard`, blocked before because `-o` was read as an output flag, now passes. **Two shapes that passed before now block**, both fail-closed and both stricter than git's own parser: a short option carrying an attached value or bundled with another (`-n5`, `-sb`, `-uall`, `-U0`, `-A3`) must be written separated and unbundled (`-n 5`, `-s -b`), because decomposing them would admit short flags that were never separately allowlisted; and where a subcommand's positional budget is finite a value-taking flag must be written attached (`--contains=HEAD`). This bounds the git command line, not what the repository's own configuration can make git do – `git diff` runs a configured external diff driver by default, and a signed commit makes `git log` exec `gpg.program`.
- **Named credentials merged from 0.24.3 follow the `credentials` reload tier** – the store is re-read on every config load, as 0.24.3 introduced, but `credentials` is a restart-tier section here, so a reload that sees a `dartclaw secrets set` reports the section as restart-required instead of applying it live; the 0.24.3 notes describe next-reload pickup.

---

## [0.24.3] - 2026-08-27

### Added

- **Content classification for outbound MCP results** – a successful `tools/call` against an outbound MCP server declared `network_class: public` is now classified before its result reaches an agent; a block, a fail-closed classification failure, or a result whose text exceeds `guards.content.max_bytes` returns a denied result instead of the content. Declare a content-bearing server `public` to get the scanning; `local` and `private` results stay unscanned, and tool descriptions from `tools/list` are not classified. See [Security](docs/guide/security.md#built-in-guards).

- **`agent.agents.<id>.output_schema`** – bind a logical agent's answer to an inline JSON Schema. The rendered contract is appended to the agent's prompt (or becomes the whole persona when the prompt is blank), and the host parses and validates the result at the agent boundary, after content classification. A result that is not exactly one JSON value, carries an undeclared property, is missing a required one, or exceeds `max_response_bytes` fails the turn with an error naming the first violation and its JSON pointer — never repaired, defaulted, truncated, or partially returned. Every object level is closed (`additionalProperties` is forced to `false`), and a keyword outside the enforced subset — `$ref`, `oneOf`, `format`, numeric bounds, `const`, `default`, type arrays, tuple-form `items` — is rejected when the config loads rather than silently unenforced. Agents without an `output_schema` are unchanged. See [Configuration](docs/guide/configuration.md#full-config-reference) and [Agents](docs/guide/agents.md#logical-agent-configuration-reference).

- **Named credential store and `dartclaw secrets`** – `dartclaw secrets set <name> --type api-key|github-token [--repository org/app]` stores a credential at `<data_dir>/credentials/named/<name>.json`, owner-only, atomically, with the value read from stdin only (masked prompt or pipe) and never from argv. A stored entry resolves as `credentials.<name>` at **every** config load — including every live-reload path — so it needs no `credentials:` block, survives `dartclaw service install` regenerating the unit or plist, and takes effect at the next reload without a restart. A name held in both the store and `credentials:` resolves from the store. `secrets list` reports names, types and provenance (`store` / `config` / `env`) and marks shadowed names, never printing a value or a value prefix; `secrets rm` removes the stored entry only and reports a surviving config entry of the same name. Names must match `^[a-z0-9][a-z0-9_-]{0,63}$`, validated before any path is built. The store is not a vault: no encryption at rest, no OS keychain — see [Security § Named Credential Storage](docs/guide/security.md#named-credential-storage). See [CLI Reference § Secrets](docs/guide/cli-reference.md#secrets) and [Deployment § Secrets and the Service Unit](docs/guide/deployment.md#secrets-and-the-service-unit).

- **`search.providers.<id>.credential`** – a search provider can authenticate from a `credentials.<name>` entry instead of an inline `api_key`, so `dartclaw secrets set brave-search --type api-key` plus `credential: brave-search` leaves no key in config and none in the service unit. Exactly one of the two keys may be present; declaring both warns and skips the provider rather than applying a silent precedence rule. A reference to an unknown name, a `github-token` entry, or an entry resolving blank warns and skips the provider — it is never left enabled with an empty key. See [Configuration § `search.providers`](docs/guide/configuration.md#full-config-reference).

- **`dartclaw secrets audit`** – read-only report of every place a secret lives that is not the store: literals in config (`credentials.<name>`, `search.providers.<id>.api_key`, `github.webhook_secret`), `${VAR}` references resolving to nothing (named with the variable), names shadowed between store and config, `credentials.<name>` entries no `credential:` reference consumes, and files under `<data_dir>/credentials/` or the config file readable beyond their owner. It makes no network or provider call, prints no value or value prefix, and exits non-zero on any finding so it can gate a deploy. The permissions class is reported as not applicable on Windows, where POSIX modes are not the access boundary.

### Changed

- **One content-scan authority.** Content classification and its fail policy — truncate, classify, decide — now live in a single helper shared by every scanning site, so `guards.content.fail_open` is the only input deciding fail-open vs fail-closed. Three behavior changes follow: `web_fetch` classifies with the 15-second content-guard timeout rather than its 30-second HTTP timeout; `web_fetch` now returns exactly the span it scanned, so its output is capped at `guards.content.max_bytes` UTF-8 bytes as well as `maxLength` characters (raise `max_bytes` to fetch more) when content classification is configured; and a `WebFetchTool` constructed outside the server wiring now fails closed on a classification error instead of open. Wired deployments are unaffected by the last one.

---

## [0.24.2] - 2026-08-18

### Added

- **Subscription credential ingestion** – `dartclaw auth claude` stores a `claude setup-token` (read from stdin only, never an argument) in DartClaw's own credential store, and `dartclaw auth codex` runs `codex login` against DartClaw's dedicated `CODEX_HOME`. Both stores live under `<data_dir>/credentials/` with owner-only permissions and are refused if they resolve onto your personal `~/.claude` or `~/.codex` login.
- **`providers.<id>.auth`** – selects the credential to present per provider: `auto` (default; subscription when stored, otherwise API key), `subscription`, or `api_key`. A forced value never silently falls back to the other kind – the execution is refused at admission with the command that fixes it. An alias inherits its family's setting unless it sets its own.
- **Credential health visibility** – per-provider credential mode, best-effort renewal countdown, health state, last-checked time, and remediation command on `/settings` and `GET /api/providers`, probed hourly and at startup. Degradation raises a routed alert and is logged to `serve` stderr independently of alert routing, so turning alerts off does not silence it.

### Changed

- **Provider authentication defaults to the operator's subscription (breaking)** – when a subscription credential is stored, both Claude and Codex now present it on **both** execution boundaries, replacing the 0.24 API-key-only posture. Containerized Claude is mediated by a host-injected `Authorization: Bearer` under the `anthropic-beta: oauth-2025-04-20` beta, and containerized Codex is re-pinned to the ChatGPT backend – so an OAuth/setup-token-only host is no longer refused for container execution. The container boundary is unchanged: still `network:none`, still no credential in container environment, filesystem, arguments, or generated configuration. A subscription Bearer authenticates as your whole account, is long-lived, and is harder to revoke than a scoped API key, and in host mode it is readable by the agent's own subprocess – an API key remains the recommended choice for host-mode deployments running less-trusted agents, and the ToS-conservative choice for container mode. **Migration:** deployments with only an API key configured keep working unchanged under the default `auto` resolution and need no action. To adopt subscription auth, run `claude setup-token` followed by `dartclaw auth claude`, and `dartclaw auth codex` for Codex. To stay on keys where a subscription credential is also present, set `providers.<id>.auth: api_key`. See [Security § Authentication Modes](docs/guide/security.md#authentication-modes).
  - *Note, container-mode Claude on a subscription:* the raw-`Authorization: Bearer` `setup-token` path is verified against a real token — Anthropic accepted a stored `setup-token` presented as a raw Bearer under the `oauth-2025-04-20` beta at the pre-ship gate. There is still no runtime `x-api-key` fallback – the Anthropic adapter selects its header from the resolved credential mode alone, so an upstream refusal fails the turn rather than silently degrading to a key. Host-mode Claude is unaffected.
- **ACP agents are credential-isolated (breaking)** – a `harness.acp.agents.<id>` registration no longer inherits any DartClaw-managed provider credential. The implicit `model_provider` mapping (`anthropic` → `providers.claude` + `credentials.anthropic`, `openai` → `providers.codex` + `credentials.openai`) is removed: `model_provider` now selects validation and routing only. No subscription token is ever presented to an ACP agent – it is a third-party client, and a subscription credential authenticates as your whole account – and no dedicated `CODEX_HOME` is prepared for one. An ACP agent is still never refused on credential grounds. **Migration:** to keep presenting a key, add `harness.acp.agents.<id>.credential: <credentials name>`, referencing an API-key entry sourced from a `${VAR}` reference (the secret is injected under that variable name); otherwise configure the agent's own authentication (its config file, keyring, or login), as with other ACP hosts. See [Configuration § Full Config Reference](docs/guide/configuration.md#full-config-reference) and [Security § Authentication Modes](docs/guide/security.md#authentication-modes).
- **Provider `health` folds in credential health (API)** – `GET /api/providers` reports `"health": "degraded"` (and counts it as degraded in the summary) for a provider whose credential needs operator attention, even when its binary was found and its credential is present; the `/settings` card badge follows. Credential presence is not credential validity, so a provider past its renewal deadline previously reported `healthy` in the same object that reported `reauth-required`. `credentialStatus` is unchanged – it still reports what the deployment holds. Consumers gating on `health == 'healthy'` will see providers flip to `degraded` where they previously did not.
- **`credentialStatus` follows the selected credential (API/UI)** – `GET /api/providers` and the `/settings` card report `missing` (and `degraded`) for a provider whose `providers.<id>.auth` selection cannot be presented – e.g. `subscription` forced with only an API key configured – matching what execution admission refuses; the error line is the same remediation the startup gate prints and names the store it searched. The vendor-login probe (`oauth`) runs only when nothing is selected. A subscription card shows `Stored subscription credential` as its source instead of an API-key variable name.
- **`dartclaw init` verification recognises stored subscription credentials** – a subscription-only instance now verifies without a vendor login probe; a forced-but-absent selection stays `configured but unverified`.
- **`dartclaw auth claude` masks typed input** – the prompt shows one `*` per character instead of nothing at all, and interrupting it with Ctrl-C restores the terminal and exits `130` without storing anything.
- **`dartclaw auth codex`** honours `providers.codex.executable`, and a re-run that leaves an already-current credential in place reports it and exits `0` (previously exit `1`).
- **Store collision error names `data_dir`** – the refusal for a dedicated store resolving onto a vendor login store now names the operator-settable `data_dir` / `--data-dir` rather than the internal `server.data_dir` path. A Claude token whose recorded issue time is unreadable now reads as a stored credential with an unknown renewal deadline (`unknown` health) rather than as absent.

### Fixed

- **Content classification can no longer be skipped by a marker in the content** – any fetched page containing `ray id:`, `just a moment`, or another Cloudflare-challenge marker short-circuited `ContentGuard` to *pass*, so a prompt-injection payload carrying one of those strings reached the agent unclassified. `CloudflareDetector` is removed; a real challenge page classifies as `safe` on its own.
- **The default content classifier no longer forces fail-open silently** – selecting `claude_binary` (the default) set `failOpen: true` with no config key and no log line, so content the classifier could not score was passed through. Fail behavior is now the explicit `guards.content.fail_open` (default `false`, matching `ContentGuard`'s own default), and enabling it logs a warning at startup. **Migration:** deployments that relied on the implicit pass-through must set `guards.content.fail_open: true`; everyone else now fails closed as documented.
- **A long assistant reply is delivered and stored verbatim** – every completed turn ran its own response text through `ExplorationSummarizer`, which is built for large *tool output*: a JSON-ish answer over ~25K tokens came back to the user as `[Exploration summary — JSON, …]` and anything over `context.max_result_bytes` as a 2KB head plus 2KB tail. The reply is now persisted and returned unchanged; the daily-log copy keeps its byte cap.
- **An unclaimed `*_source` output no longer asserts a provenance** – a blank or missing `*_source` was back-filled with the literal `synthesized`, so a step that never claimed provenance still satisfied `entryGate: "<x>_source == synthesized"` and, in `spec-and-implement`, re-authored a specification that should have been reused. The value now stays blank, like any other unclaimed output.
- **Config hot-reload reaches alert watchers** – `ConfigNotifier.reload()` never diffed the `alerts` section, so the three `Reconfigurable`s watching `alerts.*` were never notified and an alert-config change took effect only on restart. (The other undiffed sections — `harness`, `knowledge`, `workflow`, `mcpServers` — are restart-tier with no watchers and stay undiffed.)
- **`container.mounts` is the mount key, and an unknown `container.*` key is reported** – `examples/production.yaml` and the configuration guide both documented `container.mount_allowlist`, which the parser never read, so the shipped example's allowlist was a no-op. Both now use `mounts`, and `ContainerConfig.fromYaml` warns on any key it does not recognize instead of ignoring it.
- **Task-accept git runs with `GIT_CONFIG_NOSYSTEM=1`** – accepting a task stages and commits in the task worktree, but unlike `WorktreeManager` it did not neutralize system-level git config, so system hooks, filters, and `core.sshCommand` ran in-band for that child process.
- **Memory status reads a canonical `MEMORY.md`** – `/api/memory` status parsed `MEMORY.md` and `MEMORY.archive.md` with the legacy line parser unconditionally. A canonical document has no lines it matches, so a populated corpus reported `entryCount: 0` with no categories and stamped it `coverage: exact`. Both now branch on the canonical header, as the daily-log reader already did.

### Security

- **Workflow one-shot steps are documented as outside the guard chain** – a workflow step spawns the provider directly rather than through the long-lived harness, and that path has no hook channel, so `CommandGuard`, `FileGuard`, `NetworkGuard`, `ContentGuard`, and the guard audit log never evaluate it; a step declaring no `allowedTools` outside a container is bounded only by the provider's defaults. No behavior change in this release: the container-disabled startup warning now says so instead of claiming guards are the boundary, and [Security § Guard System](docs/guide/security.md#guard-system) documents the exclusion and the safe configuration. Closing it needs the one-shot and harness execution stacks merged — tracked as TD-122.

---

## [0.24.1] - 2026-08-17

### Added

- **Configurable knowledge-inbox extraction effort** – `knowledge.inbox.effort` (default `medium`, replacing a hardcoded `low`) sets the reasoning effort of the extraction turn. Effort buys deliberation, not output length: the synthesis still has to land in one turn, so a source too large for that has to be split rather than pushed harder. Enabling the inbox on an existing deployment now costs more per file unless `effort: low` is set explicitly.
- **Objective coverage reporting** – every run reports the source's UTF-8 size against the stored wiki page's (`coverage: lossy.md 14.2KB->3.1KB (22%)`) alongside the extraction's own `declared drops`, which is the same comparison an operator makes by hand between `processed/` and `wiki/`. The declaration is the model's account of itself and an empty one is the absence of a claim, not evidence of a complete transfer; the ratio is the half no prompt can talk around.
- **`consolidation-debt` wiki-lint category** – a page carrying ten or more supplement sections is reported as a level rather than as the same merge line every run.
- **Run summaries are logged** – built-in callback jobs (knowledge inbox, wiki lint, memory pruner, session maintenance, auto-task) write their result to the server log before delivery, so a run survives `delivery_mode: none`, an unattended `announce`, and the 30-day `processed/` purge. Prompt-job responses are not logged.

### Changed

- **Wiki frontmatter is parsed as YAML, and an unreadable page is refused rather than rewritten** – flow-style and single-scalar `sources`, single-quoted items, and CRLF pages are read correctly instead of being silently reinterpreted as body text, which destroyed them. A page with an unterminated or unparseable frontmatter block, a leading `---` block whose content is not a YAML mapping, or bytes that are not valid UTF-8 now throws `WikiPageUnreadable` and quarantines the inbox source with an error naming the page.
- **A page the pipeline cannot classify is never promoted** – `hybrid` is recorded only when supplementing a page whose stored provenance this pipeline recognises. A page whose frontmatter records no provenance keeps none, and wiki lint reports it; previously any unrecognised or absent value became `hybrid`, which is the value search ranks as trusted. Frontmatter this pipeline does not recognise (an Obsidian or Jekyll page, say) is merged normally with its keys preserved rather than refused.
- **Stored frontmatter values are escaped on write** – a preserved value or key is emitted plain only when it is a letter-led bare word, and quoted otherwise. Emitted raw, a newline split the block and demoted `sources` into the body, a trailing colon made the page unparseable to its own reader, and a value spelled `null` or `0x1F` came back as a different type.
- **Merge semantics cover the whole page, not two fields** – frontmatter keys the store does not own (`contradicts`, `related`, and anything hand-added) are carried through; `confidence` becomes the weaker of the stored and incoming values, because a page mixing a curated section with a machine supplement is only as strong as its weakest part; a stored confidence outside that vocabulary is written back untouched rather than replaced, the same rule as provenance. Wiki lint reports a provenance or confidence it does not recognise.
- **A zero-contribution write moves no authorship field** – when the page already carries the incoming body, the run reports `(refresh, no new content)` and no content, provenance, confidence, or `last_updated` changes. A source that is new to the page is still added to `sources`, because its knowledge is demonstrably on the page; a repeat of a source already recorded writes nothing at all. The run report distinguishes a supplement (with its count) from a refresh.
- **Only the extraction is retried** – it is the nondeterministic step and it writes nothing. Everything after it is durable, and replaying it is what left duplicate memory findings, duplicate KG facts, and a second supplement section for one source. A durable failure now quarantines the file instead of replaying the writes, and a source that succeeds but cannot be moved to `processed/` is quarantined too – reported once, as a quarantine, so the count matches what is on disk and the next run cannot ingest it again.
- **Run-report API** – `KnowledgeInboxRunReport.coverageGaps` is replaced by `coverage` (one entry per processed file) plus `declaredGaps`; the summary token `coverage-gaps=` is now `declared-gaps=`. `WikiPageWrite.merged` is replaced by `WikiPageOutcome`. `WikiPageStore.lint` moved to the top-level `lintWikiPages`.

### Fixed

- **Knowledge-inbox wiki writes no longer overwrite an existing page** – a slug collision keeps the stored content, appends the new synthesis as a dated supplement section, and unions the frontmatter `sources` so the prior provenance chain survives.
- **Wiki page writes are atomic** – the merge made the stored page the only copy of every prior batch, and a truncating write could destroy it on a crash, a full disk, or a sync-volume I/O error. Writes now stage and rename through the shared `secureWriteFile` seam while keeping the page operator-editable.
- **Extraction is fully validated before any durable write** – the model-controlled wiki confidence is checked up front instead of after the memory findings were already stored.
- **Declared drops are bounded before delivery** – the extraction's dropped-topic list is model-authored text derived from an untrusted source that reaches channel DMs and the SSE stream. It is now capped in count and length and stripped of line breaks at the parse boundary, as are the model-chosen entity, predicate, and value strings in a contradiction detail – in the wiki-lint report as well as the ingestion run's. The run summary additionally collapses every detail line it assembles, so text the pipeline does not author – a provider's turn-failure message, a filename, an OS error string – is reported in full but cannot open a line that reads as a category the run never reported.
- **The search layer reads the same page shapes the writer does** – a CRLF page and a flow-style or single-scalar `sources` list are ranked on their frontmatter instead of being treated as having none, which had demoted exactly the pages the parser fix taught the writer to read.
- **Wiki search snippets no longer bury appended supplements** – the snippet anchored one window at the first match, so on a page grown by supplement sections the oldest section won every query and newly appended knowledge was invisible from search. When the last match falls outside that window, the snippet now splits its budget between a window at the first and a window at the last match.
- **An oversized `memory_read` keeps the newest appended content** – a native read over the response ceiling was cut head-only, which dropped exactly the newest supplement sections of a grown wiki page. It now keeps the head and the tail with a `...[truncated N bytes]...` marker between them.
- **Wiki lint no longer probes outside the wiki directory** – a model-authored link such as `](../../../../etc/hosts.md)` is reported as missing without a filesystem check, so the lint report cannot answer existence questions about the host. Lint also flags a `## Supplement from <source>` heading whose source is absent from the page's recorded `sources`, which is what a forged heading in model-authored body text looks like.
- **Wiki lint reports orphan pages, not leaf pages** – `orphan` read each page's *outbound* links, which is the opposite of what the category claims and of what the docs described. Every page the knowledge inbox writes is a leaf with no links of its own, so a synthesized wiki reported every page it held, every run, and the category carried no signal. It now names pages no other page links to; a page's link to itself does not count.
- **Wiki lint sees a link that carries a section anchor** – `](page.md#section)` matched no link pattern at all, so its target was called unreachable and a break in it was never reported. The path and an optional `#fragment` / `?query` are now parsed separately. Lint also counts supplement sections over the page body rather than the whole file, so its count is the same number the run report carries as `(supplement N)`.
- **Same-session turns are admitted in arrival order** – two turn requests for one session issued back to back could execute in the wrong order (measured 3–20%): the reservation path reads the session file before taking the session lock, and the IO pool does not preserve completion order, so whichever read finished first won the lock. Any two concurrent `reserveTurn`/`startTurn` calls on one session were exposed – an API send racing a scheduled or agent-issued turn, parallel `sessions_send` calls – while channel messages were already serialized upstream by the per-session message queue. `TurnManager` now runs same-session reservations one at a time, in the order they reach `reserveTurn`, at the funnel every `TurnManager` caller goes through; work a caller does before that call is not ordered here, and the session lock still orders only callers that have already reached it.

---

## [0.24.0] - 2026-08-13

### Added

- **Atomic canonical memory corpus** – bounded revision-consistent snapshots, compare-and-swap multi-file commits, restart recovery, stopped-runtime edit reconciliation, and one shared writer authority protect canonical memory from lost or mixed updates.
- **Lossless memory migration** – startup converts recognized preview memory, archive, daily activity, and learnings into canonical roles, preserves opaque Markdown and an exact prior snapshot, and completes before derived indexes open.
- **Guarded memory capture and retrieval** – `memory_observe`, `memory_search`, and bounded selector-based `memory_read` preserve canonical role, provenance, revision, and locator identity across FTS5, QMD fallback, and native wiki sources.
- **Converged search and citations** – MCP, Knowledge Hub, and Context Research now share owner-scoped natural-language retrieval, one request-level wiki composition pass, explicit partial degradation, stable canonical/native locators, and live source resolution.
- **Durable logical-agent conversations** – `sessions_spawn` creates a hidden, provider-pinned session from `agent.agents`; `sessions_send` continues the returned handle with persisted history, persona/model/effort/profile settings, content guarding, and provider-neutral continuity.
- **Opt-in memory journal** – `memory.journal.enabled` registers a scheduled `memory-journal` job that classifies daily-log items through a closed `file_read` + `memory_observe` policy. The feature remains off by default.
- **On-demand prompt jobs** – configured prompt jobs can be started through `dartclaw jobs run`, `POST /api/scheduling/jobs/<name>/run`, or the Scheduling page without altering pause state or timer cadence.
- **Host-mediated provider and MCP access for containers** – a containerized execution reaches its model provider and its approved host tools only through per-authority framed `docker exec` pipes served by the host gateway. Containers keep `network:none`, carry no reusable credential, and every pipe is revoked when its authority is released. This replaces the credential proxy and its in-container socat bridge.
- **Codex container parity** – `codex` runs on either execution boundary with the same mediation as `claude`: the image ships a checksum-verified pinned binary, each turn gets an auth-clean generated home so no saved bearer is forwarded, and scoped MCP is granted without a shared operator token.

### Changed

- **Dart 3.13 toolchain** – SDK constraint raised to `^3.13.0` across all packages, CI, and docs; codebase migrated to 3.13 constructor declarations (`new`) via the six opt-in constructor-style lints (now enforced), additional modernization ratchet lints enabled, and the language-versioned 3.13 formatter applied.
- **Leaner memory architecture** – production wiring now shares one memory handler authority, metadata-only reads use the authenticated manifest directly, index parity and file-containment checks have one implementation, and canonical learning construction is no longer duplicated. The core LOC ratchet is lowered from 20 500 to 20 350.
- **Background execution uses one bounded authority** – the fixed serialized primary lane serves main user/channel turns, while `providers.<id>.pool_size` is the hard per-provider capacity shared by tasks, cron/system/advisor work, logical agents, and workflow one-shots. Healthy compatible workers may be reused, but cached processes and containers no longer determine capacity.
- **Human onboarding is transport-independent** – fresh onboarding applies to Web UI and configured messaging-channel conversations while remaining excluded from tasks, scheduled work, workflows, evaluators, advisors, and logical agents.
- **Provider identity is canonicalized** – provider IDs are trimmed and lowercased across configuration and routing; blank IDs and normalization collisions fail clearly.
- **Core LOC ceiling raised (16500 → 17200)** – execution-mode policy now lives in the core session/turn runtime as part of the execution-isolation corrections; the previous ceiling had no story headroom left.
- **Mixed execution is selected explicitly** – `agent.execution`, `agent.agents.<id>.execution`, and `tasks.execution.<task-type>` choose host or container execution independently of the container profile, and one resolver owns the precedence. Startup names every deliberate weakening and every provider/mode combination the deployment resolves to but cannot run; an unrunnable combination is refused before the turn instead of being downgraded to host execution.
- **Containerized executions lose provider-native web access** – no container keeps the provider's own web search and fetch tools, on any profile including the default `workspace` primary. Native web executes provider-side and cannot be contained under `network:none`, so it is denied uniformly; research turns reach the web only through the guarded, execution-scoped MCP bridge, and the container's content and network guards actually apply to what comes back. Host-mode executions are unaffected.
- **Container executions are neither shared nor cached** – each live container authority owns a dedicated container, destroyed when the authority is released; only host harnesses stay reusable.
- **ACP security classification renamed to `host_only` (breaking, API)** – the `securityClassification` value reported for a non-guard-mediated ACP target in `GET /api/providers` is now `host_only` instead of `container_isolation_only`, and the public `AcpSecurityClassification` enum value renames to match. DartClaw mediates no container isolation for ACP, so the prior name claimed a boundary that never applied; `guard_mediated` is unchanged.

### Fixed

- **Atomic personal-memory curation** – `memory_apply` replaces the append-only save path with collection-revision CAS across add, revise, merge, and remove operations. Canonical Markdown and deletion audit commit together; exact no-ops do not advance revision, and derived-index failures are reported separately. `memory_observe` remains the write path for observations and bounded learnings.
- **Recurring cron jobs wait for their scheduled boundary** – an early timer callback is re-armed for the remaining delay, preventing the same cron occurrence from firing twice.
- **Daily activity logs contain human-facing turns only** – main, Web, and channel sessions may write tool-using turn summaries; heartbeat, scheduled, task, logical-agent, and archived sessions are excluded. Logged prompts, bounded tool details, and response summaries use explicit resource ceilings and secret redaction instead of tiny display-oriented snippets.
- **Agent-authored learnings are tracked by default** – generated workspace `.gitignore` rules retain `errors.md` as runtime noise but no longer exclude the capped `learnings.md` knowledge file.
- **Logical-agent tool and network policies reach live provider calls** – raw and canonical tool names, own-MCP search/fetch/memory semantics, global and agent denies, network overrides, and exact agent attribution now flow through available Claude, Codex, and ACP interception paths. Provider limitations remain explicit.
- **Worker reuse preserves session isolation** – DartClaw session state remains authoritative across Claude process switching, Codex thread association, and ACP replay, preventing provider-local state from leaking between logical-agent sessions.
- **No-auth HTTP surfaces fail closed off loopback** – bearerless MCP and local-admin writes require literal loopback hosts; browser-origin checks no longer accept non-local matching `Origin`/`Host` pairs.
- **Codex app-server approvals use the current wire protocol** – command, file-change, permission, and MCP elicitation requests receive schema-native responses; file batches are evaluated per operation, request IDs retain their JSON type, relative shell paths use the requested working directory, unselected policy-amendment suggestions no longer block one-shot approvals, and unsupported authority fails closed without hanging the turn.
- **Queued tasks recover from unavailable worker profiles** – worker creation failures leave work queued, bound retry amplification to one attempt per provider/profile per poll, and no longer crash the poller.
- **A malformed configuration file no longer boots with defaults** – a whole-document YAML parse error in `dartclaw.yaml` is now startup-fatal instead of a warning plus a silent fall-back to default (unisolated) configuration. Live reload of a malformed edit still keeps the active configuration.
- **Containerized Claude spawns disable the subprocess env-scrub** – container spawns set `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0`: the scrub protects host credentials that never enter the container, and the current Claude CLI reads `=1` as requiring host-sandbox tooling (bubblewrap) that cannot run under the container hardening. Host spawns keep the scrub.
- **Containerized long-lived Claude workers can start** – the harness spawned `docker exec` with the untranslated host working directory, so `start()` before any turn died with exit 127 (surfaced only as an initialize timeout). The spawn now resolves the working directory into the container, falling back to the profile's own directory when nothing is mounted. Found by the new mediated-turn conformance suite.
- **Containerized Codex executes tools again** – both Codex lanes (one-shot `exec` and long-lived `app-server`) now run `danger-full-access` inside containers, as the sandbox-interaction matrix already prescribed: the container is the isolation boundary, and Codex's own sandbox tooling (bubblewrap) cannot start under the hardening – every tool call panicked while the turn still reported success. Read-only one-shot steps keep their `read-only` sandbox (failing closed, never open); host-mode Codex keeps its own sandbox. Found by the new mediated-turn conformance suite.

### Removed

- **Host Claude login mounted into containers (breaking)** – `~/.claude.json` is no longer bind-mounted into agent containers; no host login material crosses the boundary. Containerized Claude is mediated by the host adapter, which needs a host-held API key, so an OAuth/setup-token-only host warns at startup and refuses each containerized Claude turn. **Migration:** set `ANTHROPIC_API_KEY`, or give the affected agents and task types `execution: host`.
- **Unused preview memory APIs (breaking)** – the test-only `MemoryFileService.appendMemory`, `readMemory`, `lastMemorySize`, and `parseMemoryFile` compatibility surface and the no-op `MemoryPruner.removeDuplicates` API are removed. Runtime writes continue through canonical observe/apply/daily-log authorities.
- **Preview delegation surfaces (breaking)** – `delegate_to_agent`, `delegation.*`, `SessionDelegate`, `SubagentLimits`, delegation config exports, and provider-native agent registration are removed. Use `sessions_spawn` and handle-based `sessions_send`.
- **Legacy capacity and observability surfaces (breaking)** – `tasks.max_concurrent` and `HarnessPool` are replaced by provider `pool_size` and `ExecutionCoordinator`; CLI `agents`, `/api/agents`, SSE `agent_state`, and agent observer/events become `runners`, `/api/runners`, `runner_state`, and runner equivalents.
- **Obsolete `AgentDefinition` controls (breaking, SDK)** – per-agent spawn/concurrency/session-store fields, arbitrary initialize-payload extras, and `toInitializePayload()` are removed; logical agents use shared worker capacity and host-owned orchestration.
- **Containerized ACP execution (breaking)** – DartClaw mediates no provider credential or host capability for an ACP client, so no ACP registration can run in a container. `harness.acp.agents.<id>` entries with `container_isolation_required: true` — which relay and unverified topologies must set — are rejected at startup with their exact configuration path. The removed path silently discarded the container manager it was given and injected the host provider key into the container environment, so it never delivered the boundary it advertised. **Migration:** remove the registration, or re-declare an agent verified to honor host filesystem reverse-calls with `topology: direct` and `container_isolation_required: false`. On a container-enabled deployment, also give the agents and task types that use it `execution: host`; ACP remains unavailable on the workflow one-shot surface, which implements `claude` and `codex` only.

## [0.23.0] - 2026-08-08

### Added

- **Refined Phosphor Aurora Web UI** – the design canon now provides clearer depth and typography, reusable form/tab/dialog primitives, responsive containment, and locally served browser dependencies across the complete UI.
- **Persistent session navigation** – New Chat reuses only a truly empty draft, while a stable System section keeps runtime and administration destinations reachable without displacing conversations.
- **Native typing indicators for Signal and WhatsApp** – queued agent turns now show typing state in DMs and groups and attempt to clear it before delivery. Signal refreshes the indicator before its 15-second expiry, and bounded typing failures never prevent the turn or response.
- **Coherent memory tool contract** – current guides, recipes, provider policy, and direct-SDK/MCP surfaces use `memory_apply`, `memory_observe`, `memory_search`, and `memory_read`. Automatic threshold consolidation and the legacy save tool are removed.

### Changed

- **Session and task state stays authoritative during concurrent updates** – draft creation is serialized with rename/send mutations, turn-status polling rejects stale responses, and the Running sidebar lists only executing tasks.
- **Embedded asset libraries are generated, not committed** – `packages/*/lib/src/generated/embedded_assets.g.dart` is gitignored and emitted by `dart run dev/tools/embed_assets.dart`, which CI, `dev/tools/build.sh`, and `dev/tools/release_check.sh` run automatically. Anyone building from a checkout must run it once after cloning; `lib/` imports these files, so the analyzer fails until they exist. See [ADR-047](dev/adrs/047-embedded-binary-assets.md).
- **GOWA installation is version-qualified** – the installer defaults to v8.3.2, matching DartClaw's tested API contract; operators can still request another version explicitly.

### Removed

- **`buildGuardsFromConfig(taskToolFilterGuard:)` (breaking, SDK)** – the optional parameter is gone; the function returns only the base guard list. A tool filter placed in that list was silently dropped by the next `guards.*` reload, since a reload replaces the base list wholesale. SDK hosts compose per-runner filters with `GuardChain.layered(base: …, guards: [filter])`, which survives reloads — see the security architecture reference.

### Fixed

- **Windows release builds generate embedded assets on fresh checkouts** – the release workflow now emits the ignored generated Dart libraries before platform compilation, matching local and CI builds.
- **Scheduled-job CLI output matches canonical configuration** – `dartclaw jobs list` now renders `id`, structured cron/interval/once schedules, and the default prompt type while preserving legacy aliases.
- **Workspace git sync no longer requires a heartbeat checklist** – each enabled heartbeat timer cycle attempts sync even when `HEARTBEAT.md` is missing or empty, and cloned repositories receive missing default `.gitignore` entries without losing custom content.
- **The health audit dashboard reads current guard logs again** – date-partitioned audit files and legacy `audit.ndjson` files are combined and ordered newest-first before filtering and pagination.
- **Per-turn and per-task tool policies are enforced again** – tool allowlists and read-only turns are applied by the guard chain each harness actually consults. The interactive harness previously enforced none of them, and a `guards.*` reload never reached an already-running task runner. Reloads now propagate to every runner while each runner keeps its own tool filter.
- **Guard audit entries queued at shutdown are flushed** – security wiring drains the NDJSON audit log when it disposes, so verdicts already queued are written rather than dropped mid-append.
- **Agent response formatting is consistent across messaging channels** – Signal now sends native style ranges instead of literal Markdown markers, WhatsApp converts standard Markdown to its chat syntax, Google Chat normalizes Markdown and advisor-card text, and scheduled announcements and plain-text advisor replies use the same per-channel formatter as interactive turns.
- **Signal group replies use the group JSON-RPC contract** – base64 group IDs, including IDs beginning with `+`, now route through `groupId` instead of being mistaken for phone-number recipients.
- **Signal pairing becomes receive-ready without a service restart** – signal-cli now receives on SSE connection, registration refreshes the receive stream, and startup distinguishes a registered account from a daemon that is merely reachable.
- **macOS services preserve executable discovery** – LaunchAgents snapshot the installer shell's absolute PATH entries and refresh loaded definitions, so provider and channel binaries verified by `init` remain resolvable under launchd.
- **Existing behavior files are protected during onboarding** – init selects draft-review mode whenever USER.md or SOUL.md already exists, upgrades exact legacy generated instructions, and keeps fresh SOUL/ONBOARDING policy consistent.
- **Built-in workflow startup is warning-free** – both `spec_path` producers now publish the same context description.

## [0.22.0] - 2026-07-24

### Added

- **Afterglow design system across the complete Web UI** – every shipped page now uses the canonical Catppuccin Mocha/Latte system with atmospheric ground, unified entry motion, semantic feedback primitives, terminal frames, identicons, mascot/favicon assets, branded empty states, and the CRT login hero. Responsive and reduced-motion treatments are included.
- **Parallel multi-agent maintainer review** – a standalone inline workflow runs Codex and Claude reviews in parallel, aggregates their reports, remediates findings, and closes with the deterministic verification gate.

### Changed

- **Canonical design-system CSS is now drift-checked** – served styles are split into a synced `design-system.css` foundation and app-only `app.css`; CI rejects divergence from the canonical tokens, components, and icons.

### Fixed

- **Web UI assets no longer mix across release revisions** – versioned static URLs force browsers off previously cached typography and controller files; sidebar empty/archive states and chat composer affordances retain their intended styling and layout.
- **Mobile drawer close controls are visible and accessible** – the open drawer now exposes its own × control, synchronizes `aria-expanded`, and removes the inactive backdrop from keyboard and assistive-technology navigation.
- **Parallel workflow CLI progress no longer retains settled members** – live status lines retire terminal tasks promptly while accepted-token totals remain authoritative across retries.
- **Outbound MCP HTTP transport allows literal loopback hosts safely** – `localhost`, `127.x.x.x`, and `[::1]` may use plain HTTP for local MCP servers; other hosts remain HTTPS-only, DNS aliases do not bypass the rule, and credential-bearing cleartext loopback connections emit a warning.

---

## [0.21.0] - 2026-07-18

### Added

- **Native Windows x64 core-runtime support** – release archives include `bin/dartclaw.exe` plus the FTS5-enabled sibling `lib/sqlite3.dll`; the server, Web UI, sessions, bundled-FTS5 search, file-watch config reload, process lifecycle, and Claude/Codex transports are qualified on native Windows. Unix-coupled container isolation remains unavailable and fails closed with POSIX/WSL remediation.
- **Windows installation and workflow support** – a checksum-verifying PowerShell installer and Scoop-manifest publication flow provide Windows distribution, while workflow Bash steps use Git Bash when available and fail explicitly when it is absent. Windows timeout cleanup guarantees only the directly managed root; use POSIX when descendant-process containment is required.

### Changed

- **Release archives now bundle SQLite** – each platform archive contains `bin/dartclaw` plus `lib/libsqlite3.*` (the bundled SQLite library) instead of a single file; the binary resolves the library from its sibling `lib/`, so the two must stay together. The Homebrew formula installs both. Release builds now use `dart build cli` instead of `dart compile exe`, which cannot cross-compile — Linux arm64 moves to a native `ubuntu-24.04-arm` runner.
- **ACP reverse-calls are turn-scoped and filesystem-only** – filesystem calls now inherit the active host session's workspace and guard policy, while calls outside a turn fail closed. ACP terminal reverse-calls are no longer advertised on any host until complete descendant containment is available.

### Fixed

- **Short-lived Linux Bash steps no longer fail on a normal process-exit race** – `/proc` inspection now treats both `ENOENT` and `ESRCH` as evidence that the process disappeared, instead of reporting unconfirmed descendant cleanup and failing the workflow step.
- **Workflow approval state updates arrive without reloads** – workflow SSE responses disable server buffering, subscribe before the initial snapshot, and reconcile the server-rendered detail after status changes. Approval and terminal controls now update immediately, while shared task-page initialization no longer touches another controller's event stream.
- **Workflow merge resolution preserves accepted sibling work** – the resolver now treats integration-branch edits as already accepted and combines independent story changes instead of choosing one conflicting story at the expense of another.
- **Claude workflow merge resolution can perform its Git transaction headlessly** – synthetic resolver tasks now declare the shell/read/write/edit policy they require, so `dontAsk` no longer denies environment probes, merge writes, or the resolution commit. Claude tool-category rules use canonical whole-tool grants, `NotebookEdit` runs through file guards, and MCP access preserves only configured server-scoped rules instead of the rejected `mcp__*` wildcard.
- **Memory controls survive HTMX navigation** – the memory Stimulus controller now lives on the swapped main-content fragment, so tabs and rendered/source view controls reconnect after SPA-style navigation.
- **Linux release binaries crashed at the first SQLite call** – `dart compile exe` embedded no sqlite native-asset mapping (its build-hook check misclassifies the pub workspace, dart-lang/sdk#62593), so released binaries shipped without a SQLite library. macOS masked the bug because the OS preloads the system `libsqlite3`; Linux binaries aborted with `Couldn't resolve native function 'sqlite3_initialize'`. Release builds now use `dart build cli`, which bundles a working SQLite (with FTS5) next to the binary.

## [0.20.1] - 2026-07-10

### Added

- **Embedded binary assets** – built-in templates, static web assets, skills, and workflow definitions are now compiled into the `dartclaw` binary as checked-in generated libraries (base64-encoded, drift-gated in CI). A bare compiled binary is fully self-sufficient: it serves the web UI and materializes built-in skills/workflows with no `share/` tree, no asset cache, and no network access. Startup reports the new `embedded` asset provenance.

### Changed

- **Asset resolution collapsed to `explicit config → dev/source tree → embedded`** – the installed-alongside-binary and downloaded-cache tiers (and their version-skew handling) are gone. Dev workflows are unchanged: source checkouts, `--dev`, and explicit `--templates-dir`/`--static-dir` overrides still read files directly from disk with live edits.
- **Single-file releases** – release builds produce only the per-platform binary archive (no more `dartclaw-assets-*.tar.gz`), and the Homebrew formula installs just the binary.

### Removed

- **`dartclaw assets` command and runtime asset downloads** – the `assets download` CLI command, the `~/.dartclaw/assets` cache, and the GitHub asset-fetch fallback are removed. Assets ship inside the binary; explicit directory overrides remain as the operator escape hatch.

### Fixed

- **Mobile sidebar toggle glyph** – the topbar menu button now swaps its icon between the hamburger and an × in sync with the drawer's open state (matching its aria-label), giving sighted users a visual close affordance at mobile widths.

## [0.20.0] - 2026-07-09

### Added

- **Workflow one-shot timeout backstop defaults** – one-shot CLI workflow steps now have an active default stall guard (`governance.turn_progress.stall_timeout: 300s`, `stall_action: cancel`) plus a default wall-clock ceiling (`max_duration: 1800s`). Per-step `timeout_seconds` still wins over `stepDefaults.timeout_seconds`, which wins over the global default. Finished provider turns whose process remains open are grace-killed and still succeed from the parsed terminal result.
- **Workflow CLI live progress spinner** – on an interactive terminal, `dartclaw workflow run` (and standalone `resume`/`retry`) now render a Docker-style animated spinner for the running step(s) showing live elapsed time and ticking per-step token counts, collapsing to an aggregate `N steps running … total` line during parallel/map fan-out, in color. Completed/failed/blocked steps print above the spinner. Live token ticks come from `WorkflowCliTurnProgressEvent` — consumed in-process for standalone runs and forwarded over the per-run SSE stream (`workflow_cli_turn_progress`, scoped via the event's task→run resolution) for connected runs. Non-interactive (piped/CI) and `--json` output is unchanged (append-only, no ANSI). Token emission is currently codex-only; claude parity is specced separately.
- **Workflow runtime-artifacts retention (opt-in)** – a configurable `prune_after_days` setting (default disabled) drives `dartclaw cleanup` to remove — or, in dry-run/warn mode, report — expired per-run `runtime-artifacts/` directories, surfacing applied-delete counts and bytes reclaimed.
- **Workflow run observability and blocked-outcome semantics** – standalone workflow runs now render the failure/blocked reason inline and print a per-story settle-time digest (human + `--json`); completion events carry `outcome`/`reason` (and a map-step blocked count). A foreach child that needs input is treated as a recoverable *blocked* item — the run pauses only when a still-open dependent story depends on it, otherwise it advances — instead of collapsing into an indistinguishable hard failure. The new fields are also forwarded over the server SSE stream for web / connected-mode consumers.
- **Claude provider `approval` / `sandbox` configuration (Codex parity)** – the Claude provider gains two orthogonal config axes — `approval` (permission prompting) and `sandbox` (OS isolation) — mirroring the Codex provider. Full access (`approval: never`) is an explicit opt-in, default OFF; on the host / non-container path it is honored but emits a loud startup warning that it disables all tool gating and grants full filesystem access.
- **`onMaxIterations` loop policy** – workflow loops accept an opt-in `onMaxIterations: continue` so an exhausted remediation loop falls through to the workflow's deterministic verify gate instead of failing the run; the default (`fail`) and nested-loop behavior are unchanged.
- **Workflow UX polish: validate-time skill check, variable-error parity, why-paused parity** – four small operability fixes reusing existing data and surfaces: `dartclaw workflow validate --skills` opt-in-probes each step's provider for its referenced skill and warns on unresolvable refs (probe failures degrade to a note, never a hard failure); the connected CLI `workflow status` table and the web run-detail page now state *why* a run is paused (pending approval step + clearing action / needs-input reason), reaching parity with the standalone status synthesis; and the human `workflow list` output names each workflow's required variables. No new run statuses, API endpoints, or YAML fields.

### Changed

- **Uniform unknown-field validation for workflow YAML** – any unknown field on the workflow root, steps, inline loops, foreach controllers, output configs, `variables` entries, `stepDefaults`, and `gitStrategy` sub-blocks now fails at parse time with a `FormatException` naming the field and block, replacing the retired-name tombstones and silent typo-acceptance. The legacy top-level `loops:` authoring form is dropped. **Breaking (custom workflows only):** a custom YAML carrying a previously-ignored unknown field now fails to load — the error names the field to remove.
- **Workflow authoring plumbing inferred** – `format:` is inferred from `schema:` presets and `resolver: filesystem` from `pathPattern:` + `format: path`; integer presets no longer require `format: json`; explicit author values still win. `gate:` and `entryGate:` share one grammar, with `gate:` retired from the documented surface (still parser-known). The workflow guide is split into a task-oriented authoring guide plus a reference.
- **Workflow registry tiers consolidated** – workflow sources collapse to built-in + one custom dir (`<dataDir>/workflows/custom/`) + project (`<projectDir>/workflows/`). The legacy drop-folder directly under `<dataDir>/workflows/` still loads for one release with a deprecation warning naming the new location.
- **Connected and standalone git promotion/publish reconciled** – both paths now share the standalone core safety semantics (story-branch change commit, dirty integration-worktree sweep, existing-or-temporary integration worktree for promotion, pending-branch commit before publish push), while connected mode keeps project-auth push, PR creation, notes, and artifact persistence. The whole promote + resolver span runs under one per-project transaction lock on both the CLI and server paths, closing a `maxParallel>1` spurious-promote-conflict robustness gap.
- **Merge-resolve exhaustion lets siblings settle** – exhausting merge-resolve attempts no longer cancels-and-requeues in-flight sibling iterations; dispatch stops and siblings settle under a bounded settle-timeout, and a timeout force-fail routes through a run-scoped task cancel that releases the repo lock and slot. The terminal serial-attempt marker is preserved, so a re-conflicting serial retry fails instead of requeuing forever.
- **Canonical workflow event serialization + one shared CLI printer** – workflow lifecycle events define `toJson`/`fromJson` once in `dartclaw_core`; the SSE stream emits `event.toJson()` and both CLI paths (standalone and connected) render through one shared printer mapping, normalizing minor output differences between them.
- **Findings-count derivation follows a defined contract** – `findings_count` and `gating_findings_count` each resolve through an independent three-tier chain (exact key → bare-suffix alias → derive from a structured verdict); the anywhere-in-nested-map integer scan and the gating→total substitution are removed, and an unresolvable gating count with findings present fails honestly instead of guessing.
- **Standalone workflow runs report all missing required variables at once, matching the server rule** – a standalone `workflow run` with several missing required variables now fails with a single aggregated `Missing required variable(s): …` error listing every missing key, instead of an `ArgumentError` naming only the first miss. The variable-validation rule is now shared between standalone and server modes, so a required variable that declares a `defaultValue` no longer errors when omitted (the server's documented behavior) — a small, intentional behavior change for standalone runs.

- **Test-suite speed and log-noise hardening** – marked real-build / real-process cases with the `slow` tag and documented the fast local `-x slow` path, injected test timers into turn wait/stall monitors to remove fixed sleeps from unit coverage, and made expected CLI startup-failure logs capture-only so green runs no longer print `SEVERE` noise while still failing on unexpected severe records.
- **Faster workflow shutdown and cancel** – workflow task lookups during shutdown and cancellation are now run-scoped instead of scanning the full task history, so large histories no longer slow these paths.
- **Workflow-workspace `AGENTS.md` is reconciled, not overwritten** – the managed workspace `AGENTS.md` is tracked against a sidecar marker so template updates still propagate while user edits are preserved (previously every run could clobber local edits); the marker is written before the file so a partial write cannot silently re-arm a clobber.
- **Documented review output-key convention** – the workflow guide documents the canonical per-concept review output keys (review-report path vs. gating count vs. verdict) for custom-workflow authors, locked by a contract test across the built-in and inline workflows.
- **`diff.json` auto-resolution keyed strictly to `diff_summary`** – the workflow context extractor now auto-loads a step's `runtime-artifacts/diff.json` only for the canonical `diff_summary` output key; previously any output key whose name *contained* `diff` or `changes` triggered it. No built-in or shipped workflow used the old substring convention, so built-in behavior is unchanged — but a custom workflow that relied on a `diff`/`changes`-substring output key to auto-resolve the diff must rename it to `diff_summary` (or declare `schema: diff_summary`).
- **Workflow output-declaration hygiene + generic-preset dedup** – the built-in and custom workflow contracts were tightened so every declaration is load-bearing: a single generic `narrative_text` preset backs all free-text narrative outputs (framework semantics stay in per-site inline `description:`), `spec_confidence` reuses the `non_negative_integer` preset, and the name-coupled `prd_path`/`plan_path` presets are removed — `plan-and-implement` now declares those path shapes inline (`resolver: filesystem` + `pathPattern:`) with byte-identical resolved globs. Redundant no-op `inputs:`/`workflowVariables:` declarations (keys already interpolated inline), over-granted `file_edit` on read-only re-review steps, and an orphan `remediation_result` output were pruned, and `code-review`'s re-review now re-reviews the *original* target scope. **Breaking (custom workflows only):** with the `prd_path`/`plan_path` presets and their default path patterns gone, a non-shipped custom workflow declaring a bare `prd:`/`plan:` path output now resolves the generic `**/*` glob instead of `**/*prd.md` / `**/*plan.{json,md}`; declare the pattern inline (`resolver: filesystem` + `pathPattern:`) to restore the narrowed match.
- **Review output-key taxonomy — `review_findings` renamed, parallel sources must prefix** – the review output-key vocabulary was made key-per-concept: a review-report path is `review_report_path` (was `review_findings`), the gate value is `gating_findings_count`, and the structured pass/findings object uses a `verdict`-named key. **Breaking (custom workflows only):** a declared `review_findings` (bare or `<stepId>.review_findings`) output is now rejected at parse time with a `FormatException` naming `review_report_path`; and a review step that feeds an `aggregate-reviews` step must prefix every output key with its step id (`<stepId>.review_report_path`, …) — a bare or mis-prefixed review key on an aggregate source is now a validation error. Single-review workflows with no aggregator keep the bare canonical keys.
- **Workflow YAGNI trim — inert knobs, dead paths, and implicit fallbacks removed** – six edge-accretion items were cut so the authoring surface only carries what the runtime enforces. `onError` is now a typed enum, output resolution for undeclared keys is name-agnostic, and an unenforced budget knob, a legacy mount-location shim, a dead defaulting pass, and an identity wrapper are gone. Behavior of every shipped workflow is unchanged (built-ins declare explicitly whatever they previously received by name-keyed magic). **Breaking:**
  - `maxCostUsd` on a step or in `stepDefaults` is now rejected at parse time with a `FormatException` (no runtime ever enforced a cost budget) — remove it; use `maxTokens` for budget enforcement.
  - The legacy flat `gitStrategy.externalArtifactMount` location is rejected at parse time — nest the block under `gitStrategy.worktree.externalArtifactMount` (unchanged feature, ADR-032).
  - An unknown `onError` value (e.g. `retry`) is now rejected at parse time listing the valid values (`pause`, `continue`); legacy `onError: fail` still parses as `pause`.
  - Undeclared output-key resolution is name-agnostic: the removed `summary`/`findings_summary`/`validation_summary` name magic means a bare undeclared key of that name now resolves as an inline output rather than a narrative one. Declare `schema: narrative_text` to keep narrative resolution.
  - **Custom workflows only:** with the remaining name-keyed default path patterns removed, a bare custom `format: path` output (e.g. `spec_path`, `review_report_path`) now resolves the uniform `**/*` glob instead of a name-derived pattern like `**/*.md` / `**/*review*.md`; declare `resolver: filesystem` + `pathPattern:` (or the `review_report_path` preset) inline to restore the narrowed match. Shipped workflows already declare theirs.

### Fixed

- **Web UI layout and typography contracts are coherent again** – the token scale now resolves to its declared 12–20px roles and 4px spacing rhythm, semantic card headings no longer inherit browser-default heading sizes, the chat composer uses its canonical toolbar with Send/Stop at bottom-right, and each Settings section uses the full content width with accessible responsive tabs and section-level restart guidance.
- **Static UI assets revalidate after upgrades** – CSS and JavaScript no longer remain fresh in the browser cache for 24 hours across a server upgrade, preventing old controllers and styles from mixing with new templates.
- **Scheduling page — task-type jobs no longer render a phantom row** – a `type: task` entry in the unified `scheduling.jobs` list showed up as a blank, actionable row in the *Scheduled Jobs* table (on top of its correct *Scheduled Tasks* row); the Jobs table now excludes task-type entries, and its empty state reflects the filtered rows.
- **Mobile sidebar close button is clickable** – the topbar menu button now sits above the open sidebar drawer at the mobile breakpoint, so tapping it closes the sidebar (previously only a backdrop tap worked).
- **Knowledge navigation no longer advertises an inert Research page** – the component-only citation-packet renderer had no query or production data path and always showed an empty result. The dead route and nav item are withdrawn until a query-backed UI exists; Knowledge Hub and Timeline keep consistent working navigation and icons.
- **Login page no longer opens an unauthenticated event stream** – the global SSE connection (restart / context-warning events) is established only on authenticated shell pages, removing a spurious `/api/events` 401 and its console error on `/login`.
- **Web UI renders true step status** – blocked, needs-input, and cancelled workflow steps now render with their real status in the run detail view instead of appearing as failures (the step-completed handler honors the forwarded outcome; visually verified).
- **Resolved/sliced workflow YAML keeps variable defaults** – the definition resolver emitted the persisted-JSON key `defaultValue` where the YAML parser reads `default`, so emitted YAML silently dropped variable defaults.
- **Workflow start preconditions raise a typed exception** – the 409-vs-500 distinction no longer depends on matching error-message prefixes, so a reworded engine message can't turn a start-conflict into a server error.
- **Merge-resolve / foreach crash-recovery corrections** – two latent-bug fixes folded into the workflow-simplification cleanup of the iteration core: (1) once the merge-resolve serialize-remaining phase reaches `drained`, a persistent serial retry now fails fast instead of re-emitting a serialize sentinel (closing a re-serialize loop); (2) foreach resume no longer marks restored failed/cancelled prerequisites dependency-ready, so a dependent of a failed story stays correctly blocked on resume (aligning restore with the live succeeded-only settle path). Map iteration restore is unchanged.
- **Workflow approval-pause resume guidance is mode-correct** – the message printed when a workflow run pauses for approval no longer hard-codes the misleading "Start `dartclaw serve`" hint. A standalone run now prints `dartclaw workflow resume/cancel <run> --standalone` (it has no server to start); a connected run prints the bare `resume/cancel <run>` against its already-running server. Both paths drop the stale serve prefix.
- **Standalone Claude edits no longer hard-denied** – the Claude one-shot allow-list now grants the edit capability (`Edit`/`MultiEdit`/`NotebookEdit`) on workflow mutation steps, so a standalone run under non-interactive permissions can modify existing files instead of stalling when every edit was denied.
- **`dartclaw cleanup` resilient to an unreadable task database** – a corrupt or write-locked `tasks.db` now degrades to a "retention skipped" warning and non-zero exit instead of crashing the command after other maintenance has already run.
- **Claude full-access workflow steps no longer silently degraded by the env-scrub hardening** – the v0.14.6 spawn hardening sets `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` on every Claude spawn, but the current Claude CLI also treats that as a signal to force `--permission-mode default`, which silently overrode the bypass posture a full-access step (`approval: never`) relies on (`--permission-mode bypassPermissions` / `--dangerously-skip-permissions`) — leaving the agent unable to use its tools headlessly. The Claude one-shot provider now sets `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0` for full-access spawns only, restoring unrestricted execution. Policy-enforced steps keep the scrub — their `--settings permissions.allow` rules are honored under `default` mode, so the hardening still applies there and to the long-lived harness.

## [0.19.0] - 2026-06-26

The **Context Engine** release: DartClaw synthesizes its internal knowledge (LLM-maintained wiki + temporal knowledge graph + memory) into compact, citation-backed packets served to agents over MCP, adds a guard-mediated outbound MCP *client*, and surfaces the knowledge backend through a new read-only web UI on the Afterglow design system.

### Added

- **Context Engine — `context_research` synthesis over MCP** – a single `context_research` MCP tool call fans out across DartClaw's memory, temporal knowledge graph, and LLM-maintained wiki and returns one compact, **citation-backed** packet (synthesized per call, never cached, for freshness) instead of raw ranked rows. Every statement carries resolvable source references; unresolved statements are flagged, and degraded layers / no-source outcomes are reported explicitly. Query and token-budget guards apply; metrics are emitted. (ADR-042.)
- **Outbound MCP client — guard-mediated and audited** – DartClaw can now act as an MCP *client*, consuming external MCP servers / systems-of-record through the runtime's trust boundary: a configurable external-server registry with connection lifecycle; an egress allowlist plus per-call trust-boundary audit; per-server governance (rate limits, token budgets, selective tool surfacing); and runtime composition that builds one outbound pool from the enabled registry and registers surfaced namespaced tools on the live `/mcp` handler, while un-surfaced allowed tools stay dispatchable via explicit `allow_tools` policy. The pool is closed on shutdown.
- **Read-only Knowledge UI (on the new Afterglow design system)** – new web surfaces over the 0.17 knowledge backend: a cross-layer **Knowledge Hub** (`/knowledge`) with wiki/KG/memory/inbox fan-out, layer filters, and source links; a **research packet** view (`/knowledge/research`) rendering `context_research` answers with cross-layer **source attribution** (layer badges, citation markers, provenance popovers, and explicit unverified/unattributed flags); and a **temporal KG timeline** (`/knowledge/timeline`) with as-of/category filtering and superseded/conflict/future-state rendering. Empty, partial-failure, and pagination states included.

- **Standalone workflow lifecycle control** – `dartclaw workflow resume`/`cancel`/`pause`/`retry` now accept `--standalone`, so an approval-paused `workflow run --standalone` can be driven to completion (or cancelled) in-process without ever starting `dartclaw serve`, closing the last hole in the zero-server workflow promise. Invalid-state attempts (including a stale `running` run left by an abrupt kill) surface a clean message + non-zero exit, never an uncaught stack trace.
- **Inline workflow git-strategy override** – `dartclaw workflow run --inline <name>` runs any workflow definition on the current branch with no integration branch, worktree, or merge-back (equivalent to a hand-authored `*-inline` variant), via one shared override seam used by both standalone and connected modes. Multi-story inline runs clamp iteration concurrency to 1 to protect the shared checkout.
- **Non-interactive workflow approval policy** – a first-class approval-resolution policy (`workflow.approvals` config default, overridable per run via `dartclaw workflow run --approvals=<mode>`) lets an unattended/standalone/CI run proceed past approval and `needsInput` gates automatically, while interactive runs keep today's pause-for-human default. Orthogonal to `headless` (which only governs task-completion acceptance).
- **Provider auth preflight for standalone workflow runs** – a standalone run now gates provider authentication *before any provider harness starts*: a referenced-but-logged-out provider aborts before step 1 with a provider-named remediation (`claude auth login` / `claude setup-token` / `ANTHROPIC_API_KEY`; `codex login` / `OPENAI_API_KEY`) instead of a cryptic mid-introspection `401`. Only providers the run actually references are probed; a declared-but-unused (or default) logged-out provider never blocks the run.
- **`dartclaw init --workflow` config banner** – the generated standalone workflow config (`.dartclaw/dartclaw.yaml`) now opens with a descriptive header comment: what the file is, that it is a minimal server-less subset of the full config, the `dartclaw workflow run --standalone <name>` command, and the `.dartclaw/workflows/` drop-folder for custom definitions.

### Changed

- **Framework-agnostic workflow engine (ADR-041)** – `packages/dartclaw_workflow` engine `.dart` code no longer carries hardcoded knowledge of AndThen. The engine validates step output using only declared `schema:` (`outputMode: structured`) and generic `format: path` trust-boundary validation, applied uniformly to every path output rather than gated on skill name. The four bespoke AndThen validators, the skill-name dispatch gates, the engine status enum, and the `andthen:*` allowlists are deleted; all framework-specific semantics (status vocabulary, `plan.json` parsing, resume filtering, dependency pruning) now live in the bundled DC-native discovery skills and workflow-YAML gates. A CI fitness gate (`dev/tools/fitness/check_no_framework_coupling.sh`) asserts zero framework-coupling literals in `lib/src/`. The bundled `definitions/*.yaml` workflows and `skills/` payloads remain the only AndThen-specific assets in the package; no behavior change for the three built-in workflows.
- **Standalone workflow config consolidated under `.dartclaw/`** – `dartclaw init --workflow` now scaffolds a single hidden `.dartclaw/` directory holding the config (`.dartclaw/dartclaw.yaml`) plus all standalone runtime state (local DB, `.dartclaw/worktrees/`), mirroring the `.git/`/`.vscode/` convention. A bare `dartclaw workflow run --standalone <name>` (and `resume`/`cancel`/`pause`/`retry`/`status --standalone`) discovers it via cwd-local auto-discovery with no `--config`. `init` also emits a non-destructive `.dartclaw/.gitignore` allowlist that git-tracks the config and custom `workflows/` definitions while ignoring the local DB, `worktrees/`, and the regenerated `workflows/built-in/`. `--config`/`DARTCLAW_CONFIG` precedence and the `~/.dartclaw` fallback are unchanged.
- **`dartclaw init` writes readable block-style config** – generated `dartclaw.yaml` files now serialize as multi-line block YAML instead of a single-line flow map (`{agent: {...}}`), so a freshly initialized config is easy to read and hand-edit. Applies to every `init` path; existing configs are still updated non-destructively.
- **Afterglow ambient ground on all web pages** – the live server CSS is synced to the canonical **Afterglow** design system: an ambient radial-glow ground + film-grain overlay on the app body, plus the extended palette, chart ramp, display type scale, and glass-tier tokens. Existing pages (dashboard, chat, sessions, settings, guards) render on Afterglow with no functional regression.
- **Portable project `localPath`** – a project's relative `localPath` now resolves against the config-file directory (mirroring `data_dir`), so a committed `dartclaw.yaml` can register a repo with no machine-specific absolute path; `localPathAllowlist` entries remain absolute-only and the trust boundary runs on the resolved path.

### Fixed

- **Scheduling API identifiers with special characters** – `GET`/`PUT`/`DELETE` on `/api/scheduling/jobs/<name>` and `/api/scheduling/tasks/<id>` now percent-decode the captured path segment before matching stored identifiers, so names containing `&`, `'`, `<`, `>`, or spaces (as produced by the UI's `encodeURIComponent`) resolve correctly instead of returning 404.
- **Workflow launch-form errors stay visible** – the HTMX workflow run-form returns its inline validation/precondition error fragment with HTTP 200 so HTMX swaps it into the form's target, instead of a 4xx whose body HTMX drops (making the launch error silently vanish). The JSON API path still surfaces the real status code.
- **Standalone active-workspace-root cwd fallback** – a standalone/inline workflow that registers no project and runs with an empty `PROJECT` (the maintainer `.dartclaw/` dogfood harness) now resolves the active workspace root to the runtime cwd and runs its first discovery step, instead of failing with "Workflow requires an active workspace root for output validation". An explicit `-p <project>` and bound worktree paths still take precedence; discovery-emitted paths are still containment-validated against the resolved root.
- **`serve` honors explicit/dev asset paths over cached bundles** – `serve` now resolves assets once and prefers an explicit `--source-dir`/`--templates-dir`/`--static-dir` or `--dev` source tree over a cached release bundle (`~/.dartclaw/assets/v<version>`), so a stale bundle can no longer shadow a fresh checkout (previously surfaced as stale templates/CSS or a missing-template abort). Startup logs the resolved asset source, a missing-template error names the source and remedy, and templates + static assets always resolve from the same root.
- **Quieter workflow skill introspection** – the Claude skill-introspection probe declares its explicit (empty) allowed-tools instead of a now-ignored `--permission-mode plan` flag, suppressing the benign `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB … Permission mode forced to default` warning printed on every workflow probe; the introspected skill list is unchanged.

### Security

- **`allowApiLocalPath` fails closed without an allowlist** – `projects.allowApiLocalPath: true` combined with an empty `localPathAllowlist` is now forced to `false` with a warning, closing a runtime-API arbitrary-path project-registration escalation.

### Breaking

- **Legacy non-dot `./dartclaw/dartclaw.yaml` is no longer auto-discovered** – standalone workflow config resolution now reads only the cwd-local `.dartclaw/dartclaw.yaml` (clean break, no migration). A project carrying just the old `./dartclaw/dartclaw.yaml` falls back to `~/.dartclaw/dartclaw.yaml`. Move the file into `.dartclaw/`, or re-run `dartclaw init --workflow`.

---

## [0.18.0] - 2026-06-11

Universal Agent Harness – DartClaw becomes a universal agent orchestrator. A new first-party ACP (Agent Client Protocol) harness spawns any ACP-compliant agent through one adapter over JSON-RPC/stdio, with capability-gated reverse-calls routed through the existing `FileGuard`/`CommandGuard` chain; Goose (direct-provider) and Mistral Vibe are the two verified targets, and a new agent becomes usable via config alone with zero code changes. Claude Code can delegate work to allowlisted ACP/Codex agents through a `delegate_to_agent` MCP tool with explicit security modes and token budgets. The milestone also hardens runtime operations (per-provider harness pools, stuck-turn visibility and early cancel) and ships behind a cleaner distribution surface (versioned release assets + Homebrew-first install). Nine planned stories: S01 stuck-turn status & early cancel, S02 provider-scoped pools, S03 ACP config & lifecycle, S04 ACP event adapter, S05 ACP reverse-call guard mediation, S06 Goose & Vibe validation, S07 delegation MCP tool, S08 release assets & Homebrew, S09 architecture & guide updates. See `docs/specs/0.18/prd.md` in the private repo for the canonical PRD.

### Added

- **ACP harness** (S03) – first-party from-scratch `json_rpc_2` ACP subprocess client/lifecycle in `dartclaw_core`: binary validation, capability-advertising `initialize`, non-interactive auth, session create/prompt/cancel/close, clean shutdown, provider-identity registration, and structured harness errors. Configured ACP agents share the same harness, routing, structured-error, and pool-release boundary as built-in providers. The `dartclaw_core/lib` LOC ratchet was raised 12800 → 13500 for this core-owned runtime surface.
- **ACP event adapter** (S04) – ACP `session/update` variants and cancellation outcomes map into DartClaw bridge/protocol messages and telemetry, so ACP turns stream and complete through the same consumer contracts as existing harnesses; unsupported optional variants are logged and skipped gracefully.
- **ACP reverse-call guard mediation** (S05) – guard-backed handlers for `fs/read_text_file` → `file_read`, `fs/write_text_file` → `file_write`, and `terminal/create` → `shell` (plus terminal lifecycle and `session/request_permission`), each routed through `GuardChain.evaluateBeforeToolCall(...)`. Includes canonical tool mapping with raw ACP audit names, workspace-jailed `cwd`, `EnvPolicy`-sanitized env overlays, host-side output caps, and fail-closed handling of malformed/unknown terminal IDs.
- **Verified ACP targets** (S06) – Goose and Mistral Vibe registered as the two verified ACP agents with validation evidence/probes classifying prompt/response, file read/write, terminal, permission, and read-blocking behavior as guard-mediated or container-isolation-only. Enforces Goose `developer` extension + non-relay provider constraints and Vibe direct-provider proof; a missing optional binary surfaces a structured validation outcome without blocking the other agent.
- **`delegate_to_agent` MCP tool** (S07) – opt-in delegation configuration and an internal MCP tool that lets Claude Code delegate to allowlisted ACP/Codex agents, validating work directories, task text, security modes (`guard_mediated` / `provider_approval`), governance rate limits, and strict vs. post-run token budgets before returning structured `completed` / `cancelled` / `budget_exceeded` / `error` results. Codex delegation is permitted only as `provider_approval` and never with approval bypass.
- **Stuck-turn status and early cancel** (S01) – operator-visible wait/stuck state for active session turns, a matching task SSE signal, and an authorized early-cancel endpoint plus task/session detail affordance that releases a wedged per-session turn before the global timeout (FR00, closes TD-062).
- **Versioned distribution & Homebrew install** (S08) – published versioned platform assets and checksums for macOS arm64/x64 and Linux x64/arm64, runtime version-drift prevention against release inputs, and a Homebrew-first install path that verifies `dartclaw --version`. On every `v*` tag the `Release Binaries` workflow renders the canonical formula template (`package/homebrew/dartclaw.rb`, via `dev/tools/render_homebrew_formula.dart`) with the verified per-platform digests and pushes `Formula/dartclaw.rb` to the `DartClaw/homebrew-dartclaw` tap, so `brew tap DartClaw/dartclaw && brew install dartclaw` tracks releases with no manual formula edits. Provider CLIs (`claude`, `codex`, Goose, …) remain explicit prerequisites, not implicit dependencies.

### Changed

- **Provider-scoped harness pools** (S02) – the single shared mixed-provider task pool is replaced by provider-scoped pool coordination so one provider's busy workers cannot block another; each configured provider consumes only its own `providers.<id>.pool_size`, unknown providers fail clearly, and the legacy magic capacity floor is removed without changing current Claude/Codex behavior.
- **Architecture and user-guide updates** (S09) – canonical architecture deep-dives and public guides updated for 0.18 (ACP harness, topology-scoped security, ACP agent registration, delegation, production API-key and data-retention guidance, architecture overview, Homebrew-first install), with current-through markers bumped and documentation claims kept traceable to implemented security/distribution behavior.
- **Cross-package shared-util consolidation** – removed high-multiplicity code duplication that the no-third-party-dependency policy had spread across packages. Pulled duplicated per-package copies up into shared first-party code: new `dartclaw_core` utilities `formatLocalDateTime`, `humanizeDuration`/`humanizeSpan`, and a one-shot `httpRequest` (+ unified `HttpClientFactory`); a `ConnectedCommand` base collapsing ~32 CLI command scaffolds; a `SearchMcpTool` base for the Brave/Tavily tools; centralized SSE frame/header plumbing and config-write/guard-admin helpers in `dartclaw_server`; and reuse of existing helpers that callers had bypassed (`yaml_type_safe_reader`, `killWithEscalation`, `asStringKeyedMap`, `chmodOwnerOnly`). All changes are behavior-preserving; no new dependencies. The `dartclaw_core/lib` LOC ratchet (`dev/tools/arch_check.dart`) was raised 12500 → 12800 to absorb the pulled-up runtime primitives — net monorepo LOC decreased.

### Removed

- **Dead-code and no-op cleanup** – removed confirmed-unused code paths together with their full reference sets (call sites, public barrel exports, registrations, and tests), with no change to retained behavior: the `dc-hello` example Stimulus controller, the deprecated `deploy setup` CLI command (use `dartclaw init` instead), the unread `canvas.share.auto_share` config knob, the no-op `knownSystems` storage constant and the `FakeWorkflowTaskBindingCoordinator` testing helper (both dropped from their package public barrels), the legacy parameterless `ContextMonitor.shouldFlush` getter, and the advisor's unconsumed `agent_state_changed` sliding-window entries.
- **Workflow `regex` / `jsonpath` context-extraction types** – both strategies were unimplemented stubs (always threw at execution) and are removed from `ExtractionType`; only `artifact` extraction remains. **Upgrade note**: a workflow definition that specifies `type: regex` or `type: jsonpath` is now rejected when it is parsed or loaded — switch those extraction steps to `artifact`.
- **MVP→0.2 workspace auto-migration** – `WorkspaceService.migrate` and its boot-time invocations are removed; fresh-workspace scaffolding is unchanged. **Upgrade note**: a workspace still on the pre-0.2 layout is no longer auto-migrated on boot — move its root identity/memory files (e.g. `SOUL.md`, `MEMORY.md`, `memory/`) into the `workspace/` subdirectory manually before upgrading.
- Removed non-functional `sessions_spawn` MCP tool (async delegation had no result-retrieval, bypassed the content-guard); use synchronous `sessions_send`. Async/parallel sub-agent delegation may return as a deliberate OpenClaw-parity feature.

---

## [0.17.0] - 2026-06-04

Personal AI & Developer Experience – workspaces now scaffold and onboard a personalized agent, the durable knowledge loop (inbox → wiki → temporal knowledge graph) is in place, guards are editable from the UI, the SDK gains conceptual/architecture/security docs plus runnable examples, the chat composer is richer, and the workflow CLI gains a zero-friction standalone path. The milestone also hardens the workflow engine (stall detection, foreach resume, resume-aware dependency validation, and a single unified step-retry authority). Eight planned stories: S01 personalization foundation, S03 knowledge systems, S06 guard editor, S07 SDK docs phase 2, S08 chat composer, S11 milestone documentation & verification, S12 zero-friction workflow CLI, S13 WorkflowService dependency shape. See `docs/specs/0.17/prd.md` in the private repo for the canonical PRD (which also captures the post-plan workflow-engine reliability and release-hardening work as requirements).

### Added

- **Personalization foundation** (S01) – fresh workspaces scaffold structured `USER.md`, an updated `SOUL.md`, and `wiki/README.md`; web-only onboarding injects a personalization prompt and records `onboarding_complete`; `dartclaw init --personalize` and `--apply-drafts` drive the flow.
- **Knowledge systems** (S03) – filesystem inbox ingestion, wiki provenance + search ranking, wiki lint categories, and temporal knowledge-graph MCP tools complete the durable knowledge loop.
- **Guard editor** (S06) – settings expose YAML-backed guard-extension CRUD with validation, tester verdicts, pending-restart status, and admin-gated editing enforced server-side (single gateway-token admin identity; `gateway.auth_mode: none` runs as the local admin).
- **SDK documentation phase 2** (S07) – SDK Concepts, Architecture, and Security guides link from the SDK entry points; runnable `custom_guard`, `multi_turn_cli`, and `shelf_server` examples run against local workspace packages.
- **Chat composer** (S08) – richer composer shell with streaming stop/retry recovery, command-palette discovery, attachment chips, reference chips, and durable rich-input message metadata.
- **Zero-friction workflow CLI** (S12) – `dartclaw init --workflow` writes a minimal standalone config, missing-standalone-config errors point to the workflow init path, and standalone workflow discovery includes `<data_dir>/workflows/`.

### Changed

- **WorkflowService dependency shape** (S13) – production wiring supplies typed `WorkflowPersistencePorts` and `WorkflowGitContext`; the default constructor requires persistence at compile time; lifecycle-only tests/fakes use the explicit lifecycle-only constructor.
- **Workflow engine reliability** – stall detection, `foreach` resume, and lazy task spawn make long multi-story runs resilient to mid-flight interruption.
- **Unified workflow step retry** – `onFailure: retry` + `maxRetries: N` now means at most `N` retries across single, `map`, and `foreach` steps (no more layer multiplication); workflow-spawned tasks opt out of task-runtime retry, repeated same-class failures short-circuit, and the built-in review steps retry transient failures instead of aborting the whole review block. Task-runtime retry is unchanged for non-workflow (channel/manual) tasks.
- **Milestone documentation & verification** (S11) – milestone docs, public SDK/user references, wireframe deviations, and crash-recovery validation agree on the shipped 0.17 scope and the named future / pre-1.0 exclusions.

### Fixed

- **Resume-aware plan dependency validation** – resuming a partially-complete plan no longer fails discovery with `Unknown dependency IDs` when remaining stories depend on already-completed (`done`/`skipped`) stories; genuinely unknown dependency IDs are still rejected.
- **Workflow one-shot Claude failures surface the real error** – a non-zero Claude one-shot exit now reports the stdout result JSON (`subtype` / `is_error` / `api_error_status` / `result`) instead of only the benign `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` stderr warning.

---

## [0.16.6] - 2026-05-27

Web UI Stimulus Adoption – the browser interaction layer is now Stimulus-on-HTMX. Every page-global IIFE (`dartclaw.pages.*`) has been replaced by one Stimulus controller per surface; HTMX swap re-init is now handled by Stimulus `connect()`/`disconnect()` instead of the manual `initAfterSwapReinit()` path. Server rendering (Trellis + HTMX), CSP (`script-src` unchanged, no `unsafe-eval`), and the zero-Node toolchain are preserved – Stimulus 3.2.1 is vendored as a single `/static/stimulus.min.js` file. Milestone closed on 2026-05-26 across four stories: S01 foundation, S02 core migration, S04 special surfaces + legacy removal, S05 docs/spec sync + final UI smoke (all eight migrated surfaces verified). See `docs/specs/0.16.6/prd.md` in the private repo for the canonical record.

### Added

- **Stimulus runtime** vendored at `packages/dartclaw_server/lib/src/static/stimulus.min.js` (3.2.1, UMD bundle from `unpkg.com/@hotwired/stimulus@3.2.1/dist/stimulus.umd.js`) and loaded from `layout.html` with a `defer` `<script>` tag. `packages/dartclaw_server/lib/src/static/VENDORS.md` documents version and re-vendor procedure.
- **Controller bootstrap** at `packages/dartclaw_server/lib/src/static/controllers/index.js` – calls `Application.start()` once and explicitly `application.register('dc-name', ControllerClass)` for every controller. No lazy/autoloader registration; available controllers are auditable in one file. The `Application` instance is exposed as `window.dartclaw.stimulus` for DevTools (`Stimulus.debug = true`).
- **Controller conventions** at `packages/dartclaw_server/lib/src/static/controllers/CONVENTIONS.md` – locks the `dc-*` identifier prefix, `dc_*_controller.js` filename pattern, explicit `application.register()`, template attribute family (`data-controller`, `data-action="event->dc-name#method"`, `data-dc-name-target`, `data-dc-name-*-value`), Stimulus `connect()`/`disconnect()` lifecycle (replaces `runPageHook` / `initAfterSwapReinit`), and Trellis (`tl:attr`) integration patterns.
- **14 Stimulus controllers** under `packages/dartclaw_server/lib/src/static/controllers/` covering every page surface with JS behaviour: `dc-shell` (global shell), `dc-chat`, `dc-tasks`, `dc-workflows`, `dc-projects`, `dc-settings`, `dc-scheduling`, `dc-memory`, `dc-health`, `dc-channel-detail`, `dc-whatsapp`, `dc-canvas-admin`, `dc-toast`, plus the `dc-hello` proof-of-concept that validated the connect/disconnect contract across load, HTMX swap, and removal.
- **Shared controller helpers** under `static/controllers/` carry reusable UI utilities and running-sidebar rendering without reintroducing a page-global shell script.

### Changed

- **Stimulus owns the `data-action` namespace** – legacy delegated-action attributes were retired after migration, and templates now use Stimulus-format `data-action="event->dc-name#method"` where browser behavior is needed.
- **All page templates moved to Stimulus attributes** – `chat.html`, `tasks.html`, `workflow_list.html`, `projects.html`, `settings.html`, `scheduling.html`, `memory_dashboard.html`, `health_dashboard.html`, `channel_detail.html`, `whatsapp_pairing.html`, `canvas_admin_panel.html`, plus shell fragments (`layout.html`, `sidebar.html`, `topbar.html`, `restart_banner.html`, `components.html`). Behaviour is preserved; only the wiring changed.
- **`app.js` removed from the shell path** – shell, chat, restart, custom-select, session, and shared utility behavior moved into Stimulus controller modules.
- **HTMX swap re-initialization** is now an implicit consequence of Stimulus controller `connect()`. Pages no longer rely on the `initAfterSwapReinit()` global or the page-global `runPageHook` pattern as the primary lifecycle path.
- **CSP unchanged** – `security_headers.dart` `script-src` was not relaxed; the vendored Stimulus bundle works under the existing policy with no `unsafe-eval` and no new origin. Verified by diff: `git diff packages/dartclaw_server/lib/src/auth/security_headers.dart` is empty.
- **Canvas standalone left outside Stimulus** as a documented narrow exception – it is an independent document with its own nonce-based CSP and does not share `layout.html`'s bootstrap. `controllers/index.js` carries an inline comment recording the rationale.
- **`packages/dartclaw_server/CLAUDE.md`** updated to describe the Stimulus-based interaction layer so package-scoped agents land on the current model.

### Removed

- **Six legacy page-global scripts deleted** – `packages/dartclaw_server/lib/src/static/{memory,scheduling,settings,tasks,whatsapp,workflows}.js`. No page depends on `dartclaw.pages.*` as its primary interaction model after this milestone.
- **`_realtimeShellScripts` and the default shell script list retired** in `packages/dartclaw_server/lib/src/templates/layout.dart`; per-page behavior now goes through Stimulus controller registration instead of `/static/app.js`.
- **No `package.json` / `node_modules/` / build-tool artifacts** introduced – the zero-Node toolchain is intact; Stimulus is consumed as a single vendored file.

### Fixed

- **Duplicate `controllers/index.js` load eliminated** (caught by the S05 UI smoke): `layout.dart`'s default script list previously included the controller module via the standard shell script set, while the layout `<head>` also loaded it as `<script type="module">`. The classic load was dropped so Stimulus boots exactly once per page.
- **Scheduling Stimulus controller reconnected to real behavior** (caught by the S05 mixed review): the first migration pass left `dc-scheduling` delegating to the deleted `window.dartclaw.pages.scheduling` module. The controller now owns job/task form handling, cron previews, toggles, and delete confirmation directly.

### Documentation

- **`dev/guidelines/HTMX-GUIDELINES.md`** gained a `### Use Stimulus for browser behavior owned by DOM islands` section under *Recommended Patterns* covering the `dc-*` naming convention, the `connect()`/`disconnect()` lifecycle (replacing `initAfterSwapReinit()`), targets, values, Stimulus actions, and the HTMX-creates-and-removes-controllers-naturally rule.
- **`dev/design-system/DESIGN.md`** and **`dev/architecture/system-architecture.md`** updated to describe the Stimulus-based Web UI layer and the controller template attribute conventions; stale references to `dartclaw.pages.*` / IIFE page modules / `loadScript()` were removed.
- **`packages/dartclaw_server/CLAUDE.md`** updated to describe the Stimulus-based interaction layer so package-scoped agents land on the current model.
- **`dev/state/STATE.md`** records 0.16.6 closure (completed 2026-05-26) and folds the milestone scope into *Implemented Features (through 0.16.6)*.

### Verification

UI smoke executed against the plain testing profile across all eight migrated surfaces (Dashboard, Chat, Tasks, Workflows, Settings, Scheduling, Memory, Health) – every surface loaded, the expected `dc-*` controller connected, and a fresh-context browser console produced no error-level messages after the duplicate-load fix. No new dart unit tests added in S05 by design – controller behaviour was already covered by per-story Verify lines in S01–S04. Net diff for the milestone: 66 files changed.

---

## [0.16.5] - 2026-05-25

Stabilisation & Hardening – consolidation sprint with zero new user-facing features. Closes the alert-classifier safety gap, wires 7 orphan sealed events, narrows the `dartclaw_workflow` barrel, installs 13 governance checks in CI (7 Level-1 + 6 Level-2), extracts `WorkflowRunRepository` / `WorkflowTaskBindingCoordinator` / `ProcessEnvironmentPlan` / `ClaudeSettingsBuilder` to their canonical packages, shrinks `dartclaw_models` to a true shared kernel, types four stringly-typed workflow flags as enums, renames `k`-prefix constants and `get*` service methods per Effective Dart, refreshes user docs and `AGENTS.md`, and bundles 13 tech-debt closures plus 3 explicit triage decisions into the housekeeping sweep. ADR-023 formalises the workflow↔task boundary; ADR-025 (in-flight) drops the AndThen rebranding path. 24 catalogued stories + standalone work for workflow output presets, review aggregator step, AndThen direct skill-name resolution, data-dir skill provisioning, and AndThen `plan.json` adoption. See `dev/specs/0.16.5/` in the private repo for the canonical PRD + plan + per-story FIS.

### Added

- **Level-1 governance fitness suite** (S10): six fitness test files at `packages/dartclaw_testing/test/fitness/` – `barrel_show_clauses_test.dart`, `max_file_loc_test.dart`, `package_cycles_test.dart`, `constructor_param_count_test.dart`, `no_cross_package_env_plan_duplicates_test.dart`, `safe_process_usage_test.dart` – plus a `dart format --set-exit-if-changed` CI gate running as a separate step. Allowlists committed under `test/fitness/allowlist/<test-name>.txt` with mandatory rationale comments; every intentional exception is auditable at code-review time. Run locally with `bash dev/tools/run-fitness.sh`. See `packages/dartclaw_testing/test/fitness/README.md` for per-test "How to resolve a failure" guidance.
- **Level-2 governance fitness suite** (S25): six additional fitness test files at `packages/dartclaw_testing/test/fitness/` covering dependency direction, cross-package `src/` import hygiene, testing-package dependency shape, barrel export ceilings, cross-consumer enum/event exhaustiveness, and per-file method-count ceilings. Added `packages/dartclaw_server/test/integration/crash_recovery_smoke_test.dart` for the TD-046 crash-recovery smoke.

### Changed

- **Architecture / boundaries**: kept the `WorkflowRunRepository` interface in `dartclaw_workflow`, removed the `dartclaw_workflow` production dependency on `dartclaw_storage`, and retyped `TaskExecutor`'s workflow-run repository dependency to the abstract interface (closes ADX-01)
- **Governance ratchet**: raised `dev/tools/arch_check.dart` barrel export ceiling from 80 to 82 – +1 for `WorkflowRunRepository` (S12), +1 for `WorkflowTaskBindingCoordinator` (S33)
- **Workflow API surface**: narrowed `dartclaw_workflow` public exports so every `export 'src/...'` in `dartclaw_workflow.dart` now uses explicit `show` clauses, and removed test-only helper exports from the public barrel (`DependencyGraph`, `MapStepContext`, `parseDuration`, `extractJson`, `extractLines`, `shellEscape`, `WorkflowTemplateEngine`)
- **Process environment plan canonical types** (S32): `InlineProcessEnvironmentPlan` and `EmptyProcessEnvironmentPlan` are now public in `dartclaw_security` (`lib/src/process/inline_process_environment_plan.dart`), and `buildRemoteOverrideArgs` is a top-level helper in `packages/dartclaw_server/lib/src/task/git_credential_env.dart`. The two duplicated `_InlineProcessEnvironmentPlan` private adapters in `project_service_impl.dart` and `remote_push_service.dart` and their paired `_buildRemoteOverrideArgs` private methods are deleted; `GitCredentialPlan` (credential-carrying impl) stays in `dartclaw_server`
- **DRY helpers + parser hardening** (S13): `dartclaw_config` – `YamlTypeSafeReader` (`readString`, `readInt`, `readBool`, `readMap`) replaces inline `is`/`is!` type-check blocks across `config_parser.dart` and `config_parser_governance.dart` (407-line reduction from 1603 to 1196 LOC in `config_parser.dart`). `dartclaw_workflow` – `mergeContextPreservingPrivate` and `unwrapCollectionValue` free functions extract duplicated `contextJson` merge and auto-unwrap patterns from the executor; `_fireStepCompleted` extension method consolidates `WorkflowStepCompletedEvent` constructions; `workflow_definition_parser.dart` TD-086 mechanical slice replaces ~15 unguarded `as String?`/`as bool?`/`as int?` casts and lazy `cast<String>()` calls with `_optionalStringValue`/`_optionalBool`/`_optionalInt` helpers that surface `FormatException` instead of `TypeError`.
- **Model grab-bag migration** (S22): domain-specific models moved from `dartclaw_models` and `dartclaw_core` to their canonical owning packages; `dartclaw_models` is now the true shared kernel (`Session`, `Message`, `SessionKey`, `ChannelType`, `AgentDefinition`, `MemoryChunk`). `dartclaw_core` LOC ratchet lowered from 13 000 → 12 500 (closes TD-102). See **Breaking API Changes** below.
- **Schema preset names use underscores**: workflow YAML schema preset identifiers renamed to align with workflow variable naming (e.g. `project-index` → `project_index`, `story-specs` → `story_specs`, `non-negative-integer` → `non_negative_integer`, `diff-summary` → `diff_summary`). All eleven dashed presets now use snake_case; `verdict` and `checklist` are unchanged. Update any custom workflow YAML that references the old names.
- **Breaking – workflow discovery skill rename and plan resume behavior**. Operators upgrading from 0.16.4 must:
  - **Rename downstream `skill:` references** – `dartclaw-detect-spec-input` → `dartclaw-discover-andthen-spec`; `dartclaw-discover-plan-state` → `dartclaw-discover-andthen-plan`.
  - **Rename the `plan-and-implement` entry variable** – switch `-v REQUIREMENTS=…` to `-v FEATURE=…` in CLI invocations, pinned env vars, and wrapper scripts. The previous name is rejected as undeclared.
  - **Reprovision stale data dirs** – `SkillProvisioner.ensureCacheCurrent` now removes `<dataDir>/.agents/skills/dartclaw-{detect-spec-input,discover-plan-state}/` and their `<dataDir>/.claude/skills/` siblings on the next workflow start. The next time the server boots after upgrade, the cleanup runs automatically; no manual delete is required.
  - **Expect resumed plans to skip closed stories** – `dartclaw-discover-andthen-plan` excludes `done`/`skipped` stories from `story_specs.items[]`; an all-closed plan iterates the per-story foreach zero times and proceeds to plan-level review.
  - **Replace `andthen:refactor` in custom plan YAMLs** with per-story `andthen:simplify-code` (built-in `plan-and-implement` now runs it inside the foreach after `quick-review`; `spec-and-implement` runs one top-level pass after `implement`).
  - Output-shape examples for the renamed DC-native discovery skills live in their `SKILL.md ## Output Contract` (single source); `outputExamples:` on the workflow YAML remains available for custom workflows that need to extend or override a non-DC-native skill's output examples.
- **Workflow discovery split**: retired `dartclaw-discover-project`, removed the `project_index` schema preset, and removed `projectIndexPreset` from the workflow package API. `spec-and-implement` now uses `dartclaw-discover-andthen-spec` to guard existing FIS reuse, while `plan-and-implement` uses `dartclaw-discover-andthen-plan` and requires an existing PRD before planning. Custom workflow YAML should replace `project_index` handoffs with explicit `prd`, `plan`, `story_specs`, or `spec_path` outputs.
- **Workflow review path preset consolidation**: removed the short-lived `architecture_review_report_path` schema preset and `architectureReviewReportPathPreset` Dart export. Use `review_report_path` for both `andthen:review` and `andthen:architecture --mode review` outputs.
- **Workflow task policy**: `CliTurnRequest` now carries `allowedTools` and `readOnly`; Claude maps them to one-shot permission settings, while Codex maps `readOnly` to `--sandbox read-only` and treats `allowedTools` as advisory because the Codex CLI has no native tool allowlist.
- **Bash workflow YAML**: bash workflow steps may now use `script:` as a YAML alias for `prompt:`.
- **Workflow flag typing**: `WorkflowStep.type`, `WorkflowGitWorktreeStrategy.mode`, `WorkflowGitExternalArtifactMount.mode`, and `IdentifierPreservationMode` are now backed by enums with strict `fromJsonString` parsing. JSON wire format unchanged; no consumer migration required.
- **Readability pack** (S38): `_logRun` helper with per-step workflow progression at `fine`; typed `Task.worktree` getter; `WorkflowStep.type` deprecated in favour of `taskType`; directory-naming conventions documented; `TaskExecutor.workspaceDir` renamed to `workspaceRoot`; `TaskExecutorLimits` extracted for task-executor policy limits.
- **Release archive dry-run**: `dev/tools/build.sh` was re-run locally and the generated platform/assets archives were inspected for embedded templates, static assets, DartClaw-native skill sources, and workflow definitions; no path drift surfaced.

### Housekeeping & tech debt

S23 bundled the 0.16.5 mop-up into one sweep – no behaviour change beyond the R-L2 breaking deletions listed above.

- **Format gate + pubspec dep alignment** (HK-A/HK-B): `dart format --set-exit-if-changed packages apps` is green and runs in CI on every PR. `yaml: ^3.1.3` and `path: ^1.9.1` are aligned across all `packages/*` and `apps/*` pubspecs; `dev/tools/check-deps.sh` asserts the baseline and exits non-zero on drift.
- **Verification note**: workspace tests pass; remaining skipped cases are intentional integration/capability-gated tests rather than acceptance exclusions.
- **`catch (_)` audit** (HK-C): every production `catch (_)` site under `packages/`+`apps/` now carries either a sibling `_log.fine/_log.warning` call or a one-line rationale comment on the catch line. `workflow_executor.dart`'s artifact-commit / git-init / git-cleanup broad-catch sites delegate to typed handlers in `workflow_artifact_committer.dart` and `workflow_git_lifecycle.dart` that surface `on FormatException` / `on WorkflowGitException` paths and let unexpected types translate into error strings consumed by `_failRun`.
- **`pumpEventQueue` adoption** (HK-D): every `await Future.delayed(Duration.zero)` in `packages/**/test/` was replaced with `await pumpEventQueue()`. `dev/guidelines/TESTING-STRATEGY.md` carries a new "Microtask yields – use `pumpEventQueue()`" section explaining the choice.
- **Typed exceptions** (HK-E): `ScheduleTurnFailureException` (`packages/dartclaw_server/lib/src/scheduling/schedule_service.dart`) and `GitFetchException` (`packages/dartclaw_server/lib/src/project/project_service_impl.dart`) replace the two `throw Exception(...)` sites; both carry `message` + `cause`.
- **Super-parameters** (HK-F): `claude_code_harness.dart` and `codex_harness.dart` constructors use `super.` parameters; the `// ignore: use_super_parameters` comments are removed.
- **`expandHome` test coverage** (HK-G): `packages/dartclaw_security/test/path_utils_test.dart` covers happy-path, `HOME`-unset, `~` alone, `~/` prefix, and non-tilde paths.
- **Test consolidation**: `packages/dartclaw_workflow/test/workflow/_support/workflow_test_paths.dart` exposes `workflowFixturesRoot()`, `workflowDefinitionsDir()`, `codexAvailable()`, and `findAncestorDir(List<String>)` (R-M7 – all inline copies removed). `packages/dartclaw_server/test/task/task_executor_test_support.dart` (R-M8) collapses the duplicated `setUp`/`tearDown` topology in `task_executor_test`, `retry_enforcement_test`, and `budget_enforcement_test`; the harness stays in the server test tree because it depends on server-owned task runtime types. `FakeProcess` redeclarations across 9 test files (DR-M3) now import the canonical helper from `package:dartclaw_testing/dartclaw_testing.dart`.
- **`WorkflowStep.copyWith`** (R-L6): field-exhaustive `copyWith`; `WorkflowDefinitionResolver` consumes it instead of the ~30-arg positional ctor call.
- **Step-outcome warning log** (R-L1): `WorkflowExecutor` now logs a `WARNING` naming run id + step id when a non-`emitsOwnOutcome` step finishes without a `<step-outcome>` marker, alongside the existing `workflow.outcome.fallback` increment (closes the ADR-022 commitment).
- **Git ref argument-injection defence** (SP-1/SP-2 remediation): the originally specified `SkillProvisioner` git-source surface is retired; the current provisioner copies only bundled DartClaw-native skills and has no `config.ref`, `git_url`, cached source, or git subprocess path. Active workflow/project/worktree git ref operands now pass through shared shape validation and reject option-shaped refs before command construction; `branch` / `switch` calls use `--` separators where supported.
- **TD-054**: `_badgeVariantFromClass()` deleted; settings-page callers pass `ChannelStatus` variant strings directly.
- **TD-055**: `_readSessionUsage` default record consolidated to a single file-private constant; net file LOC reduced.
- **TD-056**: `cleanupWorktree(WorktreeManager?, TaskFileGuard?, String taskId, {Project?})` shared utility at `packages/dartclaw_server/lib/src/task/worktree_cleanup.dart` replaces the three near-identical `_cleanupWorktree` impls in `task_routes.dart`, `project_routes.dart`, and `task_review_service.dart`.
- **TD-060**: `dev/tools/sync_version.dart` regenerates `packages/dartclaw_server/lib/src/version.dart` from `packages/dartclaw_server/pubspec.yaml`'s `version:` field; invoked by `dev/tools/build.sh` before AOT compile. Path A chosen (~26 LOC under 30-LOC budget); the manual-bump miss class is closed structurally.
- **TD-061**: Codex stderr now pipes through `utf8.decoder.bind(...).transform(LineSplitter())` and surfaces each line via `_log.warning` (per-line), mirroring `claude_code_harness.dart`'s pattern.
- **TD-073**: `externalArtifactMount` collisions reject at validator load (reachable-step-pair scoped, so mutually-exclusive `parallel`/`gate` branches still legitimately share a destination); regression coverage in `workflow_definition_validator_test.dart`.
- **TD-085**: `SchemaValidator.checkUnsupportedKeywords()` rejects unsupported JSON-Schema keywords (`oneOf`, `anyOf`, `allOf`, `not`, `if`/`then`/`else`, `$ref`, `pattern`, `minLength`, `maxLength`, `minItems`, `maxItems`, `uniqueItems`) at validator-load time with a "supported subset" diagnostic. Silent green is no longer possible for unsupported keywords.
- **DR-M2**: `resolveGitCredentialEnv` dead wrapper at `git_credential_env.dart:88-102` and its `show` entry in `task_exports.dart:12` removed; `resolveGitCredentialPlan` + `GitCredentialPlan` retained.
- **DR-L2**: dead-private-method sweep on `foreach_iteration_runner.dart`, `context_extractor.dart`, `workflow_executor_helpers.dart`, `task_executor.dart`, `workflow_cli_runner.dart` – every uncalled private method deleted; `dart analyze --fatal-infos` clean.
- **S30 residue**: `_err`/`_refErr`/`_contextErr` helpers in `packages/dartclaw_workflow/lib/src/workflow/validation/workflow_validation_helpers.dart` consolidate the validator-rule error-builder boilerplate; 99 call sites migrated across all 6 validation rule files.
- **TD triage decisions recorded**: inline in the S23 FIS' Implementation Observations – TD-069 (H1, H2, M6, M11, M12, M13), TD-090 (closed; existing `approval && parallel` validation covers the multi-approval case), TD-089 (deferred to 0.17 stabilization), TD-086 (H21 narrowed to a dartdoc note; H22/H23/H17/M25 accepted as-is or deferred). TD-029 carries forward with a sharper Trigger pointer (next templates/server-boot wiring refactor).

### Breaking API Changes

Types moved to their canonical owning packages. Update import statements after upgrading – only consumers with explicit `show` imports on the old package are affected.

Public API renames are batched with the model migration in this single migration note. The Dart identifiers changed, but JSON wire formats and package import paths did not change for these rows.

| Old symbol(s) | New symbol(s) | Package / note |
|---------------|---------------|----------------|
| `kDefaultBashStepEnvAllowlist` | `defaultBashStepEnvAllowlist` | `dartclaw_security` |
| `kDefaultGitEnvAllowlist` | `defaultGitEnvAllowlist` | `dartclaw_security` |
| `kDefaultSensitivePatterns` | `defaultSensitivePatterns` | `dartclaw_security` |
| `kWorkflowContextTag`, `kWorkflowContextOpen`, `kWorkflowContextClose` | `workflowContextTag`, `workflowContextOpen`, `workflowContextClose` | `dartclaw_workflow` |
| `kStepOutcomeTag`, `kStepOutcomeOpen`, `kStepOutcomeClose` | `stepOutcomeTag`, `stepOutcomeOpen`, `stepOutcomeClose` | `dartclaw_workflow` |
| `ProjectService.getDefaultProject()` | `ProjectService.defaultProject` | Converted to `Future<Project>` getter |
| `ProjectService.getLocalProject()` | `ProjectService.localProject` | Converted to `Project` getter |
| `SessionService.getOrCreateMain()` | `SessionService.getOrCreateMainSession()` | `getOrCreate` prefix retained for the side-effecting factory |
| `ProviderStatusService.getAll()` | `ProviderStatusService.all` | Converted to getter |
| `ProviderStatusService.getSummary()` | `ProviderStatusService.summary` | Converted to getter |
| `GowaManager.getLoginQr()` | `GowaManager.loginQr()` | Remains a `Future`-returning HTTP method |
| `GowaManager.getStatus()` | `GowaManager.status()` | Remains a `Future`-returning HTTP method |
| `PubSubHealthReporter.getStatus()` | `PubSubHealthReporter.status` | Converted to getter |

**R-L2 deprecation removals** (0.16.4 shims deleted in 0.16.5):

- `WorkflowRegistry.listBuiltIn()` – use `listMaterialized()` instead
- Top-level `deliverResult()` function (`scheduling/delivery.dart`) – use `DeliveryService.deliver()` instead
- `ChannelManager` constructor parameters `taskCreator`, `taskLister`, `reviewCommandParser`, `reviewHandler`, `triggerParser`, `eventBus`, `taskTriggerConfigs` – pass a `ChannelTaskBridge` via `taskBridge:` instead
- `SlashCommandHandler` constructor parameter `eventBus` – events are centralized in `TaskService`; pass `eventBus` to `TaskService` instead
- `taskRoutes` function parameter `eventBus` – same as above
- `ScheduledTaskRunner` constructor parameter `eventBus` – same as above

| Symbol(s) | Old package (0.16.4) | New package (0.16.5) |
|-----------|----------------------|----------------------|
| `Project`, `ProjectStatus`, `ProjectAuthStatus`, `CloneStrategy`, `PrStrategy`, `PrConfig` | `dartclaw_models` | `dartclaw_config` |
| `WorkflowRunStatus` | `dartclaw_models` | `dartclaw_config` |
| `WorkflowDefinition`, `WorkflowStep`, `WorkflowNode`, `ActionNode`, `LoopNode`, `ForeachNode`, `MapNode`, `ParallelGroupNode`, `WorkflowLoop`, `WorkflowVariable`, `WorkflowGitStrategy` (+ git sub-types) | `dartclaw_models` | `dartclaw_workflow` |
| `WorkflowRun`, `WorkflowExecutionCursor`, `WorkflowExecutionCursorNodeType`, `WorkflowWorktreeBinding` | `dartclaw_models` | `dartclaw_workflow` |
| `SkillInfo`, `SkillSource` | `dartclaw_models` | `dartclaw_workflow` |
| `TaskEvent`, `TaskEventKind` (now `enum`) | `dartclaw_models` | `dartclaw_core` |
| `TurnTrace`, `TurnTraceSummary`, `ToolCallRecord` | `dartclaw_models` | `dartclaw_core` |
| `AgentExecution`, `AgentExecutionRepository`, `ExecutionRepositoryTransactor` | `dartclaw_core` | `dartclaw_config` |
| `WorkflowStepExecution`, `WorkflowStepExecutionRepository` | `dartclaw_core` | `dartclaw_config` |
| `LoopDetection`, `LoopDetectedException`, `LoopMechanism`, `LoopDetector` | `dartclaw_core` | `dartclaw_config` |
| `SlidingWindowRateLimiter`, `PromptScope` | `dartclaw_core` | `dartclaw_config` |
| `truncate`, `normalizeDynamicMap`, `canonicalizePathWithExistingAncestors`, `SearchBackend` | `dartclaw_core` | `dartclaw_config` |

`TaskEventKind` additionally changed shape: was a sealed class with 9 empty subclasses, now an `enum`. Pattern-matching `switch` expressions compile unchanged (closes TD-053).

## [0.16.4]

CLI Operations, Connected Workflows & Workflow Platform Hardening – connected-by-default workflow execution, operational command groups, workflow trigger surfaces, a redesigned `plan-and-implement` built-in, file-based artifact transport with auto-commit, skill altitude split + upstream AndThen re-sync, workflow default cleanup, and the `AgentExecution` primitive decomposition. 81 stories (72 main plan + 9 agent-resolved-merge sub-plan).

### Added

- **Connected CLI workflow client**: `DartclawApiClient` now powers server-backed workflow execution, lifecycle control, SSE progress streaming, and loopback server detection
- **Operational CLI command groups**: new `agents`, `config`, `jobs`, `projects`, `tasks`, and `traces` families, plus expanded `sessions` commands for remote inspection and lifecycle operations
- **Local-path projects**: `projects.<id>.localPath` can now bind a named project to an existing on-disk checkout, `projects.allowApiLocalPath` gates API creation of local-path projects, `projects.localPathAllowlist` constrains which host paths are valid, workflow start preflights dirty/branch-mismatched local-path trees before any coding task is created, and publish auto-resolves origin from the working tree instead of forcing `remote.origin.url=` overrides when `remoteUrl` is empty
- **Workflow lifecycle CLI controls**: `workflow runs`, `workflow pause`, `workflow resume`, and `workflow cancel`
- **Workflow one-shot CLI runner**: workflow-owned task execution can now invoke `claude -p` / `codex exec` directly for bounded workflow prompt chains while preserving DartClaw task/session bookkeeping
- **New server read endpoints**: `GET /api/sessions/:id`, `GET /api/traces/:id`, `GET /api/scheduling/jobs`, and `GET /api/scheduling/jobs/:name`
- **Workflow trigger surfaces**: launch forms on `/workflows`, `/workflow` chat commands in the web UI, and GitHub PR webhooks that can start the `code-review` workflow
- **CLI operations guide**: new public guide page covering connected mode, standalone mode, server detection, and authentication behavior
- **Workflow control structures & node model**: first-class `foreach` and `story-pipeline` sub-pipelines with item-level crash recovery and per-item resume fidelity
- **Workflow worktree + publish pipeline**: per-story worktrees, deterministic branch promotion/merge semantics, explicit project auth + GitHub token delivery, and a workflow-owned publish path producing a `publish.pr_url`
- **`workflow show [--resolved] [--step <id>]`**: CLI + server endpoint that emits the fully merged workflow (variables, `stepDefaults`, skill defaults) as round-trippable YAML for debugging and audit
- **Auto-framed context inputs**: the engine wraps unreferenced `inputs` / variables in XML tags during prompt assembly; `auto_frame_context: false` opts out per step
- **Skill frontmatter defaults**: `workflow.default_prompt` and `workflow.default_outputs` on SKILL.md replace the per-skill `agents/openai.yaml` files across all built-in skills (the S30 re-port later unified `review-code` / `review-doc` / `review-gap` into a single `dartclaw-review` skill; end-of-release count is 11)
- **Generalized step-level `entryGate`**: skip-on-false semantic with `StepSkippedEvent`, available on all step kinds (previously loop-only)
- **File-based artifact transport**: `dartclaw-prd`/`dartclaw-plan`/`dartclaw-spec` skills write to disk and emit paths; `dartclaw-discover-project` publishes `artifact_locations` + `active_milestone`/`active_prd`/`active_plan`
- **Artifact auto-commit hook**: `gitStrategy.artifacts.commit: true` lands generated artifacts on the workflow branch before per-map-item worktrees are created, so stories inherit them via standard `git checkout`
- **`gitStrategy.worktree.externalArtifactMount`**: cross-clone FIS visibility for split-repo testing profiles (mount or per-story copy)
- **`worktree: auto`**: resolves to `per-map-item` under real parallelism, otherwise to `inline`; explicit values still win
- **`AgentExecution` primitive**: shared execution metadata (session, provider, model, token budget) lives in new `agent_executions` and `workflow_step_executions` tables with atomic AE+WSE+Task creation for workflow steps; five CI-enforced fitness functions lock the boundary. See `docs/adrs/021-agent-execution-primitive.md`
- **Workflow E2E Dart integration test**: tagged integration test drives `plan-and-implement` and `spec-and-implement` end-to-end with the real Codex harness and git (`packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart`). Asserts the workflow-emitted `publish.pr_url` is a real GitHub URL that `gh pr view` resolves – the workflow's publish pipeline is validated end to end rather than via a post-workflow manual PR
- **Standalone CLI publish PR-creation hook**: `CliWorkflowWiring` accepts an optional `prCreator` to customize publish-step PR creation. Production standalone wiring leaves it null (push-only – operator creates the PR). Tests and alternative entry points inject one (e.g. `gh pr create`) so the URL flows through `WorkflowGitPublishResult.prUrl` into `context['publish.pr_url']`
- **`dartclaw-prd` skill**: PRD creation split out of `dartclaw-plan` (altitude split, mirrors AndThen 0.13.0)
- **`dartclaw-validate-workflow` skill**: validates workflow YAML definitions and packaged workflow assets
- **New server event stream**: `GET /api/agent-executions/events` surfaces AE status transitions
- **`OutputConfig.setValue`**: per-output literal slot that the executor writes verbatim to context on step success – accepts any JSON-encodable value (including `null`, distinct from "unset" via sentinel-backed round-trip). Wins over the legacy `extraction:` priority branch even at the first-key position; fires only on success (failure / `entryGate`-skip leave context untouched). Snake_case alias `set_value` accepted alongside `setValue`. Enables per-loop-iteration context-key reset

### Changed

- **Breaking** (workflow YAML, 2026-04-28): `step.type` vocabulary is now closed at `{agent, bash, approval, foreach, loop}`. The agent-step marker is renamed from `"custom"` to `"agent"` (or omit `"type:"` entirely – `"agent"` is the default). Semantic values `"coding"`, `"analysis"`, `"research"`, `"writing"`, `"automation"` are removed and fail validation. Per-step `"project:"` and `"review:"` fields are removed (workflow-level `"project:"` only; review is expressed via dedicated review/approval steps). Closes the deprecation window opened by ADR-024 in 0.16.4 S41.
- **AndThen-derived skills now provisioned at runtime under DartClaw's `dartclaw-` namespace**: `dartclaw serve` clones AndThen from `https://github.com/IT-HUSET/andthen` into `<data_dir>/andthen-src/` on first startup and runs `install-skills.sh --prefix dartclaw- --display-brand DartClaw --claude-user` to install workflow skills and agents with the `dartclaw-` prefix into native user-tier roots. DartClaw-native skills (`dartclaw-detect-spec-input`, `dartclaw-discover-plan-state`, `dartclaw-validate-workflow`, `dartclaw-merge-resolve`) are copied alongside them. Configure via `andthen.git_url`, `andthen.ref`, and `andthen.network` (`auto` / `required` / `disabled`). Replaces the previous in-tree skill porting workflow.
- **Built-in `plan-and-implement` workflow now passes `--auto` to the `dartclaw-refactor` step**: the upstream `dartclaw-refactor` skill (provisioned from AndThen) now supports the `--auto` automation flag. The bundled `plan-and-implement.yaml` refactor step prepends `--auto ` to its prompt accordingly, removing a known unattended-run pause risk. Operators on the default `andthen.ref: latest` (fetch + fast-forward `main` on every `dartclaw serve` startup) auto-pick up the new flag on the next restart; operators pinned to a specific tag or SHA must bump `andthen.ref` to a version that includes the upstream `--auto` support. See `docs/guide/andthen-skills.md` for the `andthen.ref` semantics.
- **Built-in `dartclaw-review` steps now pin report output to an engine-managed runtime artifacts directory**: the bundled `plan-and-implement`, `spec-and-implement`, and `code-review` workflows pass AndThen's `--output-dir {{workflow.runtime_artifacts_dir}}/reviews` flag to every `dartclaw-review` invocation. The engine resolves that variable to `<data_dir>/workflows/runs/<runId>/runtime-artifacts/`, creates the directory before launching Claude/Codex, and keeps transient review reports outside project repos. This supersedes the short-lived S79 `.agent_temp/reviews` design; DartClaw no longer parses prompts for review output dirs, mutates `info/exclude`, or classifies `.agent_temp` outputs as advisory runtime artifacts. Foreach merge-resolve attempt JSON also moved from `<data_dir>/runs/<runId>/artifacts/` to `<data_dir>/workflows/runs/<runId>/runtime-artifacts/merge-resolve/`; pre-S80 attempt artifacts remain readable through their stored absolute paths, while new runs use the unified namespace. Operators on the default `andthen.ref: latest` auto-pick up the upstream `--output-dir` support on the next `dartclaw serve` restart; operators pinned to a specific tag or SHA must bump `andthen.ref` to a version that includes upstream `dartclaw-review --output-dir` support, otherwise the flag is forwarded but the skill writes to its heuristic location.
- **Workflow integration test fixture**: `E2EFixture` defaults use `gpt-5.6-sol` at medium effort for planning and `gpt-5.6-luna` for execution/review; `DARTCLAW_TEST_PROVIDER` and `DARTCLAW_TEST_*_MODEL` env vars override fixture defaults at construction time, and the live provider preflight probes the distinct pinned Codex role configurations
- **Local-path branch inference**: `branch:` is now optional for `localPath:` projects. When omitted, workflow start/bootstrap resolves the effective branch from the checkout's current `HEAD`, while an explicit `branch:` still acts as a drift-detection guard
- **`workflow run` is now connected-by-default**: the CLI uses the server API unless `--standalone` is explicitly requested
- **Standalone safety guard**: `workflow run --standalone` aborts when a server is already running unless `--force` is provided
- **`workflow status` is now connected-by-default** with an explicit `--standalone` fallback for local DB inspection
- **Workflow execution unification**: workflow-authored agent steps now execute through the coding-task path and express non-mutating intent through `allowedTools`-derived read-only checks instead of a separate workflow streaming/restricted branch
- **Workflow structured outputs default to native mode**: `format: json` with `schema` now resolves to provider-enforced structured output by default; explicit `outputMode: prompt` is the opt-out and heuristic JSON parsing is now a fallback path
- **Workflow JSON schema presets hardened for Codex strict mode**: wrapped `story-specs`, `story-plan`, `file-list`, `checklist`, and `project-index` schemas now satisfy the stricter nested-object requirements used by `codex exec --output-schema`
- **Workflow read-only enforcement follows the worktree**: read-only workflow steps now fail on file mutations inside their linked worktree instead of only checking the primary project checkout
- **Workflow authoring surface simplified**: `executionMode` / `execution_mode` was removed from workflow YAML and validation now rejects `format: json` outputs that omit a schema
- **Workflow structured outputs**: JSON workflow outputs can now opt into `outputMode: structured`, which uses provider-native schema constraints and stores the structured payload directly on the workflow task for extraction
- **Workflow structured-output happy path is now inline-first**: when a structured-output step already emits a valid `<workflow-context>` payload, DartClaw promotes that inline JSON directly and skips the extra extraction turn; provider-native schema extraction remains the fallback
- **Built-in workflow continuation chains were tightened**: nine low-value `continueSession` edges across `plan-and-implement`, `spec-and-implement`, and `code-review` now start fresh sessions because their review-style inputs are already carried by `inputs`
- **Breaking**: `WorkflowTaskConfigKeys` was renamed to `WorkflowTaskConfig`
- **Standalone workflow CI ergonomics**: `workflow run --standalone --json` now emits structured lifecycle events in-process, and the standalone workflow guides now document CI usage, approval-step limitations, and explicit `codex-exec` sandbox configuration
- **Codex auth guidance**: public docs now distinguish persistent `codex` auth from `codex-exec` CI usage and recommend `CODEX_API_KEY` for non-interactive `codex exec` flows while keeping `OPENAI_API_KEY` compatibility visible for the broader Codex provider family
- **Built-in workflow skills expanded to full-capability parity**: the 8 AndThen-derived `dartclaw-*` skills (`review-code`, `review-gap`, `spec`, `plan`, `exec-spec`, `remediate-findings`, `review-doc`, `refactor`) now ship with their full adapted DartClaw methodology instead of the earlier thin stubs. The earlier `discover-project` contract note is superseded by the workflow discovery split above.
- **Shared skill support content completed**: the built-in skill tree now includes the shared `references/` support content and expanded review/spec support files, with relative-path wiring verified in both the source tree and the installed harness-visible copies under `~/.claude/skills/` and `~/.agents/skills/`
- **AndThen migration process documented**: the private milestone artifacts now include a repeatable checklist for porting future AndThen skill changes into DartClaw without reintroducing AndThen-only runtime assumptions
- **Built-in workflow definitions tightened**: skill-backed workflow prompts now act as thin input/output wrappers around the `dartclaw-*` skills, `spec-and-implement` and `plan-and-implement` both use bounded remediation/re-review loops, and the obsolete `research-and-evaluate` built-in workflow was removed from the default set
- **Breaking**: `plan-and-implement` restructured around a first-class per-story sub-pipeline (`story-pipeline` + `foreach`), replacing the flat step list; authored workflow YAMLs targeting the prior shape need to migrate
- **Breaking**: `Task.toJson()` now exposes nested `agentExecution` and optional `workflowStepExecution` objects; `sessionId`, `provider`, `maxTokens`, and `model` are no longer top-level task fields. Web UI, CLI output, REST, and SSE responses were updated together. No backward-compat rehydration – DartClaw is soft-published
- **Git credential-helper suppression**: DartClaw-orchestrated git operations (clone, fetch, push) now inject `GIT_CONFIG_COUNT=1`, `GIT_CONFIG_KEY_0=credential.helper`, and `GIT_CONFIG_VALUE_0=` to neutralize OS credential helpers (osxkeychain, manager-core, libsecret) for those operations, preventing accidental reuse of ambient credentials. Operator-configured credential plans continue to supply the intended helper
- **Per-package `AGENTS.md` convention**: each Dart package and CLI app in the workspace now carries an `AGENTS.md` symlink to its sibling `CLAUDE.md`, giving non-Claude-Code agents (e.g. Codex) the same package-scoped rules that Claude Code reads. macOS/Linux only – Windows requires `core.symlinks=true`
- **Standalone workflow remote push**: `workflow run --standalone` can now push the workflow branch to the configured remote when `projects.<id>.remoteUrl` is set. The push uses the operator's project credential plan (same credential resolution as server-side publish). CI or scripts that drive `--standalone` and need an upstream branch can now rely on `DartClaw` to perform the push rather than wrapping the command in a manual `git push`
- **AndThen as runtime prerequisite (ADR-025, 2026-04-27 amendment)**: DartClaw no longer ships in-tree ports of AndThen workflow skills. AndThen-derived skills (`dartclaw-spec`, `-plan`, `-prd`, `-exec-spec`, `-review`, `-remediate-findings`, `-quick-review`, `-ops`, etc.) are provisioned at `dartclaw serve` startup under DartClaw's own `dartclaw-` namespace by `SkillProvisioner` (see the runtime-provisioning entry above). The DC-native skills (`dartclaw-detect-spec-input`, `dartclaw-discover-plan-state`, `dartclaw-validate-workflow`, `dartclaw-merge-resolve`) remain in-tree and are copied alongside the provisioned set. Missing `dartclaw-*` skills surface a clear validation error at workflow load time pointing operators at the provisioner config (`andthen.network` / `andthen.git_url` / `andthen.ref`) and `dartclaw serve` restart, not a manual upstream install
- **Workflow contract hardening (S53-S55)**: 30+ focused tests added for step outcome protocol, fallback telemetry, `emitsOwnOutcome`, approval/needsInput resume, credential preflight, token accounting, ADR-024 step-type binding, read-only opt-out, `BRANCH=` bypass regression, foreach cursor fidelity, operator lifecycle precedence matrix, restart idempotency, approval-hold preservation, concurrent checkout serialization, and local human-edit boundary
- **Breaking**: `dartclaw-spec-plan` skill removed – its responsibilities merged into `dartclaw-plan` (Option A merge); PRD creation split out into `dartclaw-prd` (altitude split mirroring AndThen 0.13.0); both skills subsequently removed by ADR-025 above
- **Breaking**: `dartclaw-prd`/`dartclaw-plan`/`dartclaw-spec` Workflow-Step Mode collapsed to a single file-based contract – skills always write files and emit paths; inline-emission branches removed
- **Breaking**: shipped `plan-and-implement.yaml` removed the `review-prd` step; `spec-and-implement.yaml` removed the `review-spec` step; remaining review steps gate on `*_source == synthesized`
- **Workflow skills re-ported from AndThen 0.12.1**: eight SYNC-VERBATIM skills (`dartclaw-spec`, `-exec-spec`, `-review`, `-review-code`, `-review-doc`, `-review-gap`, `-remediate-findings`, `-quick-review`) re-synchronized verbatim + three DC overlays; redundant step-level `prompt:` blocks in shipped YAMLs folded into skill `workflow.default_prompt` + auto-framing
- **Workflow defaults cleanup**: workflow-owned coding tasks auto-advance by default; explicit human checkpoints are modeled with review/approval steps. Omitted `gitStrategy.promotion` is inferred from worktree shape; the default Review queue hides workflow-owned parked artifacts with an on-demand workflow-artifact view
- **Workflow step semantics (ADR-024)**: workflows can now declare a single top-level `project`, built-in workflow YAMLs no longer repeat `project: '{{PROJECT}}'` on every mutating step, and workflow-created tasks persist uniformly as `TaskType.coding`
- **Workflow structured-output remediation**: the `plan-and-implement` E2E run now completes inside a 3.5M-token budget (3,449,461 tokens consumed). Nine `continueSession` edges tightened, skill scoping cleaned, and Codex one-shot token accounting corrected to treat `turn.completed` as cumulative-per-invocation
- **Token tracking cross-harness consistency**: `session_cost:*` now uses one canonical schema across interactive and workflow turns. `input_tokens` means fresh input everywhere, the workflow-only `new_input_tokens` field is gone, legacy rows are dropped on boot, and `effective_tokens` is exposed as the cache-weighted cross-harness cost signal. Codex session info now labels the metric as `Input (fresh)` and shows cached input separately.
- **`dartclaw_workflow` package**: bumped 0.9.0 → 0.16.0 with migration notes for file-based artifact contract, generalized `entryGate`, `gitStrategy.artifacts`, `externalArtifactMount`, the `inputs:`/`outputs:` rename, the closed `agent|bash|approval|foreach|loop` step-type vocabulary, AndThen runtime provisioning under the `dartclaw-` namespace, the agent-resolved-merge `gitStrategy.merge_resolve` block, and the `{{workflow.runtime_artifacts_dir}}` review-output convention
- **Breaking – workflow step output declaration**: `contextOutputs:` removed from the workflow YAML schema. `outputs:` map keys are the only declaration of which keys a step writes to context. Foreach / `mapOver` controllers also use `outputs:` (single key carrying the aggregate's `format`/`schema`). The validator throws a clear migration error if `contextOutputs:` is encountered. Built-in workflows updated.
- **Breaking – workflow step input declaration**: `contextInputs:` renamed to `inputs:` in the workflow YAML schema. Pairs symmetrically with the `outputs:` map landed in S67. The validator throws a clear migration error if `contextInputs:` is encountered. Built-in workflows updated.
- **Validator alias-awareness for `continueSession` and multi-prompt providers**: role-aliased providers (`@executor`, `@reviewer`, `@planner`, `@workflow`, …) are now skipped by the continuity-provider check at both validation hot spots. The runtime fallback in `WorkflowExecutor._resolveContinueSessionProvider` continues to detect family mismatches at execution time (warning + re-route to the root provider). Concrete provider names with no continuity support still produce a hard `unsupportedProviderCapability` error
- **Built-in workflow tool surfaces relaxed**: `allowedTools:` audited per step across `plan-and-implement.yaml`, `spec-and-implement.yaml`, and `code-review.yaml`. Implementation and discovery steps now permit `file_edit`, `web_fetch`, and `mcp_call` where the assigned skill needs them; read-only review steps keep their narrow allowlist. Authors of new workflows: declaring `allowedTools:` is a strict allowlist – omit it to inherit the harness default tool surface.
- **`dartclaw_core/lib` LOC ceiling raised 12000 → 13000**: 0.16.4 grew core from 11561 to 12437 lines (harness, channel, task, and workflow-event additions). Ceiling bumped in `dev/tools/arch_check.dart` with a ratchet comment so the next breach forces another conversation. Trimming the new mass back into `dartclaw_models` / `dartclaw_config` is tracked as TD-102 against 0.16.5 S22.
- **`_workflow*` task-config fitness allowlist widened**: `dev/tools/fitness/check_no_workflow_private_config.sh` now enumerates the legitimate consumer sites – the workflow-package internals (`workflow_task_factory.dart` builds the task config map, `workflow_task_config.dart` defines the token-key constants, and a handful of executor helpers / dispatchers / iteration runners read or write workflow context keys) plus two server-side persisted-key reads – instead of the original single-file allowlist that named only `workflow_executor.dart` (which never actually contained any `'_workflow*'` string literals). Reflects the actual storage contract: `_workflowNeedsWorktree` and `_workflowMergeResolveEnv` are intentionally persisted in `task.configJson`. Moving the two server reads behind a typed accessor on `TaskConfigView` is tracked as TD-103 against 0.16.5 S34.
- **Repository layout: top-level `dev/` split**: agent and contributor material moved out of `docs/` into a sibling `dev/` tree. `docs/dev/` → `dev/state/`; `docs/guidelines/` → `dev/guidelines/`; `docs/development/` → `dev/`; `docs/testing/` (sans the user-facing entries) → `dev/testing/`; `tool/` → `dev/tools/`. `docs/` now hosts user-facing material only (`guide/`, `sdk/`). New `dev/testing/profiles/smoke-test/` profile drives the UI smoke test via `bash dev/testing/profiles/smoke-test/run.sh`. CI workflow paths, `.gitignore`, and inbound doc references updated in lockstep.
- **Workspace versions lockstepped to 0.16.4**: every publishable workspace package and `apps/dartclaw_cli` now share `version: 0.16.4`. The previous mix (most packages at `0.9.0`; `dartclaw_core` / `dartclaw_storage` / `dartclaw_server` at `0.10.0`; `dartclaw_workflow` at `0.16.0`) is gone – workspace-wide releases now bump in lockstep per `dev/guidelines/DART-PACKAGE-GUIDELINES.md` § Workspace-Wide Versioning Policy. `bash dev/tools/check_versions.sh` is the gate.

### Fixed

- **Clean-review artifact fallback**: when a workflow review step completes but no saved report is found at the expected path, the engine materializes a diagnostic markdown file under `runtime-artifacts/` that records what the agent returned, preventing silent artifact loss and giving downstream steps a concrete file to parse or report on
- **Task creation guardrails**: `POST /api/tasks` continues to reject client `configJson` keys prefixed with `_`, preserving the server-owned workflow/internal namespace
- **Standalone agent-backed workflows**: headless standalone runs now provision provider-aware task runners and inject provider credentials, so agent steps no longer queue indefinitely or lose API-key auth outside the server wiring path
- **Codex CI auth compatibility**: `codex-exec` now treats `CODEX_API_KEY` as the primary CI env var, accepts compatible fallback key sources, updates provider-status/validation messaging accordingly, and redacts both Codex/OpenAI API-key env vars from approval payloads
- **Codex one-shot prompt parity**: workflow one-shot execution now forwards `appendSystemPrompt` to both Claude and Codex CLI invocations
- **Codex workflow token accounting**: one-shot workflow usage now treats Codex `turn.completed` token counts as cumulative-per-invocation values instead of summing them, and accepts the current CLI `cached_input_tokens` field while keeping the persisted key name `cache_read_tokens`
- **Standalone approval pause messaging**: CLI guidance for approval-paused standalone runs now points operators to start `dartclaw serve` before using `workflow resume` or `workflow cancel`
- **Map/fan-in merge hygiene**: `MergeExecutor` now recognises `git stash pop`'s "already exists, no checkout" overlap (caused by stashed untracked files colliding with files introduced by the merge) and drops the stash entry instead of leaving it behind, keeping the stash list clean across sequential fan-in merges
- **Workflow-branch promotion for top-level / loop-body scopes**: the last branch-touching step in top-level and loop-body scopes now folds back into the integration branch via `promoteAfterSuccess` (previously confined to map/foreach iteration handlers)
- **Legacy `tasks` table migration**: `SqliteTaskRepository` now migrates pre-S34 tables that are missing `agent_execution_id` / `workflow_run_id` instead of crashing at boot; session/provider/max_tokens/model are backfilled onto matching `agent_executions` rows
- **Concurrency bug in execution-repository transactor**: parallel map iterations no longer attempt nested `BEGIN` on the same connection; `SqliteExecutionRepositoryTransactor` serializes transactions through a single-slot queue
- **Pause responsiveness during task-completion wait**: `WorkflowExecutor._waitForTaskCompletion` now subscribes to `WorkflowRunStatusChangedEvent` and re-queries the run after subscription to close the broadcast-race window; pausing a run whose current step is waiting on a task now aborts cleanly with a clear `StateError`
- **Standalone coding-task review honoring**: `TaskExecutor._resolvePostCompletionStatus` now checks `_isCodingTask(task)` rather than only the WSE step type, so standalone coding tasks (no WSE) no longer skip their configured review
- **CLI task-event recorder wiring**: `CliWorkflowWiring` now constructs `TaskExecutor` with the shared `TaskEventRecorder`. The CLI workflow path (used by `dartclaw workflow run` and the workflow E2E integration test) had been silently dropping task error, artifact-created, token, compaction, and structured-output-inline events since the recorder was introduced; the server wiring was correct, but the CLI surface was not. Server-path observability was unaffected
- **Permanent task-failure logging**: `TaskExecutor._markFailed` now logs `errorSummary` via `_log.warning` before recording the event, so failures remain diagnosable in logs even when the event recorder is null or unreachable
- **Workflow publish phase logging**: `WorkflowExecutor._runDeterministicPublish` now emits `info` on start and success, `warning` on a failed publish result, and `severe` when the publish callback throws – previously the 5-10s phase between the last agent step and workflow `completed` was completely silent, masking push/PR-creation errors
- **Parallel-group failure persists post-merge token totals and post-merge context**: when any step in a parallel group fails, `WorkflowExecutor` now persists `WorkflowContext` and the post-`_updateParallelBudget` `totalTokens` to the run row before emitting `WorkflowStepCompletedEvent` / `ParallelGroupCompletedEvent`. Previously the failure branch overwrote the run row with the pre-merge `refreshedRun.totalTokens` and emitted step-completed events before the merged context had been persisted, so listeners that re-read `run.contextJson` saw stale state and budget accounting under-counted parallel siblings on failure

---

## [0.16.3]

Architecture Hygiene & Documentation – SDK Package Decomposition Phase 2. Completed the package-boundary cleanup, workflow workspace/skills library, standalone binary build system, and documentation closeout for the 0.16 workflow/runtime platform. 13 stories across 7 phases.

### Added

- **`dartclaw_workflow` package**: unified workflow parsing, validation, registry, built-in definitions, and execution into a dedicated package consumable by both server and CLI surfaces
- **Workflow workspace isolation**: workflow steps now execute with a dedicated behavior workspace (built-in `AGENTS.md` guardrails), separate from the main interactive workspace. Operators can override via `workflow.workspace_dir` config field
- **Built-in skill library**: 10 `dartclaw-*` skills shipped as markdown assets in `packages/dartclaw_workflow/skills/` – `discover-project` (detects 6 SDD frameworks), `update-state`, `review-code`, `review-gap`, `spec`, `plan`, `exec-spec`, `remediate-findings`, `review-doc`, `refactor`. Each includes `SKILL.md` + `agents/openai.yaml` per [Agent Skills spec](https://agentskills.io/specification)
- **Skill materialization**: built-in skills are materialized to user-scoped harness directories (`~/.claude/skills/`, `~/.agents/skills/`) at startup with FNV-1a fingerprinting and `.dartclaw-managed` provenance markers; user overrides are preserved
- **Integration & scenario testing framework**: tagged integration tests for governance and thread-binding; governance testing profile at `docs/testing/workflows/`
- **Workflow architecture deep-dive**: private architecture docs now include a full workflow architecture reference covering the definition model, parser/validator contract, context extraction chain, gates, loops, map/fan-out, crash recovery, and built-in workflow catalog
- **Architecture fitness functions**: `tool/arch_check.dart` now enforces cycle freedom, `sqlite3` exclusion from `dartclaw_core`, no cross-package `src/` imports, core LOC/export ceilings, and workspace package-count limits
- **Standalone binary build system**: `tool/build.sh` now compiles `build/dartclaw` and packages external asset archives for templates, static assets, skills, and workflows, plus SHA256 checksums for release publication. `.github/workflows/ci.yml` runs check + build jobs and uploads platform artifacts
- **CLI reference**: new `cli-reference.md` in the public guide documenting all `dartclaw` subcommands (`serve`, `init`, `status`, `token`, `sessions`, `workflow`, `service`, `rebuild-index`)

### Changed

- **Workflow consolidation**: built-in workflows reduced from 10 to 4 (`spec-and-implement`, `plan-and-implement`, `code-review`, `research-and-evaluate`), all referencing `dartclaw-*` skills with `discover-project` as step 0. The four 0.16.1 workflow packs (`adversarial-dev`, `idea-to-pr`, `workflow-builder`, `comprehensive-pr-review`) were absorbed into this surface – their delivery, authoring, and review patterns are covered by the skill-backed built-ins plus user-authored workflows. (0.16.4 further removed `research-and-evaluate`, leaving the 3 shipped today.)
- **Evaluator removal**: the `evaluator` step field has been removed from the workflow model, parser, validator, executor, and prompt augmenter
- **Package decomposition**: moved shared model types into `dartclaw_models`, moved config parsing and config types into `dartclaw_config`, and kept `dartclaw_core` focused on runtime primitives
- **Config dependency direction**: the workspace now uses the intended `models -> security -> config -> core` layering, with direct config imports instead of a `dartclaw_core` config facade
- **Container ownership**: container orchestration lives in `dartclaw_server`; `dartclaw_core` retains only the abstract container executor boundary
- **Public and private docs**: README, roadmap, architecture markers, ADR status formatting, and SDK/package reference material were synchronized with the shipped 0.16.3 structure

### Fixed

- **Architecture hygiene remediation**: removed stale workflow barrel exports, restored explicit config imports across the workspace, fixed residual analyzer findings from the extraction, and brought the public workspace back to `dart analyze` clean
- **Documentation completion gaps**: `data-model.md` now reflects 0.16.3, README version reporting is current, and the workflow architecture doc now meets the original depth target

---

## [0.16.2]

CLI Onboarding Wizard – guided first-run setup, unified instance directory, background service management, and verification/launch handoff. 6 stories across 4 phases: foundation → core setup → operations → advanced configuration.

### Added

- **Unified instance directory & config discovery** (S01): `~/.dartclaw/` is now the canonical home for config, workspace, sessions, logs, and databases. `DARTCLAW_HOME` env var supports multi-instance layouts. Config discovery follows `--config` > `DARTCLAW_CONFIG` > `DARTCLAW_HOME` > `~/.dartclaw/dartclaw.yaml`. CWD-level `./dartclaw.yaml` discovery deprecated with a warning
- **`dartclaw init` command** (S02–S03): Primary setup entrypoint (`dartclaw setup` as alias) that creates a runnable instance through preflight checks, config generation, workspace scaffold, and `ONBOARDING.md` seeding. Non-interactive mode (`--non-interactive`) accepts all inputs via flags for scripts and CI. Interactive Quick-track wizard (mason_logger TUI) collects provider, auth, model, port, and gateway-auth in seconds. Re-running against an existing instance shows current values as defaults and never overwrites curated behavior files
- **Service management** (S04): `dartclaw service install|uninstall|status|start|stop` manages DartClaw as a user-scoped background service – LaunchAgent on macOS, `systemd --user` on Linux – without requiring root. Service units are instance-scoped via directory hash, so multiple instances coexist cleanly. `--source-dir` is carried into generated units to resolve templates outside the source tree
- **Verification & launch completion** (S05): Local verification (config parse, binary presence, writable paths, port availability) always runs before setup reports success. Optional network verification (provider credential probes), skippable with `--skip-verify`, yields an explicit "configured but unverified" state. Post-setup launch choices: `--launch foreground`, `--launch background`, `--launch service`, or `--launch skip` (default)
- **Full-track advanced configuration** (S06): `dartclaw init --track full` widens the wizard to collect channel inputs (WhatsApp, Signal, Google Chat) and advanced runtime options (container isolation, guard toggles) without lengthening Quick-track. Every interactive prompt has a non-interactive flag equivalent. Deferred steps (QR pairing, Signal linking, webhook registration) are noted with explicit post-serve instructions rather than simulated in the wizard

### Improved

- **Workflow list page**: Run cards now display token count in the meta row alongside step progress and start time
- **Workflow detail page**: Metadata section upgraded from flat label/value layout to a 4-column metric card grid (Status, Started, Tokens, Duration); progress bar now shows completion percentage; step pipeline uses colored circular icons (checkmark/dot/circle) instead of text status badges
- **Workflow step detail**: Artifact labels replaced with typed colored badge pills (Diff, Document, Data, PR); step metrics footer now includes duration alongside token count
- **Canvas standalone page**: Permission chip now uses distinct accent (interact) vs muted (view) styling; connection status indicator shows text labels (Connected/Reconnecting/Disconnected) alongside the dot; heading includes accent-colored logo mark
- **Canvas admin page**: Live Canvas and Share Links cards now render in a side-by-side two-column grid on wide viewports (single column below 960px)

### Fixed

- **Gap review fixes**: Config-discovery edge cases for `DARTCLAW_HOME` with trailing slashes and symlinked instance directories; service-backend error handling for stale PID files and pre-existing units; preflight port-check race condition when multiple init processes target the same port

### Changed

- **Config discovery order**: `./dartclaw.yaml` CWD-level discovery removed from default resolution. Use `--config ./dartclaw.yaml` for explicit project-level configs
- **Default port**: Changed from `3000` to `3333` in examples and defaults
- **`dartclaw deploy setup` deprecated**: Now emits a deprecation notice and redirects to `dartclaw init`. The old root-scoped daemon workflow is replaced by user-scoped `dartclaw service`
- **Public guides updated**: `getting-started.md`, `configuration.md`, and `deployment.md` rewritten for the instance-directory model, `dartclaw init`, and `dartclaw service`

---

## [0.16.1]

Workflow Engine: Hybrid Steps, Workflow Packs, and 0.16 Stabilization – hybrid workflow execution primitives, built-in workflow packs, summary-first workflow discovery, and follow-up hardening from dual gap-review passes.

### Added

- **Hybrid workflow schema + validation CLI** (S01): Workflow definitions now support `bash`, `approval`, `continueSession`, `onError`, and `workdir` while remaining backward-compatible with 0.15/0.15.1 definitions. Validation warnings are now first-class alongside hard errors, and operators can validate definitions without execution via `dartclaw workflow validate <path>`
- **Host-side bash steps + step-level failure policy** (S02): `type: bash` runs deterministically on the host with template substitution, shell-escaped context interpolation, `workdir` support, stdout/stderr capture, timeout handling, and existing `text`/`json`/`lines` output extraction. `onError: pause|continue` now applies to both bash and agent steps
- **Approval gates + explicit approval pause flow** (S03): `type: approval` adds a zero-token human checkpoint to workflows using the existing paused lifecycle, with explicit approval metadata carried through the API, UI, SSE, and resume/cancel flows
- **Session continuity + worktree context bridge** (S04): Agent steps can now opt into `continueSession` to reuse a prior step's conversation context through a validated linear chain, while coding steps automatically expose branch/worktree metadata into workflow context for downstream deterministic steps
- **Built-in delivery workflow pack** (S05): Added `adversarial-dev` for evaluator-isolated adversarial iteration and `idea-to-pr` for hybrid delivery flows that combine planning, approval, coding, deterministic validation, review fan-out, and PR creation
- **Built-in authoring/review workflow pack** (S06): Added `workflow-builder`, which goes from workflow description to YAML to validation summary, and `comprehensive-pr-review`, which performs deterministic diff extraction, parallel specialized review, and synthesis
- **Progressive-disclosure workflow discovery** (S07): Workflow registry/API/browser contracts are now summary-first by default, with on-demand full-definition fetches so the picker and browser stay context-efficient while still supporting detailed inspection
- **0.16 stabilization follow-through**: Server/CLI verification reliability, hot-reload end-to-end coverage, SSE continuity across reloadable config changes, and the guard-chain reconfigurability seam were tightened so package-wide verification and docs match the shipped architecture again

### Fixed

- **Parallel hybrid-step execution + result preservation**: Parallel groups now execute through the shared step runtime instead of a legacy task-only path, so hybrid steps keep the same behavior as sequential execution. Parallel result merging now preserves explicit step metadata including bash success state, status fields, and session identifiers
- **Approval timeout lifecycle + UI/API state**: Approval timeouts now surface as `timed_out` in workflow run status views instead of appearing as a generic paused state. Approval payloads on workflow pages and API responses now retain timeout/cancel details needed to explain why execution stopped
- **Workflow authoring validation hardening**: Validation now rejects `continueSession` on `parallel: true` steps, rejects multi-prompt `bash` and `approval` steps that cannot safely continue across turns, rejects empty `workdir` values instead of silently resolving to the process CWD, and continues continuity checks in CLI validation even when no configured providers support them
- **Timeout field compatibility**: Workflow parsing now accepts `timeoutSeconds` as a compatibility alias while documentation remains canonical on `timeout`
- **Built-in workflow prompt/file safety**: Built-in workflow definitions no longer rely on unsafe heredoc interpolation for branch names, PR bodies, or generated YAML content. The `idea-to-pr` approval step now includes an explicit approval prompt instead of an empty one
- **Unsupported `onError` feedback**: Unsupported `onError` values now emit validation warnings instead of failing silently, aligning the validator with documented runtime behavior

### Changed

- **Workflow authoring guide**: `docs/guide/workflows.md` updated to document the canonical timeout field, clarify compatibility behavior, and stay aligned with the hardened validator/runtime contract

## [0.16.0]

Always-On Foundation – compaction observability, live config Tier 3, alert-routing primitives, guard hot-reload, and harness hardening. 14 stories across 5 phases: compaction observability, hot-reload, harness hardening, alert routing, and guard-chain reconfiguration.

### Added

- **Compaction observability + context hardening** (S01-S03): `CompactionStartingEvent` / `CompactionCompletedEvent` added to the shared event model. Claude now emits deterministic compaction lifecycle signals via `PreCompact` + `compact_boundary`, Codex parses `contextCompaction` items into bridge events, running task sessions record `compaction` timeline entries, and pre-compaction flushes gain SHA-256 dedup plus identifier-preservation instructions
- **Live Config Tier 3** (S04-S07): `ConfigNotifier`, `ConfigDelta`, and `Reconfigurable` provide section-scoped hot-reload for runtime-owned services. `gateway.reload` adds `off` / `signal` / `auto` modes, with `ReloadTriggerService` handling `SIGUSR1` and parent-directory file watching with debounce. The config API now distinguishes live, reloadable, and restart-required fields
- **Alert-routing subsystem** (S08-S10): `AlertsConfig`, `AlertRouter`, `AlertDeliveryAdapter`, `AlertFormatter`, and `AlertThrottle` add explicit channel alert targets, severity-aware formatting (plain text for WhatsApp/Signal, Cards v2 for Google Chat), per-target cooldowns, and burst-summary aggregation
- **Guard-chain hot-reload** (S11): `SecurityWiring` rebuilds guards on `guards.*` config changes and atomically swaps the active guard list. Duplicate rules are deduplicated, conflicting or invalid rules preserve the previous chain, `MessageRedactor` stays reloadable through an adapter, and `InputSanitizer` is refreshed as part of the rebuilt guard chain
- **Harness hardening refresh** (S12-S14): Claude hook registration now includes `PermissionDenied` and `PreCompact`, `PreToolUse` uses `if:` filtering to reduce unnecessary callback traffic, Codex v0.118.0 response-shape compatibility was audited, and Anthropic MCP tool schemas were updated for SDK v1.4.2 compliance

### Fixed

- **Milestone integration gaps**: production wiring now instantiates the alert pipeline, Codex `contextCompaction` bridge events now reach the shared EventBus model, compaction-hook availability is resolved per runner, alert cooldown expiry and Google Chat burst-summary formatting now match the shipped contract, and invalid `guards.*` reloads no longer partially mutate the live sanitizer state

### Changed

- **Version display**: Updated from 0.15.0 to 0.16.0
- **Architecture docs**: `system-architecture.md`, `data-model.md`, `control-protocol.md`, and `security-architecture.md` updated to "Current through 0.16"
- **Public architecture guide**: Updated to "Current through 0.16" and clarified the mixed Claude/Codex provider trust model
- **Feature comparison**: 0.16 additions marked in `docs/specs/feature-comparison.md`

## [0.15.1]

Workflow Engine Refinements – output format parsing with schema presets, multi-prompt step sessions, loop finalizers, pattern-based step config defaults, skill discovery + skill-aware workflow steps, task-scoped prompt composition, map/fan-out step execution, built-in plan-and-execute workflow, and workflow authoring guide. 9 stories across 5 phases, all additive and backward-compatible.

### Added

- **Output format parsing + schema presets** (S01): Per-key `outputs` with `format` (text/json/lines), optional `schema` (preset name or inline JSON Schema). 4-strategy JSON extraction engine (raw → json-fenced → bare-fenced → brace/bracket scan). 4 built-in schema presets (`verdict`, `story-plan`, `file-list`, `checklist`) with prompt augmentation ("Required Output Format" section). Evaluator default: `evaluator: true` + `format: json` + no `schema:` → `verdict`. Schema soft validation (warning on mismatch, no failure)
- **Multi-prompt step sessions** (S02): `WorkflowStep.prompt` accepts list of strings. Prompts 2..N run as follow-up turns via `resume: true` on same session. Only final turn's output extracted. Cumulative budget enforcement. Validation error for non-continuity providers
- **Loop finalizer** (S03): Optional `finally` field on loop constructs. Runs after loop termination regardless of exit reason (gate pass, maxIterations, step failure). Validation rejects finalizer referencing loop-internal steps
- **Pattern-based step config defaults** (S03): `stepDefaults` section on `WorkflowDefinition` with glob `match` patterns. First-match-wins. Per-step explicit config takes precedence. Config resolution: per-step → first matching default → workflow-level → global
- **Skill discovery registry** (S04): `SkillRegistry` with 6 prioritized source directories. YAML frontmatter parsing. Security: symlink blocking, 512KB file size limit, executable warnings. Deduplication by name. `GET /api/skills` endpoint
- **Skill-aware workflow steps** (S04): Optional `skill` field on `WorkflowStep`. Prompt construction: "Use the '<skill>' skill. <context>". Load-time validation (skill exists, provider compatibility). 4-case handling (skill+prompt, skill-only, prompt-only, error)
- **Task-scoped prompt composition** (S05): `PromptScope` enum (`interactive`, `task`, `restricted`, `evaluator`). Scope-aware `composeSystemPrompt(scope:)` and `composeStaticPrompt(scope:)`. `task` scope excludes USER.md, MEMORY.md, errors.md, learnings.md, compact instructions. Scope selection in `TaskExecutor`: evaluator/restricted/task. Project SOUL.md deprecated
- **Append-mode scoped startup prompts** (S09): Task pool runners spawned with `task`-scoped startup prompt instead of full interactive prompt. Primary runner unchanged. Token reduction at spawn time
- **Map step model + template engine** (S06): `mapOver`, `maxParallel`, `maxItems` on `WorkflowStep`. Template variables `{{map.item}}`, `{{map.index}}`, `{{map.length}}`. Dot notation field access (3 levels). Indexed context `{{context.key[map.index]}}`. Object items → JSON-serialized, scalar → string
- **Map step execution engine** (S07): Bounded-concurrency dispatch loop with `effectiveConcurrency(poolAvailable)`. Dependency ordering via topological sort. Error handling: failed iterations → error objects in result array, others continue. Budget exhaustion → remaining cancelled. `MapIterationCompletedEvent`, `MapStepCompletedEvent` SSE events
- **Built-in plan-and-execute workflow** (S08): Plan step (schema: story-plan, inline prompt) → implement (map_over, coding) → review (map_over, evaluator, cross-map indexed context). Uses `stepDefaults`
- **Workflow authoring guide** (S08): "Writing Custom Workflows" at `docs/guide/workflows.md`. 7-step progressive refinement, Shopify Roast "handwave" philosophy, all new YAML fields, dependency limitation for coding map steps

### Fixed

- **ContextExtractor throw on empty session** (gap review M1): `_extractFromAgentConvention` threw `StateError` when no assistant messages existed. Now returns null gracefully
- **Loop metadata cleanup** (gap review L1): `_loop.current.stepId` was not cleaned up after loop completion due to specific-key removal instead of prefix filtering. Now uses `!e.key.startsWith('_loop.current')` matching the map cleanup pattern

### Changed

- **Architecture docs**: `system-architecture.md`, `data-model.md` updated to "Current through 0.15.1"

---

## [0.15.0]

Workflow Platform – deterministic multi-step agent orchestration in compiled Dart. Replaces LLM-driven prompt choreography with a `WorkflowExecutor` that uses `Future.wait()` for parallelism, `try/catch` for error handling, and real process control for stuck detection. 12 stories across 4 phases: foundation → engine core → content & refinements → workflow UI.

### Added

- **Workflow data model + YAML parsing** (S02): `WorkflowDefinition`, `WorkflowStep`, `WorkflowVariable`, `WorkflowContext`, `WorkflowRun` models. YAML parser with schema validation (required fields, unique step IDs, valid variable references, gate syntax, loop constraints). `{{variable}}` and `{{context.key}}` template engine. `WorkflowRun` persistence in SQLite
- **WorkflowExecutor – sequential execution** (S03): Processes steps sequentially, resolves prompt templates against `WorkflowContext`, creates Tasks via `TaskService`, waits for completion, extracts context outputs (artifact-to-context mapping). State machine: `pending → running → paused → completed/failed/cancelled`. Crash recovery resumes from last completed step. Gate expressions block steps when conditions not met
- **Parallel step groups** (S04): Contiguous `parallel: true` steps collected into groups and executed concurrently via `Future.wait()`, bounded by `HarnessPool` capacity. Results merged in definition order. Partial failure: other steps complete, workflow pauses. Resume re-runs only failed steps (successful outputs preserved)
- **Iterative loops** (S04): `maxIterations` circuit breaker, `exitGate` (agent-evaluated exit condition), sequential step execution per iteration. Context accumulates per iteration (`loop.<id>.iteration` counter). Pauses if `maxIterations` reached without gate passing
- **Workflow API routes** (S05): `POST /api/workflows/run`, `GET /api/workflows/runs`, `GET /api/workflows/runs/<id>`, pause/resume/cancel endpoints, `GET /api/workflows/definitions`. Auth required on all endpoints
- **5 built-in workflows** (S06): `spec-and-implement` (6 steps), `research-and-evaluate` (4 steps), `fix-bug` (5 steps), `refactor` (4 steps), `review-and-remediate` (4 steps with iterative loop). Evaluator calibration (anti-leniency, structured grading, acceptance criteria reference). `WorkflowRegistry` with custom workflow discovery from workspace directories
- **CLI workflow commands** (S07): `dartclaw workflow list`, `run <name> --var KEY=VALUE`, `status <runId>`. Structured machine-parseable progress output. Exit codes: 0=completed, 1=failed, 2=paused. Review steps auto-accepted in headless mode
- **Per-task token budget enforcement** (S01): `maxTokens` on Task model. 80% warning (`BudgetWarningEvent` + agent system message), 100% hard-stop (`budget_exceeded` status + `BudgetArtifact`). `tasks.budget.*` config section. Fail-safe open policy
- **Per-task autonomy dial** (S08): `allowedTools` (tool subset restriction), `reviewMode` (`auto-accept`/`mandatory`/`coding-only`), `model` override per task. "Advanced" section in New Task dialog
- **Auto-retry with loop detection** (S09): `maxRetries` on Task (opt-in). Re-queues failed tasks with error context in prompt. Same error class on consecutive attempts → permanent failure. Per-retry budget reset. Workflow pauses only after all retries exhausted
- **Workflow picker** (S10): Tab switcher in New Task dialog: "Single Task" | "Workflow". Variable input form generated from definition, project selector for scoped steps
- **Workflow run detail page** (S11): Vertical pipeline visualization at `/workflows/<runId>`. Per-step status badges, live SSE updates, expandable task chat panels, progress bar, context viewer, loop iteration indicator, pause/resume/cancel actions
- **Workflow management page + sidebar** (S12): Run listing with status/definition filtering, definition browser. Active workflows in sidebar with step progress indicator, notification badges, link to detail page. SSE for live sidebar updates
- **Workflow-level budget warnings** (gap fix H2): `WorkflowBudgetWarningEvent` fires once at 80% of `maxTokens` ceiling before hard-stop at 100%
- **Per-task tool filter guard** (`dartclaw_security`): `TaskToolFilterGuard` enforces `allowedTools` restriction in the guard pipeline

### Fixed

- **Parallel-group resume skipped failed steps** (gap fix H1): `currentStepIndex` was advanced past the group before checking failures. Now stays at group start on failure; resume detects `_parallel.failed.stepIds` and re-executes only those steps
- **Loop-step resume replayed entire iteration** (gap fix M1): Persists `_loop.current.stepId` on failure. Resume skips already-completed steps within the iteration, re-runs from the failed step. Crash recovery still re-runs the full iteration (distinct from user resume)
- **Executor crashes left runs stuck in `running`** (gap fix M2): Unexpected exceptions in `_spawnExecutor()` now transition the run to `WorkflowRunStatus.failed` with error message and fire `WorkflowRunStatusChangedEvent`
- **Loop workflows showed impossible progress** (gap fix M3): Management page and sidebar counted raw accepted tasks instead of unique step indices. Loop iterations overcounted (e.g., "5/4 steps"). Now uses distinct `stepIndex` values, clamped to `totalSteps`

### Changed

- **Version display**: Updated from 0.14.7 to 0.15.0
- **Architecture docs**: `system-architecture.md`, `data-model.md`, `control-protocol.md`, `security-architecture.md` updated to "Current through: 0.15"
- **Public architecture guide**: Updated to "Current through: 0.15"
- **Ubiquitous language**: 10 workflow terms added (Workflow, Workflow Run, Workflow Step, Workflow Context, Workflow Definition, Loop Iteration, Parallel Group, Exit Gate, WorkflowExecutor, WorkflowRegistry)
- **Feature comparison**: Workflow engine marked as shipped in 0.15

---

## [0.14.7]

Preparatory Refactoring – internal structural improvements ahead of 0.15 Workflow Platform. ~7,300 lines removed, ~1,300 added across 68 files in 9 packages. Pure SRP-driven file splits, base class extraction, pattern consolidation, and test double deduplication. Zero behavioral changes, zero public API changes, zero barrel export changes.

### Added

- **`BaseHarness` abstract class**: Shared lifecycle state machine, crash recovery with exponential backoff, and stream management extracted from `ClaudeCodeHarness`, `CodexHarness`, and `CodexExecHarness`. Three template methods (`buildStartArgs`, `buildProtocolAdapter`, `configureHarness`) define the extension points
- **`BaseProtocolAdapter` + shared protocol utilities**: Common JSONL parsing functions (`decodeJsonObject`, `mapValue`, `stringValue`, `intValue`, etc.) and Codex tool name mapping extracted from duplicated adapter code
- **`CommonChannelFields<T>` generic class**: Shared YAML parsing for the ~140 LOC of field extraction duplicated between `WhatsAppConfig` and `SignalConfig` (enabled, dmAccess, groupAccess, allowlists, mention patterns, retry policy, task trigger)
- **`TurnGuardEvaluator` + `TurnGovernanceEnforcer`**: Guard chain evaluation and governance enforcement (budget, loop detection, rate limiting) extracted from `TurnRunner` into focused collaborators
- **`DartclawServerBuilder`**: Builder extracted from `server.dart` – constructs the server handler from `ServiceWiring`
- **`ReviewCommandDispatcher`**: Review command handling (accept/reject/push back, task resolution, response formatting) extracted from channel bridge support into a focused single-responsibility collaborator
- **Server builder integration test (TD-047)**: End-to-end test constructing `ServiceWiring` with realistic config, asserting `builder.build()` produces a working handler that serves `/` and `/health`
- **8 shared test doubles in `dartclaw_testing`**: `NullIoSink`, `RecordingMessageQueue`, `FakeGoogleChatRestClient`, `FakeGoogleJwtVerifier`, `FakeProjectService`, `FakeTurnManager`, `TaskOps`, `RecordingReviewHandler` – replacing 46+ private copies across test files
- **`flushAsync` shared helper**: Microtask drain utility using `Duration.zero` timer-queue yields, replacing 11 private copies with inconsistent delay strategies
- **`dart_test.yaml`** in `apps/dartclaw_cli/` for integration-tagged test support

### Changed

- **`dartclaw_config.dart` decomposed** (2,171 → ~300 LOC): Split into `config_parser.dart` (~1,400 LOC), `config_channel_provider.dart` (~150 LOC), `config_extensions.dart` (~100 LOC), and `config_parser_governance.dart` via `part` files
- **`governance_config.dart` decomposed**: 12 types split into `rate_limits_config.dart`, `budget_config.dart`, `loop_detection_config.dart`, `crowd_coding_config.dart`, `turn_progress_config.dart`
- **`dartclaw_event.dart` decomposed**: 20+ sealed event types split into 8 domain-specific `part of` files (auth, session, task, container, agent, governance, advisor, project) – sealed exhaustiveness preserved
- **`channel_task_bridge.dart` decomposed** (598 → 182 LOC): Split into `task_trigger_evaluator.dart`, `thread_binding_router.dart`, `channel_task_bridge_support.dart`, and `review_command_dispatcher.dart`
- **`server.dart` decomposed**: `DartclawServerBuilder` extracted to `server_builder.dart`
- **`turn_runner.dart` decomposed**: Guard evaluation and governance enforcement extracted to `turn_guard_evaluator.dart` and `turn_governance_enforcer.dart`
- **Utilities relocated**: `duration_parser.dart` moved from `utils/` to `config/`; `sliding_window_rate_limiter.dart` moved from `utils/` to `governance/`
- **Removed `dartclaw_google_chat` dev dependency** from `dartclaw_core` – cross-boundary test import fixed
- **Redundant channel bridge tests removed**: `channel_task_bridge_review_test.dart` eliminated – coverage maintained by equivalent manager-level tests
- **`TESTING-STRATEGY.md`** refreshed to "Current through 0.14.7" with shared fakes table
- **Version display**: Updated from 0.14.6 to 0.14.7

---

## [0.14.6]

Harness Spawn Hardening – security environment defaults on all Claude spawns and cheaper subagent routing on task runners. `--bare` mode evaluated and rejected after live CLI validation showed it is incompatible with DartClaw's hook-based harness behavior and OAuth-backed local workflows.

### Added

- **Security environment variables on all harness spawns**: `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1`, `DISABLE_AUTOUPDATER=1`, and `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` applied to every Claude process – both direct spawns (host environment map) and containerized spawns (`docker exec -e`). Reduces credential-exfiltration risk, prevents mid-session updater surprises, and suppresses non-essential traffic
- **Task-runner subagent model routing**: `CLAUDE_CODE_SUBAGENT_MODEL=sonnet` set on lazily spawned task runners only, reducing background-work cost without affecting the primary interactive runner. Forwarded through both direct and containerized spawn paths
- **Shared `claudeHardeningEnvVars` constant**: Single source of truth for security env vars in `claude_protocol.dart`, exported from `dartclaw_core` barrel. Eliminates previous duplication across harness and wiring layers
- **Positive OAuth startup test**: Regression guard verifying harness startup succeeds with local OAuth auth and no `ANTHROPIC_API_KEY`

### Fixed

- **Workspace containers received no env vars**: Previously, workspace-profile containers passed `null` to `ContainerManager.exec(env:)`, silently skipping all environment injection. Now receives hardening vars alongside restricted containers
- **Parent shell `CLAUDE_CODE_SUBAGENT_MODEL` leaked into primary runner**: `_providerEnvironment()` now strips `CLAUDE_CODE_SUBAGENT_MODEL` from the inherited `Platform.environment` before composing the base env map, ensuring only task runners receive it
- **Stale `ClaudeCodeHarness` capability test**: `codex_harness_crash_test.dart` expected `supportsCachedTokens == false` but the harness now returns `true`

### Changed

- **Version display**: Updated from 0.14.5 to 0.14.6

---

## [0.14.5]

Multi-Space Configuration – per-group model/effort overrides, project binding, structured allowlist entries, and conversation history recovery. Groups across all channels (WhatsApp, Signal, Google Chat) can now be independently configured with display names, project bindings, and model/effort overrides via structured YAML entries. The flat string allowlist format remains backward-compatible.

### Added

- **`GroupEntry` data class** (S02): Shared model in `dartclaw_core` with `parseList()` for mixed string/map YAML parsing. Supports `id`, `name`, `project`, `model`, and `effort` fields. Malformed entries skipped with warning; duplicate IDs resolve last-entry-wins
- **`GroupConfigResolver` lookup service** (S02): Keyed by `(ChannelType, groupId)` with config-key-to-runtime-key normalization (`google_chat` → `googlechat`). Returns `GroupEntry` for structured entries, `null` for plain strings
- **Structured `group_allowlist` entries** (S02): All three channel configs (`WhatsAppConfig`, `SignalConfig`, `GoogleChatConfig`) upgraded from `List<String>` to `List<GroupEntry>`. `groupIds` convenience getter preserves backward compatibility with existing access control call sites
- **Per-group model/effort overrides** (S03): `resolveChannelTurnOverrides()` extended with per-group tier as highest precedence – structured `GroupEntry` with `model`/`effort` overrides applies before per-channel and crowd-coding fallback chain. Explicit regression preservation for `governance.crowd_coding.model`/`effort` when no per-group override exists
- **Per-group project binding** (S03): `TaskCreator` typedef extended with `String? projectId` named parameter. `ChannelTaskBridge` looks up `GroupEntry.project` via `GroupConfigResolver` and passes through task creation. Invalid/missing project ID falls back to default with warning
- **`GroupEntry.name` display name resolution** (S02): Wired into `GroupSessionInitializer` display name chain – structured name → resolver callback → raw ID. Appears as session title in sidebar for shared-scope groups
- **`HistoryConfig`** (S01): `agent.history` config sub-section with `max_message_chars` and `max_total_chars` budget fields for controlling conversation history injection size
- **Process spawn logging**: `ClaudeCodeHarness` now logs generation number and PID when spawning the Claude process

### Fixed

- **Conversation history lost on harness restart** (S01): Replay-safe history injection via `<conversation_history>` block in user message content on cold process turns. Filters out guard-blocked exchanges, synthetic markers, and interrupted turns. `_turnsSinceStart` counter gates injection to cold process only (first turn after start/restart)
- **False harness restarts on effort mismatch** (S01): Effort tolerance in restart check – adopts per-turn effort on first use without restarting when `_processEffort` is null. Parameter-change restarts now emit warning log entry
- **Dead `_withConversationHistory()` removed** (S01): Replaced by `buildReplaySafeHistory()`. `ClaudeProtocolAdapter.buildTurnRequest()` `history` param documented as intentionally unused (kept for Codex compatibility)
- **`system:init` protocol documentation**: Corrected – emitted per-turn (not once per session) by the Claude CLI

### Changed

- **`ChannelGroupConfig` DTO**: `groupAllowlist` field renamed to `groupEntries` carrying `List<GroupEntry>`
- **`ConfigChangedEvent` handling**: Updated for structured group entries
- **Version display**: Updated from 0.14.4 to 0.14.5

---

## [0.14.4]

### Added

- **Google Chat quoted replies**: Outbound messages include `quotedMessageMetadata` referencing the inbound message, showing the original user message as a quoted excerpt in the reply. Works for both plain text and Cards v2 responses. Only activates for Google Chat-originated messages
- **Configurable typing indicator mode**: `typing_indicator` config accepts `true` (placeholder message, default), `false` (disabled), or `emoji` (react with eyes emoji on inbound message). Emoji mode avoids the placeholder edit conflict with quoted replies. Adds `addReaction`/`removeReaction` to `GoogleChatRestClient`
- **`--source-dir` CLI flag**: Sets the base directory for resolving default template and static file paths when running from an external directory. Eliminates the need for symlinks. Also supported via `source_dir` in YAML. Resolution: `--templates-dir`/`--static-dir` > YAML > source-dir-relative > defaults
- **`--templates-dir` CLI flag**: Explicit HTML templates directory override, same pattern as existing `--static-dir`
- **`deleteMessage` in `GoogleChatRestClient`**: Deletes a Google Chat message by resource name

### Fixed

- **Sender attribution broken via Space Events path**: `getMemberDisplayName` constructed an invalid API URL (`spaces/{space}/members/users/{id}` instead of `spaces/{space}/members/{id}`), returning HTTP 404. When Pub/Sub won the dedup race and the CloudEvent payload lacked `sender.displayName`, the fallback API call always failed, silently dropping sender attribution
- **Channel turns lost conversation history on restart**: Two issues – (1) `_dispatchChannelTurn` only passed `[userMsg]` to the harness instead of the full session history, (2) `ClaudeCodeHarness.turn()` only sent `messages.last` to the CLI, ignoring prior entries. Now loads all persisted messages and injects prior conversation history into the system prompt so the CLI has context even after process restart
- **Dispatcher path lost inbound message metadata**: The webhook handler's dispatcher fallback (`_sendChunks`) dropped `senderDisplayName`, `spaceType`, `messageName`, and `messageCreateTime` from outbound `ChannelResponse` chunks. Replaced with `_formatWithMetadata()` that reconstructs metadata from the original `ChannelMessage`, matching the `MessageQueue` pattern
- **409 ALREADY_EXISTS in Space Events subscriptions**: `_createSubscription` now recovers when Google returns 409 by extracting the existing subscription name from the error response, fetching its details via GET, and persisting locally. Previously returned null, silently losing the subscription on restart
- **Quoted replies with typing indicator**: When quoting is active and a typing indicator placeholder exists, the placeholder is deleted before sending the quoted reply (placeholder edits cannot carry `quotedMessageMetadata`)

### Changed

- **`typing_indicator` config type**: Changed from `bool` to enum (`disabled`/`message`/`emoji`). Boolean values still accepted for backward compatibility
- **`messageNamePattern` visibility**: Promoted from file-private to public in `GoogleChatRestClient` for reuse in channel quoting logic

---

## [0.14.3] – 2026-03-25

Crowd Coding Intelligence – per-context model routing, sender-fair queueing, cross-channel task binding, and an advisory observer agent. DartClaw becomes the first agent runtime with built-in crowd coding intelligence: facilitators can tune model cost/performance per session scope, ensure equitable agent attention across participants, steer a single task from multiple channels simultaneously, and receive periodic strategic insights from a secondary observer agent.

### Added

#### Phase A – Per-Context Model Routing
- **Crowd coding model routing** (S01): `CrowdCodingConfig` with `model` and `effort` fields as a new sub-section under `GovernanceConfig`. Optional `model` and `effort` fields on `SessionScopeConfig` and `ChannelScopeConfig` for per-scope and per-channel overrides. Model resolution chain: per-task `configJson['model']` > per-channel `sessions.channels.<type>.model` > per-scope `sessions.model` > `governance.crowd_coding.model` > global `agent.model`. `resolveChannelTurnOverrides()` in `model_resolver.dart` wires the chain into channel dispatch. Crowd coding model applies only to group sessions. All new fields default to `null` – existing behavior preserved

#### Phase B – Per-Sender Queue Fairness
- **Sender-aware debounce + per-sender queue depth limit** (S02): `MessageQueue` debounce restructured from per-session to per-sender-per-session via `_DebounceKey` record type `({String sessionKey, String senderJid})`. Each sender's rapid-fire messages are coalesced independently while preserving sender boundaries in the queue. `governance.rate_limits.per_sender.max_queued` config field (default 0 = disabled) caps queued entries per sender – overflow rejected with "Queue full" response. `governance.rate_limits.per_sender.max_pause_queued` for per-sender depth within `PauseController`. Admin senders exempt per existing `isAdmin()` pattern
- **Round-robin sender scheduling** (S03): `governance.queue_strategy` config field (`fifo` | `fair`, default `fifo`). Fair mode drains messages in round-robin order across senders within a session. Circular sender rotation with late-arriving sender inclusion in next cycle. Sender sub-queue removal on empty

#### Phase C – Cross-Channel Session Binding
- **Multi-channel binding store** (S04): `ThreadBindingStore.lookupByTask()` returns `List<ThreadBinding>` instead of single match. `deleteByTaskId()` removes all bindings for a task across channels. `ThreadBindingLifecycleManager._onTaskStatusChanged()` invokes corrected multi-binding cleanup. Idle timeout cleanup handles all expired bindings per task
- **Bind/unbind channel commands** (S05): `/bind <taskId>` and `/unbind` as admin-only reserved commands. `/bind` validates task existence and non-terminal state, detects conflicts (409 if already bound to different task), supports idempotent re-bind to same task. `/unbind` removes current thread/group binding with confirmation. Extracts binding key from Google Chat `threadName`, WhatsApp `groupJid`, or Signal `groupId`
- **Binding API + visibility** (S06): REST endpoints `GET /api/tasks/:id/bindings` (list), `POST /api/tasks/:id/bindings` (create, 201), `DELETE /api/tasks/:id/bindings/:channelType/:threadId` (remove, composite key). Duplicate POST returns 409 Conflict. Task detail page shows bound channels with type and thread ID. Canvas task board cards show binding count badge (`hasBindings` + `bindingLabel`)

#### Phase D – Advisor Agent
- **Advisor subscriber + context window** (S07): `AdvisorSubscriber` in `dartclaw_server` subscribes to `TaskStatusChangedEvent`, `TaskEventCreatedEvent`, `AgentStateChangedEvent`, and `AdvisorMentionEvent` on the EventBus. `SlidingContextWindow` bounded buffer (configurable `max_window_turns`, default 10) with estimated token tracking. Events normalized to compact `ContextEntry` summaries. `AdvisorMentionEvent` added to sealed `DartclawEvent` hierarchy – fired by `ChannelTaskBridge` when `@advisor` detected via `_looksLikeAdvisorMention()`. Prior advisor reflections bounded at `max_prior_reflections` (default 3)
- **Advisor trigger policies** (S08): `TriggerEvaluator` with configurable trigger conditions: `turn_depth` (consecutive turns exceed threshold), `token_velocity` (consumption rate exceeds threshold within window), `periodic` (timer-based), `task_review` (task enters review status), `explicit` (`@advisor` mention). `CircuitBreaker` prevents firing more than once per 5 primary turns. Explicit `@advisor` triggers bypass circuit breaker. Multiple triggers active simultaneously
- **Advisor harness execution** (S09): On trigger, advisor acquires `TurnRunner` from `HarnessPool` via `tryAcquire()`. If unavailable, skip logged and deferred to next trigger. Prompt constructed from sliding context window, trigger reason, current task states, recent turn traces (via `TurnTraceService`), and prior reflections. Structured output parsed by `AdvisorOutputParser` (JSON-first with regex fallback). `AdvisorStatus` enum: `on_track`, `diverging`, `stuck`, `concerning`. Runner released in `finally` block
- **Advisor output routing + identity** (S10): `AdvisorOutputRouter` routes to three destinations: (a) canvas via `CanvasService.push()` with `renderAdvisorInsightCard()` (muted accent, italic heading, compact layout), (b) channels – explicit `@advisor` replies to originating channel thread; periodic/event triggers broadcast to all bound channels via `ThreadBindingStore.lookupByTask()` with fallback to task origin channel, (c) `AdvisorInsightEvent` on EventBus. Google Chat uses `ChatCardBuilder.advisorInsight()` Cards v2 template with distinct header. Thread-exact delivery via `sendMessageToThreadName` for Google Chat

#### Phase E – Configuration + Documentation
- **Config sections + crowd coding template** (S11): `AdvisorConfig` as built-in config section in `DartclawConfig.load()` with `'advisor'` in `_knownKeys`. Fields: `enabled` (bool, default false), `model`, `effort`, `triggers` (list), `periodic_interval_minutes` (default 10), `max_window_turns` (default 10), `max_prior_reflections` (default 3). 10 `FieldMeta` entries for `advisor.*`, `governance.crowd_coding.*`, `governance.queue_strategy`, `governance.rate_limits.per_sender.*`. `ConfigSerializer` updated with advisor section. Invalid trigger names rejected with warnings. Crowd coding recipe (`08-crowd-coding.md`) updated with three deployment scenario templates including model routing, queue fairness, and advisor configuration
- **Documentation updates** (S12): Crowd coding recipe covers all four new capabilities with config examples and operational tips. Architecture docs updated: `system-architecture.md` (advisor subsystem, `/bind`/`/unbind` in routing precedence, `AdvisorSubscriber` component table entry, `AdvisorMentionEvent`/`AdvisorInsightEvent` in event hierarchy), `data-model.md` (advisor events, `AdvisorConfig` schema). "Current through" markers bumped to 0.14.3. Feature comparison matrix updated with 0.14.3 row

### Fixed

- **Google Chat typing indicator via Pub/Sub path** (S13): When Pub/Sub space events are enabled, the Pub/Sub path now sends the typing indicator placeholder before dispatching the message – previously only the webhook path did this, so the dedup-winning Pub/Sub path silently skipped it
- **Google Chat session display name** (S14): `GroupSessionInitializer` now resolves human-readable space display names via `GoogleChatRestClient.getSpace()` instead of showing raw `spaces/123...` IDs. Graceful fallback to raw ID on API error. `spaceDisplayName` propagated through message metadata from both webhook and Pub/Sub paths
- **Binding API race condition** (H-01): `taskRoutes()` and `TasksPage` now use the singleton `ThreadBindingStore` instead of creating ephemeral per-request/per-render instances from disk
- **Advisor turn bounded** (H-04): Advisor passes `maxTurns: 1` to `reserveTurn()`, enforced at the harness level via Claude Code `initializeFields.maxTurns`. `int? maxTurns` parameter added to `AgentHarness.turn()`, `TurnContext`, and `TurnRunner.reserveTurn()`
- **`/bind` prefix matching** (H-03): `/bind` now resolves task IDs by prefix (consistent with `/accept` and `/reject`), with clear feedback for ambiguous or missing matches
- **TriggerEvaluator double-initialization** (H-02): Refactored to parse triggers and interval as plain fields in `AdvisorSubscriber` constructor, creating a single `TriggerEvaluator` via `late final`
- **`/bind`/`/unbind` in reserved commands** (M-02): Both commands now registered in `isReservedCommand()` – correctly bypass pause handling
- **`SessionScopeConfig.hashCode`** (M-04): Channel keys sorted before hashing to eliminate insertion-order dependence
- **`_extractField()` regex** (M-05): Field name now escaped with `RegExp.escape()` in `AdvisorOutputParser`
- **Config model/effort validation** (M-06): Unrecognized model and effort values produce parse-time warnings across `advisor`, `sessions`, and `governance.crowd_coding` config sections
- **Analyzer warnings** (L-01): Removed unnecessary `!` operator in `advisor_subscriber.dart` and duplicate `dart:io` import in `tasks_page.dart`
- **AdvisorSubscriber EventBus consistency** (L-03): Single `EventBus` instance used consistently for both output routing and event subscriptions

### Changed

- **Version display**: Updated from 0.14.2 to 0.14.3
- **Thread binding store**: `lookupByTask()` signature changed from `ThreadBinding?` to `List<ThreadBinding>` – all callers updated
- **Debounce key**: `MessageQueue` debounce changed from per-session to per-sender-per-session – sender boundaries preserved in queue even with `max_queued: 0` (default)

---

## [0.14.2] – 2026-03-25

Shareable Canvas for Crowd Coding – agent-controlled visual workspace rendered on viewer devices via SSE, accessible via zero-auth share links. Purpose-built for workshop projection and participant phone access.

### Added

#### Phase A – Core Plumbing
- **CanvasService + state model** (S1): In-memory per-session canvas state (`CanvasState`, `CanvasShareToken`, `CanvasPermission`) with SSE broadcast to all connected viewers. Share token lifecycle (create with 24-byte `Random.secure()`, validate, revoke, lazy expiry cleanup). Configurable max SSE connections per session and max HTML size (512KB default)
- **Canvas route handlers + share-token middleware** (S2): shelf `Router` at `/canvas` with three routes: `GET /canvas/:token` (standalone page), `GET /canvas/:token/stream` (SSE), `POST /canvas/:token/action` (interaction injection). `canvasShareMiddleware` validates tokens and returns 404 on all failures (no information leakage). Canvas routes bypass `authMiddleware` via `publicPrefixes`. Per-token action rate limiter (10 req/min)
- **Canvas MCP tool** (S3): `CanvasTool` implementing `McpTool` with five actions: `render` (push HTML), `clear`, `share` (create share link), `present`/`hide` (visibility toggle). Config-driven base URL, default permission, and default TTL

#### Phase B – Standalone Canvas Page
- **Standalone canvas page** (S4): Self-contained Trellis template with all CSS and JS inline (zero external dependencies). Catppuccin dark/light palette via `prefers-color-scheme`. Responsive `clamp()`-based typography for projectors, tablets, and phones. SSE via `EventSource` with auto-reconnect. Nickname dialog for `interact` tokens, `canvas-view-only` CSS for `view` tokens. Connection status indicator (green/yellow/red). CSP nonce-based policy (`script-src 'nonce-{nonce}'`) blocking injected scripts from agent HTML
- **Admin canvas panel + share link management** (S5): Canvas admin page at `/canvas-admin` with sandboxed iframe embed (`sandbox="allow-scripts allow-forms"`). Share link management: generate, copy URL, revoke, list active tokens with labels. QR code generation via `package:qr` (inline SVG). Admin API routes behind `authMiddleware`: `POST/DELETE/GET /api/canvas/share`, `GET /api/sessions/:key/canvas/embed`. Embed endpoint with CSP headers

#### Phase C – Workshop Templates
- **Workshop task board template** (S6): Kanban-style task board fragment with four columns (Queued, Running, Review, Done). Cards show task title, creator name, and relative time-in-state. Running tasks display CSS-animated pulsing indicator. Responsive: 4-column (>1200px), 2-column (600–1200px), stacked (<600px)
- **Workshop stats bar template** (S7): Composable stats bar with token budget progress (color-coded: green <50%, yellow 50–80%, red >80%), task activity counters, top-5 contributor leaderboard (from `Task.createdBy`), and session elapsed clock. `WorkshopCanvasSubscriber` auto-pushes both fragments on `TaskStatusChangedEvent` with 500ms debounce

#### Phase D – Configuration + Documentation
- **Canvas config section** (S8): `CanvasConfig` with nested `CanvasShareConfig` and `CanvasWorkshopConfig` as built-in config section. `base_url` field on `ServerConfig`. 10 `FieldMeta` entries. `ConfigSerializer` additions. Canvas routes conditionally mounted based on `canvas.enabled`
- **Documentation** (S9): Updated crowd coding recipe with canvas config and usage guidance. Workshop facilitation guide updated with canvas setup checklist, H2 resolution, and canvas troubleshooting. System architecture and feature comparison updated. User-facing architecture overview updated

### Changed

- **CSP policy**: Canvas pages use nonce-based `script-src` instead of `unsafe-inline`, preventing XSS from agent-generated HTML rendered via `innerHTML`
- **Version display**: Updated from 0.14.1 to 0.14.2

---

## [0.14.1] – 2026-03-25

Crowd coding workshop polish – targeted UX improvements for multi-user collaborative sessions via Google Chat Spaces.

### Added

- **Informative rate limit rejection message**: Throttled users now see the configured limit, window duration, and an exemption hint (review commands and `/status` are never rate-limited) instead of a generic "too fast" message
- **Queue note in task creation responses**: When `max_concurrent` slots are full, both channel `task:` triggers and `/new` slash commands now append "Queued (will start when a slot opens)" to the response
- **Auto-accept on task completion** (`tasks.completion_action: accept`): New config option that automatically accepts completed tasks using the same merge/push/PR semantics as manual accept. Tasks still transition through `review` state – the system immediately invokes the existing accept path. Default behavior (`review`) is unchanged. Failures are logged and leave the task in `review` for manual intervention

### Fixed

- Recipe (`08-crowd-coding.md`): Corrected loop-detection YAML comment ("without human input" not "without a tool result"), listed all 6 slash commands with IDs in Step 3, updated Step 8 web UI link wording to reflect current state (canvas share link planned for 0.14.2)
- Facilitation guide (`crowd-coding-workshop.md`): H3 (rate limit message) and M1 (queue note) marked as resolved

---

## [0.14.0] – 2026-03-24

Multi-project support & task observability – DartClaw becomes a project-aware agent runtime. Register external git repos, create coding tasks against them, review diffs, and accept results as pushed branches or GitHub PRs. Agent execution becomes queryable and transparent with structured turn traces, event-sourced task timelines, and live progress indicators.

### Added

#### Phase 0 – Prep
- **Reusable Trellis component fragments** (S00): Extracted three high-repetition UI patterns into shared fragments in `components.html`/`components.dart`: metric card (used ~9 times), status badge (used ~15 times), and info card with rows (used ~4 times). All existing call sites migrated. Zero visual regression

#### Phase A – Multi-Project Support
- **Project model + service + configuration** (S01): `Project` domain model in `dartclaw_models` with id, name, remoteUrl, localPath, defaultBranch, credentialsRef, cloneStrategy (shallow/full/sparse), prStrategy (branch-only/github-pr), status enum (cloning/ready/error/stale). `ProjectService` with `Isolate`-based git operations (first DartClaw use of Isolates – clone/fetch/push never block the event loop). `projects:` config section with `ProjectConfig` parser – config-defined projects are read-only via API, runtime-created projects are fully mutable. Implicit `_local` project from `Directory.current.path` always available for backward compatibility. Startup registry reconciliation (config wins on ID collision). Stale clone recovery on restart
- **WorktreeManager integration + auto-fetch** (S02): `WorktreeManager.create(taskId, {project?})` creates worktrees from project clones instead of local repo. `ensureFresh()` fetches with configurable cooldown (default 5 min) and per-project lock to prevent concurrent fetches. `BehaviorFileService` wired to read project's `CLAUDE.md`/`AGENTS.md`. Network failure during fetch proceeds with local state
- **Push-to-remote + PR creation** (S03): `RemotePushService` pushes task branches to remote via `Isolate`. `PrCreator` invokes `gh pr create` as an outpost (subprocess with structured I/O). PR URL stored as `ArtifactKind.pr` task artifact. `branch-only` strategy pushes without PR. Graceful degradation: `gh` not found → push-only with warning artifact containing manual PR instructions. Auth failures leave task in `review` state with error artifact
- **Project API + container mount** (S04): REST API routes `GET/POST/PATCH/DELETE /api/projects`, `POST /api/projects/<id>/fetch`, `GET /api/projects/<id>/status`. Config-defined projects return 403 on PATCH/DELETE. Parent-directory container mount (`<dataDir>/projects/:ro`) with legacy `/project:ro` alias. `DELETE` cascades: cancel running tasks, fail queued/review tasks, remove worktrees, delete clone. `PATCH` blocks URL/branch changes while tasks are active (409 Conflict)
- **Project UI + task selector** (S05): Project management page with status badges (ready/cloning/error/stale), last fetch timestamps, per-project actions (fetch, edit, remove). "Add Project" form with remote URL, name, branch, credentials reference, PR config. Project selector dropdown in "New Task" dialog with clone status indicators. Real-time clone status updates via `ProjectStatusChangedEvent` → SSE `project_status` events. Task cards show project name

#### Phase B – Agent Observability
- **Enriched turn recording** (S06): `AgentObserver.recordTurn()` extended with `turnDuration` (wall-clock via `Stopwatch`), `cacheReadTokens`/`cacheWriteTokens`, and `List<ToolCallRecord>` (per-tool: name, success, durationMs, errorType). Provider normalization: Anthropic `cache_read/creation_input_tokens` → read/write, Codex `cached_input_tokens` → read only, others → 0/0. `ProtocolAdapter` handles normalization
- **Turn trace persistence + query API** (S07): Structured turn records persisted to SQLite `turns` table (id, session_id, task_id, runner_id, model, provider, started_at, ended_at, input/output/cache tokens, is_error, error_type, tool_calls JSON). Async fire-and-forget writes (zero added latency). `GET /api/traces` with filtering by taskId, sessionId, runnerId, model, provider, since/until with pagination. Summary aggregates (totalTokens, traceCount) in response. Token summary section on task detail page

#### Phase C – Task Timeline & Visual Progress
- **TaskEvent model + persistence** (S08): `TaskEvent` with sealed 6-kind enum (`statusChanged`, `toolCalled`, `artifactCreated`, `pushBack`, `tokenUpdate`, `error`). Append-only `task_events` SQLite table with synchronous writes (no event loss on crash). Events captured at all integration points: status transitions, tool calls, artifacts, push-backs, token updates, errors. `TaskEventCreatedEvent` fired on `EventBus`
- **Task timeline UI** (S09): Vertical timeline on task detail page with per-kind icons and formatting. Filter bar: All | Status | Tools | Artifacts | Errors. Auto-scroll to latest event when task is running
- **Live activity + progress + SSE** (S10): `task_progress` SSE event type with progress percentage, current activity (tool name + truncated args via `tool_call_summary.dart`), tokensUsed, tokenBudget. Live activity indicator updates within 1s of harness event. Token-budget-based progress bar ("1,847 / 10,000 tokens (18%)") when budget set, indeterminate pulsing animation when not. SSE throttled to max 1 per second per task
- **Multi-task dashboard enhancements** (S11): Per-task thin progress bar, token consumption text ("1.8K / 10K"), agent assignment badge, compact timeline preview (last 3 events inline with icons). Dashboard subscribes to SSE for all active tasks. Non-running tasks show final token count without progress bar

#### Phase D – Documentation
- **Architecture docs + ADR finalization** (S12): ADR-017 status set to "Accepted". `system-architecture.md` updated with Project subsystem, Isolate usage pattern, package DAG. `data-model.md` updated with Project entity, `turns` table, `task_events` table, `projects.json` lifecycle. `security-architecture.md` updated with credential integration, parent-directory mount, TaskFileGuard scoping. `control-protocol.md` updated with enriched turn data extraction. User guide architecture overview updated. All docs marked "Current through 0.14"

### Changed

- **Credential injection model**: Reference-based credentials (`credentials: github-ssh` in project config) resolved at clone/push time via environment injection (`GIT_SSH_COMMAND` for SSH, `GIT_ASKPASS` for HTTPS tokens). Never stored in config or logs
- **Accept semantics for project-backed tasks**: Project-backed tasks always push to remote – local merge is skipped (the remote branch/PR is the deliverable). `_local` project tasks retain existing local merge semantics
- **Version display**: Updated from 0.13.1 to 0.14.0
- **Stale worktree detection**: `detectStaleWorktrees()` called on startup to clean up orphaned worktrees from crashed tasks

### Fixed

- **Gap review remediation** (post-Codex review): `projectId` now persisted on task creation; diff generation resolves project clone path + `origin/<branch>` as base ref; all cleanup paths use project-aware resolution; tasks created while project is cloning stay queued (not immediately failed); runtime project edits trigger async re-clone on coordinate change; review-state tasks are failed (not preserved) during project deletion; queued tasks correctly failed (not cancelled) on project delete; `tool_call_summary.dart` extracts file path/command context for live activity display

---

## [0.13.1] – 2026-03-24

UX polish & progressive disclosure – the sidebar becomes a clear, self-explanatory navigation surface. Terminology matches user intent, running work is ambient, dismissing a chat is safe by default, and icons are consistent and accessible.

### Added

#### Phase A – Sidebar Polish
- **Rename "Sessions" to "Chats"** (S01): Sidebar section label and "New Session" button updated to "Chats" / "New Chat". Internal models (`SessionType.user`), API endpoints, and storage paths unchanged – display-only rename across sidebar template, Dart rendering, and all wireframes
- **Archive-first × button** (S02): × on active user chats now archives (no confirmation) instead of hard-deleting. New `POST /api/sessions/:id/archive` endpoint mirrors `/resume`. Smooth HTMX OOB swap moves item from Chats to Archived section without page reload. × on archived sessions shows confirmation dialog before permanent deletion. Archiving the currently-viewed chat redirects to `/`. Protected session types (channel, main, task) unaffected
- **Lucide icon system** (S07): Ported 32 Lucide SVG icons from design system to production web UI via CSS `mask-image` data URIs. Replaced ~40 Unicode HTML entity icons across 14 template files. All sidebar nav items render icons via `data-icon` attributes. All icon-only interactive elements have `aria-label` attributes. Icons inherit `currentColor` for theme compatibility and `em` units for scaling. Old icon CSS blocks removed

#### Phase B – Sidebar Intelligence
- **Conditional "Running" sidebar section** (S03): New sidebar section between Channels and Chats showing active/review tasks with live elapsed timers. Pulsing status dot (respects `prefers-reduced-motion`), truncated title, provider badge. Review items show warning indicator + "review" label. Section appears/disappears via SSE task events. Click navigates to `/tasks/<id>`. Guarded by `data-tasks-enabled` attribute to prevent SSE reconnect loops on taskless deployments
- **Feature-aware sidebar navigation** (S04): Sidebar adapts to configured features. System pages (Health, Memory, Scheduling, Tasks) shown/hidden based on service availability. Channels section hidden when no channel services configured. `dev.yaml` shows only Settings; production shows all. All flags default `true` for backward compatibility. Derived from existing service availability – no new config keys

#### Phase C – Onboarding
- **Streamlined getting-started guide** (S05): Restructured from ~182 to <100 lines. Quick Start within first 40 lines. Advanced topics (Docker, WhatsApp, AOT) relocated to dedicated guide pages
- **README quick-start-first** (S06): Quick Start code block before line 15. Features list trimmed from 15+ verbose bullets to 8 concise one-liners

### Changed

- **"Crowd coding" reclassified** (S08): Removed "crowd coding" as an architectural concept – the underlying capabilities (thread binding, runtime governance, emergency controls, sender attribution) are general-purpose primitives. Architecture docs updated: `crowd-coding.md` content folded into `system-architecture.md` and `data-model.md`, then deleted. Code comments and test names updated to reference specific capabilities. User-facing recipe (`08-crowd-coding.md`) unchanged. Ubiquitous language updated
- **Provider credential validation**: Supports OAuth/subscription login – `claude` binary using its own authentication no longer requires `ANTHROPIC_API_KEY`. Codex OAuth tokens detected via `~/.codex/auth.json`. 15s timeout on all binary probes
- **Startup banner**: Now shows provider and model in the ASCII banner and log line
- **Version display**: Updated from 0.9.0 to 0.13.1
- **Dependency bump**: Dart packages (`test`, `lints`, `uuid`, `collection`, `meta`, `fake_async`, `yaml_edit`, `crypto`, `http`, `async`) and frontend libraries (HTMX 2.0.8, DOMPurify 3.3.3, htmx-ext-sse 2.2.4) updated to latest stable
- **Claude brand color**: CLAUDE provider pill uses terracotta/orange (`--color-claude`) instead of terminal green
- **Lazy task pool spawning**: Task harnesses are no longer spawned eagerly at startup. The pool starts with only the primary harness and spawns task runners on-demand when the first task is created, up to `tasks.max_concurrent`. Eliminates ~2s per task runner from startup time when tasks are not in use

### Fixed

- **Sidebar left margin alignment**: Section labels, archive toggle, subsection labels, and dividers now use consistent `var(--sp-4)` left padding matching session items
- **Sidebar toggle aria-label**: `setSidebarOpen()` now updates the hamburger button's `aria-label` between "Open sidebar" and "Close sidebar" on toggle (was static)
- **Running tasks section on session pages**: `sidebarTemplate()` calls on the root and session page handlers now pass `tasksEnabled`, enabling the `data-tasks-enabled` attribute and sidebar SSE connection. Previously only the Tasks dashboard page rendered this attribute
- **S02 archive OOB swap**: Gap review fix – sidebar state preserved correctly after archive; redirect on archiving active session
- **S03 task SSE guard**: Gap review fix – `data-tasks-enabled` attribute prevents SSE reconnect loop on deployments without task service
- **S04 visibility test**: Gap review fix – sidebar visibility assertions aligned with actual server wiring
- **Graceful shutdown hangs** (TD-050): Server no longer hangs on SIGTERM/SIGINT. Root cause: spawned `claude`/`codex` subprocesses could ignore SIGTERM, leaving `process.exitCode` futures pending on the VM event loop. Fix: all three harness implementations (`ClaudeCodeHarness`, `CodexHarness`, `CodexExecHarness`) now escalate from SIGTERM to SIGKILL after a 2-second grace period, then confirm process exit. `ServeCommand` also calls `exit(0)` after clean shutdown as a belt-and-suspenders safeguard

---

## [0.13.0] – 2026-03-22

Multi-provider support – DartClaw can now run Claude Code and Codex (OpenAI) as interchangeable agent harnesses, with heterogeneous worker pools and per-task/per-session provider overrides.

### Added

#### Phase 1 – Foundation
- **Protocol adapter extraction + HarnessFactory** (S01): Extracted `ClaudeProtocolAdapter` from `ClaudeCodeHarness` behind a new `ProtocolAdapter` abstract interface; `HarnessFactory` instantiates harness implementations by provider identifier (`claude`, `codex`); `TurnRunner` and `HarnessPool` now use factory-based construction – zero direct `ClaudeCodeHarness` references remain
- **Canonical tool taxonomy** (S02): `CanonicalTool` enum (`shell`, `file_read`, `file_write`, `file_edit`, `web_fetch`, `mcp_call`) – provider-agnostic tool names; guards (`CommandGuard`, `FileGuard`, `NetworkGuard`) evaluate canonical names instead of raw provider strings; unmapped tools pass through with `provider:name` prefix and fail-closed on security-sensitive guards
- **Provider config + credential registry** (S03): `providers` config section with per-provider `executable`, `pool_size`, and extensible settings; `credentials` config section with environment variable resolution; `CredentialRegistry` extending existing `CredentialProxy` for multi-provider API key management; startup binary/credential validation (missing default provider = error, secondary = warning)

#### Phase 2 – Codex Core
- **CodexProtocol + CodexHarness MVP** (S04): `CodexProtocolAdapter` for `codex app-server`'s bidirectional JSON-RPC JSONL protocol – handles `initialize`/`initialized` handshake, `thread/start`, streaming notifications (`item/agentMessage/delta`, `turn/completed`, `turn/failed`); Codex events map to standard `BridgeEvent` types; `FakeCodexProcess` test double for unit testing without the real binary
- **CodexHarness turn lifecycle + environment** (S05): Thread-per-session management (first turn creates thread, subsequent turns reuse); message history replay from NDJSON store (Codex runs ephemeral – DartClaw owns continuity); system prompt injection via generated `config.toml` with `developer_instructions`; MCP server config pointing to DartClaw's `/mcp` endpoint; per-worker temp directory with `CODEX_HOME`
- **Guard chain integration + approval flow** (S06): Codex approval requests routed through DartClaw's `GuardChain` with canonical tool names – allow → tool executes, deny → tool blocked; Claude Code switched from `--permission-prompt-tool stdio` to `--dangerously-skip-permissions` (hooks still fire – no security regression, eliminates one IPC round-trip per tool call)

#### Phase 3 – Integration & Hardening
- **Crash recovery + capability declaration** (S07): Exponential backoff restart on process exit (matching `ClaudeCodeHarness` pattern); post-crash: new thread created, history replayed, session resumes; harness capability getters (`supportsCostReporting`, `supportsToolApproval`, `supportsStreaming`, `supportsCachedTokens`) for graceful degradation
- **Heterogeneous pool + provider overrides** (S08): Mixed Claude + Codex workers in `HarnessPool` based on per-provider `pool_size`; `tryAcquireForProvider()` routes to matching provider worker (rejects – never falls back to different provider); per-task provider override via `Task.provider` field; per-session provider override at creation time

#### Phase 4 – Polish & Completeness
- **Provider status API + settings page** (S09): `GET /api/providers` endpoint returning configured providers with binary version, credential status, pool size, and default flag; settings page "Providers" section with read-only status display and clear error states for missing binaries/credentials
- **Provider indicators + cost display** (S10): Provider badge in session sidebar, task list, and task detail page; provider-aware cost display – USD cost for Claude, token counts with "cost unavailable" tooltip for Codex; `cached_input_tokens` displayed when available
- **Exec-mode fallback + container support** (S11): Lightweight `CodexExecHarness` using `codex exec --json` for one-shot task execution – `--full-auto --ephemeral`, no approval chain; Dockerfile updated with both `claude` and `codex` binaries (multi-arch with `TARGETARCH` fallback); sandbox interaction matrix documented
- **Architecture docs + ADR finalization** (S12): ADR-016 status set to "Accepted"; ADR-007 addendum documenting Codex prompt injection approach; `system-architecture.md`, `control-protocol.md`, `security-architecture.md` updated for multi-provider; all marked "Current through 0.13"

### Changed

- **Guard evaluation**: All guards now operate on canonical tool names instead of raw provider-specific strings
- **Claude Code permission model**: Switched to `--dangerously-skip-permissions` – guard chain via hooks is the sole interception point (eliminates redundant `can_use_tool` handler)
- **`ProviderIdentity` normalization**: Centralized provider family mapping (`codex-exec` → `codex`) for consistent credential lookup, validation, and UI labeling across the codebase
- **Unmapped tool kind default**: `CodexProtocolAdapter.mapToolName()` maps unknown `file_change` kinds to `CanonicalTool.fileWrite` (fail-closed) instead of returning `null`; aligns exec-mode adapter with app-server adapter
- **`CredentialEntry.toString()`**: Redacts API key value to prevent accidental log exposure
- **Shared protocol utilities**: Extracted duplicated `_stringifyMessageContent` and `_mapValue` helpers into `codex_protocol_utils.dart`

---

## [0.12.0] – 2026-03-21

Crowd Coding – multi-user collaborative AI agent steering via messaging channels. A group of people in a Google Chat Space (or WhatsApp/Signal group) can collaboratively drive an AI agent to build an application.

### Added

#### Phase 0 – Codebase Hardening
- **DartclawServer builder refactor** (S01): Replaced two-phase construction (factory + `setRuntimeServices()`) with builder pattern; extracted route assembly into composable route groups; WhatsApp pairing routes extracted to dedicated file; `server.dart` reduced from 828 to ~400 LOC
- **Task event centralization + optimistic locking** (S02): `TaskStatusChangedEvent` fired from `TaskService.updateStatus()` only – removed duplicate firing from scattered callers; `version` column on tasks table with conflict detection on stale updates; harness spawned with `--setting-sources` constraints
- **ChannelTaskBridge extraction** (S03): Extracted task logic (trigger parsing, review dispatch, recipient resolution) from `ChannelManager` into dedicated `ChannelTaskBridge`; consolidated duplicate recipient resolution; `ChannelManager` reduced from 487 to ~200 LOC
- **ServiceWiring decomposition** (S04): Split `service_wiring.dart` (1,741 LOC) into domain-specific modules (`SecurityWiring`, `ChannelWiring`, `TaskWiring`, `SchedulingWiring`, `StorageWiring`) with thin coordinator; cleaned 73 `catch (_)` silent catches; removed `ignore_for_file: implementation_imports` from all files

#### Phase A – Sender Attribution & Identity
- **Sender attribution end-to-end** (S05): `Task.createdBy` field with sender identity extraction from channel messages; "Created by" display in task list and Google Chat Cards v2 notifications; sender prefix in task detail chat view

#### Phase B – Thread-Bound Task Sessions
- **ThreadBinding model + thread-aware routing** (S06): Channel-agnostic `ThreadBinding` model mapping `(channelType, threadId) → (taskId, sessionKey)`; bound-thread messages route to task sessions, unbound messages route to shared session; JSON persistence with atomic writes
- **Binding lifecycle + thread commands** (S07): Auto-unbind on terminal task states; idle timeout cleanup; thread commands (accept/reject/push back in bound threads without specifying task ID)

#### Phase C – Runtime Governance
- **Governance config + rate limiting** (S08): `GovernanceConfig` section; `SlidingWindowRateLimiter` – per-sender and global turn rate limiting (admin exempt); all governance features default disabled for backward compatibility
- **Token budget enforcement** (S09): Daily token budget via existing `UsageTracker`; warn mode at 80%, block mode at 100%; midnight reset; per-sender budget tracking
- **Loop detection** (S10): Three-mechanism `LoopDetector` – turn chain depth limit, token velocity tracking, tool fingerprinting (repeated tool call patterns); configurable thresholds, all default disabled

#### Phase D – Emergency Controls
- **Emergency stop** (S11): `/stop` slash command – aborts all in-flight turns, cancels running tasks, admin-only authorization
- **Pause/resume** (S12): `/pause` and `/resume` slash commands – queues messages in-memory during pause, structured per-sender concatenation drain on resume, partitioned by session

#### Phase F – Documentation
- **Crowd coding recipe** (S13): User-facing recipe at `docs/guide/recipes/08-crowd-coding.md` – end-to-end crowd coding setup guide

#### Phase G – Config Restructure
- **`features:` config namespace** (S14): Crowd coding and thread binding config moved under `features:` namespace; prepares for future plugin system (`plugins:` reserved for third-party)

### Changed

- **Architecture docs updated**: `system-architecture.md`, `security-architecture.md`, `data-model.md` updated for crowd coding; new `crowd-coding.md` architecture deep-dive; all marked "Current through 0.12"

---

## [0.11.0] – 2026-03-21

Google Chat Space full participation – DartClaw can now receive ALL messages in Google Chat Spaces without requiring @mention, using Google Workspace Events API + Cloud Pub/Sub.

### Added

#### Phase 1 – Foundation
- **Configuration model extension** (S01): `PubSubConfig` and `SpaceEventsConfig` nested config sections on `GoogleChatConfig`; `ConfigMeta` registration; cross-field validation (enabling space events requires Pub/Sub fields); all new sections default to disabled – fully backward compatible
- **Cloud Pub/Sub pull client** (S02): `PubSubClient` (401 LOC) – REST API v1 pull client with configurable poll interval, batch pull (up to 100 messages), immediate ack/nack, exponential backoff on transient errors (429, 5xx, max 32s), graceful shutdown (drain in-flight within 5s), health reporting (last pull timestamp, consecutive error count); zero new dependencies – direct REST via `GcpAuthService`

#### Phase 2 – Core Pipeline
- **Workspace Events subscription manager** (S03): `WorkspaceEventsManager` (591 LOC) – creates/renews/deletes Google Workspace Events API subscriptions; persists subscription metadata to JSON with atomic writes; proactive renewal at 75% of TTL (1-hour buffer on 4-hour default); startup reconciliation (renew active, recreate expired, prune orphaned); rate-limit aware
- **CloudEvent message adapter** (S04): `CloudEventAdapter` (300 LOC) – parses Pub/Sub CloudEvent payloads into `ChannelMessage` objects; handles `google.workspace.chat.message.v1.created` events; filters bot self-messages; batch processing support
- **Message deduplication** (S05): `MessageDeduplicator` (60 LOC) in `dartclaw_core` – bounded FIFO with configurable capacity (default 1000); first-seen-wins prevents double-processing when @mentioned messages arrive via both webhook and Pub/Sub paths

#### Phase 3 – Integration & Hardening
- **Space join/leave automation + API** (S06): `ADDED_TO_SPACE` webhook auto-subscribes via `WorkspaceEventsManager`; `REMOVED_FROM_SPACE` auto-unsubscribes; REST API endpoints (`GET/POST /api/google-chat/subscriptions`, `DELETE` with body-based `spaceId`) for manual operator control
- **Graceful degradation + health** (S07): `PubSubHealthReporter` tracks Pub/Sub status and surfaces it to health endpoint and dashboard; automatic fallback to webhook-only mode if Pub/Sub becomes unavailable; auto-recovery when connectivity restores

### Changed

- **Health dashboard**: Pub/Sub status section added – shows pull status, last pull timestamp, active subscription count, degradation warnings
- **`docs/guide/use-cases/`** renamed to **`docs/guide/recipes/`**

---

## [0.10.2] – 2026-03-19

Composed config model – decomposed `DartclawConfig` from a 72-field flat class into typed section classes.

### Changed

- **Typed config sections** (S01): 14 typed section classes extracted into `packages/dartclaw_core/lib/src/config/` – `ServerConfig`, `AgentConfig`, `AuthConfig`, `GatewayConfig`, `SessionConfig`, `ContextConfig`, `SecurityConfig`, `MemoryConfig`, `SearchConfig`, `TaskConfig`, `SchedulingConfig`, `WorkspaceConfig`, `LoggingConfig`, `UsageConfig`; each section owns its fields, defaults, and YAML parsing
- **Composed `DartclawConfig`** (S02): `DartclawConfig` rewritten from 72 flat fields to 16 composed section fields; section accessors replace top-level getters
- **Consumer migration** (S03): ~280 access sites across all packages migrated from flat-field access (`config.port`, `config.authToken`) to section-based access (`config.server.port`, `config.auth.token`)
- **Config pipeline updated** (S04): `ConfigSerializer` updated for section-based serialization and deserialization; `ConfigMeta`, `ConfigValidator`, and `ConfigWriter` unchanged (operate on flat YAML paths as before)

### Added

- **Extension config registration** (S05): `registerExtensionParser()` API for P7 custom config sections; typed `extension<T>()` lookup on `DartclawConfig`; enables third-party packages to register and retrieve their own config sections without modifying core

### Removed

- **Deprecated forwarding getters** (S06): all `@Deprecated` flat-field forwarding getters on `DartclawConfig` removed; `dart analyze` clean across all packages; 2,205 tests pass

---

## [0.10.1] – 2026-03-17

SDK architecture hardening before publish.

### Changed

- `dartclaw_core`: removed the config ↔ channel cycle by introducing a neutral `src/scoping/` module for channel config and session scope types, then removed the residual `channel ↔ scoping` edge by moving `ChannelType` to a neutral runtime module
- `dartclaw_core`: narrowed the public barrel while keeping it self-contained; types still referenced by exported public APIs remain available from `package:dartclaw_core/dartclaw_core.dart`, while deeper internals continue to require `package:dartclaw_core/src/...` imports
- `dartclaw_core`: `ChannelManager` now depends on `TaskCreator` / `TaskLister` callbacks instead of the concrete task service
- `dartclaw_server`: `TaskService` and `GoalService` now live here instead of `dartclaw_core`

### Fixed

- First-party packages and tests now compile and run cleanly against the narrowed core barrel
- Wrapper packages now re-export the core types their public APIs expose, so downstream consumers no longer need `dartclaw_core/src/...` imports for channel packages or `dartclaw_testing`
- Google Chat session-key test expectation updated to match the current default DM scope (`perChannelContact`)

## [0.10.0] – 2026-03-16

Design system overhaul, context management foundations, restricted session hardening.

### Added

#### Phase A – Design System Implementation
- **Token alignment** (S01): production `tokens.css` replaced with full design system spec – 7 surface levels (`pit` through `surface2`), hue-aware blue-violet tint shadows, snappy easing curve, `--transition-glow`, light theme semantic color alignment
- **Base, shell & animations** (S02): body diagonal gradient background, mobile sidebar `translateX` slide animation (replacing instant show/hide), sidebar scrim `<button>` with opacity transition, logo gradient text animation (accent→info→accent, 6s)
- **Container taxonomy** (S03): 4 well types (`.well`, `.well-deep`, `.well-content`, `.well-flush`) and 8 card types (default, sunken, elevated, active, panels, metric, tint, featured) with sub-elements, hover effects, and free nesting
- **Status indicators & gradient dividers** (S04): status dots with glow animations (live/error/warning/idle), restyled status badges (pill shape, semantic variants, muted), status pills with gradient fill, scanning bar (animated gradient sweep), gradient dividers (fade and center)
- **Accessibility & reduced motion** (S05): comprehensive `@media (prefers-reduced-motion: reduce)` disabling all animations and transitions; `.sr-only` utility; focus ring treatments on interactive elements; WCAG AA contrast verification for both themes
- **Template migration** (S06): all 18 Trellis templates migrated to new container taxonomy – health dashboard metrics → `.card-metric`, settings cards → card with `.card-header`, task items → `.card-tint-*`, chat code blocks → `.well-deep`; legacy class aliases removed

#### Phase B – Context Management Tier 1
- **Compact instructions** (S07): `# Compact instructions` section appended to system prompt via `BehaviorFileService.composeSystemPrompt()`; configurable via `context.compact_instructions` in `dartclaw.yaml`; included for long-running sessions (web, channel DM, long cron), skipped for short-lived sessions; "Context" section in settings UI
- **Exploration summaries** (S08): `ExplorationSummarizer` produces deterministic structural summaries for files exceeding `context.exploration_summary_threshold` (default 25K tokens); JSON/YAML → key-path + value-type schema; CSV/TSV → column names + row count + samples; source code → top-level declarations; silent fallback to `ResultTrimmer` head+tail for unrecognized types or parse failures
- **Context warning banner** (S09): `ContextMonitor.checkThreshold()` emits SSE `context_warning` event when context usage exceeds `context.warning_threshold` (default 80%); dismissable web UI banner; one-shot per session; per-session scope; `ConfigMeta` registered as live-mutable

#### Phase C – Restricted Session Hardening
- **Restricted session env flag** (S10): `CLAUDE_CODE_SIMPLE=1` passed to `claude` binary for restricted container sessions; disables MCP server loading, hook execution, and CLAUDE.md file loading; workspace and direct sessions unaffected

### Changed
- **Design system tokens**: all CSS custom properties now follow the full design system spec palette; shadows use `rgba(9,9,26,...)` hue-aware tints instead of plain black
- **Sidebar interaction model**: mobile sidebar uses CSS transform transitions instead of JS display toggle; scrim is a semantic `<button>` element driven by CSS combinators
- **Status dot class names**: old `.status-dot.active` / `.status-dot.error` patterns replaced with BEM-style `.status-dot--live` / `.status-dot--error` modifiers (no aliases)

### Fixed
- TD-038: context window usage warning now surfaces to user before session becomes unresponsive

## [0.9.1] – 2026-03-16

Scheduling unification, model/effort overrides, config consistency fixes.

### Added

- **Unified scheduling** (F01): `scheduling.jobs` now supports both `prompt` and `task` job types via a `type` field; `automation.scheduled_tasks` is a deprecated alias – existing configs are converted automatically with a deprecation warning
- **Per-job model/effort overrides** (F02): prompt jobs support `model` and `effort` fields; `ScheduleService` passes overrides to turn dispatch so individual cron jobs can run on a different model or effort level than the global default
- **Per-task overrides** (F03): `ScheduledTaskDefinition` accepts `model`, `effort`, and `token_budget` fields; `ScheduledTaskRunner` merges these into task creation config
- **`agent.effort` config field**: per-agent effort level (`low`, `medium`, `high`, `max`); propagated through `HarnessConfig` to the `--effort` flag on harness spawn
- **Bare model aliases**: `opus`, `sonnet`, `haiku`, and context-window suffixes (`opus[1m]`) accepted as `model` values throughout config; mapped to full model IDs at harness spawn
- **`ScheduledJobType` enum**: `ScheduledJob.fromConfig()` factory with unified `prompt`/`task` branching; task jobs carry a resolved `ScheduledTaskDefinition` instead of a prompt string
- **Missing `ConfigMeta` fields registered**: `search.qmd.host`, `search.qmd.port`, `search.default_depth`, `logging.file`, `logging.redact_patterns`

### Changed

- **Session scope default**: `SessionScopeConfig.defaults()` now uses `DmScope.perChannelContact` (was `DmScope.perContact`); each channel gets its own DM session per contact
- **Agent tool defaults**: non-search agents with no `tools` configured now default to an empty allowlist and log a startup warning; search agents (`id: search`) continue to default to `[WebSearch, WebFetch]`
- **`agent.effort` is now a constrained enum** in `ConfigMeta` (`low`, `medium`, `high`, `max`); the settings UI renders it as a select instead of a free-text input
- **Settings memory field corrected**: `memory_max_bytes` form field renamed to `memory.max_bytes` to match `ConfigMeta` and the config API JSON shape
- **Task CRUD API unified**: `/api/scheduling/tasks` POST/PUT/DELETE now read and write `scheduling.jobs` (type=task entries) instead of the deprecated `automation.scheduled_tasks` path; task jobs created or edited through the web UI are stored under the canonical schema
- **`delivery` not required for task jobs**: `POST /api/scheduling/jobs` with `type: task` no longer requires a `delivery` field
- **Job lookup by `id` or `name`**: job CRUD routes (`PUT`/`DELETE /api/scheduling/jobs/<id>`) resolve jobs by either the `id` or `name` field, consistent with how docs-authored configs use `id:`
- **Scope YAML normalization**: `DmScope` and `GroupScope` now accept both snake_case and kebab-case in YAML; values are normalized to kebab-case on parse

### Fixed

- **`configJson.budget` deprecation warning**: `TaskExecutor` logs a deprecation warning when a task config uses the old `budget` key; use `tokenBudget` instead
- `memory_max_bytes` removed from `ConfigMeta` (superseded by `memory.max_bytes` since 0.6); submitting the old key via config API now returns a validation error instead of silently writing an unknown field

### Removed

- `context_1m` model alias removed from config parser (use `opus[1m]` or `sonnet[1m]`)

## [0.9.0] – 2026-03-15

Package decomposition, SDK publish-readiness, channel-to-task integration, Google Chat enhancements, cookbook audit fixes.

### Added

#### Phase A – Package Decomposition
- **Channel config decoupling** (S01): `ChannelConfigProvider` interface; `TextChunker`, `MentionGating`, `ChannelConfig` moved to core channel base; channel-specific configs isolated from core config barrel
- **`dartclaw_security` package** (S02): guard framework extracted from core (~1,936 LOC); `Guard`, `GuardContext`, `GuardVerdict`, `GuardChain`, all concrete guards, `GuardAuditSubscriber`; callback-based decoupling for event firing (wired at server layer); zero dependency on core
- **`dartclaw_whatsapp` package** (S03): WhatsApp channel extracted from core (~1,078 LOC); `WhatsAppChannel`, `WhatsAppConfig`, `GowaManager`, response formatter, media extractor
- **`dartclaw_signal` package** (S04): Signal channel extracted from core (~1,000 LOC); `SignalChannel`, `SignalConfig`, `SignalCliManager`, `SignalSenderMap`, `SignalDmAccess`
- **`dartclaw_google_chat` package** (S05): Google Chat channel extracted from core (~595 LOC); `GoogleChatChannel`, `GoogleChatConfig`, `GcpAuthService`, `GoogleChatRestClient`; removes `googleapis_auth` from core's transitive dependency graph
- **Leaf services moved to server** (S06): `BehaviorFileService`, `HeartbeatScheduler`, `SelfImprovementService`, `WorkspaceService`, `WorkspaceGitSync`, `SessionMaintenanceService`, `UsageTracker` moved from core to server (~1,278 LOC); core reduced to ≤8,000 LOC
- **`dartclaw_config` package** (S09): config subsystem extracted from server (~1,335 LOC); `ConfigMeta`, `ConfigValidator`, `ConfigWriter`, `ScopeReconciler`; usable from both server and CLI
- **`dartclaw_testing` package** (S09): test doubles for SDK consumers; `FakeAgentHarness`, `InMemorySessionService`, `InMemoryTaskRepository`, `FakeChannel`, `FakeGuard`, `TestEventBus`, `FakeProcess`; example test in package
- **Extension APIs** (S09): `server.registerGuard()`, `server.registerChannel()`, `server.onEvent<T>()` – power user hooks callable before `server.start()`; documented in umbrella README

#### Phase B – SDK Publish-Readiness
- **Package metadata** (S10): MIT LICENSE added to all packages; `repository`, `homepage`, `issue_tracker`, `topics` in all pubspecs; lock-step versioning strategy; per-package CHANGELOGs with 0.9.0 entries
- **Package READMEs** (S11): focused READMEs for all packages (purpose, installation, minimal usage, API reference link); umbrella README rewritten as pub.dev landing page with architecture overview, quick start, package choice table; server + CLI framed as reference implementations
- **Doc comments + pana** (S12): `///` doc comments on all barrel-exported symbols (~50); expanded doc comments on data model classes; `example/` directories with recognized entrypoints; pana validation on zero-dependency packages

#### Phase C – SDK Documentation
- **SDK documentation** (S13): Quick Start guide (`docs/sdk/quick-start.md`) – minimal working agent in <30 lines; Package Choice Guide (`docs/sdk/packages.md`) – decision tree for consumer profiles; `single_turn_cli` runnable example project; repo README with dual-track navigation (User Guide + SDK Guide)

#### Phase D – Channel-to-Task Integration
- **Task trigger config** (S14): per-channel `task_trigger` section in `dartclaw.yaml` (enabled, prefix, default_type, auto_start); `ConfigMeta` registration; trigger parser (prefix-based, case-insensitive, start-of-message only); config API and settings UI toggles
- **Channel→task bridge + notifications** (S15): task trigger messages intercepted in `ChannelManager` before `MessageQueue`; task created via `TaskService.create()` with expanded `TaskOrigin` (recipientId, channelType, contactId); acknowledgment sent to originating channel; `TaskLifecycleEvent` notifications routed to originating channel only; best-effort delivery with logged failures
- **Review-from-channel** (S16): accept/reject tasks via channel message; exact-match parsing ("accept"/"reject" with optional task ID); shared `TaskReviewService` extracted from HTTP route handler; disambiguation prompt for multiple tasks in review; merge conflict → "Review in web UI" fallback

#### Phase E – Google Chat Enhancements
- **Google Chat Cards v2** (S17): `ChatCardBuilder` in `dartclaw_google_chat`; task notification cards (title, status badge, description, Accept/Reject buttons); `CARD_CLICKED` webhook handling; button payloads use flat `Map<String, String>` parameters; plain text fallback; card description truncation at ~2,000 chars
- **Google Chat slash commands** (S18): `/new <description>` → create task, `/reset` → archive session, `/status` → show active tasks/sessions; compatibility parser for both `MESSAGE+slashCommand` and `APP_COMMAND` event shapes; Cards v2 responses

#### Cookbook Audit Fixes
- **Announce delivery** (S19): `DeliveryService` class replaces standalone `deliverResult()` stub; cron job results broadcast to connected SSE web clients + active DM contacts on all registered channels; best-effort channel delivery with per-target error handling; deprecated `deliverResult()` retained for backward compat
- **Memory consolidator extraction** (S19): `MemoryConsolidator` extracted from `HeartbeatScheduler`; shared between heartbeat and `ScheduleService`; post-cron consolidation runs after successful jobs when MEMORY.md exceeds threshold
- **Memory config unification** (S19): `memory.max_bytes` as canonical nested key; backward-compatible fallback to top-level `memory_max_bytes` with deprecation warning; CLI override support for `memory.pruning.*` fields
- **Contact identifier documentation** (S19): WhatsApp JID format (`<phone>@s.whatsapp.net`, `<group-id>@g.us`) documented in `whatsapp.md`; Google Chat resource names (`users/<id>`, `spaces/<id>`) documented in `google-chat.md`

#### Recipes
- **Personal Assistant composite guide**: `docs/guide/recipes/00-personal-assistant.md` – turnkey setup combining morning briefing, knowledge inbox, daily journal, nightly reflection; "Day in the Life" 24-hour walkthrough; complete `dartclaw.yaml` + behavior files; step-by-step getting started
- **Troubleshooting guide**: `docs/guide/recipes/_troubleshooting.md` – common issues for scheduled jobs, memory, git sync, channels, cost optimization
- **Common patterns expanded**: heartbeat vs cron comparison table; monitoring guide (dashboards, logs, agent metrics); concrete SOUL.md example; session maintenance reference; channel-to-task integration guide

### Changed
- **Umbrella re-exports**: `dartclaw` umbrella now re-exports core + security + all channel packages; individual package imports work independently
- **Package DAG**: `dartclaw_core` reduced from ~12,500 LOC to ≤8,000 LOC; zero circular dependencies between extracted packages
- **Config guide updated**: unified Memory section with `memory.max_bytes` (preferred) and `memory_max_bytes` (deprecated alias); `memory.pruning.*` documented
- **Use-case guides updated to 0.9**: all 7 guides audited for config accuracy; `guards.content_guard` → `guards.content`; multi-channel references (WhatsApp/Signal/Google Chat); session scoping and maintenance config; task system and task triggers; announce delivery status noted
- **Example configs updated**: `personal-assistant.yaml` expanded with sessions, maintenance, content guard, input sanitizer, multi-channel comments, task triggers; `production.yaml` model references simplified

### Fixed
- **`announce` delivery stub**: `delivery: announce` was a no-op since 0.2 – now routes results to SSE clients and channel DM contacts
- **Memory consolidation gap**: consolidation only ran during heartbeat; now also runs after successful cron jobs via shared `MemoryConsolidator`
- **`memory_max_bytes` schema inconsistency**: related memory settings split across top-level and nested config; unified under `memory:` section with backward compat
- **Use-case guide `content_guard` references**: guides 04 and 05 used renamed config key `content_guard` instead of `content`
- **Internal session keys exposed in guides**: removed `agent:main:cron:<jobId>:<ISO8601>` format from user-facing workflow descriptions

### Documentation
- **Architecture docs**: `system-architecture.md` updated with new package DAG; `security-architecture.md` updated for `dartclaw_security` package extraction
- **SDK docs**: Quick Start, Package Choice Guide, runnable example project
- **Channel guides**: WhatsApp JID format, Google Chat resource name format, contact identifier sections
- **Configuration guide**: Memory section with `max_bytes` + `pruning`; deprecated `memory_max_bytes` documented
- **Use-case cookbook**: 2 new guides (composite PA, troubleshooting); 9 existing guides updated for 0.9 accuracy

---

## [0.8.0] – 2026-03-08

Task orchestration, parallel execution, coding tasks with git worktree isolation, task dashboard, Google Chat channel, agent observability. Post-implementation security hardening, performance, and documentation.

### Added
- **PageRegistry + SDK API** (S01): `DashboardPage` abstract class + `PageRegistry` with `register()`, `resolve()`, `navItems()`; all system pages migrated to registry-based registration; `server.registerDashboardPage()` SDK API for external page plugins
- **Per-profile containers** (S02): per-type container isolation (ADR-012); `workspace` profile (workspace:rw, project:ro) and `restricted` profile (no workspace mount); deterministic naming via `ContainerManager.generateName()`; `ServiceWiring` manages both profiles
- **Task domain model** (S03): `TaskStatus` enum (9 states: draft/queued/running/interrupted/review/accepted/rejected/cancelled/failed) with validated state machine transitions; `TaskType` enum (coding/research/writing/analysis/automation/custom); `Task` + `TaskArtifact` value classes
- **Task persistence** (S04): `TaskService` with SQLite persistence in `tasks.db` (WAL mode); CRUD + lifecycle operations; list queries filterable by status and type
- **Task REST API** (S05): full lifecycle API – `POST /api/tasks`, `GET /api/tasks`, `GET /api/tasks/<id>`, start/checkout/cancel/review actions, artifact endpoints; `TaskStatusChangedEvent` + `TaskReviewReadyEvent` fired via event bus
- **Task executor** (S06): `TaskExecutor` polls queued tasks (FIFO); `SessionKey.taskSession(taskId)` factory; `ArtifactCollector` gathers outputs by type; push-back injects comment and re-queues; task sessions hidden from main sidebar
- **HarnessPool + TurnRunner** (S07): `TurnRunner` extracted from `TurnManager`; `HarnessPool` manages multiple `AgentHarness` instances with acquire/release lifecycle; configurable `tasks.max_concurrent` (default: 3); per-session turn serialization
- **Container dispatch routing** (S08): task type → security profile routing (research → `restricted`, others → `workspace`); `ContainerStartedEvent` / `ContainerCrashedEvent`; container crash transitions in-flight tasks to `failed`
- **WorktreeManager** (S09): git worktree lifecycle – `create(taskId, baseRef)` creates `dartclaw/task-<id>` branch; `FileGuard` integration for worktree path isolation; `--directory` flag passed to `claude` binary; stale detection; configurable base ref via `tasks.worktree.base_ref`
- **Diff review + merge** (S10): diff artifact generated from worktree vs base branch; structured diff data (file list, additions, deletions, hunks); configurable merge strategy (`squash`/`merge` via `tasks.worktree.merge_strategy`); accept → squash-merge + cleanup; merge conflicts keep task in `review` with conflict details
- **Task dashboard** (S11): `/tasks` page registered via `PageRegistry`; filterable list by status/type; running task status cards with elapsed time; SSE live updates; review queue at `/tasks?status=review`; sidebar badge count for pending reviews
- **Task detail page** (S12): `/tasks/<id>` with embedded chat view, type-specific artifact panel (markdown, structured diff), Accept/Reject/Push Back review controls, "New Task" form with type-conditional fields
- **Scheduled tasks** (S13): new `task` job type alongside existing `prompt`; cron fires → auto-creates task with `autoStart: true`; completed tasks enter review queue; scheduling UI updated for task-type jobs
- **Google Chat config + auth** (S14): `GoogleChatConfig` model with YAML parsing; GCP service account OAuth2 (inline JSON / file path / env var); inbound JWT verification (app-url OIDC + project-number self-signed modes); 10min certificate cache
- **Google Chat channel** (S15): `GoogleChatChannel` implementing `Channel` interface; webhook handler at `POST /integrations/googlechat` with JWT verification; Chat REST API client (send, edit, download); per-space rate limiting (1 write/sec); typing indicator pattern for async turns; message chunking at ~4,000 chars
- **Google Chat session + access** (S16): session keying via `SessionScopeConfig.forChannel("googlechat")`; `DmAccessController` reuse (pairing/allowlist/open/disabled); mention gating; `ServiceWiring` registration
- **Google Chat config UI** (S17): `/settings/channels/google_chat` channel detail page; mode selectors, allowlist editor, mention toggle, connection status; config API extended for Google Chat fields
- **Goal model** (S18): `Goal` class (id, title, parentGoalId, mission); `goals` table in `tasks.db`; tasks reference goals via `goalId`; goal + parent goal context injection into task sessions (~200 tokens, 2 levels max); `POST/GET/DELETE /api/goals`
- **Agent observability** (S19): `AgentObserver` tracks per-harness metrics (tokens, turns, errors, current task); `GET /api/agents` + `GET /api/agents/<id>` endpoints; pool status (active/available/max); agent overview section on `/tasks` with SSE live updates
- **Google Chat user guide**: `docs/guide/google-chat.md` – setup, GCP auth, request verification modes, DM/group access, troubleshooting
- **Tasks user guide**: `docs/guide/tasks.md` – task types, lifecycle, review workflow, coding tasks, scheduling integration, configuration
- **Guard audit configurable retention**: `guard_audit.max_retention_days` config (default 30); date-partitioned audit files with scheduled retention cleanup
- **Task artifact disk reporting**: per-task `artifactDiskBytes` in task API responses; aggregate metric on health dashboard
- **Merge conflict UX**: task detail shows conflicting files list + resolution instructions when conflict artifact exists
- **Message tail-window loading**: `getMessagesTail()` + `getMessagesBefore()` APIs; initial chat/task-detail load returns last 200 messages; "Load earlier messages" button for backward pagination
- **Write queue backpressure**: `BoundedWriteQueue` caps pending writes at 1000; warning at 80% capacity; explicit overflow error (no silent drops)

### Security
- **Cookie `Secure` flag**: `auth.cookie_secure` config controls `Secure` attribute on session cookies; enables safe deployment behind TLS
- **Timing side-channel fix**: `constantTimeEquals` no longer leaks string length – pads shorter input to match longer before constant-time byte comparison
- **Auth rate limiting**: `AuthRateLimiter` returns 429 after 5 failed auth attempts per minute; `FailedAuthEvent` fired on all auth failure paths (gateway, login, webhook); successful auth resets counter
- **Auth trusted-proxy model**: `auth.trusted_proxies` config (list of IPs); `X-Forwarded-For` only accepted when connecting socket IP is in the trusted list; defaults to socket address for direct deployments
- **CommandGuard hardening**: broadened interpreter escape patterns to catch combined flag forms (`bash -lc`, `bash -xc`, `sh -lc`); third match path checks interpreter escapes and pipe targets against original command text before quote normalization; blocks `bash -lc 'rm -rf /'` and `cat script | 'bash -x'`

### Changed
- **MessageService cursor tracking**: in-memory `_lineCounts` map for O(1) cursor assignment on insert; one-time file scan on first access per session
- **KvService write-through cache**: reads served from in-memory cache after initial load; cache invalidated on write failure; atomic write pattern preserved
- **Shared `WriteOp`**: extracted from duplicated `_WriteOp` in `MessageService` and `KvService` to `write_op.dart` (internal, not public API)
- **DartclawServer fail-fast validation**: missing required runtime services for enabled features now throw `StateError` at handler build time

### Fixed
- **Task executor parallel dispatch**: pool-mode scheduling now dispatches across all compatible idle runners instead of waiting for one task to finish before starting the next
- **Task cancel propagation**: cancelling a running task now forwards cancellation to the active turn before returning the UI to the task list
- **Squash-merge conflict cleanup**: coding-task review no longer uses `git merge --abort` after `git merge --squash`; squash conflicts now restore state with a squash-safe reset path
- **Login fallback deep links**: browser auth redirects now preserve the requested route via `/login?next=...`, and successful manual sign-in returns to that route
- **Settings Google Chat status**: the settings page now receives live config context and can show configured Google Chat instances even when the channel is not connected
- **Task SSE bootstrap**: the client only opens `/api/tasks/events` when the shell actually renders task UI or the task badge
- **Task detail live refresh**: `/tasks/<id>` now transitions from draft to queued/running state without requiring a manual reload; task SSE refreshes target the active detail page and queued/running detail views use a scoped refresh fallback while a session is being attached
- **Queued task UX**: task detail pages show an explicit queued-state shell and more accurate no-session copy while waiting for a runner
- **Token deep-link bootstrap**: `?token=<valid>` sign-in now works on any GET route, not just `/`, and redirects back to the original path without the token while preserving other query params
- **WhatsApp sidecar adoption**: the server now adopts an already healthy external GOWA service instead of spawning into an occupied port and falling into a reconnect loop

### Tests
- Added regression coverage for parallel task dispatch, squash-vs-merge conflict cleanup, login `next` handling, settings Google Chat configured state, and the repaired dashboard route test harness
- Added task detail template coverage for queued-state rendering and made template tests workspace-root-safe
- Added auth middleware coverage for deep-link token bootstrap and query-param preservation
- Added `GowaManager` coverage for adopting an already healthy external service without spawning
- Added `auth_utils` unit tests for `constantTimeEquals`, `readBounded`, and `requestRemoteKey` trust-boundary cases (direct, trusted proxy, spoofed header)
- Added `AuthRateLimiter` unit tests (threshold, expiry, reset)
- Added `CommandGuard` regression tests for multi-word quoted wrapper bypasses and combined `-lc`/`-xc` flag forms

### Documentation
- Updated the UI smoke test to match the current System navigation and tabbed Settings editor
- Extended UI smoke coverage for `/tasks`, task detail progression, and `/memory`; corrected smoke-test numbering after the audit pass
- Closed the remaining 0.8 validation ledger gaps for empty-task and channel-enabled wireframes after live browser verification

---

## [0.7.0] – 2026-03-09

Session scoping, session maintenance, event bus infrastructure, channel DM access management.

### Added
- **Configurable session scoping** (S02): `SessionScopeConfig` model with `DmScope` (`shared`, `per-contact`, `per-channel-contact`) and `GroupScope` (`shared`, `per-member`) enums; parsed from `sessions:` block in `dartclaw.yaml`; per-channel overrides via `sessions.channels.<name>`; registered in `ConfigMeta` for API exposure
- **Session maintenance service** (S05): `SessionMaintenanceConfig` + `SessionMaintenanceService` – 4-stage pipeline (prune stale → count cap → cron retention → disk budget); `warn`/`enforce` mode; configurable thresholds for `prune_after_days`, `max_sessions`, `max_disk_mb`, `cron_retention_hours`; scheduled via internal cron job (default daily 3 AM)
- **CLI cleanup command** (S06): `dartclaw sessions cleanup` with `--dry-run` and `--enforce` flags; structured summary output (sessions archived, deleted, disk reclaimed)
- **Session scope settings UI** (S07): "Sessions" section on `/settings` with DM/group scope selectors and per-channel overrides; session scope section on channel detail pages (`/settings/channels/<type>`); restart-required banner for scope changes
- **Sidebar archive separation** (S08): collapsible "Archived" subsection with count badge; DM/Group channel subsections; `localStorage` persistence for collapse state
- **Auto-create group sessions** (S09): `GroupSessionInitializer` pre-creates sessions for allowlisted groups on startup and config changes via `EventBus`
- **EventBus** (S10): typed event bus using `StreamController.broadcast()`; sealed `DartclawEvent` hierarchy – `GuardBlockEvent`, `ConfigChangedEvent`, `SessionCreatedEvent`, `SessionEndedEvent`, `SessionErrorEvent`; wired as singleton in `service_wiring.dart`
- **Event bus migrations** (S11): guard audit logging, config change propagation, and session lifecycle all migrated from direct coupling to event bus subscribers
- **Unified DM access controller**: shared `DmAccessController` in `dartclaw_core/channel/`; Signal gains `pairing` mode; `DmAccessMode` enum (`open`, `disabled`, `allowlist`, `pairing`) shared across both channels; Signal allowlist accepts phone numbers and ACI UUIDs
- **Channel access config API**: `GET/PATCH /api/config` includes channel DM/group access fields; dedicated allowlist CRUD (`GET/POST/DELETE /api/config/channels/<type>/dm-allowlist`); live allowlist changes without restart
- **Channel access config UI**: `/settings/channels/whatsapp` and `/settings/channels/signal` detail pages; DM mode selector, allowlist editor, group mode selector, mention gating toggle; closes wireframe deviation #8
- **Pairing flow**: `createPairing()` for unknown senders in `pairing` mode; approval UI with Approve/Reject buttons, expiry countdown, HTMX polling; pairing management API endpoints; notification badge on channel cards

### Changed
- **SessionKey factory refactor** (S01): new factories `dmShared()`, `dmPerContact()`, `dmPerChannelContact()`, `groupShared()`, `groupPerMember()`; old overloaded `channelPeerSession()` removed; `webSession()` scope renamed from `main` to `web`
- **Group session fix** (S03): group messages now route to shared per-group session (was per-user-in-group – P0 bug); `ChannelManager.deriveSessionKey()` uses `SessionScopeConfig` and new factories
- **Signal sender normalization** (S04): `UUID ↔ phone` mapping via `signal-sender-map.json` prevents duplicate sessions from sealed-sender identity shifts; UUID-only messages resolve to cached phone; graceful degradation on missing/corrupt map

---

## [0.6.0] – 2026-03-05

Config editing, guard audit UI, memory dashboard, MCP tool extensions, SDK prep.

### Added
- **YAML config writer** (S02): `ConfigWriter` – round-trip YAML edits via `yaml_edit`, preserves comments and formatting; automatic backup before write
- **Config validation** (S03): `ConfigMeta` field registry + `ConfigValidator`; typed field descriptors with constraints; validation errors surfaced in UI
- **Config read/write API** (S04): `GET /api/config` + `PATCH /api/config` for live config updates; job CRUD endpoints (`POST /api/scheduling/jobs`, `PUT /api/scheduling/jobs/<name>`, `DELETE /api/scheduling/jobs/<name>`)
- **Settings page form mode** (S05): data-driven editable forms for all config sections; live-mutable toggles; restart-required badge on fields that need a server restart
- **Scheduling job management UI** (S06): inline add/edit/delete jobs on the scheduling page; cron expression human-readable preview
- **Graceful restart** (S07): `RestartService` – drains active turns then exits; SSE broadcast notifies connected clients; persistent banner survives the restart; client overlay blocks interaction during drain
- **Guard audit storage** (S08): `GuardAuditSink` – persistent NDJSON file log of every guard decision; automatic rotation at 10 000 entries
- **Guard audit web UI** (S09): guard audit table on `/health-dashboard` – paginated table of audit entries; filter by guard type and verdict
- **Guard config detail viewer** (S10): per-guard configuration cards on `/settings`; `FileGuard` rule display
- **Memory status API** (S11): `MemoryStatusService` – memory file sizes, entry counts, last-prune timestamp; pruner run history stored in KV
- **Memory dashboard** (S12): `/memory` page with 5 sections (status, files, pruner history, archive stats, manual prune); 30-second HTMX polling; prune confirmation dialog
- **`web_fetch` MCP tool** (S13): `WebFetchTool` – fetches URLs and converts HTML to Markdown for agent consumption
- **Search MCP tools** (S14): `SearchProvider` interface; `BraveSearchTool` and `TavilySearchTool` implementations; provider selected via config
- **`registerTool()` SDK API** (S15): public API on `DartClaw` for registering external MCP tools without forking
- **Harness auto-config for MCP** (S16): registered MCP tools automatically wired into harness `--mcp-config` at spawn time; no manual config required

### Changed
- **Package split** (S17): new `packages/dartclaw_models/` extracted from `dartclaw_core` – `models.dart` + `session_key.dart`; consumers depend on `dartclaw_models` directly
- **API surface + doc comments** (S18): `///` doc comments on all exported symbols across `dartclaw_core`, `dartclaw_models`, `dartclaw_storage`, `dartclaw_server`; barrel exports tightened; pana score 145/160; all packages bumped to 0.6.0

---

## [0.5.0] – 2026-03-03

Security hardening, memory lifecycle, MCP foundation, package split, Signal/WhatsApp E2E verification.

### Added
- **Input sanitizer** (S01): `InputSanitizer` – regex-based prompt injection prevention on all inbound channel messages; 4 built-in pattern categories (instruction override, role-play, prompt leak, meta-injection); content length cap to bound backtracking
- **Outbound redaction** (S02): `MessageRedactor` strips secrets and PII from agent output across all 4 delivery paths (channel, SSE, tool output, logs)
- **Content classifier** (S03): `ContentClassifier` abstract interface; `ClaudeBinaryClassifier` (OAuth-compatible, default) and `AnthropicApiClassifier` implementations; config-driven via `content_guard.classifier`
- **Webhook hardening** (S05): shared-secret validation on incoming webhooks; payload size limit; `UsageTracker` records per-agent token usage to `usage.jsonl` with daily KV aggregates
- **Memory pruning** (S07): `MemoryPruner` – deduplication and age-based archiving of MEMORY.md entries to `MEMORY.archive.md`; FTS5-searchable archive; registered as built-in `ScheduledJob` (visible in scheduling UI, supports pause/resume)
- **Self-improvement files** (S06): `SelfImprovementService` – `errors.md` auto-populated on turn failures/guard blocks; `learnings.md` writable via `memory_save`; both loaded in behavior cascade
- **Signal `formatResponse`** (S12): implementation + DM/group access config
- **Signal voice verification** (S13): voice verification flow + route tests
- **WhatsApp E2E tests** (S14): end-to-end test suite for WhatsApp channel
- **Signal E2E tests** (S15): end-to-end test suite for Signal channel
- **MCP foundation** (S16): `McpTool` interface, MCP router with 1 MB body size limit, tool registration scaffolding
- **MCP tool migration** (S17): `SessionsSendTool`, `SessionsSpawnTool`, `MemorySaveTool`, `MemorySearchTool`, `MemoryReadTool` implementing `McpTool` interface
- **Search agent model config** (S04): configurable model for search agent via `dartclaw.yaml`
- **Live config tier 1** (S18): `RuntimeConfig` ephemeral state; runtime toggles for heartbeat and git sync via `/api/settings/*`; per-job pause/resume via `/api/scheduling/jobs/<name>/toggle`
- **Use-case cookbook** (S08+S09): `docs/guide/` expanded with WhatsApp, Signal, scheduling, and deployment recipes
- **Stateless auth**: HMAC-signed session cookies replace in-memory `SessionStore`; sessions survive server restarts; `token rotate` auto-invalidates
- **SPA fragment detection**: pairing pages (Signal, WhatsApp) return HTMX fragments for SPA navigation
- **HTMX history restore handler**: re-initializes markdown rendering and UI state after browser back/forward navigation

### Changed
- **Package split** (S11): new `packages/dartclaw_storage/` extracts sqlite3-backed services from `dartclaw_core` (`MemoryService`, `SearchDb`, FTS5/QMD backends, `MemoryPruner`); `dartclaw_core` is now sqlite3-free
- **API surface audit** (S10): barrel exports narrowed with `show` clauses; `///` doc comments added to all exported symbols
- **Channel dispatcher**: extracted shared `_dispatchTurn()` helper for ChannelManager and HeartbeatScheduler

---

## [0.4.0] – 2026-03-03

Template engine migration, SPA navigation, search agent wiring, Signal channel.

### Added
- SPA-style navigation via `hx-get` + `hx-target="#main-content"` + `hx-select-oob` for topbar/sidebar
- Two-path server rendering: full page for direct requests, fragment for HTMX requests (`HX-Request` detection)
- Streaming guard: disables nav links during SSE stream, re-enables on `htmx:sseClose`
- View Transitions API integration with CSS fade animations
- `HX-Location` redirect for session create/reset, `Vary: HX-Request` for caching correctness
- `htmx:afterSwap` re-init for `marked`/`hljs` content rendering
- Wired `SessionDelegate`, `ContentGuard`, `ToolPolicyGuard` into `serve_command.dart`
- Search agent session directory created at startup; graceful degradation when `ANTHROPIC_API_KEY` missing
- FTS5 `SearchBackend` wired into memory service handlers; memory consolidation in heartbeat
- Content-guard fail-closed when API key available
- `SignalConfig`, `SignalCliManager` (exponential backoff 1s→30s), `SignalChannel` implementing `Channel` interface
- `SignalDmAccessController` + `SignalMentionGating` for DM/group access control
- Webhook route (`/webhook/signal?secret=<token>`) with constant-time secret validation
- Pairing page (SMS/voice/linked device registration flows)
- Settings status card + conditional sidebar nav item
- Message deduplication, Docker-unavailable degradation
- `constantTimeEquals` extracted to `auth/auth_utils.dart`, shared across webhook/signal/token auth

### Changed
- Migrated all 13 templates from inline Dart string builders to `.html` files with Trellis engine (`tl:text` auto-escaping, `tl:utext` trusted HTML, `tl:fragment` for partial rendering)
- `TemplateLoader` pre-loads and validates all templates at startup (smoke-render with empty context)
- 42 render tests covering all templates and fragments
- Trellis upgraded to 0.2.1 (resolves `<tl:block>` fragment, null `tl:each`, `!` negation)
- Version fallback `'unknown'` instead of hardcoded `'0.2.0'`

---

## [0.3.0] – 2026-03-01

Consolidation milestone – template DX, tech debt resolution, system prompt correctness, GOWA v8 alignment. No new features or dependencies.

### Added
- `pageTopbarTemplate()` – single function replaces 4 pages' inline topbar markup
- `KvService.getByPrefix()` for key-range queries
- `Channel.formatResponse()` virtual method for per-channel response formatting
- `PromptStrategy` enum (`append`/`replace`) on `AgentHarness`
- `BehaviorFileService.composeStaticPrompt()` for spawn-time prompt composition

### Changed
- Extracted ~215 lines of inline `<style>` blocks from 6 templates to `components.css`
- Decomposed monolithic templates (`healthDashboard`, `settings`) into sub-functions
- Consolidated formatting helpers (`formatUptime`, `formatBytes`) into `helpers.dart`
- **Per-session concurrency** (TD-003): same-session requests now queue behind active turn instead of returning 409; `SessionLockManager` with `Completer`-based async wait
- **Crash recovery** (TD-004): turn state persisted to `kv.json`; orphaned turns detected and cleaned on restart; client receives recovery banner
- **SessionKey** (TD-008): moved to `dartclaw_core` with composite key format (`agent:<id>:<scope>:<identifiers>`); factory methods for web/peer/channel/cron sessions; lazy migration for existing UUID keys
- **System prompt** (ADR-007): switched to `--append-system-prompt` to preserve Claude Code's built-in prompt (tools, safety, git protocols); MEMORY.md access via MCP tools instead of prompt injection
- Full API realignment to GOWA v8.3.2 contract – CLI args (`rest` subcommand, `--webhook`, `--db-uri`), endpoint paths (`/app/status`, `/send/message`, `/app/login-with-code`), response envelope unwrapping
- Multipart media upload with type-specific routing (image/video/file)
- Webhook parsing for v8 nested envelope (`{event, device_id, payload}`) with `is_from_me` filtering
- Webhook shared secret (`?secret=<token>`) for lightweight endpoint protection
- Config defaults: binary `whatsapp` (was `gowa`), port `3000` (was `3080`)
- Startup cleanup: kill orphaned GOWA process on health check failure
- Guard integration tests (TD-017), search backend contract tests (TD-018)

---

## [0.2.0] – 2026-02-27

Initial actual release. Core agent runtime with security hardening.

### Added
- 2-layer architecture: Dart host → native `claude` binary via JSONL control protocol
- File-based storage (NDJSON sessions, JSON KV, FTS5 search index)
- Memory system (MEMORY.md, MCP tools, FTS5/QMD hybrid search)
- HTMX + SSE web UI with session management
- REST API, CLI (`serve`, `status`, `rebuild-index`, `deploy`)
- Behavior files (SOUL.md, USER.md, TOOLS.md, AGENTS.md)
- Guard plugin architecture (command, file, network guards)
- HTTP auth (token/cookie), security headers, CSP, CORS
- Per-session concurrency, structured logging, health endpoint
- Docker container isolation + credential proxy
- Cron scheduling with deterministic session keys
- WhatsApp channel (GowaManager sidecar, webhook receiver, DM/group access control, mention gating, pairing UI)
- Deployment tooling (launchd/systemd, firewall rules)
