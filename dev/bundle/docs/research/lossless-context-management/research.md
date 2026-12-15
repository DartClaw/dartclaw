# Lossless Context Management (LCM) — Research

> **Date:** 2026-03-15 (updated 2026-03-28)
> **Status:** Research complete, updated with Compaction API findings. Tier 1 shipped in 0.10. Tier 2 (conversation search, context assembly) remains in Product Backlog. Tier 3 (DAG compaction) **de-risked** — Anthropic's server-side Compaction API (`compact_20260112`) eliminates DAG as a DirectApiHarness prerequisite. Compaction observability research spun off into [separate document](../compaction-observability/research.md).
> **Related:** [Compaction observability research](../compaction-observability/research.md), [Alternative agent harnesses research](../alternative-agent-harnesses/research.md)

---

## 1. Motivation

DartClaw currently delegates context window management entirely to the `claude` binary's internal auto-compaction. The Dart host has two defensive mechanisms:

1. **Pre-compaction flush** (`ContextMonitor` + flush turn) — prompts the agent to save important facts to MEMORY.md before the binary's own compaction fires
2. **Result trimming** (`ResultTrimmer`, 50KB cap) — head+tail truncation of oversized tool outputs

This works acceptably when the `claude` binary is the only harness. However:

- **Context rot**: Model performance degrades well before the nominal context limit (Hong et al., 2025). DartClaw has no mechanism to mitigate this.
- **Opaque compaction**: The binary's auto-compaction is invisible to DartClaw — no callback, no control over what gets summarized, no retrievability of compacted content.
- **Multi-harness future**: Pi or a custom `DirectApiHarness` would have no built-in compaction. DartClaw would need to implement the entire context management stack.
- **Large file handling**: `ResultTrimmer` does raw head+tail truncation — no type-aware understanding of file structure.

This research evaluates the LCM paper and the `lossless-claw` OpenClaw implementation to determine what DartClaw should adopt, at what effort level, and when.

---

## 2. The LCM Paper

**Paper:** "LCM: Lossless Context Management"
**Authors:** Clint Ehrlich, Theodore Blackman (Voltropy PBC)
**Date:** February 14, 2026 · arXiv: 7269166 [cs.AI]
**Production system:** Volt (built on OpenCode)

### 2.1 Core Thesis

Context window management should be **engine-managed** (deterministic, in the host), not **model-managed** (stochastic, via the LLM writing its own loops). The paper draws an analogy to the GOTO vs. structured control flow debate: model-managed context (RLM — Recursive Language Models, Zhang et al. 2026) is like GOTO — maximally expressive but unreliable. Engine-managed context is like `for`/`while` — less expressive, far more reliable.

### 2.2 Architecture

Two-layer state model:

```
Immutable Store (ground truth)
  └── Every message persisted verbatim, never modified
  └── PostgreSQL in reference impl (any transactional store works)
  └── Full-text indexed for lcm_grep

Active Context (what the LLM sees)
  └── Mix of recent raw messages + precomputed summary nodes
  └── Summary nodes = materialized views over immutable history
  └── Assembled per-turn from pointers into the store
```

### 2.3 Context Control Loop (Algorithm)

```
Input: New item h, Store D, Active Context C
1. Persist h to D with metadata (role, tokens, timestamp)
2. Append h to C as a pointer
3. if Tok(C) > τ_soft: trigger async compaction (non-blocking)
4. while Tok(C) > τ_hard:
     identify oldest block in C
     S ← EscalatedSummary(block)
     replace block in C with pointer to S
5. return updated C to model
```

Two thresholds:
- **Soft (τ_soft)**: Triggers asynchronous, non-blocking compaction
- **Hard (τ_hard)**: Triggers synchronous blocking compaction — must complete before next turn. Rarely hit in practice.

**Zero-Cost Continuity**: Below τ_soft, no store retrieval or summarization occurs. The store acts as a passive logger. Zero overhead for short/medium sessions.

### 2.4 Three-Level Summarization Escalation

Guarantees compaction always converges (never produces output larger than input):

| Level | Strategy | Target | Fallback Condition |
|-------|----------|--------|--------------------|
| 1 (Normal) | LLM-Summarize, mode="preserve_details" | T tokens | Output > input |
| 2 (Aggressive) | LLM-Summarize, mode="bullet_points" | T/2 tokens | Output > input |
| 3 (Fallback) | Deterministic truncation | 512 tokens | Never fails |

Level 3 uses no LLM inference — hard convergence guarantee regardless of model behavior.

### 2.5 Hierarchical DAG

Summaries form a directed acyclic graph:

- **Leaf summaries** (depth 1): Direct compression of a contiguous span of raw messages
- **Condensed summaries** (depth 2+): Higher-order compression of other summaries
- **Provenance links**: Every summary retains pointers to its source messages/summaries

Any summary can be expanded back to its constituents via `lcm_expand`. The DAG enables progressive detail recovery without loading the full history.

### 2.6 Operator-Level Recursion

Engine-managed parallel primitives that replace model-written loops:

| Operator | Behavior | Use Case |
|----------|----------|----------|
| `llm_map(input, prompt, schema)` | Stateless LLM call per item, engine-managed concurrency (16 workers), schema validation, retries | Classification, extraction, scoring |
| `agentic_map(input, prompt, schema, read_only)` | Full sub-agent session per item, with tool access | Multi-step per-item reasoning |

**Key property**: Iteration, concurrency, error handling, and retries live in the deterministic engine layer. The model makes a single tool call.

### 2.7 Agent Tools

| Tool | Scope | Purpose |
|------|-------|---------|
| `lcm_grep(pattern, summary_id?)` | All sessions | Regex search across full immutable history, results grouped by covering summary node |
| `lcm_describe(id)` | All sessions | Metadata for any LCM identifier (file or summary) |
| `lcm_expand(summary_id)` | Sub-agents only | Expand summary node into constituent messages. Restricted to sub-agents to prevent context flooding |

### 2.8 Large File Handling

Files exceeding a token threshold (default 25K) are never loaded into the active context. Instead:

- File stored on disk with stable ID
- **Exploration Summary** inserted into context (type-aware):
  - JSON/CSV → schema + shape extraction
  - Code → structural analysis (function signatures, class hierarchies)
  - Unstructured text → LLM-generated summary
- File ID propagates through the summary DAG — awareness survives compaction

### 2.9 Benchmark Results

**Benchmark:** OOLONG (Bertsch et al., 2025), `trec_coarse` split. Context lengths 8K–1M tokens.

| Context Length | Claude Code Δ vs. Raw | Volt (LCM) Δ vs. Raw | Volt Lead |
|---|---|---|---|
| 8K | +13.1 | +11.2 | CC +1.9 |
| 16K | +26.3 | +25.0 | CC +1.3 |
| 32K | +25.9 | +27.6 | **Volt +1.7** |
| 65K | +22.0 | +28.3 | **Volt +6.3** |
| 131K | +8.5 | +18.5 | **Volt +10.0** |
| 256K | +29.8 | +42.4 | **Volt +12.6** |
| 512K | +17.0 | +42.4 | **Volt +25.4** |
| 1M | +31.3 | +51.3 | **Volt +20.0** |

**Inflection at 32K tokens.** Below that, both systems perform comparably. Above 32K, LCM dominates with widening margin. At 512K, LCM leads by 25.4 points — the largest gap.

---

## 3. The lossless-claw Implementation

**Repo:** [martian-engineering/lossless-claw](https://github.com/martian-engineering/lossless-claw)
**Language:** TypeScript (npm plugin for OpenClaw)
**Version:** 0.3.0 (active development, 1.3K stars)
**Storage:** SQLite only — no vector DB, no embeddings

### 3.1 Architecture

OpenClaw plugin implementing the LCM paper via lifecycle hooks:

```
OpenClaw Plugin SDK
  └── LcmContextEngine (lifecycle hooks)
        ├── bootstrap() — JSONL reconciliation on session start
        ├── ingest() — persist messages to SQLite, extract large files
        ├── afterTurn() — trigger incremental compaction
        ├── assemble() — build model context from SQLite (budget-constrained)
        └── compact() — manual full sweep
  └── CompactionEngine
        ├── leafPass() — messages → leaf summaries (depth 1)
        └── condensedPass() — summaries → deeper summaries (depth 2+)
  └── ContextAssembler
        └── [evictable summary prefix] + [protected fresh tail (last N raw)]
  └── RetrievalEngine + agent tools
        ├── lcm_grep — FTS5 / LIKE / regex search
        ├── lcm_describe — ID-based metadata lookup
        ├── lcm_expand_query — spawn scoped sub-agent for deep retrieval
        └── lcm_expand — DAG walker (sub-agent only)
  └── SQLite (messages, summaries, DAG edges, context_items, large_files)
```

### 3.2 Key Design Decisions

- **Depth-aware summarization prompts**: d1 (leaf→depth1) focuses on decisions/completions/blockers at hourly granularity. d2 focuses on trajectory and phase transitions. d3+ focuses on essentials for cold-start resumption.
- **Fresh tail protection**: Last 32 raw messages always included (never summarized). Tuned for tool-call-heavy coding sessions.
- **`context_items` table**: Ordered list mixing message refs and summary refs with atomic range-replace. Clean abstraction between stored history and model context.
- **FTS5 with LIKE fallback**: Detects FTS5 availability at runtime; gracefully degrades.
- **DelegationGrant system**: Scoped sub-agent access — 5-minute TTL, 4K token cap, conversation-ID allowlisted.

### 3.3 Known Security Issues (Open)

| Issue | Risk | DartClaw Relevance |
|-------|------|--------------------|
| #70: Cross-session data leakage via search tools | Auth bypass — grep/describe not scoped to current session | Design session-scoped search from day one |
| #71: Prompt injection survives compaction | User-role summary reinsertion carries injected content | Summaries should be system-role or sanitized |
| #72: Sub-agents can escalate beyond parent grant scope | Delegation grant bypass | Implement scope-reduction invariant from paper |
| #74: No cost circuit breaker | Unbounded LLM spend during compaction | Enforce per-compaction token budget |
| #73: Concurrent compaction self-DoS | SQLite contention under parallel compaction | Not an issue — DartClaw is single-threaded |

---

## 4. What Claude Code Already Does

Claude Code's binary handles context management internally via **auto-compaction** (always enabled, no flag to disable):

1. **Tool outputs cleared first** — older tool call results dropped
2. **Conversation summarized** — if clearing outputs is insufficient
3. **CLAUDE.md re-read from disk** — survives compaction (always fresh)
4. **Session transcript on disk is lossless** — compaction only affects what goes to the model API

**Critical architectural detail:** DartClaw uses `--print` mode — each turn is a **separate binary invocation**. The binary does not maintain state across turns. DartClaw sends the full message history via stream-json input each turn; the binary processes it as one prompt and exits. Auto-compaction only applies **within** a single turn's agentic loop when tool call results accumulate. Cross-turn context management is already DartClaw's responsibility.

**What DartClaw can influence:**
- **System prompt injection** via `--append-system-prompt` — most reliable lever. A `# Compact instructions` section guides within-turn compaction behavior. (Shipped in 0.10)
- **Cross-turn context composition** — DartClaw controls what messages are sent each turn. Currently sends everything, but could budget-constrain (send recent raw + summaries of older turns).
- **PreToolUse hooks** — filter tool output before it enters context.
- **Token monitoring** — `input_tokens` in `TurnResult` tracks usage (after turn completes, not mid-turn).
- **`PreCompact` hook** (NEW, 2026-03-28 research) — available via JSONL `hookCallbackIds`. Fires before the binary's auto-compaction with `trigger` (auto/manual) and `custom_instructions`. DartClaw can inject `additionalContext` into the compaction via the hook response. This replaces the heuristic `shouldFlush` check with a deterministic signal.
- **`compact_boundary` system message** (NEW) — arrives on stdout after compaction with `trigger` and `pre_tokens`. Lightweight post-compaction signal.

**What DartClaw cannot influence (via JSONL):**
- The summarization model or prompt used within a turn (though `additionalContext` via `PreCompact` hook can inject guidance)
- Cannot inject `/compact` mid-turn (each `--print` invocation is one turn)
- Cannot read the compaction summary via JSONL — `PostCompact` hook is file-based only (workaround: HTTP hook sidecar). See [compaction observability research](../compaction-observability/research.md#23-postcompact-not-available-via-jsonl--file-based-only).

**Key insight:** DartClaw is already the cross-turn context engine — it just doesn't do anything with that role yet. The NDJSON message store is the lossless ground truth. The gap is that DartClaw currently sends *all* messages each turn (hoping they fit) rather than assembling a budget-constrained context window. This means Tier 2 (context assembly) would benefit the Claude Code harness too — not just future Pi/DirectApi harnesses.

---

## 5. DartClaw Gap Analysis

### 5.1 Current State

| Capability | DartClaw Has | Mechanism |
|---|---|---|
| Message persistence | Yes | NDJSON append-only (lossless) |
| Crash recovery | Yes | Cursor = line number |
| Pre-compaction defense | Yes | ContextMonitor + flush turn (20K token reserve) |
| Tool output sizing | Yes | ResultTrimmer (50KB head+tail) |
| Memory persistence | Yes | MEMORY.md + memory_save MCP tool |
| Memory search | Yes | FTS5 (dartclaw_storage) |
| Memory pruning | Yes | MemoryPruner (90-day archive, dedup) |

### 5.2 Gaps

| Capability | DartClaw Missing | LCM Provides |
|---|---|---|
| Compaction guidance | No control over what binary preserves | System prompt compact instructions |
| Large file awareness | Raw head+tail truncation | Type-aware exploration summaries |
| Conversation search | memory_search covers MEMORY.md only | lcm_grep across full message history |
| Context assembly | Binary decides (opaque) | Budget-constrained assembly with summary/raw mix |
| Hierarchical compaction | None — binary handles internally | DAG with leaf+condensed summaries |
| Parallel data processing | TaskExecutor + HarnessPool (foundation) | llm_map / agentic_map (structured tool interface) |
| Old context retrieval | None after binary compacts | lcm_expand (always retrievable via store) |

---

## 6. Recommendations

### 6.1 Tier 1 — Low Effort, Immediate Value (0.10)

**T1-1: Compact Instructions via System Prompt**

Add a `# Compact instructions` section to the system prompt injected via `--append-system-prompt`. This tells the binary's auto-compaction what to preserve:

```
# Compact instructions
When compacting context, preserve:
1. All user instructions, preferences, and decisions
2. Current task state, goals, and acceptance criteria
3. Key code patterns, file paths, and architectural decisions discussed
4. Error messages and their resolutions
5. Tool output summaries (not raw output)
Prioritize preserving WHY decisions were made over WHAT was done.
```

- **Effort**: Minimal — add to `BehaviorFileService.composeSystemPrompt()` or behavior YAML
- **Impact**: High — most reliable way to guide auto-compaction behavior. System prompt survives compaction by definition.
- **Configuration**: `context.compact_instructions` in `dartclaw.yaml` (string or file path)

**T1-3: Exploration Summaries for Large Files**

Replace raw head+tail truncation (`ResultTrimmer`) with type-aware exploration summaries for large file content:

| File Type | Strategy | Output |
|---|---|---|
| JSON/YAML | Schema extraction (keys, types, array lengths) | `{"users": [{"name": string, "age": number, ...}], count: 1547}` |
| CSV/TSV | Column names, row count, sample rows | `Columns: name, email, age (1547 rows). Sample: ...` |
| Dart/TS/Python/etc. | Structural analysis (classes, functions, exports) | `3 classes, 12 functions. Key: class UserService { getUser(), createUser(), ... }` |
| Other | Head + tail (current behavior) | Unchanged |

- **Effort**: Medium — add `ExplorationSummarizer` alongside `ResultTrimmer`
- **Impact**: High — agent retains structural awareness of large files instead of arbitrary text fragments
- **Configuration**: `context.exploration_summary_threshold` (token count, default 25K). Falls back to `ResultTrimmer` for unrecognized types.
- **No LLM required for structured types** — JSON/CSV/code analysis is deterministic. LLM summary only for unstructured text exceeding threshold.

### 6.2 Tier 2 — Medium Effort, Harness-Agnostic Retrieval (Future)

**T2-4: Conversation Search over Stored History**

Add an `lcm_grep`-equivalent MCP tool that searches across all stored messages in NDJSON files (not just MEMORY.md). DartClaw already has the lossless ground truth (NDJSON) and the FTS5 infrastructure (`dartclaw_storage`).

- Index messages into FTS5 alongside memory chunks
- Scope search to current session by default (avoid cross-session leakage)
- Results grouped by turn/timestamp for conversational context
- Gives the agent retrievability even after the binary's auto-compaction drops old content

**T2-5: Context Assembly Layer**

Abstract "all stored messages" from "what gets sent to the harness." Currently DartClaw sends all messages and the binary decides. A `ContextAssembler` could budget-constrain: recent raw messages + summaries of older ones.

- Required for any harness that lacks built-in compaction
- Design as a `ContextEngine` interface in `dartclaw_core` — `ClaudeCodeHarness` implements as pass-through, future `PiHarness` implements with full assembly
- `context_items` table pattern (ordered list of message/summary pointers) is the key data structure

### 6.3 Tier 3 — High Effort, Required for Pi/Raw-API Support (Future)

**T3-6: DAG Compaction Engine**

Full hierarchical compaction: leaf summaries of old message chunks, condensed summaries at higher depths, depth-aware prompts. Three-level escalation for convergence guarantee. This is the core of LCM.

- Only justified when DartClaw supports a harness without built-in compaction
- Substantial implementation (~400–600 lines of Dart for compaction + assembly + storage)
- Consider as part of `PiHarness` implementation milestone

**T3-7: Operator-Level Recursion (llm_map / agentic_map)**

DartClaw's `TaskExecutor` + `HarnessPool` is the foundation. The gap is the structured tool interface:

- JSONL input/output files
- Per-item schema validation
- Engine-managed concurrency and retries
- Results outside active context (model never sees raw dataset)

Maps naturally to the 0.10 Workflow Engine — could be implemented as a workflow step type.

---

## 7. Harness-Specific Implications

### Claude Code Binary (Current)

DartClaw uses `--print` mode — each turn is a separate binary invocation. DartClaw **already controls cross-turn context composition** (it sends the full message history each turn). The binary only manages within-turn context (tool call accumulation during one agentic loop). This means:

- Compact instructions (Tier 1) — guide within-turn compaction when tool calls accumulate
- Exploration summaries (Tier 1) — reduce what goes into context in the first place
- Conversation search (Tier 2) — let the agent search DartClaw's full NDJSON history
- Context assembly (Tier 2) — budget-constrain what DartClaw sends each turn (recent raw + summaries of older turns) instead of sending everything and hoping it fits. **This is independently valuable even with the Claude Code binary.**

### Pi Harness (Future)

LCM becomes **essential infrastructure**. Pi has no built-in compaction — the host must manage the entire context lifecycle (both within-turn and cross-turn). DartClaw would need the full stack:
- Context assembly (Tier 2)
- DAG compaction (Tier 3)
- Full retrievability stack (Tiers 2+3)

### DirectApiHarness (Future) — Updated 2026-03-28

**Major update:** The Anthropic **Compaction API** (`compact_20260112`, beta Feb 5, 2026) fundamentally changes the DirectApiHarness feasibility analysis. DartClaw no longer needs to implement the full LCM DAG stack as a prerequisite.

**What the Compaction API provides:**
- Server-side summarization triggered at configurable token threshold (min 50K, default 150K)
- `compaction` block returned in response — append to subsequent requests, API drops prior messages
- Custom `instructions` parameter replaces default prompt (maps to DartClaw's `compactInstructions`)
- `pause_after_compaction: true` lets DartClaw inject state (MEMORY.md, task context) between summary and continuation

**Complementary API features:** Automatic prompt caching (10× cost reduction), token counting endpoint (free pre-flight), `clear_tool_uses` / `clear_thinking` context editing, Models API for programmatic capability discovery, built-in context awareness for 4.5/4.6 models.

**Revised tier requirements for DirectApiHarness:**
- Tier 2 (context assembly + conversation search) — **still required** for crash recovery, search, audit, and budget-constrained assembly
- Tier 3 (DAG compaction) — **no longer a prerequisite**. Server-side compaction handles the critical path. DAG remains valuable for custom retrieval and provider-independent compaction but is now optional

See [compaction observability research](../compaction-observability/research.md#4-directapi-harness-anthropic-messages-api) for full analysis.

### Recommended Abstraction

Design a `ContextEngine` interface in `dartclaw_core`:

```dart
abstract interface class ContextEngine {
  /// Persist a message to the immutable store.
  Future<void> ingest(Message message);

  /// Assemble context for the next turn (budget-constrained).
  Future<List<ContextItem>> assemble({required int tokenBudget});

  /// Trigger compaction (async, non-blocking by default).
  Future<void> compact({bool blocking = false});
}
```

For the Claude Code harness, `assemble()` would budget-constrain messages (recent raw + summaries of older turns) before sending to the binary. For Pi/DirectApi harnesses, `assemble()` and `compact()` would implement the full DAG lifecycle. The key insight: since DartClaw already controls cross-turn composition via `--print` mode, the `ContextEngine` is not a "pass-through" — it actively manages what goes into each turn for all harness types.

---

## 8. Security Considerations

Lessons from lossless-claw's open issues:

| Risk | Mitigation |
|------|------------|
| Cross-session data leakage (search) | Scope all search tools to current session by default. Require explicit `allSessions: true` flag. |
| Prompt injection surviving compaction | Generate summaries as system-role content. Apply `InputSanitizer` to summary inputs. |
| Delegation grant escalation | Implement scope-reduction invariant: sub-agents must declare `delegated_scope` + `kept_work`. Structural termination guarantee. |
| Unbounded compaction cost | Per-compaction token budget (e.g., max 10K output tokens per compaction cycle). Fall back to deterministic truncation if exceeded. |
| Summary quality degradation | Three-level escalation guarantees convergence. Level 3 (deterministic truncation) is the hard floor. |

---

## 9. References

- Ehrlich & Blackman (2026). "LCM: Lossless Context Management." arXiv:7269166 [cs.AI]. https://papers.voltropy.com/LCM
- [martian-engineering/lossless-claw](https://github.com/martian-engineering/lossless-claw) — OpenClaw plugin implementing LCM (TypeScript, v0.3.0)
- Zhang, Kraska, Khattab (2026). "Recursive Language Models." arXiv:2512.24601
- Hong et al. (2025). Context rot in LLMs
- Bertsch et al. (2025). OOLONG benchmark
- DartClaw context management: `context_monitor.dart`, `result_trimmer.dart`, `turn_runner.dart` (flush turn)
- DartClaw harness: `claude_code_harness.dart`, `harness_config.dart`

---

### Changelog
- **2026-03-28**: Major update. (1) Added `PreCompact` hook finding — available via JSONL `hookCallbackIds`, replaces heuristic `shouldFlush` with deterministic signal. `PostCompact` is file-based only (no JSONL). (2) Anthropic Compaction API (`compact_20260112`) fundamentally changes DirectApiHarness feasibility — server-side compaction, prompt caching, token counting make Tier 3 DAG no longer a prerequisite. (3) Updated DirectApiHarness section with revised tier requirements. (4) Spun off compaction observability into [dedicated research](../compaction-observability/research.md) covering all four harness backends.
- **2026-03-15b**: Clarified `--print` mode implications. DartClaw already controls cross-turn context composition — each turn is a separate binary invocation. Updated section 4 (Claude Code) and section 7 (harness implications). Tier 2 context assembly is independently valuable even with Claude Code binary, not just a Pi prerequisite. `ContextEngine` is not a pass-through — it actively manages what goes into each turn.
- **2026-03-15**: Initial research. Paper analysis, lossless-claw implementation review, DartClaw gap analysis, 3-tier recommendation. Tier 1 (compact instructions, exploration summaries) planned for 0.10. Tier 2–3 added to Product Backlog.
