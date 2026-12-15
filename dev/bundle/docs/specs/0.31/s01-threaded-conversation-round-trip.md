# Threaded conversation round trip

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S01

## Feature Overview and Goal

**Intent**: A team member can return to a Google Chat thread after a restart and continue the conversation with the right speaker, history and reply destination.

**Expected Outcomes**

- [OC01] Two threads in one space keep their histories and replies separate.
- [OC02] A cold follow-up uses the successful exchange from its own thread and carries the current request once.
- [OC03] When a thread is required and unavailable, the request is refused without reaching the space conversation.

## Required Context

- `docs/specs/0.31/prd.md#executive-summary` – preserve originals on upgrade.
- `docs/specs/0.31/prd.md#findings-on-5fae73cf8` – four baseline probes.
- `docs/specs/0.31/prd.md#a1-route-and-reply-in-the-same-conversation` – webhook slice.
- `docs/specs/0.31/prd.md#a2-preserve-speakers-and-their-authority` – trusted sender identity.
- `docs/specs/0.31/prd.md#a3-send-the-actual-request-exactly-once` – successful pairs and cold input.
- `docs/specs/0.31/prd.md#a6-reset-one-conversation-safely` – bound-reset baseline only.
- `docs/specs/0.31/prd.md#planning-and-acceptance-order` – baseline first and live confirmation.
- `dev/adrs/016-multi-provider-harness-architecture.md` – DartClaw owns persistence and keeps the configured execution lane.
- `docs/research/team-context-2026-12/research.md#local-checks-and-acceptance` – evidence and acceptance scope.

## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A two-thread exchange survives a restart**
  - **Given** one allowlisted Google Chat space has threads T1 and T2 on the same agent, with two people both displayed as Alex and distinct channel sender IDs.
  - **When** Alex 1 asks about Thursday in T1, Alex 2 asks about Friday in T2, the service persists both successful answers, restarts on the same state and Alex 2 follows up in T1 on a fresh Claude process.
  - **Then** persisted conversations have distinct session IDs and stable source and speaker IDs. The fresh provider request contains T1’s paired request and final answer once, with its original speaker, followed by Alex 2’s current request once. No T2 marker appears in that request or T1’s stored history. The recording chat transport observes three distinct replies to the originating space and exact threads.
- **S02 [OC02] [runtime] An unsuccessful exchange stays out of cold input**
  - **Given** two inbound messages were admitted to one thread and retained with their outcomes, one successful and one blocked after the provider supplied a response.
  - **When** a new process handles the next request.
  - **Then** the successful pair and the current request are supplied once each. The blocked text and blocked turn’s request are absent from history input. The original request and recorded blocked outcome remain available for authorized inspection.
- **S03 [OC03] [runtime] An unresolvable threaded webhook cannot broaden the route**
  - **Given** an authenticated message reaches the threaded webhook path with a required thread missing or invalid for the destination.
  - **When** the message is admitted.
  - **Then** it is refused with a reason before any conversation write or provider dispatch. No reply is redirected to an unthreaded conversation.

## Structural Criteria

- **SC01 [runtime]** The session key, admitted turn provenance and outbound request use the same normalized thread, and the reply to an existing thread cannot fall back to a newly created thread.
- **SC02 [runtime]** Durable success links the admitted input and final original by identity within the session. A sender label or the position of a message in storage cannot establish the pair. Sender labels remain data in model input.
- **SC03** Google Chat’s guide and ingress diagram describe the webhook route that the composed test exercises.

## Scope & Boundaries

### Work Areas

- Google webhook ingress, shared session-key derivation, normal queue dispatch and Google text reply.
- Runtime channel admission, successful outcome recording, original message storage and Claude’s short cold input.
- Google Chat guide, channel architecture and ingress figure.

### What We're NOT Doing

- Workspace Events, full queue/pause behavior, attachments and typing placeholders belong to S02. Use the existing disabled typing mode in this story’s fixture.
- Queued web and fork eligibility belong to S03, bound reset to S04 and explicit provider resume to S09. Their initial probes establish a baseline.
- Long-history recovery, compaction summaries and prior-source lookup belong to S08–S11.

## Architecture Decision

**Approach**: Extend the existing ingress, session, message and replay authorities to carry a threaded turn through the normal queue and encode one admitted successful pair for short cold recovery.

## Constraints & Gotchas

- The webhook already reads the native thread name. Reuse it as the shared thread identity. `message_queue.dart` separately reads the thread for dispatch provenance and for response metadata. Verify both. Preserve legacy space history in place without loading it into the new thread IDs.
- `google_chat_channel.dart#GoogleChatChannel.sendMessage` can send by space alone. Capture the REST body through a recording transport including a rejected target thread to prove the request cannot fall back outside that thread.
- `turn_runner_execution_loop.dart` writes assistant text before returning the completed outcome. Use the authoritative completion and exact original IDs to pair it. The existing formatter receives eligible history and the current request distinctly. Successful cold recovery uses no provider resume ID.

## Implementation Plan

### Implementation Tasks

- **TI01** Real webhook ingress and ordinary reply agree on one thread.
  - Exercise `google_chat_webhook.dart#GoogleChatWebhookHandler.handle`, `channel_manager.dart#ChannelManager.deriveSessionKey` and `google_chat_channel.dart#GoogleChatChannel.sendMessage`. Replace assertions that encode space-wide keys for admitted threaded inputs with thread-specific expectations, preserving their original binding checks.
  - **Verify**: `packages/dartclaw_runtime/test/integration/google_chat_thread_conversation_integration_test.dart#refuses missing or invalid threads without redirecting replies` – authenticated webhook input reaches the real ingress. Invalid input creates zero records and provider sends. For a subsequently refused delivery to a valid inbound thread, every outgoing attempt retains its admitted thread and never creates another. Also assert webhook-derived key, provenance and successful send payload agree for both T1 and T2 in TI03.
  - **SATISFIES**: S03, SC01
- **TI02** Stored channel exchanges expose trusted sender and exact successful pairing to cold input.
  - Extend `channel_wiring.dart#dispatchChannelTurn` and the existing completion writer. Test the rejection through a recorded provider response and normal output outcome handling.
  - **Verify**: `packages/dartclaw_runtime/test/integration/google_chat_thread_conversation_integration_test.dart#excludes a retained blocked exchange from cold input` – the production read verifies the exact original IDs, admitted sender and typed successful pair. Authorized inspection shows the blocked attempt and its outcome. The provider frame verifies the exclusion and active request.
  - **SATISFIES**: S02, SC02
- **TI03** The round trip is covered by a deterministic composed test in the ordinary test run.
  - Use the real webhook handler, configured channel wiring, queue, stores, runner and Claude adapter. Double Google’s authenticated ingress and HTTP endpoint and Claude’s subprocess protocol. Reopen fresh runtime components on the same persisted state and record requests below the adapters. Keep ingress credentials and provider prompts synthetic.
  - **Verify**: `packages/dartclaw_runtime/test/integration/google_chat_thread_conversation_integration_test.dart#replays only the admitted thread after a restart` – compare the exact session, sender and original message associations, provider input and all three recorded reply destinations. Assert the sibling markers are absent and the privileged instructions contain no user-supplied label or message text.
  - **SATISFIES**: S01, SC01, SC02
- **TI04** The affected public guide and figure match the webhook slice.
  - **Verify**: `inspect: dev/architecture/channel-messaging-architecture.md:338` – inspect the ingress section and linked figure alongside `docs/guide/google-chat.md` to confirm that the documented native thread controls both the session and reply and a missing required identity is refused.
  - **SATISFIES**: SC03

## Final Validation Checklist

- Before implementation, use `v0.30.0` (`5fae73cf8`) or the matching unchanged paths to rerun the PRD’s four probes. Record the observed session-key count for two Google threads, the second queued web harness request after A produces a nonempty answer, the bound replacement’s workspace check and the Claude spawn arguments plus follow-up frame. Record each result for its owning story. The three follow-on probes are diagnostic evidence.
- After the skeleton passes, qualify the same two-thread webhook flow with controlled Google Chat and Claude credentials under Development Process Path B. Record thread placement and the fresh Claude process’s short cold continuation separately from fixture results. Identify unavailable checks. Story S19 qualifies native resume and compaction once those paths exist.
