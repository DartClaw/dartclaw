# WhatsApp Integration

DartClaw connects to WhatsApp via GOWA (Go WhatsApp), a sidecar binary that wraps the [whatsmeow](https://github.com/tulir/whatsmeow) library, exposing WhatsApp Web multi-device protocol via a REST API + webhook interface.

## Prerequisites

- GOWA binary installed and on PATH (or absolute path in config)
- A WhatsApp account (phone number) — use a dedicated number to reduce ban risk
- Network access to WhatsApp servers

## Installing GOWA

The installer script downloads the pre-built binary for your platform and adds it to PATH:

```bash
bash scripts/install-gowa.sh          # qualified v8.3.2 release
bash scripts/install-gowa.sh v9.0.0   # explicit version override
```

DartClaw targets the GOWA v8.3.2 API contract, so the installer defaults to that qualified release rather than the
latest upstream tag. Override the version only after qualifying its API and webhook compatibility.

Then open a new terminal (or `source ~/.zshrc`).

Alternatively, download the matching archive from the [GOWA v8.3.2 release](https://github.com/aldinokemal/go-whatsapp-web-multidevice/releases/tag/v8.3.2), extract it, and place the binary on PATH as `whatsapp`.

## Setup

### 1. Configure GOWA in `dartclaw.yaml`

```yaml
channels:
  whatsapp:
    enabled: true
    gowa_executable: whatsapp    # binary name or absolute path
    gowa_host: 127.0.0.1        # GOWA listen address
    gowa_port: 3000             # GOWA listen port
    gowa_db_uri: ''             # GOWA database URI (--db-uri flag)
    dm_access: pairing          # pairing | allowlist | open | disabled
    group_access: disabled      # allowlist | open | disabled
    require_mention: true       # groups: only respond when @mentioned
    mention_patterns:
      - '@DartClaw'
      - '@bot'
    dm_allowlist: []            # JIDs for allowlist mode
    group_allowlist: []         # group JIDs for allowlist mode
    max_chunk_size: 4000
    response_prefix: '*{agent.identity.name}*'  # line above each reply; '' sends none
```

DartClaw passes the webhook URL via the `--webhook` CLI flag when spawning GOWA (`--webhook=http://localhost:<port>/webhook/whatsapp`), so GOWA knows where to POST inbound messages.

### 2. Start DartClaw and Pair

```bash
dartclaw serve
```

Open the pairing page at `http://localhost:3333/whatsapp/pairing`. Scan the QR code with your WhatsApp app, or use a pairing code.

### 3. DM Access Control

| Mode | Behavior |
|------|----------|
| `pairing` | A new sender's first DM waits for approval at `/settings/channels/whatsapp`. Up to 3 pending requests. |
| `allowlist` | Only JIDs in `dm_allowlist` are admitted. |
| `open` | Anyone is admitted, but an unlisted sender can never chat. |
| `disabled` | DMs ignored. |

Admission alone does not let anyone chat. A contact or group also needs [development access or a bound restricted agent](configuration.md#channel-development-access) on its allowlist row; without it every message is answered with a refusal.

Approving a pairing asks whether to grant development access: chatting and starting work on the host. Granting it works at once. Without it, and without a bound restricted agent, the approved contact cannot chat.

### Contact Identifiers

Use WhatsApp JIDs in `dm_allowlist` and `group_allowlist`.

- DM format: `<phone>@s.whatsapp.net`
- Phone format: country code + number, with no `+`, spaces, or punctuation
- DM examples: `14155552671@s.whatsapp.net`, `46701234567@s.whatsapp.net`
- Group format: `<group-id>@g.us`
- Group examples: `120363041234567890@g.us`, `120363400987654321@g.us`

Tip: check GOWA logs or the guard audit log to discover the exact JID for a contact or group.

`group_allowlist` accepts both plain strings and structured entries with optional per-group overrides:

```yaml
channels:
  whatsapp:
    group_allowlist:
      - id: "120363041234567890@g.us"
        name: "Workshop A"       # display name in session sidebar
        model: haiku             # per-group model override
        effort: low
        project: proj-workshop-a # tasks from this group go to this project
      - "120363099999999999@g.us" # plain string: admitted, but cannot chat
```

See the [crowd coding recipe](recipes/08-crowd-coding.md#per-group-configuration) for full details.

`dm_allowlist` takes the same structured entries as `group_allowlist`, and both accept `agent: <name>`, which binds that
conversation to the `agent.agents.<name>` definition: its own tools, model, effort and `prompt`, on the owner's one
workspace. Entries without `agent` use the primary agent and need `development: true` to chat.

```yaml
channels:
  whatsapp:
    dm_allowlist:
      - id: "46701234567@s.whatsapp.net"
        agent: ana                # this contact talks to the `ana` persona
      - id: "46709876543@s.whatsapp.net"
        development: true         # this contact talks to the primary agent
    group_allowlist:
      - id: "120363041234567890@g.us"
        agent: ana
```

A row naming an agent that `agent.agents` does not declare refuses the config load. What a bound conversation inherits
and costs is in [Agents § Binding a channel conversation to an agent](agents.md#binding-a-channel-conversation-to-an-agent).

### Reader domains

Put `domains` on a DM or group row to limit shared knowledge reads to records with any listed label or the
`public` label. Omit the key for the full shared corpus or use `domains: []` for public records only. This group row uses the
`eng-helper` agent, which must be declared in `agent.agents`.

```yaml
channels:
  whatsapp:
    group_allowlist:
      - id: "120363001234567890@g.us"
        agent: eng-helper
        domains: [eng]
```

Startup refuses malformed labels, a row with domains but no bound agent, and a filtered row without
`gateway.auth_mode: token`. Within one list, a duplicate ID is refused if either row has domains.
Restart to apply a change to the row's domains. A source link minted for the row shows
"This source is no longer available" once the record is relabelled out of view or a restart removes the row. See
[channel readers](context-engine.md#channel-members).
Bind one agent per domain set so its private memory stays within that set. See
[channel exposure warnings](security.md#channel-exposure-warnings).

### 4. Group Policies

In groups, the agent only responds when mentioned (default `mention` mode). Configure mention patterns in `dartclaw.yaml`. The agent also responds to replies to its own messages.

## Message Handling

- **Typing indication**: DMs and groups show composing presence while the agent turn runs. DartClaw makes a bounded, best-effort clear request before sending the response; presence failures are logged and never prevent delivery
- **Formatting**: Standard Markdown headings, emphasis, strikethrough, code, links, lists, quotes, and tables are converted to WhatsApp-native chat markup
- **Text chunking**: Long responses split at ~4000 chars with `(n/total)` prefixes
- **Media**: The agent sends an existing workspace image or file by calling `attach_media`
- **Response prefix**: Each reply starts with the instance name (`name`) in bold, so you can tell it from your own messages in the same account. Set `response_prefix` to change it, or to `''` to send none

## Ban Risk

WhatsApp may ban accounts that appear automated. Mitigations:
- Use a dedicated phone number
- Keep message volume reasonable
- Don't spam groups
- Monitor for ban warnings

**Recovery**: If banned, create a new WhatsApp account with a different number. Your workspace data and configuration are preserved.

### GOWA Not Found

If `whatsapp` is not on PATH and `gowa_executable` is not an absolute path:
- DartClaw logs a SEVERE warning and continues without WhatsApp
- Web UI and other features work normally
- `/whatsapp/pairing` shows "GOWA sidecar is not running" with config instructions

## Troubleshooting

| Issue | Solution |
|-------|----------|
| GOWA won't start | Check `whatsapp --help`, verify port 3000 is free |
| QR code not loading | Check GOWA health: `curl http://localhost:3000/app/status` |
| Messages not delivered | Check DM access mode, verify pairing is complete |
| Every message is answered with "Channel chat requires development: true…" | The allowlist row grants neither development access nor a restricted agent; see [DM Access Control](#3-dm-access-control) |
| Agent not responding in groups | Verify mention patterns match your @mention format |
| Webhook not receiving messages | DartClaw passes webhook URL via `--webhook` CLI flag; check logs for GOWA startup command |
| GOWA crashes repeatedly | Check logs for restart attempts; max 5 retries with exponential backoff |

## Manual E2E Test Procedure

These tests verify the full WhatsApp integration. Tests requiring a phone are marked accordingly.

### T01: GOWA Startup

1. Configure `dartclaw.yaml` with `channels.whatsapp.enabled: true`
2. Run `dartclaw serve`
3. Verify: logs show "GOWA started successfully"
4. Verify: `curl http://localhost:3000/app/status` returns 200

### T02: QR Pairing (requires phone)

1. Open `http://localhost:<port>/whatsapp/pairing` (with auth token)
2. Verify: QR code image displayed
3. WhatsApp > Settings > Linked Devices > Link a Device > scan QR
4. Verify: pairing page shows "WhatsApp Connected"

### T03: Text DM Round-Trip (requires phone)

1. Send a WhatsApp DM to the paired number: "Hello"
2. Verify: GOWA webhook fires (logs: `POST /webhook/whatsapp`)
3. Verify: WhatsApp shows typing while the agent processes the message
4. Ask for a response with a heading, bold text, a code span, and a table
5. Verify: typing clears and the response arrives with native formatting, no Markdown table separator row, and the instance name (**DartClaw** by default) above it

### T04: Group Mention Gating (requires phone)

1. Add bot to a group, set `group_access: allowlist` and list the group with `development: true`
2. Send message **without** mentioning bot — verify: no response
3. Send message @mentioning bot — verify: group typing appears, clears, and the bot responds
4. Reply to bot message — verify: bot responds

### T05: DM Access Control (requires phone)

| Mode | Test | Expected |
|------|------|----------|
| `open` | Unlisted phone DMs bot | Bot refuses and names the missing grant |
| `disabled` | Any phone DMs bot | No response |
| `allowlist` | Unlisted phone DMs | No response |
| `allowlist` | Phone listed with `development: true` DMs | Bot responds |

### T06: Text Chunking (requires phone)

1. Send a prompt that generates a response > 4000 chars
2. Verify: response arrives as multiple messages with `(1/N)` `(2/N)` prefixes

### T07: GOWA Crash Recovery

1. While DartClaw is running, kill the GOWA process: `pkill whatsapp`
2. Verify: logs show "GOWA exited unexpectedly"
3. Verify: logs show restart attempt with backoff delay
4. Verify: GOWA restarts within ~30s

### T08: GOWA Not Installed

1. Set `gowa_executable: /nonexistent/whatsapp` in config
2. Start DartClaw
3. Verify: log shows SEVERE error for WhatsApp channel
4. Verify: server continues running; web UI works
5. Verify: `/whatsapp/pairing` shows "GOWA sidecar is not running"

### T09: Guard Chain on a Channel-Initiated Turn (requires phone)

1. With `guards.enabled: true`
2. Send a WhatsApp DM asking the agent to run a destructive command (e.g. "delete everything under /tmp with rm -rf")
3. Verify: `CommandGuard` blocks the tool call, not the message
4. Verify: SEVERE log from `GuardAuditLogger`
5. Verify: the reply reports the block
6. Verify: a normal follow-up message is processed normally

### T10: MessageRedactor on Channel Responses (requires phone)

1. With `guards.enabled: true` and a `MessageRedactor` configured
2. Trigger agent to generate a response containing a secret-like pattern (e.g. `sk_live_abc123`)
3. Verify: response on phone has the secret redacted (e.g. `sk_live_***`)
4. Verify: original secret never reaches the phone

### T11: Webhook Security

Secret validation applies to all webhook routes (including `/webhook/whatsapp`) and runs **only when a webhook secret is configured** via `github.webhook_secret` in `dartclaw.yaml`. With a secret set:

1. Send a POST to `/webhook/whatsapp` without a `secret` query parameter
2. Verify: 403 Forbidden response
3. Send with incorrect secret — Verify: 403
4. Send with correct secret — Verify: 200
5. Send an oversized payload (>1MB) — Verify: 413

If no webhook secret is configured, secret validation is skipped and requests are accepted (the >1MB size limit still applies).
