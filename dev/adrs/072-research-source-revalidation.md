# ADR-072: Recheck Research Sources Before Returning a Packet

## Status

Accepted 2026-12-15 for 0.31. Amends [ADR-042](042-context-research-synthesis-and-citation-model.md).

## Context

The 0.30 tests for a relabelled wiki page and removed evidence drop the citation but retain the claim as
`unattributed`. A model can also use an uncited source or combine it with a still-valid citation. Its list
of references cannot tell the host which inputs influenced the text.

## Decision

Before `context_research` returns a synthesized packet, recheck the caller's effective reader and private
memory scope. Reauthorize **every candidate supplied to synthesis**, including uncited candidates, against
its current source of record. Check that the supplied version still matches. A new page at the same path
cannot support an answer derived from the old page.

If any supplied source has disappeared, changed, lost authorization or cannot be verified, withhold the
entire packet. Return a generic tool error without generated text, source details, links or packet metrics.
Keep internal usage accounting. Do not retry automatically.

When all supplied inputs pass, retain ADR-042's citation rules. Ignore references outside the supplied set.
A statement with no supported reference remains `unattributed`. A malformed reply still fails. A retrieval
layer that failed or was withheld **before** synthesis keeps its existing diagnostics.

The last check of the underlying sources is at the tool's return. At delivery, verify the current recipient,
thread and authority over the work before starting a reply stream or posting a delayed notification. Refuse
an unauthorized delivery without redirecting it. Reauthorize each DartClaw source link when opened.

## Consequences

One changed input can discard a useful answer and the model call still costs tokens. The check is bounded by
the actual synthesis input, currently up to 24 combined memory, wiki and graph candidates plus 8 evidence
candidates by default.

The checks do not form an atomic snapshot. A source can change after it was checked. DartClaw does not
watch sources through streaming or trace their influence through later notifications. The synthesis
provider has already received the input. A returned tool result and bytes already sent to a channel cannot
be recalled. A later source change alone does not cancel delivery to a still-authorized audience.

**Reversal** is a two-way door. A stronger delivery guarantee would require tracking source dependencies
beyond the tool call and revisiting when replies can stream.

## Alternatives Considered

1. **Floor option – recheck cited locators only.** Dropping a citation or its statement can still expose
   a revoked source through other text. Locator existence also misses replacement.
2. **Retrieve and synthesize again.** A second paid call adds latency and can race another change.
3. **Monitor every source until delivery.** This adds state across turns and queued work without a way to
   retract bytes already sent.

## Implementation Notes

Extend the existing scope resolver, `KnowledgeReadAuthority` and `LiveCitationSourceResolver`. Carry the
source revision or a content fingerprint from retrieval for this call only. Reuse verified results for
citations and mint links only after the whole set passes. No answer cache or version store.

Update the two 0.30 expectations. Exercise an uncited revoked input alongside a valid citation, a replaced
page, a changed reader and an unsupported citation with unchanged inputs. Test source changes on both
sides of tool return, then remove the recipient's access before a delayed post.

## Project Compliance

[Product](../state/PRODUCT.md#deciding) rules 2 and 4 protect the reader without an extra model call.
[ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) leaves source checks with the host.
The host never infers provenance from generated prose.

## References

- [Packet assembly](../../packages/dartclaw_runtime/lib/src/mcp/context_research_tool.dart)
  and [live citation resolution](../../packages/dartclaw_runtime/lib/src/mcp/live_citation_source_resolver.dart)
- [Wiki and unsupported citation tests](../../packages/dartclaw_runtime/test/mcp/context_research_tool_test.dart)
  and [evidence removal test](../../packages/dartclaw_runtime/test/mcp/context_research_evidence_cases.dart)
