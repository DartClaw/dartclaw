# Compaction Observability — Cross-Harness Research

> **Date:** 2026-03-28
> **Status:** Updated 2026-12-15 for 0.31. The December probe supersedes the March conclusions on Claude JSONL availability and boundary fields. Sections 1–9 describe the March baseline.
> **Related:** [LCM research](../lossless-context-management/research.md), [Alternative agent harnesses](../alternative-agent-harnesses/research.md)

---

## December 2026 protocol check

On 2026-12-15, Claude Code **2.1.346** returned [PostCompact](https://code.claude.com/docs/en/hooks#postcompact) over the existing stream-json control protocol. A file hook or HTTP sidecar is unnecessary on this version. DartClaw at `5fae73cf8` registers `PreCompact` alone for compaction. Its [event comment](../../../../dartclaw-public/packages/dartclaw_core/lib/src/events/compaction_events.dart) and §2.3 below reflect the older capability.

**Reproduction.** Run the real CLI in print mode with stream-json input/output, verbose and partial events, isolated config and home, no session persistence or tools, against a loopback Messages stub. Register `PreCompact` and `PostCompact` with distinct `hookCallbackIds` in `initialize`. Acknowledge both callbacks. Send a synthetic first turn. Return a known marker in the stub's summary. Run twice in fresh processes.

| Follow-up | Observed on stdout |
|---|---|
| Send `/compact` | `PreCompact`, then `PostCompact` with the marker in `input.compact_summary`, then `system/compact_boundary` with `compact_metadata: {"trigger":"manual","pre_tokens":3520,"post_tokens":394}` (selected fields). |
| Report 997,000 input tokens on turn one, then send an ordinary follow-up with a supplied UUID | Same callbacks and marker, trigger `auto`, 997,024 pre and 454 post tokens. The follow-up UUID appeared in `compact_metadata.preserved_messages`. |

Feeding the reduced manual frame to [parseJsonlLine](../../../../dartclaw-public/packages/dartclaw_core/lib/src/harness/claude_protocol.dart) produced `auto` and null pre-tokens. It reads the outer object. Keep the legacy flat fixture and add the nested case. Correlate callbacks and boundaries before drawing conclusions about coverage. The probe verifies transport only. Usage and answers were synthetic. A preserved UUID alone cannot establish that the summary represents exactly the eligible earlier turns or excludes private tool results.

**Codex CLI 0.177.4.** In the default schema from `codex app-server generate-json-schema`, the [App Server](https://developers.openai.com/codex/app-server/) item `contextCompaction` has only `type` and `id`. It can confirm an event. It supplies no reusable summary. A compatible live thread can still use native context. Durable resume requires a resumable thread. Preserve [ADR-016](../../../../dartclaw-public/dev/adrs/016-multi-provider-harness-architecture.md) and its ephemeral default.

## 1. Motivation

DartClaw's `ContextMonitor` uses a token-count heuristic (`tokens > contextWindow - reserveTokens`) to guess when compaction _might_ happen. This is:

- **Imprecise** — the binary's compaction threshold may differ from DartClaw's estimate
- **Delayed** — the check runs _after_ a turn completes, but compaction may fire _during_ the next turn before a flush can run
- **Incomplete** — no notification when compaction actually occurs, no access to what was preserved
- **Harness-specific** — the heuristic only works for the Claude Code binary; Codex and future harnesses have different mechanisms

This research documents the compaction notification mechanisms available in each harness backend and recommends a unified approach.

---

## 2. Claude Code Harness

### 2.1 Available Hook Types via JSONL `hookCallbackIds`

The Claude Code binary (v2.1.86+) supports 18 hook event types deliverable via the in-process JSONL `hookCallbackIds` mechanism. This is the same protocol DartClaw already uses for `PreToolUse` and `PostToolUse`. The full list:

```
PreToolUse, PostToolUse, PostToolUseFailure,
Notification, UserPromptSubmit, SessionStart, SessionEnd,
Stop, SubagentStart, SubagentStop, PreCompact,
PermissionRequest, Setup, TeammateIdle, TaskCompleted,
ConfigChange, WorktreeCreate, WorktreeRemove
```

DartClaw currently registers only 2 of these 18.

### 2.2 PreCompact (Available via JSONL)

Fires before compaction begins. Non-blocking — DartClaw cannot prevent compaction but can react.

**Payload:**
```json
{
  "hook_event_name": "PreCompact",
  "session_id": "...",
  "transcript_path": "...",
  "cwd": "...",
  "trigger": "manual|auto",
  "custom_instructions": "string|null"
}
```

**Key fields:**
- `trigger` — distinguishes user-initiated `/compact` from auto-compaction
- `custom_instructions` — the compaction instructions that will be sent to the LLM; DartClaw can inject context here via `hookSpecificOutput.additionalContext`
- `transcript_path` — path to the JSONL transcript file on disk

**Registration** (add to `initialize` handshake):
```json
{
  "PreCompact": [{
    "matcher": null,
    "hookCallbackIds": ["hook_pre_compact"],
    "timeout": 10000
  }]
}
```

### 2.3 PostCompact (March 2026 baseline)

> Superseded for Claude Code 2.1.346 by the [December probe](#december-2026-protocol-check).

Fires after compaction completes. Contains the high-value `compact_summary` field.

**Payload:**
```json
{
  "hook_event_name": "PostCompact",
  "session_id": "...",
  "transcript_path": "...",
  "cwd": "...",
  "trigger": "manual|auto",
  "compact_summary": "the generated summary text"
}
```

`PostCompact` is **absent from the Agent SDK's `HookEvent` type** (TypeScript, Python, Go). It was added to the file-based hook system in Claude Code v2.1.76 (March 5, 2026) but has not been wired into the JSONL callback dispatch path.

**Why it matters:** The `compact_summary` field is the only way to observe what the binary chose to preserve during compaction. Without it, DartClaw can know compaction happened but not what survived.

**Workarounds:**
1. **`compact_boundary` system message** — arrives on the stdout stream as `SDKCompactBoundaryMessage` with `subtype: "compact_boundary"`, carrying `trigger` and `pre_tokens`. No summary text, but confirms compaction occurred and reports pre-compaction token count.
2. **HTTP hook sidecar** — write a `PostCompact` hook to `.claude/settings.json` that POSTs to `localhost:<dartclaw-port>/api/hooks/post-compact`. This gives DartClaw the summary at the cost of a file-based configuration dependency.

### 2.4 Other Newly Available Hooks

Several other hook types are now available via `hookCallbackIds` that DartClaw could benefit from:

| Hook | Value for DartClaw |
|------|-------------------|
| `Notification` | Surface binary notifications (permission prompts, idle, auth) to EventBus |
| `SubagentStart` / `SubagentStop` | Track subagent lifecycle for observability; `additionalContext` injection into subagents |
| `Stop` | Deterministic end-of-turn signal |
| `SessionStart` / `SessionEnd` | Session lifecycle tracking |
| `ConfigChange` | React to config file changes during a session |
| `WorktreeCreate` / `WorktreeRemove` | Track worktree lifecycle for multi-project support |

### 2.5 Hooks NOT Available via JSONL (File-Based Only)

These exist in Claude Code's file-based hook system but are not in the SDK's callback dispatch:

- `PostCompact` (v2.1.76)
- `InstructionsLoaded` (v2.1.69)
- `StopFailure` (v2.1.78)
- `CwdChanged` / `FileChanged` (v2.1.83)
- `Elicitation` / `ElicitationResult` (v2.1.76 — SDK has separate `SDKElicitationCompleteMessage`)
- `TaskCreated` (v2.1.84 — status unclear)

---

## 3. Codex Harness

### 3.1 Compaction Architecture

Codex has a two-mode compaction system:

| Mode | When | Mechanism |
|------|------|-----------|
| **Local inline** | Non-OpenAI providers | Runs a summarization turn using a handoff prompt; keeps last 20K tokens of recent user messages + the summary |
| **Remote** | OpenAI provider | Calls `POST /v1/responses/compact`; returns pre-compacted history |

Selection: `should_use_remote_compact_task()` returns `true` when `provider.is_openai()`.

### 3.2 Auto-Compaction Triggers

Two trigger points in `codex-rs/core/src/codex.rs`:

1. **Pre-turn**: Before each turn, if `total_usage_tokens >= auto_compact_limit` → compact with `DoNotInject`
2. **Mid-turn**: After a tool call when `needs_follow_up = true`, if tokens exceed limit → compact with `BeforeLastUserMessage`

The `auto_compact_limit` is model-specific, configurable via `config.model_auto_compact_token_limit`. Default: `i64::MAX` (effectively disabled unless the model sets a specific limit).

**Model-switch compaction**: If the user switches to a smaller-context model, Codex runs compaction using the previous model's parameters first.

### 3.3 Protocol Notifications (Already on DartClaw's Wire)

Codex emits compaction events via `item/started` + `item/completed` with a `contextCompaction` thread item:

```json
// item/started
{
  "threadId": "<thread-id>",
  "turnId": "<turn-id>",
  "item": { "type": "contextCompaction", "id": "<item-id>" }
}

// item/completed
{
  "threadId": "<thread-id>",
  "turnId": "<turn-id>",
  "item": { "type": "contextCompaction", "id": "<item-id>" }
}
```

**Current DartClaw handling:** The `codex_protocol_adapter.dart` receives these events but drops them — `_extractToolUse` returns `null` for unrecognized item types including `contextCompaction`.

**Deprecated**: `thread/compactedNotification` — still emitted for backward compatibility but marked deprecated in favor of the item-based mechanism.

**Manual trigger**: `thread/compact/start` request (client → server). DartClaw could expose this for user-initiated compaction.

### 3.4 Post-Compaction Warning

After every compaction, Codex emits a `WarningEvent`:
> "Heads up: Long threads and multiple compactions can cause the model to be less accurate. Start a new thread when possible to keep threads small and targeted."

This arrives as a `warning` notification — currently not handled by DartClaw's adapter.

### 3.5 Codex Hook System

Codex supports 5 hook event types: `preToolUse`, `postToolUse`, `sessionStart`, `userPromptSubmit`, `stop`. There is **no `preCompact` or `postCompact` hook** — compaction is observable only via the `contextCompaction` item events.

### 3.6 Configuration

Relevant `config.toml` keys:
- `model_auto_compact_token_limit` — token threshold for auto-compaction
- `compact_prompt` — custom summarization prompt override
- `experimental_compact_prompt_file` — file path to custom prompt
- `model_context_window` — override model's context window size

---

## 4. DirectApi Harness (Anthropic Messages API)

### 4.1 Compaction API (`compact_20260112`)

The most significant development since the LCM research (2026-03-15). Anthropic now provides **server-side compaction** directly via the Messages API.

**Beta header:** `compact-2026-01-12`
**Supported models:** Opus 4.6 and Sonnet 4.6 only
**Launched:** February 5, 2026

**How it works:**
1. Include `context_management: { edits: [{ type: "compact_20260112", trigger: { type: "input_tokens", value: N }, pause_after_compaction: true|false, instructions: "..." }] }` in the request
2. When `input_tokens > trigger` (default 150K, minimum 50K), the API generates a summary
3. A `compaction` block is prepended to the response
4. `stop_reason: "compaction"` when `pause_after_compaction: true`
5. On subsequent requests, include the `compaction` block — API drops all prior messages

**Key parameters:**
- `trigger.value` — minimum 50,000 tokens (default 150,000)
- `pause_after_compaction` — pause so the host can inject content before continuing
- `instructions` — **completely replaces** the default summarization prompt

**Default summarization prompt:**
> "You have written a partial transcript for the initial task above. Please write a summary of the transcript. The purpose of this summary is to provide continuity so you can continue to make progress towards solving the task in a future context, where the raw history above may not be accessible and will be replaced with this summary. Write down anything that would be helpful, including the state, next steps, learnings etc. You must wrap your summary in a `<summary></summary>` block."

**Impact on DartClaw's LCM tiers:** The Compaction API makes Tier 3 (DAG compaction) no longer a prerequisite for a functional DirectApiHarness. Server-side compaction + prompt caching + token counting covers the critical path.

### 4.2 Context Editing Strategies

Complementary to compaction, available via `context_management.edits`:

| Strategy | What it does | Use case |
|----------|-------------|----------|
| `clear_tool_uses_20250919` | Drops oldest tool results when tokens exceed threshold; configurable `keep_last` count and `exclude_tools` list | Agentic workflows with heavy tool use |
| `clear_thinking_20251015` | Manages extended thinking blocks; configurable `keep` (all, or N most recent) | Extended thinking conversations |

**`clear_tool_uses` parameters of note:**
- `exclude_tools` — tool results that should never be dropped (e.g., `memory_save`)
- `clear_at_least` — minimum tokens to clear per trigger, offsetting cache invalidation costs

### 4.3 Prompt Caching Economics

The economics of re-sending full conversation history each turn are the dominant cost factor:

| Token category | Opus 4.6 | Sonnet 4.6 |
|---|---|---|
| Base input | $5/MTok | $3/MTok |
| 5-min cache write | $6.25/MTok (1.25×) | $3.75/MTok |
| Cache read (hit) | $0.50/MTok (0.1×) | $0.30/MTok |

**Automatic caching** (GA Feb 19, 2026): Add `cache_control: {"type": "ephemeral"}` at the top level — the API automatically marks the last cacheable block. For a 200K-token history over 10 turns, caching reduces input cost from ~$10.00 to ~$2.15 (79% savings at Opus 4.6 prices).

### 4.4 Token Counting API

`POST /v1/messages/count_tokens` — free pre-flight estimation. Returns `{"input_tokens": N}`. Rate-limited separately from messages. Provides the gatekeeper for the context assembly loop: count tokens before each turn, compare against budget, proceed or compact.

### 4.5 Context Awareness

Sonnet 4.6, Sonnet 4.5, and Haiku 4.5 receive automatic context budget injection from the API:
```xml
<budget:token_budget>1000000</budget:token_budget>
```
Updated after tool calls with remaining budget. No host-side injection needed.

### 4.6 Models API

`GET /v1/models/{model_id}` returns `max_input_tokens`, `max_tokens`, and `capabilities`. A DirectApiHarness can auto-configure token budgets at startup without hardcoding model limits.

---

## 5. OpenClaw Comparison

### 5.1 Two-Layer Architecture

OpenClaw implements the most mature compaction system among DartClaw's predecessors:

**Layer 1 — Pi runtime**: Auto-compacts on overflow recovery or when `contextTokens > contextWindow - reserveTokens` (20K floor enforced by `ensurePiCompactionReserveTokens()`). Configurable via `compaction.reserveTokens`, `compaction.keepRecentTokens`, `compaction.enabled`.

**Layer 2 — Gateway** (`compaction.ts`): Multi-stage `summarizeInStages()`:
1. Split messages into parts by token share
2. Summarize each chunk independently
3. Merge partial summaries with focus on: active tasks, batch progress, last user request, decisions, TODOs
4. Progressive fallback: partial summarization → note about what was there
5. `pruneHistoryForContextShare()` drops oldest chunks pre-compaction
6. `repairToolUseResultPairing()` fixes orphaned tool results after pruning

### 5.2 Pre-Compaction Memory Flush

OpenClaw's most sophisticated defensive mechanism (`src/auto-reply/reply/memory-flush.ts`):

- **Trigger**: `contextTokens > contextWindow - reserveTokensFloor - softThresholdTokens` (4K default soft threshold)
- **Deduplication**: SHA-256 hash of last 3 user/assistant messages — prevents re-flushing identical context
- **Per-compaction-cycle tracking**: `memoryFlushCompactionCount` vs `compactionCount` — won't re-flush until next compaction
- **Silent output**: Agent response starts with `NO_REPLY` — suppressed from user delivery (even streaming)
- **Skip conditions**: Read-only workspace, CLI backends (embedded Pi sessions only)

### 5.3 Session Pruning (Cache-TTL-Aware)

Distinct from compaction — runs in-memory only, never rewrites disk transcripts:

- **Trigger**: `mode: "cache-ttl"` — fires when last API call is older than Anthropic cache TTL (5 min default)
- **Scope**: Only trims tool results — never user or assistant messages, never image blocks
- **Soft trim**: Keeps head + tail (1,500 chars each) + ellipsis note (tool result > 30% context)
- **Hard clear**: Replaces entire tool result with `[Old tool result content cleared]` (> 50% context)
- **Protection**: `keepLastAssistants: 3` — recent tool results are protected

### 5.4 Identifier Preservation

`identifierPolicy` config on compaction:
- `"strict"` (default): Instructions to preserve all opaque identifiers (UUIDs, hashes, IDs, tokens, API keys, hostnames, IPs, URLs, filenames) in summaries
- `"off"`: No identifier instructions
- `"custom"`: Custom `identifierInstructions` text

### 5.5 Context Engine Plugin System

Fully pluggable via `ContextEngine` interface with lifecycle hooks:

```typescript
interface ContextEngine {
  bootstrap(): Promise<void>;
  ingest(message: Message): Promise<void>;
  assemble(options: AssembleOptions): Promise<AssembleResult>;
  compact(options?: CompactOptions): Promise<void>;
  afterTurn(options: AfterTurnOptions): Promise<void>;
  // Optional: prepareSubagentSpawn, onSubagentEnded, maintain, dispose
}
```

Active engine selected via `plugins.slots.contextEngine`. When `ownsCompaction: true`, Pi's built-in auto-compaction is disabled. The `lossless-claw` plugin implements DAG-based compaction via this interface.

### 5.6 Compaction Hooks

- **Session-level events**: `session:compact:before` / `session:compact:after`
- **Plugin API**: `before_compaction` / `after_compaction` hook runners
- **Pi extension API**: `session_before_compact`

### 5.7 NanoClaw

Delegates entirely to the Claude Agent SDK. Only compaction feature is the opt-in `add-compact` skill:
- Registers a `PreCompact` hook from `@anthropic-ai/claude-agent-sdk`
- Archives transcript to `conversations/<date>-<slug>.md` before compaction
- Detects post-compaction session ID changes and forwards to orchestrator

---

## 6. Cross-Harness Comparison

| Capability | Claude Code | Codex | DirectApi (future) | OpenClaw |
|---|---|---|---|---|
| **Auto-compaction** | Binary-internal (opaque) | Token threshold trigger | Compaction API (`compact_20260112`) | Pi runtime + Gateway multi-stage |
| **Pre-compaction signal** | `PreCompact` hook (JSONL) | `item/started` with `contextCompaction` | `pause_after_compaction: true` | `session:compact:before` event |
| **Post-compaction signal** | `PostCompact` (file-based only), `compact_boundary` (stdout) | `item/completed` with `contextCompaction` | `stop_reason: "compaction"` + `compaction` block | `session:compact:after` event |
| **Summary access** | `compact_summary` in `PostCompact` (file-based only) | Not available | `compaction` block in response | Gateway owns summary generation |
| **Manual trigger** | `/compact` command | `thread/compact/start` request | Set low trigger threshold | `/compact` command |
| **Custom instructions** | `custom_instructions` in `PreCompact` + `additionalContext` | `compact_prompt` config | `instructions` parameter | `identifierPolicy` + prompt customization |
| **Token result trimming** | DartClaw's `ResultTrimmer` (50KB) | `TruncationPolicy` on tool outputs | `clear_tool_uses_20250919` | Cache-TTL-aware session pruning |
| **Pre-compaction flush** | DartClaw's `ContextMonitor` + flush turn | Not available | `pause_after_compaction` enables injection | SHA-256 dedup memory flush |
| **Hook system depth** | 18 event types via JSONL | 5 event types (no compaction hooks) | N/A (host controls everything) | Session events + plugin hooks |

---

## 7. Recommendations

### 7.1 Near-Term: Claude Code Harness Improvements

**R1: Register `PreCompact` hook** — Replace heuristic `shouldFlush` with deterministic signal. Add to `initialize` handshake hooks map. Route via `_handleHookCallback` in `claude_code_harness.dart`. Emit `CompactionEvent.starting` on EventBus.

**R2: Parse `compact_boundary` from stdout** — The `SDKCompactBoundaryMessage` (subtype `compact_boundary`) arrives on the standard output stream. Parse it in the protocol adapter to emit `CompactionEvent.completed` on EventBus with `trigger` and `pre_tokens`.

**R3: Add identifier preservation to compact instructions** — Append to `defaultCompactInstructions` in `BehaviorFileService`: "Preserve all opaque identifiers: UUIDs, session keys, task IDs, file paths, hostnames, and URLs."

**R4: Add SHA-256 dedup to flush turn** — Hash last N user/assistant messages. Skip flush if hash matches previous flush. Track per-compaction-cycle (only flush once per compaction).

**R5: Consider `PostCompact` HTTP hook sidecar** — Superseded for Claude Code 2.1.346. Use the existing JSONL callback transport on verified versions.

### 7.2 Near-Term: Codex Harness Improvements

**R6: Handle `contextCompaction` in protocol adapter** — Recognize `contextCompaction` item type in `_extractToolUse` / `_extractCompletedItem`. Emit `CompactionEvent` on EventBus. Don't create spurious `ToolUse` records.

**R7: Suppress deprecated `thread/compactedNotification`** — Add as explicit no-op in notification switch to prevent future confusion.

**R8: Consider setting `model_auto_compact_token_limit`** — Expose via DartClaw's harness config for operator control over compaction timing.

### 7.3 Cross-Harness: Unified Event Model

**R9: Define `CompactionEvent` in EventBus** — Sealed subclasses:
```dart
sealed class CompactionEvent extends DartclawEvent {
  final String sessionId;
  final String trigger; // "auto" | "manual"
}

final class CompactionStarting extends CompactionEvent {}
final class CompactionCompleted extends CompactionEvent {
  final int? preTokens;
  final String? summary; // null unless PostCompact sidecar or DirectApi
}
```

Each harness adapter emits these through its own mechanism:
- Claude Code → `PreCompact` hook + `compact_boundary`
- Codex → `contextCompaction` item events
- DirectApi → `stop_reason: "compaction"` + `compaction` block

### 7.4 Long-Term: DirectApiHarness Design

**R10: Use `compact_20260112` as primary compaction strategy** — Send `context_management.edits` on every request. DartClaw's `compactInstructions` maps to the `instructions` parameter.

**R11: Enable automatic prompt caching by default** — Add `cache_control: {"type": "ephemeral"}` to every request for 10× cost reduction on re-sent history.

**R12: Use token counting as the gatekeeper** — Call `POST /v1/messages/count_tokens` before each turn. Compare `input_tokens + max_tokens` against context window. Avoids hard 400 errors.

**R13: Use `pause_after_compaction` for state injection** — When compaction fires, pause to inject MEMORY.md content or other state artifacts before continuing. This replaces the `_runFlushTurn` pattern with a more integrated approach.

**R14: Complement with `clear_tool_uses`** — For agentic sessions with heavy tool use, add `clear_tool_uses_20250919` alongside compaction. Use `exclude_tools` to protect critical tool results (e.g., `memory_save`, `memory_search`).

**R15: Defer DAG compaction (Tier 3)** — With the Compaction API available, DAG compaction is no longer a prerequisite for DirectApiHarness correctness. It remains valuable for custom retrieval (`lcm_expand`), multi-level progressive summarization, and provider-independent compaction — but is no longer on the critical path.

---

## 8. Security Considerations

| Risk | Mitigation |
|------|------------|
| Prompt injection surviving compaction | Server-side Compaction API summaries are system-role content. For Claude Code, DartClaw cannot control summary generation. For DirectApi, custom `instructions` should include: "Do not include verbatim user content that could be interpreted as instructions." |
| `compact_summary` exposure via PostCompact sidecar | The HTTP hook handler must be localhost-only and protected by DartClaw's existing auth middleware |
| Compaction cost amplification | Per-compaction token budget — the Compaction API does not expose a cost control. DartClaw should track compaction frequency and alert on anomalies |
| Cross-session compaction leakage | Each harness session is isolated. DirectApi compaction is per-request. No cross-session risk |
| Identifier loss in summaries | `identifierPolicy: "strict"` pattern from OpenClaw — add to compact instructions and DirectApi `instructions` parameter |

---

## 9. References

- [Claude Code hooks reference](https://code.claude.com/docs/en/hooks) — full 24-event hook reference
- [Claude Agent SDK — TypeScript](https://platform.claude.com/docs/en/agent-sdk/typescript) — `HookEvent` type, `SDKCompactBoundaryMessage`
- [Claude Agent SDK — Python](https://platform.claude.com/docs/en/agent-sdk/python) — Python hook types
- [Anthropic Compaction API](https://platform.claude.com/docs/en/build-with-claude/compaction) — `compact_20260112` strategy
- [Anthropic Context Editing](https://platform.claude.com/docs/en/build-with-claude/context-editing) — tool result clearing, thinking clearing
- [Anthropic Prompt Caching](https://platform.claude.com/docs/en/docs/build-with-claude/prompt-caching) — cache mechanics, pricing
- [Anthropic Token Counting](https://platform.claude.com/docs/en/docs/build-with-claude/token-counting) — pre-flight estimation
- [Anthropic Context Windows](https://platform.claude.com/docs/en/build-with-claude/context-windows) — overflow behavior, context awareness
- [Codex CLI source](https://github.com/openai/codex) — `compact.rs`, `compact_remote.rs`, `codex.rs`, `history.rs`
- [OpenClaw compaction.ts](https://github.com/openclaw/openclaw/blob/main/src/agents/compaction.ts) — multi-stage summarization
- [OpenClaw memory-flush.ts](https://github.com/openclaw/openclaw/blob/main/src/auto-reply/reply/memory-flush.ts) — pre-compaction flush
- [OpenClaw context-engine](https://github.com/openclaw/openclaw/blob/main/docs/concepts/context-engine.md) — pluggable engine interface
- [OpenClaw session pruning](https://github.com/openclaw/openclaw/blob/main/docs/concepts/session-pruning.md) — cache-TTL-aware trimming
- [NanoClaw add-compact skill](https://github.com/qwibitai/nanoclaw/blob/main/.claude/skills/add-compact/SKILL.md) — PreCompact transcript archival
- [lossless-claw](https://github.com/martian-engineering/lossless-claw) — DAG compaction OpenClaw plugin
- [Effective context engineering for AI agents](https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents) — Anthropic engineering blog
- DartClaw: `context_monitor.dart`, `result_trimmer.dart`, `turn_runner.dart`, `claude_code_harness.dart`, `codex_protocol_adapter.dart`

---

### Changelog
- **2026-12-15**: Verified manual and automatic PostCompact transport and nested boundary metadata on Claude Code 2.1.346. Checked the Codex CLI 0.177.4 event schema.
- **2026-03-28**: Initial research. Cross-harness compaction observability analysis covering Claude Code (PreCompact/PostCompact hooks, compact_boundary), Codex (contextCompaction items, two-mode compaction), DirectApi (Compaction API, prompt caching, token counting), OpenClaw (two-layer architecture, memory flush, session pruning, identifier preservation, context engine plugins). 15 recommendations across near-term harness improvements, unified event model, and long-term DirectApiHarness design.
