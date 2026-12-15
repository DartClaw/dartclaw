# Context readings and capture

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S10

## Feature Overview and Goal

**Intent**: Operators can tell which conversation is running out of provider context and whether compaction actually preserved anything.

**Expected Outcomes**

- [OC01] The context display and warning agree on the active conversation’s available reading, independently of billable usage.
- [OC02] Provider compaction appears once on the correct conversation and running task.
- [OC03] Automatic capture preserves only eligible originals for their authorized audience and reports whether a write landed.

## Required Context

- `docs/specs/0.31/prd.md#a7-measure-the-right-conversation-and-account-for-capture` – readings, compaction and capture.
- `docs/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – automatic capture scope.
- `docs/specs/0.31/prd.md#a4-recover-a-long-conversation-after-losing-provider-state` – event metadata alone cannot establish summary coverage.
- `dev/adrs/016-multi-provider-harness-architecture.md` – provider-specific protocol interpretation at the harness boundary.
- `docs/research/compaction-observability/research.md#december-2026-protocol-check` – captured provider frame shapes and limits.

## Acceptance Scenarios

- **S01 [OC01,OC03] [runtime] A second conversation has its own reading and capture state**
  - **Given** two conversations on one Codex worker with live threads A and B. A reaches 190,001 of 200,000 tokens and stores a capture.
  - **When** B reports a low reading, then supplies a turn with no trustworthy reading, then reaches 95,000 of 100,000 with the same eligible text as A. A later completes compaction and its context is replaced.
  - **Then** B is never warned on A’s reading. Its warning and display agree when the high reading arrives, and its own capture can proceed. A’s completion advances only A’s capture cycle. The replacement shows unavailable until measured and inherits no prior warning, pending capture or suppression.
- **S02 [OC01] [runtime] Root prompt size and billing follow different provider data**
  - **Given** the recorded Codex root and child usage sequence, including a root request reporting 66,833 input tokens, of which 63,488 were cached, and a 258,400-token window.
  - **When** the runtime settles the recorded turns and then handles a turn lacking a usable root reading.
  - **Then** the measured pair is 66,833 of 258,400. Fresh input of 3,345 is accounted for separately, child usage remains in the billable totals, and the missing reading yields no measured percentage or threshold action from billing data. The 80% warning and 20,000-token reserve serve separate host decisions and neither predicts the provider’s compaction boundary.
- **S03 [OC02] [runtime] Compaction belongs to the host session that was active**
  - **Given** a Claude native session ID differs from the host session attached to a running task, and a separate valid Codex root turn has no task.
  - **When** Claude sends PreCompact and a nested manual boundary followed by a duplicate boundary, and a separate cycle uses the legacy flat frame. Codex sends a root compaction item twice, interleaved with compaction items from a child, an earlier turn and an unrelated thread.
  - **Then** accepted events carry the host session and matching live context. Claude retains manual or automatic trigger and any supplied pre/post counts. Codex contributes lifecycle metadata with unavailable counts and summary. The task timeline gets one row per accepted completion for its running task. A conversation without a task still gets the lifecycle event.
- **S04 [OC02,OC03] [runtime] Provider progress survives missing or failed native capture**
  - **Given** Claude compacts with an eligible same-audience exchange, a queued request, a blocked exchange, a private marker and enough multibyte text to exceed the capture limits.
  - **When** PreCompact arrives and the native boundary follows. Repeat with a capture error and with no PreCompact callback.
  - **Then** the successful capture stores at most 12 eligible original messages and 32 KiB including framing, with none of the queued, blocked or unauthorized text. Both degraded cases leave originals intact and let the turn continue. Provider completion remains visible independently of capture, summary availability or reuse.
- **S05 [OC03] [runtime] A reserve-triggered observation earns its success**
  - **Given** a provider without a native pre-compaction signal crosses the reserve with an eligible exchange. Repeat with no trusted reading, a temporary or unsafe destination, a grant narrowed before the write, and a writer returning an error result.
  - **When** the runtime evaluates automatic capture and receives further turns or duplicate signals in the same context.
  - **Then** authorized capture is marked saved only after a confirmed write. The remaining cases report unavailable, skipped or failed as applicable. A refusal or failure creates no observation or success marker and starts no automatic retry loop. Every case uses zero additional model calls.

## Structural Criteria

- **SC01 [runtime]** The existing telemetry projection and warning consume one validated, context-scoped reading. End-of-context cleanup invalidates the live reading and rejects stale events.
- **SC02 [runtime]** Native and reserve-triggered capture share the eligible exchange and audience decisions and one observation writer. A duplicate signal cannot write twice. Capture diagnostics and lifecycle records carry no captured text.
- **SC03** The architecture, lifecycle figure, context guide and prompt inventory match the shipped readings and capture paths.

## Scope & Boundaries

### Work Areas

- Claude and Codex frame adaptation, Context Monitor, turn telemetry, task timeline subscriber and capture wiring.
- Context monitoring and protocol documentation, glossary and lifecycle figure.

### What We're NOT Doing

- S09 owns provider reuse and restart selection. S11 owns PostCompact summary handling, coverage validation and recovery; this story supplies correlated, text-free lifecycle metadata.

## Architecture Decision

**Approach**: Extend Context Monitor and the existing observation writer. Use bounded capture of eligible originals for PreCompact and the reserve fallback. Retire the separate heuristic model turn.

## Constraints & Gotchas

- `turn_runner_execution_loop.dart` and `turn_runner_execution.dart` currently derive warning and telemetry separately. The Codex adapter must preserve the matched root frame’s cache-inclusive `last.inputTokens` and window without changing the existing per-thread billing deltas.
- Claude’s completion wiring reads the provider session ID, and the shared EventBus listener advances every context’s one counter. Resolve ownership before publication and deduplication. Use the existing Task Event subscriber in proof.
- Use S03’s settled exchange identities and S07’s source and destination scope. Reading a raw storage tail or reconstructing a caller from a workspace cannot establish eligibility.

## Implementation Plan

### Implementation Tasks

- **TI01** Context state follows the live provider context and one validated reading feeds both consumers.
  - **Verify**: `packages/dartclaw_runtime/test/integration/context_readings_integration_test.dart#isolates readings warning and capture across live contexts` – inspect both chat snapshots and emitted warnings, independent writes and cycle state. Replace A and send late notifications through the original handler.
  - **SATISFIES**: S01, SC01
- **TI02** Provider measurement extraction preserves billing.
  - **Verify**: `packages/dartclaw_runtime/test/integration/context_readings_integration_test.dart#projects root measurement independently of billable usage` – replay the checked-in Codex fixture through the adapter and turn runner. Assert exact root size and window, aggregate billing deltas including children, missing-reading behavior and separate threshold branches.
  - **SATISFIES**: S02
- **TI03** Provider compaction reaches host and task observers once.
  - **Verify**: `packages/dartclaw_runtime/test/integration/compaction_capture_integration_test.dart#routes accepted compaction to its host session` – inject Claude and Codex wire frames through the harnesses. Inspect event metadata and task rows after the actual subscriber settles.
  - **SATISFIES**: S03
- **TI04** Automatic capture has evidence of eligibility, audience and committed outcome.
  - **Verify**: `cmd: dart test --reporter=failures-only packages/dartclaw_runtime/test/integration/compaction_capture_integration_test.dart` – exercise both capture entry points using the real observation writer and inject failure at the write boundary. Inspect source IDs, actual stored observations, byte and message limits, refusal and failure outcomes, logged and emitted metadata, duplicate deliveries, callback acknowledgement, transcript integrity and provider call count.
  - **SATISFIES**: S04, S05, SC02
- **TI05** Documentation and prompt inventory reflect the measured behavior.
  - **Verify**: `inspect: dev/architecture/observability-operations-architecture.md:291` – compare the lifecycle figure and control protocol with the routing and capture proofs. Check the context display guide and glossary for reading lifetime and threshold semantics. Check the prompt inventory for removal of the heuristic flush prompt.
  - **SATISFIES**: SC03
