# Channel E2E — Manual Setup Checklist

Use a disposable test account. Keep device identifiers and credentials in a local profile copy outside the checkout.
Set `DARTCLAW_CHANNELS_DATA_DIR` and copy the seed as described under [Persistent data directory](#persistent-data-directory-do-once) before pairing.

## WhatsApp

### Install GOWA (do once)

- [ ] Run the installer script (downloads binary, adds to PATH):
  ```bash
  bash scripts/install-gowa.sh
  ```
  Then `source ~/.zshrc` (or open a new terminal).

### Pair (do once)

A test config is pre-configured at `dev/testing/profiles/channels/data/dartclaw.yaml` with both channels enabled.

- [ ] Start DartClaw with the test data dir:
  ```bash
  bash dev/testing/profiles/channels/run.sh
  ```
  Verify log shows GOWA started.
- [ ] Open `http://localhost:<port>/whatsapp/pairing?token=<token>`
- [ ] Scan QR code with WhatsApp on your phone (Settings > Linked Devices > Link a Device)
- [ ] Confirm page shows "WhatsApp Connected"

### Smoke test (one DM)

- [ ] Send a DM from your phone to the paired number
- [ ] Verify a response arrives under the instance name (`*DartClaw*`)

**Done.** Hand off to the agent for all remaining WhatsApp E2E tests.

---

## Signal

### Install signal-cli (do once)

- [ ] macOS: `brew install signal-cli` (includes Java dependency)
  Linux: download from [GitHub releases](https://github.com/AsamK/signal-cli/releases), requires Java 21+
- [ ] Verify: `signal-cli --version`

### Register / Link (do once)

**Device linking (the only supported method as of 0.25):**
- [ ] Edit `$DARTCLAW_CHANNELS_DATA_DIR/dartclaw.yaml` — set `phone_number` to your Signal number (E.164 format)
- [ ] Start DartClaw (if not already running from WhatsApp setup):
  ```bash
  bash dev/testing/profiles/channels/run.sh
  ```
  Verify log shows signal-cli started (may take 10-30s).
- [ ] Open `http://localhost:<port>/signal/pairing?token=<token>`
- [ ] On phone: Signal > Settings > Linked Devices > Link New Device
- [ ] Scan the QR code on the pairing page
- [ ] Confirm page shows "Signal Connected"

_SMS/voice registration was **deleted in 0.25** — the `/signal/pairing/register`, `/register-voice` and `/verify`
routes, their template blocks and `SignalCliManager.requestSmsVerification` / `requestVoiceVerification` /
`verifySmsCode` are gone. Device linking is the only pairing path._

### Smoke test (one DM)

- [ ] Send a Signal DM from your phone to the registered number
- [ ] Verify a response arrives

**Done.** Hand off to the agent for all remaining Signal E2E tests.

---

## Slack

The profile seed carries a `channels.slack` block that is disabled by default, so the profile starts without a Slack app. Only you can do the steps below: each needs your Slack workspace, a credential or an ID that belongs to it. The guide owns the app-creation steps (`docs/guide/slack.md`, "Socket Mode Setup to First DM" and "Events API Setup to First DM"); follow them rather than a copy here. Credential values never go into the seed or this file, only the names of `credentials` entries.

### Persistent data directory (do once)

The profile serves from a throwaway copy of the seed unless `DARTCLAW_CHANNELS_DATA_DIR` names a directory, and your IDs belong in that copy, never in the tracked seed.

- [ ] Make a directory outside the repository, export it as `DARTCLAW_CHANNELS_DATA_DIR`, and copy the seed into it: `cp -R dev/testing/profiles/channels/data/. "$DARTCLAW_CHANNELS_DATA_DIR/"`.
- [ ] Add a top-level `data_dir:` holding that directory's absolute path to its `dartclaw.yaml`, so `dartclaw secrets` and `dartclaw doctor` address the same credential store the profile serves from. Run both as `dartclaw --config "$DARTCLAW_CHANNELS_DATA_DIR/dartclaw.yaml" …` below.

### Create the app and the credentials (do once per transport)

- [ ] In a workspace you may install apps into, create the app from a shipped manifest: `examples/slack/manifest-socket.yaml` for Socket Mode, or `manifest-events.yaml` (after replacing its placeholder host) for the Events API. Do the Events API variant only when the instance has a public HTTPS URL.
- [ ] Install the app to the workspace and copy the bot token. Socket Mode also needs an app-level token with `connections:write`; the Events API needs the signing secret.
- [ ] Store each value under the credential name the seed's `channels.slack` block references (the guide uses `slack-bot`, `slack-app` and `slack-signing`), from the masked prompt, never the command line:
  ```bash
  dartclaw --config "$DARTCLAW_CHANNELS_DATA_DIR/dartclaw.yaml" secrets set slack-bot --type api-key
  ```

### Switch it on and supply your IDs

Edit `$DARTCLAW_CHANNELS_DATA_DIR/dartclaw.yaml`:

- [ ] Set `channels.slack.enabled: true` and `mode` to `socket` or `events`; for `events` also set `signing_secret_credential: slack-signing`.
- [ ] Put your own member ID in `channels.slack.dm_allowlist`, and a test channel (invite the bot to it first) in `group_allowlist` as `{id: <channel ID>, agent: eng-bot}`.
- [ ] Put your member ID under `governance.admin_senders`. The scenarios stage a non-admin by swapping this entry for another ID for one step, so no second account is needed.
- [ ] Set `workflow.chat_notifications` to `{channel: slack, recipient: <test channel ID>}`, and `base_url` to an address your Slack members can reach (source links in answers open from it).

### Smoke test (one DM)

- [ ] Start DartClaw with `bash dev/testing/profiles/channels/run.sh`, then run `dartclaw --config "$DARTCLAW_CHANNELS_DATA_DIR/dartclaw.yaml" doctor`: the `slack.*` rows must pass (`slack.transport` warns "no request arrived yet" on the Events API until the first request).
- [ ] DM the app and verify the reply arrives in a thread.

**Done.** The Slack scenarios (`dev/testing/scenarios/channels-slack-setup.md`, then `channels-slack-run-loop.md`) mark each step Owner or Runner; hand the Runner steps to the agent.

---

## After pairing: what the agent runs

The agent handles all remaining tests without further phone interaction:

- **Webhook simulation** (WhatsApp): POST crafted v8 payloads to `/webhook/whatsapp?secret=...`
  to test MessageRedactor, access control modes, text chunking — no phone needed (`InputSanitizer` was deleted in 0.25; injection judgment belongs to the `ContentGuard` classifier at agent boundaries, and no guard evaluates inbound channel text on arrival)
- **Crash recovery**: kill sidecar process, verify exponential backoff restart
- **Not-installed degradation**: set bad binary path, verify graceful startup
- **Webhook security**: verify 403 without secret, 413 for oversized payload
- **Config variation**: change access control modes via config, restart, re-test

The only thing the agent cannot do is verify that responses actually arrive on the phone —
the smoke test above covers that. All server-side behavior is testable via HTTP.

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|-------------|-----|
| QR code not displayed | GOWA not started / port conflict | Check logs; change `gowa_port` |
| "Connected" doesn't appear after scan | Webhook URL mismatch | Check logs for `--webhook` flag |
| 403 on webhook | Wrong/missing secret | Check startup logs for secret |
| GOWA crashes immediately | Wrong binary for your OS/arch | Download correct platform variant from releases |
| signal-cli takes >30s | Java startup (normal) | Wait; polls for 30s |
| Registration rejected | Rate limit | Wait several minutes |
| SSE not connecting | Not yet registered | Complete registration first |
| Device link expired | URI has 60s window | Refresh pairing page |
