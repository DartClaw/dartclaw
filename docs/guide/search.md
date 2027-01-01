# Search Agent + Memory

DartClaw includes a dedicated search agent for safe web access and a two-tier memory search system.

The search agent is a built-in logical agent. For the broader picture – how logical-agent sessions differ from background tasks, how to define custom agents, and when to use which – see [Agents](agents.md).

## Search Agent

The search agent's canonical default allowlist is `{web_search, web_fetch}`. No filesystem, exec, or browser tools are allowed on host-guarded logical-agent turns. Its hidden session is retained for diagnostics and normal maintenance.

### How It Works

1. Main agent calls `sessions_spawn` with the `search` agent and a query
2. DartClaw acquires provider worker capacity, lazily creating or compatibly reusing a worker, and starts a hidden logical-agent session
3. Search agent uses mapped search/fetch tools to find information
4. Content-guard scans the result at the agent boundary
5. Result returned to main agent (or blocked if unsafe)

### Tool Policy Cascade

3-layer policy evaluator (most restrictive wins):
1. **Global deny** – always blocked regardless of agent
2. **Agent deny** – blocked for this specific agent
3. **Sandbox allow** – a non-empty list permits only explicitly listed tools (closed set)

The active logical-agent identity reaches `ToolPolicyGuard` on provider interception. DartClaw maps provider-native `WebSearch`/`WebFetch` and exact own-MCP search/fetch tool identities to `web_search`/`web_fetch`; unknown provider tools keep an auditable provider-prefixed fallback. Codex requires approval requests for host enforcement, while ACP enforcement is limited to its reverse-call and permission surfaces.

### Configuration

```yaml
agent:
  agents:
    search:
      tools: [web_search, web_fetch]
      max_response_bytes: 5242880  # 5MB cap
```

With no explicit `model` or `effort`, search inherits the selected provider's defaults. Set either in the agent entry when the search profile needs a fixed override. Search sessions require a provider worker lease; exhausted capacity returns an inline configuration error instead of using the caller's primary lane.

Execution capacity comes from the selected provider's `pool_size` lease limit. See [Agents](agents.md#capacity-boundary).

Provider-native config spellings remain compatible through startup normalization. For portable policies, prefer canonical names. `web_search` and `web_fetch` are separate grants, so older task or step policies naming only `web_fetch` must add `web_search` if search is intended.

## Content Guard

Content-guard scans search results at the `sessions_spawn` and `sessions_send` boundaries using Haiku classification:

| Classification | Action |
|---------------|--------|
| `safe` | Pass through to main agent |
| `prompt_injection` | Block with warning |
| `harmful_content` | Block with warning |
| `exfiltration_attempt` | Block with warning |
| API error/timeout | Block (fail-closed) |

Content is truncated to 50KB before classification.

## Memory Search

Memory search combines the rebuildable full-text projection of canonical topic, archive, observation, and learning roles with a separately merged
file lookup over synthesized `wiki/` pages and the evidence corpus. For when those stores actually get written – and why a fresh instance returns
no results – see [How the Knowledge Layer Fills](workspace.md#how-the-knowledge-layer-fills).

The wiki scan admits only pages that match the reader's `domains` before it ranks results and applies the limit.
Invalid hand-edited labels read as unlabelled. See [What each caller sees](context-engine.md#what-each-caller-sees)
for the reader rules and which callers reach the wiki layer.

One wiki request reads at most 1,000 regular files and 64 MiB of admitted body bytes. Each source is accepted through
64 MiB. Search ranks every admitted candidate before returning the best 50; an exhausted scan or bad wiki file is
reported as wiki-layer degradation without discarding healthy memory results.
Search responses include structured `degradations` with the reason, affected locator when known, observed and limit
values, and omitted count. A filtered reader's wiki degradation omits the locator when the page's labels cannot be read.

### Evidence

[Evidence drops](recipes/04-knowledge-inbox.md#evidence-drops) populate a shared search corpus. `memory_search`
returns matching passages as role `evidence` and provenance `third-party`, with the original `url`, `author` and an
`evidence:` locator. `memory_read` opens that locator to return the full title and body with the same attribution.
Search includes the wiki and evidence as separate results when both match. Evidence results can contain claims that
disagree with the wiki.

Lexical evidence search ranks text in PostgreSQL. In hybrid mode it also ranks semantic matches. When a reader uses
domain filtering, both PostgreSQL queries apply it before ranking and limiting candidates. A snapshot removal
retires the record from search and makes its locator answer as missing. See
[Memory tools](context-engine.md#memory-tools) for the callers that reach evidence.

### Lexical Search (Default)

Built-in PostgreSQL full-text search ranks the memory, conversation and evidence projections without an embedding model or
pgvector. The installed server indexes canonical memory, eligible conversation originals and live evidence.
`dartclaw rebuild-index` reconstructs all three projections from their sources.

### Built-in Hybrid Search (Opt-in)

Built-in hybrid search combines current full-text results with semantic matches for memory, conversation and evidence
search. Enable it with the managed local provider:

```yaml
search:
  backend: hybrid
  embedding:
    provider: local
    model: embeddinggemma-300M-Q8_0.gguf
```

Hybrid search combines full-text and semantic candidates using weighted Reciprocal Rank Fusion (RRF). It returns
ranked, current passages from the requested corpus. Similarity and RRF scores support ranking; they do not certify
relevance or that a passage contains a complete answer. Semantically similar but irrelevant passages can be returned,
including when names or identifiers differ. The caller checks the retrieved evidence before using it in an answer.

Search uses the configured embedding provider and creates no generative-agent turn. Local embeddings keep query
processing in the local runtime; an explicitly configured HTTP embedding provider receives its embedding inputs.
Missing embeddings or vector failures retain freshly verified full-text results with visible degradation diagnostics.
Deleted or changed source content cannot be returned from stale vector rows or an old fallback snapshot.

The local provider accepts only this model. DartClaw reads it from
`<data_dir>/models/embeddinggemma-300M-Q8_0.gguf`; the setting is a managed selector, not a path. Acquire it explicitly:

```bash
dartclaw search download-model
```

The command checks the exact size and checksum. It reuses matching bytes and otherwise downloads to a temporary file,
verifies it, and publishes it only after verification. Starting DartClaw never downloads a model automatically. The
command reports the Gemma licence that governs the model.

If the model is absent or corrupt, native loading fails, or embedding a query or document fails, lexical search remains
available and the affected result reports vector degradation. A native provider whose initialization times out is not
retried inside that server process; correct the model or native installation and restart DartClaw. There is no hidden
retry or automatic switch to HTTP.

#### Explicit HTTP Provider

To use a local HTTP outpost or cloud embedding service, select it explicitly and name its model and absolute endpoint.
The credential is an optional named generic API key:

```bash
dartclaw secrets set embeddings-service --type api-key
```

```yaml
search:
  backend: hybrid
  embedding:
    provider: http
    model: provider-model-name
    endpoint: https://embeddings.example/v1/embeddings
    credential: embeddings-service
```

The endpoint receives raw query and document text in the OpenAI-compatible `input` field, so that text leaves DartClaw
and enters the endpoint's trust boundary. The endpoint owns model-specific preprocessing. DartClaw does not add the
EmbeddingGemma query/document prefixes, infer behavior from the model name, or select HTTP automatically. It does not
log or serialize the resolved credential value. A credential requires HTTPS except for a literal loopback endpoint.

#### Inspection and Recovery

Inspect memory and conversation independently through the running server.

```bash
dartclaw search inspect --corpus memory --query "release policy" --limit 20
dartclaw search inspect --corpus conversation --query "release policy" --limit 20
```

The command reports the returned sources and scores, the full-text and vector ranks and contributions for considered
candidates, the selected corpus's unembedded count, and any degradation. Limits are bounded from 1 to 20. Use `--json`
for the same structured response. Inspection is unavailable when the current unembedded count cannot be computed; an
unknown count is never reported as zero.

The unembedded count is reported per corpus. Zero means every current chunk has a usable vector for the selected
provider; a positive value identifies work still to reconcile.

Stop DartClaw and run `dartclaw rebuild-index` after enabling hybrid search, changing the HTTP provider identity,
repairing the local model, or recovering from vector degradation. The installed command rebuilds lexical memory,
conversations and admitted evidence, then reconciles their vectors. Its human output reports memory and
conversation counts. JSON output uses
`memoryUnembeddedCount`, `conversationUnembeddedCount`, and `vectorDegradedCorpora` when recovery is incomplete.

`memory_vectors`, `conversation_vectors` and `evidence_vectors` hold the PostgreSQL vector projections. Hybrid search
requires administrator-provisioned pgvector; see [PostgreSQL](postgresql.md#provision-manually-as-an-administrator). These
tables can be rebuilt from canonical memory, persisted conversation lifetimes and live evidence records.
On an installed server, updates commit to keyword search before embedding. Hybrid startup resumes missing work
from current text, content hashes and the selected model. Each provider call carries up to 16 chunks.
HTTP requests are limited to 1 MiB of encoded JSON and responses to 8 MiB. A failed batch leaves keyword hits available.

PostgreSQL full-text search applies the configured Snowball stemming. Semantic matches come from embeddings and can
match related wording that shares no lexical token.
Hybrid search combines the lexical and semantic rankings while preserving each corpus's canonical result identity.

### PostgreSQL Language-Aware Search

One deployment-level `database.fts_language` setting drives memory,
conversation, evidence and knowledge-graph fact search. Restart the installed server after changing the language.
Startup checks memory against the files and rebuilds conversation and live evidence chunks from PostgreSQL,
including records with unchanged import hashes. Graph facts use the new language on the next query.
The wiki is searched live from files.

PostgreSQL uses Snowball stemming for regular inflections. For example, Swedish `springa` can match `springer`, but
the irregular English `sprang` does not match `springa`. Mixed-language content can be mis-stemmed because every
document uses the configured deployment language. PostgreSQL does not fold all diacritics, and a query
made only of stopwords returns no matches. Quoted phrases and `-word` negation use PostgreSQL web-search query syntax.
Lexical operation uses core PostgreSQL and requires no extension; built-in hybrid search also requires pgvector.

### Memory Curation

Curated personal memory changes through one path. `memory_apply` accepts one closed add/revise/merge/remove change set against the current collection revision; invalid or stale sets leave canonical memory and the derived index unchanged. The opt-in `memory-curation` job (`memory.curation.enabled`) is a scheduled caller of that same path, bounded to the entries its own run snapshot showed it. `memory_observe` records journal observations and bounded learnings without granting authority to rewrite curated personal memory.

## Conversation Search

DartClaw indexes the visible user and assistant text of durable web and channel conversations. An archive stays
searchable when its recorded origin is a conversation. Task, scheduled-job and logical-agent records stay outside
conversation search after archival. The operator can inspect transcripts whose origins or outcomes are ambiguous.

Search opens results against the original transcript. A message copied into a fork keeps its message ID and has
a separate conversation ID and exact target. On a clear, the same chat URL opens a new conversation lifetime.
Old links and scoped search results stop resolving as soon as the lifetime retires. Deleting an archive retires
its targets at removal, even when index reconciliation fails. The other copy in a fork or parent stays available.

The `archived` filter shows retained conversations. Product search can search the current conversation or the
operator’s authorized principal indexes. The `dartclaw search inspect --corpus conversation` command shows the
operator’s ranking evidence. The derived document key is distinct from the original message ID. Hybrid search
applies visibility before lexical and semantic ranking. Hybrid totals count the
eligible ranked candidates before trimming the results to the requested page size.

During an admitted turn, `conversation_lookup` can open a prior successful exchange by query or original message ID
within that conversation. Channel lookup requires the current grant and an eligible exchange recorded under that grant.
The tool checks up to 8 MiB of originals, split between the start and end for larger transcripts. It reports
`source_range_complete: false` when coverage is incomplete. An index match alone cannot open an original outside
that window. The tool returns up to five sources with author and timestamp when stored. Ranked index hits come
first. The tool fills remaining slots with originals in the window that contain all query terms, even if indexing
failed. For messages combined into one request, use the returned message ID to reopen the matching part.
Named MCP clients and shared research have no transcript lookup.

Query results open close to the matching text. Pass the original `message_id` and its returned `offset` to reopen
that part of a long original. Each excerpt contains up to 4,000 characters. Follow `next_offset` when more text is
available. Use authorized live task status before acting on history that describes work.

Clearing or deleting a conversation removes its originals, recovery state and search projections. Archiving
discards the recovery state while leaving the originals searchable to an authorized operator. Saved memory, published wiki
and knowledge-graph records, external feeds and backups have their own retention and removal controls.

For offline repair, stop the server and run `dartclaw rebuild-index` against its matching installation directory and database.
The command takes the serving writer lock before rebuilding memory, conversations and evidence. If the writer is lost,
retry the command after ownership is available. Its memory
summary is followed by `Rebuilt conversation index: N messages from M sessions`; `--json` adds `conversationMessages`
and `conversationSessions`. No chat-facing sessions means an empty conversation index, clearing any stale rows.
