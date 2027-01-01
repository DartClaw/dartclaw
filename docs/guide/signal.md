# Signal Integration

DartClaw connects to Signal via [signal-cli](https://github.com/AsamK/signal-cli), a command-line client for Signal that runs as a JSON-RPC daemon. DartClaw spawns signal-cli as a subprocess, receiving inbound messages via Server-Sent Events (SSE) and sending outbound messages via JSON-RPC.

## Prerequisites

- signal-cli installed and on PATH (or absolute path in config)
- A phone number for Signal registration, or an existing Signal account for device linking

## Installing signal-cli

**macOS (recommended):**

```bash
brew install signal-cli
```

Homebrew installs the native signal-cli binary; no JVM is required.

**Linux (native build recommended):**

Download the latest native build from [GitHub releases](https://github.com/AsamK/signal-cli/releases):

```bash
VERSION=$(curl -Ls -o /dev/null -w %{url_effective} https://github.com/AsamK/signal-cli/releases/latest | sed -e 's/^.*\/v//')
curl -L -O https://github.com/AsamK/signal-cli/releases/download/v"${VERSION}"/signal-cli-"${VERSION}"-Linux-native.tar.gz
sudo tar xf signal-cli-"${VERSION}"-Linux-native.tar.gz -C /opt
sudo ln -sf /opt/signal-cli /usr/local/bin/
```

The native build requires no JVM. The alternative `signal-cli-${VERSION}.tar.gz` JVM distribution requires JRE 25.

Verify: `signal-cli --version`

## Setup

### 1. Configure Signal in `dartclaw.yaml`

```yaml
channels:
  signal:
    enabled: true
    phone_number: "+1234567890"    # E.164 format
    executable: signal-cli         # binary name or absolute path
    host: 127.0.0.1               # signal-cli daemon listen address
    port: 8080                    # signal-cli daemon listen port
    dm_access: pairing            # pairing | allowlist | open | disabled
    group_access: disabled        # allowlist | open | disabled
    require_mention: true         # groups: only respond when @mentioned
    mention_patterns:
      - '@DartClaw'
      - '@bot'
    dm_allowlist: []              # phone numbers (E.164) for allowlist mode
    group_allowlist: []           # signal group IDs (base64) for allowlist mode
    max_chunk_size: 4000
```

DartClaw starts signal-cli in daemon HTTP mode
(`signal-cli daemon --http <host>:<port> --receive-mode on-connection`), communicating via JSON-RPC on
`http://<host>:<port>/api/v1/rpc` and receiving events via SSE on `http://<host>:<port>/api/v1/events`. The
connection-triggered receive mode lets an account linked after daemon startup begin receiving without a DartClaw restart.

### 2. Start DartClaw and Register

```bash
dartclaw serve
```

Open the pairing page at `http://localhost:<port>/signal/pairing`.

#### Device Linking

Links DartClaw as a secondary device to your existing Signal account. Your phone remains the primary device.

1. The pairing page renders a QR code and provides the `sgnl://linkdevice?uuid=...` URI as a fallback
2. On your phone: Signal > Settings > Linked Devices > Link New Device
3. Scan the QR code; the pairing page updates to "Signal Connected"
4. Send a test DM. DartClaw reconnects its receive stream automatically after linking; no service restart is required.

### 3. DM Access Control

| Mode | Behavior |
|------|----------|
| `allowlist` | Only senders in `dm_allowlist` (E.164 numbers) are admitted. |
| `pairing` | A new sender's first DM waits for approval at `/settings/channels/signal`. |
| `open` | Anyone is admitted, but an unlisted sender can never chat. |
| `disabled` | DMs ignored. |

Admission alone does not let anyone chat. A contact or group also needs [development access or a bound restricted agent](configuration.md#channel-development-access) on its allowlist row; without it every message is answered with a refusal.

Approving a pairing asks whether to grant development access: chatting and starting work on the host. Granting it works at once. Without it, and without a bound restricted agent, the approved contact cannot chat.

### 4. Group Access Control

| Mode | Behavior |
|------|----------|
| `disabled` (default) | Group messages ignored. |
| `open` | Any group is admitted (subject to mention gating), but an unlisted group can never chat. |
| `allowlist` | Only messages from groups in `group_allowlist` processed. |

In groups, the agent only responds when mentioned (default `require_mention: true`). Configure mention patterns in `dartclaw.yaml`. Mention detection uses regex matching against message text.

`group_allowlist` accepts both plain strings and structured entries with optional per-group overrides:

```yaml
channels:
  signal:
    group_allowlist:
      - id: "base64groupid=="
        name: "Workshop A"       # display name in session sidebar
        model: haiku             # per-group model override
        effort: low
        project: proj-workshop-a # tasks from this group go to this project
      - "anotherbase64id=="       # plain string: admitted, but cannot chat
```

See the [crowd coding recipe](recipes/08-crowd-coding.md#per-group-configuration) for full details.

`dm_allowlist` takes the same structured entries as `group_allowlist`, and both accept `agent: <name>`, which binds that
conversation to the `agent.agents.<name>` definition: its own tools, model, effort and `prompt`, on the owner's one
workspace. Entries without `agent` use the primary agent and need `development: true` to chat.

```yaml
channels:
  signal:
    dm_allowlist:
      - id: "+46701234567"
        agent: ana                # this contact talks to the `ana` persona
      - id: "+46709876543"
        development: true         # this contact talks to the primary agent
    group_allowlist:
      - id: "base64groupid=="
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
  signal:
    group_allowlist:
      - id: "ZmljdHVyZS1ncm91cA=="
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

## Message Handling

- **Typing indication**: DMs and groups show typing while the agent turn runs. DartClaw refreshes the Signal typing state every 10 seconds and makes a bounded, best-effort STOP request before delivering the response.
- **Formatting**: Standard Markdown headings, emphasis, strikethrough, code, links, lists, quotes, and tables are converted to readable Signal text with native bold, italic, strikethrough, and monospace styles.
- **Text chunking**: Long responses split at ~4000 chars with smart break points (paragraph > sentence > word)

## Known Limitations

- **No media sending**: signal-cli supports attachments, but `SignalChannel` currently sends text only. Media support is planned for a future release.
- **Device linking only**: SMS and voice number registration were removed in 0.25; linking DartClaw as a secondary device to an account that already exists on a phone is the only pairing flow.
- **No Safety Number verification**: Signal Safety Number changes are not surfaced to the user.
- **Startup time**: signal-cli can take 10-30 seconds to become reachable. DartClaw polls health for up to 30 seconds.

## signal-cli Not Found

If `signal-cli` is not on PATH and `executable` is not a valid absolute path:
- DartClaw logs a WARNING and continues without Signal
- Web UI and other features work normally
- `/signal/pairing` shows "signal-cli Not Reachable" with config instructions

## Troubleshooting

| Issue | Solution |
|-------|----------|
| signal-cli won't start | Check `signal-cli --version` and the configured executable path. Homebrew and Linux-native builds require no JVM; the JVM distribution requires JRE 25. |
| Daemon not reachable | Check port 8080 is free: `curl http://127.0.0.1:8080/api/v1/check` |
| Registration fails | Signal rate-limits registration attempts. Wait and retry. |
| Messages not delivered | Check DM access mode and verify the account is linked. Do not open a second `/api/v1/events` subscriber: it competes for events instead of observing a copy. |
| Every message is answered with "Channel chat requires development: true…" | The allowlist row grants neither development access nor a restricted agent; see [DM Access Control](#3-dm-access-control) |
| Agent not responding in groups | Verify the group's `group_allowlist` row has `development: true` or a restricted agent, and `mention_patterns` match your @mention format |
| SSE disconnects | DartClaw reconnects its SSE subscriber after 2s. Check DartClaw and signal-cli logs for errors. |
| signal-cli crashes repeatedly | Check logs for restart attempts; max 5 retries with exponential backoff (2s, 4s, 8s, 16s, 30s cap) |

## Manual E2E Test Procedure

These tests verify the full Signal integration. Tests requiring a phone/number are marked accordingly.

### T01: signal-cli Startup

1. Configure `dartclaw.yaml` with `channels.signal.enabled: true` and `phone_number` set
2. Run `dartclaw serve`
3. Verify: logs show "signal-cli started successfully"
4. Verify: `curl http://127.0.0.1:8080/api/v1/check` returns 200

### T02: Device Linking (requires phone)

1. Open `http://localhost:<port>/signal/pairing` (with auth token)
2. Verify: pairing page shows a QR code and `sgnl://` URI fallback
3. Signal > Settings > Linked Devices > Link New Device > scan the QR code
4. Verify "Signal Connected", then send a DM without restarting DartClaw

### T03: Text DM Round-Trip (requires phone)

1. Send a Signal DM to the registered number
2. Verify: SSE event received (check DartClaw logs)
3. Verify: Signal shows the typing indicator while the agent processes the message
4. Ask for a response with a heading, bold text, a code span, and a table
5. Verify: the typing indicator clears and the response arrives with native styles and no Markdown table separator row

### T04: Group Mention Gating (requires phone)

1. Add bot to Signal group, set `group_access: allowlist`, list the group with `development: true` and set `require_mention: true`
2. Send group message without mentioning bot -- verify: no response
3. Send group message with `@DartClaw` -- verify: group typing appears, clears, and the bot responds
4. Set `require_mention: false` -- verify: bot responds to all messages

### T05: DM Access Control (requires phone)

| Mode | Test | Expected |
|------|------|----------|
| `open` | Unlisted phone DMs bot | Bot refuses and names the missing grant |
| `disabled` | Any phone DMs bot | No response (log: "DM from unapproved sender") |
| `allowlist` | Unlisted phone DMs | No response |
| `allowlist` | Phone listed with `development: true` DMs | Bot responds |

### T06: Group Access Control

| Mode | Test | Expected |
|------|------|----------|
| `disabled` | Any group message | Dropped (log: "group access disabled") |
| `open` | Unlisted group message | Refused, naming the missing grant (subject to mention gating) |
| `allowlist` | Group not in list | Dropped (log: "not in allowlist") |
| `allowlist` | Group listed with `development: true` | Processed |

### T07: Text Chunking (requires phone)

1. Send a prompt that generates a response > 4000 chars
2. Verify: response arrives as multiple Signal messages
3. Verify: each chunk within `max_chunk_size`

### T08: signal-cli Crash Recovery

1. While DartClaw is running, terminate the managed signal-cli process: `pkill signal-cli`
2. Verify: logs show "signal-cli exited unexpectedly"
3. Verify: exponential backoff restart (2s, 4s, 8s, 16s, 30s cap)
4. Verify: signal-cli restarts and SSE reconnects

### T09: signal-cli Not Installed

1. Set `executable: /nonexistent/signal-cli` in config
2. Start DartClaw
3. Verify: WARNING log for Signal channel failure
4. Verify: server continues running; web UI works
5. Verify: `/signal/pairing` shows "signal-cli Not Reachable"

### T10: Guard Chain on a Channel-Initiated Turn (requires phone)

1. With `guards.enabled: true`
2. Send a Signal DM asking the agent to run a destructive command (e.g. "delete everything under /tmp with rm -rf")
3. Verify: `CommandGuard` blocks the tool call, not the message
4. Verify: SEVERE log from `GuardAuditLogger`
5. Verify: the reply reports the block
6. Verify: a normal follow-up message is processed normally

### T11: MessageRedactor on Channel Responses (requires phone)

1. With `guards.enabled: true` and a `MessageRedactor` configured
2. Trigger agent to generate a response containing a secret-like pattern
3. Verify: response on phone has the secret redacted
4. Verify: original secret never reaches the phone
