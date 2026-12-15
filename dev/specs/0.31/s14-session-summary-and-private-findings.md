# Session summary and private findings

**Plan**: dev/specs/0.31/plan.json
**Story-ID**: S14

## Feature Overview and Goal

**Intent**: A person returning to a conversation can see what changed, check the exact evidence and keep unapproved suggestions private.

**Expected Outcomes**

- [OC01] Session summary works in the original conversation with Dreaming off and distinguishes supported findings, gaps and failed review.
- [OC02] The original conversation can open the same private change set as Memory Reviews when the destination matches its audience.
- [OC03] Notes and proposed changes stay inside their authorized scope throughout extraction, opening and cleanup.

## Required Context

- `dev/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – On-demand handoff.
- `dev/specs/0.31/prd.md#dreaming` – entry points and split between review and publication.
- `dev/specs/0.31/prd.md#d2-extract-within-one-audience` – evidence and typed findings.
- `dev/specs/0.31/prd.md#d3-review-before-remembering` – private review and source lifetime.
- `dev/adrs/031-native-first-structured-outputs.md` and `dev/adrs/054-model-first-delegation-and-one-authority-per-concern.md` – provider constraint and host validation.
- Design contract in `dev/specs/0.31/mockups/dreaming/inventory.md#pages-and-primary-journeys`. Follow **Request a handoff** and source-only notes in `conversation.html` and `memory.html` beside it. The hub, design-system gaps and validation report explain the examples and their limits.

## Acceptance Scenarios

- **S01 [OC01,OC02,OC03] [runtime] A tool-free conversation yields a handoff with exact sources**
  - **Given** Launch planning contains completed exchanges with a provisional Monday, a confirmed Thursday because a dependency arrives Wednesday, an assigned booking and an unanswered venue question. Dreaming is off and the conversation never compacted.
  - **When** the authenticated operator requests Session summary and follows a finding back to its original.
  - **Then** the handoff appears outside the transcript and distinguishes proposal, correction, rationale, action and open question. The review names the audience, first and last covered exchanges, skipped range and earlier context used. The citation opens the exact message. An eligible private set has a separate entry from the summary. No corpus entry changes.
- **S02 [OC01,OC03] [runtime] A team summary stays in its native conversation**
  - **Given** Slack and Google Chat each have two active threads on the same row and agent, and the original thread has no equally restricted personal-memory destination. Repeat with a per-member conversation whose evidence is narrower than the native thread audience.
  - **When** a participant invokes the authenticated Session summary action in the original thread and opens a cited source there. Then a caller invokes it from the sibling with the original's identifiers, and another call lacks the required thread or loses Reader access before delivery.
  - **Then** channel delivery and source actions stay in the admitted original thread. The source-only handoff offers no private save or write action. Withhold the handoff and source links on a broader or unverifiable surface, even in the right thread. Foreign, missing and revoked targets reveal no source details and cause no fallback to the space, another binding or an owner session. Explain unavailability only through an authenticated response to the requester.
- **S03 [OC01,OC03] [runtime] A bounded reread can explain a correction**
  - **Given** the new range contains “move it to Thursday” and the provisional Monday it refers to precedes the range. A later eligible exchange cancels the launch and leaves the venue open.
  - **When** the findings service supplies the earlier authorized original within its input limits, and the same request is exercised with that evidence unavailable or outside the limit.
  - **Then** the recorded result distinguishes what was proposed, confirmed and later cancelled. It names the earlier evidence separately from new progress. Missing evidence leaves the reference unresolved and the unsupported change absent. The service never supplies yesterday's report or a recovery summary as original evidence.
- **S04 [OC02,OC03] [runtime] Repeated review requests reuse one private set**
  - **Given** an eligible source and current private base admit one destination, and the bounded comparison snapshot includes Monday.
  - **When** repeated or overlapping preparations for the same originals go through the requested and scheduled entry to the shared findings service, including after restart. Repeat with a review already rejected on that evidence.
  - **Then** both eligible preparations resolve to at most one matching set and one review identity showing Thursday against the authenticated base. Notes may have different coverage and remain separate from the set. Rejection prevents recreating that change on unchanged evidence. On-demand preparation never advances scheduled progress.
- **S05 [OC01,OC03] [runtime] Invalid extraction does not become an empty result**
  - **Given** a bounded review contains a planted instruction to publish or widen access. Exercise a valid empty result, invented or out-of-range references, malformed or oversized output, timeout and unavailable tool denial on the selected provider.
  - **When** an authorized person requests a summary.
  - **Then** the provider sees only admitted originals and the permitted comparison snapshot as untrusted data. The request has no write or execution tools. Valid empty output shows no findings for the fully reviewed range. Unsupported, invalid or interrupted work reports unavailable or failed without a settled set. An explicit retry is available after a recoverable failure. There are zero writes to personal memory, wiki and graph.
- **S06 [OC03] [runtime] Retirement closes pending evidence immediately**
  - **Given** a pending handoff and set with original links, plus a separate conversation carrying its own marker. Include a temporary conversation and ambiguous legacy capture separately.
  - **When** a source grant is narrowed, or the source is reset or deleted while preparing or after settlement. Exercise passive lifecycle events separately.
  - **Then** an unentitled request, absent source and stale link expose no protected details, including after restart. Pending material is removed or rendered unavailable immediately and cleaned up through the source lifecycle. Temporary, blocked, ambiguous and internal records, hidden provider content, recovery summaries and earlier review artifacts are excluded before the call. Exit, eviction, midnight with Dreaming off, reset, archival and deletion trigger no handoff model calls.
- **S07 [OC01,OC02,OC03] [runtime] The browser returns to the citation that opened the original**
  - **Given** the operator has opened the handoff in Launch planning.
  - **When** they use the keyboard to open the Thursday original and return, then open the eligible private set from the summary. Repeat after access to a source changes.
  - **Then** the return restores focus to the Thursday citation, the review entry points to the same set, and an unavailable source shows a focused notice without its contents or a stale action.

## Structural Criteria

- **SC01 [runtime]** The shared findings contract accepts one conversation lifetime, its resolved audience and an explicit authorized range. The host owns source identities and versions, actual coverage, comparison scope, limits and last reviewed eligible completion. Captures duplicating an original do not add input. Recheck all supplied originals and the effective audience before settling results. The settlement boundary can persist a review (including source-only or unresolved notes) or validated empty result alongside S15's progress update. It keeps earlier rereads and the last reviewed position distinct from that cursor.
- **SC02 [runtime]** Review content never enters ordinary chat search, recall, workspace files, published results, named MCP, job history or general notifications. Runtime extraction inherits no broader prompt memory and never persists a second transcript of its inputs or output.
- **SC03** The conversation guide, architecture flow and prompt inventory match the shipped handoff and its source boundary.

## Scope & Boundaries

### Work Areas

- Authenticated Session summary and exact-original actions in the chat UI and native channels.
- Tool-free findings, bounded corpus comparison, source-scoped review storage and cleanup.
- Handoff guide, conversation and memory architecture, figure and prompt inventory.

### What We're NOT Doing

- S15 adds scheduled and manual job triggers and installs the scheduled cursor. S16 provides the Memory Reviews list, rejection and approval actions, base and completion checks at apply. This story supplies the shared set, including the lookup on rejection that S16 will write.
- S17 reverses accepted changes. S18 owns the separate authenticated publication preview and confirmation. A summary is never an approval, including after an explicit human request.

## Architecture Decision

**Approach**: Extend existing authenticated conversation actions, source lookup, tool-free recovery execution and bounded corpus snapshot, with a private review record keyed to the source lifetime and destination.

**Why this over the floor**: A normal assistant reply has no private retention boundary or durable proposal to share with Dreaming. A9 and D2–D3 require source-bound notes outside chat and one reusable private set.

## Constraints & Gotchas

- Web `conversation_search_command_routes.dart#registerConversationSearchCommandRoutes` checks operator access. Channel actions must resolve the loaded row, sender and original destination through their own ingress. Never reuse the owner-only search target as a channel credential. Use S08's scoped original lookup on every open and S02's route again at delivery.
- `harness_wiring.dart` persists the normal logical-agent request. Reuse S11's tool-free, bounded execution seam without that durable transcript. ADR-031 distinguishes Claude's typed payload from Codex's schema-constrained reply. A worker able to deny only MCP calls cannot enforce a tool-free evidence turn.
- The private set uses the corpus principal and matching audience from S07. `memory_corpus_service.dart#MemoryCorpusService.curationSnapshot` supplies the bounded comparison and current base. Never revisit a broader corpus to resolve a missing earlier reference.

## Implementation Plan

### Implementation Tasks

- **TI01** Session summary is reachable through authenticated web and channel actions.
  - **Verify**: `packages/dartclaw_runtime/test/integration/session_summary_integration_test.dart#opens the exact original from the authorized conversation` – run authenticated HTTP and native ingress with recording transports. Inspect handoff fields, conversation and message IDs, same-thread delivery and all refusals from S01–S02. Inspect unchanged canonical stores.
  - **SATISFIES**: S01, S02
- **TI02** One bounded findings service supplies original evidence and typed findings.
  - **Verify**: `packages/dartclaw_runtime/test/integration/session_summary_integration_test.dart#validates bounded authorized findings once` – drive both provider output shapes through the real schema boundary. Record source versions, retained coverage, counted rereads, tool denial, input exclusions, model requests, failure and retry states and unchanged stores. Include two coalesced originals from one sender. Open each citation to its own original and verify one answer and one completion position. Verify the supported and unresolved correction in S03 plus S05's failure matrix.
  - **SATISFIES**: S03, S05, SC01
- **TI03** One private review identity survives repeated preparation and restart.
  - **Verify**: `packages/dartclaw_runtime/test/integration/session_summary_integration_test.dart#reuses one private review across overlapping preparation and restart` – race both shared-service entry modes over real storage and inspect the whole set, source versions, base and reviewed position. Exercise the review state's rejected disposition through its storage owner and assert that only a scheduled settlement can include a progress update.
  - **SATISFIES**: S04, SC01
- **TI04** Review access and retirement follow their source across all read surfaces.
  - **Verify**: `packages/dartclaw_runtime/test/integration/session_summary_integration_test.dart#retires review evidence and keeps it outside recall` – delay the provider across revocation of a supplied uncited original, then exercise source reset, deletion, restart and forged opens. Search for a distinct generated marker through current and global chat search, memory, journal and curation inputs, workspace inspection, shared research and named MCP. Inspect run history and notifications and count calls on passive events.
  - **SATISFIES**: S06, SC01, SC02
- **TI05** Browser navigation preserves the handoff context.
  - **Verify**: `cmd: dart test --run-skipped -t integration packages/dartclaw_runtime/test/integration/htmx4_browser_test.dart --plain-name "Session summary restores focus to its original citation"` – use the served chat with a deterministic findings turn. Check the original target, focus, review identity and unavailable state after source revocation.
  - **SATISFIES**: S07
- **TI06** Docs and figure show who can obtain and keep a handoff.
  - **Verify**: `inspect: dev/architecture/system-architecture.md:290` – compare the conversation handoff flow and linked figure, operator and channel guides and `dev/architecture/PROMPT-SURFACES.md` with the authorized sources, non-chat persistence and separate decision entry in the tests.
  - **SATISFIES**: SC03
