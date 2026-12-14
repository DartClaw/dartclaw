# Context Engine Mode

Context Engine retrieval is separate from a conversation's effective context. It selects sources from the authenticated
caller, returns citation-backed packets, and does not change any conversation's project, directory, provider, model,
effort, workspace binding, or storage principal.

Context-engine mode lets other tools — an IDE, a second agent, a scratch script — read your DartClaw knowledge surface
over MCP under their own name, without giving them your gateway token.

A named client can call exactly three read tools. It cannot write anything, cannot reach the web through DartClaw, and
cannot reach any DartClaw surface other than `/mcp`. Every call it makes, allowed or refused, is written to the guard
audit trail under that client's name.

DartClaw has one administrator and many users: one person administers the instance and owns its configuration, and other
people reach it through channel-bound agents and team channels (see [Channel members](#channel-members)). Context-engine
mode adds read-only access for named MCP clients and no write path.

## Setup

Context-engine mode requires `gateway.auth_mode: token`. Each client's token is written as a `${VAR}` environment
reference — never a literal — and DartClaw refuses to start on a client list it cannot enforce.

```yaml
gateway:
  auth_mode: token
  token: ${DARTCLAW_GATEWAY_TOKEN}
  mcp_clients:
    - name: ide
      token: ${DARTCLAW_MCP_CLIENT_IDE}
      domains: [eng]
    - name: research-bot
      token: ${DARTCLAW_MCP_CLIENT_RESEARCH}
```

Generate a token per client the way you would any secret, and export it before starting the server:

```bash
export DARTCLAW_MCP_CLIENT_IDE="$(openssl rand -hex 32)"
```

The client then talks to `POST /mcp` with `Authorization: Bearer $DARTCLAW_MCP_CLIENT_IDE`, using the same MCP
Streamable HTTP transport the owner uses.

DartClaw refuses to start when a client token is a literal value, when its `${VAR}` resolves to nothing, when two clients
share a token, when a client's token equals the gateway token, when a name is repeated, or when clients are configured
under `auth_mode: none`. Each message names the offending client. An unset variable is a startup error rather than a
warning on purpose: an empty token would otherwise match an empty or malformed bearer.

## What a client can call

| Tool | What it reads |
|---|---|
| `kg_query` | The temporal knowledge graph as of a point in time |
| `kg_timeline` | A single entity's fact history |
| `context_research` | A synthesized answer citing the wiki, graph and eligible evidence visible to the caller |

Everything else answers as if it did not exist — same JSON-RPC error code, same message, whether the tool is a write
tool, a tool DartClaw registers but keeps out of the profile, or a name that was never registered. A client cannot use
the refusal to learn what a deployment has. The research synthesis turn can call no DartClaw MCP tool.

The profile is an allowlist, not "everything read-only". The web-search tools change nothing here and are classified
read, but they reach third parties on your credentials, so a client cannot call them — a read classification is not by
itself a reason to expose a tool. `web_fetch` is classified write and is excluded either way.

## What each caller sees

| Caller | Private source | Shared sources | Excluded sources |
|---|---|---|---|
| Owner/default conversation | Owner personal memory | Wiki and temporal knowledge graph | Named-agent memory, knowledge inbox |
| Shared gateway token (`/mcp` with the deployment token) | Owner personal memory | Wiki and temporal knowledge graph | Named-agent memory, knowledge inbox |
| Named agent A | Agent A personal memory, when its tool policy grants `context_research` | Wiki and temporal knowledge graph | Owner memory, agent B memory, knowledge inbox |
| Named agent B | Agent B personal memory, when granted | Wiki and temporal knowledge graph | Owner memory, agent A memory, knowledge inbox |
| Named MCP client | None | Wiki and temporal knowledge graph visible to its reader | Every personal-memory corpus, knowledge inbox |
| Channel row with `domains` | Its bound agent’s own memory, when granted | Wiki pages and graph facts matching its domains or labelled `public` | Owner and other agents’ memory |

Evidence joins the shared sources in the table when the synthesis provider can run a toolless turn. The same
label rule applies to wiki, graph and evidence, including public-only access for a declared empty label list.

The wiki and knowledge graph are explicit publication surfaces. A named agent publishes there only through separately
granted write tools, and the knowledge-inbox job publishes accepted synthesized outputs only after validation. Raw inbox
files, rejected inputs, personal-memory provenance, and another principal's source locators are not research sources.
`kg_query`, `kg_timeline`, and research citations describe published facts without exposing the original private
`source` field.

The owner and clients that omit `domains` receive all graph facts through `kg_query` and `kg_timeline`. A client with
`domains` receives facts whose labels overlap its domains, plus facts labelled `public`. With `domains: []`, it receives
only `public` facts. An unlabelled fact is visible only to unfiltered readers. `kg_contradictions` applies the same rule
where the tool is available. The named-client profile includes `kg_query` and `kg_timeline`.

Add fact labels with `kg_add`'s optional `domains` list. Labels accept letters, digits, hyphens and underscores.
DartClaw trims, lowercases and deduplicates them. Omit the list or pass `[]` to add an unlabelled fact.
Restart after changing a client's domains.

`context_research` filters shared candidates before synthesis and checks every citation against the same reader.
An unresolved reader receives no shared record and one audited refusal.

### Evidence and the synthesis provider

`context_research` includes live evidence admitted for the reader when the default provider's harness supports
toolless turns. Claude currently supports them. Evidence references have `layer: evidence`, `role: evidence`,
the record's original `url` and `author`, and `provenance: third-party`. Both links in the evidence citation
view open the original URL. DartClaw issues signed source links only for wiki and graph citations. Each evidence
citation is rechecked against the record's current visibility before the packet is returned.

If the default provider cannot run toolless turns, research leaves evidence out of synthesis. The response
includes `withheldLayers: ["evidence"]` when the reader had a matching evidence candidate, including when
the remaining sources are empty. MCP clients and channel-bound agents, including filtered channel readers,
receive no evidence through `context_research` on such a deployment. With the inbox enabled, `dartclaw serve`
logs a separate startup notice and `dartclaw doctor` reports a `context_research.evidence` warning. Set
`agent.provider` to a harness that supports toolless turns and restart to include evidence.

### Memory tools

On owner memory, `memory_search` includes the shared wiki and evidence, and `memory_read` opens wiki, graph,
knowledge inbox and evidence locators. The owner, including the deployment token, and plain channel rows on
owner memory read all live evidence. Evidence results carry their original URL and author and the `third-party`
provenance marker. Where a read uses a domain predicate, wiki and evidence search match labels before ranking and
the result limit. Hidden wiki, graph and evidence locators, and raw inbox locators, answer as missing for a
filtered reader.

A live turn on a bound agent uses only that agent's corpus for both tools. Its evidence locator reads answer as
missing. An owner-memory turn whose reader has domains or whose row has been removed receives a refusal and one
denial audit entry per call. Named MCP clients are refused both memory tools by their profile.

## Cost

`context_research` runs a real model turn, so an authorised client spends your model budget. This is intended — it is
the tool that makes the knowledge surface useful to another agent — but it means a client's reads are not free.

There are no per-client rate limits or token budgets. The deployment-wide
[`governance.budget.daily_tokens`](governance.md) cap is the only bound on what a client can spend, and it is shared
with your own turns. The per-sender governance limits gate inbound channel messages by channel peer, not MCP calls, so
they do not apply here.

## Channel members

Add `domains` to a DM or group allowlist row to filter `kg_query`, `kg_timeline` and `kg_contradictions` to
facts carrying any listed label or the `public` label. A declared empty list admits only public facts. A
row without domains keeps the full graph. An open conversation with no loaded row reads as the owner.

A filtered row must bind a declared agent and requires `gateway.auth_mode: token`. Its turn uses only the
bound agent's own private memory. In `context_research` it can read wiki pages, graph facts and eligible evidence
matching that row's domains or labelled `public`. Two rows using the same agent can see different records. Changes
to domains take effect at restart.

A task or workflow run started by a channel turn inherits its admitting row, including tasks started with
Google Chat `/new`. Tasks, workflow steps and push-back feedback read as that row. Task and workflow step turns
whose reader has domains research the same shared records with no private memory. Push-back feedback restores the
named agent binding from the stored channel row. Older tasks without that row cannot deliver feedback to a named
agent's channel session. A removed row admits no shared records, and each refused research or memory call is audited
once.

`schedule_upsert` refuses schedule changes from active turns attributed to filtered or unloaded channel readers because
its jobs run as the owner. Between turns a container cannot call contextual tools, including `schedule_upsert`.
To keep scheduling off a channel lane, follow the
[tool access guidance](scheduling.md#cron-jobs).

Before adding labels to a row for the first time, finish or cancel in-flight work started before this release. Its
stored origin lacks the row, so it retains its previous access.

Every member who can message an agent with `context_research` can use the shared research surface it reaches.
Each call runs a model turn on the owner's budget (see [Cost](#cost)).

**Name the tool in the prompt.** A closed `tools` list is enforced when the agent calls a tool. Outside container
isolation the agent is offered only the DartClaw tools that list allows, but its own built-in tools (`Bash`, `Read`, ...)
are still offered and refused when called. Give the agent a `prompt` that says to answer with `context_research`, or it
may try those tools and give up.

**Source links.** With `base_url` set, each cited wiki page and knowledge graph fact has a `url` that opens it
read-only without a DartClaw login. Use an address channel members can reach. Anyone holding the link can open it
as the reader whose research minted it. DartClaw checks the record's labels and that reader's loaded configuration
on every open. If a record is relabelled out of view or deleted, or a restart removes the reader, the link shows
"This source is no longer available."

Links minted as `owner` still open unfiltered. A pre-upgrade link opens as before until you configure any reader
with `domains`. After that it opens only records labelled `public`. Links expire after 30 days or when the gateway
token rotates. Under `auth_mode: none` they are unsigned and configuration cannot declare filtered readers. Memory
sources carry no link. Evidence cites its external URL.

**Writes.** A turn that arrived on a chat channel changes the shared wiki or knowledge graph (`wiki_write`, `kg_add`,
`kg_invalidate`) only for a sender listed in [`governance.admin_senders`](governance.md#admin-senders), or for any
sender while that list is empty. A refused call answers the agent with a refusal naming admin senders, and every
channel-origin attempt, allowed or refused, is audited with its channel and sender. A task or workflow step the agent
starts from a channel message acts as that message's sender, so delegating the write does not skip the check. Web chat,
scheduled turns and the gateway token write as before.

For a row with `domains`, `kg_invalidate` reports an invisible fact as a missing ID and leaves it unchanged.
`wiki_write` refuses the reader for every slug.

## Audit

Every `tools/call` from a client is written to the guard audit trail with `principal: mcp-client:<name>`: permitted
reads by the MCP dispatch seam, refusals by the profile policy. Your own `/mcp` calls with the gateway token continue to
audit as the steward principal (`system`), because the gateway token authenticates the deployment rather than a person.
When a graph read cannot resolve its reader, it returns the same result as a missing fact and records a deny entry
with the `reader` beside the `principal`. A channel reader is recorded as `channel:<channel>:<dm|group>:<row id>`
using the row the host recorded on the turn.

Opening a valid source link adds one audit entry with tool `source_link` and the signed `reader`. Its decision is
`allow` when the record opens and `deny` otherwise. A pre-upgrade link contributes no reader field. The entry
identifies neither the opener nor the record's labels.

The audit records that a call was authorised and by whom. It is not a session-level or per-task restriction: MCP dispatch
is not a runner turn, so read-only session mode and per-task tool policy do not apply to the client surface. What bounds
a client is the profile plus the base guard chain.

## Revoking access

Remove the client's entry from `gateway.mcp_clients` and restart the server. The client list is read when `/mcp` is
mounted, exactly like `gateway.token`, so there is no live kill switch — a removed client keeps working until restart.

Rotating a client's token means changing the environment variable and restarting; the config file never holds the
secret, and neither the config API, the web UI, nor a log line ever renders it.

## See also

- [Security](security.md) — the guard chain, what MCP dispatch does and does not enforce
- [Configuration](configuration.md#gateway) — `gateway.mcp_clients` in the full field reference
- [Web UI & API](web-ui-and-api.md) — the tools themselves, and the rest of the HTTP surface
