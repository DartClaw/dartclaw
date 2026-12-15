# Bounded conversation recovery

**Plan**: dev/specs/0.31/plan.json
**Story-ID**: S11

## Feature Overview and Goal

**Intent**: A member who loses live provider context can resume a long conversation from its authorized record and see where recovery is incomplete.

**Expected Outcomes**

- [OC01] Cold recovery carries the conversation's decisions and next action within fixed bounds.
- [OC02] The member can reopen exact originals and check current work status when a reconstructed account is incomplete.
- [OC03] Recovery work stays private, bounded and subordinate to the requesting turn.

## Required Context

- `dev/specs/0.31/prd.md#a4-recover-a-long-conversation-after-losing-provider-state` – coverage, degraded recovery and cost.
- `dev/specs/0.31/prd.md#a7-measure-the-right-conversation-and-account-for-capture` – lifecycle signals and capture.
- `dev/specs/0.31/prd.md#a8-preserve-searchable-originals-and-enforce-deletion` – retention and internal-origin exclusions.
- `dev/specs/0.31/prd.md#what-survives-compaction` – authority of originals.
- `dev/adrs/016-multi-provider-harness-architecture.md` and `dev/adrs/031-native-first-structured-outputs.md` – admission, provider persistence and typed results.
- `dev/specs/0.31/research/compaction-observability/research.md#december-2026-protocol-check` – observed callback transport and limits of its evidence.

## Acceptance Scenarios

- **S01 [OC01,OC03] [runtime] A verified native summary covers precisely the omitted prefix**
  - **Given** a Claude manual compaction and a mid-turn automatic compaction with a preserved current request, and independent host evidence mapping all summarized inputs to an eligible completed prefix.
  - **When** the user returns with cold provider context.
  - **Then** the new request carries one compatible summary as untrusted history, then only its uncovered recent exchanges, then the active request once. It preserves speakers and pair boundaries, keeps each original excerpt within 4,000 characters and the framed history including the summary, labels and markers within 50,000 by default. The current request is budgeted separately. Recovery makes zero model calls.
- **S02 [OC01,OC03] [runtime] An unproven native summary stays unusable**
  - **Given** separate cases with an unknown range, a known range containing a private tool result, identity evidence containing only a native session ID, token count or preserved UUID, and a Codex compaction item ID.
  - **When** the host processes those signals and later rebuilds the conversation.
  - **Then** only event metadata survives from those signals. Recovery can still use authorized originals. Missing or invalid callback input cannot stall compaction. Callback text and untrusted fields are absent from tracing even when the candidate fails validation.
- **S03 [OC01,OC02,OC03] [runtime] Cold recovery can cover part of a long thread with one call**
  - **Given** a thread longer than one recovery increment, with and without a still-valid earlier summary. Alex proposed Monday and Blair corrected it to Thursday with the venue unresolved. Both exchanges are outside recent replay but within the supplied increment.
  - **When** the provider compacts twice, DartClaw restarts without a usable native summary, and the next request requires rebuilding.
  - **Then** one cancellable tool-free call with the authorized provider receives only a bounded increment and any valid earlier summary. Its typed account distinguishes Monday, Thursday, both speakers and the open question, and retains the active goal, pending action, last verified result and original references. The host validates returned IDs against supplied originals and authorized original references supplied with the earlier summary. It advances coverage only over whole, contiguous eligible exchanges it actually supplied. It explicitly marks uncovered ranges and shortened messages, and the original evidence remains retrievable. Existing diagnostics show the recovery outcome and separately charged usage. The long-thread reads and the following warm turn's reads are measured at the storage seam.
- **S04 [OC01,OC02,OC03] [runtime] Refused or failed synthesis leaves a visible gap and safe recent history**
  - **Given** variants with an unsupported provider, denied budget, full worker pool, timeout, invalid schema or source references, and a cancellation.
  - **When** a cold request needs missing context.
  - **Then** any request still active proceeds with safe recent pairs, explicit gaps and scoped lookup. Admission refuses unavailable work without waiting for a worker held by the requesting turn. At most one synthesis dispatch occurs, without retry, nested summary or memory capture. Cancelling the parent fences its summary and foreground dispatch. Diagnostic text gives the reason without quoting source material or model output.
- **S05 [OC02] [runtime] Reopening an original or current task resolves uncertainty**
  - **Given** the exact decision identifier and a quoted constraint fall beyond both replay limits, another thread repeats the same terms, and there are also a blocked exchange and a prior archive. A retained summary says a task is finished while current work awaits approval.
  - **When** a follow-up uses scoped query then exact-source lookup, and checks current work before taking action. Repeat with denied synthesis and an unavailable index.
  - **Then** query identifies the out-of-budget decision and exact lookup returns the original identifier and constraint with trusted speaker and source ID. The other thread, blocked exchange and archive return no data. If retrieval fails, show the gap or unavailable source and keep safe recent context. The authorized live status controls the next action, or is reported unavailable. A summary, handoff or unresolved reference grants no retry, approval or dispatch.
- **S06 [OC01,OC03] [runtime] Reopening the same history incurs no repeat synthesis**
  - **Given** a short history, a warm turn, a complete resume, or a cold history whose preceding attempt produced a valid summary or left the same unresolved gap.
  - **When** DartClaw handles the request, including rapid restarts before any new eligible completion.
  - **Then** each case makes zero extra calls. A reusable result survives reopen and a prior unresolved range is still visible. No case redispatches a previously attempted request as recovery.
- **S07 [OC03] [runtime] Retiring or restricting a conversation fences late recovery writes**
  - **Given** in-flight capture or synthesis, with separate cases for a newer summary, reset, deletion, cancellation, narrower access and mismatched agent or workspace.
  - **When** state changes before commit or after commit but before replay.
  - **Then** stale results cannot overwrite current state or reappear in provider input. Interruption neither rewrites originals nor restores deleted material. The replacement conversation and sibling never gain access to the prior summary.
- **S08 [OC02,OC03] [runtime] Retention acts on originals and internal artifacts under their own rules**
  - **Given** a retained chat and successful, refused, failed and cancelled recovery attempts.
  - **When** maintenance previews then applies archive or deletion, and an operator clears an unkeyed chat and deletes an archive through supported online and offline paths before restart and index rebuild.
  - **Then** compaction and recovery preserve exact original IDs, authors, text and timestamps until retention removes them. An authorized owner can search the retained archive. Retired recovery state, lexical and vector hits and exact targets stay unavailable, even when index cleanup fails. No internal input, output or summary appears in chat, search, memory, logs or broadcasts. Cleanup launches zero synthesis.

## Structural Criteria

- **SC01 [runtime]** Recovery state is bound to the conversation lifetime, original IDs and eligibility, agent, workspace and effective read scope. Persistence and replay consumption honor those facts, and temporary conversations leave no durable recovery state.
- **SC02** Guide, configuration, architecture figures and prompt inventory describe the actual bounds, provider evidence, degraded mode and retention.

## Scope & Boundaries

### Work Areas

- Claude callback intake, cold-history assembly, recovery admission and bookkeeping.
- Scoped lookup and live status consumers, summary persistence and lifecycle hooks.
- Public guide, architecture, figures and prompt inventory.

### What We're NOT Doing

- S09 owns cold-path selection, S10 owns text-free event correlation, and S08 owns the original lookup and retention authorities. This story consumes those paths.
- Provider logs and Codex item IDs cannot supply a summary. Reuse fails closed where complete input provenance cannot be proved.

## Architecture Decision

**Approach**: Extend existing replay, execution and session state. The model describes eligible evidence under a typed contract. The host owns scope, coverage, admission, deduplication and cancellation.

## Implementation Plan

### Implementation Tasks

- **TI01** Native candidates reach cold assembly only after proof and trace suppression.
  - Extend `claude_code_harness.dart#_handleHookCallback` and the existing initialize registration. Acknowledge capture independently of persistence. Drive the recorded manual and automatic sequences through the real adapter and correlated events. A positive native case requires independently observable coverage for every input. Where that evidence is absent, prove metadata-only capture, host recovery and the same framing limits. Never add a fictitious provider field or claim native reuse from callback transport alone.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_recovery_integration_test.dart#uses only an attested compaction prefix` – record outgoing frames, callback responses, trace output and the replay source for all S01 and S02 variants.
  - **SATISFIES**: S01, S02
- **TI02** One bounded recovery turn completes or exposes its gap.
  - Follow `context_research_tool.dart#ContextResearchTool.oneShotSynthesizer` for schema and no-tools policy. Use the existing authorized provider, fail-fast coordinator admission and spending controls. Set finite read, input, output and elapsed limits before dispatch and test enforcement. Validate the typed response once. Keep the durable attempt decision tied to its source range and scope, and record it before sending so a restart cannot repeat it.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_recovery_integration_test.dart#bounds recovery across restarts and refusal` – record storage reads, lease denial, provider input, usage, scope and outcomes for S03, S04 and S06. Assert S01’s per-message and total framing limits on host recovery even when native coverage is unavailable.
  - **SATISFIES**: S03, S04, S06
- **TI03** Recovery can reopen exact evidence and current work.
  - Compose S08's scoped query and exact reads and the existing status authority into the follow-up. Generated summaries can refer only to originals.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_recovery_integration_test.dart#reopens originals and checks work before acting` – move the correction into the uncovered gap. Compare lookup results and provider inputs with exact original and status records, including degraded paths and zero unintended actions.
  - **SATISFIES**: S03, S05
- **TI04** Session lifecycle fences recovery state at rest and in flight.
  - Share the existing session mutation boundary with clear, archive and deletion. Keep retained summaries private to recovery and apply the internal origin exclusion from creation.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_recovery_integration_test.dart#fences recovery state through lifecycle changes` – pause completion at the write boundary, vary each S07 trigger and exercise all four S08 outcomes through maintenance and offline cleanup. Inspect retained bytes, results and model dispatches through the S08 lifecycle and index rebuild, including temporary retention.
  - **SATISFIES**: S07, S08, SC01
- **TI05** Documentation follows the verified recovery behavior.
  - **Verify**: `inspect: dev/architecture/control-protocol.md:69` – compare the updated control protocol and session state with the compaction figure, configuration and search guides, and `dev/architecture/PROMPT-SURFACES.md`. Describe limits on native evidence and exact recovery without promising lossless recall.
  - **SATISFIES**: SC02
