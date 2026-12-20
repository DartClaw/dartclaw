# Architecture

> Current through: **0.31.0**

DartClaw is a 2-layer agent runtime where each layer has a distinct role and trust level. The Dart host owns all state, security, and orchestration. Agent CLI binaries handle reasoning and tool execution. This document explains how they fit together, why they are separated, and how the major subsystems interact.

For contributors and fork authors who need the executable checks that keep
package boundaries from drifting after refactors, see
[Architecture Governance](../../dev/architecture/architecture-governance.md).

## The Two Layers

```
┌─────────────────────────────────────────────────────────┐
│  Layer 1: Dart Host (AOT-compiled binary)               │
│  ────────────────────────────────────────               │
│  Owns: storage, HTTP API, web UI, turn orchestration,   │
│        security policy, channels, tasks, scheduling     │
│  Trust: FULL — this is your code                        │
└────────────────────────┬────────────────────────────────┘
                         │ Provider control protocol over stdin/stdout
┌────────────────────────▼────────────────────────────────┐
│  Layer 2: Agent CLI Binary                              │
│  ─────────────────────────                              │
│  claude, codex, or ACP agent binaries                   │
│  Owns: agent reasoning, tool execution,                 │
│        bash commands, file operations                   │
│  Trust: PROVIDER-BOUND — Claude and Codex can run in    │
│         a container; ACP runs on the host               │
└─────────────────────────────────────────────────────────┘
```

### Layer 1: Dart Host

The Dart host is the control plane. It is an AOT-compiled Shelf HTTP server with file-based storage that:

- **Stores state** — sessions/messages/canonical memory in files, relational/search data in PostgreSQL, instance-local recovery in files, and config in YAML
- **Serves the web UI** — Trellis HTML templates, HTMX + SSE streaming, CSS design tokens
- **Orchestrates turns** — receives messages (from web, WhatsApp, Signal, Google Chat, Slack), composes system prompts, dispatches to agent harnesses, streams results back
- **Enforces security** — guard chain (command/file/network/tool guards, content classification), credential isolation, container management, audit logging
- **Runs background work** — cron scheduling, session maintenance, memory pruning, task queue processing

The host never executes agent logic directly. It spawns agent binaries as subprocesses and controls what information flows in and out.

### Layer 2: Agent CLI Binaries

The actual agent runtimes. DartClaw supports multiple providers (since 0.13):

| Provider | Binary | Protocol | Models |
|----------|--------|----------|--------|
| **Claude** (default) | `claude` CLI | Bidirectional JSONL | Claude Haiku, Sonnet, Opus |
| **Codex** | `codex` CLI | JSON-RPC JSONL | OpenAI GPT-4o, GPT-5, o-series, Ollama |
| **ACP agents** | Goose, Vibe, or other configured ACP binaries | ACP stdio JSON-RPC | Depends on the agent's configured model provider |

Each provider binary is spawned as a subprocess. The Dart host manages its lifecycle, including auto-restart with exponential backoff on crash. The `HarnessFactory` creates the appropriate harness type based on the configured provider ID.

Bounded workflow agent steps run through the guarded harness path on one leased worker. The Dart host owns the task, session transcript, budgets, and workflow state while the harness owns the provider process and turn protocol.

In a mixed deployment, the execution coordinator owns one fixed serialized primary lane plus provider-scoped worker capacity. The primary lane uses `agent.provider` for main user and unbound channel turns. Tasks, cron/system work, logical agents, bound channel conversations, and workflow steps acquire hard per-provider worker leases; each provider defaults to capacity `2`, overridden by `providers.<id>.pool_size`. See [Agents § Providers](agents.md#providers) and [Configuration](configuration.md) for details.

`AcpHarness` is the ACP implementation. It runs ACP agents over stdio JSON-RPC and adapts ACP session updates into DartClaw turn events. Direct-provider ACP agents can be guard-mediated only when verification proves they honor host filesystem reverse-calls. Relay or unverified ACP topologies claim no guard mediation, so a container would be their only boundary — and DartClaw mediates no provider credential or host capability for an ACP client inside a container, so those registrations are rejected at startup. ACP runs on the host only, on the long-lived surface only.

ACP filesystem reverse-calls are bound to the active task session and workspace. ACP terminal reverse-calls are disabled on every host until complete descendant containment can be proven.

## Communication: Provider Control Protocols

DartClaw communicates with provider CLI binaries over stdin/stdout using bidirectional protocols. Claude uses an ad-hoc JSONL control protocol; Codex uses JSON-RPC JSONL; ACP agents use ACP stdio JSON-RPC. The Claude side of this protocol family is the same interface used by the official Python, Go, and Elixir SDKs.

Claude and Codex both stream provider events over stdio. ACP uses the same parent-child transport shape, but its wire protocol is ACP stdio JSON-RPC and its filesystem operations are host reverse-calls.

```text
Dart Host                              Agent CLI Binary
    │                                       │
    │──── spawn with args + env ───────────>│
    │                                       │
    │──── initialize (hooks) ──────────────>│
    │<──── init response ──────────────────│
    │                                       │
    │──── user message / turn request ────>│
    │<──── stream text delta ──────────────│
    │<──── hook / approval / reverse-call ─│  ← guard evaluation
    │──── hook response (allow/deny) ─────>│
    │<──── stream tool_use ────────────────│
    │<──── stream tool_result ─────────────│
    │<──── stream text delta ──────────────│
    │<──── result ─────────────────────────│
    │                                       │
```

The protocol supports:

- **Streaming events** — text deltas, tool use, tool results, all parsed via a sealed class hierarchy
- **Hook callbacks** — the binary asks the Dart host for permission or lifecycle coordination before key operations (`PreToolUse`, `PostToolUse`, `PermissionDenied`, `PreCompact`), enabling guard enforcement, audit logging, and compaction observability
- **Control messages** — interrupt, model switching, permission mode changes
- **ACP reverse-calls** – verified direct ACP agents route `fs/read_text_file` and `fs/write_text_file` through DartClaw's guard chain within the active task session and workspace

### Why stdio?

- No network port needed (simpler than HTTP or WebSocket)
- Works seamlessly when the binary runs inside a Docker container
- One parent-child stream keeps framing local to the provider protocol: JSONL for Claude/Codex, JSON-RPC for ACP
- No provider SDK or daemon layer is required. Claude/Codex framing uses native Dart parsing; ACP uses the minimal `json_rpc_2` client library for stdio JSON-RPC.

## Package Structure

DartClaw's public package tree contains fourteen packages under `packages/` plus a CLI app. The repo-wide Dart workspace
also includes the development-only `dev/fitness` package. Each public package has a focused role:

```
packages/
  dartclaw_kernel/       No DartClaw dependencies. Shared data, typed config,
                         guards, classification, and deterministic utilities.

  dartclaw_core/         Runtime and persistence authority: agent harnesses,
                         channel interfaces, events, PostgreSQL storage,
                         lexical/vector indexes, and workflow/task seams.

  dartclaw_search/       Hybrid search composition, vector sync, and embedding
                         providers.

  dartclaw_acp/          ACP harness adapter and registrar composed by the CLI.

  dartclaw_bridge/       Zero-dependency container bridge wire contract.

  dartclaw_whatsapp/     WhatsApp integration and config registration.

  dartclaw_signal/       Signal integration and config registration.

  dartclaw_google_chat/  Google Chat integration and config registration.

  dartclaw_slack/        Slack integration over Socket Mode or the Events API
                         and config registration.

  dartclaw_workflow/     Unified workflow parsing, validation, registry, and
                         execution support for DartClaw.

  dartclaw_runtime/       Shelf HTTP. API routes, web UI templates, turn
                         orchestration, MCP server, scheduling, task execution,
                         and server-only behavior, workspace, maintenance, and
                         observability services.

  dartclaw_testing/      Shared test doubles and in-memory helpers reused
                         across workspace packages.

  dartclaw_client/       Dependency-free HTTP + SSE client for a running
                         DartClaw server: requests, event streams, and the
                         typed error envelope.

  dartclaw/              Client-tier umbrella package that re-exports
                         `dartclaw_client` and `dartclaw_kernel`.

apps/
  dartclaw_cli/          CLI app (AOT-compilable): serve, status,
                         rebuild-index, service, token, and maintenance
                         commands.
```

The key boundaries are simple: `dartclaw_kernel` has no workspace dependency, runtime and persistence services live in `dartclaw_core`, concrete channel implementations live in per-channel packages, and server-only behavior/workspace/maintenance/observability code lives in `dartclaw_runtime`.

## Storage Design

DartClaw uses two storage authorities: **files are the source of truth** for sessions, messages, memory/wiki, config,
credentials, projects, logs and instance-local recovery. **PostgreSQL stores authoritative relational data and
derived search indexes.** They remain separate backup targets.

### File-Based Storage

```
~/.dartclaw/                          # dataDir (configurable)
├── dartclaw.yaml                     # Config (YAML, backup-on-write)
├── kv.json                           # Global key-value store
├── audit-YYYY-MM-DD.ndjson           # Guard audit log partitions with retention cleanup
├── usage.jsonl                       # Token tracking (append + rotate)
├── turn_state.json                   # Active turn recovery state
├── webhook_deliveries/               # Webhook reservation and dedup markers
├── projects.json                     # Project registry (multi-project support)
├── sessions/
│   ├── .session_keys.json            # Deterministic key → UUID index
│   └── <uuid>/
│       ├── meta.json                 # Session metadata
│       └── messages.ndjson           # Conversation transcript (append-only)
├── projects/
│   └── <projectId>/                  # Git repository clones
└── workspace/
    ├── MEMORY.md                     # Bounded canonical index
    ├── memory/topics/<topic>.md      # Canonical topic documents
    ├── MEMORY.archive.md             # Canonical archive
    ├── MEMORY.audit.md               # Content-free deletion audit (not indexed)
    ├── .dartclaw-memory-corpus.json   # Member manifest and approval and reversal proofs
    ├── errors.md                     # Canonical error role (capped 50)
    ├── learnings.md                  # Canonical learning role (newest 50)
    ├── SOUL.md, USER.md, TOOLS.md    # Behavior files (identity, profile, env)
    └── memory/YYYY-MM-DD.md          # Canonical observation partitions
```

Mutable files use atomic writes (temp file + rename) to prevent corruption on crash. Services with concurrent callers
serialize writes via Dart `StreamController` queues. Personal-memory apply, observation, learning, and pruning writes
share one corpus authority and workspace lock; derived-index reconciliation follows canonical success.

The corpus manifest authenticates canonical member identity, role,
length, digest, and record IDs so targeted reads and sparse writes preserve unopened documents. Startup authenticates
the complete canonical union in bounded batches before it reports the derived index healthy. If the manifest is missing,
DartClaw can rebuild member metadata from Markdown. Only the manifest and a recovering transaction journal
can prove which private approvals and reversals committed. Back them up alongside sessions, which hold the
corresponding receipts. Inconsistent canonical content blocks index publication.

### PostgreSQL

| Tables | Contents | Authoritative? |
|----------|----------|----------------|
| Memory and conversation lexical/vector projections | Search rows rebuilt from canonical memory and session NDJSON | No — rebuildable via `dartclaw rebuild-index` |
| Evidence lexical/vector projections | Search rows derived from evidence records | No |
| Tasks, goals, executions, workflow runs, artifacts, turn traces, task events, review feedback, prompt-job runs, improvement proposals, knowledge facts, evidence records | Relational data and state-machine transitions | Yes |

PostgreSQL 14+ uses native full-text search for the default lexical mode. Hybrid retrieval is explicit and adds an
administrator-installed pgvector extension plus an embedding provider. Startup validates the connection and schema.
`dartclaw init` provisions the database and bootstraps its empty application schema. After manual provisioning,
`doctor --fix` may bootstrap only an empty application schema. Both `dartclaw serve` and `rebuild-index` can upgrade
the released 0.30 schema in place. They validate all four task foreign keys and add nullable columns for
audited fire details and graph publication witnesses. Other incompatible stores are refused.
Bring older schemas through a 0.30.x build first. See [PostgreSQL](postgresql.md) for native
setup, backup/restore, and the bounded v0.26.1 cutover. Standalone workflow runs (`dartclaw workflow run
--standalone`) need no database: they keep their execution records in a locked JSON checkpoint under
`<data_dir>/standalone/`.

### Crash Recovery

Messages in NDJSON files use their line number as a cursor. After a crash or restart, the client requests "all messages after cursor X" to resume exactly where it left off. Before appending, DartClaw finishes a complete last line that lacks a newline or removes an incomplete suffix.
If the session key register is unreadable, restore it with the matching session directories. If it is missing, DartClaw
can recover unique active main, channel, scheduled and task keys. It refuses to guess between conflicting sessions.

When the server restarts, tasks left running become `interrupted`. Review the work before retrying it.
A provider or tool may already have acted before the interruption.

Separately, active turn reservations are persisted synchronously in `turn_state.json`. On restart, the server removes orphaned records and surfaces a one-time recovery notice for the affected sessions. Webhook dedup uses per-delivery marker files in `webhook_deliveries/`; processed markers expire after seven days from commit. Leftover `state.db` and `webhook_deliveries.db` files are ignored and may be deleted.

The restart path is covered by the integration-tagged crash-recovery smoke test in `packages/dartclaw_runtime/test/integration/crash_recovery_smoke_test.dart`. It starts a server, reserves an active turn, kills the process, restarts against the same data directory, verifies orphan cleanup, and checks that the recovered session still renders the user-visible recovery banner and turn-failed message styling.

### Memory Search

`memory_apply` atomically curates personal memory with collection and entry revisions: a valid add/revise/merge/remove change set replaces the canonical Markdown corpus once, while exact no-ops do not write. `memory_observe` captures non-authoritative observations or bounded learnings. The selected derived search index is reconciled only after canonical success; failures are reported as degradation and remain rebuildable. `memory_search` returns role, provenance, locator, identity, and revision metadata, and `memory_read` resolves those stable selectors through the canonical corpus or the native wiki/KG/inbox source owner.

Hybrid search combines lexical matches with local embeddings for both memory and conversation messages. Embedding failure degrades to lexical retrieval, with degradation reported to callers. For configuration and rebuild behavior, see the [Search guide](search.md).

## Turn Orchestration

A "turn" is a single round-trip: user message in, agent response out. The Dart host manages turns through several layers:

1. **TurnManager** — receives a routed turn, acquires the appropriate execution lease, delegates to a TurnRunner
2. **TurnRunner** — executes the full turn lifecycle for a single harness: guard evaluation, message persistence, system prompt composition, streaming, progress-aware stall handling, cost tracking, crash recovery
3. **AgentHarness** — abstract interface to agent binaries. `ClaudeCodeHarness` (Claude), `CodexHarness` (OpenAI), and `AcpHarness` (ACP agents) are the concrete implementations. `HarnessFactory` creates the appropriate type based on provider ID
4. **ExecutionCoordinator** — owns one serialized primary lane and hard per-provider worker leases, constructs workers lazily, and exposes lease-derived capacity/runner snapshots

```
Turn request (web / channel / cron / task / logical agent)
    │
    ▼
TurnManager ──→ ExecutionCoordinator primary lease (main user/channel)
    │               or
    │           provider worker lease (background execution)
    │
    ▼
TurnRunner (per-harness)
    ├── GuardChain evaluation (command/file/network guards)
    ├── System prompt composition (behavior files + context)
    ├── AgentHarness.turn() → provider protocol over stdio
    ├── SSE streaming to web UI
    ├── Message persistence (NDJSON append)
    ├── Usage tracking (token attribution)
    └── Self-improvement (canonical error + learning capture)
```

Each runner owns a layered guard chain: shared reloadable base guards plus that runner's tool filter. The harness evaluates this combined chain, so config reloads do not discard per-turn or per-task policy. SDK hosts that construct harnesses own this same composition boundary.

Released workers are only eligible for reuse when healthy and compatible by provider and security profile within one
immutable runtime composition; exact-session reuse is preferred. Capacity is lease-based, so cached process count never
changes the hard limit. Container managers have an independent lifecycle and can be shared across workers.

Since 0.14.4, `TurnRunner` treats text deltas and tool events as forward progress. That keeps session idle timers fresh during long-running tool execution and lets governance stall timers warn or cancel only when the provider event stream actually goes silent, instead of after a fixed wall-clock timeout. A tool call that has started and not yet completed holds the stall timer however long it runs silently; the timer restarts when the last one completes, and the wall-clock `turn_timeout` still bounds the turn.

The turn runner correlates Claude hook and boundary signals and Codex root compaction items with the active session,
live provider context and running task. A native hook or a measured reserve crossing can trigger a bounded canonical
observation. The [Context Monitor](../../dev/architecture/observability-operations-architecture.md#contextmonitor)
uses the same provider reading for occupancy and warnings.

## Channel System

DartClaw receives messages from multiple sources through a unified channel abstraction. Each channel normalizes inbound messages into a `ChannelMessage` and formats outbound responses for its delivery requirements.

| Channel | Transport | Sidecar |
|---------|-----------|---------|
| **Web** | HTTP API + SSE | None |
| **WhatsApp** | Webhook (GOWA binary) | Yes — Go binary, outpost pattern |
| **Signal** | JSON-RPC + SSE (signal-cli) | Yes — managed external binary |
| **Google Chat** | Webhook + REST API | None — pure REST, GCP service account auth |
| **Slack** | Socket Mode or signed Events API webhook in, Web API out | None |

All channels flow through the same `ChannelManager`, which handles session key routing, DM access control, group mention gating, and message queuing. Session keys are deterministic — the same contact on the same channel always maps to the same session, configurable via scoping rules (per-contact, per-channel, shared).

Each channel normalizes inbound messages, formats outbound responses, and may provide best-effort typing feedback; unsupported channels use no-op hooks.

A channel that threads (Google Chat and Slack) declares one capability for it, and that declaration is the only thing
DartClaw consults: WhatsApp and Signal declare none and receive plain messages. With thread binding on, task
notifications on such a channel create a dedicated thread and DartClaw persists a `ThreadBinding` with the task ID.
Replies give the channel agent that ID and use the incoming conversation's history, reader and execution policy.
Review decisions are made through the task UI, API, or
the agent's `task_review` tool. Workflow runs post their started, awaiting-approval and finished or failed messages the
same way, into the thread that started the run or into one thread per run in the `workflow.chat_notifications` channel.

Google Chat also carries reply metadata through the shared queue. Inbound `messageName` and `messageCreateTime` survive queued delivery, so `channels.google_chat.quote_reply` works for both webhook-originated messages and Space Events messages: `sender` (or `true`) prefixes a text attribution line to replies outside DMs, and `native` quotes the inbound `messageName` as a native quoted reply in spaces, which needs user-level auth and falls back to the attribution line when the API refuses it. Optional `channels.google_chat.feedback.*` settings let long-running turns edit a placeholder message with progress while work is in progress; defaults remain off, so existing deployments keep the old behavior until the feature is enabled.

Runtime governance also applies at the channel boundary. Per-sender rate limits, deployment-wide token budgets, and facilitator-only emergency controls (`/stop`, `/pause`, `/resume`) are enforced before normal inbound processing continues.

The shared channel abstractions and routing live in `dartclaw_core`; the WhatsApp, Signal, Google Chat, and Slack integrations live in their own packages.

For channel setup, see the [WhatsApp](whatsapp.md), [Signal](signal.md), and [Configuration](configuration.md) guides.

## Task Orchestrator

The task system (added in 0.8) enables structured background work with review flows. Tasks move through a state machine:

```
draft → queued → running → review → accepted
                   │         │
                   │         ├→ rejected
                   │         └→ running (push-back)
                   │
                   └→ interrupted → queued
```

Key components:

- **TaskService** — CRUD + state machine transitions, PostgreSQL persistence, now owned by `dartclaw_runtime`
- **TaskExecutor** — polls for queued tasks, acquires a provider worker lease, executes the task, collects artifacts
- **WorktreeManager** — for tasks declaring `configJson.needsWorktree: true`, creates git worktrees scoped to the task's assigned project. On accept, changes are merged locally (`_local`) or pushed to the remote as a branch or PR (if configured). On reject, the worktree is cleaned up
- **DiffGenerator** — produces structured diffs (files changed, additions, deletions, hunks) stored as artifacts
- **RunnerObserver** — derives runtime runner state and capacity metrics from coordinator lease events and snapshots
- **TaskEventRecorder** — records structured task events (status changes, tool calls, artifacts, token usage) to the task timeline, visible on the task detail page

Task creation and review use the runtime's UI, API, and registered agent tools. `ChannelManager` stays in `dartclaw_core`
and owns deterministic reserved-command, thread-binding, rate-limit, and session-routing behavior.

Runnable tasks carry explicit execution declarations instead of a category. An operator may declare `workspace` or `restricted` through authenticated task creation. Legacy `research` input and pre-upgrade rows are refused with migration guidance.

For a user-facing comparison of background tasks and logical-agent sessions, see the [Agents guide](agents.md).

## Project Management

Added in 0.14. DartClaw can manage multiple git repositories, routing tasks to the selected project. Tasks that declare
`configJson.needsWorktree: true` can push their isolated result back on accept.

**How it works**:
1. Register an external git repository via the web UI (`/projects`), `dartclaw.yaml`, or the REST API (`/api/projects`). Provide the remote URL and optionally a credential reference (SSH key or token name stored in the credential store).
2. DartClaw clones the repository into `<dataDir>/projects/<projectId>/` and keeps it fresh with periodic auto-fetch.
3. When a task targeting that project declares `configJson.needsWorktree: true`, `WorktreeManager` creates an isolated git worktree for the task's working branch — the agent operates in this worktree, isolated from other concurrent tasks.
4. On task accept, the result is pushed to the remote as a branch (or as a pull request, if `pr.strategy: github-pr` is configured).
5. On task reject, the worktree is cleaned up.

**Backward compatibility**: If no projects are configured, DartClaw synthesizes an implicit `_local` project from the directory where `dartclaw serve` was started. Existing single-project deployments work unchanged — no migration required.

## Container Isolation

When container isolation is enabled (`container.enabled: true`), DartClaw runs agent processes inside containers with kernel-level isolation. Containers are organized by **security profile** — each profile defines what the agent can access at the OS level.

| Profile | Mounts | Network | Used By |
|---------|--------|---------|---------|
| `workspace` | `/workspace:rw`, `/project:ro`, `/projects:ro` | `none` | Main chat, default tasks, cron, channels |
| `restricted` | No workspace | `none` | Search agent, explicitly declared tasks |

A profile is a filesystem/capability template. Each container execution owns its container; a logical-agent session may retain its container between turns until discard, eviction, or shutdown. `providers.<id>.pool_size` bounds concurrent worker leases for that provider, with a default of two. The primary lane has separate capacity, so a containerized primary can run alongside those two workers. The coordinator also bounds retained workers against provider capacity.

Container hardening: `--cap-drop=ALL`, `--security-opt=no-new-privileges`, non-root user, read-only root filesystem, `--network none`. The Host Gateway opens framed `docker exec` pipes for `provider` calls, granted `mcp` tools, and read-only package registry access through `registry` for `workspace` containers. Provider credentials stay on the host.

Container names include a hash of the data directory, preventing collisions when running multiple DartClaw instances on the same Docker daemon.

> DartClaw runs without Docker in development mode. This is acceptable for local use where you trust the agent. For
> any networked or shared deployment, container isolation is essential. Native Windows cannot provide this boundary;
> enabling it fails closed and points to a POSIX host or WSL.

For full security details, see the [Security guide](security.md).

## Security Model

DartClaw follows **defense-in-depth** — multiple overlapping layers, each providing protection even if another fails.

| Layer | Mechanism |
|-------|-----------|
| **Container isolation** | Docker kernel namespaces (PID, network, mount, user). The primary security boundary. |
| **Credential isolation** | Containerized Claude and Codex reach their provider only through the host gateway, so no provider credential enters the container. Host executions receive their provider-scoped credential directly. |
| **Guard chain** | CommandGuard (shell injection), FileGuard (path traversal), NetworkGuard (allowlist), ContentGuard (prompt injection and agent output scanning) |
| **Message redaction** | Outbound secret/PII redaction via configurable patterns |
| **Audit logging** | All guard verdicts logged to date-partitioned `audit-YYYY-MM-DD.ndjson` files with retention cleanup. Viewable in the health dashboard. |
| **Usage tracking** | Per-agent token attribution, daily budget enforcement, and budget warnings posted to SSE and originating channels |
| **Mount allowlist** | Only approved directories visible inside containers |
| **XSS prevention** | Server-side HTML escaping (Trellis `tl:text`) + client-side DOMPurify |

The concrete guard chain lives in `dartclaw_kernel` and is wired into the running server by the Dart host.
Each executing harness evaluates a runner-specific layered chain, combining reloadable base guards with that runner's turn/task tool policy.

For configuration and guard details, see the [Security guide](security.md).

## Scheduling and Maintenance

DartClaw runs background work on cron schedules:

- **Scheduled jobs** — user-defined cron entries (morning briefings, research prompts, custom prompts). Each job gets its own session via deterministic `SessionKey.cronSession(jobId)`.
- **Heartbeat** — periodic health check
- **Memory pruning** — archives old entries, removes duplicates, enforces disk budget
- **Session maintenance** — prunes idle sessions, enforces count caps and disk budgets, cleans up orphaned cron sessions
- **Task automation** — scheduled jobs can create tasks that enter the review queue

When a scheduled job exhausts its retry budget, the scheduler emits `ScheduledJobFailedEvent` on the internal event bus. That lets observability and alert-routing subscribers react without coupling job execution directly to channels or UI surfaces.

Jobs are managed via the web UI (`/scheduling`) or the config API. See the [Scheduling guide](scheduling.md).

## Event Bus

Internal components communicate through a lightweight typed event bus. This decouples producers from consumers — adding a new reaction to an event requires zero changes to the code that fires it.

Events use Dart 3 sealed classes, so the compiler catches missing handlers when new event types are added. Current event types include:

- **GuardBlockEvent** — a guard blocked or warned on input
- **ConfigChangedEvent** — configuration values changed via the API
- **CompactionStartingEvent / CompactionCompletedEvent** — provider compaction lifecycle markers
- **SessionLifecycleEvent** — session created or ended
- **TaskLifecycleEvent** — task status changed, review ready
- **ScheduledJobFailedEvent** — a scheduled job exhausted retries
- **ToolPermissionDeniedEvent** — Claude denied a tool at its own native permission layer
- **ContainerLifecycleEvent** — container started, stopped, or crashed
- **RunnerStateChangedEvent** — a harness runner changed state (idle/busy)

Events are fire-and-forget notifications. If no listener is subscribed, the event is silently dropped (broadcast stream semantics).

## MCP Server

DartClaw exposes an internal MCP (Model Context Protocol) server that provides custom tools to the agent. Harnesses call it over HTTP at the running server's `/mcp` endpoint with a bearer minted per harness (Claude through a generated `--mcp-config`, Codex through its generated config, a container harness through its own bridge), so no external MCP server process is needed.

Built-in MCP tools:

| Family | Tools | Purpose |
|--------|-------|---------|
| Memory | `memory_apply`, `memory_observe`, `memory_search`, `memory_read` | Curated personal-memory and capture writes; read-only indexed retrieval and bounded canonical reads |
| Knowledge | `context_research`, `kg_query`, `kg_timeline`, `kg_contradictions`, `kg_add`, `kg_invalidate`, `wiki_write` | Cited research across memory, graph facts, wiki pages and evidence visible to the caller |
| Agents | `sessions_spawn`, `sessions_send` | Start a configured logical-agent conversation and continue it by its handle |
| Tasks | `task_create`, `task_list`, `review_list`, `task_review`, `task_bind`, `task_unbind`, `feedback_list` | Create, list, review and bind tasks; read the review feedback record |
| Workflows | `workflow_run`, `workflow_list`, `workflow_status`, `workflow_resume`, `workflow_cancel`, `workflow_request_changes` | Start, inspect and steer workflow runs, including approval gates |
| Improvement | `improvement_signals` | Hands an improvement workflow step its project's review feedback and recorded failures |
| Scheduling and media | `schedule_upsert`, `schedule_list`, `attach_media` | Manage scheduled jobs; send a workspace file to the owner as a media attachment |
| Web | `web_fetch`, `brave_search`, `tavily_search` | Fetch web content (SSRF-hardened); web search when that provider is enabled with an API key |
| Onboarding | `onboarding_complete` | Ends onboarding; registered only while `ONBOARDING.md` exists |

Additional tools can be registered via the `registerTool()` SDK API.

`sessions_spawn` resolves a logical agent from `agent.agents`, pins the new session to that agent's configured provider, and acquires a matching bounded worker. `sessions_send` continues the same durable DartClaw session regardless of which compatible worker executes the next turn.

## Web UI Architecture

The web UI avoids JavaScript build toolchains entirely:

- **Server-side**: Trellis template engine with HTML fragment rendering. Templates are `.html` files with `tl:` attributes for auto-escaping.
- **Client-side**: HTMX for SPA-like navigation and form submission, HTMX SSE extension for streaming, marked.js for markdown, highlight.js for syntax highlighting. Vendored locally — no CDN dependency at runtime.
- **Styling**: Afterglow `tokens.css` and `design-system.css` provide the canonical layer; app-only `app-tokens.css` and `app.css` add product composition. Light/dark theme toggle.

### SSE Streaming

When you send a message:

1. HTMX POSTs the form to `/api/sessions/:id/send`
2. Server starts the turn and returns an HTML fragment whose `hx-sse:connect` attribute points to the SSE endpoint
3. The htmx SSE extension opens an EventSource and handles reconnection
4. Server pushes HTML fragment events: `delta` (text chunks), `tool_use` (tool indicators), `tool_result` (OOB swap updates), `done` (triggers close)
5. The chat controller swaps each fragment into the DOM with `htmx.swap`

### Dashboard Pages

| Page | Purpose |
|------|---------|
| `/` | Main chat with session sidebar |
| `/runs` | Runs list: tasks, workflow runs and scheduled runs, waiting-on-you first; its Metrics tab is `/runs/metrics` |
| `/tasks` | Redirects to `/runs` |
| `/tasks/:id` | Task detail (embedded chat, artifact panel, review controls) |
| `/health-dashboard` | System health, guard audit log, usage stats |
| `/memory` | Memory overview, file browser, pruner history |
| `/knowledge` | Wiki search, inbox, and knowledge-graph timeline |
| `/projects` | Project and repository management |
| `/workflows` | Workflow definitions and launch forms |
| `/improvements` | Improvement inbox for the improvement workflow's proposals |
| `/settings` | Live configuration editor, guard config viewer, channel access management |
| `/scheduling` | Cron job management (add/edit/delete) |

## Configuration System

DartClaw is configured via `dartclaw.yaml` with three runtime behaviors:

- **Live fields** — handled immediately by existing Tier 1 side effects
- **Reloadable fields** — written to YAML, then applied by `ConfigNotifier` to registered `Reconfigurable` services without restarting the process
- **Restart-required fields** — written to YAML and staged for the next graceful restart

That model is exposed through:

- **Config API** — `GET/PATCH /api/config` reads from disk and writes with YAML round-trip preservation (comments survive edits)
- **Config validation** — `ConfigMeta` registry with validators, ensuring invalid values are rejected before write
- **Backup on write** — every config change creates a `.bak` file
- **Hot-reload triggers** — `gateway.reload.mode` supports `off`, `signal`, and `auto`; `auto` uses debounced file watching on every platform and additionally registers SIGUSR1 on POSIX, while `signal` is POSIX-only
- **Graceful restart** — restart-required changes still drain active turns (30s timeout), restart services, and send an SSE banner to connected clients

For the full config reference, see the [Configuration guide](configuration.md).

## Lineage

DartClaw evolved through three iterations:

- **OpenClaw** — original Node.js prototype with comprehensive security patterns
- **NanoClaw** — stripped-down version that identified the core feature set and proved OS-level isolation
- **DartClaw** — current: rewritten in Dart for AOT compilation, zero npm runtime, security-first design

The Dart rewrite targets a single AOT-compiled host binary with no Node.js/npm runtime. PostgreSQL is operated as a
separate native or managed service.
