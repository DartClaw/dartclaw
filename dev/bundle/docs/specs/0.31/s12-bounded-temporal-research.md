# Bounded temporal research

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S12

## Feature Overview and Goal

**Intent**: A team member can find the published decision that applies now, see the earlier decision in context, and tell how much of the available evidence the answer covers.

**Expected Outcomes**

- [OC01] Research finds published decisions by name in a natural question within a fixed graph retrieval budget.
- [OC02] The calling reader sees only authorized facts and can distinguish current, historical and conflicting evidence.
- [OC03] Research reports incomplete retrieval and output limits without exposing hidden matches or carrying an old answer forward.

## Required Context

- `docs/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – temporal retrieval, caller scope, feed evidence and packet behavior.
- `docs/specs/0.31/prd.md#findings-on-5fae73cf8` – Unicode miss and database call baseline.
- `docs/research/team-context-2026-12/research.md#local-checks-and-acceptance` – reproductions and measurement boundaries.
- `dev/adrs/042-context-research-synthesis-and-citation-model.md` – research scope, candidate roles and synthesis contract.
- `dev/adrs/072-research-source-revalidation.md` – existing packet diagnostics remain when a layer fails or is withheld before synthesis.

## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] A question finds the visible decision under history and ranking pressure**
  - **Given** `eng` can read Öresund and Northern Platform facts. Older versions fill the history budget and better-scoring matches belong to a hidden reader.
  - **When** an `eng` caller asks “Vad gäller för Öresund?” or “What did Northern Platform decide?”.
  - **Then** synthesis receives the visible current fact for each question once, with its published identity. No hidden name, value, locator, link or count reaches synthesis or the response. The historical candidates fit the remaining graph quota.
- **S02 [OC02,OC03] [runtime] A repeated query reflects a published correction**
  - **Given** an authorized writer uses the existing graph write tools to publish Monday, then invalidates it and publishes Thursday with the Wednesday dependency. The old fact carries its original validity range and time of invalidation. The source conversation has a retained recovery summary.
  - **When** another thread and an `eng` named MCP client research the same question before and after the correction and ask what held on the earlier date. The client also calls `kg_query` with and without a pre-correction `as_of` and calls `kg_timeline`.
  - **Then** the current lookup returns Thursday after correction, the earlier lookup returns Monday, and the timeline preserves both. The new synthesis receives their actual validity and invalidation data and cites the right fact for each period. A disallowed reader sees neither fact. Neither surface discloses the graph's private source field or exposes a private DM, unpublished discussion or recovery summary through shared retrieval.
- **S03 [OC02] [runtime] The named profile admits exactly three tools**
  - **Given** a named MCP client with a loaded `eng` reader.
  - **When** it lists and calls tools through authenticated MCP, including direct requests for conversation lookup, private memory, recovery summaries and writes.
  - **Then** discovery contains exactly `context_research`, `kg_query` and `kg_timeline`. Each works within that reader's scope. Excluded direct calls are indistinguishable from an unknown tool.
- **S04 [OC02] [runtime] A later Slack proposal stays distinct from a published decision**
  - **Given** a thread contains an unconfirmed proposal. The existing Slack feed can import that channel into `eng`. A stale wiki statement and the confirmed graph fact have different dates.
  - **When** an `eng` reader researches with the feed off before publication, then with the feed on alongside the published fact and wiki statement.
  - **Then** ordinary conversation indexing alone supplies no shared evidence. On import, the Slack proposal reaches authorized synthesis with its original author, external URL and time as third-party evidence. A disallowed reader receives none of it. The cited answer identifies the conflicting dated evidence alongside the confirmed fact. Recency supplies no authority to replace that fact.
- **S05 [OC03] [runtime] Hidden-only and missing results look the same**
  - **Given** identical scoped calls over an empty corpus and over matching material visible only to another reader.
  - **When** the caller runs `context_research`.
  - **Then** both return the same response, including packet diagnostics and caller-visible metrics, and neither starts synthesis.
- **S06 [OC02,OC03] [runtime] Partial results preserve their limits and citations**
  - **Given** separate calls with a retrieval layer failure, admitted evidence on a provider that cannot turn off work tools, and a synthesis response that exceeds its output budget.
  - **When** research assembles the packet.
  - **Then** the existing degradation, withholding or truncation diagnostic survives, including when no source is left. An incomplete result cannot claim a complete absence. Withheld evidence never reaches the provider. Healthy sources remain usable. Truncation retains the cited sources of the surviving statements and drops sources used only by removed text. A statement unsupported by its own supplied citation remains unattributed.

## Structural Criteria

- **SC01 [runtime]** The database enforces a fixed graph read budget before synthesis and bounds the current and historical rows it returns. Apply reader filters before ranking or limiting. The two 499-character repros and a short query share the same ceiling.
- **SC02** The public guide explains how to read temporal and partial results, and that Slack's append feed can retain an earlier version after edit or deletion. The research architecture and prompt inventory describe the bounded input and its source types.

## Scope & Boundaries

### Work Areas

- Graph retrieval in `TemporalKnowledgeGraphService` through `KnowledgeReadAuthority`.
- Temporal and attributed evidence in the existing research synthesis input and MCP profile.
- Context Engine and Slack guides, research architecture and prompt inventory.

### What We're NOT Doing

- Keep exact-entity query and timeline semantics. The new budget applies to graph candidates for research.
- Story S13 handles source changes during synthesis, source opens and link delivery. Story S18 handles explicit publication and the dependent action in a fresh thread.

## Architecture Decision

**Approach**: Replace phrase-by-phrase reads with bounded matching in the existing graph service. Use its entity normalization and temporal fields and the read authority's label filter. Pass current and historical candidates to the existing synthesizer with their dates and provenance.

ASSUMPTION: Allow at most two graph retrieval statements, one for current and one for historical matches – revisit only if a measured constraint requires another fixed ceiling while preserving visibility and row bounds.

## Implementation Plan

### Implementation Tasks

- **TI01** Research sends one bounded graph request through the reader seam.
  - Replace `context_research_tool.dart#_kgEntities` and its consumer in `knowledge_read_authority.dart#_researchFacts`. Reuse `known_systems.dart#normalizeKnowledgeEntity` without splitting names into ASCII terms. Keep a current allocation independent of history.
  - **Verify**: `cmd: dart test --run-skipped -t integration packages/dartclaw_runtime/test/integration/temporal_research_postgres_live_test.dart --plain-name "bounds graph reads before synthesis and finds admitted entities"` – on disposable PostgreSQL, count calls and returned rows at the backend for short, repeated and distinct inputs. Inspect the captured candidates and reply with hidden and historical fixtures.
  - **SATISFIES**: S01, SC01
- **TI02** Published corrections retain temporal meaning across direct reads and research.
  - Extend the existing synthesis request and prompt. Preserve the difference between a fact's effective period, its invalidation time and an evidence record's source time. Use the canonical fact fields and published identities without passing their private source field.
  - **Verify**: `cmd: dart test --run-skipped -t integration packages/dartclaw_runtime/test/integration/temporal_research_postgres_live_test.dart --plain-name "reads and cites the published decision at both points in time"` – use the production writer, record fresh synthesis inputs before and after correction, and inspect current, historical and forbidden results from both caller paths.
  - **SATISFIES**: S02
- **TI03** Named clients keep the exact discovery and direct-call boundary.
  - Reuse the production profile wiring tested by `context_engine_profile_test.dart`.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/context_engine_profile_test.dart#exposes exactly the temporal research profile to named clients` – compare discovery and success for all three tools and direct refusals against an unknown call.
  - **SATISFIES**: S03
- **TI04** The research input keeps published facts and Slack evidence distinct.
  - Extend the existing evidence projection if necessary to carry the stored source time. Use the feed and inbox path in `slack_history_feed_postgres_live_test.dart` with a recording Slack transport.
  - **Verify**: `cmd: dart test --run-skipped -t integration packages/dartclaw_runtime/test/integration/slack_history_feed_postgres_live_test.dart --plain-name "research preserves dated Slack evidence separately from published facts"` – compare the supplied dates, roles, attribution and citations with feed disabled and enabled for the admitted and hidden readers.
  - **SATISFIES**: S04
- **TI05** Scoped empty responses and packet diagnostics stay distinct.
  - Align the MCP tool description with the packet diagnostics so a result with zero admitted candidates and failed or withheld layers cannot imply that the missing layer found nothing.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/context_research_tool_test.dart#separates scoped empty answers from incomplete research` – compare both empty responses and call counts. Assert failure and withholding with and without healthy candidates, then check truncation and statement-specific citations through the real packet builder.
  - **SATISFIES**: S05, S06
- **TI06** Research documentation matches the shipped input and packet.
  - **Verify**: `inspect: docs/guide/context-engine.md:65` – compare the guide and Slack's History Feed section with the retrieval seam, public time and diagnostic behavior, architecture and prompt inventory.
  - **SATISFIES**: SC02
