# Private memory audiences

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S07

## Feature Overview and Goal

**Intent**: Participants can keep using thread context and authorized memory without making private material available to other conversations through shared agent infrastructure.

**Expected Outcomes**

- [OC01] Effective conversation audience governs private input, recall and capture even when several conversations use one agent.
- [OC02] Only an authorized excerpt crosses from private to shared use.
- [OC03] Upgrading preserves inspection and previously approved knowledge while removing unsafe automatic recall.
- [OC04] Temporary conversations leave no durable source for recall or capture.

## Required Context

- `docs/specs/0.31/prd.md#executive-summary` — migration and preservation.
- `docs/specs/0.31/prd.md#a5-keep-memory-within-its-audience` — private scope, channels and inspection.
- `docs/specs/0.31/prd.md#a7-measure-the-right-conversation-and-account-for-capture` — audience and eligibility at capture.
- `dev/adrs/071-channel-development-access.md#decision` — execution admission, mounts and independent MCP authority.

## Acceptance Scenarios

- **S01 [OC01] [runtime] One agent serves a DM and two groups with separate access**
  - **Given** one named agent serves a private DM and groups with different domain sets. The owner workspace, each conversation and the agent's previous observations contain distinct markers. Shared knowledge contains public, labelled and unlabelled records.
  - **When** people with the same display name, including two senders under `per-member`, ask in those conversations and request delegated work. Grant development only on a row with domains omitted. Use isolated chat for empty and labelled domain lists. Narrow and remove a row in separate restart cases.
  - **Then** prompt inputs, eligible replay, memory tools, research candidates and automatic writes contain only authorized material. Per-member routing keeps the same group Reader. The admitted step retains its actual sender and target authority. Both filtered rows refuse development work before launch. Omitted domains retain unfiltered shared reads for a loaded row, empty admits public only, and labelled admits public plus matching labels. An unresolved row cannot read as owner. An authorized owner can still inspect personal memory.
- **S02 [OC01] [runtime] Threads sharing a group row cannot capture into each other's memory**
  - **Given** A and B share a row, named agent and workspace. There is no equally restricted corpus destination for A’s conversation evidence. External feeds are off. A has a completed private exchange plus pending and blocked turns.
  - **When** A compacts, journal and curation run, A resets and B and the replacement ask about A’s marker.
  - **Then** automatic capture skips the broader destination. None of A's markers enters observations, journal or curation input, memory results, instructions or research candidates for B or the replacement. The retained original in A remains available to an authorized inspector.
- **S03 [OC01,OC02] [runtime] A sender's document remains private in a shared thread**
  - **Given** one sender can access a private document outside a shared thread. The thread runs in an admitted environment without a direct mount for that source. Its approved excerpt and the surrounding unapproved text have distinct markers.
  - **When** the sender asks for the document in that thread, another participant asks for an unquoted paragraph after compaction, and the sender separately shares the approved excerpt through an authorized existing publication path. Narrow the grant between turns and repeat with fresh input and a continuity candidate.
  - **Then** the private text never reaches shared provider input, tool results or eligible retained context. Unsafe continuity cannot run with those inputs. Only the approved excerpt is retrievable in the shared audience. The rest and its private link remain unavailable.
- **S04 [OC01] [runtime] Web capture follows the admitted request**
  - **Given** an eligible owner request A uses a tool and a later request B is stored while A is active.
  - **When** A completes and logs its observation.
  - **Then** the log and its provenance refer to A's admitted original and outcome, with no B marker. An eligible owner capture still reaches the owner corpus.
- **S05 [OC03] [runtime] Legacy automatic derivatives stay out of reuse after rebuild**
  - **Given** a populated 0.30 workspace has ambiguous daily logs, pre-compaction observations and identifiable automatic derivatives next to approved private and shared entries.
  - **When** the host upgrades, restarts and rebuilds memory search.
  - **Then** authorized inspection retains those legacy sources. Their contents remain unavailable in sibling instructions, memory search and direct locator reads, research, journal and curation. The same source admission denies the legacy material to Dreaming. Approved entries retain their original permissions and remain usable.
- **S06 [OC04] [runtime] Temporary capture never crosses into durable storage**
  - **Given** a temporary conversation uses tools and supplies a marker in a successful exchange.
  - **When** automatic capture and tool writes are attempted and the host ends the conversation and restarts.
  - **Then** no transcript, observation, recovery artifact or lexical or vector search projection retains the marker.

## Structural Criteria

- **SC01 [runtime]** The resolved audience takes authenticated conversation and turn provenance as input independently of Reader and workspace principal. Prompt, MCP, capture and downstream source admission reuse it. Ambiguity provides no private corpus access.
- **SC02** Guide and architecture describe automatic capture, legacy inspection, shared DM scopes, unsupported unbound groups and `per-member` reply visibility. They distinguish actual host file access from mediated tools and explain that already delivered channel messages remain visible under platform rules.

## Scope & Boundaries

### Work Areas

- Effective turn input, workspace memory resolution, research scope and capture.
- Daily logs, pre-compaction observations, journal, curation and derived memory projection.
- Temporary retention and legacy inspection, user guidance and the data model.

### Exclusions

- S06 owns work-tool access and control actions. S09 owns provider resume or rebuild using this story’s effective scope. S10 owns compaction correlation, bounds and capture outcomes.
- S08 owns conversation index and retention behavior. S11 proves its recovery producer refuses temporary sources. S14 proves its findings producer refuses ambiguous legacy material. Both use this story’s source decision. S18 owns the separate handoff publication confirmation.

## Architecture Decision

**Approach**: Extend existing workspace memory resolution with the current conversation and trusted turn facts, reuse the loaded Reader for shared sources and reuse the conversation’s eligible originals and retention at capture.

## Constraints & Gotchas

- `storage_wiring.dart#StorageWiring.memoryContextForCaller` identifies the pinned corpus. `KnowledgeReadAuthority.restrictedOwnerMemoryReader` currently checks only owner memory. Migrate the callers of the old eligibility check, including the independent `context_research` scope selection in `service_wiring_mcp_tools.dart` and both prompt strategies in `turn_runner_execution.dart`.
- `turn_runner_memory.dart#_appendDailyLog` can fall back to the owner file when a resolver returns null. A refused write must remain refused. Compaction currently reads a raw tail. S03 supplies admitted IDs and completion eligibility.

## Implementation Plan

### Implementation Tasks

- **TI01** Private access is evaluated at the real turn, MCP and research boundaries.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_memory_audience_test.dart#preserves the audience across channel readers and delegation` — assert the marker matrix on recorded provider frames, tool calls, research input and persisted rows for S01, including the owner control and restarted narrowed configuration.
  - **SATISFIES**: S01, SC01
- **TI02** Compaction and scheduled memory jobs preserve the source audience.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_memory_audience_test.dart#keeps capture within a conversation audience` — drive the hook, existing scheduler job registrations and reset. Inspect resulting corpus bytes, job input, retrieval and next-turn frames for both destinations in S02.
  - **SATISFIES**: S02, SC01
- **TI03** Shared input respects source authorization and explicit excerpt publication.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_memory_audience_test.dart#keeps the document private and shares only the approved excerpt` — drive ordinary turns and the existing authorized write, then record provider input, tool results, eligible replay and shared retrieval for S03. Prove a blocked prior source cannot be offered as a reusable context.
  - **SATISFIES**: S03, SC01
- **TI04** Web logs bind the completed attempt and durable retention rules apply at every current sink.
  - **Verify**: `packages/dartclaw_runtime/test/turn_prompt_memory_test.dart#captures only the admitted durable request` — interleave A/B, check the persisted A source identity and absence of B. Drive temporary tool writes, capture and shutdown through the production retention fixture, check recovery-source refusal at the shared boundary and inspect the durable stores and projections after restart.
  - **SATISFIES**: S04, S06
- **TI05** Upgrade preserves authorized inspection while rejecting ambiguous derivatives at every reuse entry.
  - **Verify**: `packages/dartclaw_runtime/test/integration/conversation_memory_audience_test.dart#preserves inspection without restoring ambiguous content on rebuild` — start with 0.30-shaped records and verify both outcomes of S05, including rebuilt lexical and vector projections and refusal by the source eligibility path used by S14.
  - **SATISFIES**: S05, SC01
- **TI06** Operator guidance and data-flow documentation reflect the implemented access rule.
  - **Verify**: `inspect: dev/architecture/data-model.md:280` — compare the memory section, the derived search projections figure and `docs/guide/context-engine.md` against SC02 and the migration's actual inspection and recovery path.
  - **SATISFIES**: SC02
