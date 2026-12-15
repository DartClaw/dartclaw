# Bound rollover and web reset

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S04

## Feature Overview and Goal

**Intent**: A reset gives the selected conversation a clean start while preserving its configured execution and the work of other conversations.

**Expected Outcomes**

- [OC01] First use, group pre-creation and rollover select the same configured execution for a bound channel.
- [OC02] Explicit and timed resets affect only the intended eligible conversation.
- [OC03] Clearing an unkeyed web chat preserves its configuration and retires its old content and work.

## Required Context

- `docs/specs/0.31/prd.md#a1-route-and-reply-in-the-same-conversation` – thread targeting.
- `docs/specs/0.31/prd.md#a6-reset-one-conversation-safely` – reset, residue and rollover behavior.
- `docs/specs/0.31/prd.md#a8-preserve-searchable-originals-and-enforce-deletion` – lifecycle boundary with search and maintenance.
- `dev/adrs/071-channel-development-access.md#decision` – a missing or revoked binding grants no fallback.

## Acceptance Scenarios

- **S01 [OC01] [runtime] Bound pre-creation and first use agree**
  - **Given** a named agent with a managed workspace, pinned provider and distinct execution policy is bound to an allowlisted channel group.
  - **When** startup or a supported config change pre-creates that group conversation, and the first allowed message arrives.
  - **Then** the admitted turn uses the configured agent, workspace, provider and policy in the corresponding session. A route that depends on a sender or native thread is created when that identity becomes available. A space placeholder supplies no history or authority to it.
- **S02 [OC01,OC02] [runtime] Reset restarts one bound thread**
  - **Given** Google Chat threads A and B have completed exchanges in the same bound space, and an existing task binding supplies context to A.
  - **When** the operator resets A by HTTP, or A's admitted sender uses Google Chat `/reset` with A's native thread, and then both threads receive another message.
  - **Then** A's former session archives once with its originals and A's next request continues under the same current binding with fresh provider input. Its task binding and reply destination survive. B retains its session, originals and usable history. On restart alone both live mappings survive. A repeated mutation targeting the old archived session cannot clear the originals.
- **S03 [OC01,OC02] [runtime] Reset refuses an unsafe or unresolved target**
  - **Given** a threaded space has two known threads and Google Chat supplies no resolvable thread for a command, or the targeted conversation is busy, or its recorded binding has changed or disappeared.
  - **When** an applicable reset is attempted. For the busy case, include a timer expiry.
  - **Then** the request reports a reason or the timer records a skip. The existing session and originals survive, no replacement starts under an inferred binding, and no archived or sibling history is adopted. An unthreaded DM with a valid target can still use the command.
- **S04 [OC01,OC02] [runtime] Default and configured rollover retain their different meanings**
  - **Given** a shared team thread, an eligible solo session and an unkeyed web chat have history.
  - **When** the actual daily timer crosses local 04:00 with the setting omitted, with explicit `4` and with `-1`, including reload transitions between these forms, and an enabled idle timer expires on a bound conversation.
  - **Then** omission keeps the shared thread and rolls the eligible solo session. Explicit `4` rolls both eligible keyed sessions. `-1` suppresses daily rollover while explicit reset and configured idle rollover stay usable. The idle replacement keeps the resolved binding. Maintenance mode cannot change daily eligibility. Unkeyed web chats stay outside automatic rollover.
- **S05 [OC03] [runtime] A cleared web chat cannot revive old content**
  - **Given** an unkeyed chat has a configured workspace and provider, stored messages and attachments, a failed submission with attempts and tool records, held input and a delayed outcome callback.
  - **When** an authorized HTTP or confirmed command clear succeeds, the callback finishes, and the server restarts on the same storage.
  - **Then** the same chat accepts a fresh request with its intended configuration and no archive or replay of the cleared lifetime. Old submission claims, queue entries, attempt and tool records, attachment files and manifests are absent. An old retry, release or callback cannot read or restore them. A sibling remains usable. A stale command confirmation cannot clear a newer conversation state.

## Structural Criteria

- **SC01 [runtime]** All resets use one session mutation path. Target existence, type, current route and applicable revision, binding and busy checks guard mutation. Continuity invalidation and retirement fence new admission and late outcomes on the affected lifetime.
- **SC02** The operator guide, config description and session reset figure show the same default, explicit and disabled behavior as the runtime.

## Scope & Boundaries

### Work Areas

- Channel session creation and pre-creation, session reset orchestration, HTTP and command targets.
- Session configuration and live timer reload, durable conversation state and attachments.
- Public configuration, web and Google Chat guides plus session reset architecture and figure.

### What We're NOT Doing

- Maintenance, search projections and full deletion proof belong to S08. S09 owns provider resume compatibility. Later derived-data owners consume the lifetime invalidation here.
- S05 owns the development admission policy. S06 owns work-item actions and delayed work delivery. Reset retains conversation and task-binding separation.

## Architecture Decision

**Approach**: Extend SessionResetService and the existing conversation mutation and channel binding authorities. Reuse the reset boundary for first-party commands and the daily and idle timers.

## Constraints & Gotchas

- `slash_command_handler.dart#SlashCommandHandler` currently archives directly and synthesizes a space-only key. Pass trusted thread targeting through the supported Google command event shapes. Use S02's route without rebuilding it from display fields.
- `config_parser.dart#_parseSessions` currently default-fills the hour. Carry operator intent through typed equality and config deltas so a reload from omitted to explicit `4` takes effect.

## Implementation Plan

### Implementation Tasks

- **TI01** First use, pre-creation and reset share a validated bound session selection.
  - Use `channel_agent_binding.dart#getOrCreateChannelSession` and the existing binder where `GroupSessionInitializer.initialize` and reset now supply only key and type. Include startup and the supported config-change entry point.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/channel_wiring_test.dart#precreates and admits a group with the same bound execution` – inspect the stored key and binding attributes, selected provider frame, and the independent position of a thread or member route.
  - **SATISFIES**: S01
- **TI02** Bound HTTP and Google command reset archive the admitted lifetime and leave siblings and task context usable.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_session_reset_integration_test.dart#restarts only the admitted bound thread` – drive both real entry points, capture exact destination and provider history, compare retained originals and binding, reopen storage and exercise stale archive targeting.
  - **SATISFIES**: S02, SC01
- **TI03** Every reset entry point refuses unsafe targets before mutation.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_session_reset_integration_test.dart#refuses unresolved busy or incompatible bound resets` – drive missing or mismatched Google thread metadata, an occupied turn and timer, and changed or removed binding. Check refusal or skip, session mappings, execution records and originals. Exercise the positive unthreaded command.
  - **SATISFIES**: S03, SC01
- **TI04** Daily and idle rollover follow typed configuration and reload.
  - **Verify**: `packages/dartclaw_runtime/test/session/session_reset_service_test.dart#rolls eligible sessions at configured local boundaries` – parse real YAML and reload through the live configuration seam. Advance a controlled clock, observe archives and next requests, and cover the omission, explicit, disabled and idle matrix in S04.
  - **SATISFIES**: S04
- **TI05** Authenticated unkeyed clear retires the old lifetime durably.
  - Use the persisted state and coordination occupied by `ConversationService` for submit, retry, queue release and outcome observation. Advance a durable lifetime boundary for old operations. Clear message and attachment data through their existing owners.
  - **Verify**: `packages/dartclaw_runtime/test/integration/web_conversation_reset_integration_test.dart#clears web work and fences its old lifetime after restart` – drive both routes against the same production state shape. Inspect all listed residues after reopening. Release a delayed callback at the clear boundary, exercise old actions and stale confirmation, and record the next provider input and the sibling's history.
  - **SATISFIES**: S05, SC01
- **TI06** The public reset documentation matches the implemented paths.
  - **Verify**: `inspect: dev/architecture/session-state-architecture.md:320` – compare the section and `diagrams/sessions-reset.svg` with the affected guides and generated operator configuration reference. Check targeting, busy refusal, rollover intent and web clear.
  - **SATISFIES**: SC02
