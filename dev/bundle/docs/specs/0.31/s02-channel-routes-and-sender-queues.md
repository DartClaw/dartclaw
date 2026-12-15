# Channel routes and sender queues

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S02

## Feature Overview and Goal

**Intent**: Participants can keep using the same conversation across channel transports and a pause, with the right speaker, attachments and reply destination.

**Expected Outcomes**

- [OC01] Each inbound route opens the intended conversation and carries replies, typing and edits to its originating destination.
- [OC02] Debounce and pause preserve each participant’s input order and authority.
- [OC03] A populated installation preserves its old transcripts and valid bindings without guessing where old messages belong.

## Required Context

- `docs/specs/0.31/prd.md#a1-route-and-reply-in-the-same-conversation` – direct channel paths and bindings.
- `docs/specs/0.31/prd.md#a2-preserve-speakers-and-their-authority` – sender attribution and queue behavior.
- `docs/specs/0.31/prd.md#executive-summary` – migration contract.
- `dev/state/DECISIONS.md#still-current` – a bound reply keeps the channel conversation and delivery retries cannot redispatch the turn.
- `dev/adrs/071-channel-development-access.md#decision` – the admitted row stays distinct from a sender, binding or tool grant.
- `dev/adrs/072-research-source-revalidation.md#decision` – direct reply delivery rechecks current authority.

## Acceptance Scenarios

- **S01 [OC01] [runtime] A native thread keeps the same conversation across Google transports**
  - **Given** a bound Google Chat agent serves two native threads in one space, with a different attached file in each thread.
  - **When** people interleave webhook and Workspace Events messages, replying in each thread through the other ingest path.
  - **Then** each thread retains one distinct history and only its own files reach its provider input. Typing posts, progress and final edits use the same thread and originating message. If an edit fails, any replacement still targets that thread. An absent or mismatched required thread yields a reason without writing a conversation, invoking a provider, creating a placeholder or posting to the space.
- **S02 [OC01] [runtime] Native roots and configured scopes keep their meaning**
  - **Given** two Slack roots and their replies in a group and in a Slack DM, plus an unthreaded Google Chat DM and group, Signal and WhatsApp.
  - **When** those messages arrive under shared, per-member and the applicable existing DM scope choices.
  - **Then** replies and inputs resolve to the equivalent root inside each Slack destination, per-member histories stay separate inside a group thread, and unthreaded routes still work. Per-member replies remain visible to the same channel audience.
- **S03 [OC01,OC03] [runtime] A binding contributes the current task ID to the active request**
  - **Given** a populated 0.30 space has an ambiguous space transcript and a stored native Thread Binding, and the task transcript contains a private marker.
  - **When** the operator opens the old transcript and messages arrive in two new thread conversations, before and after the bound target changes.
  - **Then** the old transcript remains available to the owner, absent from both thread inputs. The bound thread receives the current task ID once on its active request with its own Reader, agent, history and reply route. Neither input contains the task transcript. A sibling and an unbound reply have no task ID. A mismatched destination cannot use the binding.
- **S04 [OC02] [runtime] Waiting does not combine different speakers’ authority**
  - **Given** an admin and a regular sender both display as Alex and send interleaved requests with distinct attachments, including one contiguous pair and one later message after a name change.
  - **When** requests arrive during debounce or while paused and then drain under FIFO and fair selection, with both senders taking turns sending last.
  - **Then** FIFO preserves admission order, fair selection rotates among ready senders without reordering a sender’s requests, and only contiguous compatible input from one sender and route can coalesce. Each admitted source keeps its own ID, trusted sender, available display name and attachments. A regular sender’s attempted admin action is denied in both orders. Current total and per-sender capacity limits still reject excess input.
- **S05 [OC01] [runtime] A direct reply cannot move when its route loses authority**
  - **Given** a turn waits to reply and its admitting row or valid thread destination becomes unavailable before the first send.
  - **When** the completed reply is ready to stream, edit a placeholder or post.
  - **Then** delivery is refused with a recorded reason. Neither the parent space nor a different binding receives any result bytes and delivery never starts another turn.

## Structural Criteria

- **SC01** Channel guides describe scope and legacy transcript handling. Architecture and figures show both Google ingress paths and sender-preserving queue drain.

## Scope & Boundaries

### Work Areas

- Channel route normalization, direct channel feedback and outbound retries.
- Pause drain, debounce, sender limit and turn provenance.
- Existing transcript and Thread Binding upgrade behavior, user guides and channel diagrams.

### What We're NOT Doing

- S04 handles session resets, S05 owns development environment admission and S06 owns work controls and delayed work delivery. S09 owns provider continuity under sender changes.
- Workspace Events edits to inbound messages remain log-only. This story owns edits to DartClaw’s reply and typing posts.

## Architecture Decision

**Approach**: Extend S01’s route through the existing adapters, queue, pause drain and send paths, preserving original attribution up to admission.

## Constraints & Gotchas

- Slack transports take raw `thread_ts`. `SlackThreadedNotifications.extractThread` qualifies it with the conversation for Thread Binding. Keep the existing persisted keys and encode the respective forms from the same route.
- Successful reply chunks are only one send path. Check busy and queue-full notices, budget or dispatch errors, pause acknowledgments, the feedback observer and quote or card fallbacks. For Slack commands preserve `sourceMessageId` for ephemeral reply routing.

## Implementation Plan

### Implementation Tasks

- **TI01** Both Google ingest paths and feedback use the admitted route.
  - Extend `GoogleChatWebhookHandler.handle`, `GoogleChatSpaceEventsWiring.processMessage` and the S01 ingress and reply seams. Exercise the real transport encoders with recording endpoints, including exact placeholder IDs in edit requests.
  - **Verify**: `packages/dartclaw_runtime/test/integration/google_chat_thread_conversation_integration_test.dart#keeps interleaved Google transports and feedback in their threads` – compare both sessions, captured provider inputs and HTTP requests for valid, invalid and failed-edit branches.
  - **SATISFIES**: S01
- **TI02** Slack roots and supported unthreaded routes retain their scopes.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/channel_wiring_slack_test.dart#preserves native roots and configured session scopes` – feed original channel events and compare keys and reply requests for group and DM roots and replies. Exercise Google Chat, Signal and WhatsApp unthreaded cases through their adapters in the scope matrix.
  - **SATISFIES**: S02
- **TI03** Legacy space history stays inspectable and thread bindings still resolve independently.
  - Use the 0.30 key and binding formats in a restart fixture. Follow `channel_wiring.dart#dispatchChannelTurn` and `channel_turn_attachments.dart#channelTurnEntries` to the actual provider input.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/channel_wiring_test.dart#keeps old space history and resolves only the current native thread binding` – compare the old transcript, active request, Reader, destination and empty sibling or stale binding lookup.
  - **SATISFIES**: S03
- **TI04** Paused and debounced input reaches admission in compatible sender batches.
  - Follow `PauseController.drain` through both resume callers and `MessageQueue.enqueue`. Prove the admin decision at an existing write gate with a restricted admin list.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/channel_wiring_test.dart#preserves original speakers and grants across debounce and resume` – assert persisted source attribution, attachment order, dispatched turns, authorized effects and refusal under both selection strategies and queue limits.
  - **SATISFIES**: S04
- **TI05** Direct delivery rechecks the route before sending content.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/channel_wiring_test.dart#withholds direct delivery after the route is revoked` – hold provider output, change loaded authority before releasing it and compare stream, edit, post and dispatch counts.
  - **SATISFIES**: S05
- **TI06** Channel documentation matches the proved route, upgrade and queue behavior.
  - **Verify**: `inspect: dev/architecture/channel-messaging-architecture.md:249` – inspect the queue, ingest and scoping sections and linked figures alongside Google Chat, Slack and configuration guides.
  - **SATISFIES**: SC01
