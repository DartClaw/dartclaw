# Reversal and corrected recall

**Plan**: dev/specs/0.31/plan.json
**Story-ID**: S17

## Feature Overview and Goal

**Intent**: An operator can correct what a future conversation remembers and undo a mistaken approval without losing a later edit or changing the published record.

**Expected Outcomes**

- [OC01] Applied reviews show what an explicit reversal would restore and remove from the selected private corpus.
- [OC02] The whole reversal takes effect once. A changed target or lost permission leaves the corpus untouched.
- [OC03] Fresh conversations receive the current authorized memory before approval, after approval and after reversal.

## Required Context

- `dev/specs/0.31/prd.md#dreaming` – private review and separate publication.
- `dev/specs/0.31/prd.md#d3-review-before-remembering` – reversibility and recall sequence.
- `dev/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – effective audience and capture boundaries.
- `dev/specs/0.31/mockups/dreaming/inventory.md#pages-and-primary-journeys` – journey 3 and the Applied, reversal preview, reversed, blocked and current-entry states in `dev/specs/0.31/mockups/dreaming/memory.html`.

## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] Reverse the complete approved set from Applied**
  - **Given** a recorded approval refined the owner's tentative Monday launch entry to Thursday and added a room booking assignment. The service has restarted. The original conversation and a separately published launch fact are available under their own permissions.
  - **When** the operator opens the saved set under System → Memory → Reviews → Applied, previews the inverse and cancels. The operator reopens the preview and explicitly confirms.
  - **Then** the preview names the selected private corpus, audience and both effects, including the exact values. Opening, canceling and returning cause zero writes. Confirmation restores Monday under the original entry ID at a newer revision and removes the added assignment in one corpus commit. Applied shows the reversal outcome. The original messages and published fact retain their exact values. No new model call runs.
- **S02 [OC02] [runtime] A later edit blocks both parts of the reversal**
  - **Given** the same approval, and either the launch entry changes before preview or an affected entry changes after preview.
  - **When** the operator tries the reversal.
  - **Then** the stale action is unavailable or refused. Both entries retain their current values and revisions. The operator can inspect the authorized current entries and return without reopening an actionable stale preview.
- **S03 [OC01,OC02] [runtime] Recheck authority for every access and confirmation**
  - **Given** an authorized preview for one corpus, and a different selected corpus, an unauthenticated requester or a caller that has lost the applicable review or corpus access.
  - **When** the caller requests the Applied list or detail, opens a preview or replays the confirmation.
  - **Then** a different valid selection clears the old detail and discloses only its own records, counts and actions. Other denied requests disclose no private details. No attempt mutates either corpus.
- **S04 [OC02,OC03] [runtime] Recover an interrupted reversal by its exact outcome**
  - **Given** the canonical reversal commits and the process stops before the outcome view or search index reflects it.
  - **When** the operator restarts and repeats the exact confirmation.
  - **Then** the response reports the original reversal with no second write or count increment. It distinguishes pending index reconciliation from canonical success. A stale hit for Thursday or the removed assignment cannot stand in for current memory while reconciliation is pending. A different edit or a matching revision number cannot establish the reversal's outcome.
- **S05 [OC03] [runtime] Recall follows the current authorized entry**
  - **Given** the Monday entry, an older authorized observation that also mentions Monday, and a proposed Thursday revision with the room booking addition. Journal and curation are enabled.
  - **When** the operator asks the same question from a fresh eligible chat before review, after rejection, after approval on new evidence and after reversal. Run the existing journal and curation paths with a proposal pending.
  - **Then** actual prompt memory and tool retrieval show Monday, Monday, Thursday and restored Monday at the four points. The assignment is current only after approval and before reversal. Older observations cannot supply a superseded value as current and stale projections cannot supply the prior version or a removed entry. Neither job ingests or applies the pending review. A sibling conversation outside the authorized audience and a named MCP client receive no private content or locator. A two-change approval counts one proposal, one approval and two effective changes for that set. Record reversal effects separately from approvals.

## Structural Criteria

- **SC01 [runtime]** The authenticated inverse is prepared from the committed approval's effective changes. One host-owned mutation checks the previewed collection and affected entry revisions, records the reversal outcome with the canonical change and delegates index reconciliation to the existing projection owner.
- **SC02** The operator guide and persistence figure explain whole-set reversal, conflicts, and the difference between saved memory and search readiness.

## Scope & Boundaries

### Work Areas

- Applied history and inverse preview in the existing Memory Reviews surface, including confirmation, conflict and outcome views.
- Corpus mutation, revision checks, outcome recovery and memory projection and retrieval.
- Context Engine guide and memory commit architecture.

### What We're NOT Doing

- Pending approval and exact approval recovery belong to story S16.
- Undo of a published fact or wiki page uses the existing knowledge controls. Reversal changes only personal memory.

## Architecture Decision

**Approach**: Extend `MemoryApplyService` and `MemoryCorpusService` so the inverse uses the same revision checks, writes and projection as the approved set.

## Constraints & Gotchas

- S16 supplies the exact approval outcome and the affected entries before and after the commit. Invert only effective changes. Restore a revised entry with a forward revision and audit removal of an added entry through the current authority.
- Reuse canonical reads and the current corpus revision and fingerprint. An old lexical or vector result can be present after a successful write. Distinguish an observation by role and provenance, and never decide supersession by comparing chat prose.

## Implementation Plan

### Implementation Tasks

- **TI01** Applied previews and confirms one whole-set inverse.
  - Reuse the comparison with the corpus selector already used by `memory_admin_service.dart#MemoryAdminService.detail` and apply through the existing corpus authority.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/memory_reviews_reversal_test.dart#reverses both applied entries only on explicit confirmation` – reopen a saved approval through the actual routes, inspect values and controls, cancel, then confirm. Compare entry IDs, revisions, effective effects and corpus commits. Compare original messages and published fact and assert zero model calls during the decision.
  - **SATISFIES**: S01
- **TI02** A competing edit and access loss fence the entire inverse.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/memory_reviews_reversal_test.dart#refuses stale and unauthorized reversal routes` – exercise every read and action in S02 and S03, including revision drift between preview and confirmation. Inspect the blocked guidance, authorized current entries and corpus selection on return. Compare both corpora before and after refusal.
  - **SATISFIES**: S02, S03
- **TI03** Reversal settlement survives interruption independently of the index.
  - Use the existing commit and projection seam in `memory_corpus_service.dart#MemoryCorpusService.changeSelected`.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_recall_integration_test.dart#recovers a committed reversal before reconciling its index` – interrupt after the canonical write, reopen stores and replay. Inspect the receipt, unchanged revision on retry, canonical records, outcomes and counts. Drive stale lexical and vector candidates through live reads before and after reconciliation. Contrast a competing edit at the matching revision.
  - **SATISFIES**: S04, SC01
- **TI04** The actual memory surfaces expose only authorized current memory.
  - Capture the outgoing frame through normal turn wiring. Call the actual memory tools and named-client research under their normal principals.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_recall_integration_test.dart#recalls the approved value then the restored value in fresh chats` – make each decision through the real review path. Check prompt and retrieved values, roles, revisions and locators, the seeded observation and projection, the two existing jobs' inputs and effects, cross-audience responses and distinct counts at every stage in S05.
  - **SATISFIES**: S05
- **TI05** Public guidance describes reversal through the memory authority.
  - **Verify**: `inspect: dev/architecture/data-model.md:280` – compare the commit diagram and `docs/guide/context-engine.md` against the reversal, conflicts and index outcomes in the runtime proof.
  - **SATISFIES**: SC02
