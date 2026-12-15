# Alternative Agent Harnesses Research

**Date**: 2026-03-01 (updated 2026-05-30)
**Scope**: Evaluate alternative agent runtimes that could serve as additional `AgentHarness` implementations. Focus on subprocess-spawnable runtimes with structured control protocols. **Feeds 0.18 PRD** (Universal Agent Harness milestone).

---

## Context

DartClaw's `AgentHarness` interface (ADR-007) is designed for multiple harness implementations. **Two production harnesses are shipped**: `ClaudeCodeHarness` (JSONL over stdio) and `CodexHarness` (JSON-RPC over stdio). The abstract `ProtocolAdapter` interface and `CanonicalTool` taxonomy (ADR-016) have been validated across both. _(Note: `CodexExecHarness` was shipped in 0.13 as a one-shot exec-mode variant but was removed in 0.17 — the app-server mode covers all Codex use cases.)_

**This document evaluates candidates for the next harness implementations**, with a focus on the ACP universal harness approach and the strongest individual candidates.

Candidates evaluated (in priority order):
1. **AcpHarness** — universal harness via ACP JSON-RPC over stdio — **primary recommendation**
2. **Goose** (Block/AAIF) — Rust agent, ACP native, 15+ providers — **strongest new candidate**
3. **Pi** (`badlogic/pi-mono`) — TypeScript toolkit, JSONL RPC — **best protocol design**
4. **Gemini CLI** (Google) — ACP native, excellent sandbox — **promising once bugs resolved**
5. **Mistral Vibe** (Mistral AI) — ACP native, fs + full terminal reverse-calls — **strong second target**
6. **Qwen Code** (Alibaba) — stream-json bidirectional, fs-only reverse-calls — **watching**
7. **Crush/OpenCode** (Charm) — Go binary, ACP server — **watching**
8. **Custom DirectApiHarness** — pure Dart, calling LLM APIs directly — **feasible, deferred**
9. **Deep Agents** (LangChain) — Python, deprioritized
10. **Claw Code** — **not recommended** (legal concerns)
11. **Aider** / **Continue CLI** / **Copilot CLI** — **not suitable** (no structured subprocess protocol)

---

## 1. ACP as Universal Harness — Primary Recommendation

### ACP Ecosystem Status (May 2026)

**ACP version**: v0.13.4 (released 2026-05-27). Fast-moving — six minor releases since v0.11.5.

**Graduated to stable since the April review**:
- `session/close` and **`session/resume`** — **stable** as of v0.12.2 (2026-04-23). `resume` matters for DartClaw session-continuity features; `fork` remains unstable.
- `logout` method — **stable** as of v0.13.3 (2026-05-22).
- `session/list` + `session_info_update`, Session Config Options — stable (carried from April).

**Still unstable / experimental**:
- **Elicitation** — restructured into mode variants (v0.11.6); still references MCP's draft elicitation spec, not stabilized.
- **NES** — no graduation found; RFD not publicly reachable (status unknown).
- **MCP-over-ACP** (RFD, v0.13.0, 2026-05-12) — **strategically important**. Proposes `acp` as a new MCP transport so ACP clients inject MCP servers into agent sessions over the ACP channel itself. The RFD explicitly frames today's `fs/*` reverse-call approach as a "backdoor" workaround it would supersede. If it stabilizes, host-mediated guard injection becomes a first-class, spec-defined operation — directly reinforces DartClaw's security model. **Watch v0.14.x for graduation.**
- `session/delete` (v0.13.1), plan operations (v0.13.4) — unstable.

**ACP Registry**: Live at `cdn.agentclientprotocol.com/registry/v1/latest/registry.json` (schema v1.0.0). Agent versions auto-updated hourly.

**45 agents in registry** (up from 34 in April). Notable additions: **Junie** (JetBrains), **Grok Build** (xAI), **Poolside**, **Factory Droid**, **DeepAgents**, **OpenCode**, **Mistral Vibe**, **Qwen Code**, Cortex Code, fast-agent, GLM Agent, Kilo, Stakpak, VT Code. Claude Code via third-party adapter only (issue [#6686](https://github.com/anthropics/claude-code/issues/6686) **CLOSED + LOCKED**, no Anthropic engagement). Adapter now `@agentclientprotocol/claude-agent-acp` v0.31.2 (very actively maintained — jumped from v0.26.0).

### Dart ACP Libraries

| Package | Version | Publisher | Pub Points | Notes |
|---|---|---|---|---|
| **`dart_acp`** | v0.1.1 | Chris Sells (sellsbrothers.com, verified) | **150/160** | BSD-3. Workspace jailing, path traversal prevention. Pluggable `fs/`, `terminal/`, permission providers. Full ACP support including fork/resume, @-mention. **Confirmed stagnant** — still v0.1.1 (published Nov 2025), no update in 6+ months; pub points slipped 160→150 as the spec moved to v0.13.x. `dartantic_ai` (same author) at v3.4.1 but hasn't driven `dart_acp` updates. **Use as reference/starting point, not live dependency** |
| `acp_dart` | v0.4.0 | Unverified | 130/160 | Updated ~late Mar 2026 — the more-maintained of the two. Tracks stable + unstable surfaces. Functional but lower trust. Currently the better live-dependency option if one is needed |

**Key finding**: the ACP provider model maps directly to DartClaw's guard infrastructure — `fs/read_text_file` → `FileGuard`, `terminal/create` → `CommandGuard`, `session/request_permission` → tool approval chain. `dart_acp` demonstrates this shape cleanly but is stagnant; the dedicated [acp-client-library](../acp-client-library/) trade-off (future ADR-037) concludes DartClaw should **build the client from scratch (~350–450 LOC on `json_rpc_2`)** and treat `dart_acp` as a pattern reference, not a live dependency.

### ACP Security Model

ACP's reverse-call model is a natural fit for DartClaw's security architecture:
- Agents request `fs/read_text_file`, `fs/write_text_file`, `terminal/create`, `terminal/kill`, `session/request_permission` from the **host**
- Host is gatekeeper **by design**, not by interception
- Tool approval: `RequestPermissionRequest` with four option kinds: allow-once, allow-always, reject-once, reject-always
- `TaskFileGuard` path containment moves from hook interception to `fs/*` handler implementation

**Security advisory note**: OpenClaw patched an ACP permission auto-approval bypass via untrusted tool metadata (2026.2.23) — hardened to require trusted core tool IDs and ignore `toolCall.kind` hints from agent-controlled metadata.

### Three Architecture Options

```
Option A — Maximum integration depth:
  ClaudeCodeHarness  → claude binary (native JSONL — richest features)
  CodexHarness       → codex binary (JSON-RPC — already shipped)
  PiHarness          → pi binary (native JSONL RPC — richest Pi features)
  AcpHarness         → Goose, Gemini CLI, Crush, etc. (universal ACP)

Option B — Maximum simplicity:
  ClaudeCodeHarness  → claude binary (native JSONL)
  AcpHarness         → All others via ACP (Pi, Codex, Goose, Gemini CLI, etc.)

Option C — ACP first, specialize later (RECOMMENDED):
  ClaudeCodeHarness  → claude binary (native JSONL)
  CodexHarness       → codex binary (already shipped, keep)
  AcpHarness         → Goose, Gemini CLI, Pi (via pi-acp), Crush, etc.
  [Later] PiHarness  → Pi native RPC (if Pi-specific features needed)
```

**Recommendation: Option C.** Build `AcpHarness` over a from-scratch ACP client (per [acp-client-library](../acp-client-library/)) — it's the highest-leverage investment (one adapter, 45 agents). Keep existing `CodexHarness` (already shipped, working). Use Goose as the first ACP test case (strongest candidate). If Pi's unique features (mid-run steering, context monitoring) prove valuable enough, build `PiHarness` later as an upgrade.

### AcpHarness Implementation Estimate

| Component | Effort | Notes |
|---|---|---|
| `AcpHarness` class | Medium | Wraps from-scratch ACP client (per acp-client-library), implements `AgentHarness` interface |
| `AcpProtocolAdapter` | Medium | ACP events → `ProtocolMessage` hierarchy |
| `fs/*` handlers | Low | Delegate to `FileGuard` + `dart:io` |
| `terminal/*` handlers | Low | Delegate to `CommandGuard` + `Process` |
| Permission handlers | Low | Integrate with existing tool approval chain |
| `CanonicalTool` mapping | Low | ACP tool requests map cleanly to canonical taxonomy |
| Factory registration | Trivial | `register('acp', ...)` per agent binary |
| Tests | Medium | Protocol parsing, permission flow, tool routing |
| **Total** | **~800-1200 LOC** | One adapter for 45 agents |

---

## 2. Goose (AAIF) — Strongest Established Candidate

Rust-built, extensible AI agent. Migrated from `block/goose` to **`aaif-goose/goose`** under the Linux Foundation Agentic AI Foundation (AAIF). **~46,100 stars** (up from 41,100), Apache 2.0, 350+ contributors. Latest: **v1.36.0** (May 27, 2026).

### Protocol

- **ACP server via stdio**: `goose acp --with-builtin developer` spawns ACP on stdin/stdout using JSON-RPC 2.0
- **ACP client mode**: Goose also acts as ACP *client*, driving other agents as providers:
  - `GOOSE_PROVIDER=claude-acp goose session` — drives Claude Code via ACP
  - `GOOSE_PROVIDER=gemini-acp`, `codex-acp`, `pi-acp`, `amp-acp` similarly available
  - Named ACP providers expanded well past the original five (Amp/Claude/Codex/Gemini/Pi); v1.31+ added NEAR AI Cloud, Scaleway, Vercel AI Gateway, Atomic Chat, Routstr, and more — the "Goose as ACP orchestrator of other agents" pattern is accelerating
  - Goose passes its own MCP extensions through to downstream ACP agents (now being formalized by the MCP-over-ACP RFD)
- v1.29.0 added `session/set_mode` handler and `read` tool for delegating fs I/O to ACP clients (security model inversion)
- v1.30.0 added `session/set_config`, stabilized list/delete/close
- **v1.36.0 added a hooks system (PreToolUse denial + extensibility)** and a `goose review` command. The hooks layer means Goose is now building its own in-process policy enforcement — see "DartClaw Fit" caveat below

### Security / Sandbox

Docker-based container isolation via "container-use" extension. **BoxLite microVM remains unshipped** (issue #6040 still open) — and BoxLite itself picked up two 2026 CVEs (CVE-2026-46695 permission bypass, CVE-2026-46703 path traversal/RCE via OCI image, fixed in BoxLite v0.9.0). Useful competitive note: DartClaw's Dart-AOT + guard-by-design avoids the microVM attack surface entirely. v1.36.0 also shipped an SSRF fix (removed unused fetch-metadata IPC handler).

### Multi-Model Support

15+ providers directly; via ACP client mode, delegates to any ACP-compatible coding agent.

### Sandbox

Docker-based container isolation via "container-use" extension (per-session isolated containers). BoxLite microVM proposal under consideration (Issue #6040). AAIF added OpenSource Security Committee for vulnerability disclosure. Prompt injection detection, tool permission controls, adversary reviewer features.

### DartClaw Fit

| Aspect | Assessment |
|---|---|
| Protocol | **Excellent** — ACP JSON-RPC over stdio (server + client) |
| Multi-model | **Excellent** — 15+ providers + ACP delegation |
| Runtime dependency | Rust binary (no npm chain) |
| Org backing | **Strong** — Linux Foundation AAIF (no longer Block-proprietary) |
| Bus factor | **Low** — 350+ contributors, institutional governance |
| Sandbox | Good (container-based, BoxLite proposed) |
| `CanonicalTool` mapping | Via ACP fs/terminal handlers (DartClaw-side) |

### Concerns

- Goose's dual client/server model changes the integration pattern — DartClaw would target Goose as ACP server, but Goose itself wraps downstream agents
- Goose binary is large (Rust + TypeScript)
- Some ACP methods still marked unstable
- Repo migration (block → aaif-goose) may cause transient tooling disruption
- **Goose's new hooks system (v1.36.0) narrows DartClaw's differentiator.** Goose is adding in-process PreToolUse policy enforcement. DartClaw's edge is no longer "Goose has no guards" — it must be framed as *policy enforced by a separate, out-of-process, auditable Dart host the harness cannot override*. The reverse-call/guard-by-design argument still holds (host mediates I/O the agent can't bypass), but the gap is closing

---

## 3. Pi (`badlogic/pi-mono`) — Best Protocol Design

TypeScript AI agent toolkit. **~57,700 stars** (up from ~34,300 — explosive sustained growth, ~+23k in ~7 weeks), MIT license. Latest: **v0.78.0** (2026-05-29).

### Breaking Changes Since v0.66.1

**`createAgentSessionRuntime()` is gone.** The closure-based runtime introduced in v0.65.0 was refactored out. The current `agent-loop.ts` (~742 LOC, up from ~695) exports **`agentLoop()` / `agentLoopContinue()`** returning a typed `EventStream<AgentEvent, AgentMessage[]>`. Any DartClaw spec/port referencing `createAgentSessionRuntime` by name is **stale**.

| Version | Date | Breaking / harness-relevant change |
|---|---|---|
| v0.69.0 | 2026-04-22 | TypeBox migrated 0.34.x → **1.x** (tool-schema type signatures change); `terminate: true` tool-result hint skips auto follow-up |
| v0.72.1 | 2026-05-02 | Default agent transport switched to `auto` (provider-chosen) |
| v0.75.0 | 2026-05-17 | **Minimum Node.js raised to 22.19.0** (was 20.6.0) — reinforces DartClaw's zero-npm rationale |
| v0.76.0 | 2026-05-?? | `--session-id` flag (automation-friendly); RPC `bash` gains `excludeFromContext`; bounded provider retries/timeouts |
| v0.77.0 | 2026-05-28 | Harness events renamed: `model_select`→`model_update`, `thinking_level_select`→`thinking_level_update`; new `tools_update` event; tool-registry APIs |
| v0.78.0 | 2026-05-29 | `--name` named startup sessions; `--exclude-tools` selective disablement |

Core loop architecture (dual nested while-loops, steer/follow-up queues, before/after tool hooks, parallel-by-default tools) is **unchanged and still clean to port** — zero Node-specific imports in the loop path.

**Security**: CVE-2026-5556 (CVSS 5.3 Medium) — code injection in extension loading, affects v0.58.0-0.58.4. Current version well past affected range. **No new CVEs.** Vendor non-response to the original disclosure remains a yellow flag. Bus factor improved slightly — 6+ active human contributors now, though still indie-scale (Mario Zechner still dominant).

### RPC Protocol (`--mode rpc`)

The most technically sophisticated JSONL subprocess protocol surveyed:

```bash
pi --mode rpc --provider anthropic --model sonnet --no-session
```

**Breaking change (v0.57.0)**: Strict LF-only JSONL framing. Documents incompatibility with Node's readline (which also splits on U+2028/U+2029). Dart's `LineSplitter` from `dart:convert` is safe.

**Commands** (JSON lines to stdin):

| Category | Commands |
|---|---|
| Prompting | `prompt`, `steer`, `follow_up`, `abort`, `abort_retry` |
| Session | `new_session`, `switch_session`, `fork`, `get_fork_messages`, `get_messages`, `get_state`, `get_session_stats`, `set_session_name`, `export_html` |
| Model | `set_model`, `cycle_model`, `get_available_models` |
| Thinking | `set_thinking_level`, `cycle_thinking_level` |
| Steering modes | `set_steering_mode`, `set_follow_up_mode` |
| Shell | `bash`, `abort_bash` |
| Control | `compact`, `set_auto_compaction`, `set_auto_retry`, `get_commands`, `get_last_assistant_text` |

**Events** (NDJSON from stdout): `agent_start`, `agent_end`, `turn_start/end`, `message_update` (with `text_delta`, `thinking_delta`, `toolcall_delta`), `tool_execution_start/end`, `auto_compaction_start/end`, `auto_retry_start/end`, `extension_error`.

Mid-run steering supported — `steer` interrupts after current tool; `follow_up` queues for after agent completes.

**Context monitoring**: `get_session_stats.contextUsage` provides actual context-window usage — integrates with DartClaw's `ContextMonitor` (no equivalent in Codex or Goose).

### ACP Status

Pi **still does not natively support ACP** — maintainer explicitly declined (Issue #175 CLOSED, no reversal). Mario Zechner stated: "I currently have no need for ACP support" but noted it's "trivial to build an ACP adapter on top of RPC mode." Community adapter [`svkozak/pi-acp`](https://github.com/svkozak/pi-acp) is at **v0.0.27** (2026-05-13, ~410 stars, still MVP-quality) — listed officially on [zed.dev/acp/agent/pi](https://zed.dev/acp/agent/pi). Pi is accessible via ACP through this separate adapter process. Goose lists "Pi ACP" as a provider, confirming the adapter works in practice.

### Multi-Model Support

Broadest coverage (~20+ named providers): Anthropic, OpenAI (incl. Codex), GitHub Copilot, Google Gemini/Vertex/Antigravity, Azure OpenAI, Bedrock, Mistral, Groq, Cerebras, xAI, OpenRouter, Vercel AI Gateway, HuggingFace, Ollama, and more.

### Built-in Tools

7 extensible tools: `read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`. All are `ToolDefinitions` extensible by authors (v0.62.0+).

### DartClaw Fit

| Aspect | Assessment |
|---|---|
| Protocol (native RPC) | **Excellent** — closest to Claude harness, best-in-class design |
| Protocol (via ACP) | Good — via `pi-acp` community adapter |
| Multi-model | **Broadest** (~20+ providers) |
| Context monitoring | **Unique** — `contextUsage` → `ContextMonitor` integration |
| Mid-run steering | **Unique** — `steer`, `follow_up`, thinking level control |
| `CanonicalTool` mapping | **Trivial** — 1:1 name match (`bash`→`shell`, `read`→`file_read`, etc.) |
| Runtime dependency | Node.js >=22.19.0 (philosophical conflict with "zero npm"). See `pi_agent_rust` in "Net-New Entrants" for a zero-npm Rust alternative with the same RPC |
| Bus factor | Medium — ~57.7k stars, 6+ active contributors (improved), Mario Zechner still dominant |

### Implementation Estimate (Native PiHarness)

| Component | Effort | Notes |
|---|---|---|
| `PiHarness` | Low-Medium | Same subprocess lifecycle as Claude, no complex env setup |
| `PiProtocolAdapter` | Low | NDJSON parsing nearly identical to `ClaudeProtocolAdapter` |
| `CanonicalTool` mapping | Trivial | 1:1 name mapping, no inference rules |
| Factory registration | Trivial | One `register('pi', ...)` call |
| Tests | Medium | Protocol parsing + adapter tests (follow Codex patterns) |
| **Total** | **~500-800 LOC** | Smaller than Codex integration |

**Path**: Pi is accessible via AcpHarness (through `pi-acp` adapter) from day one. Native `PiHarness` is only justified if Pi-specific features (mid-run steering, context monitoring, thinking level control) prove valuable enough to warrant a dedicated adapter.

---

## 4. Gemini CLI (Google) — Promising Once Bugs Resolved

Google's official open-source AI agent for the terminal. **~104,700 stars**, Apache 2.0, TypeScript. Latest: **v0.44.1** stable (May 28, 2026), v0.45.0-nightly active.

**Reverse-calls — CONFIRMED, capability-gated.** Source-verified: `packages/cli/src/acp/acpFileSystemService.ts` (`AcpFileSystemService`) calls `connection.readTextFile(...)` / `connection.writeTextFile(...)` (`fs/read_text_file`, `fs/write_text_file`) **only when the client advertises `fs` capabilities**; otherwise falls back to native fs. No ACP terminal reverse-call (shell runs in-process). So DartClaw guards mediate file I/O **iff DartClaw advertises fs capabilities** — see updated Reverse-Call Security Model section.

### Protocol

- **ACP mode**: `gemini --acp` starts ACP server using JSON-RPC 2.0 over stdio (graduated from `--experimental-acp`)
  - Methods: `initialize`, `authenticate`, `newSession`, `loadSession`, `prompt`, `cancel`, `setSessionMode`, `unstable_setSessionModel`
  - Implementation: `packages/cli/src/acp/acpClient.ts`
  - Recent fixes: crash on empty ACP response (#23952), centralized model discovery (#24392), attachment permission prompts in ACP mode
- **Headless**: `gemini -p "prompt"` for non-interactive
- **stream-json**: `--output-format stream-json` for NDJSON event streaming

### Sandbox

**Excellent** — multi-platform:
- macOS: `sandbox-exec` (permissive-open profile)
- Windows: Restricted Tokens + Job Objects + Low Integrity levels
- Linux: gVisor/runsc + Docker/Podman + LXC
- Tool-level sandboxing isolates individual tool executions

### Multi-Model

Primarily Gemini models (Gemini 3 family, Gemini 2.5 Flash). Not natively multi-provider.

### DartClaw Fit

| Aspect | Assessment |
|---|---|
| Protocol | **Good** — ACP JSON-RPC over stdio |
| Sandbox | **Excellent** — best-in-class multi-platform |
| Org backing | **Strong** — Google, CLA-required |
| Multi-model | Limited (Gemini-primary) |
| Runtime dependency | TypeScript/npm |

### Known Issue — STILL OPEN (May 2026)

**stdout contamination bug** (GitHub issue [#22647](https://github.com/google-gemini/gemini-cli/issues/22647)): `--acp` mode outputs plain text ("Loaded cached credentials.") to stdout, corrupting the JSON-RPC stream. **Still OPEN** (label `status/need-retesting`). Fix PR [#25388](https://github.com/google-gemini/gemini-cli/pull/25388) ("keep console patch active in ACP mode") opened 2026-04-14 — **also still open, unmerged 6+ weeks, tagged `help wanted`**. **Active blocker for DartClaw AcpHarness using Gemini CLI** — watch the PR, not the issue.

---

## 5. Qwen Code (Alibaba) — ACP Stable, Reverse-Calls Confirmed

Alibaba/Qwen team's open-source terminal agent. **~24,800 stars** (up from 22,700), **Apache-2.0** (the earlier "MIT, changed from Apache" note was wrong — it has always been Apache-2.0; corrected from LICENSE file), 340+ contributors. TypeScript. Latest: **v0.17.0** (May 29, 2026).

### Protocol

- **ACP mode**: `qwen-code --acp` — native ACP, graduated from `--experimental-acp` on Jan 6, 2026 (PR #1355). First-class feature since v0.12+.
- `qwen-code -p "prompt" --output-format stream-json` — real-time NDJSON event streaming
- `--input-format stream-json` — bidirectional structured I/O (unique among surveyed agents)

**Reverse-calls — CONFIRMED, capability-gated.** Source-verified: `packages/cli/src/acp-integration/service/filesystem.ts` has its own `AcpFileSystemService` (a direct Gemini-CLI fork) — `connection.readTextFile/writeTextFile` reverse-calls gated on `capabilities.readTextFile/writeTextFile`, falling back to native Node fs when absent. **File I/O only** — no ACP terminal reverse-call (shell runs in-process), same as Gemini CLI.

### Known Issue — RESOLVED

**ACP v1/v2 compatibility** (Issue #1502 — `--acp` launched ACP v1 while JetBrains 2025.3+ expected ACP v2): **CLOSED/resolved** between v0.14.3 and v0.17.0. No longer a blocker.

### Multi-Model

Qwen3-Coder family natively; also OpenAI/Anthropic/Gemini-compatible API endpoints, Ollama, custom servers. Qwen OAuth sign-in for 1,000 free requests/day.

### DartClaw Fit

**Good AcpHarness target.** Native ACP, Apache-2.0, active, ACP v2 blocker cleared, confirmed (capability-gated) fs reverse-calls. Bidirectional stream-json provides a fallback protocol path. **Accessible via `AcpHarness`.**

---

## 6. Crush (Charmbracelet) — Watching (ACP PR Open)

Go-based terminal agent from the Charm team (Bubble Tea, Lip Gloss). OpenCode → Crush rename complete. **~24,800 stars** (charmbracelet/crush), multiple active maintainers. Latest: **v0.74.1** (May 29, 2026).

**Note:** The SST-associated rewrite (now `sst/opencode`, ~167k stars, TypeScript/Bun, MIT) is a **separate project** from the Charm fork. It implements an ACP *server* (`@agentclientprotocol/sdk`) for IDEs but uses **direct file I/O** (no reverse-calls) — guards would not mediate it. Not a subprocess-harness candidate for DartClaw.

### Protocol

- **ACP server**: PR [#1769](https://github.com/charmbracelet/crush/issues/1769) is **still a working draft, NOT merged** (~59 upvotes, maintainer commented, no merge timeline). ACP client mode (issue #2091) also open.
- v0.55.0 shipped an "experimental server-client architecture" — Crush's own internal protocol, possible foundation for the ACP PR
- Install: `go install github.com/charmbracelet/crush@latest` (Go native). npm wrapper `@charmland/crush` exists for convenience

### DartClaw Fit

**Still not viable as ACP target** (18 releases later, PR #1769 unchanged in draft status). When it merges, Crush becomes a strong candidate: Go binary (no npm core), Charm team credibility, MCP support. Monitor `charmbracelet/crush#1769`.

---

## 6b. Kimi CLI (Moonshot AI) — New Candidate (Chinese)

Native ACP coding agent from Moonshot AI (China). **~8,800 stars**, Apache 2.0. Latest: **v1.46.0** (May 29, 2026). **Caveat: being wound down** in favor of a rewrite, `kimi-code` (v0.6.0, ~1.4k stars, very early, no ACP yet). Integrate `kimi-cli` only for near-term needs; track `kimi-code` as the successor.

### Protocol

- **Native ACP first-class**: `kimi acp` starts ACP server over stdio. Listed in JetBrains ACP Registry at launch (Jan 28, 2026). Works natively with Zed, JetBrains IDEs.
- API-key based authentication — no subscription OAuth concerns
- **Reverse-calls — CONFIRMED.** Source-verified (`src/kimi_cli/acp/tools.py`): when the client advertises `terminal` capability, Kimi swaps its internal `Shell` tool for a `Terminal` wrapper calling `create_terminal` / `terminal_output` (`terminal/create` + `terminal/output` reverse-calls). **The only surveyed agent that routes shell execution through reverse-calls** (others gate only file I/O). Capability-gated like the rest.

### Features

Shell command mode, code read/edit/execute, MCP tool support, web fetch/search, VS Code extension, zsh shell integration.

### DartClaw Fit

| Aspect | Assessment |
|---|---|
| Protocol | **Good** — native ACP, first-class, no adapter needed |
| License | **Apache-2.0** — permissive |
| Auth model | **Clean** — API-key based, no subscription complications |
| Runtime dependency | TypeScript/npm |
| Org backing | Moonshot AI, China (well-funded, active development) |
| Stars | 8.8k |
| Reverse-call model | **Confirmed** — `terminal/*` (capability-gated). Strongest shell-mediation story, but project is being sunset for `kimi-code` |

---

## 6c. Mistral Vibe (Mistral AI) — Documented Option (French)

Native ACP coding agent from Mistral AI (France). **~4,343 stars**, Apache 2.0, Python. Latest: **v2.13.0** (May 29, 2026).

### Protocol

- **Native ACP**: `vibe-acp` separate entrypoint binary (not a flag on `vibe`). Directly extends `acp.Agent` from the ACP Python SDK. `use_unstable_protocol=True` — tracks ACP unstable features.
- Line-buffered stdio — correct for NDJSON subprocess communication.
- **Serial turns only**: concurrent prompts explicitly rejected.

### ACP Method Support

| Method | Status |
|--------|--------|
| `initialize` | Implemented |
| `session/new`, `session/load`, `session/list` | Implemented |
| `session/prompt` | Implemented (streaming via `session/update`) |
| `session/cancel` | Implemented |
| `set_session_mode`, `set_session_model`, `set_config_option` | Implemented |
| `session/close`, `session/fork` | **Now implemented** (added since the April review) |
| `authenticate` | NOT implemented (auth via env var before process start) |

### Reverse-Calls — CONFIRMED (capability-gated) — BASELINE CORRECTION

**The April baseline was wrong.** Source-verified (`vibe/acp/acp_agent_loop.py` `_get_acp_tool_overrides`, plus `vibe/acp/tools/builtins/{bash,read_file,write_file}.py`): when the client advertises capabilities, Vibe swaps its core tools for ACP override tools that issue reverse-calls:
- `terminal` capability → `bash` override calls `create_terminal` / `terminal_output` / `release_terminal` / `wait_for_terminal_exit` / `kill_terminal` (**full terminal lifecycle** — the most complete terminal reverse-call surface of any surveyed agent).
- `fs.read_text_file` → `read_file` override calls `read_text_file`; `fs.write_text_file` → `write_file`/`search_replace` overrides call `write_text_file`.

**When a capability is absent**, the override is not loaded and the core tool runs direct Python `asyncio.create_subprocess_shell` / native file I/O — guards bypassed. So Vibe is now a **legitimate guard-mediated target on par with Goose for I/O — provided DartClaw advertises fs + terminal capabilities.** This flips its prior "black box, container-isolation-only" classification.

### Multi-Model

Mistral models by default (Devstral-2, Devstral-small, local llama.cpp). OpenAI-compatible providers configurable via `config.toml` but no built-in provider library — manual setup required.

### DartClaw Fit

| Aspect | Assessment |
|---|---|
| Protocol | **Good** — native ACP, but missing `session/close` |
| License | **Apache-2.0** — permissive |
| Auth model | **Clean** — `MISTRAL_API_KEY` env var |
| Runtime dependency | **Python 3.12+** or PyInstaller binary (~40-100MB) |
| Org backing | Mistral AI (France), well-funded |
| Security model | **Good for DartClaw (revised)** — capability-gated reverse-calls for fs + full terminal lifecycle; guards mediate if DartClaw advertises caps |
| Stars | 4.3k |
| Contributors | small team (Mistral-internal) |

### Revised Standing — Secondary Western Target (upgraded)

The April "do not prioritize — guards bypassed" rationale no longer holds. Remaining reasons it is **secondary** rather than first:

1. **Python 3.12 dependency** → heavier than Goose's Rust binary
2. **Small team** → maintenance tied to Mistral's product roadmap
3. **Mistral-primary** → limited multi-provider value compared to Goose (15+ providers)

But it is now a **valid second target after Goose** to prove the guard-mediation model on a *second*, independently-implemented reverse-call agent: Western (French) provenance, Apache-2.0, strong Devstral coding models, `session/close`+`fork` now implemented, AGENTS.md support, and the most complete `terminal/*` reverse-call surface surveyed.

---

## 7. Custom DirectApiHarness (Pure Dart) — "Focused Harness"

> **Status (2026-05-30)**: Technically feasible; the primary historical blocker (context-window management) is now **largely dissolved** by server-side compaction GA. Deferred for strategic reasons — AcpHarness gives better ROI first. **Caveat: the Dart SDK ecosystem is churning hard** (see below) — pin versions and budget for breaking-major upgrades.

Implement `AgentHarness` in Dart, calling LLM APIs directly. A **focused harness** supporting 2-3 providers with only the tools DartClaw needs, leveraging existing infrastructure.

### Dart LLM SDK Ecosystem (May 2026) — major version churn

All three target providers still rely on community Dart clients by the same verified publisher (`davidmigloz`) — **no official first-party Dart SDK from Anthropic/OpenAI/Google has appeared**, so this remains a community-dependency risk. Every client jumped multiple breaking majors in ~7 weeks:

| SDK | Apr baseline | **Now** | Notable new capability (harness-relevant) |
|---|---|---|---|
| `anthropic_sdk_dart` | v1.4.2 | **v4.0.0** (2026-05-29) | +3 breaking majors. Claude Opus 4.8, **Memory Stores**, **Session Threads + multiagent orchestration** (v3.0.0), **`TokenTaskBudget`/`OutputConfig.taskBudget` client-side compaction budgets** (v2.1.0), mid-conversation system messages, reasoning-token breakdown. Requires Dart SDK ≥3.9.0. Audit every switch-on-sealed-union callsite against v2/v3/v4 breaks |
| `openai_dart` | v4.0.1 | **v6.0.0** (2026-05-24) | +2 breaking majors. GPT-5.5, **`prompt_cache_retention`**, Realtime GA, reasoning-effort `none`/`minimal`/`xhigh` |
| `googleai_dart` | v5.0.1 | **v7.0.0** (2026-05-24) | +2 breaking majors. Per-modality output config, multimodal File Search/RAG, Interactions API restructure |

### MCP Client

| Package | Version | Notes |
|---|---|---|
| `mcp_dart` | **v2.2.0** (2026-05-28) | Still `2025-11-25` spec (no new MCP spec). Adds OAuth client discovery (PKCE S256), stricter JSON-RPC boundary validation. Breaking: task cancellation now returns final task state |

### Context Management — primary blocker now dissolved

Server-side compaction is GA and removes the heaviest part of the original DirectApiHarness scope:
- **Anthropic**: `compact_20260112` (header `compact-2026-01-12`), default trigger 150k tokens, recommended over client-side. Exposed in `anthropic_sdk_dart` (TokenTaskBudget since v2.1.0).
- **OpenAI**: Responses API `context_management.compact_threshold` (launched 2026-02-11); `prompt_cache_retention` surfaced in `openai_dart` v5.0.0 — verify full `context_management` field exposure against source.
- **Google**: **no compaction equivalent** — only context caching (explicit/implicit). A Gemini provider needs client-side token-budget management.

So Layer 5's burden shrinks to provider-specific config plumbing for the two providers that support it, plus client-side budgeting for Gemini.

### Focused Harness Architecture

**Layer 1 — Provider Adapters** (3 files, ~100-150 LOC each):
- `AnthropicApiAdapter` → `anthropic_sdk_dart`
- `OpenAiApiAdapter` → `openai_dart`
- `GoogleApiAdapter` → `googleai_dart`

**Layer 2 — Agentic Loop** (~200-300 LOC):
- `DirectApiTurnRunner`: `tool_use` → `tool_result` cycle with guard chain hooks at each iteration

**Layer 3 — Core Tools** (~6-7 tools, ~150-300 LOC total):
Read, Write, Edit, Bash (reuses `CommandGuard`/`FileGuard`), Glob, Grep (shells to `rg`), WebFetch (reuses existing tool)

**Layer 4 — MCP Client** (~50 LOC):
`mcp_dart` connects to DartClaw's internal MCP server

**Layer 5 — Context Management**:
Pre-turn budget via `countTokens()` API, soft threshold heuristic (÷3.5), existing `ContextMonitor`/`ResultTrimmer` reuse

### Effort Estimate

| Scope | LOC | Timeline |
|---|---|---|
| Anthropic-only | ~1,000-1,500 | 1-2 sprints |
| + OpenAI adapter | +~150 | |
| + Google adapter | +~150 | |

### Architectural Lessons from Open-Source Harness Implementations

Based on analysis of Codex, Goose, Aider, Cline, OpenHands, and Continue source code:

**Adopt**:
- **Streaming-first model (Goose pattern)**: Return `Stream<AgentEvent>` from harness `reply()`. Idiomatic Dart, maps to SSE delivery
- **ToolHandler trait with pre/post hooks (Codex pattern)**: Formalizes the interface so DirectApiHarness calls the same hook pipeline as existing JSONL harness
- **Tiered compaction (Goose)**: Full history compaction at 80% context window + batched tool-pair summarization for long tool chains within a turn
- **`pending_actions` queue (OpenHands)**: When LLM returns multiple tool calls, queue and execute one per step. Makes the loop deterministic
- **Incremental split-point summarization (Aider)**: Keep tail verbatim, summarize head. More robust than replacing entire history
- **Approval policy as a per-task enum (Codex)**: `AskForApproval { Never, OnFailure, OnRequest, UnlessTrusted, Granular }` — cleaner than boolean

**Avoid**:
- Recursive call pattern (Cline) — use explicit `while` loop
- Process-level MCP singletons (Continue) — wrong for multi-session server
- Text-parsing edit formats (Aider) — use native `tool_use` blocks

**Best reference implementation**: Goose's `crates/goose/src/agents/agent.rs` (`reply_internal` method) — streaming, MCP-native, permission-aware, closest structural match to what a Dart DirectApiHarness needs.

### When to Build

- When "no subprocess runtime dependency" becomes concrete (embedded, cloud functions, edge)
- When DartClaw needs providers that no existing harness supports
- When Pi's RPC protocol stability concern materializes
- When DartClaw positions as a true SDK/framework rather than a wrapper
- As a lightweight harness for non-coding use cases (API agents, chatbots, constrained profiles)

**Timing**: After AcpHarness. The value proposition is strongest when combined with DartClaw's existing multi-provider infrastructure.

---

## 8. Deep Agents (LangChain) — Deprioritized (Confirmed)

**~19,900 stars** (up from 17,228 — +15.7%), Python. SDK **0.5.1 stable** shipped April 7, 2026. CLI **0.0.35**. 2,737 contributors. MIT license.

### What Shipped in 0.5.0/0.5.1

- Legacy subagents API removed (breaking). Async subagents now stable
- `LangSmithSandbox` ported from CLI to SDK
- Context management: oversized `HumanMessage` eviction, compaction offloads to `/conversation_history/{thread_id}.md`
- Recursion limit raised to 10,000 for deep task trees
- `artifacts_root` on `CompositeBackend` for cross-backend file artifacts
- `interrupt_on` inheritance from parent to subagents (human-in-the-loop propagation)

### CLI Headless Mode (0.0.35)

```bash
deepagents -n "task"              # non-interactive, exit when done
deepagents -n "task" -q           # quiet: only final response to stdout
deepagents -n "task" --no-stream  # buffer full response, write at once
deepagents -n "task" -y -S all    # auto-approve + all shell commands
echo "task" | deepagents          # piped stdin auto-triggers non-interactive
```

**Improved**: "Agent-friendly UX for scripted/headless workflows" (#2271) is an explicit 0.0.35 feature.

**Still no structured output for agent responses**: `--json` only covers management subcommands (agents list, threads list). Agent output is plain text. No `--output-format stream-json` equivalent. `-q` gives clean text (no TUI decoration) but still not structured.

**New**: `DEEPAGENTS_CLI_` env var prefix for cleaner subprocess namespacing. `/reload` refreshes config without restart.

### ACP Support

- **Python `deepagents-acp`**: Now at **v0.0.5** (was v0.0.4). `AgentServerACP` wraps `create_deep_agent()` as ACP server. Dynamic model switching mid-session. `deepagents --acp` CLI flag runs as ACP server over stdio directly — no separate script needed
- **JS `deepagents-acp`**: Not a separate package. JS SDK has no ACP integration
- **Assessment**: ACP path is the closest to subprocess integration, but editor-centric semantics (sessions, config options, model switcher) map awkwardly to DartClaw's task-oriented harness model

### Built-in Tools (13)

`ls`, `read_file`, `write_file`, `edit_file`, `glob`, `grep`, `execute` (sandbox), `web_search` (Tavily), `fetch_url`, `task` (subagent dispatch), `ask_user`, `compact_conversation`, `write_todos`

### Sandbox Backends (6)

`none` (local), `langsmith`, `agentcore` (AWS Bedrock, new), `modal`, `daytona`, `runloop`

### Multi-Model (21+ providers)

Anthropic, OpenAI, Azure, Gemini API, Vertex AI, Bedrock, Ollama, Groq, Mistral, DeepSeek, xAI, OpenRouter, **LiteLLM** (now first-class — access to any model via single adapter), and 8+ more.

### MCP Status

- CLI: auto-discovers `.mcp.json`, `--mcp-config`, `--trust-project-mcp` flags. Works well
- SDK: manual wiring via `langchain-mcp-adapters` (`MultiServerMCPClient` → `get_tools()`)
- **`MCPMiddleware` (issue #2127)**: Open feature request, no committed timeline. Well-designed proposal but no implementation

### Why Still Deprioritized

1. **No structured event stream** — agent output is plain text, not JSONL/stream-json. A Dart host gets an opaque blob
2. **No mid-run steering** — `QueueLookaheadMiddleware` (#2104) only works on LangGraph Platform, not subprocess
3. **ACP is editor-centric** — session/config semantics don't map to DartClaw's task model. Implementing ACP client in Dart for this alone is poor ROI
4. **No tool approval hooks** — `-y` is all-or-nothing. No `PreToolUse`/`PostToolUse` equivalent in subprocess interface
5. **Python dependency chain** — conflicts with DartClaw's zero-npm/minimal-deps philosophy

### What Would Change the Assessment

- `--output-format stream-json` flag for agent responses (analogous to Claude Code)
- `MCPMiddleware` shipped with clean subprocess semantics
- Tool approval hooks exposed via the subprocess/ACP interface

### References

- [langchain-ai/deepagents](https://github.com/langchain-ai/deepagents) — ~19,900 stars
- [deepagents on PyPI](https://pypi.org/project/deepagents/) — v0.5.1
- [deepagents-cli on PyPI](https://pypi.org/project/deepagents-cli/) — v0.0.35
- [deepagents-acp on PyPI](https://pypi.org/project/deepagents-acp/) — v0.0.5
- [CLI overview](https://docs.langchain.com/oss/python/deepagents/cli/overview)
- [CLI providers](https://docs.langchain.com/oss/python/deepagents/cli/providers)
- [QueueLookaheadMiddleware PR #2104](https://github.com/langchain-ai/deepagents/pull/2104) — merged, LangGraph Platform only
- [MCPMiddleware issue #2127](https://github.com/langchain-ai/deepagents/pull/2127) — open, no timeline

---

## 9. Claw Code — NOT RECOMMENDED

**177,779 stars** (fastest repo to 100k), Rust. Created 2026-03-31 (8 days old). 2 human contributors + AI agents.

**Critical concerns**:
- Built using a 59.8 MB source map accidentally shipped by Anthropic on 2026-03-31 in `@anthropic-ai/claude-code` v2.1.88 npm package, leaking ~512,000 lines of TypeScript. Developer used this as architectural reference. **Legal status is disputed**
- **No LICENSE file** in the repository. `Cargo.toml` claims MIT but no corresponding file exists
- No versioned releases (v0.1.0, `publish = false`)
- No formal JSONL/JSON-RPC subprocess protocol — `--output-format json` produces a single blob per turn, not streaming events
- Single-developer bus factor (2 humans, effectively 1 + AI agents doing bulk of work)
- Suppressed Rust warnings across codebase (`#![allow(dead_code, unused_imports, ...)]`) — scaffolding-quality code
- Permission prompting requires a terminal (no headless approval flow)
- No OS-level sandbox beyond basic `unshare` on Linux

**Positive signals**: Well-designed plugin/hook system, multi-provider support (Anthropic + xAI + OpenAI-compat + DashScope), ambitious roadmap for structured session control. Monitor for headless protocol development.

**Do not pursue for integration**. Legal provenance risk and missing license make this unsuitable for production use. Some design patterns (WorkerBootStateMachine lifecycle, typed LaneEvent schema, TaskPacket format) are worth noting as inspiration.

---

## 10. Not Suitable for Harness Use

These agents lack structured subprocess protocols:

| Agent | Stars | Output | Why Not |
|---|---|---|---|
| **Aider** | 43k | Text stdout only | No JSON/JSONL output; fire-and-forget CLI only |
| **Continue CLI** | 32.4k | Text stdout (`-p`) | CI/PR review tool, not a subprocess harness |
| **Copilot CLI** | 9.5k | ACP (replacing removed `--headless --stdio`) | **Proprietary license**; breaking API changes without deprecation |

---

## 11. Net-New Entrants (May 2026 discovery pass)

Surfaced in the 2026-05-30 freshness sweep. *Web-sourced; star counts/claims need a confirmation pass before any are scheduled — treat as leads.*

| Project | Lang / License | Stars | Protocol | Relevance to DartClaw |
|---|---|---|---|---|
| **`pi_agent_rust`** ([Dicklesworthstone](https://github.com/Dicklesworthstone/pi_agent_rust)) | Rust, MIT(+Rider) | ~1.1k | Line-delimited JSON RPC (Pi-compatible: `prompt`/`steer`/`follow-up`/`abort`) | **Highest practical value.** A clean-room Rust port of Pi with the same RPC surface — a **zero-npm subprocess target** that sidesteps Pi's Node 22.19 dependency, *and* a cross-check port-source for `DirectApiHarness`. QuickJS capability-gated extensions + orphan-process hygiene worth studying |
| **`zot`** ([patriceckhart](https://github.com/patriceckhart/zot)) | Go, MIT | ~129 (brand new) | NDJSON RPC over stdio (documented wire format, reference clients) | Most architecturally aligned net-new find: Go binary (no npm), structured subprocess protocol, swarm mode, auto-compaction at 85%, JSONL tree-branching sessions, multi-provider. Tiny/unproven — watch |
| **IronClaw** ([nearai](https://github.com/nearai/ironclaw)) | Rust, MIT/Apache-2.0 | ~12.2k | Standalone runtime (not a subprocess harness) | **Best security-layer reference.** WASM sandbox for untrusted tools, capability-based permissions, credential injection at host boundary with leak detection — directly applicable to DartClaw's guard framework. NEAR AI backing |
| **NullClaw** ([nullclaw](https://github.com/nullclaw/nullclaw)) | Zig, MIT | ~7.6k | JSON-RPC 2.0 / A2A v0.3.0 | Philosophical mirror: 678KB static binary, vtable-per-subsystem, ChaCha20-Poly1305 key encryption, pluggable sandboxing. Peer runtime, not integrable — design inspiration for minimal-footprint security-by-design |
| **`wanman`** ([chekusu](https://github.com/chekusu/wanman)) | TS, Apache-2.0 | ~608 | JSON-RPC supervisor over Claude Code + Codex subprocesses | Concrete `HarnessPool` prior art: per-agent worktree + `$HOME` isolation, SQLite supervisor state, async message bus with steer/follow-up priorities, per-agent cost tracking |

Also noted (lower relevance): **OpenHarness** (HKUDS, Python, ~13.3k, `stream-json` output but no subprocess RPC), **OpenHands Software Agent SDK** (composable-harness design reference), **AWS CLI Agent Orchestrator** (MCP + tmux multi-provider reference). No net-new **Dart-native** agent runtime exists — DartClaw remains alone in that niche.

*Caveat on protocol landscape: the discovery sweep conflated "Kiro ACP" as a separate standard with "19 agents" — this is the **same** ACP measured live at 45 agents in §1. There is one ACP (agentclientprotocol.com). Disregard the separate-standard framing.*

---

## Reverse-Call Security Model — Critical Distinction

**Not all ACP agents use the ACP reverse-call model for file I/O and terminal operations.** This has profound implications for DartClaw's security architecture:

| Agent | Uses ACP `fs/*`/`terminal/*` reverse-calls? | Surface | DartClaw Guard Mediation |
|-------|----------------------------------------------|---------|--------------------------|
| **Goose** | **Yes** | fs + terminal | Guards mediate **by design** |
| **Mistral Vibe** | **Yes** (capability-gated) — *corrected* | fs + **full terminal lifecycle** (most complete surveyed) | Mediated **iff host advertises caps**; else direct Python I/O |
| **Kimi CLI** | **Yes** (capability-gated) — *verified* | terminal/create + terminal/output | Mediated **iff host advertises caps**; only agent routing *shell* via reverse-calls |
| **Qwen Code** | **Yes** (capability-gated) — *verified* | fs only (no terminal) | fs mediated **iff host advertises caps**; shell always in-process |
| **Gemini CLI** | **Yes** (capability-gated) — *verified* | fs only (no terminal) | fs mediated **iff host advertises caps**; shell always in-process |

**CRITICAL new finding — reverse-calls are capability-gated, not unconditional.** Every confirmed agent (Gemini, Qwen, Vibe, Kimi) loads its ACP override tools **only when the client advertises the matching `fs` / `terminal` capability during ACP `initialize`.** If the host stays silent, the agent silently falls back to direct in-process I/O and **guards are bypassed.** This is a load-bearing implementation requirement that was absent from the April analysis:

> **`AcpHarness` MUST advertise `fs/*` and `terminal/*` capabilities in its ACP `initialize` response, or DartClaw's guards never fire.** Silence = fallback = bypass. This must be a hard requirement (and a test) in the 0.18 AcpHarness FIS.

**Implication**: The value proposition of `AcpHarness` over a plain subprocess harness is the security model inversion — but only realized when the host opts in via capability advertisement. Agents lacking reverse-calls for a given operation (e.g. shell, for Gemini/Qwen) still need container isolation (Docker + `network:none`) as the boundary for that operation — same as `ClaudeCodeHarness`.

**Recommendation**: First `AcpHarness` target remains **Goose** (cleanest reverse-call model, no per-op gaps). **Mistral Vibe is now a strong second** to prove mediation on an independently-implemented agent (and it covers the full terminal lifecycle). Verify capability advertisement end-to-end before trusting guard coverage on any of them.

---

## Comparison Matrix (Updated May 2026)

| Dimension | AcpHarness (universal) | Goose (via ACP) | Mistral Vibe (via ACP) | Kimi CLI (via ACP) | Qwen Code (via ACP) | Pi (native RPC) | Gemini CLI (via ACP) | DirectApiHarness |
|---|---|---|---|---|---|---|---|---|
| Protocol | ACP JSON-RPC 2.0 | ACP native (client+server) | ACP native (`vibe-acp`) | ACP native | ACP native | JSONL RPC (best design) | ACP native | N/A (in-process) |
| Implementation | ~800-1200 LOC | Included in AcpHarness | Included in AcpHarness | Included in AcpHarness | Included in AcpHarness | ~500-800 LOC | Included in AcpHarness | ~1,000-1,500 LOC |
| **ACP reverse-calls** | Per-agent (host must advertise caps) | **Yes** ✓ fs+term | **Yes** ✓ fs+term (gated) | **Yes** ✓ term (gated) | **Yes** ✓ fs (gated) | N/A | **Yes** ✓ fs (gated) | N/A |
| Agents supported | **45** | 1 (Goose) | 1 (Vibe) | 1 (Kimi) | 1 (Qwen) | 1 (Pi) | 1 (Gemini CLI) | N/A |
| Multi-model | Per-agent | 15+ | Mistral-primary | Moonshot models | Qwen + compat | ~20+ | Gemini-primary | 3 (Anthropic/OpenAI/Google) |
| `session/close` | Per-agent | Implemented | **Now implemented** | Unknown | Unknown | N/A | Unknown | N/A |
| Runtime dependency | Per-agent binary | Rust binary | Python 3.12+ | TypeScript/npm | TypeScript/npm | Node.js >=22.19.0 | TypeScript/npm | **None** (pure Dart) |
| Org backing | Per-agent | AAIF/Linux Foundation | Mistral AI (France) | Moonshot AI (China) | Alibaba (China) | ~indie (Mario) | Google | Internal |
| Stars | N/A | 46.1k | 4.3k | 8.8k (sunsetting) | 24.8k | 57.7k | 104.7k | N/A |
| ACP blocker | N/A | None | None (session/close now done) | None (project sunsetting) | None (ACP v2 resolved) | Community adapter only | stdout bug #22647 OPEN | N/A |

---

## Assessment and Priority Order (Updated 2026-05-30)

**Scheduled for 0.18 milestone — Universal Agent Harness.**

### 0. Hard requirement for all ACP targets — advertise capabilities

`AcpHarness` **must advertise `fs/*` and `terminal/*` capabilities in its ACP `initialize` response.** All surveyed agents gate reverse-calls on host-advertised capabilities; silence = direct in-process I/O = guards bypassed. Make this a FIS requirement with an end-to-end test that proves a guarded read/write/exec actually traversed the host handler.

### 1. AcpHarness — Build First (0.18 Phase A)

**~800-1200 LOC, 45 agents, one adapter for all**. The highest-leverage investment. **ACP client sourcing is settled in the dedicated [acp-client-library](../acp-client-library/) trade-off (future ADR-037): build the client from scratch (~350–450 LOC on `json_rpc_2`)** rather than depend on `acp_dart` v0.4.0 (solo author, bus factor 1, ~3mo dormant) or `dart_acp` (eliminated — abandoned at v0.1.1). Use `dart_acp` only as a reference for pluggable `fs/`, `terminal/`, permission provider shapes — they map directly to DartClaw's guards. **Watch MCP-over-ACP** (RFD v0.13.0) — if it stabilizes it becomes the cleaner mechanism for host-mediated tool injection.

### 2. Goose — First ACP Test Target (0.18 Phase A)

**Still the correct first target** — cleanest reverse-call model (fs + terminal, no per-op gaps), validating guard-by-design. Rust binary (no npm/Python), AAIF/Linux Foundation governance (46.1k stars), 15+ providers, `session/close`/`resume` stable. Note: Goose's new v1.36.0 hooks system means it is also building in-process policy — DartClaw's edge must be framed as *out-of-process, host-enforced, non-overridable*. Register as `HarnessFactory.register('goose', AcpHarness(...))`.

### 3. Mistral Vibe — Strong Second Target (upgraded from "black box")

**Reclassified.** Source-verified to use capability-gated reverse-calls for **fs + the full terminal lifecycle** (most complete surveyed), and `session/close`/`fork` are now implemented. Native `vibe-acp`, Apache-2.0, Western (French), strong Devstral coding models. Now a valuable second target to prove guard mediation on an independently-implemented agent. Remaining downsides: Python 3.12 dependency, Mistral-primary models. Register with `supportsSessionClose: true, usesAcpReverseCalls: true` (and ensure caps are advertised).

### 4. Qwen Code / Kimi CLI — Additional ACP Targets (reverse-calls verified)

Both verified to use capability-gated reverse-calls. **Qwen Code**: Apache-2.0, fs reverse-calls only (shell in-process — needs container isolation for shell), ACP v2 blocker resolved — solid target. **Kimi CLI**: Apache-2.0, terminal reverse-calls (cleanest shell mediation) **but the project is being sunset for `kimi-code`** — integrate only for near-term use and track the successor.

### 5. Pi — via AcpHarness (upgrade to native later if needed)

Pi is accessible via AcpHarness through the `pi-acp` community adapter. If Pi-specific features (mid-run steering, context monitoring, thinking level control) prove valuable, build dedicated `PiHarness` (~500-800 LOC) as an upgrade path against the current `agentLoop()` / `agentLoopContinue()` API (the v0.65 `createAgentSessionRuntime()` was removed in a later release).

### 6. DirectApiHarness — After AcpHarness

~1,000-1,500 LOC (Anthropic-only), zero deps, full control. Build when "no subprocess" becomes a concrete need.

### 7. Deep Agents — Only via HTTP+SSE, only for ML/NLP

Subprocess model not recommended. Only revisit if Python-hosted agent runtime needed.

### 8. Claw Code — Do Not Pursue

Legal provenance risk from leaked source code. Not suitable for production.

---

## Claude Code Harness — Recent Improvements (updated 2026-04-11)

Not a "new" harness, but important updates to the existing `ClaudeCodeHarness`. Claude Code is now at **v2.1.158** (~2026-05-30). The SDK has been renamed from "Claude Code SDK" to **"Claude Agent SDK"** with Python support (`claude-agent-sdk` on pip). **No Dart SDK exists or is planned** — DartClaw's direct JSONL approach remains the correct architecture.

**Since v2.1.101 — harness-relevant deltas:**
- New hook capabilities: `args: string[]` exec form (spawns hook without a shell — avoids injection), `continueOnBlock: true` (feeds PostToolUse rejection reason back to Claude), `MessageDisplay` hook (transform/hide assistant text), `SessionStart → reloadSkills`, `EnterWorktree` mid-session switch.
- Subprocess env: `CLAUDE_CODE_SESSION_ID` in Bash env, `CLAUDE_PROJECT_DIR` in MCP stdio env, OTEL vars no longer leaked to subprocesses, `CLAUDE_CODE_SCRIPT_CAPS` per-session script cap.
- Dynamic workflows (v2.1.154): "orchestrate work across tens to hundreds of agents"; lean system prompt now default.
- **Billing note (operational):** from **2026-06-15**, `claude -p` on subscription plans draws from a separate monthly "Agent SDK credit" distinct from interactive usage — relevant to DartClaw's cost model and operator docs.

### Key New Flags and Features

| Feature | Version | DartClaw Implication |
|---|---|---|
| **`--bare` flag** | v2.1.81 | Skip hooks/skills/plugins/MCP/CLAUDE.md discovery. **Will become default for `-p` in future release.** DartClaw should proactively evaluate adding this to spawn args |
| `--fallback-model` | Recent | Automatic fallback to specified model when default is overloaded (print mode only) |
| `--max-budget-usd` | Recent | Maximum dollar amount before stopping (print mode only) — complements DartClaw's token budgets |
| `--max-turns` | Recent | Limit agentic turns (print mode only) |
| `--json-schema` | Recent | Validated JSON output matching a schema (print mode only) |
| `--exclude-dynamic-system-prompt-sections` | Recent | Move per-machine sections to first user message for better prompt-cache reuse across users |
| `--replay-user-messages` | Recent | Re-emit user messages from stdin on stdout for acknowledgment |
| `--system-prompt-file` / `--append-system-prompt-file` | Recent | File-based system prompt injection (avoids command-line length limits) |
| `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1` | Recent | Remove built-in git workflow instructions from system prompt |
| `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` | v2.1.83 | **Already shipped in 0.14.6**. Also adds PID namespace isolation on Linux |
| `system/api_retry` event | Recent | New stream event before API retries — DartClaw should handle or skip gracefully |
| `PermissionDenied` hook | v2.1.89 | Wire into governance/audit pipeline |
| Conditional `if:` hook filtering | v2.1.91 | Reduce hook subprocess overhead |
| `PreToolUse` → `defer` | v2.1.78 | Pause at tool call, resume with `--resume`. Richer approval flows |
| `PreToolUse` → `updatedInput` for `AskUserQuestion` | v2.1.85 | Answer agent questions programmatically without TTY |
| `TaskCreated` hook | v2.1.84 | React to agent-spawned sub-tasks |
| `MCP_CONNECTION_NONBLOCKING=true` | v2.1.89 | Skip MCP connection wait; bound at 5s |
| Native install (recommended) | Recent | `curl -fsSL https://claude.ai/install.sh | bash` — npm no longer primary |

### Agent Teams (Experimental)

Claude Code v2.1.32+ supports **Agent Teams** (`CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1`): multiple independent sessions coordinated via shared task list and mailbox. Teammates communicate directly via file-based task lists at `~/.claude/tasks/{team-name}/`. New hooks: `TeammateIdle`, `TaskCreated`, `TaskCompleted`. No session resumption for in-process teammates; no nested teams.

### Risk: `--permission-prompt-tool stdio`

DartClaw uses `--permission-prompt-tool stdio` to route permission prompts through the JSONL protocol. The official docs now show MCP tool names as the primary pattern. The `stdio` value may be undocumented/legacy. **Verify in 2.1.x builds** — if deprecated, DartClaw needs an MCP-based permission handler.

---

## Codex CLI — Recent Improvements

Latest stable: **v0.135.0** (2026-05-28), up from v0.118.0.

Notable protocol evolution (carried + new):

- **App Server JSON-RPC 2.0 formalization**; `ClientResponse` generic response type (v0.118.0) — still relevant to CodexHarness deserialization.
- **`spawn v2`** (mandatory task name) — first-class multi-agent spawning.
- **v0.133.0**: subagent start/stop hooks + tool execution lifecycle events; permission-profile list APIs + inheritance.
- **v0.132.0**: `thread/compact` async-trigger RPC; richer handle-based `TurnResult`; `codex exec resume --output-schema`.
- **v0.135.0**: memory runtime state moved into a dedicated SQLite DB; thread-coordination enhancements.
- Unix socket transport added; WebSocket still experimental.
- **Known bug #24347**: child-process leak on JSON-RPC transport close (against v0.132.0).

**DartClaw action items**: (1) Verify CodexHarness deserialization against the current `ClientResponse`/`TurnResult` shapes. (2) **Check CodexHarness does explicit transport-close cleanup** to avoid the #24347 child-process leak. (3) Existing CodexHarness could adopt the subagent lifecycle hooks for richer HarnessPool observability.

---

## Changelog

- **2026-05-30**: Freshness-delta pass (parallel research). **ACP spec v0.11.5 → v0.13.4**: `session/close`+`resume`+`logout` now stable; **MCP-over-ACP RFD (v0.13.0)** flagged as strategic watch. Registry **34 → 45 agents** (Junie, Grok Build, Poolside, Factory Droid, etc.). **Critical new finding: ACP reverse-calls are capability-gated** — Gemini/Qwen/Vibe/Kimi all fall back to direct I/O unless the host advertises `fs`/`terminal` caps in `initialize`; added as a hard AcpHarness requirement. **Mistral Vibe baseline corrected** — source-verified to use capability-gated reverse-calls (fs + full terminal lifecycle) + `session/close`/`fork` now implemented → upgraded from "black box" to strong second target. Goose v1.30→v1.36.0 (hooks system narrows DartClaw's differentiator). Pi v0.66.1→v0.78.0 (`createAgentSessionRuntime` removed → `agentLoop()`; Node floor 22.19; event renames; ~57.7k stars). Gemini #22647 still open (fix PR #25388 unmerged 6wks). Qwen ACP v2 resolved, license corrected to Apache-2.0. Kimi being sunset for `kimi-code`. **Dart SDK churn**: anthropic_sdk_dart v1.4.2→v4.0.0, openai_dart→v6.0.0, googleai_dart→v7.0.0; **context-management blocker dissolved** by server-side compaction GA (Anthropic+OpenAI). Codex v0.118→v0.135.0 (child-proc leak #24347). Claude Code v2.1.101→v2.1.158 (new hooks; Agent SDK credit from 2026-06-15). Added §11 Net-New Entrants (pi_agent_rust, zot, IronClaw, NullClaw, wanman). `dart_acp` still stagnant.
- **2026-04-11**: Comprehensive refresh for 0.18 milestone. ACP ecosystem: 34 agents (up from 28), v0.11.5. Goose migrated to aaif-goose (41.1k stars), now dual client/server. Added Kimi CLI (native ACP, Apache-2.0, v1.31.0) and **Mistral Vibe** (native ACP, Apache-2.0, French, v2.7.4) sections. Qwen Code upgraded from "Watching" to ACP target (native --acp stable since Jan 2026, MIT, v0.14.3). Crush ACP PR #1769 still open. Pi v0.66.1 with createAgentSessionRuntime() API and Anthropic subscription billing warning. Gemini CLI stdout bug still open. dart_acp stagnant at v0.1.1. Claude Code v2.1.101: Agent SDK rename, --bare flag, native install, Agent Teams, new flags. **Added "Reverse-Call Security Model" section** — critical finding: not all ACP agents use reverse-calls (Vibe performs direct I/O, bypassing guards). Priority reordered: **Goose first** (validates guard-by-design model), Mistral Vibe secondary (no reverse-calls), Kimi/Qwen pending verification.
- **2026-04-08**: Major update. Added Goose (39.6k stars, ACP native, AAIF, strongest new candidate), Gemini CLI (101k stars, ACP, excellent sandbox, stdout-contamination bug blocks integration), Qwen Code (20.6k stars, bidirectional stream-json), Crush/OpenCode (122k+ stars, ACP server, Go binary). Added Claw Code assessment (NOT RECOMMENDED — legal concerns from leaked source code). Updated Pi stats (33.2k stars, ACP via community adapter). Documented `dart_acp` library (Chris Sells, 160/160, pluggable providers). Updated ACP ecosystem (v0.11.4, 28+ agents, elicitation, NES). Added Claude Code harness improvements section (--bare, defer, PermissionDenied, conditional hooks). Added Codex app-server JSON-RPC formalization. Reaffirmed AcpHarness as primary recommendation (Option C). Documented agents not suitable for harness use (Aider, Continue, Copilot). Comprehensive comparison matrix update.
- **2026-03-28**: Added "ACP as Universal Harness" section. Reframed priority: AcpHarness first, Pi native as upgrade, DirectApi third. Option C recommended.
- **2026-03-24 (second)**: Deep Agents refreshed (17,228 stars, non-interactive regression). DirectApiHarness rewritten: tokenizer gap resolved, Focused Harness architecture, Dart SDK ecosystem survey. Priority: Pi → DirectApi → Deep Agents.
- **2026-03-24**: Pi section refreshed (27,519 stars, v0.62.0, 7 tools, ~20+ providers, ~18 contributors). RPC protocol breaking change (LF-only, v0.57.0). Assessment updated post-0.13 Codex shipment.
- **2026-03-21**: Added Codex CLI harness cross-reference.
- **2026-03-08**: Revised DirectApiHarness. Context window management is primary blocker.

---

## References

### ACP
- [ACP Spec v0.13.4](https://github.com/agentclientprotocol/agent-client-protocol) — latest spec
- [ACP CHANGELOG](https://github.com/agentclientprotocol/agent-client-protocol/blob/main/CHANGELOG.md)
- [MCP-over-ACP RFD](https://agentclientprotocol.com/rfds/mcp-over-acp) — experimental (v0.13.0)
- [ACP Adopters](https://zed.dev/acp) — 45 agents, 12+ editors
- [ACP Registry JSON (live CDN)](https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json)
- [ACP Registry GitHub](https://github.com/agentclientprotocol/registry) — launched 2026-01-28
- [dart_acp on pub.dev](https://pub.dev/packages/dart_acp) — v0.1.1, Chris Sells, 160/160, stagnant
- [Claude Code ACP issue #6686](https://github.com/anthropics/claude-code/issues/6686) — CLOSED + LOCKED

### Goose
- [aaif-goose/goose](https://github.com/aaif-goose/goose) — ~46,100 stars, Apache 2.0 (migrated from block/goose)
- [Goose ACP Providers](https://goose-docs.ai/docs/guides/acp-providers/) — Amp, Claude, Codex, Pi + many new (NEAR, Scaleway, Vercel…)
- [Goose v1.36.0](https://github.com/aaif-goose/goose/releases/tag/v1.36.0)

### Kimi CLI
- [MoonshotAI/kimi-cli](https://github.com/MoonshotAI/kimi-cli) — ~8,800 stars, Apache 2.0, v1.46.0 (**being sunset for [kimi-code](https://github.com/MoonshotAI/kimi-code)**)
- Native `kimi acp` over stdio — confirmed `terminal/*` reverse-calls (`src/kimi_cli/acp/tools.py`)

### Mistral Vibe
- [mistralai/mistral-vibe](https://github.com/mistralai/mistral-vibe) — ~4,343 stars, Apache 2.0, v2.13.0
- [ACP setup docs](https://github.com/mistralai/mistral-vibe/blob/main/docs/acp-setup.md) — `vibe-acp` entrypoint
- **Reverse-calls CONFIRMED (capability-gated)** — `vibe/acp/acp_agent_loop.py`, `vibe/acp/tools/builtins/{bash,read_file,write_file}.py` (corrects April "no reverse-calls" note)

### Pi
- [badlogic/pi-mono](https://github.com/badlogic/pi-mono) — ~57,700 stars, MIT, v0.78.0
- [Pi RPC protocol docs](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/docs/rpc.md)
- [agent-loop.ts](https://github.com/badlogic/pi-mono/blob/main/packages/agent/src/agent-loop.ts) — `agentLoop()`/`agentLoopContinue()` (replaced `createAgentSessionRuntime`)
- [pi-acp community adapter](https://github.com/svkozak/pi-acp) — v0.0.27
- [Pi on ACP registry](https://zed.dev/acp/agent/pi)

### Gemini CLI
- [google-gemini/gemini-cli](https://github.com/google-gemini/gemini-cli) — ~104,700 stars, Apache 2.0, v0.44.1
- [ACP stdout bug #22647](https://github.com/google-gemini/gemini-cli/issues/22647) — OPEN; [fix PR #25388](https://github.com/google-gemini/gemini-cli/pull/25388) unmerged
- Reverse-calls (fs, capability-gated): `packages/cli/src/acp/acpFileSystemService.ts`

### Qwen Code
- [QwenLM/qwen-code](https://github.com/QwenLM/qwen-code) — ~24,800 stars, **Apache-2.0**, v0.17.0
- [ACP v1/v2 compat issue #1502](https://github.com/QwenLM/qwen-code/issues/1502) — RESOLVED
- Reverse-calls (fs, capability-gated): `packages/cli/src/acp-integration/service/filesystem.ts`

### Crush
- [charmbracelet/crush](https://github.com/charmbracelet/crush) — ~24,800 stars, Go, v0.74.1
- [ACP PR #1769](https://github.com/charmbracelet/crush/issues/1769) — **still draft, not merged**
- [sst/opencode](https://github.com/sst/opencode) — separate TS/Bun rewrite, ~167k stars, ACP server with direct I/O

### Claw Code
- [ultraworkers/claw-code](https://github.com/ultraworkers/claw-code) — ~178,000 stars (disputed legal provenance)

### Claude Code
- [Claude Code changelog](https://code.claude.com/docs/en/changelog) — v2.1.158 (~May 30, 2026)
- [Claude Code headless docs](https://code.claude.com/docs/en/headless)
- [Claude Agent SDK overview](https://code.claude.com/docs/en/agent-sdk/overview) — renamed from "Claude Code SDK"
- [Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference)
- [Claude Code legal and compliance](https://code.claude.com/docs/en/legal-and-compliance) — updated Feb 2026

### Codex CLI
- [openai/codex](https://github.com/openai/codex) — Apache 2.0, v0.135.0
- [Codex app-server protocol](https://developers.openai.com/codex/app-server)
- [Codex non-interactive mode](https://developers.openai.com/codex/noninteractive)

### Dart SDK Ecosystem (May 2026)
- [anthropic_sdk_dart](https://pub.dev/packages/anthropic_sdk_dart) — **v4.0.0** (was v1.4.2; +3 breaking majors: Memory Stores, Session Threads, TokenTaskBudget compaction)
- [openai_dart](https://pub.dev/packages/openai_dart) — **v6.0.0** (was v4.0.1; GPT-5.5, prompt_cache_retention, Realtime GA)
- [googleai_dart](https://pub.dev/packages/googleai_dart) — **v7.0.0** (was v5.0.1; per-modality output, multimodal File Search)
- [mcp_dart](https://pub.dev/packages/mcp_dart) — **v2.2.0** (still 2025-11-25 spec; OAuth PKCE discovery)
- [dart_acp](https://pub.dev/packages/dart_acp) — v0.1.1 (Chris Sells, 150/160, BSD-3, **confirmed stagnant**)
- [acp_dart](https://pub.dev/packages/acp_dart) — v0.4.0 (more-maintained ACP client alternative)
- [dartantic_ai](https://pub.dev/packages/dartantic_ai) — v3.4.1 (Chris Sells, multi-provider agent framework)
- [genkit](https://pub.dev/packages/genkit) — v0.13.2 (Google's official Dart AI framework)
- New Dart agent packages noted (not substitutes): `dart_agent_core` v1.0.13 (no Anthropic-direct), `agents_core` v0.3.6 (LM Studio-scoped). `langgraph_dart` confirmed dead.

### Net-New Entrants
- [pi_agent_rust](https://github.com/Dicklesworthstone/pi_agent_rust) — Rust Pi port, Pi-compatible JSONL RPC
- [zot](https://github.com/patriceckhart/zot) — Go, NDJSON RPC over stdio
- [IronClaw](https://github.com/nearai/ironclaw) — Rust, WASM capability sandbox (security reference)
- [NullClaw](https://github.com/nullclaw/nullclaw) — Zig, minimal-footprint peer runtime
- [wanman](https://github.com/chekusu/wanman) — TS, JSON-RPC multi-harness supervisor

### DartClaw Architecture
- [ADR-016: Multi-Provider Harness Architecture](../../../../dartclaw-public/dev/adrs/016-multi-provider-harness-architecture.md)
- [ADR-007: System Prompt Architecture](../../../../dartclaw-public/dev/adrs/007-system-prompt-architecture.md)
- [Codex CLI Harness Research](../codex-cli-harness/research.md)
- [Multi-Provider Architecture Research](../multi-provider-architecture/)
- [ACP Research](../acp-agent-client-protocol/research.md)
- [Outpost Pattern Integration Research](../outpost-pattern-integration/research.md)
