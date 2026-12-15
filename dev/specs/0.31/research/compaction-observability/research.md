# Compaction observability

## December 2026 protocol check

On 2026-12-15, Claude Code **2.1.346** returned [PostCompact](https://code.claude.com/docs/en/hooks#postcompact) over the existing stream-json control protocol. A file hook or HTTP sidecar is unnecessary on this version. DartClaw at `5fae73cf8` registers `PreCompact` alone for compaction. Its [event comment](../../../../../packages/dartclaw_core/lib/src/events/compaction_events.dart) reflects the older capability.

**Reproduction.** Run the real CLI in print mode with stream-json input/output, verbose and partial events, isolated config and home, no session persistence or tools, against a loopback Messages stub. Register `PreCompact` and `PostCompact` with distinct `hookCallbackIds` in `initialize`. Acknowledge both callbacks. Send a synthetic first turn. Return a known marker in the stub's summary. Run twice in fresh processes.

| Follow-up | Observed on stdout |
|---|---|
| Send `/compact` | `PreCompact`, then `PostCompact` with the marker in `input.compact_summary`, then `system/compact_boundary` with `compact_metadata: {"trigger":"manual","pre_tokens":3520,"post_tokens":394}` (selected fields). |
| Report 997,000 input tokens on turn one, then send an ordinary follow-up with a supplied UUID | Same callbacks and marker, trigger `auto`, 997,024 pre and 454 post tokens. The follow-up UUID appeared in `compact_metadata.preserved_messages`. |

Feeding the reduced manual frame to [parseJsonlLine](../../../../../packages/dartclaw_core/lib/src/harness/claude_protocol.dart) produced `auto` and null pre-tokens. It reads the outer object. Keep the legacy flat fixture and add the nested case. Correlate callbacks and boundaries before drawing conclusions about coverage. The probe verifies transport only. Usage and answers were synthetic. A preserved UUID alone cannot establish that the summary represents exactly the eligible earlier turns or excludes private tool results.

**Codex CLI 0.177.4.** In the default schema from `codex app-server generate-json-schema`, the [App Server](https://developers.openai.com/codex/app-server/) item `contextCompaction` has only `type` and `id`. It can confirm an event. It supplies no reusable summary. A compatible live thread can still use native context. Durable resume requires a resumable thread. Preserve [ADR-016](../../../../adrs/016-multi-provider-harness-architecture.md) and its ephemeral default.
