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
| Owner session using named agent A | Agent A personal memory, when its tool policy grants `context_research` | Wiki and temporal knowledge graph | Owner memory, agent B memory, knowledge inbox |
| Owner session using named agent B | Agent B personal memory, when granted | Wiki and temporal knowledge graph | Owner memory, agent A memory, knowledge inbox |
| Named MCP client | None | Wiki and temporal knowledge graph visible to its reader | Every personal-memory corpus, knowledge inbox |
| Loaded channel DM or group row | None | Wiki and graph facts visible under the row’s domains | All private corpora |

Evidence joins the shared sources in the table when the synthesis provider can run a toolless turn. The same
label rule applies to wiki, graph and evidence, including public-only access for a declared empty label list.

The wiki and knowledge graph are explicit publication surfaces. A named agent publishes there only through separately
granted write tools, and the knowledge-inbox job publishes accepted synthesized outputs only after validation. Raw inbox
files, rejected inputs, personal-memory provenance, and another principal's source locators are not research sources.
`kg_query`, `kg_timeline`, and research citations describe published facts without exposing the original private
`source` field.

The owner and clients that omit `domains` can read graph facts across all domains. A client with
`domains` receives facts whose labels overlap its domains, plus facts labelled `public`. With `domains: []`, it receives
only `public` facts. An unlabelled fact is visible only to unfiltered readers. `kg_contradictions` applies the same rule
where the tool is available. The named-client profile includes `kg_query` and `kg_timeline`.

Add fact labels with `kg_add`'s optional `domains` list. Labels accept letters, digits, hyphens and underscores.
DartClaw trims, lowercases and deduplicates them. Omit the list or pass `[]` to add an unlabelled fact.
Restart after changing a client's domains.

`context_research` filters shared candidates before synthesis. Before returning, it rechecks the reader, private
scope and version of every supplied source, including uncited inputs. A failed check returns one generic error
before any packet or link is returned. The synthesis call still counts toward usage. An unresolved reader receives
no shared record and one audited refusal.

### Read decisions and research coverage

Ask a question containing the entity name, including multiword names such as Northern Platform. Research retrieves up
to eight graph facts in one database read. It admits the reader's labels before ranking and gives facts effective at
the requested time priority over other versions. Each request retrieves fresh sources.

Use `kg_query` or `context_research` for current decisions. Set `as_of` to an ISO date or timestamp for a historical read.
Use `kg_timeline` to compare all visible versions. Graph citations carry `valid_from` and, when recorded, `valid_to`
and `invalidated_at`. Research omits claims citing a fact outside its effective interval. The validity end is inclusive.
Invalidation takes effect at the recorded instant. For a third-party proposal, match its locator to the stored
author and `sourceTime` in the packet’s `sourceList`.

An empty result describes the sources available for that call. `no_sources_found` means there was no admitted
synthesis input. `no_relevant_sources` means the supplied sources yielded no relevant statement. A nonempty
`degradedLayers` or `withheldLayers` signals incomplete coverage even on an empty answer. `metrics.truncated`
signals output shortened to fit the budget. Each remaining statement carries only its own resolved citations.
Statements marked `unattributed` need independent confirmation.

### Evidence and the synthesis provider

`context_research` includes live evidence admitted for the reader when the default provider's harness supports
toolless turns. Claude currently supports them. Evidence references have `layer: evidence`, `role: evidence`,
the record's original `url` and `author`, and `provenance: third-party`. Both links in the evidence citation
view open the original URL. DartClaw issues signed source links only for wiki and graph citations. Evidence content,
source time and attribution are checked with the other supplied inputs before the packet is returned.

If the default provider cannot run toolless turns, research leaves evidence out of synthesis. The response
includes `withheldLayers: ["evidence"]` when the reader had a matching evidence candidate, including when
the remaining sources are empty. MCP clients and channel-bound agents, including filtered channel readers,
receive no evidence through `context_research` on such a deployment. With the inbox enabled, `dartclaw serve`
logs a separate startup notice and `dartclaw doctor` reports a `context_research.evidence` warning. Set
`agent.provider` to a harness that supports toolless turns and restart to include evidence.

### Memory tools

The owner, including a deployment-token client, can use `memory_search` for personal memory, shared wiki and
evidence. `memory_read` also opens exact graph, inbox and evidence locators. An owner-controlled session pinned
to a named agent uses that agent’s corpus when its tool policy grants access. Evidence results include the original
URL, author and third-party provenance.

Channel turns use `context_research` and graph tools for shared knowledge. The memory tools refuse channel turns
with an audit entry per call. Named MCP clients use their shared-source profile.

#### Review and reverse private memory

Open **Memory → Reviews → Applied** in the selected private corpus. **Review reversal** compares the current entries
with the exact values it would restore or remove. Cancelling leaves the corpus unchanged. **Confirm reversal** restores
the prior values at higher entry revisions and removes additions in a single commit. If an affected entry or the
previewed corpus revision changes, inspect the current authorized entries before opening another preview. An edit
to a stored entry while DartClaw is stopped can also block reversal. The source conversation and separately published
facts retain their own lifecycle.

Reverse changes **before** clearing, archiving or deleting the source conversation. Those actions retire
an approved review and its reversal data. Saved entries remain in **Memory → Overview**, where you can edit or remove
them individually. A reset that archives the conversation also expires the reversal, but keeps proposals still waiting for review. Check automatic archive
and cleanup settings before relying on a later reversal.

After an interrupted approval or reversal, check the original review. PostgreSQL stores the decision and the
workspace journal proves whether the change took effect. If the result stays unknown, retain the operation ID
and both stores. Other edits to that private workspace wait for recovery. A verified rollback lets you confirm
the current preview again.

If the reversal stops before reporting an outcome, reopen the applied review and check the same reversal. Its saved
receipt and the current search readiness are separate. While search is catching up, exact memory reads and fresh chat
prompts use the canonical entries. Searches with an out-of-date projection omit that layer. An earlier observation
can still appear as `observation` evidence. The `topic` result and its exact original entry revision identify the current
curated value.

#### Automatic capture and older memory

An owner-controlled durable conversation can contribute to its pinned corpus. A daily log links tool activity to
the admitted request and its completed outcome. Claude's native pre-compaction hook can trigger an observation.
For providers without that hook, an available reading below the configured reserve can trigger capture at settlement.
Both paths use eligible completed exchanges and the authorized corpus. Capture reports whether the write landed
and makes no model call. The journal and curation jobs consume bounded admitted records. Channel captures stay in their source
conversation when a shared workspace would widen their audience. Temporary conversations leave no durable source
for automatic capture or recovery.

Upgrading preserves ambiguous 0.30 daily logs, compaction observations and automatic derivatives in the canonical
workspace for operator inspection. Their recorded provenance supplies no reuse grant, so prompts, tools, scheduled
jobs and rebuilds leave them out. Previously approved entries keep their permissions. Inspect older material through
the workspace or export it for review, then explicitly re-enter or publish only the approved content.

## Cost

`context_research` spends your model budget when it has admitted sources to synthesize. An empty source set returns
without a model call.

There are no per-client rate limits or token budgets. The deployment-wide
[`governance.budget.daily_tokens`](governance.md) cap is the only bound on what a client can spend, and it is shared
with your own turns. The per-sender governance limits gate inbound channel messages by channel peer, not MCP calls, so
they do not apply here.

## Channel members

Add `domains` to a DM or group allowlist row to filter `kg_query`, `kg_timeline` and `kg_contradictions` to
facts carrying any listed label or the `public` label. A declared empty list admits only public facts. A
loaded row without domains reads unfiltered shared knowledge, including on a development-granted DM. An unresolved
row receives no shared records. Changing domains requires a restart.

Bind a filtered row to a declared restricted container agent with `gateway.auth_mode: token`. Tasks, workflow steps
and push-back retain the admitting row, including when a task starts through Google Chat `/new`. The Reader controls
shared sources. A channel message, sender or workspace binding provides no grant to a private corpus. A task whose
older origin lacks a verified row remains available for operator inspection.

Shared DM scope combines peers in one conversation. Use a per-contact or per-channel-contact DM scope for private
exchanges. Per-member group scope separates model history and replies stay visible in the group. Unsupported
unbound groups need a compatible restricted agent or an explicit development grant. When a loaded channel grant
changes, the model starts with fresh input and reuses only exchanges recorded under the current grant. An authorized
operator can still inspect the conversation originals. The channel platform controls previously delivered messages.

For isolation from direct file access, use a restricted container with no private mounts. A trusted host or
workspace-mounted agent can reach files allowed by its OS permissions or mounts. Keep private documents outside
shared development environments. An explicit, authorized publication can put the approved excerpt into the
wiki or graph, where the normal Reader checks apply.

Channel scheduling requires a durable authority the current job format cannot carry. Use the independent operator
schedule for owner work. A container’s contextual tool grants are active only during its turn. See
[tool access guidance](scheduling.md#cron-jobs).

Every member who can message an agent with `context_research` can use the shared research surface it reaches.
Calls with admitted sources run a model turn on the owner's budget (see [Cost](#cost)).

**Name the tool in the prompt.** A closed `tools` list is enforced when the agent calls a tool. Outside container
isolation the agent is offered only the DartClaw tools that list allows, but its own built-in tools (`Bash`, `Read`, ...)
are still offered and refused when called. Give the agent a `prompt` that says to answer with `context_research`, or it
may try those tools and give up.

**Source links.** With `base_url` set, each cited wiki page and knowledge graph fact has a `url` that opens it
read-only without a DartClaw login. Use an address channel members can reach. Anyone holding the link can open it
as the reader whose research minted it. DartClaw checks the record's labels and that reader's loaded configuration
on every open. If a record is relabelled out of view or deleted, or a restart removes the reader, the link shows
"This source is no longer available."

DartClaw withholds copied source links in direct channel replies and work notices unless they were issued to the
destination's reader. A person who received a link can forward it independently. Source checks end when the
tool returns. Delivery still checks the recipient, thread and work authority, and an authorized destination can
receive the earlier answer after a source changes. The model has already seen its inputs, and a returned result
or content already streamed to the channel stays outside DartClaw's control.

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

### Publish a decision from its thread

In Slack or Google Chat, ask for `/session-summary` in the original thread. To read a retained handoff,
including a Dreaming result, send `/session-summary saved` there and copy the listed `/session-summary <id>`
command. This checks access again and opens the notes without another model call or publication controls.

Request a fresh summary to publish. A handoff with a supported decision
can offer **Review publication** to a sender eligible under the admin rule above. The review shows the sender,
the exact graph fact and its effective time, and the domain labels that determine which filtered readers can open it.
Unfiltered readers can see any published fact. Open the
supporting message in the same thread, then choose **Publish** or **Cancel**. The private evidence stays in the
original conversation. Only the displayed fact and attribution go to the graph.

To replace the displayed fields, send `/publication-preview <summary-id> <JSON>` in the same thread. Use the
summary ID shown on the preview and supply `entity`, `predicate`, `value`, `valid_from` and `domains`.
`valid_to` is optional. For example, the payload
`{"entity":"Öresund","predicate":"launch","value":"Thursday after Wednesday sign-off","valid_from":"2026-04-09","domains":["eng"]}`
prepares a new preview that needs its own confirmation. Labels are independent of the channel's development
grant. Use `["public"]` only if all authorized readers should see the fact. A wiki write uses its existing
workflow and rules. Publication from a thread offers the temporal graph.

A forwarded control, plain-text assent or scheduled review cannot confirm. A newer eligible exchange, changed
source, changed graph timeline or lost access forces renewed review. Where the route cannot prove a native
action, the handoff is read-only. This includes Slack DMs where the stored peer ID cannot prove the DM
channel a click would come from. If delivery fails after saving, retry the same confirmation to recover its
original fact ID while the source and retained control remain available. Use `kg_invalidate` to correct a
published fact, then review and confirm the replacement separately.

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
- [Configuration](configuration.md#full-config-reference) — `gateway.mcp_clients` in the full field reference
- [Web UI & API](web-ui-and-api.md) — the tools themselves, and the rest of the HTTP surface
