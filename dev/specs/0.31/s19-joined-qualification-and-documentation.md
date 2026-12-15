# Joined qualification and documentation

**Plan**: dev/specs/0.31/plan.json
**Story-ID**: S19

## Feature Overview and Goal

**Intent**: A team can recover an attributable decision, share its approved content and act on the correction after an upgrade.

**Expected Outcomes**

- [OC01] Interleaved team conversations remain separate through queueing, compaction, restart, Dreaming and reset.
- [OC02] Pat can use an authorized decision and its reason before taking the next action, with a clear account of missing or changed evidence.
- [OC03] An operator can start or upgrade an installation with originals and approved knowledge intact, and can identify the paths actually qualified.

## Required Context

- `dev/specs/0.31/prd.md#executive-summary` – outcome and migration contract.
- `dev/specs/0.31/prd.md#planning-and-acceptance-order` – joined scenario, measurements and live checks.
- `dev/specs/0.31/prd.md#scope-boundaries` – product limits.
- `dev/specs/0.31/prd.md#a1-route-and-reply-in-the-same-conversation` – thread and work route.
- `dev/specs/0.31/prd.md#a2-preserve-speakers-and-their-authority` – equal names and trusted senders.
- `dev/specs/0.31/prd.md#a3-send-the-actual-request-exactly-once` – provider request evidence.
- `dev/specs/0.31/prd.md#a4-recover-a-long-conversation-after-losing-provider-state` – recovery and exact lookup.
- `dev/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – provenance and audience.
- `dev/specs/0.31/prd.md#a6-reset-one-conversation-safely` – replacement isolation.
- `dev/specs/0.31/prd.md#a7-measure-the-right-conversation-and-account-for-capture` – diagnostics.
- `dev/specs/0.31/prd.md#a8-preserve-searchable-originals-and-enforce-deletion` – original and projection lifecycles.
- `dev/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – published evidence and first dependent action.
- `dev/specs/0.31/prd.md#dreaming` – operator flow and audience boundary.
- `dev/specs/0.31/prd.md#d1-find-new-work-once` – scheduled discovery.
- `dev/specs/0.31/prd.md#d2-extract-within-one-audience` – source scope.
- `dev/specs/0.31/prd.md#d3-review-before-remembering` – private approval and reversal.
- `dev/adrs/071-channel-development-access.md#decision` – workflow admission in the current execution model.
- `dev/adrs/072-research-source-revalidation.md#decision` – research and delivery checks.
- `dev/specs/0.31/mockups/dreaming/inventory.md#pages-and-primary-journeys` – compare the served Settings, Scheduling, Reviews and conversation flows against the approved design. Its validation report covers five mockup journeys at four sizes.

## Acceptance Scenarios

- **S01 [OC01] [runtime] A team can pick up the right thread after a restart**
  - **Given** two different senders displayed as Alex alternate in two threads and a DM. Each conversation has different synthetic private evidence. The first thread has an old Öresund decision outside the recent history window.
  - **When** a question waits behind an active turn, the channel pauses and resumes, a task is bound to the first thread and the team compacts that thread and restarts the server. The first thread asks what was decided and runs Dreaming while the second thread remains active.
  - **Then** the old decision and its original author can be checked against the exact cited message. Provider frames show compatible warm and native-resumed input, and rebuilt input contains only eligible pairs and the admitted request once. The binding supplies the right task ID. Dreaming cites originals from the reviewed scope and neither publishes nor exposes them elsewhere. All replies, approval notices, edits and actions go to the right thread or DM once with the right speaker. After the publication and correction in S03, explicitly reset the original thread. Its replacement begins clean, the second thread continues and the published correction remains available to its authorized readers.
- **S02 [OC01] [runtime] Channel work preserves its route and admission through revision**
  - **Given** the same team fixture has an explicit development grant with domains omitted on the originating row and a separate filtered channel without that grant. The publication label is independent of the granting row.
  - **When** each attempts to start the same workflow under the current 0.31 execution model, and the admitted workflow receives request changes, restarts and completes.
  - **Then** the ungranted request starts no work. The workflow retains its originating reader and each step's own tool grants. One authorized revision reaches the original run. Its approval, edit and completion stay on the admitted route, including across restart. Recorded origin, sender, task and run correspond to their actual admitting request.
- **S03 [OC02] [runtime] Pat checks the published decision before acting**
  - **Given** Slack history is off. Pat uses a different supported provider in a fresh thread and can read the team's `eng` publication. A second reader lacks that domain. No shared source initially contains the decision.
  - **When** Pat asks before publication and again after the team confirms Monday. The team then records the correction, the authorized fact owner invalidates Monday and the original thread prepares and separately confirms a fresh Thursday preview including the Wednesday dependency and open venue question. Pat repeats the same question.
  - **Then** the first answer surfaces the missing decision before any dependent action. The next answers use the authorized published versions. Before the final action Pat cites Thursday and its reason, identifies the venue as open and checks the actual status of work Pat may inspect. If that status is unavailable, Pat reports the gap before acting. Monday remains historical. A Reader with matching domains retrieves the same facts through named MCP. The disallowed Reader receives no fact, private text, source identity or link. No unrelated turn invokes research. Publication and correction preserve the original conversation.
- **S04 [OC01] [runtime] Solo web and DM use the same safe recovery paths**
  - **Given** a solo web chat and an unthreaded DM with distinct histories, and ACP serving a continuing conversation.
  - **When** each receives a follow-up after the worker is recreated, including ACP opening its per-turn session.
  - **Then** each provider request contains its admitted request once and only its own eligible history. Replies and attachments remain on the admitted surface. An unavailable explicit resume continues to fail without dispatching a replacement turn.
- **S05 [OC03] [runtime] An interrupted upgrade can resume and a fresh install starts clean**
  - **Given** a disposable installation populated by the released 0.30 build, including an old Google space conversation, a binding, an archive and its fork, approved memory and published knowledge, ambiguous automatic observations and work with ambiguous origin. A second installation is empty.
  - **When** the current runtime opens a copy of the populated installation, is interrupted after a durable migration operation and then reopens it. In another run the upgrade finishes uninterrupted. The current runtime also starts and reopens the empty installation.
  - **Then** the interrupted path resumes the one supported transition or refuses safely with actionable recovery steps, after which the resulting state matches the uninterrupted path. Originals, archive copies, bindings and approved knowledge retain their identity and authority. The old space history remains inspectable and enters neither new thread. Ambiguous observations and work origins cannot grant recall or continuation. Rebuilt projections expose only eligible records. The fresh installation can exchange messages and has Dreaming off by default.

## Structural Criteria

- **SC01 [runtime]** The joined run records database reads, synthesis and recovery calls, reported usage and elapsed time by phase, marking unreported measurements unavailable. Existing diagnostics associate rebuild reason, omitted exchanges and capture outcome with their conversation without storing message bodies.
- **SC02** Public guides, architecture and figures, prompt inventory and migration notes match the exercised routes, state and defaults. The milestone acceptance record distinguishes fixture results, live results and checks unavailable.

## Scope & Boundaries

### Work Areas

- Assembled runtime journey and existing PostgreSQL contract lane.
- Public operator and architecture documentation and the milestone acceptance record.

### What We're NOT Doing

- Release and publication belong to the existing release process. The qualification uses the current execution model and the existing profiles and records.

## Architecture Decision

**Approach**: Compose one journey through the existing runtime, channel and provider seams. Reuse the PostgreSQL contract lane for upgrade proof and the controlled channel profile for live evidence.

## Constraints & Gotchas

- Use original-message, work and knowledge writers to produce the fixture state. Preserve observations at the request, source and destination boundaries independently of free-form model responses.
- Keep the 0.30 fixture tied to the released shape. Restart with fresh runtime components and a fresh backend connection against the same disposable store.
- The mockup report provides design evidence. Reconcile separate served UI observations and runtime enforcement tests for S14–S18 before making an acceptance claim.

## Implementation Plan

### Implementation Tasks

- **TI01** The joined team journey records real routing, work, research and recovery effects.
  - Use `service_wiring.dart#DartclawRuntime.build` and story S01's recording transports. Continue one fixture through the restart, workflow revision and publication checks, then finish S01 with the reset. Use controlled protocol frames and tools through normal dispatch. Give Pat independent development and target authority for the permitted action. Repeat with a scoped research-only row and verify no launch.
  - **Verify**: `packages/dartclaw_runtime/test/integration/team_conversations_acceptance_test.dart#preserves the team decision through restart review and correction` – compare trusted IDs, provider frames, queue and reset results, exact source opens, approval/write and delivery counts, workflow step grants, tool inputs and first action. Assert source scope and historical validity before and after each publication, and record SC01 through existing traces and run records.
  - **SATISFIES**: S01, S02, S03, SC01
- **TI02** Solo web, DM and ACP retain their recovery behavior.
  - **Verify**: `packages/dartclaw_runtime/test/integration/team_conversations_acceptance_test.dart#preserves solo and ACP input across worker replacement` – inspect provider input and delivery for each path, including the unavailable explicit-resume case.
  - **SATISFIES**: S04
- **TI03** The real PostgreSQL lane proves populated, interrupted and fresh installation outcomes.
  - Follow `postgres_schema_gate_live_test.dart` for schema rollback and `postgres_serve_run_probe_test.dart` for startup. Exercise the interruption at a persisted transition and verify the reopen from the same data directory and namespace.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – require the named upgrade and fresh-start cases to execute with actual 0.30 fixtures and prove S05. Check originals, approved records, origin refusals and rebuilt search through the production read paths.
  - **SATISFIES**: S05
- **TI04** Operator guidance and the milestone acceptance record reflect observed outcomes.
  - **Verify**: `inspect: docs/guide/postgresql.md:222` – check the documented upgrade and recovery steps against S05. Compare affected channel, scheduling, Context Engine and web guides, architecture and linked figures, and `dev/architecture/PROMPT-SURFACES.md` against the request, persistence, delivery and review proofs. Check current-through markers. Record the test and live receipts and unavailable checks in `dev/specs/0.31/prd.md`. Keep credentials, private messages and raw traces out of the record.
  - **SATISFIES**: SC02

## Final Validation Checklist

- Use the existing `channels` profile and controlled Slack and Google Chat workspaces with Claude and Codex. Reuse the live Slack and Google Chat run-loop scenarios. Record actual thread placement through restart and actual native continuity across compaction and each provider's restart or resume, including the path and provider version. Reuse story S01's live receipt where it proves a matching path on the same inputs. Record failures and unavailable checks separately and leave any affected live-support claim open.
