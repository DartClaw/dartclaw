# Originals search and retention

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S08

## Feature Overview and Goal

**Intent**: A reader can verify what was said against an authorized original, and an operator can remove a conversation without stale results bringing it back.

**Expected Outcomes**

- [OC01] The owner can find and open retained originals through compaction, settling, archive, restart and rebuild.
- [OC02] Conversation lookup returns eligible originals within the admitted conversation, with enough provenance to verify each hit.
- [OC03] Retention and deletion respect the configured policy, and cleared or deleted content stops being retrievable immediately.

## Required Context

- `docs/specs/0.31/prd.md#a8-preserve-searchable-originals-and-enforce-deletion` – original identity, provenance, maintenance and deletion.
- `docs/specs/0.31/prd.md#a4-recover-a-long-conversation-after-losing-provider-state` – scoped lookup beyond the replay budget.
- `docs/specs/0.31/prd.md#executive-summary` – preserve original records and explicitly handle ambiguity on upgrade.
- `dev/adrs/045-pluggable-database-backend.md` and `dev/adrs/060-postgresql-only-storage.md` – PostgreSQL schema gate and rebuildable projections.

## Acceptance Scenarios

- **S01 [OC01] [runtime] Retained originals stay findable**
  - **Given** Alex and Blair have a durable conversation with recorded authors and timestamps, and a web fork copies a visible prefix under the same principal.
  - **When** the original compacts, cold recovery runs, the owner settles and reopens it, then maintenance archives it and the operator rebuilds the index with the server stopped.
  - **Then** the owner's archived search and exact links open the same original IDs, authors, text and timestamps. The fork's copy has its own search row and exact target even with the same message ID. Scoped results and totals exclude the other copy. A replacement conversation has no recall of its archive.
- **S02 [OC02] [runtime] A conversation can recover an eligible original outside replay**
  - **Given** a long conversation has a Thursday decision beyond both replay character limits, with similar text in a sibling thread, a blocked attempt and an archived predecessor.
  - **When** an admitted turn looks up the decision by query and exact source, including under a reported index outage.
  - **Then** only the active conversation's eligible original can return with its source ID and speaker. Bounded source lookup stays available for accessible originals and reports uncovered ranges or unavailable sources. Unknown, foreign, cleared and inaccessible targets disclose no content or source details.
- **S03 [OC01,OC02] [runtime] Hybrid ranking stays within scope**
  - **Given** a semantic-only eligible hit and a stronger semantic hit in an excluded thread, with zero lexical hits for the query.
  - **When** a caller searches the eligible thread with a limit of one and inspects retrieval evidence.
  - **Then** the eligible hit survives. Counts, rank evidence, snippets and links contain no data from the excluded thread.
- **S04 [OC01,OC03] [runtime] Archive preserves eligibility by origin**
  - **Given** a populated 0.30 installation has eligible archived chats and ambiguous historical origins, alongside internal agent, job and synthesis sessions.
  - **When** the operator upgrades, runs maintenance and rebuilds.
  - **Then** eligible archives stay searchable. Ambiguous records remain available for authorized inspection without entering agent recall. Internal requests and responses never enter conversation search, including after archival changes their session type.
- **S05 [OC03] [runtime] Preview and enforcement agree on retention**
  - **Given** aged and over-cap conversations, protected sessions and archives of different ages at the disk budget boundary.
  - **When** the scheduler and CLI each run maintenance in preview and enforcement mode.
  - **Then** preview reports actions without mutation. Enforcement archives the eligible age and count targets and preserves protected sessions. Usage above 80% removes the oldest eligible archives first until it reaches the threshold, while usage at or below it triggers no disk deletion. A daily reset follows its own policy and compaction leaves retention unchanged.
- **S06 [OC01,OC03] [runtime] Clear and deletion retire exact targets before indexes catch up**
  - **Given** searchable lexical and vector hits, saved exact targets, and a parent and fork sharing a message ID.
  - **When** the operator clears an unkeyed chat or deletes an archive through supported operator paths, including stopped-runtime CLI cleanup, with an index update failure and then restart and rebuild.
  - **Then** stale targets refuse immediately and no stale hits, snippets, counts or diagnostics escape. The deleted transcript is gone. Lexical and vector rows reconcile from remaining originals and never restore the removed copy. Either copy can be removed independently. Deletion triggers zero extraction calls.

## Structural Criteria

- **SC01 [runtime]** Incremental projection, startup reconciliation and CLI rebuild use the same origin eligibility and source identity. The public source ID remains separate from the derived index key.
- **SC02** The operator guide and architecture distinguish conversation retention and removal from the lifecycle of saved memory, published knowledge, external feeds and backups. The maintenance figure and configuration guide state the verified disk threshold.

## Scope & Boundaries

### Work Areas

- Authoritative session origin, original reads and conversation search projection, including PostgreSQL lexical and vector flows.
- Operator search, inspect and exact targets, plus admitted conversation lookup through the internal tool surface.
- Reset and deletion lifecycle, scheduled maintenance, CLI cleanup and rebuild, and paired public documentation.

### What We're NOT Doing

- Story S03 provides completed-exchange eligibility. Story S04 provides clear and replacement boundaries. Story S11 extends scenarios S04 and S06 to cover recovery attempts and retained summaries when it introduces them.
- Research, named MCP clients and shared knowledge do not gain transcript lookup. Story S07 owns the admitted audience.

## Architecture Decision

**Approach**: Extend session and message authorities and the existing search projection. Apply the admitted scope before candidate selection and reopen canonical sources before returning results.

## Constraints & Gotchas

- `ConversationIndexProjection.document` uses bare message IDs today. Audit lexical and vector IDs, observer deletions, raw inspect diagnostics and public target mapping together. Rebuild derived keys from originals via the single 0.30 transition. A source count alone cannot show both fork copies reached the index.
- `SessionType.isChatFacing` includes archives. Both indexes and read paths need provenance that survives lifecycle changes. Infer legacy origin only from reliable stored evidence.
- CLI cleanup currently constructs a separate `SessionService` without the runtime index observer. Both paths must retire canonical sources and reconcile derived rows, with stale-source checks while reconciliation is unavailable.

## Implementation Plan

### Implementation Tasks

- **TI01** Owner search and exact links preserve original and fork identities.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_search_commands_integration_test.dart#preserves original and fork targets across archive and rebuild` – compare both sources and exact links through the lifecycle in S01, including the owner's scoped totals and the replacement's isolated lookup.
  - **SATISFIES**: S01, SC01
- **TI02** Query and exact lookup use admitted conversation scope and recorded outcomes.
  - Use the current turn identity, with no caller-supplied scope widening. Exercise real internal tool discovery and invocation. Check the fallback's read bound at storage.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_original_lookup_test.dart#opens only authorized originals beyond the replay window` – record source reads and compare normal, degraded and denied lookups in S02. Check named MCP discovery and direct calls refuse transcript access.
  - **SATISFIES**: S02
- **TI03** PostgreSQL hybrid search applies scope before ranking and diagnostics.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – extend its existing `storage_wiring_hybrid_postgres_live_test.dart` suite with deterministic embeddings and real pgvector. Drive the scoped reader and owner inspection paths. Assert zero lexical hits, the eligible result at limit one and the excluded candidate's absence from snippets, counts, diagnostics and links visible to the scoped reader.
  - **SATISFIES**: S03
- **TI04** Origin governs eligibility through upgrade, maintenance and rebuild.
  - **Verify**: `packages/dartclaw_runtime/test/session/session_lifecycle_conversation_index_test.dart#keeps internal origin excluded after archive and rebuild` – start from populated legacy fixtures, exercise the maintenance paths and compare incremental, startup and rebuilt rows for every source and outcome in S04. Retain the ambiguous originals for authorized inspection.
  - **SATISFIES**: S04, SC01
- **TI05** Scheduled and CLI maintenance enforce existing retention boundaries.
  - **Verify**: `apps/dartclaw_cli/test/commands/cleanup_command_test.dart#agrees with scheduled maintenance on retention boundaries` – drive both entry points through the same fixture in preview and enforcement. Check action order and exact survivors at and above the threshold, then verify daily reset and compaction independence.
  - **SATISFIES**: S05
- **TI06** Clear and delete reconcile all projections without allowing stale reads.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_search_commands_integration_test.dart#retires cleared and deleted originals during index failure` – fault the projection update after the canonical operation. Test exact targets, ordinary results and inspect diagnostics before and after restart and rebuild. Cover owner clear, archive delete and offline cleanup, both fork deletion orders, and zero extraction dispatches.
  - **SATISFIES**: S06
- **TI07** Guides, architecture and prompt inventory match the implemented read and retention paths.
  - **Verify**: `inspect: dev/architecture/session-state-architecture.md:334` – compare the maintenance and search projection figures, `docs/guide/search.md`, `docs/guide/configuration.md` and `dev/state/PROMPT-SURFACES.md` with the authorized lookup, threshold and lifecycle shown in the tests.
  - **SATISFIES**: SC02
