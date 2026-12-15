# Research revalidation and sharing

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S13

## Feature Overview and Goal

**Intent**: A reader can use cited research without receiving a packet derived from inputs that fail the return-time check or a link that carries another audience’s access.

**Expected Outcomes**

- [OC01] Research returns a safe packet or a generic failure when the reader or a supplied source changes during synthesis.
- [OC02] Every source open and host-mediated share respects current access, including for links handled outside the citation list.
- [OC03] A streamed reply or delayed notification reaches only its currently authorized destination.

## Required Context

- `docs/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – packet diagnostics, source access and the delivery boundary.
- `docs/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – Reader and private scope across turn paths.
- `dev/adrs/042-context-research-synthesis-and-citation-model.md#amendment-031--source-revalidation` – retained citation contract and amendment.
- `dev/adrs/072-research-source-revalidation.md#decision` – exact return and delivery checks.

## Acceptance Scenarios

- **S01 [OC01] [runtime] A changed input withholds the entire packet**
  - **Given** a tool-free synthesizer receives an authorized input with a distinct marker and a second valid citation, then pauses before returning a statement influenced by the marked input.
  - **When** the marked input changes before the model returns. Exercise wiki relabelling and same-locator replacement, evidence removal, fact invalidation, private memory revision and scope change, Reader change and an unverifiable source. Vary whether the marked input was cited.
  - **Then** the tool returns the same generic application error in each case. Its body contains no generated text, marker, source identity, link or packet metrics. No link is minted and no synthesis retry runs. Internal usage accounts for the original synthesis once.
- **S02 [OC01] [runtime] Research keeps attribution and retrieval diagnostics on safe inputs**
  - **Given** supplied inputs keep their scope and versions. In separate cases the reply cites an unsupplied identity, two claims have different sources, a layer fails during retrieval, evidence is withheld from a tool-capable synthesizer, or output exceeds the packet budget.
  - **When** the reader asks the question again after an authorized correction and also runs an absent query and a hidden-only query.
  - **Then** the repeated question synthesizes fresh evidence. Unsupported references leave their statements `unattributed`. Surviving claims keep their own citations after truncation. Pre-synthesis failures and withholds keep their diagnostics. Absent and hidden-only produce identical responses with zero synthesis calls. Malformed synthesis fails as before.
- **S03 [OC02] [runtime] A signed source link acts as its issuing reader on every open**
  - **Given** a named reader received links to a wiki page and a published graph fact whose original conversation was private.
  - **When** the links are opened before and after independent wiki relabelling, wiki deletion, expiry and restart without the issuing reader. Correct the graph decision through its existing authority and delete the original conversation separately.
  - **Then** the endpoint serves only currently permitted published records. Revoked opens get the common unavailable response. Fresh research can cite the corrected fact as current. An authorized historical view can still show the old fact as invalidated. Erasing the conversation alone leaves the publication intact, and no response exposes the private transcript or stored source locator.
- **S04 [OC02] [runtime] Sharing a citation cannot transfer broader bearer access**
  - **Given** the host is about to share a copied owner source link and a structured wiki or graph citation into a conversation with a narrower Reader. Include a still-authorized same-reader link and an external evidence URL.
  - **When** it prepares the outbound reply or work notice.
  - **Then** it withholds the broader bearer in generated text and structured citations. Any replacement link opens only as the destination Reader after its own source check. Authorized same-reader links continue to open and the evidence URL remains an external citation. No refusal repeats the bearer.
- **S05 [OC03] [runtime] Source revalidation ends at tool return and destination checks still govern delivery**
  - **Given** research has returned a valid packet and the originating threaded reply stream or delayed work post has yet to start.
  - **When** a source alone changes, or the recipient, admitted thread or associated work authority is lost before delivery.
  - **Then** source change alone permits delivery to an authorized destination, with separate reauthorization on source open. Lost destination authority stops the stream before its first content byte or prevents the post. No refusal redirects to another route. Already returned results and bytes already sent remain outside recall.

## Structural Criteria

- **SC01 [runtime]** The existing read and scope authorities recheck only the bounded candidates actually supplied, up to 24 combined wiki, graph and memory plus 8 evidence by default. Each candidate carries an in-call version pinned to its supplied content and citation-relevant fields. Citation assembly reuses verified results. No answer cache or persisted version store participates.
- **SC02** The Context Engine guide and source-link architecture describe tool return, destination authorization, source opens and independent forwarding of bearer links.

## Scope & Boundaries

### Work Areas

- Research retrieval, scope resolution, canonical source checks and citation packet assembly.
- Source-link open and host-managed delivery of generated text and citations.
- Operator guide, security architecture and changelog.

### What We're NOT Doing

- Graph matching and named-client tool exposure belong to S12. Authenticated publication belongs to S18.
- S02 and S06 own channel and work routing. This story checks their delivery boundary with returned research and filters bearer links there.
- ADR-072 sets the end of source checking. It leaves continuous source monitoring and downstream influence tracking out of scope.

## Architecture Decision

**Approach**: Extend `KnowledgeReadAuthority` and `LiveCitationSourceResolver` to verify every supplied version before citation assembly, then reuse the existing link authority and destination admission at handoff.

## Constraints & Gotchas

- `ContextResearchTool._packetFromSynthesis` currently resolves just cited identities. Its existing relabelled wiki and removed-evidence cases preserve the claim. Update those assertions for ADR-072. A shortened excerpt, locator alone or a fresh lookup attached after synthesis cannot establish the supplied version.
- Resolve the active Reader and private scope through the same production wiring used before synthesis. A stored caller object or stale search hit cannot establish current authorization. Distinguish an unavailable source from an authorized historical fact.
- Check the app’s actual source-link target using its existing token validation. Exercise the outgoing platform payload after formatting, including rendered link targets. Treat external evidence URLs under the existing evidence contract.

## Implementation Plan

### Implementation Tasks

- **TI01** Synthesis completion uses one verified set of the inputs it actually received.
  - Extend `context_research_tool.dart#ContextResearchTool.callWithContext`, `live_citation_source_resolver.dart#LiveCitationSourceResolver` and the existing scope resolution in `service_wiring_mcp_tools.dart`.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/context_research_tool_test.dart#withholds the packet when any supplied input fails revalidation` – pause synthesis behind the existing seam, mutate canonical records and live scope, then assert the generic result, accounting and zero link minting. On the healthy path record the canonical checks and compare their identities to the exact supplied set at the cap. Update the removed-evidence case to assert the same failure.
  - **SATISFIES**: S01, SC01
- **TI02** Successful assembly retains supported attribution and diagnostics.
  - **Verify**: `packages/dartclaw_runtime/test/mcp/context_research_tool_test.dart#preserves attribution and diagnostics for verified inputs` – assert the complete responses and call counts in S02, including the source list after output truncation and the changed version supplied on a repeated query.
  - **SATISFIES**: S02
- **TI03** Published links reopen under the loaded issuing Reader.
  - **Verify**: `packages/dartclaw_runtime/test/web/knowledge_source_route_test.dart#reauthorizes published links across source changes and reader restart` – mint through research, open through `web_routes.dart` and reload the runtime with the changed Reader. Assert rendered source fields, matched refusal bodies and absence of transcript provenance.
  - **SATISFIES**: S03
- **TI04** Research delivery preserves both authorization boundaries.
  - Exercise actual reply and work delivery with recording transports. Use S02 and S06’s authorization seams to establish the destination Reader for link decisions.
  - **Verify**: `packages/dartclaw_runtime/test/integration/research_delivery_integration_test.dart#applies source link and route checks before delivery` – compare actual text, citation targets, first stream content and delayed posts for S04 and S05. Inspect all recorded destinations for redirection.
  - **SATISFIES**: S04, S05
- **TI05** Public documentation records how research and link authorization interact.
  - **Verify**: `inspect: dev/architecture/security-architecture.md:485` – compare Source Links with `docs/guide/context-engine.md`, `CHANGELOG.md` and ADR-072. Describe what has already left the host at synthesis, tool return and delivery, and what an independent recipient can forward.
  - **SATISFIES**: SC02
