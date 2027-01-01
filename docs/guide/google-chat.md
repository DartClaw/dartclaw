# Google Chat Integration

DartClaw can run as a Google Chat app using Google's inbound webhook callbacks for events and the Chat REST API for replies. Unlike WhatsApp and Signal, there is no sidecar process to manage. The integration is pure HTTP plus a Google service account.

## Architecture Note

Google Chat support is built for a **Chat app**, not a simple incoming webhook. Incoming webhooks can only post outbound messages. DartClaw needs a full Chat app because it must:

- receive inbound events at `channels.google_chat.webhook_path`
- verify signed JWT bearer tokens on each request
- send replies back to spaces and DMs via the Chat REST API

## Prerequisites

- A Google Cloud project
- A Google Chat app registered for that project
- Service account credentials that can call the Chat API
- OAuth client credentials for the one-time `google-auth` consent flow if you use Space Events
- A reachable HTTPS URL for your DartClaw server if you use `audience.type: app-url`
- Optional: Google Cloud CLI (`gcloud`) if you prefer CLI setup over the Cloud console

## Verification Modes

`channels.google_chat.audience` controls JWT audience validation:

- `app-url`: use the externally reachable webhook URL, for example `https://assistant.example.com/integrations/googlechat`
- `project-number`: use the numeric Google Cloud project number for the Chat app

Match the audience configured in Google Cloud. For a standalone Chat app, `app-url` requires the verified
email `chat@system.gserviceaccount.com` on the Google ID token. With `project-number`, the Chat service
account signs the JWT itself. A Workspace add-on uses a different identity.
See [Google's request verification guide](https://developers.google.com/workspace/chat/verify-requests-from-chat).

## Service Account Setup

1. Create or choose a Google Cloud project for the Chat app.
2. Enable the Google Chat API.
3. Create a service account: **IAM & Admin > Service Accounts > Create Service Account**.
4. Download the JSON credentials file: click into the service account, go to the **Keys** tab, click **Add Key > Create new key**, select **JSON**, and click **Create**. The file downloads automatically. Store it securely — it contains a private key.

`channels.google_chat.service_account` accepts either:

- a path to the service account JSON file
- inline JSON

If it is omitted, DartClaw falls back to `GOOGLE_APPLICATION_CREDENTIALS`.

## Configure `dartclaw.yaml`

```yaml
channels:
  google_chat:
    enabled: true
    service_account: /opt/dartclaw/google-chat-service-account.json
    audience:
      type: app-url
      value: https://assistant.example.com/integrations/googlechat
    webhook_path: /integrations/googlechat
    bot_user: users/12345678901234567890
    typing_indicator: true
    quote_reply: true
    reactions_auth: user
    dm_access: pairing           # pairing | allowlist | open | disabled
    dm_allowlist: []
    group_access: disabled       # disabled | open | allowlist
    group_allowlist: []
    require_mention: true
```

Field mapping is defined by `GoogleChatConfig` in `packages/dartclaw_google_chat/lib/src/google_chat_config.dart`:

| Field | Notes |
|------|------|
| `enabled` | Master on/off switch |
| `service_account` | Service account JSON path or inline JSON |
| `audience.type` | `app-url` or `project-number` |
| `audience.value` | Audience value that matches the Chat app config |
| `webhook_path` | Inbound callback path |
| `bot_user` | Google Chat bot user resource name. Lets DartClaw recognize a mention of the bot in Space Events traffic and drop the bot's own messages |
| `typing_indicator` | `true`/`message` for a placeholder indicator, `emoji` for the emoji typing state, or `false`/`disabled` to turn it off |
| `quote_reply` | `true`/`sender` prefixes a text attribution line (`*@Sender* – `) in multi-user spaces, or `false`/`disabled` (the default) to turn it off |
| `reactions_auth` | `disabled` or `user`; `user` enables emoji reactions through user OAuth |
| `dm_access` | DM access policy |
| `dm_allowlist` | Allowed DM sender IDs |
| `group_access` | Group/space access policy |
| `group_allowlist` | Allowed group/space IDs |
| `require_mention` | In spaces, only respond when mentioned or in a thread the bot takes part in (default `true`). `false` answers every message Google delivers; with [Space Events](#space-events-full-participation) that is every message in the space |

## DM Access Control

`dm_access` uses the same policy model as other channels:

- `pairing`: the first DM gets a pairing code and waits for approval at `/settings/channels/google_chat`
- `allowlist`: only users in `dm_allowlist` are admitted
- `open`: any Google Chat user who can reach the app is admitted, but an unlisted sender can never chat
- `disabled`: direct messages are ignored

Admission alone does not let anyone chat. A contact or group also needs [development access or a bound restricted agent](configuration.md#channel-development-access) on its allowlist row; without it every message is answered with a refusal.

Approving a pairing asks whether to grant development access: chatting and starting work on the host. Granting it works at once. Without it, and without a bound restricted agent, the approved contact cannot chat.

### Contact Identifiers

For `dm_allowlist`, use Google Chat user resource names:

- Format: `users/<numeric-id>`
- Examples: `users/12345678901234567890`, `users/10987654321098765432`

## Group and Space Access

For rooms and spaces:

- `group_access: disabled` ignores all non-DM traffic
- `group_access: open` admits any space, but an unlisted space can never chat
- `group_access: allowlist` restricts traffic to `group_allowlist`

For `group_allowlist`, use Google Chat space resource names:

- Format: `spaces/<space-id>`
- Examples: `spaces/AAAAJ7bWv0Y`, `spaces/AAAARm2k9Q8`

`group_allowlist` accepts both plain strings and structured entries with optional per-group overrides:

```yaml
channels:
  google_chat:
    group_allowlist:
      - id: "spaces/AAAAJ7bWv0Y"
        name: "Engineering Room" # display name in session sidebar
        model: sonnet            # per-group model override
        effort: medium
        project: proj-eng        # tasks from this group go to this project
      - "spaces/AAAARm2k9Q8"     # plain string: admitted, but cannot chat
```

See the [crowd coding recipe](recipes/08-crowd-coding.md#per-group-configuration) for full details.

`dm_allowlist` takes the same structured entries as `group_allowlist`, and both accept `agent: <name>`, which binds that
conversation to the `agent.agents.<name>` definition: its own tools, model, effort and `prompt`, on the owner's one
workspace. Entries without `agent` use the primary agent and need `development: true` to chat.

```yaml
channels:
  google_chat:
    dm_allowlist:
      - id: "users/12345678901234567890"
        agent: ana                # this contact talks to the `ana` persona
      - id: "users/10987654321098765432"
        development: true         # this contact talks to the primary agent
    group_allowlist:
      - id: "spaces/AAAAJ7bWv0Y"
        agent: ana
```

A row naming an agent that `agent.agents` does not declare refuses the config load. What a bound conversation inherits
and costs is in [Agents § Binding a channel conversation to an agent](agents.md#binding-a-channel-conversation-to-an-agent).

When `require_mention: true`, DartClaw only responds in group spaces when the bot is explicitly mentioned, or in a thread it already takes part in. Google delivers replies that do not mention the bot only through [Space Events](#space-events-full-participation). Registered slash commands are exempt from that check — a slash command names the app explicitly — but they are still subject to `dm_access` and `group_access`; see [Slash Commands](#slash-commands).

### Reader domains

Put `domains` on a DM or group row to limit shared knowledge reads to records with any listed label or the
`public` label. Omit the key for the full shared corpus or use `domains: []` for public records only. This group row uses the
`eng-helper` agent, which must be declared in `agent.agents`.

```yaml
channels:
  google_chat:
    group_allowlist:
      - id: "spaces/AAA"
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

## Admin Approval Caveat

Many Google Workspace environments require an administrator to approve or publish the Chat app before users can add it to spaces or DM it. If the bot looks correctly configured but nobody can reach it, check Workspace admin approval and app visibility first.

## Chat App Configuration in Google Cloud Console

Configure the Chat app under **APIs & Services > Google Chat API > Configuration**:

1. **App name, Avatar, Description** — set as desired.
2. **"Build this Chat app as a Workspace add-on"** — **uncheck** this. DartClaw is a standalone Chat app, not a Workspace add-on. Note: unchecking is irreversible for this app, which is fine.
3. **"Support app home"** (appears after unchecking the add-on checkbox) — leave **unchecked**. DartClaw does not render a home tab.
4. **Functionality** — check **"Join spaces and group conversations"**. Optionally enable 1:1 messages if you want DM support.
5. **Connection settings** — select **App URL** and enter your DartClaw webhook URL (e.g. `https://your-host.example.com/integrations/googlechat`). This must match `channels.google_chat.webhook_path` in your config, combined with your server's base URL.
6. **Authentication Audience** (appears after unchecking the add-on checkbox) — select **App URL** and enter the same webhook URL. This must match `channels.google_chat.audience` in your config.
7. **Visibility** — either make it available to everyone in your domain (simpler for workshops) or restrict to specific email addresses.

Save the configuration.

## Setup to First Message

1. Configure `channels.google_chat.*` in `dartclaw.yaml` and set the approved row's [development access or restricted chat agent](configuration.md#channel-development-access).
2. Start DartClaw.
3. Configure the Chat app in the Google Cloud Console (see above) with the same webhook path and audience mode.
4. Add the app to a DM or a space.
5. Send a test message.
6. If `dm_access: pairing`, approve the pairing code with development access in the DartClaw UI before retrying.

## Conversations in threads

Webhook and Workspace Events messages in a threaded Google Chat space use the native thread name for the conversation and
the reply. Two threads in the same allowlisted space have separate histories, including after a server restart. If a
thread is required and its name is missing or belongs to a different space, DartClaw refuses the message before
starting a conversation. If Google rejects a reply to the original thread, DartClaw leaves the reply undelivered.

In a DM with [Chat sessions](https://developers.google.com/workspace/chat/sessions) enabled, each session has
its own thread. A command can identify it on the event even when there is no message. If the event and
message name different threads, DartClaw refuses the reset. Ordinary DMs keep their configured DM scope.

Run `/reset` in the thread you want to restart. It archives that thread's active session and creates a fresh session
with the same configured execution and task binding. Other threads retain their histories. DartClaw refuses a reset
while the thread is busy, when the thread cannot be resolved, or when its configured binding has changed. A direct
message with an admitted conversation can also use `/reset`.

On upgrade, existing space-wide messages stay in their original conversation. New threaded messages open a
conversation keyed to their thread, so DartClaw never guesses which legacy messages belong there. When a channel
conversation needs cold recovery, it supplies the successful exchanges it can link to their stored requests and
speakers. Earlier messages with uncertain outcomes remain available in the transcript.

Messages in either ingress path can include up to five files uploaded to Chat, with a 20 MiB limit per file. DartClaw
fetches admitted uploads through the Chat media API. Each file stays with its original sender and thread.
DartClaw uses the [web attachment rules](web-ui-and-api.md#upload-an-attachment) for inline content. It includes up to 20,000 characters of UTF-8 text, JSON or XML. Claude Code and Codex also receive active PNG, JPEG, GIF and WebP files up to 5 MiB as images. Other files stay named. [Google Chat media downloads](https://developers.google.com/workspace/chat/api/reference/rest/v1/media/download)

Typing and replies stay in the original thread, including when a failed edit requires a replacement post. Removing a
group or DM sender through DartClaw’s channel access controls withholds subsequent direct replies to that route.

### Session summary

Mention the bot with `/session-summary` in an existing conversation on an admitted Google Chat row.
In a threaded space, reply within the original thread. The response includes source-only notes and
`/session-source …` commands to reopen exact originals in that conversation. A missing thread, revoked
row or narrower per-member history withholds the handoff. If the requesting thread is known, Google Chat
can show the unavailable notice privately to you. The selected provider must support schema-bound output
and an empty tool grant.

## Slash Commands

Google Chat slash commands are configured in Google Cloud Console, not in DartClaw itself.

Use **Slash command** entries for all DartClaw commands. Do not replace these with **Quick commands**. Quick commands can be added later as optional shortcuts for no-argument actions like `/status` or `/pause`, but DartClaw's primary command setup assumes slash commands, and `/new` in particular depends on slash-command argument handling.

1. Open Google Cloud Console.
2. Go to **APIs & Services** -> **Google Chat API** -> **Configuration**.
3. Under **Commands**, add these as **Slash command** entries:

| Command ID | Command | Description |
|------|------|------|
| `1` | `/new` | Create a task. Usage: `/new description` |
| `2` | `/reset` | Restart the current thread or direct message conversation |
| `3` | `/status` | Show active tasks and session counts |
| `4` | `/stop` | Emergency stop all in-flight tasks |
| `5` | `/pause` | Pause message processing |
| `6` | `/resume` | Resume queued message processing |

4. Save the configuration and wait a few minutes for propagation.

The numeric IDs must match DartClaw's default `SlashCommandParser` mapping. DartClaw accepts both Google Chat slash-command event shapes: `MESSAGE + message.slashCommand` and `APP_COMMAND + appCommandMetadata`.

Slash commands run the same inbound access checks as ordinary messages: a sender `dm_access` denies, a sender still awaiting pairing approval, or a space `group_access` blocks gets no command execution and no reply. `require_mention` is the one check they skip. `/stop`, `/pause` and `/resume` additionally require an admin sender (`governance.admin_senders`); `/new`, `/reset` and `/status` act within what the sender's own session already grants, so passing the inbound checks is enough for them.

`/new` records the conversation's admitting allowlist row as part of the task's origin. The task inherits that
reader and its `domains`. [Channel readers](context-engine.md#channel-members)

This guide documents the supported Console-based setup flow for slash commands. If you automate Chat app configuration by API or Terraform, keep the command IDs aligned with the mapping above.

## Task and Run Notices

Task status and review notices post back to the original thread, or to the original conversation when the request
was unthreaded. DartClaw drops notices when the original route or Reader is no longer authorized. Cards already
delivered remain visible.

Workflow runs post to Google Chat too: a run started from a Chat thread posts its started, awaiting-approval and
finished or failed messages into that thread. A run started elsewhere can post to a Chat space through
`workflow.chat_notifications`, one thread per run, reserved for that run until it ends; see
[Workflow run notifications](configuration.md#workflow-run-notifications).

A task's review card has **Accept** and **Reject** buttons. A click requires the task's original authorized
conversation and an authenticated sender in `governance.admin_senders` (the `users/<id>` form). Anyone else is answered in the click response and the task stays in
review. Every click, allowed or refused, is written to the audit log (guard `TaskReviewGate`, with the sender and task).
An empty list makes every member of the space an admin, as for run approvals, but such a review is recorded as
`channel`, not `admin`, so it is not read as admin feedback ([Review feedback](tasks.md#review-feedback)). A task
started from a Chat message by the agent's `task_create` tool posts its review card back into that space, so list your
reviewers before relying on the card in a shared space. The agent's `task_review` tool applies the same rule to a chat turn, so asking the agent to
accept a task does not get around the card.

The awaiting-approval card has **Approve** and **Reject** buttons. A click must match the original post and route and come from a sender listed in
`governance.admin_senders` (the sender ID is the `users/<id>` form), and an empty list makes every member of the space an
admin (such an approval is recorded as `channel`, not `admin`, so it is not read as admin feedback), so list your
approvers before using buttons in a shared space. DartClaw addresses task review errors and refused approvals
only to the person who clicked, using `privateMessageViewer`. It sends no public fallback if it cannot identify
that person. The request has been tested with simulated participants. Visibility in a live space remains unverified.
After a resolution the card is edited to say who resolved it and loses its buttons. See
[Approving from chat](workflows.md#approving-from-chat).

When the gate names a revise step, the card also has a **Request changes** button. It opens a dialog with a feedback
field, and submitting it sends the run back to that step with the text. The same senders as Approve and Reject may use
it. Anyone else who clicks gets a dialog holding only the refusal. If feedback is blank, the gate is already
resolved or no revisions remain, DartClaw returns the reason as a dialog error. Whether the client keeps the
dialog open on that error remains unverified in a live space.

## Message Formatting

Agent responses use Google Chat's native text markup. DartClaw converts standard Markdown headings, emphasis, strikethrough, code, links, lists, quotes, and tables before delivery; Markdown table separator rows are omitted.

## Testing

- DM the bot directly and verify `dm_access` behaves as configured.
- Add the bot to a space and verify `group_access` plus `require_mention`.
- If `typing_indicator: true`, verify the placeholder appears before long replies complete.
- Ask for a heading, bold text, a code span, and a table; verify native formatting and no Markdown table separator row.
- Confirm the webhook path you registered matches `channels.google_chat.webhook_path`.
- Run `/new`, `/reset`, and `/status` from Google Chat after registering the command IDs above.

## Message recovery

The server uses the Chat message name as the identity across webhook and Space Events delivery.
It sends the settled answer into the original thread and records the native message name for each acknowledged
part. Check [Channel delivery evidence](postgresql.md#channel-delivery-evidence) before repeating a missing post.

## Troubleshooting

| Issue | Likely cause |
|------|--------------|
| `401` on inbound webhook | `audience.type` / `audience.value` does not match the Chat app request JWT, or the server cannot fetch Google's certificates. Set `logging.level: FINE` to log the exact reason |
| Bot cannot send replies | Invalid or unreadable service account credentials |
| DMs are ignored | `dm_access` is `disabled`, `allowlist`, or waiting for pairing approval |
| Every message is answered with "Channel chat requires development: true…" | The allowlist row grants neither development access nor a restricted agent; see [DM Access Control](#dm-access-control) |
| Room messages are ignored | `group_access` blocks the space, `require_mention` is filtering messages, or `bot_user` names a different user than the bot |
| A slash command does nothing | `dm_access` or `group_access` refuses the sender or space; `/stop`, `/pause` and `/resume` also need an admin sender |
| App cannot be added to Chat | Workspace admin approval or app publication is still pending |

## Space Events (Full Participation)

By default, DartClaw only sees messages where the bot is explicitly @mentioned in Spaces. The **Space Events** feature uses the Google Workspace Events API + Cloud Pub/Sub to receive **all messages** in subscribed Spaces. With it, a conversation the bot has joined continues without repeating the @mention.

### How It Works

Google Chat's standard webhook model only pushes `MESSAGE` events when the bot is @mentioned in multi-person Spaces. The Workspace Events API is a separate subscription-based event system that delivers all messages via Cloud Pub/Sub. DartClaw runs both paths simultaneously — webhooks for @mentions/slash commands/card clicks, and Pub/Sub for full message visibility — with automatic deduplication for messages that arrive via both.

`group_access` and `group_allowlist` apply to Space Events traffic exactly as they do to webhook traffic: a message from a space the policy refuses is dropped before it reaches the agent, even though the subscription still delivers it. `require_mention` decides which of the delivered messages are answered:

- With `require_mention: true` (the default), a message that mentions the bot opens its thread, and replies in that thread need no further mention. Threads the bot opened by posting, such as task and workflow notifications, take replies the same way. Any other message is dropped without a reply.
- With `require_mention: false`, every message in an admitted space is answered.

Earlier versions answered every message from Space Events whatever `require_mention` said. Set `require_mention: false` to keep that.

After a restart, DartClaw recognizes a thread it takes part in by the conversation it stored for that thread or the unfinished run that opened it. A thread with neither needs a new mention: one the bot only posted an announcement in, one whose run has ended and which nobody replied in, or one whose conversation maintenance has archived as stale. `/reset` does not end participation. A space without threads needs a mention in every message.

Set `bot_user` so that a mention is recognized in Space Events traffic. Without it, a mention is answered from the copy Google sends to the webhook, and replies in the thread still work.

### Authentication

Workspace Events subscriptions authenticate via **user OAuth** (GA since March 2024). This ties subscriptions to a user who is a member of the target Spaces and requires no Workspace admin approval. Run `dartclaw google-auth` once to authorize and store the refresh token.

If no stored user credentials are available, or their granted scopes do not cover the configured event types, DartClaw logs an actionable error pointing to `dartclaw google-auth` and leaves Space Events disabled – it does not silently degrade. (Cloud Pub/Sub *pull* still uses the service account, which is GCP IAM rather than Workspace-Events auth.)

### GCP Console Setup

Complete these steps before enabling `space_events` in your config:

1. **Enable APIs**: In **APIs & Services > Library**, enable both:
   - **Google Workspace Events API** (`workspaceevents.googleapis.com`)
   - **Cloud Pub/Sub API** (`pubsub.googleapis.com`)

2. **Create a Pub/Sub topic**: In **Pub/Sub > Topics**, create a topic (e.g. `dartclaw-chat-events`). Uncheck **"Add a default subscription"** — you will create the subscription manually in step 4 with a specific name. Leave encryption as Google-managed. Do not enable message storage policies (region restrictions) — the Workspace Events API publishes from Google-internal infrastructure that may not match regional restrictions, causing silent delivery failure.

3. **Grant Google Chat publish permission on the topic**: On the topic's **Permissions** panel, add principal `chat-api-push@system.gserviceaccount.com` with role **Pub/Sub Publisher** (`roles/pubsub.publisher`). This is a Google-managed service account — you are granting it access, not creating it. Without this, subscriptions succeed but no messages arrive.

4. **Create a pull subscription**: In **Pub/Sub > Subscriptions**, create a subscription (e.g. `dartclaw-chat-pull`) on the topic. Delivery type: **Pull**. Leave all other settings (retention, delivery retry, message ordering, dead lettering) as defaults.

5. **Grant your service account subscriber permission**: On the subscription's **Permissions** panel, add your DartClaw service account (the `client_email` from your service account JSON) with role **Pub/Sub Subscriber** (`roles/pubsub.subscriber`). This is on the **subscription**, not the topic — a common point of confusion.

6. **OAuth consent screen and client credentials** (required for Space Events):
   - Configure the OAuth consent screen: in **Google Auth Platform > Data access** (or **APIs & Services > OAuth consent screen** in older Console layouts), add every scope implied by your configured `space_events.event_types`: `chat.messages.readonly` for message events, `chat.memberships.readonly` for membership events, and `chat.spaces.readonly` for space events.
   - Create an OAuth client: in **Google Auth Platform > Clients**, create a client with application type **Desktop app** (not "Web application" — web clients fail unless you configure a matching localhost redirect URI). Download the client credentials JSON.
   - DartClaw uses this to run the one-time `dartclaw google-auth` consent flow. User OAuth is GA and does not require Workspace admin approval.

Wait 2–5 minutes after IAM changes for permission propagation before testing.

### Google Cloud CLI Alternative

If you prefer `gcloud` over the Cloud console, the same setup can be done from the CLI for API enablement, Pub/Sub resource creation, and IAM bindings:

```bash
export PROJECT_ID="your-gcp-project-id"
export TOPIC_ID="dartclaw-chat-events"
export SUBSCRIPTION_ID="dartclaw-chat-pull"
export SERVICE_ACCOUNT_EMAIL="your-bot@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud config set project "$PROJECT_ID"

gcloud services enable \
  chat.googleapis.com \
  workspaceevents.googleapis.com \
  pubsub.googleapis.com

gcloud pubsub topics create "$TOPIC_ID"

gcloud pubsub subscriptions create "$SUBSCRIPTION_ID" \
  --topic="$TOPIC_ID"

gcloud pubsub topics add-iam-policy-binding "$TOPIC_ID" \
  --member="serviceAccount:chat-api-push@system.gserviceaccount.com" \
  --role="roles/pubsub.publisher"

gcloud pubsub subscriptions add-iam-policy-binding "$SUBSCRIPTION_ID" \
  --member="serviceAccount:${SERVICE_ACCOUNT_EMAIL}" \
  --role="roles/pubsub.subscriber"
```

The Google Chat app configuration itself, including slash commands, is still documented here using the Google Chat API Console flow. Keep using the Console for that unless you have independently verified an automation path that supports the same fields.

### Configure `dartclaw.yaml`

Add these sections under `channels.google_chat`:

```yaml
channels:
  google_chat:
    # ... existing config ...
    oauth_credentials: "/path/to/oauth-client-credentials.json"
    pubsub:
      project_id: "your-gcp-project-id"
      subscription: "dartclaw-chat-pull"
      poll_interval_seconds: 2
      max_messages_per_pull: 100
    space_events:
      enabled: true
      pubsub_topic: "projects/your-gcp-project-id/topics/dartclaw-chat-events"
      event_types:
        - message.created
      include_resource: true
```

| Field | Default | Notes |
|-------|---------|-------|
| `oauth_credentials` | — | Path to OAuth client credentials JSON used by `dartclaw google-auth` when `--client-credentials` is omitted |
| `pubsub.project_id` | — | GCP project ID (required when space_events enabled) |
| `pubsub.subscription` | — | Pull subscription name (required) |
| `pubsub.poll_interval_seconds` | `2` | How often to pull; minimum 1 |
| `pubsub.max_messages_per_pull` | `100` | Batch size; max 100 (Pub/Sub API limit) |
| `space_events.enabled` | `false` | Opt-in; existing deployments unaffected |
| `space_events.pubsub_topic` | — | Full topic resource path (required) |
| `space_events.event_types` | `['message.created']` | Shorthand; expanded to full form at runtime |
| `space_events.include_resource` | `true` | Full payload (4h TTL) vs name-only (7d TTL) |

### Authenticate User OAuth

Run the one-time consent flow from a machine with a browser:

```bash
dartclaw google-auth
```

Or pass the client credentials path explicitly:

```bash
dartclaw google-auth \
  --client-credentials /path/to/oauth-client-credentials.json
```

Use a Google OAuth client of type **Desktop app** for this flow. A `web` OAuth client can fail with `Access blocked: This app’s request is invalid` unless you explicitly configure a matching `http://localhost:<port>` redirect URI and run `google-auth --port <that-port>`.

DartClaw stores the resulting refresh token in `google-chat-user-oauth.json` under `data_dir` with owner-only permissions on Unix. This stored file is the runtime credential for Workspace Events subscriptions, and it is shared with reactions auth when `reactions_auth: user`. The `oauth_credentials` config field, by contrast, should point to the Google-downloaded OAuth client JSON used only to run `dartclaw google-auth`.

The consent flow requests the union of the scopes required by the configured `space_events.event_types` and any reaction scopes implied by `reactions_auth`. On startup, the stored refresh token is used for Workspace Events subscription management while Pub/Sub pull continues to use the service account.

### Emoji Typing Indicator Setup

If you want the emoji typing state, set `typing_indicator: emoji` and `reactions_auth: user`.

Google Chat reactions require the `chat.messages.reactions` scope. If you change reaction-related config or add new scopes later, rerun `dartclaw google-auth --force` so the stored credential is refreshed with the full consent set.

The shared `google-chat-user-oauth.json` file is used for both user-auth Workspace Events subscriptions and reactions auth, so there is only one Google Chat user OAuth credential to manage.

Reactions are created as the authenticated user, not the bot. The messages still come from the service account, but the emoji reaction shows the signed-in user's profile in Google Chat.

### Subscription Lifecycle

Subscriptions are managed automatically:

- **Created** when the bot is added to a Space (`ADDED_TO_SPACE` webhook event)
- **Renewed** proactively at 75% of TTL (3 hours for 4-hour full-data subscriptions)
- **Deleted** when the bot is removed from a Space
- **Reconciled** on startup — expired subscriptions are recreated, orphaned ones pruned

Manual management is available via the API:
- `GET /api/google-chat/subscriptions` — list active subscriptions
- `POST /api/google-chat/subscriptions` — create subscription (`spaceId` in JSON body)
- `DELETE /api/google-chat/subscriptions` — delete subscription (`spaceId` in JSON body)

Both mutations cap the request body at 256 KB and answer `413 REQUEST_TOO_LARGE` above it.

### Troubleshooting

| Issue | Likely cause |
|-------|-------------|
| `403 PERMISSION_DENIED` on Pub/Sub pull (`pubsub.subscriptions.consume`) | Service account missing **Pub/Sub Subscriber** role on the subscription |
| `403 SERVICE_DISABLED` on subscription creation | **Google Workspace Events API** not enabled in the project |
| `space_events.enabled is true but no user OAuth credentials were found` in startup logs | You have not run `dartclaw google-auth`, or you ran it with a different `data_dir` / config file |
| `Stored user OAuth credentials are missing required scopes` in startup logs | The stored credential predates a config change. Rerun `dartclaw google-auth --force` to refresh the consent set |
| `Access blocked: This app’s request is invalid` during `google-auth` | You used a `web` OAuth client without an authorized localhost redirect. Use a **Desktop app** OAuth client instead |
| Subscription creates OK but no messages arrive | Missing `chat-api-push@system.gserviceaccount.com` **Publisher** permission on the topic |
| Duplicate message processing | Deduplication should handle this automatically; check logs for `MessageDeduplicator` warnings |
| Subscription expires after 4 hours | Normal with `include_resource: true`. DartClaw auto-renews at 75% TTL. If DartClaw was down, it recreates on startup |

See also [Configuration](configuration.md), [Web UI & API](web-ui-and-api.md), and [Getting Started](getting-started.md).
