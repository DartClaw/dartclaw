# Private review and approval

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S16

## Feature Overview and Goal

**Intent**: The operator can verify a proposed private correction against the conversation and decide once what future conversations may learn.

**Expected Outcomes**

- [OC01] Memory and the original conversation open one decision for an authorized change set.
- [OC02] Only a fresh, explicit operator decision can change the selected private corpus.
- [OC03] After an interrupted approval, the operator can distinguish the exact saved outcome from a different edit and check search progress separately.

## Required Context

- `docs/specs/0.31/prd.md#dreaming` – accepted placement and freshness rule.
- `docs/specs/0.31/prd.md#d3-review-before-remembering` – whole-set decision, retention and canonical approval.
- `docs/specs/0.31/prd.md#d2-extract-within-one-audience` – audience and evidence identity.
- `docs/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – shared review contract and separate publication.
- `docs/mockups/dreaming/inventory.md#what-a-decision-covers` – design contract for scoped Reviews, the shared private decision, stale and unavailable notices, and approval outcome. Follow its Memory and original conversation examples, including `memory.html` and `conversation.html`.

## Acceptance Scenarios

- **S01 [OC01] [runtime] Both entries open the same private review**
  - **Given** a daily run and a requested Session summary consider the same Launch planning originals, with a Monday memory entry, a Thursday correction and reason, a room-booking action and an open venue question.
  - **When** the operator opens Reviews and follows the original conversation's review action.
  - **Then** both open the same whole set in the selected private corpus. Show its audience, original conversation, authenticated base, bounded coverage and gaps, earlier context, exact originals, complete before and after values and reasons. Keep the venue question under Handoff notes. The exact-message return restores focus to its citation. Overview keeps current administration and corpus selection. Changing corpus clears the open detail.
- **S02 [OC01,OC02] [runtime] Scope holds at listing, opening and deciding**
  - **Given** the review list includes permitted and foreign proposals, and a conversation has no equally restricted destination.
  - **When** a caller changes corpus, follows exact-message or saved review links, or sends a decision after the underlying source was reset, deleted or revoked.
  - **Then** eligibility precedes counts, limits and paging. Source-only notes remain read-only and appear only where both the source and listing audience permit it. Missing and unauthorized detail display “Review unavailable” without title, values, evidence or actions. Both entry points retire the pending material. Neither the work nor chat attention count includes these reviews.
- **S03 [OC01,OC02] [runtime] Rejecting is a whole-set decision**
  - **Given** the same two-change review is open from both entries and a second run is preparing findings from that evidence.
  - **When** the operator cancels the rejection prompt, then explicitly confirms rejection, and the second run finishes after a restart.
  - **Then** cancelling leaves the set open. Rejection clears both entries, leaves the corpus unchanged and prevents the same change on the same evidence from reappearing, including through explicit preparation or a concurrent scan. New eligible evidence can produce a fresh review with its own decision.
- **S04 [OC02] [runtime] Fresh evidence or a different base requires renewed review**
  - **Given** Thursday is actionable at revision 18. In one trial a later eligible exchange completes with the original citations and base unchanged. In a separate trial an administrator changes the corpus. In another trial only internal jobs, confirmation or sibling activity occurs.
  - **When** the operator submits the old decision, including a request paused before committing while either the completion or the base change lands first.
  - **Then** the first two trials write nothing and replace the old action with the authorized explanation. Explicit preparation uses the current evidence and base and requires a fresh decision. A later cancellation with no supported replacement date can leave notes only. The third trial retains the original action. Confirmation never invokes the model. Changed payload, corpus or audience, copied actions, free-text consent, unauthorized senders and delegated requests cannot apply the preview.
- **S05 [OC02,OC03] [runtime] Approval changes the corpus once**
  - **Given** the operator opens a fresh preview showing the Monday-to-Thursday revision and the addition.
  - **When** both entry points submit its approval concurrently.
  - **Then** the selected corpus commits exactly one whole set. Both requests resolve the same outcome. The authorized view records one proposal, one approval and two effective changes. A run without approval, or a batch with a target outside its reviewed scope, makes no partial change. Journal and curation can still run but receive no pending review and cannot apply its decision. No wiki or graph write occurs.
- **S06 [OC03] [runtime] An interrupted approval recovers its own outcome**
  - **Given** the process stops after the canonical commit and before review status and index projection, and a later conversation completion and unrelated edit land after restart.
  - **When** the authorized operator checks or repeats the same decision.
  - **Then** return the original saved result, including its effective changes and commit revision, without a second write. Show search catching up separately, then current after the latest canonical corpus is reconciled. A different edit at the expected next revision provides no evidence of this approval. While the outcome is unresolved, show “Check approval outcome” and withhold new writes for that approval. A proven rollback leaves any new attempt subject to the normal authority and freshness checks.

## Structural Criteria

- **SC01 [runtime]** The same decision boundary serves both routes. It binds the authenticated actor, original conversation lifetime and source versions, last reviewed eligible completion, exact set, destination, audience and authenticated base. For a new write, check the source position and current grants at the canonical boundary. Resolve a settled receipt before new-write freshness and authenticate before disclosing it.
- **SC02 [runtime]** Approval evidence survives with the corpus commit. Retain the protected before values for revisions and the committed entry IDs and revisions for the full inverse in S17. Pending or rejected text never enters the workspace, prompts, recall or chat search, shared knowledge, named MCP results, notifications or run history.
- **SC03** The operator guide and architecture describe which data can be reviewed, the two distinct ways a proposal goes stale and the difference between saved memory and a current search index.

## Scope & Boundaries

### Work Areas

- Memory dashboard navigation, shared review detail and original conversation return.
- Review authorization, decision transitions, canonical personal-memory apply and derived projection.
- Workspace guide, data model and memory commit figure.

### What We're NOT Doing

- Scheduled scanning and initial Session summary generation belong to S15 and S14. Explicit preparation here uses their evidence and findings path.
- S17 owns reversal and the joined recall proof. S18 owns deliberate wiki or graph publication.

## Architecture Decision

**Approach**: Extend the existing selected-corpus administration and S14 review authority. Apply the bounded set through `MemoryApplyService` and put proof of the exact approval in the existing corpus transaction.

## Constraints & Gotchas

- `MemoryCorpusService.changeSelected` checks revision before preparing the write and projects after commit. A receipt in a post-commit callback leaves the required crash window open. Persist the minimum canonical evidence needed to prove the exact approval. Preserve protected review details and inverse values outside workspace and projection paths.
- Use the source's completion and mutation boundary, including the channel path. A check before an asynchronous admission or corpus wait can go stale. Follow the session-to-corpus lock order and avoid reentering the same `SessionMutationCoordinator` chain.
- Resolve effective corpus scope on the server. `MemoryAdminService.apply` is an existing single-entry form path. Reuse its corpus resolution and canonical write authority. Applying the reviewed set via repeated form calls would expose partial writes.

## Implementation Plan

### Implementation Tasks

- **TI01** Memory and Session summary open the same scoped detail.
  - Extend `memory_page.dart#MemoryPage._render` using the established management shell and design states.
  - **Verify**: `cmd: dart test packages/dartclaw_runtime/test/web/pages/memory_review_page_test.dart packages/dartclaw_runtime/test/static/memory_accessibility_controller_test.dart` – drive both real routes with scheduled and requested findings. Inspect the whole preview, evidence and return control, tab and selection behavior. Exercise the shipped controller for focus restoration to the originating citation.
  - **SATISFIES**: S01
- **TI02** Read and retention rules precede disclosure and mutation.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_lifecycle_test.dart#filters reviews before listing and retires lost sources` – include an excluded latest record, short page, foreign corpus, source-only handoff, direct stale links and each retirement path. Compare counts, exact opens, detail, action responses and attention totals.
  - **SATISFIES**: S02
- **TI03** Rejection settles the shared proposal across concurrent generation and restart.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_lifecycle_test.dart#rejects the exact set across both entries and later scans` – hold the findings writer across rejection, reopen the stores, exercise cancellation and regeneration and inspect review and corpus state.
  - **SATISFIES**: S03
- **TI04** Freshness and exact decision binding govern the whole apply.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_approval_test.dart#refuses a stale or altered decision at commit` – place barriers at the real completion and corpus mutation seams, drive S04 through authenticated actions and assert structured refusals, zero apply and zero confirmation model calls. Drive the fresh preparation path separately. Check actor, source versions, corpus, audience and base independently, including revoked access.
  - **SATISFIES**: S04, SC01
- **TI05** Approved changes and their receipt are durable together.
  - Use the bounded snapshot and run scope in `memory_curation_job.dart#buildMemoryCurationJob` and the selected-set commit in `memory_apply_service.dart#MemoryApplyService.apply`. Keep decision provenance host-authored.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_approval_test.dart#commits one reviewed set and excludes pending review data` – use real corpus writes and both decision routes, inspect committed changes and protected inverse, exercise journal and curation, inspect prompts, workspace, search and MCP results, shared-store writes, notifications and runs.
  - **SATISFIES**: S05, SC02
- **TI06** Restart resolves the exact approval and current projection independently.
  - **Verify**: `packages/dartclaw_runtime/test/integration/memory_review_approval_test.dart#recovers a committed approval without applying it again` – inject failure at `MemoryCorpusTransition.commitMarkerReplaced` before projection and review status writes. Reopen through runtime composition, test S06 and the lookalike revision without a matching receipt. Count canonical writes and inspect the latest indexed values. Repeat at `beforeCommitMarker` to verify rollback followed by ordinary decision checks.
  - **SATISFIES**: S06
- **TI07** Guide and architecture reflect the decision lifecycle.
  - **Verify**: `inspect: dev/architecture/data-model.md:280` – compare the Memory corpus section, its commit figure and `docs/guide/workspace.md` against the implemented review, save and projection boundaries.
  - **SATISFIES**: SC03
