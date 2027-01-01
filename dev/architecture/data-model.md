# DartClaw Data Model & Persistence

Every persistent store DartClaw writes: which are authoritative and which are derived, the PostgreSQL schema, the file
layout under the data directory, how records reference each other across stores, write safety, retention, and backup.
The behavior of the domains that use these stores belongs to their own documents: [Task Execution](task-execution-architecture.md),
[Session & State](session-state-architecture.md), [Workflow](workflow-architecture.md) and
[Channel Messaging](channel-messaging-architecture.md). Connection security is in
[Security Architecture](security-architecture.md); package topology and composition are in
[System Architecture](system-architecture.md).

**Current through**: 0.33.0

---

## 1. Storage Authorities

[ADR-073](../adrs/073-server-storage-and-recovery.md) assigns every original to its owner.
The installed server uses epoch 2. At restore time the database, protected files and installation
identity must describe the same installation at the same recovery point.

| Store | Holds | Authority | If lost |
|-------|-------|-----------|---------|
| PostgreSQL conversations and recovery | Session identities, originals, attempts, grants, queues, artifacts, attachment manifests and references, KV, usage, active turns, thread bindings, webhook deduplication and receipts | Canonical | Restore the matching database and installation marker |
| `.dartclaw-installation`, `attachments/` | Installation identity and protected upload bytes. The attachment volume includes its own marker | Canonical | Restore both markers and the complete payload store from the same backup |
| Memory workspaces (`workspace/`, `agents/<id>/workspace/`) | Canonical memory corpus, wiki, behavior files | Canonical | Restore from workspace Git or a file backup |
| PostgreSQL authoritative tables | Tasks, executions, workflow runs, traces, task events, knowledge facts, evidence records, review feedback, prompt-job runs | Authoritative | Restore from `pg_dump` |
| PostgreSQL `memory_chunks`, `conversation_chunks` | Lexical search projections | Derived | `dartclaw rebuild-index` |
| PostgreSQL `memory_vectors`, `conversation_vectors` | Optional pgvector projections | Derived | `dartclaw rebuild-index` (hybrid mode) |
| PostgreSQL `evidence_chunks`, `evidence_vectors` | Shared lexical and optional pgvector projections | Derived | `dartclaw rebuild-index` from eligible evidence |
| `standalone/execution.json` | Task, execution, workflow-run, trace and event records of standalone runs | Authoritative for standalone | Unrecoverable without a file backup |
| Operator files | Configuration, credentials, protected audit, project registry, scheduling approvals and file artifacts | Per file | See [Backup & Recovery](#9-backup--recovery) |


Two execution modes pick the relational store. A server (`dartclaw serve`) requires PostgreSQL 14 or newer. A standalone
workflow run (`dartclaw workflow run --standalone`) uses no database: it composes file repositories behind the same
repository contracts, composes no knowledge graph or search service, and keeps its sessions, KV and turn state under
`standalone/`. Connected CLI commands use the server's PostgreSQL through its HTTP API. Database histories are never
copied into or out of a standalone checkpoint. Leftover SQLite files from releases before 0.27 (`dartclaw.db`,
`search.db`, `vectors.db`, `state.db`, `webhook_deliveries.db`) are never opened.

[![Storage authorities and data directory](diagrams/data-storage-layout.svg)](diagrams/data-storage-layout.svg)

Each badge in the figure names the recovery path from the table above: restore from a file backup, workspace Git or
`pg_dump`, rebuild, re-create, or start empty.

---

## 2. Data Directory Layout

`<data_dir>` is `server.data_dir` (default `~/.dartclaw`). Marks: **[C]** canonical, **[D]** derived and rebuildable,
**[L]** instance-local, **[R]** reproducible from the binary or configuration.

```
<data_dir>/
├── dartclaw.yaml                   [C] Config (default location; --config may point elsewhere). Every write first copies to dartclaw.yaml.bak
├── gateway_token                   [C] Gateway auth token
├── credentials/                    [C] Owner-only: named/<name>.json, claude/, codex/ provider stores
├── .dartclaw-installation          [C] Protected installation ID matching the database
├── attachments/
│   ├── .dartclaw-installation      [C] Matching volume identity
│   └── <uuid>                      [C] Original upload bytes
├── audit-YYYY-MM-DD.ndjson         [C] Guard audit, one partition per day
├── pending-schedule-changes.json   [C] Parked schedule_upsert writes awaiting operator approval
├── projects.json                   [C] Runtime-created projects only (config-defined ones are not persisted)
├── projects/<projectId>/           [R] Git clones (re-cloneable)
├── google-chat-user-oauth.json     [C] Google Chat user OAuth refresh token (owner-only)
├── google-chat-subscriptions.json  [L] Google Chat space-event subscriptions
├── channels/signal/signal-sender-map.json   [L] Signal UUID to phone mapping
├── workspace/                      Owner memory workspace (principal `owner`)
│   ├── MEMORY.md                   [C] Bounded index; its revision prefix is the commit marker of a corpus write
│   ├── memory/topics/<topic>.md    [C] Topic documents
│   ├── memory/YYYY-MM-DD.md        [C] Daily observations
│   ├── MEMORY.archive.md           [C] Archived entries
│   ├── MEMORY.audit.md             [C] Content-free deletion audit (never indexed)
│   ├── learnings.md, errors.md     [C] Learning and error roles (newest 50 each)
│   ├── memory/legacy/              [C] Opaque pre-canonical remainder preserved by preflight
│   ├── wiki/                       [C] Shared wiki pages, read in place (not indexed in PostgreSQL)
│   ├── SOUL.md USER.md TOOLS.md AGENTS.md HEARTBEAT.md   [C] Behavior files
│   ├── .dartclaw-memory-corpus.json  [C] Member manifest and private approval and reversal proofs
│   ├── .dartclaw-memory-index.json   [D] Derived-index health evidence
│   ├── .dartclaw-memory-transaction(.json|/)  [L] Journal and staging of an in-flight corpus write
│   └── .git/                       Workspace version control
├── agents/<id>/
│   ├── identity.json               [C] Host admission marker, exactly {"agentId":"<id>"}\n
│   └── workspace/                  [C] Named-agent behavior, skills, personal memory (same layout as above; principal agent:<id>)
├── tasks/<taskId>/artifacts/       [C] Artifact files of a task (diff.json, conflict.json, PR instructions, ...)
├── worktrees/<taskId>/             [R] Git worktree of a task that declares one
├── workflows/
│   ├── custom/                     [C] Operator-authored definitions
│   └── runs/<runId>/               [C] context.json (standalone or legacy) and runtime-artifacts/
├── workflow-workspace/             [R] Default workflow agent workspace (AGENTS.md managed unless edited)
├── standalone/                     Standalone workflow state
│   ├── execution.json              [C] Versioned checkpoint; execution.json.lock is its sidecar OS lock
│   ├── execution.owner.lock        [L] One standalone execution process per data directory
│   ├── sessions/  kv.json  turn_state.json   Private workflow files
├── containers/  bridge/  models/   [R] Per-container state, delivered bridge binary, downloaded embedding model
└── feeds/  logs/                   [L] Shell-job output files, application logs
```

The PostgreSQL database is configured separately (`database.url` or `database.credential`); it is not under `<data_dir>`.
The file stores and the database are separate backup authorities.

---

## 3. PostgreSQL

### 3.1 Backend

`DatabaseBackend`, `DatabaseStatement` and `DatabaseBackendFactory` are dependency-free ports in `dartclaw_kernel`.
`PostgresBackend` (`dartclaw_core`) is the only implementation; task, execution, workflow-run, trace, event and
knowledge-graph persistence and the full-text and vector indexes share its storage connection.

- **Ownership.** The server and offline mutators serialize work on the writer session. Read-only inspection
  uses a separate connection and one read-only transaction. Each opener owns closure.
- **Statements.** Positional `?` placeholders; values are `int`, `double`, `String`, `Uint8List` or `null`; booleans are
  `0`/`1`; timestamps are ISO 8601 `TEXT`.
- **Transactions.** `transaction()` uses one connection for explicit `BEGIN` and `COMMIT`/`ROLLBACK`. Calls through the
  owning backend from inside the body join that connection; a nested transaction throws `NestedTransactionError`.
  `DatabaseExecutionRepositoryTransactor` delegates to this, so task, execution and step writes commit together.
- **Failure contract.** `PostgresDispatchPolicy` retries a failure observed before dispatch (3 attempts, 50 ms apart; pool
  wait ceiling 30 s). A failure after dispatch surfaces `StorageUnknownOutcomeException` and is never replayed; callers
  must verify state before retrying.
- Connection posture (TLS rules, credential references) is owned by [Security Architecture](security-architecture.md).

### 3.2 Schema gate

`PostgresSchemaGate` (`dartclaw_core/lib/src/storage/postgres_schema_gate.dart`) classifies the database before any
repository is built.

`InstallationOpener` validates the effective instance root and database before
server workspace setup or maintenance. Writers hold the advisory lock through validation and subsequent work.
Status, ordinary doctor and cleanup previews validate and read inside a PostgreSQL read-only transaction.
A replacement writer repeats validation on its own session before recovery can proceed.

Only provisioning init and explicit doctor repair may initialize a fresh pair. The gate creates the selected
`SchemaIdentity` tables and indexes and verifies them with the single `dartclaw_schema` row
(`id = 1`, `epoch = 2`, `installation_id` a new UUID) in the same transaction. Hybrid setup includes vector
preflight and projections. After commit it publishes the owner-only `.dartclaw-installation` in the instance root,
then checks the pair again. A missing, malformed or swapped marker, a damaged constraint or index, and a
partial setup all refuse admission. Restore the original marker with the corresponding database and files.

#### Epoch 2 conversation records

The server injects `PostgresConversations` into both session and message services.
Offline readers verify the installation and use the same records. The server ignores a leftover `sessions/` tree.

| Record | Authority and access |
|---|---|
| `sessions` | UUID `id`, unique nullable active `route_key`, `lifetime` and `last_cursor` starting at zero. JSON `metadata` owns the session, pinned workspace and execution settings, historical key, canonical origin, archive status, title and read markers. The private `channelDmRoute` in metadata stores the first admitted allowlist row and native recipient. |
| `sessions.conversation_state` | JSON conversation revision, live submission IDs, branch links and context. Each change writes the corresponding `inbox` summary in the same transaction. The inbox reads metadata, summary and cursor independently of claim bodies and originals. |
| `messages` | PK `(session_id, lifetime, id)`, unique `(session_id, lifetime, cursor)`. Role, content, opaque metadata and original UTC creation instant persist per membership. Copying an original into a branch preserves its ID and allocates its position in that branch. |
| `conversation_records` | PK `(session_id, lifetime, id)`, unique `(session_id, lifetime, position)`. One tool, approval or context-change row for display, with its JSON in `record`. `position` keeps insertion order. `kind` and `state` are indexed copies that decide the inbox's waiting flag. |
| `conversation_attempts` | Turn ID and scoped submission identity. Both request and answer reference the full message membership key. |
| `conversation_artifacts` | PK `(session_id, lifetime, kind)`. Private recovery, findings and provider context use separate JSON payloads. The session lock guards lifetime, activity and generation checks. Deleting the session cascades to its artifacts. |
| `attachment_files` | UUID upload ID, immutable manifest with SHA-256, stage and removal operation ID. The only payload is the owner-only file `attachments/<uuid>` under the protected instance root. The volume carries its own copy of the installation marker. |
| `attachment_uses` | Session, lifetime and attachment ID with a draft, original message ID or pending submission. A branch acquires its own membership. Pending uses protect the bytes without granting read access. |

`PostgresAttachments` records upload intent before writing, verifies the file and makes the draft available.
The original and its attachment uses commit together. Opening the bytes rechecks membership and the current channel
grant. History and export read only manifests. The last release retires access before unlink. Recovery confirms
the expected digest for a write or absence after unlink. An ambiguous result stays blocked under the original ID.

Epoch 2 session and original timestamps use UTC ISO 8601. Append locks the session and commits the allocated cursor,
original, supplied attempt links and eligible PostgreSQL text chunks together. Replacement keeps the cursor and
original time. `ConversationIndexProjection` derives the document ID from session and original IDs and the scope
from session and lifetime. Both indexing and retirement use the persisted session principal. Clear and deletion
remove attempts before originals. The lifetime fence prevents a delayed writer from reviving a retired original.

Older epochs, missing and malformed objects and partially initialized pairs all block ordinary opens.
Only explicit setup creates the schema. See the [installation guide](../../docs/guide/postgresql.md#fresh-installation-for-033).

### 3.3 Serving interlock

Under [ADR-074](../adrs/074-postgresql-writer-ownership.md), the serving writer takes the lock on the
session that runs the transactions. After validation, owners reconcile their own receipts on this session. The last lock
check opens admission for fresh work. On loss, the interlock retires the admission before reconnecting. On stop, it closes
admission before draining or aborting the current writer and closing its session.

The [startup sequence](system-architecture.md#storage) runs on first acquisition and on each replacement session.
A competing writer, incompatible stores or a ten-minute recovery timeout ends serving. Read-only status, doctor
inspection and cleanup previews take no writer lock. Enforced cleanup and both rebuild commands take the
same lock as `serve`. Standalone execution never opens this backend.

### 3.4 Tables

Restore the operational rows with the same installation, configuration and protected pending schedule changes.

| Store | Recovery boundary |
|---|---|
| `server_kv` | Exact key and value. Prefix reads are literal. Standalone checkpoints retain private `kv.json`. |
| `thread_bindings` | One native channel plus thread key and the serialized `RunThreadBinding` of the workflow run posting there. Lookups see the last committed projection; a row without a `runId` is ignored. |
| `channel_claims` | A held source retains grant, sender, native route and staged file references until refusal or original admission. Admitted sources link to the exact turn or webhook run. An outbound ID and target digest track each native part, dispatch phase, revision and receiver receipt independently of work status. |
| `schedule_fires` | One ID per fire. The definition and destination fingerprints bind both phases. Queued delivery retains its result until settlement. The receipt `undelivered` marks a settled announcement nobody received. One-shot fingerprints prevent rearming an unchanged definition. |
| `usage_events` | One ID per admitted turn or isolated evidence call. The original day and optional durable session determine which totals change. A null reading marks an open gap. |


All timestamps are ISO 8601 `TEXT`; JSON columns are `TEXT`. Source: `schema_identity.dart` (the bootstrap statements).

| Table | Row | Notes |
|-------|-----|-------|
| `tasks` | Task | `status`; `version` (see below); `config_json` (model override, budget, `origin` `RunOrigin` set at creation with optional `admittingRow`, push-back state); `worktree_json`; `created_by`; `max_retries`/`retry_count`. `agent_execution_id` FK to `agent_executions` (`ON DELETE RESTRICT`). Soft refs: `project_id`, `workflow_run_id`, `step_index`. `type` is an inert placeholder (`'task'`); a retained `research`/`coding` value makes the task read as a refusal marker. Indexes: `status`, `type`, `(status, type)`, `workflow_run_id` |
| `agent_executions` | AgentExecution, the runtime primitive under both tasks and workflow steps | `provider`, `model`, `workspace_dir`, `container_json`, `budget_tokens`, `harness_meta_json`, `started_at`, `completed_at`. `session_id` is a soft reference to `sessions.id`. Indexes: `session_id`, `provider` |
| `workflow_step_executions` | Workflow-only metadata of a step task | PK `task_id` (FK `ON DELETE CASCADE`), `agent_execution_id` (FK), `workflow_run_id` (soft), `step_index`, `step_id`, `step_type`, `git_json`, `provider_session_id`, `structured_schema_json`, `structured_output_json`, `follow_up_prompts_json`, `map_iteration_index/total`, `step_token_breakdown_json`. Indexes: `(workflow_run_id, step_index)`, `agent_execution_id` |
| `task_artifacts` | Artifact record | FK `task_id` `ON DELETE CASCADE`; `kind` is `diff`, `document`, `data`, `branch` or `pr`; `path` is the absolute file path under `tasks/<taskId>/artifacts/`, or the URL/branch name for `pr`/`branch` kinds. Index: `task_id` |
| `task_effects` | Task-owned dispatch and file evidence (hosted) | `id` identifies the operation. `task_id` is a soft reference. Unique `(task_id, version, phase)` pins the reviewed or running version. `target` identifies the resource or turn. `intent` holds private preparation data. `state`, `revision` and `receipt` change together. UTC `created_at` orders pending rows with `id` as tie-breaker. Indexes on `(state, task_id)` and `(target, state)`. [Task recovery](task-execution-architecture.md#24-state-machine) owns settlement. |
| `task_events` | Append-only task timeline | `task_id` (soft), `kind` (enum name), `details` (JSON, shape per kind). A transition and its status event commit together. Subscribers receive `TaskEventCreatedEvent` after commit. A failed insert rolls back the transition. Indexes: `task_id`, `(task_id, kind)`, `timestamp` |
| `turns` | TurnTrace, one row per task turn | `session_id`, `task_id`, `runner_id`, `model`, `provider`, token counters (input, output, cache read, cache write), `is_error`, `error_type`, `tool_calls` (JSON envelope `{records, count, failedCount, truncated}`). No FKs. Indexes: `session_id`, `task_id`, `started_at`, `model`, `provider` |
| `workflow_runs` | WorkflowRun | `definition_name`, `status`, `definition_json` (snapshot taken at start), `variables_json`, `context_json`, `execution_cursor_json`, `workflow_worktree_json` (`{"items": [...]}`), `origin_json` with optional `admittingRow`, `total_tokens`, `current_step_index`, `error_message`. Indexes: `status`, `definition_name` |
| `workflow_effects` | Protected installation | Unique (`run_id`, `slot`), operation id, target digest, state, revision, receipt and step outcome. The foreign key to `workflow_runs` protects unresolved evidence. |
| `review_feedback` | ReviewFeedback, one append-only row per task review or gate resolution | `task_id`, `run_id` (a gate's run, or the run a reviewed task belongs to), `project_id`, `step_id`, `revision`, `resolution` (`accept`, `reject`, `push_back`, `approved`, `rejected`, `changes_requested`), `text` (`''` when no comment), `resolver_kind` (`admin`, `channel`, `agent`, `mcp`, `system`, `unknown`), `resolver_id`, `resolver_name`, `surface`, `created_at` (UTC, fixed six-digit fraction so text order is time order). No FKs: rows outlive deleted tasks and runs, and nothing updates or deletes them. Written only by `ReviewFeedbackRepository.append` inside the transaction of the status change it records. Indexes: `task_id`, `run_id`, `project_id`, `created_at` |
| `prompt_job_runs` | PromptJobRun, one record per prompt fire that had a prompt to run or admitted Dreaming fire | `job_id`, `started_at`, `ended_at` (null while running and for a fire cut off by a server stop), `status` (`running`, `completed`, `failed`), `session_id` (soft; the last attempt's cron session), `error` (the last attempt's), token counters (input, output, cache read, cache write, summed across attempts), optional typed Dreaming details (status, counts and reported usage only). Times UTC with a fixed six-digit fraction. No FKs. Written only by `PromptJobRunRepository`: `ScheduleService` inserts `running` and finishes it once; `dartclaw serve` marks records still `running` at start `failed`. Callback, shell and task jobs, and skipped fires, write none; `usage_events` keeps its per-turn `cron:<id>` entries beside it. Indexes: `job_id`, `status`, `started_at` |
| `kg_facts` | Temporal knowledge-graph fact | `entity`, `predicate`, `value`, `valid_from`/`valid_to`, `source`, `owner`, `invalidated_at`, `invalidation_reason`, `domains TEXT[] NOT NULL DEFAULT '{}'`. The optional `publication_witness` is an opaque decision digest omitted from fact reads. Invalidations retain the row. The index covers `(entity, predicate, valid_from, valid_to)`. |
| `knowledge_imports` | Accepted input and destination progress | The claim ID and source digest bind the reviewed markdown, captured labels, findings and facts. One claim reserves a page. A corpus marker proves each observation, fact IDs share the graph transaction, and the wiki owner compares the stored postimage. Archiving the original retires the proposal. |
| `evidence_records` | Attributed third-party record | PK `(source, external_id)`. Stores the original body, optional title, URL, author, UTC creation time, domains and JSON metadata. A SHA-256 content hash detects changes and fences offline Slack edits. Historical Slack labels and tombstones survive replay. The claim digest and matching feed range share the ingestion transaction in `server_kv`. `tombstoned_at` retains the identity of records a snapshot removed. |
| `memory_chunks` | Derived memory search row | `user_id` (principal), `locator`/`entry_id`/`entry_revision`, `role`, `provenance`, `source`, `category`, `chunk_index`, `text`, `content_tsv tsvector NOT NULL` with a GIN index |
| `conversation_chunks` | Derived conversation search row | `message_id`, `user_id`, `session_id`, `role`, `chunk_index`, `text`, `created_at`, `content_tsv` with a GIN index |
| `evidence_chunks` | Derived live evidence search row | `locator`, `chunk_index`, `text`, `url`, `author`, `created_at`, `domains TEXT[]`, `content_tsv` with a GIN index. |
| `memory_vectors`, `conversation_vectors`, `evidence_vectors` | Optional derived vectors | PK `(user_id, document_id, chunk_index)`; `content_hash`, `model_fingerprint`, `dimension`, `embedding public.vector`. Index: `(user_id, model_fingerprint, dimension)` |
| `dartclaw_schema` | Epoch marker | Single row `id = 1`, `epoch = 2`, `installation_id` |

**Tool-record `sourceLocators`.** A successful `memory_search` record in `tool_calls` carries the returned locators in
first-return order, deduplicated and capped at 50. A failed call, any other tool, or a malformed result leaves `[]`, as
do legacy records. They ride the existing JSON envelope: no column, no source replay store.

**Optimistic concurrency.** `tasks.version` increments on every update. `update` matches on `(id, version)`.
`updateIfStatus` and `updateMutableFieldsIfStatus` also match the expected `status`. A lost race returns `false`
and leaves the linked execution unchanged. Config merges lock the task row with `SELECT … FOR UPDATE`.
`workflow_runs` updates take optional `expectedStatus` and `expectedUpdatedAt` guards. `transitionStatus` checks the
current status. `setWorktreeBinding` locks the run with `SELECT … FOR UPDATE` and replaces only the named key.
Ordinary checkpoints leave the bindings intact.

**Checkpoint authority.** Protected installations commit progress, cursor and `context_json` on the same row.
The same update projects `summary_project`, `approval_step`, `step_count` and `token_usage_complete` for lists ordered by
`started_at`, then `id`. A false usage flag keeps the displayed token count a lower bound.
Detail reads alone return the definition, context, cursor and worktree bindings. Standalone runs
retain the atomic `workflows/runs/<runId>/context.json` fallback for lightweight snapshots. `origin_json` is written once by `insert`; `update` never touches it, and SQL
`NULL` reads as surface `unknown`. A non-null value that does not decode throws rather than inventing provenance. It is
the `RunOrigin` JSON a task's `config_json.origin` holds too, including `admittingRow` when available. A workflow origin
can also record `starter` (who started the run). A task row with no `origin` key, or one that does not decode, reads as `unknown`; a 0.28.1 task origin (no
`surface` key) is read in place as its channel.

See [fresh installation](../../docs/guide/postgresql.md#fresh-installation-for-033) for compatibility.

---

## 4. Standalone Execution Checkpoint

`FileExecutionStore` (`dartclaw_core/lib/src/storage/file_execution_store.dart`) owns `standalone/execution.json`, a
versioned JSON document (`schemaVersion: 1`) with the maps `tasks`, `agentExecutions`, `workflowSteps`, `workflowRuns`,
`artifacts`, `events` and `traces`. `File*Repository` adapters (tasks, agent executions, step executions)
and `FileWorkflowRunRepository` implement the same contracts as the database repositories.

- **Transactions.** `transaction()` stages every joined repository write in one draft and publishes it once through
  `atomicWriteJson` (owner-only permissions) after the action succeeds; a failed action leaves the previous file untouched.
  Nested transactions throw.
- **Concurrency.** Every operation reloads the checkpoint inside a `RepoLock` (in-process) plus an OS lock on
  `execution.json.lock` (across CLI processes), so parallel steps and separate processes cannot publish stale whole-store
  snapshots.
- **Corruption.** A malformed or unsupported checkpoint refuses to load; it is never reset.
- **Origin.** `workflowRuns` records carry `origin` as a key; a checkpoint from before origin existed reads as `unknown`,
  and `update` keeps the stored origin and current worktree bindings. Only `setWorktreeBinding` changes a binding after creation.
- **Single owner.** `StandaloneExecutionLease` takes `standalone/execution.owner.lock` so one execution process owns the
  directory. This protects the per-process caches of the standalone session and KV services while allowing parallel steps
  inside the owner. Lifecycle-only control (`workflow status`, pause, cancel) reads and updates the checkpoint through its
  file lock without taking the lease. The lock file holds the owner's record: PID, run ID, start time and the agent
  processes it started, each with its start identity. `status --json` reports it as `owner` from a non-blocking probe,
  and a record without a held lock is stale. The format is internal; `status --json` is the contract.
- **Recovery.** A standalone run starts only the requested run; automatic recovery of incomplete runs
  (`recoverIncompleteRuns`) happens only in server startup. The process that takes the lease after a dead owner ends the
  recorded agent processes whose identity still matches. `resume --standalone` then accepts the orphaned `running` run,
  sets its `running` tasks to `interrupted` and its `queued` tasks to `cancelled`, and continues at the persisted cursor.
- **Durability.** Atomic replacement and process-crash recovery, not a power-loss guarantee. Back up with every standalone
  process stopped.

Provider credentials, workflow definitions and per-run context/artifact files stay in their normal locations.

---

## 5. File-based Stores

### Sessions and messages

The [conversation records](#epoch-2-conversation-records) own durable server sessions and originals.
`SessionService` and `MessageService` share that owner. For admission and routing see
[Session & State](session-state-architecture.md). Standalone execution keeps its register, per-session
metadata and transcripts under `standalone/sessions/`. No server consumer opens those files.

- **Process-retained (temporary) conversations** never touch disk: they live in bounded memory (32 sessions, 500 messages
  per session, 20 attachments per session) and are excluded from every durable observer and index. Creation pins
  `provider`, `securityProfile` and `executionMode` from the host's temporary-conversation capability
  (`POST /api/sessions`, `session_routes.dart`), like a logical-agent session.

### Memory corpus

The canonical memory of one workspace is a closed set of Markdown documents managed by `MemoryCorpusService`
(`dartclaw_core/lib/src/memory/`). A *principal* ties a directory to its derived rows: the owner workspace is principal
`owner`; a named agent's `agents/<id>/workspace` is `agent:<id>`. Only an agent whose tool policy grants personal-memory
access gets corpus services, and a project working directory never changes the pairing. The role of a path is fixed
(`MemoryRole`): `index`, `topic`, `archive`, `observation`, `learning`, `error`, `audit`, `wiki`, `kg`. Only `topic`,
`archive`, `observation` and `learning` entries are projected into the search index (see
[Derived search indexes](#derived-search-indexes)). Every canonical record carries a `MemorySourceRef` (origin kind, source locator, source
event, caller, session ref and optional audience principal). Origin kinds are `turn`, `dailyLog`, `journal`, `inbox`,
`curation` and `migration`. Deduplication and
deletion authorization compare refs with `isExactReplayOf`, which requires source event, caller and session ref to be present
on both sides and equal, including the recorded audience principal.

- **Audience.** `ConversationMemoryAudience` resolves trusted channel origin and the persisted session, independently
  of the Reader and the pinned memory principal. Channel and temporary turns cannot automatically write to a
  personal corpus. The Reader continues to govern wiki, graph and evidence reads. Tool calls, prompt assembly
  and capture use the same audience rule. A channel completion records the admitted row and binding as a
  `channelReplayScope` digest. Replay requires the current digest, while the durable originals remain inspectable.
- **Upgrade.** `MemorySourceRef.canReuseIn` keeps ambiguous automatic derivatives out of reconstruction, retrieval
  and scheduled job input. The original Markdown remains available to the operator. Approved records keep their
  original scope. The projection preserves that decision when rebuilding both lexical and vector rows.

- **Commit protocol.** A multi-file write stages target bytes and backups in `.dartclaw-memory-transaction/`, writes the
  journal `.dartclaw-memory-transaction.json` atomically, replaces each target with `MEMORY.md` last, records the manifest,
  then cleans up. `MEMORY.md` carries the collection revision, so it is the commit marker. Recovery after a crash rolls the
  journal forward if `MEMORY.md` shows the target revision and rolls back from the backups otherwise; an inconsistent state
  raises `MemoryCorpusRecoveryRequired` and the corpus stays unavailable. A crash before the journal exists leaves only
  the staging directory, which the next write deletes. An exception inside a commit runs the same recovery in-process
  and then rethrows. The marker is the `Collection-Revision:` line in the first 256 bytes of `MEMORY.md`. Source:
  `packages/dartclaw_core/lib/src/memory/memory_corpus_authority.dart`.

[![Memory corpus commit and crash recovery](diagrams/data-memory-commit.svg)](diagrams/data-memory-commit.svg)

- **Private findings.** In server schema epoch 2, `SessionFindings` writes JSON in
  `conversation_findings`. Summary and review UUIDs address separate rows. A cursor names a session,
  lifetime and replay scope. Summary and review headers include UTC creation times and bounded list fields.
  Bodies carry the evidence versions. Only the selected detail opens a protected receipt. A generation check on
  the locked source guards extraction, rejection and operation preparation. Lifetime retirement expires receipts
  and inverses after resolution. Approved workspace entries retain their own lifecycle.
- **Private approval.** The operator's explicit decision binds the immutable preview, selected corpus identity and
  revision, source lifetime, original versions and reviewed completion. The session mutation and completion locks
  precede the corpus lock. The corpus checks the base and repeats source authorization and freshness before replacing
  its marker. It persists only an opaque digest of the protected approval in its transaction journal. PostgreSQL holds
  the pending operation in `review_operations` before staging begins. Its approval or reversal UUID, review ID,
  source ID and lifetime, principal, collection ID, expected revision and witness identify exactly one effect.
  The protected JSON includes the immutable receipt and the approval's inverse entries. Its original UTF-8 bytes
  determine the digest. Preserve field order. The journal recovers outside the database transaction. A matching
  commit witness confirms the saved receipt. A verified rollback witness permits a new confirmation after fresh
  checks. Missing proof keeps writes to that principal blocked until the domain owner reconciles the operation.
  Protected receipt and inverse fields never feed recall or the index. Index health follows the current canonical revision
  and fingerprint independently of the original receipt.
- **Private reversal.** The saved approval's verified digest identifies its effective changes. A reversal binds their
  committed entry revisions and fingerprints, the exact inverse, operator, source lifetime, and the previewed collection
  identity, revision and fingerprint. The same mutation authority checks the entire set and authorizes the source and selected corpus at the
  commit marker. Restored entries keep their IDs and provenance and advance their revisions. Removed additions enter the
  deletion audit. The journal binds a separate reversal digest to its commit, so retry can recover the original receipt
  after other changes. The projection owner reconciles search against the new canonical state. A stale projection cannot
  supply a removed addition or superseded entry as current.
- **Manifest.** `.dartclaw-memory-corpus.json` records each member's role, length, digest and record ids so ordinary reads and
  sparse writes open only the relevant documents. Keep the manifest and any in-flight journal when backing up the corpus
  to retain approval proof. Missing member metadata can be rebuilt from Markdown. The Markdown alone cannot establish
  an approval receipt. A semantic mismatch triggers stopped-edit reconciliation or fails closed. Startup authenticates each corpus in bounded
  batches before publishing its manifest or healthy index state. A failed corpus stays unavailable without affecting the
  owner or other workspaces.
- **Limits** (`MemoryResourceLimits`, fixed): 64 MiB per source file (host reads of workspace text fail closed above it);
  a daily observation record is cut at 512 KiB and a date partition accepts up to 8 MiB (an append that would exceed it is
  rejected before mutation, never trimming prior records); a recursive request admits at most 1,000 files and 64 MiB.
- **`errors.md` and `learnings.md`** are corpus members written through the same authority, CAS and lock as the curated
  roles, so a role-scoped write leaves unselected members byte-identical. `SelfImprovementService` (errors)
  and the `memory_observe` handler (learnings) keep the newest 50.
  A pre-canonical `errors.md` is converted by startup preflight; unrecognized remainder is kept under `memory/legacy/`.
- **Wiki.** `workspace/wiki/` is read in place by `WikiSearchSource`; it has no PostgreSQL projection.
  It applies the authority-derived label predicate during the scan, before ranking and the result cap.
  Frontmatter `provenance` drives search trust: `human-authored` and `hybrid` rank trusted, and `llm-authored` ranks
  trusted only while `sources` is non-empty. Any other stored value is preserved untouched by the writer, ranks untrusted,
  and is reported by wiki lint. A `human-authored` or `hybrid` page that gains synthesized content becomes `hybrid`; a page
  with no frontmatter becomes `hybrid`, and a page with frontmatter but no `provenance` stays unlabeled.
  The page store also owns the `domains` key. Explicit label lists are trimmed, lowercased, and deduplicated.
  Writers that omit labels preserve the stored value, including an invalid hand edit that reads as unlabelled.
  Inbox extraction labels new pages and facts. For a merge, every stored label must belong to the incoming
  set unless it includes `public` on the source. The inbox rejects wider audiences before a merge turn and
  compares the exact reviewed Markdown before durable writes and again at page replacement.

### Derived search indexes

| Corpus | Source of truth | Projection | Document id |
|--------|-----------------|------------|-------------|
| Memory | Eligible canonical `topic`, `archive`, `observation` and `learning` entries (`errors.md`, `MEMORY.md`, `MEMORY.audit.md` are never indexed) | `MemoryIndexProjection` to `memory_chunks`, per principal | Entry locator |
| Conversation | Visible user and assistant rows in durable conversation originals, including archives of proven origin | `ConversationIndexProjection` to `conversation_chunks`, one chunk per original, under the session’s pinned workspace principal or `owner` | Session ID, lifetime and original message ID |
| Evidence | Live records in `evidence_records` | `EvidenceProjection` to `evidence_chunks`; title and body split into chunks with attribution and labels | `EvidenceLocator` |
| Knowledge graph | `kg_facts` (authoritative, not derived) | None; `PostgresFactSearch` builds a query-time vector with `database.fts_language` | n/a |

The public exact target uses the session and original message IDs. The derived key adds the lifetime. The existing
PostgreSQL columns store the derived key in `message_id` and the session/lifetime scope in `session_id`. Startup
reprojects older keys from originals and reconciles retired scopes. Query and inspection authorize the scope before
ranking and reopen results against the original. Archive preserves the origin, while an in-place clear retires the
scope in the same commit as the originals.


[![Derived search projections](diagrams/data-search-projections.svg)](diagrams/data-search-projections.svg)

Memory and conversation rows are scoped by principal, `owner` or `agent:<id>`. Evidence uses a single shared corpus
whose lexical and vector rows have `user_id` `shared`.

After changing `database.fts_language`, stop serving, run `dartclaw rebuild-index` and start again.

- **Live maintenance.** Memory writes re-project through a post-commit hook registered on the corpus; the hook records
  health and, if projection fails, marks the index degraded while canonical memory stays available.
  The session transaction commits eligible lexical conversation rows with their originals and retires them with their lifetime. Archive retains authorized history.
- **Evidence maintenance.** `EvidenceStore` updates or retires chunks in the same transaction as the authoritative
  records. `VectorSynchronizer` reconciles affected evidence locators after commit and re-syncs the corpus at hybrid
  startup. Both retrieval queries filter eligible labels before ranking and limiting candidates. The vector query
  joins by corpus, locator and chunk index to test the live chunk's labels. A relabel changes admission without
  re-embedding the chunk.
- **Health evidence.** `IndexHealthStore` writes `.dartclaw-memory-index.json` beside each corpus (`healthy`, `degraded`,
  `rebuilding`, `unknown`, with the canonical and index revision and fingerprint). An interrupted `rebuilding` reads as
  `degraded`. `CanonicalIndexReconciler` revalidates a current index at startup and rebuilds a stale one.
- **Rebuild** (`dartclaw rebuild-index`, DartClaw stopped): validates managed identity markers, enumerates the owner and the
  read-eligible named agents, and replaces each principal's memory projection through `TransactionalRebuildTarget`: populate,
  validate and swap inside one transaction, so a failure keeps that principal's prior rows, with stable locators, revisions,
  provenance and source timestamps. The conversation and evidence owners reconstruct eligible chunks
  from their authorized PostgreSQL originals. Both CLI registrations acquire the serving lock.
- **Vectors.** `PostgresVectorIndex` keeps every mutation transactional, scopes enumeration and ranking by `user_id`, and
  ranks only rows matching the query's model fingerprint and dimension with the public-qualified cosine operator.
  `VectorSynchronizer` (`dartclaw_search`) reuses a vector only when its content hash and provider fingerprint still match,
  retires stale identities, and refuses a late result whose source changed. An embedding failure leaves the lexical index
  current and counts as unembedded. `PostgresVectorIndex.missingCount` counts those chunks in SQL for search status and
  diagnostics, so neither text nor vectors leave the database. A changed provider or model makes earlier vectors ineligible until reconciled at startup
  or by `rebuild-index`.

### Instance-local and small stores

| Store | Contents | Write behavior |
|-------|----------|----------------|
| `standalone/turn_state.json`, `standalone/kv.json` | Private turn state and KV for standalone execution | File writes inside the standalone lease |
| `audit-YYYY-MM-DD.ndjson` | Guard audit entries | Appends serialized on one future chain; a failed append is logged and never delays the guard verdict |
| `projects.json` | Object keyed by project id, runtime-created projects only; `Project` JSON (`dartclaw_kernel/lib/src/project_runtime.dart`) | `atomicWriteJson` of the full registry. Config-defined projects come from `projects:` in the config, and the implicit `_local` project is the runtime working directory; neither is persisted. Project semantics: [Task Execution](task-execution-architecture.md) §9 |
| `pending-schedule-changes.json` | Parked `schedule_upsert` bodies awaiting approval | `PendingScheduleChangeStore`; refuses above 100 records or 1 MiB |
| Channel state | `signal-sender-map.json`, `google-chat-user-oauth.json` (owner-only), `google-chat-subscriptions.json` | Owned by the channel packages. WhatsApp sidecar state is not a DartClaw store |

Governance counters (rate limits, loop detection, pause queue) are in memory and reset on restart; daily totals persist through the shared KV owner. See [Security Architecture](security-architecture.md) § Runtime Governance.

---

## 6. Relationships

### Entity map

[![Entities and reference enforcement](diagrams/data-entities.svg)](diagrams/data-entities.svg)

Arrows run from the referencing row to the row it names; `N:1` reads many rows to one and `0..1` marks a nullable
column. Run thread bindings, search rows and knowledge-graph facts are left out of the figure; the table below lists every
reference.

### Cross-store references

| From | To | Enforced? |
|------|----|-----------|
| `tasks.agent_execution_id` | `agent_executions.id` | **Yes**, FK `RESTRICT` |
| `workflow_step_executions.task_id` | `tasks.id` | **Yes**, FK `CASCADE` |
| `workflow_step_executions.agent_execution_id` | `agent_executions.id` | **Yes**, FK |
| `task_artifacts.task_id` | `tasks.id` | **Yes**, FK `CASCADE` |
| `agent_executions.session_id` | `sessions.id` | No. A task reaches its session only through its execution; session protection from pruning is by convention (`SessionType.task`) |
| `tasks.project_id` | `projects.json` or config | No (database to file); null means the implicit `_local` project |
| `workflow_effects.run_id` | `workflow_runs.id` | Yes. A claim requires its original checkpoint |
| `tasks.workflow_run_id`, `workflow_step_executions.workflow_run_id` | `workflow_runs.id` | No |
| `task_effects.task_id`, `task_events.task_id`, `turns.task_id`, `turns.session_id` | tasks, sessions | No. Receipts, events and traces survive deletion |
| `review_feedback.task_id`, `review_feedback.run_id` | `tasks.id`, `workflow_runs.id` | No. Feedback rows survive deletion |
| `prompt_job_runs.session_id` | `sessions.id` | No. Records outlive the pruned cron sessions they name |
| Message append | `sessions.id` and lifetime | Cursor allocated in the session transaction |
| `memory_chunks` / `conversation_chunks` (and vectors) | canonical memory / `messages` | Derived; reconciled by `rebuild-index` |
| `RunThreadBinding.runId` | `WorkflowRun.id` | No. Startup `reconcileRunThreads` prunes bindings of ended or unknown runs |

### Lifecycle dependencies

| Event | Effect |
|-------|--------|
| Session deleted | The transaction retires session membership and its projections. Branch copies keep independent originals and attachment uses. |
| Session archived | Type becomes read-only `archive`; originals and conversation rows are kept (owner-authorized archived-lifecycle search) |
| Terminal task deleted | SQL removes the task, artifact and step execution rows in the same commit that leaves a retirement receipt in `task_effects` with task ID, version and completion time. Events, traces, acceptance history and external files remain. The task age policy can later remove the managed artifacts. |
| Workflow run ends | Its thread binding is removed after the terminal post |
| Memory or chat-facing message changes | The principal's lexical rows update first; hybrid then reuses matching vectors and embeds the rest |
| Embedding provider or model changes | The new fingerprint makes earlier vectors ineligible; startup and `rebuild-index` reconcile owner and managed-workspace corpora independently |
| Server restart | Serving reconciles open operations before admission. Orphan `turn_markers` are reported once per affected session. |

---

## 7. Write Safety

**Atomic replace.** Mutable JSON goes through `atomicWriteJson` / `secureWriteFile`
(`dartclaw_core/lib/src/storage/atomic_write.dart`): write `<target>.<random>.tmp`, flush, rename over the target. A crash
leaves an orphan temp file and the original intact; opening a store sweeps stale temps where it owns the directory. An
existing target keeps its POSIX mode; `restrictPermissions` forces `0600`. `ConfigWriter` copies the current file to
`.bak` first (aborting if that fails), then replaces the symlink-resolved target.

**Serialization.** Concurrent writers are serialized per resource:

| Service | Mechanism | Guards |
|---------|-----------|--------|
| `PostgresConversations` | Writer transaction with lifetime and revision checks | Routes, metadata, originals and lexical updates |
| `UsageTracker` | Usage event identity and transaction | Daily totals and budget warning claims |
| `KvService` | PostgreSQL transactions | Server values and prefix updates |
| `MemoryCorpusService` | `BoundedWriteQueue` + a static `RepoLock` per workspace + journaled commit | All corpus mutations, pruning, derived-index updates |
| `SelfImprovementService` | Own queue, then the corpus authority | `errors.md` |
| `ConfigWriter` | Own queue | YAML rewrites |
| `FileExecutionStore` | `RepoLock` + OS file lock | Standalone checkpoint |

`BoundedWriteQueue` holds at most 1,000 pending operations, warns at 800, and fails an operation that would overflow it.

Guard audit appends and `turns` inserts from `TaskExecutor` run unawaited. `task_events` inserts are
awaited.

---

## 8. Retention & Maintenance

| Data | Policy | Trigger |
|------|--------|---------|
| `audit-*.ndjson` | Partitions older than `guard_audit.max_retention_days` (default 30; 0 keeps all) deleted | Session-maintenance job |
| `errors.md`, `learnings.md` | Newest 50 records | On write |
| Topic entries | `MemoryPruner` archives entries older than `memory.pruning.archive_after_days` (90) to `MEMORY.archive.md` and removes exact replays, then regenerates the bounded index. Owner workspace only | Cron `memory.pruning.schedule` (`0 3 * * *`), `memory.pruning.enabled` |
| Daily observations | 512 KiB per record, 8 MiB per day partition; no age limit | On write |
| Sessions | Pipeline: archive stale (`sessions.maintenance.prune_after_days`, 30), count cap (`max_sessions`, 500), delete orphaned cron sessions (`cron_retention_hours`, 24). `mode` defaults to `warn`; main, active-turn, active-channel, active-cron and task sessions are protected | `sessions.maintenance.schedule` (`0 3 * * *`) and `dartclaw sessions cleanup` |
| Task artifacts | `tasks/<id>/artifacts/` and artifact metadata after `tasks.artifact_retention_days` (0 disables). Requires an old completion or terminal deletion receipt. Preserve retries, parent-run holds, claimed effects, Git state and independent workspace copies. | Same job and CLI |
| Attachment bytes | Only retired identities without live or pending uses. Check volume, manifest and digest. An inconclusive removal stays pending under its operation ID. | Same job and CLI in enforce mode |
| Evidence | Withdrawal hides the locator and removes search copies. Only a separate, digest-bound `evidence --purge` clears the withdrawn payload. Keep the identity, hash and withdrawal time against replay. | Offline evidence owner |
| Review receipts | Archive, clear or deletion retires reversal access and settled receipts. Archive keeps undecided proposals, which clear or deletion retires. Held operations remain protected. Approved workspace memory, published facts and sibling sessions remain under their own rules. | Conversation lifetime owner |
| Workflow runtime artifacts | `workflows/runs/<id>/runtime-artifacts` of old completed or cancelled runs with resolved effects, opt-in via `workflow.runtime_artifacts_retention` | `dartclaw sessions cleanup` |
| Webhook markers | Processed markers purged after 7 days | On reservation, at most hourly |
| `task_effects`, `task_events`, `turns`, `workflow_runs`, `review_feedback`, `prompt_job_runs` | None (unbounded) | |
| Derived search tables | Rebuilt from canonical sources | `dartclaw rebuild-index` and startup reconciliation |

The report groups PostgreSQL allocations, including reusable pages and indexes. Logical removal does not
establish disk reclamation. Local files count as removed only after unlink. Preview bytes are estimates.
A held or unverifiable payload still needs investigation. The scheduled job alone applies audit partition age.
Operator-managed workspaces, processed drops, external sources, standalone files, exports, SQL histories,
backups, snapshots and WAL can outlive a live decision. Verify their own expiry and replay later decisions
before reopening a restore. See [cleanup and expiry](../../docs/guide/configuration.md#session-maintenance).

The memory journal and optional curation schedule each register one owner job plus one uniquely named job per
write-enabled workspace.

---

## 9. Backup & Recovery

PostgreSQL and the file stores are separate authorities; capture both with DartClaw stopped so they describe one state.
Before first serve, [verify the isolated copy](../../docs/guide/postgresql.md#back-up-and-restore) against
the capture inventory and independent history through exclusion of the old host. Keep potentially sent work on
hold, replay later deletions and revocations and check denied reads. After the first new application write,
freeze both states and reconcile external receipts before any return.

| Capture | With | Notes |
|---------|------|-------|
| PostgreSQL | `pg_dump --format=custom` or provider tooling | Durable originals, work and recovery receipts |
| `.dartclaw-installation`, `attachments/` | Protected file archive | The instance and volume markers must match the database |
| `workspace/`, `agents/`, working trees, workflow and task files | File archive with hidden manifests and journals | Keep identities, workspace paths, review proofs and file artifacts |
| Config, operator credentials, audit and channel state | Protected archive or operator-managed store | Include project registry and pending schedule changes |
| `standalone/` | File archive, standalone processes stopped | Only when standalone runs matter |

| Scenario | Recovery |
|----------|----------|
| Derived memory or conversation index stale or missing | `dartclaw rebuild-index`. An incompatible schema is refused before the rebuild |
| Database lost or damaged | `pg_restore` from a verified dump or the provider workflow |
| Installation mismatch | Restore the matching installation or initialize a separate fresh pair. Earlier generations require their original binary and stores. |
| Interlock lost | Wait for ownership, validation, reconciliation and final confirmation. Check storage readiness before sending work. |
| Attachment root missing | Restore the matching protected volume. A manifest can identify a missing file but cannot re-create its bytes. |
| `dartclaw.yaml` corrupted | Restore from `dartclaw.yaml.bak` |

| Canonical memory member deleted | Corpus validation reports it; restore the member from workspace Git or a backup before rebuilding. `MEMORY.md` alone is only the bounded index |
| `execution.json` malformed | The standalone store refuses to load and is not reset; restore from backup |

---

## 10. Where in Code

| Concern | Location |
|---------|----------|
| Ports, storage errors, `DatabaseConfig` | `packages/dartclaw_kernel/lib/src/{database_backend,storage_exceptions,database_config}.dart` |
| Backend, dispatch policy, interlock, schema gate and identity | `packages/dartclaw_core/lib/src/storage/{postgres_*,schema_identity}.dart` |
| Task, execution repositories (database and file), `FileExecutionStore` | `packages/dartclaw_core/lib/src/storage/{database_*,file_*}.dart` |
| Workflow-run repositories, run paths, context persistence | `packages/dartclaw_workflow/lib/src/storage/`, `.../workflow/{workflow_run_paths,workflow_context_persistence}.dart` |
| Sessions, messages, conversation state | `packages/dartclaw_core/lib/src/storage/{session_service,message_service,conversation_state}.dart` |
| Trace and event services | `packages/dartclaw_core/lib/src/storage/{turn_trace_service,task_event_service}.dart` |
| Review feedback record | `packages/dartclaw_core/lib/src/task/review_feedback.dart`, `.../storage/review_feedback_repository.dart` |
| Prompt-job run record | `packages/dartclaw_core/lib/src/storage/{prompt_job_run,prompt_job_run_repository}.dart`; written from `packages/dartclaw_runtime/lib/src/scheduling/schedule_service.dart` |
| Memory corpus, projection, pruner, preflight | `packages/dartclaw_core/lib/src/memory/` |
| Lexical and vector indexes, conversation projection, rebuild and health | `packages/dartclaw_core/lib/src/search/`, `.../storage/{index_reconciler,index_rebuild_target}.dart`; `HybridSearch` and `VectorSynchronizer` in `packages/dartclaw_search/lib/src/` |
| Knowledge graph | `packages/dartclaw_core/lib/src/knowledge/` |
| Local stores and write primitives | `packages/dartclaw_core/lib/src/storage/{turn_state_store,webhook_delivery_store,kv_service,atomic_write,write_op}.dart`; `.../channel/run_thread_binding.dart` |
| Store wiring, standalone lease | `packages/dartclaw_runtime/lib/src/runtime/{storage_wiring,standalone_execution_lease}.dart` |
| Projects, usage, audit, maintenance | `packages/dartclaw_runtime/lib/src/{project/project_service_impl,observability/usage_tracker,maintenance/session_maintenance_service}.dart`; `packages/dartclaw_kernel/lib/src/guard_audit.dart` |
| `rebuild-index` | `apps/dartclaw_cli/lib/src/commands/rebuild_index_command.dart` |
