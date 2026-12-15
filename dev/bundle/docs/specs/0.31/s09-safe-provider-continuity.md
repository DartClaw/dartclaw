# Safe provider continuity

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S09

## Feature Overview and Goal

**Intent**: A conversation can survive a handoff between workers or providers without repeating a request or returning details its reader can no longer see.

**Expected Outcomes**

- [OC01] Eligible turns use the current request once and reuse compatible provider context without replaying it.
- [OC02] A rebuilt context contains only eligible history from this conversation.
- [OC03] Unsafe or unavailable native resume fails before sending the active request.

## Required Context

- `docs/specs/0.31/prd.md#a2-preserve-speakers-and-their-authority` – attribution and compatibility.
- `docs/specs/0.31/prd.md#a3-send-the-actual-request-exactly-once` – exclusive input paths and resume failure.
- `docs/specs/0.31/prd.md#a4-recover-a-long-conversation-after-losing-provider-state` – direct use of short eligible history.
- `docs/specs/0.31/prd.md#what-survives-compaction` – provider and conversation authority.
- `dev/adrs/016-multi-provider-harness-architecture.md` – host admission and provider-specific protocol.
- `dev/adrs/071-channel-development-access.md#decision` – recheck the initiating row and binding before a continuation.

## Acceptance Scenarios

- **S01 [OC01] [runtime] A different speaker keeps compatible live context**
  - **Given** two admitted speakers named Alex use one conversation with unchanged instructions, agent, directory and grants.
  - **When** they alternate A–B–A on Claude and Codex, with a native compaction signal between requests.
  - **Then** the three outgoing requests each carry their own text once, attributed to the actual speaker. A change of speaker or compaction alone starts no extra Claude process or Codex thread. Warm input has no history block. Changing effective instructions, workspace, agent or grants ends incompatible reuse.
- **S02 [OC01,OC03] [runtime] Explicit native resume sends only the active request**
  - **Given** completed work yielded an authorized durable handle covering the eligible prefix, and those same prior messages are available to DartClaw.
  - **When** a fresh harness continues via Claude `--resume` or Codex `thread/resume`.
  - **Then** the requested native context receives one active request with its attachments and no replayed copy. Provider persistence stays configured as before. An unavailable or unsupported requested handle retains the existing failure outcome, with no replacement conversation or second dispatch.
- **S03 [OC02] [runtime] A lost worker rebuilds once and a reset starts empty**
  - **Given** a short eligible transcript and no request for durable resume.
  - **When** the next request follows worker loss, or runs on ACP's new per-turn session.
  - **Then** the new context receives the complete eligible pairs with original speaker attribution, then the active request and its attachments once. A new or reset lifetime receives only its own active request. After a lost worker had already received a prior request, that attempt stays uncertain or failed and is never resent as recovery.
- **S04 [OC02,OC03] [runtime] Discard context that could disclose withheld material**
  - **Given** an output guard blocks a generated answer, or a reader loses access to an input the provider previously saw. A separate conversation remains authorized.
  - **When** the affected conversation follows up on the same worker or explicitly requests the old native context after restart.
  - **Then** ordinary continuation opens compatible context from the remaining eligible history. Unsafe explicit resume fails before loading the old handle or sending the active request. Neither the blocked answer nor the former reader's private source can reach the new provider input. The unaffected conversation retains its own compatible context.
- **S05 [OC02] [runtime] Switching back includes intervening work once**
  - **Given** a web conversation starts with Claude and receives a correction on Codex.
  - **When** the operator selects Codex while a Claude turn is in flight, then selects Claude after the Codex correction settles.
  - **Then** the in-flight request keeps its admitted provider and settings. Each subsequent request uses its admitted provider, effective workspace and instructions. The returning Claude context contains the correction once without resuming Claude's stale state or forwarding a Codex handle.
- **S06 [OC01,OC03] [runtime] Workflow continuations retain their own history and grants**
  - **Given** a workflow step records a durable native handle, or its compatible live lease still holds the work turn for a finalizer.
  - **When** its next step or finalizer continues under the existing workflow policies.
  - **Then** Claude and durable Codex resume the admitted native context with no injected copy. Codex's live finalizer keeps its thread. Current step grants still apply. A required durable handle that is missing or unverifiable fails through the existing workflow error path without redispatching the work or continuing under owner authority. An ordinary continuation with no durable-resume request can still rebuild from eligible workflow history.

## Structural Criteria

- **SC01 [runtime]** The continuity decision validates the conversation lifetime, configured provider identity, agent, workspace, effective instructions and grants, plus eligible coverage and retained inputs. It uses host admission and outcomes, with adapter facts about native state. An opaque provider ID or idle worker proves none of these. Existing diagnostics give the path or refusal reason without message bodies.
- **SC02** The operator guides, protocol architecture and recovery figure describe the same input paths and refusal, with prompt inventory and upgrade guidance matching any changed framing and stored handle facts.

## Scope & Boundaries

### Work Areas

- Turn admission, outcome settlement, adapter input and workflow continuation.
- Provider and workflow guides, protocol architecture and recovery figure.

### What We're NOT Doing

- Story S03 owns original and eligible exchange records. Story S07 supplies audience and reader decisions.
- Story S10 owns compaction readings and capture. Story S11 extends the cold path with bounded long-history recovery. Story S19 owns live qualification.

## Architecture Decision

**Approach**: Extend existing turn admission and adapter continuity checks. Choose one input path at actual dispatch and carry forward only the coverage established by host settlement.

## Constraints & Gotchas

- Claude's cold-process history check runs after a `--resume` spawn. Codex's cached thread and durable handle paths differ. Inspect both wire paths even when both processes are fresh.
- Work-to-finalizer tool restrictions are enforced for the new turn. Decide eligibility of retained inputs separately and refuse continuity when either check fails.

## Implementation Plan

### Implementation Tasks

- **TI01** Warm reuse follows admitted context and keeps speaker attribution out of privileged instructions.
  - Use the adapter lifecycle behind `AgentHarness` and the coordinator's existing lease.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/provider_continuity_test.dart#keeps compatible context across speaker changes` – record process and thread counts, actual request frames and independent context changes in S01.
  - **SATISFIES**: S01
- **TI02** Native resume and cold history stay exclusive across all three adapters.
  - Extend the existing protocol resume fixtures and exercise production admission and settlement for cold recovery.
  - **Verify**: `cmd: dart test --reporter=failures-only packages/dartclaw_runtime/test/conversation/provider_continuity_test.dart` – assert launch flags, JSON-RPC requests, ACP session and prompt framing, reset and absence of redispatch for S02 and S03.
  - **SATISFIES**: S02, S03
- **TI03** Invalid provider coverage is unusable by either warm or durable continuation.
  - Bind facts at `turn_runner_execution_loop.dart` outcome settlement and check them at dispatch. Build fixtures via real turn writers.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/provider_continuity_test.dart#rejects stale provider context before a request can disclose it` – drive output blocking and reader narrowing with a live unaffected conversation. Assert path, refusal and body-free diagnostics across admitted variants, including old handles without verifiable scope.
  - **SATISFIES**: S04, SC01
- **TI04** Web provider changes keep the turn's admitted context.
  - **Verify**: `packages/dartclaw_runtime/test/conversation/provider_continuity_test.dart#rebuilds the returning provider with the intervening correction` – stage the switch through the chat context path during a held turn and inspect all provider frames.
  - **SATISFIES**: S05
- **TI05** Workflow-owned continuations carry verifiable coverage through the actual step writer.
  - Follow `WorkflowOneShotRunner` and `WorkflowTaskConfig` through work, `continueSession`, finalization and persisted recovery.
  - **Verify**: `packages/dartclaw_runtime/test/task/workflow_provider_continuity_test.dart#preserves workflow continuity without replay or wider grants` – compare native, live, refused and cold continuation frames. Prove a blocked or uncertain work turn cannot lend a handle.
  - **SATISFIES**: S06
- **TI06** Public guidance matches the provider paths and stored-context behavior.
  - **Verify**: `inspect: dev/architecture/control-protocol.md:69` – compare the protocol sections and linked crash-recovery figure with the provider and workflow guides and affected prompt inventory and migration notes.
  - **SATISFIES**: SC02
