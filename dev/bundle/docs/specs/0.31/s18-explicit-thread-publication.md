# Explicit thread publication

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S18

## Feature Overview and Goal

**Intent**: A team can make a confirmed decision available to another authorized conversation without sharing the discussion that produced it.

**Expected Outcomes**

- [OC01] The source conversation can preview exactly what would be published and who could read it.
- [OC02] Only a separate, current confirmation by the authorized sender in the source conversation can publish the preview once.
- [OC03] Another conversation can cite the published decision before acting and recognize when the evidence is insufficient.

## Required Context

- `docs/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – publication, current and historical decisions, and the dependent action.
- `docs/specs/0.31/prd.md#dreaming` – entry, source audience and separation from scheduled review.
- `docs/specs/0.31/prd.md#d3-review-before-remembering` – exact approval and freshness.
- `docs/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – source scope and existing write authority.
- `dev/adrs/071-channel-development-access.md` and `dev/adrs/072-research-source-revalidation.md` – independent development, write, read and delivery checks.
- `docs/mockups/dreaming/inventory.md#pages-and-primary-journeys` – **Explicitly publish**. Use `conversation.html` beside it for the preview, refusal and receipt states. The mockup validation covers the design only.

## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A deliberate confirmation publishes only the preview**
  - **Given** Blair requests a Session summary in the original Öresund thread. It includes a launch decision, Wednesday dependency, venue question and exact private message references.
  - **When** Blair selects Review publication, opens the supporting original and returns to the preview. Exercise Cancel and then a separate explicit confirmation on a fresh preview.
  - **Then** the preview names Blair, the graph destination, `eng`, who can read it and the exact fact, effective time and any published attribution. Preview, source navigation and Cancel create zero writes. Confirmation writes the displayed fact once. An explicitly previewed question may cross audiences. Private references, other notes and the transcript stay behind. The originating conversation receives the receipt.
- **S02 [OC02] [runtime] A copy of the action cannot stand in for the original sender**
  - **Given** a restricted admin list, the loaded channel Reader and a preview prepared for Blair in thread A. Test with another person of the same display name, another authorized admin, a sibling thread, and a forwarded control.
  - **When** each attempts the action, and a model, delegate, ordinary “yes”, scheduler and named MCP client each try to confirm or publish the handoff. Also exercise a missing verified route or a channel without an authenticated same-conversation action. Repeat when the route matches but its readership exceeds the source audience.
  - **Then** every attempt causes zero writes and exposes no protected preview or original. A surface that cannot verify the action offers a read-only handoff and explains why. No failed delivery redirects to the parent, another binding or an owner session. An authorized sender can still act from the issuing conversation and preview.
- **S03 [OC01,OC02] [runtime] An old preview expires even if the cited messages have not changed**
  - **Given** an open `eng` preview, change the wording, request `public`, change the destination, update its base, and append an eligible cancellation without touching the old citations or destination revision, in separate cases.
  - **When** Blair tries the previous confirmation before any further scheduled review. Separately exercise source replacement, reset, deletion, a narrowed Reader or removed write permission, and a new completion racing the write.
  - **Then** the old action cannot publish. Explain the changed state only while authorized and require explicit preparation and a new confirmation. Confirming a valid revised preview writes only the displayed revision. A cancellation without a supported replacement leaves no publish action. A sibling completion, internal job and the confirmation itself do not move the source position. Confirmation runs zero model calls.
- **S04 [OC02] [runtime] Publication retains the destination’s existing write rules**
  - **Given** an admitted, domain-filtered channel and an admin sender. Also exercise a regular sender on a development-enabled row.
  - **When** the admin attempts a wiki publication and direct `wiki_write`, and the regular sender requests the graph write.
  - **Then** those writes are refused. The filtered wiki state explains the restriction and can return a qualified sender to a separate graph preview. Neither a development grant nor a task binding supplies write authority. A graph contradiction takes the existing refused outcome without a write or disclosed hidden fact. Preview, cancellation and confirmation cannot invalidate a prior fact.
- **S05 [OC02] [runtime] A saved fact survives an interrupted confirmation**
  - **Given** one valid confirmation, deliver it concurrently and interrupt after the canonical commit but before the receipt reaches chat. Separately interrupt before commit.
  - **When** the server reopens and the same authenticated action is delivered again, including after a later eligible exchange or different authorized edit.
  - **Then** an authorized repeat resolves the exact saved fact once before checking freshness for a new write. A matching revision or unrelated edit cannot establish success. While commit is unresolved, report that rather than write again. A proven rollback leaves zero effects and any new attempt must pass current checks. A revoked reader receives no protected receipt or fallback post.
- **S06 [OC03] [runtime] Published evidence reaches the intended reader before a dependent action**
  - **Given** handoff, private and recovery markers and Slack history feed off. Publish Monday through an authorized confirmation. Then admit the Thursday correction in the source conversation. The authorized fact owner invalidates Monday via `kg_invalidate` before the team prepares and confirms a fresh Thursday preview with the Wednesday dependency against the changed base. Retain Monday as historical evidence.
  - **When** Pat explicitly asks for the decision before preparing work in a fresh thread. Exercise the same question before publication, after each published decision and as a named MCP client with matching and disallowed domains. Repeat with the feed enabled and a later Slack suggestion beside a stale wiki statement.
  - **Then** permitted research cites the current fact and Wednesday dependency after correction, and as-of query and timeline retain Monday with its validity. Pat uses the bound task and current project as context subject to their own grants. The resulting answer names a responsible team only when authorized evidence identifies it. Hidden evidence yields no text, identity or link. Unavailable, unconfirmed or unresolved disputed evidence surfaces a gap before action. The dated Slack and wiki evidence remains distinct from the confirmed fact. An unrelated turn makes no research call.

## Structural Criteria

- **SC01 [runtime]** Bind the authenticated human sender, origin and source lifetime, original IDs and versions, last reviewed eligible completion, exact canonical fields, destination, domains and authenticated base to the same decision. Resolve the preview on the host. For a new write, recheck source and grant facts at commit.
- **SC02 [runtime]** The exact decision has durable evidence with the canonical graph change. Public fact fields and responses omit approval secrets and private source handles. A failed or duplicate delivery does not change the stored outcome.
- **SC03** Public guidance and the channel architecture document the two actions, what crosses the audience boundary, and how to correct published knowledge through existing controls.

## Scope & Boundaries

### Work Areas

- S14 handoff actions, authenticated Slack and Google Chat interactions, thread-bound review preview and receipt.
- Contextual knowledge write checks, existing temporal graph authority and source-bound approval evidence.
- The fresh-thread behavior and named-client proof, using S12–S13 research.

### What We're NOT Doing

- S15 and S16 own scheduled preparation and personal-memory decisions. They confer no action on a publication preview. S17 reversal touches only the private corpus.
- This story exercises the graph as the A9 publication destination. The scoped wiki refusal and existing wiki write behavior remain in force. Separate knowledge corrections use existing authorized controls.

## Architecture Decision

**Approach**: Extend S14’s source-bound review and the verified channel action seams. Reuse the contextual knowledge gate and the temporal graph write authority, recording the approval with the fact transaction.

## Constraints & Gotchas

- Slack and Google Chat run approvals show the authenticated interaction paths. Their current request shape carries a post ID but omits the verified thread. Derive and check channel, destination, thread, post and sender from the authenticated event and its platform binding. Treat action parameters as lookups only.
- `KgAddTool.callWithContext` checks contextual authority and contradictions before `addFact`. Preserve these checks and their audit behavior in the shared application path. A separate post-write receipt would leave the restart window open.
- Reuse the conversation mutation boundary from S16. Hold it across the relevant graph commit check and use the graph transaction for the destination base comparison and exact outcome.
- Use S13’s link handling before a preview can authorize generated or edited text. Keep private source handles in the review. The graph’s required source field may carry only safe, previewed attribution.

## Implementation Plan

### Implementation Tasks

- **TI01** The source conversation presents the exact preview and separate Confirm and Cancel actions.
  - **Verify**: `packages/dartclaw_runtime/test/integration/thread_publication_test.dart#publishes the reviewed fields from their issuing thread` – exercise Slack and Google Chat payloads through verified channel ingress and recording delivery. Compare preview fields to the committed row and inspect supporting-source navigation, cancellation and excluded content. Try adding a private source link to the public text and verify no preview can authorize that link.
  - **SATISFIES**: S01
- **TI02** Authenticated actions carry the original route and preserve destination write checks.
  - **Verify**: `packages/dartclaw_runtime/test/integration/thread_publication_test.dart#refuses foreign or unauthorized handoff writes` – run the actor, route, schedule, MCP and destination cases in S02 and S04. Assert response scope, canonical stores, guard outcomes and attempted deliveries.
  - **SATISFIES**: S02, S04
- **TI03** A new write checks the exact preview and both current scopes.
  - **Verify**: `packages/dartclaw_runtime/test/integration/thread_publication_test.dart#invalidates stale previews at canonical admission` – pause the write at admission, complete a correction, and resume. Exercise changed fields, grants, source lifetime, competing edit and neutral events. Assert zero invalid writes and confirmation-time model calls.
  - **SATISFIES**: S03, SC01
- **TI04** The graph transaction establishes the repeatable receipt.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – extend the listed `knowledge_read_matrix_postgres_live_test.dart` coverage with duplicate delivery and failure injection on both sides of the actual commit in S05. Reopen persisted state, compare authorization and exact outcome, and count committed facts and replies.
  - **SATISFIES**: S05, SC02
- **TI05** Published facts drive the explicit question and dependent action.
  - **Verify**: `packages/dartclaw_runtime/test/integration/thread_publication_test.dart#uses visible published evidence before dependent work` – drive S06 through composed channel, graph, research and named MCP boundaries. Record provider frames, citations, temporal values and action order. Check explicit invalidation and preparation against the changed base. Exercise a separately authorized development row for work, plus a filtered reader who can research but cannot launch it. Inspect the work state independently of the graph.
  - **SATISFIES**: S06
- **TI06** Operator guidance and the channel run diagram reflect the exercised flow.
  - **Verify**: `inspect: docs/guide/context-engine.md:135` – compare the channel write rules, approval lifetime, published content and correction guidance with S01–S06 and the channel architecture.
  - **SATISFIES**: SC03
