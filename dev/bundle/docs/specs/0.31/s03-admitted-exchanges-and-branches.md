# Admitted exchanges and branches

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S03

## Feature Overview and Goal

**Intent**: A person can queue, retry or branch a conversation and trust the next provider turn to receive the intended request, with the right speakers and completed exchanges.

**Expected Outcomes**

- [OC01] The admitted input and its files reach the provider once, and only eligible prior exchanges accompany it.
- [OC02] The original speaker and typed outcome survive storage and restart, including cases with late completion or incomplete legacy records.
- [OC03] Retry stays in its conversation, and edit and fork recover independently of later work in the parent.

## Required Context

- `docs/specs/0.31/prd.md#a2-preserve-speakers-and-their-authority` – speaker attribution and trusted provenance.
- `docs/specs/0.31/prd.md#a3-send-the-actual-request-exactly-once` – active input, typed outcomes and branch boundaries.
- `docs/specs/0.31/prd.md#executive-summary` – the 0.30 migration contract.
- `docs/specs/0.31/prd.md#what-survives-compaction` – separate original records from derived provider context.
- `dev/adrs/016-multi-provider-harness-architecture.md` – DartClaw persists the conversation independently of provider continuity.

## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A queued request keeps its active text and files**
  - **Given** a web conversation starts A and stores B and B's attachment while A is still producing its answer. The operator edits B before release and removes another queued item.
  - **When** A settles with a nonempty answer, B completes, then the service restarts and the operator sends C on a fresh process.
  - **Then** A's request and observations retain A's input and exclude future input and queued files. B's provider input contains the A pair and exactly one edited B request with B's active file. C receives A and B paired with their respective answers, then C once. The removed item and the old B revision never enter those requests. After a failed turn, a held item stays out until explicitly released.
- **S02 [OC02] [runtime] The stored outcome decides eligibility**
  - **Given** a successful answer literally reads `[Turn failed]`, and other attempts are blocked at input or output, fail, are interrupted or cancelled after a nonempty delta, or are recovered with uncertain dispatch.
  - **When** cold input is built after restart.
  - **Then** only the typed success appears as a prior exchange, with its exact text. Unsuccessful and uncertain attempts remain available for authorized inspection, and recovery issues no provider request on their behalf. An older transcript with missing or ambiguous links stays inspectable, and its unproven pairs are omitted with an explanation.
- **S03 [OC01,OC02] [runtime] A recorded sender survives names changing**
  - **Given** two channel participants named Alex use the same conversation and one later changes their display name. An older provably completed exchange lacks a sender identifier.
  - **When** each participant speaks and a later request rebuilds the history.
  - **Then** the current and prior turns retain distinct channel-scoped IDs and the display names recorded when they spoke. The old speaker is unknown. A display name that reads like an instruction stays in conversational data and cannot confer sender authority.
- **S04 [OC03] [runtime] Retrying an attempt preserves its lineage**
  - **Given** an authorized web operator sees a failed or cancelled attempt with an attachment and an admitted context.
  - **When** they retry it and replay the same mutation after restart.
  - **Then** the original attempt keeps its outcome, the retry uses the original input in the same conversation, and repeating the mutation resolves the same retry without a duplicate send. A later cold request includes the retry only if it completed successfully.
- **S05 [OC03] [runtime] Fork and edit use the selected exchange boundary**
  - **Given** B was queued before answer A was stored, B later completed, and later parent work is pending.
  - **When** the operator forks through answer A, edits B into a separate conversation, and sends a follow-up to each after restart.
  - **Then** both destinations preserve the outcome and originals of the A pair. The fork contains no B, and the edit admits only the revised B input after that pair. Each branch has its own new provider context and no later parent answer, queue item, summary or native handle. The parent still recovers its unchanged A and B exchanges.

## Structural Criteria

- **SC01 [runtime]** One production selection joins the ordered admitted originals and one final answer to the recorded attempt outcome. It supplies both replay and downstream evidence, independently of message order. In each conversation lifetime an eligible completion receives a stable persisted position once. A late completion remains discoverable after a prior read and restart. Pending work, unrelated conversations, internal actions and duplicate settlement cannot move that position.
- **SC02** The public guide and session lifecycle figure explain retained originals, replay eligibility, retry in place, branch independence and recovery from ambiguous legacy records.

## Scope & Boundaries

### Work Areas

- Session and message storage, submission/outcome persistence and branch copy, web and channel admissions, harness history input and observation source identity.
- Web UI and API guide, session state architecture and the submission lifecycle figure.

### What We're NOT Doing

- Route and queue policy belong to story S02. Story S04 owns reset and replacement. Story S07 owns reader narrowing and observation audience rules.
- Story S09 owns provider path selection, unsafe native continuity rejection and provider switches. Story S11 owns long-history recovery. This story supplies eligibility for both.

## Architecture Decision

**Approach**: Extend the skeleton's original-message and completion seam through the existing conversation state. Build provider input from that selection and the exact admitted input.

## Constraints & Gotchas

- `ConversationState.includesMessage` is a display filter. It can include failed, cancelled and uncertain attempts, so it cannot establish replay eligibility or determine a branch cutoff.
- `buildReplaySafeHistory` is called by Claude, Codex's protocol adapter and ACP. Migrate its conversational inputs together so formatting cannot infer success from message adjacency or marker text.
- Use one upgrade path for old records. Prove a pair from recorded facts or omit it without mutating either original. Retain the process-retention behavior of temporary conversations.

## Implementation Plan

### Implementation Tasks

- **TI01** Each dispatch and observation receives the exact admitted input.
  - Cover `ConversationService._dispatch`, the direct-submit path in `session_message_routes.dart` and the channel path through `dispatchChannelTurn`. In `turn_runner_memory.dart`, resolve the original by admitted identity. The two-row transcript tail can contain the next queued prompt.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/context_history_integration_test.dart#sends only the admitted queued request and files after settlement` – drive S01 with real submission, attachment mutation, outcome and release routes. Inspect recorded harness input and the daily-log observation for A with capture enabled. Exercise the direct web submit alternative with a recording harness.
  - **SATISFIES**: S01
- **TI02** One repeatable selection exposes successful pairs and completion positions.
  - Use the existing terminal path in `turn_runner_execution_loop.dart`, `_observeOutcome` and the skeleton's channel completion. Bind a stored final original before exposing eligibility and before releasing queued work.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/admitted_exchanges_integration_test.dart#selects exact successful pairs and persists completion positions` – exercise S02 and SC01 with production attempts and a populated 0.30 fixture. Interrupt at answer persistence and recovery, force late settlement after a read, reopen the stores, then compare the selected original IDs, reason for omission, position and provider call count. Repeat with two contiguous inputs coalesced by the real queue. After restart assert both original IDs and their file associations in order, one answer in cold replay and one completion position. Assert unchanged position after a queued admission, a sibling completion, an internal job and repeat settlement.
  - **SATISFIES**: S02, SC01
- **TI03** Trusted sender attribution survives cold formatting.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/admitted_exchanges_integration_test.dart#preserves trusted channel speakers through cold replay` – inspect original metadata and recorded provider input for S03. Exercise every changed adapter and assert the name and body are absent from privileged instructions.
  - **SATISFIES**: S03
- **TI04** Recovery actions preserve the correct conversation and prefix.
  - Extend `ConversationService.retry`, `branchFromMessage` and `_continueBranch`. Reuse branch mutation identities.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/history_recovery_contract_test.dart#reopens retry edit and fork at their admitted exchange boundaries` – exercise S04 and S05 through the mutation routes, including interrupted copy and another replay of the same request. Compare attempts, original identities and provider requests across restart.
  - **SATISFIES**: S04, S05
- **TI05** Guidance describes which retained records can reenter a conversation.
  - **Verify**: `inspect: dev/architecture/session-state-architecture.md:166` – compare the lifecycle figure and `docs/guide/web-ui-and-api.md` with the tested paths, including recovery guidance for omitted legacy exchanges.
  - **SATISFIES**: SC02
