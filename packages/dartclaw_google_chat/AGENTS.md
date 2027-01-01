# Package Rules — `dartclaw_google_chat`

**Role**: Google Chat channel adapter — REST client, signed webhook ingress, Pub/Sub pull and Workspace Events subscription lifecycle. No sidecar binary. Entry point: `GoogleChatChannel`; outbound: `GoogleChatRestClient` + `ChatCardBuilder`; inbound: `GoogleChatWebhookHandler` or `PubSubClient` + `CloudEventAdapter`; subscription lifecycle: `WorkspaceEventsManager`.

## Shape
- The installed queue sends settled answers through `ChannelClaims`. Preserve the message resource name and native thread in both ingress paths. A missing receiver ID after a claimed write blocks a second send.
- **Outbound**: agent reply → `markdownToGoogleChat()` → balanced native-markup chunking (max 4000) → `GoogleChatRestClient` per-space write queue → `chat.googleapis.com/v1` → Google Chat. `replyPrivately` sets `privateMessageViewer` to the authenticated message's sender and requires the original thread, including on retries.
- **Inbound** has two paths that converge: synchronous webhook (`GoogleChatWebhookHandler` after `GoogleChatJwtVerifier`) OR async Pub/Sub (`PubSubClient` pull loop → `CloudEventAdapter` → sealed `AdapterResult`) — both admit through `GoogleChatChannel.threads` (core's `ThreadParticipation` over `ChannelInboundGate`; webhook: `_refuseByInboundGate`; Pub/Sub: `GoogleChatSpaceEventsWiring._admitted`) and pass through `MessageDeduplicator` (in core) → `ChannelMessage` → `ChannelManager` → `ChannelTaskBridge`.
- **Subscription lifecycle**: `WorkspaceEventsManager.reconcile()` creates/recovers expired Workspace Events subs at startup; renewal fires at 75 % of TTL; full-data subs require user-OAuth (not service-account).

## Boundaries
- May depend on `dartclaw_core`, `dartclaw_kernel`, `dart_jsonwebtoken`, `googleapis_auth`, `http`, `logging`, `path`, `pointycastle`, `shelf` and `shelf_router`. Must not depend on `dartclaw_whatsapp`, `dartclaw_signal`, or `dartclaw_runtime`.
- Webhook (synchronous) ingress and JWT verification live here (`GoogleChatWebhookHandler`, `GoogleChatJwtVerifier`); Pub/Sub (async) ingress does too. Both paths converge through `MessageDeduplicator` in `dartclaw_core` — keep them idempotent.
- Follows the channel adapter pattern documented in `dartclaw_core`.
- **`lib/testing.dart` is this package's test-double entry point** – `FakeGoogleChatRestClient` lives in `lib/src/testing/` and is re-exported from `lib/testing.dart` with an explicit `show` clause. The package barrel must **not** re-export it: `dartclaw_google_chat.dart` stays free of `Fake*` symbols, and a consumer opts in by importing `package:dartclaw_google_chat/testing.dart` from a test. The fake lives here rather than in `dartclaw_testing` because that package production-depends on core-and-below only, and a `test/` tree is unreachable across packages: only `lib/` crosses a package boundary, so the port's owner is the one package every consumer already depends on.

## Conventions
- Resource-name regexes in `google_chat_rest_client.dart` are the validation source of truth. Use `userNamePattern` for private viewers in both REST and synchronous click responses. A missing viewer means no public fallback.
- Webhook authentication targets the standalone Chat app. URL audiences require Google's verified Chat service account email. Project-number audiences use the Chat service account's own certificates. Accepting an add-on payload shape does not enable add-on authentication.
- Both ingress paths validate required threads through `resolveMessageThread` and fetch uploads after admission and deduplication. Google Chat `/reset` and `/new` require a known conversation route and carry its validated thread in both slash payload shapes. The queue opens the typing indicator once per dispatched batch.
- Outbound text goes through `markdownToGoogleChat()` then `chunkNativeChatMarkup(maxSize: 4000)`. Google Chat uses `*bold*` (single-star), `_italic_`, `<url|text>`. Formatting that crosses a chunk boundary is closed and reopened. The first chunk carries `metadata['isFirstChunk'] = true` — sender attribution is applied only there.
- Per-space writes serialize through `_SpaceWriteQueue` in `GoogleChatRestClient` to preserve message ordering. Don't issue raw `http.post` against `chat.googleapis.com/v1` — go through the client.
- Two auth paths coexist: `GcpAuthService` (service account, for Chat REST) and `UserOAuthAuthService` (user-delegated, required for Workspace Events subscriptions). Subscriptions don't work with service-account auth.
- `CloudEventAdapter` returns a sealed `AdapterResult` (`MessageResult` / `Filtered` / `LogOnly` / `Acknowledged`). Always exhaustively switch — `Acknowledged` means "ack to stop redelivery" and is **not** an error.
- `GoogleChatConfig.fromYaml` is the only parse entry point; `dartclaw_runtime`'s `resolveChannelConfig` calls it. This package registers nothing.

## Gotchas
- Workspace Events subscription TTLs: 4h for full-data, 7d for name-only. Renewal fires at **75%** of TTL (`_renewalFraction = 0.75`), not at expiry. `reconcile()` recreates expired subs at startup; 409 `ALREADY_EXISTS` is recoverable by fetching the existing sub.
- `PubSubClient` is pull-based with default 2s interval, max 100 msgs/pull, exponential backoff capped at 32s, degrades after 5 consecutive errors, gives up after 10. Yields to the timer queue every iteration — do not introduce `await Future.delayed(Duration.zero)` patterns or microtask-only awaits in the loop (causes microtask starvation; see `dev/LEARNINGS.md`).
- Every Chat send uses the service account, so there is no native quoted reply: Google refuses `quotedMessageMetadata` without user auth. `quote_reply: sender` prefixes text instead.
- An edited typing placeholder becomes the reply. Never delete it: Chat leaves a permanent "deleted by its author" line.
- Reactions silently latch off after the first 403 / insufficient-scope response (`addReaction` returns `null`). Test flows that depend on reactions must reset that latch.
- `ownsJid()` is `jid.startsWith('spaces/')` — Chat resource names, not JIDs. Don't add `@` heuristics.
- `GoogleChatWebhookHandler` runs `_refuseByInboundGate` before **both** slash-command dispatch (`MESSAGE` and `APP_COMMAND`) and message dispatch. Adding a
  new inbound event that acts on a sender's behalf means routing it through that helper, not a second check.
  Only the mention stage is ever skipped: for a parsed slash command, and for every space message while `bot_user`
  is unset, since Chat sends the webhook only messages that address the app.
- The Pub/Sub path gates in `GoogleChatSpaceEventsWiring._admitted`, acks refused traffic, and deduplicates only after
  admission: a refused copy that marked the name as seen would lose the webhook copy of the same mention.
- A space message needs a mention or a thread the bot takes part in. Sends and admissions note the thread on
  `GoogleChatChannel.threads`; the `tookPartInThread` lookup the runtime supplies answers after a restart from the stored
  conversation or run thread, with no Google API call.
- `resolveSpaceType` in `google_chat_utils.dart` is the one space-kind resolver for both ingress paths. Its
  fallback fails closed to `DM`; `CloudEventAdapter` passes `fallback: 'SPACE'` because subscriptions exist only
  for named spaces. Do not re-derive the space kind from `space['type']` / `space['spaceType']` anywhere else.
- Bot-message filtering happens in `CloudEventAdapter` against `_botUser` (e.g., `users/BOT_ID`), and mentions are matched against the same id. When changing the bot identity, also update `GoogleChatConfig.botUser` — they must match.

## Testing
- `test/pubsub_client_test.dart` injects a `delay` override — never sleep in real time.
- `test/workspace_events_manager_test.dart` uses `_clockOverride` and `_delayOverride` for renewal scheduling.
- `test/cloud_event_adapter_test.dart` covers structured CloudEvent + Pub/Sub binding format (attributes vs body) — both shapes must work.
- `fake_async` is in dev-deps for renewal-timer tests.
- This package dev-depends on `dartclaw_testing` only for the core-owned `FakeGoogleJwtVerifier`, which is also used by server suites. The package-owned `FakeGoogleChatRestClient` remains behind `package:dartclaw_google_chat/testing.dart` because its port is owned here.

## Key files
- `lib/dartclaw_google_chat.dart` — barrel.
- `lib/src/google_chat_channel.dart` — `Channel` impl, placeholder/reaction tracking, sender attribution.
- `lib/src/google_chat_threaded_notifications.dart` — the `ThreadedNotifications` capability (`GoogleChatChannel.threadedNotifications`): reads the canonical `threadId` from both ingress paths and checks it against the destination space, renders task and run cards through `ChatCardBuilder`, owns the one card-then-plain-text threaded send (`threadKey` for a new thread, server `threadName` for an existing one), and `edit` (patches the card via `editCardMessage`, so a resolved post loses its buttons; a text-only response is refused). A send returns a `ThreadedPost` only when the API names both message and thread, and its `messageId` is the message `name` a click on that card reports.
- `lib/src/chat_card_builder.dart` — Cards v2 builders; `taskNotification` and `runNotification` are siblings (the run card carries buttons only when given `actions`; both share `_actionButton`).
- `lib/src/google_chat_webhook.dart` / `google_chat_jwt_verifier.dart` — synchronous ingress and Google JWT verification. `_handleCardClicked` routes `task_accept`/`task_reject` to `ChannelReviewHandler` with the clicking `user.name` and channel type (the runtime gates and audits; no nonce) and `run_approve`/`run_reject`/`run_request_changes`/`run_request_changes_submit` to the injected `ChannelRunApprovalHandler`; the adapter only parses the click and answers the clicker, the runtime owns the gate, nonce and audit. Request changes is a dialog: the button (`OPEN_DIALOG`) arrives as `CARD_CLICKED` with `dialogEventType` `REQUEST_DIALOG` and is asked through `checkRequestChanges`; a permitted sender gets a dialog (`requestChangesDialog`: multiline `feedback` input and a submit button carrying run, step, nonce and post), anyone else a dialog holding only the refusal (`messageDialog`) so no one types into a refused form. `SUBMIT_DIALOG` carries the text at `common.formInputs.feedback.stringInputs.value[0]`, passed verbatim as `requestChanges` feedback; success closes with `actionStatus` `OK`, any refusal or failure answers `INVALID_ARGUMENT` with `userFacingMessage`. Both dialog events must be flagged `isDialogEvent` with the matching `dialogEventType` or they are ignored. Two assumptions only a live space confirms: the dialog stays open and shows `userFacingMessage` on `INVALID_ARGUMENT`, and a `SUBMIT_DIALOG` event carries `message.name`; the dialog's submit button also echoes the post it was opened from (`postMessageId` parameter, read when the event has no message) so the handler's post check never depends on it; the add-on payload normalizer forwards `isDialogEvent`/`dialogEventType` from `buttonClickedPayload` on the same assumption, and replies stay in the HTTP-endpoint shape.
- Publication controls use Cards v2 in the existing named thread. A click supplies the authenticated user, the clicked message name and the verified thread. The adapter sends requester-only receipts with `privateMessageViewer`.
- `lib/src/google_chat_rest_client.dart` — REST endpoints, resource-name regexes, per-space write queues, reaction latch.
- `lib/src/pubsub_client.dart` — pull loop, backoff, health status.
- `lib/src/cloud_event_adapter.dart` — sealed `AdapterResult` types, CloudEvent → `ChannelMessage`.
- `lib/src/workspace_events_manager.dart` — subscription create/renew/reconcile, persisted records.
- `lib/src/google_chat_space_events_wiring.dart` / `google_chat_subscription_routes.dart` — Pub/Sub dispatch and the subscription REST surface; construction and mounting stay in `dartclaw_runtime`.
- `lib/src/space_events_auth.dart` / `google_oauth_setup.dart` — startup user-OAuth resolution and CLI-independent OAuth setup mechanics.
- `lib/src/markdown_converter.dart` — thin Google Chat link/plain-text wrappers over core's shared Markdown converter.
- `lib/src/gcp_auth_service.dart` / `lib/src/user_oauth_auth_service.dart` — service-account vs user-OAuth clients.
- `lib/testing.dart` + `lib/src/testing/fake_google_chat_rest_client.dart` — `GoogleChatRestClient` double, opt-in and not barrel-exported.
