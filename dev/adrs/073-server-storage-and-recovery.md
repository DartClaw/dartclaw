# ADR-073: PostgreSQL for Durable Server Conversations and Recovery

## Status

Accepted 2026-12-18 for 0.32. Amends the server file layout and cursor implementation in
[ADR-002](002-file-based-storage.md), local recovery, webhook deduplication and the upgrade
path in [ADR-045](045-pluggable-database-backend.md), and the file authorities in
[ADR-060](060-postgresql-only-storage.md) §4. The standalone contract in §7 remains in force.

## Context

An operator replacing a failed host must be able to reopen a thread with an empty sessions directory.
An authorized reader must see the same speakers, queued edit, attachments and replies. A revoked
reader must still be denied. A search hit cannot establish any of those facts.

ADR-002 assumed append-only access within one session. Reply settlement now joins a request to an
attempt and its outcome, branches reuse original IDs, and inboxes span sessions. In a synthetic test
at `ac1a27555`, median settlement time over five warm runs rose from 2.9 ms at 100 pairs to 95 ms at
10,000 pairs. Updating a whole conversation snapshot for each reply would still scale with history size.

## Decision

### Give each record one authority

| Authority | Records |
|---|---|
| Server PostgreSQL | Session identity, active keys, lifetimes, workspace bindings, provenance, revisions, effective context, originals, branch membership, queues, attempts, attachment metadata and references, summaries, reviews and receipts |
| Attachment store | Durable server attachment bytes on the local filesystem by default, or in Azure Blob Storage by explicit configuration |
| Server PostgreSQL, under each operation's existing owner | Thread bindings, in-flight work, webhook claims, feed cursors, durable server KV and usage events, alongside existing work, facts and evidence |
| Protected files | Editable memory, wiki, knowledge inbox, workspace identities, manifests and journals, behavior files, project registry, working trees, custom workflow definitions and file artifacts |
| Operator-controlled storage | Configuration, credentials and security audit, accessible during a database outage |
| Standalone workflow | Its isolated files and execution checkpoint, independent of PostgreSQL |
| Temporary conversation | Bounded process memory for originals and attachments. Exclude content from durable usage, retrieval and recovery. |

Keep lexical and optional vector indexes rebuildable from authorized originals. Never recover an original
or a permission from an index. Bind recovery to the current principal, admitting row, target and workspace.
Preserve inspectable history without inventing missing grants. Recheck access on reuse, export and delivery.
Server recovery runs **after** acquiring database ownership and validating the active installation.

### Commit the operation the caller acknowledges

Keep the existing domain owners and raw `DatabaseBackend`. Expose admission, conditional edit and settlement
as operations. Store independently mutable records in separately addressable rows. Keep public IDs,
cursor values and pagination semantics stable. An edit preserves its message's cursor.

- A session key has at most one current session. Rotate the mapping and archive its predecessor together.
  Preserve the historical key. Scope message identity and cursor order to the session and lifetime. Keep
  completion order separate so two replies may finish in reverse order. A fork preserves original IDs
  in its own history. Deleting either branch must leave the other branch's originals and attachments intact.
- Commit the original, admission, accepted attachment manifest and queue or attempt together. Check the
  expected revision and dispatch state in the edit transaction. A stale edit changes nothing.
- Settle an attempt once, committing its outcome, any answer and the request link together. Publish live
  events after commit. Keep provider calls and network delivery outside transactions. Reconcile uncertain
  effects by operation ID and never replay them automatically.
- Commit a checkpoint with the effect it certifies. Count new usage events once by stable identity, updating
  totals and warning claims transactionally. Report incomplete metering explicitly.

### Update search according to the source

For searchable conversations and evidence, update the affected full-text rows in the same PostgreSQL
transaction as the original. A failed lexical update rolls back the write. For file-backed memory,
project only after the corpus commits. Report degraded coverage and repair missed updates from the
canonical files without undoing a committed memory change.

When hybrid search is enabled, compute embeddings asynchronously after commit. Make outstanding
updates recoverable across restart. Discard late results when the source lifetime, content or model
has changed. Enforce current access and exclude stale or retired sources before ranking. Embedding
failure leaves lexical search available. Plain PostgreSQL remains sufficient for lexical search.

### Store durable attachment bytes separately

Use one `AttachmentStore` contract for local files and Azure Blob Storage. Keep the default local root
outside the sessions directory. Use one configured store per installation. An unavailable Azure store
must never cause a silent switch to local files. Standalone and temporary conversations keep their
existing storage rules.

Store the attachment ID, storage reference, filename, media type, size, digest and owner in PostgreSQL.
The host authorizes each read against the current conversation and its grants. Lists read metadata
alone. Preserve each sender's references in a grouped message.
Verify the payload before committing its accepted reference. Recheck ownership and integrity before
dispatch. A missing or mismatched payload blocks use. Reconcile interrupted uploads and deletions
without deleting payloads referenced by a live branch or pending operation.

### Recover interrupted operations in the domain that owns them

For server operations spanning PostgreSQL and files or blobs, record the operation ID, expected
revision or digest and pending state in PostgreSQL before the external write. Keep file and network
I/O outside the transaction. The domain owner verifies the result before marking the operation complete.
On restart, recognize an already applied change, resume only steps known to be safe and surface
uncertain outcomes for manual reconciliation.

For uploads, verify the staged payload before publishing its reference. For deletion, retire access
first and prevent new references while removing an unreferenced payload. For wiki imports, validate
the whole change before the first write, then persist progress per destination. A resumed import must
neither duplicate a fact nor overwrite a concurrent edit.

A database transaction cannot commit a workspace edit. For private memory approval and reversal, persist
a pending operation with its protected receipt and inverse values in PostgreSQL. Apply the edit through
the existing corpus journal under the expected revision. Confirm the receipt only when the workspace
manifest proves the matching digest committed. After interruption, recover the journal and check that
proof before attempting another write. A matching commit returns the saved result. Ambiguous progress
blocks the affected operation for reconciliation. Never index the receipt or inverse values.

Keep approved memory independent of its source conversation. Disclose loss of reversal before retiring
a receipt. Restore the database, attachment store and retained files at a common recovery point.
Reapply subsequent deletions and access revocations before reopening.

### Start fresh on 0.32

Support a fresh server installation and restore from a matching 0.32 backup. Ship no automatic upgrade,
import command or standalone converter from 0.31. Any transfer of historical records is a separate
operator task. Preserve the previous installation intact. Never reset an incompatible database,
silently replace an existing installation with an empty one or fall back to old session files.

Set the server schema epoch to **2**. Use `SchemaIdentity.currentEpoch` for both bootstrap and
validation in `PostgresSchemaGate`. Require the expected epoch and the full structural checks before
startup or maintenance can change existing data. Refuse older, partial or mixed installations with
guidance to preserve the old database and files and initialize a separate installation. Advance the
epoch only for incompatible changes. It protects clients that check the database before use and
cannot prevent older tools from modifying files directly.

### Retire the session disk budget

Remove `sessions.maintenance.max_disk_mb` and its size-based archive deletion step from scheduled
maintenance and CLI cleanup. The old threshold used 80% of a budget for one directory. That directory
no longer represents session storage. Keep age and count policies, cron retention, protected records
and explicit cleanup. Report storage usage per store and leave capacity monitoring to the operator.
An old budget setting must never authorize deletion under a new interpretation.

## Consequences

The server can recover conversations without session files. Recovering attachments also requires the
matching local files or Azure blobs. Protect database access, attachment storage, exports, backups and
retired files. Operators can choose storage to fit the deployment without moving binary data into SQL.

Prior conversations, work records, knowledge graph facts and usage history do not appear in a fresh
installation. Database failure stops server recovery. Operators still need matching workspaces to
resume affected work or reverse a memory change.

**Reversal** becomes a one-way door at the first new application write. Returning to the previous
installation after that point requires reconciling new operations and external effects. Keep the
previous binary, database and files together until the operator explicitly retires them.

## Alternatives Considered

1. **Extend the existing file services.** An index could speed up reads. Restoring the original files
   and coordinating writes across them would still be necessary.
2. **PostgreSQL binary rows.** A single backup and transaction would cover messages and attachments.
   The operator wants independent payload storage and direct Azure Blob Storage support.
3. **Local files only.** Mounted volumes work with the default implementation. They cannot provide
   direct Azure Blob Storage access without another integration.
4. **Ship a 0.31 importer.** With only the maintainer using DartClaw, a supported cross-store import,
   interruption recovery and reconciliation would serve a single operator's one-time transition.
5. **Keep epoch 1.** Earlier clients tolerate extra tables and columns, so an additive schema change
   alone cannot reliably prevent them from opening a database whose conversation authority has moved.
   Tying the epoch to every release would also reject compatible versions unnecessarily.
6. **Generic compensation engine.** Only the domain owner can tell whether a later edit makes an
   inverse operation unsafe. A shared engine would still need those rules. Logging failures alone
   leaves no reliable way to distinguish applied changes from pending work after a crash.
7. **Defer all indexing.** This shortens writes but introduces a window where committed messages
   are absent from full-text search. Waiting for all indexing instead would make ordinary writes
   depend on embedding availability.
8. **Replace the disk budget with quotas.** Logical byte counts would diverge from physical storage.
   Separate limits would require deletion rules for shared attachments. Neither cost is justified by
   current use.

## Implementation Notes

- Verify that epoch-1 and epoch-2 gates reject each other's databases without mutation. Damage an
  epoch-2 constraint and verify structural rejection. Run cleanup with a former disk budget setting
  and confirm it cannot delete archives based on size.
- Restore a fresh 0.32 thread without session files or local KV. Check a fork, a revoked reader,
  an interrupted approval and a reversal. Exercise five 20 MiB files in one channel message.
  Test upload, interruption before reference commit, restart, restore and deletion with each store.
- Force a lexical update failure and verify rollback. Interrupt embedding and verify that lexical
  results remain available and a revoked source stays excluded when vector processing resumes.
  Compare bytes read to settle one reply as history grows tenfold.

Apply [ADR-074](074-postgresql-writer-ownership.md) before enabling dependent server writes.
It defines how the single writer loses and regains ownership and how each domain reconciles
interrupted operations.

## Project Compliance

The product’s prototype scope and single active server favor extending the existing owners.
[ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) keeps persistence and
access decisions deterministic. One server, one database engine and one
current schema suffice. Local storage requires no new service. Azure Blob Storage is opt-in.

## References

- [Storage layout and recovery](../architecture/data-model.md) and [session lifecycle](../architecture/session-state-architecture.md)
- [Schema identity](../../packages/dartclaw_core/lib/src/storage/schema_identity.dart) and [schema gate](../../packages/dartclaw_core/lib/src/storage/postgres_schema_gate.dart)
- [Cleanup](../../apps/dartclaw_cli/lib/src/commands/cleanup_command.dart) and [index rebuild](../../apps/dartclaw_cli/lib/src/commands/rebuild_index_command.dart)
- [Usage records](../../packages/dartclaw_runtime/lib/src/observability/usage_tracker.dart) and [web uploads](../../packages/dartclaw_runtime/lib/src/api/session_attachment_routes.dart)
- [Slack file intake](../../packages/dartclaw_slack/lib/src/slack_file_intake.dart) and [Google Chat downloads](../../packages/dartclaw_google_chat/lib/src/google_chat_rest_client.dart)
