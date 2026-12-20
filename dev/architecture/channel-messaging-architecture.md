# DartClaw Channel Messaging Architecture

How messages from WhatsApp, Signal, Google Chat and Slack are normalized, access-gated, routed to agent turns and answered through channel adapters, including thread binding, task and workflow-run notifications, run approvals from chat, and the governance around shared channels. Session keys and scoping belong to [session-state-architecture.md](session-state-architecture.md), turn execution to [control-protocol.md](control-protocol.md), guards, audit and emergency enforcement to [security-architecture.md](security-architecture.md), the task lifecycle to [task-execution-architecture.md](task-execution-architecture.md), and config keys to [configuration-architecture.md](configuration-architecture.md).

**Current through**: 0.31.0

---

## 1. Overview

| Channel | Transport | Sidecar / integration | Package |
|---------|-----------|-----------------------|---------|
| **WhatsApp** | GOWA webhook | Go binary (`gowa`) as subprocess | `dartclaw_whatsapp` |
| **Signal** | signal-cli HTTP daemon, SSE in, JSON-RPC out | `signal-cli` as subprocess | `dartclaw_signal` |
| **Google Chat** | Webhook and Pub/Sub pull in, REST out | none | `dartclaw_google_chat` |
| **Slack** | Socket Mode WebSocket or signed Events API webhook in, Web API out | none | `dartclaw_slack` |

The web UI is not a channel adapter. `ChannelType.web` exists only to label turns and sessions; web chat enters through the session message routes and never touches `ChannelManager`.

Three principles shape the code:

1. **Normalize early.** Each adapter converts its platform payload into one `ChannelMessage` at the ingress point. Nothing downstream sees WhatsApp JIDs, Chat space payloads or Signal envelopes.
2. **Outpost pattern.** WhatsApp and Signal use external binaries managed as subprocesses and spoken to over their native HTTP APIs ([ADR-005](../adrs/005-whatsapp-integration.md)). No shared runtime, no dependency contamination.
3. **Core abstractions, platform packages.** `Channel`, `ChannelManager`, `MessageQueue`, thread binding and `ChannelTaskBridge` live in `dartclaw_core`; adapters live in their own packages and depend on core, never on each other. `ChannelWiring` in `dartclaw_runtime` assembles it all.

Chat-side behavior is model-first: no host code parses chat prose into task, review or advisor commands ([ADR-054](../adrs/054-model-first-delegation-and-one-authority-per-concern.md); `dev/tools/fitness/check_no_prose_parsing.sh` keeps it so). The deterministic exceptions are the reserved commands in §4.2, which are enforcement and must not depend on a model turn.

---

## 2. Channel Abstraction

### 2.1 ChannelMessage

`ChannelMessage` (`packages/dartclaw_core/lib/src/channel/channel.dart`) is the single inbound type: `id`, `channelType`, `senderJid`, `groupJid` (null for a DM), `text`, `timestamp`, `mentionedJids`, `metadata`, `attachments`.

| Channel | Metadata keys |
|---------|---------------|
| Google Chat | `spaceName`, `spaceType`, `spaceDisplayName`, `senderDisplayName`, `senderAvatarUrl`, `messageName`, `messageCreateTime`, `threadId` for webhook or `threadName` for Space Events |
| WhatsApp | `pushname`, `repliedToId` |
| Signal | `sourceName`, `sourceUuid` |
| Slack | `spaceName` (conversation ID), `threadId`, `senderDisplayName`, `messageTs` |

`senderDisplayName` reads `senderDisplayName`, then `pushname`, then `sourceName`.

**Thread key.** `threadId` (`threadIdMetadataKey`) is the platform-neutral thread key. Slack and the Google Chat webhook set it. `ChannelManager.deriveSessionKey` adds it to the session key under every scope. The queue and its early acknowledgements copy it to reply metadata for the adapter. Google Chat Space Events still supplies its native name as `threadName` for bindings, and that path retains its space key. A message without `threadId` uses its unthreaded key.

**Attachments.** Slack and Google Chat download files after access checks. Each `ChannelMessage` keeps its own ordered attachments through debounce and pause. Channel dispatch stages the files per source and records a manifest for each source even when several share one turn.

### 2.2 ChannelResponse

`ChannelResponse` carries `text`, `mediaAttachments`, `metadata`, `replyToMessageId` and `structuredPayload` (Chat Cards v2, Slack blocks). A producer that sets `structuredPayload` also sets `text`: it is the delivery fallback when structured rendering is unavailable or fails. Adapters deliver that `text` verbatim and never re-derive one from the payload; an empty `text` may become a generic placeholder.

### 2.3 Channel contract

`Channel` (`channel.dart`) declares `name`, `type`, `connect`, `sendMessage`, `startTyping` / `stopTyping` (default no-op), `ownsJid`, `disconnect`, `formatResponse` and `threadedNotifications` (default null, §5.1).

`ownsJid` is the routing predicate `ChannelManager` uses to find the adapter for a message:

| Channel | Owns |
|---------|------|
| WhatsApp | ends with `@s.whatsapp.net` or `@g.us` |
| Signal | strict E.164 or UUIDv4 only (direct recipients). Any other outbound recipient is treated as a group ID, so a group message is matched through its sender |
| Google Chat | starts with `spaces/` |
| Slack | `^[UWCGD][A-Z0-9]+$` (user, channel or DM ID) |

### 2.4 ChannelManager

`ChannelManager` (`channel_manager.dart`) registers channels, connects and disconnects them (a channel that fails to connect is logged and skipped), finds the owning channel from the sender JID, group JID or `metadata['spaceName']`, derives the session key (`deriveSessionKey`, scoping rules in session-state-architecture), and runs the routing in §3. It gets pause state from `PauseController` through three callbacks (`isPaused`, `enqueueForPause`, `pausedByName`) so core stays free of runtime types. A message no channel owns is dropped with a warning.

---

## 3. Inbound Pipeline

[![Inbound pipeline: adapters, gate, dedup, ChannelManager, bridge, queue](diagrams/channels-inbound-pipeline.svg)](diagrams/channels-inbound-pipeline.svg)

**Adapters.** WhatsApp (`handleWebhook`), Signal (SSE `_handleEvent`), Google Chat (`GoogleChatWebhookHandler`, `GoogleChatSpaceEventsWiring`) and Slack (`SlackChannel` over the envelope dispatch, §13.1) parse, drop their own and bot messages, and normalize. The numbered stages below match the figure.

1. **Access gate.** Every path calls `ChannelInboundGate.evaluate` (`inbound_gate.dart`): DM messages go through `DmAccessController` (`pairing`, `allowlist`, `open`, `disabled`), group messages through `GroupAccessMode` and the group allowlist, then through `MentionGating`, which applies to group messages only. The gate is pure. It returns a `ChannelInboundDecision` and each adapter keeps its own logging and pairing effect: Google Chat and Slack post the pairing code into the conversation, WhatsApp and Signal only record it for confirmation through the settings page or the `dm-pairing` API. A `DmAccessController` allows 3 pending pairings, 8-character codes, 1 hour expiry. A missing controller or `MentionGating` admits at that stage. WhatsApp and Signal put nothing in `mentionedJids`, so group gating there depends on `mention_patterns`; Slack admits an un-mentioned reply in a thread the bot took part in (§13.2). The Google Chat Space Events path runs the gate with mention gating off and acks (never nacks) a refused message. A registered Chat or Slack slash command also skips mention gating.
2. **Deduplication.** One `MessageDeduplicator` (bounded insertion-ordered set, capacity 1000, keyed on the Chat message resource name) is shared by the Chat webhook and Pub/Sub paths so a message that arrives on both is processed once. It exists only when space events are enabled, Pub/Sub is configured and the user OAuth client resolves; without it the webhook path skips deduplication. Slack Events API requests use their own ledger keyed on `event_id`, checked per envelope before the gate runs (§13.1). WhatsApp and Signal do not deduplicate.
3. **ChannelManager.** Derives the ordinary channel session key and checks whether to hold the message for a pause. Reserved commands pass the pause check. A message no channel owns is dropped with a warning.
4. **Bridge.** `ChannelTaskBridge.tryHandle` (§4). Without a bridge (tests) the message goes straight to the queue.
5. **Queue.** `MessageQueue` (§7.1). A message held by a pause is replayed onto it directly on `/resume`, so the bridge and its rate limit are skipped (§9.3).
6. **Dispatch.** `dispatchChannelTurn` (§7.2) starts the turn.

---

## 4. Channel-Task Bridge

`ChannelTaskBridge` (`channel_task_bridge.dart`) handles reserved commands and per-sender rate limiting over injected callbacks. This keeps `dartclaw_core` free of runtime types.

### 4.1 Routing precedence

`tryHandle` evaluates in this order and returns `true` when it consumed the message:

| Step | Check | Consumes |
|------|-------|----------|
| 0 | Reserved command (§4.2) | when recognized, whether executed or refused |
| 1 | Per-sender rate limit (`SlidingWindowRateLimiter`) | when over the limit; admins and reserved commands are exempt; the sender gets a rejection reply naming the limit |

The same rate limit applies to bound and unbound threads. Pause replay enters the queue directly.

### 4.2 Reserved commands

`ReservedCommandHandler` (`dartclaw_runtime/lib/src/runtime/reserved_command_handler.dart`) recognizes `/stop` (and `stop!`), `/pause`, `/resume`, `/bind <taskId>`, `/unbind`, matching only the exact command or the command followed by a space. They are deterministic on purpose and bypass both rate limiting and pause queueing. All of them are admin-only (`governance.admin_senders`; an empty list makes every sender an admin). A refusal sends the reply and first writes one `AuditEntry` through `GuardAuditLogger.writeEntry`: guard `ReservedCommand`, hook `channel_command`, verdict `block`, the command name without arguments as `tool`. A missing logger writes nothing and a failing write is logged; the reply is sent either way. Admin commands write no entry.

| Command | Effect |
|---------|--------|
| `/stop`, `stop!` | `EmergencyStopHandler`: cancel active turns and running tasks (security-architecture, emergency controls) |
| `/pause` / `/resume` | §9.3 |
| `/bind <taskId>` | bind the current thread to a live task (§5.4); needs `features.thread_binding.enabled` |
| `/unbind` | remove the current thread's task binding |

Google Chat registers its own slash commands (`/new`, `/reset`, `/status`, `/stop`, `/pause`, `/resume`) and handles them in `SlashCommandHandler` (§10.6), which gates `/pause`, `/resume` and `/stop` on the same admin predicate but writes no audit entry. Slack registers `/stop`, `/pause`, `/resume` and routes them through the reserved-command path (§13.3).

### 4.3 Creating and reviewing tasks from chat

No host grammar turns chat text into tasks or reviews. The surfaces are:

| Surface | Channels | Notes |
|---------|----------|-------|
| `/new <description>` slash command | Google Chat | creates and auto-starts a task (`trigger: slash_command`), no admin check beyond the access gate |
| `task_create` MCP tool | any channel turn | the model decides; the calling turn's `TurnProvenance` is recorded as the task's run origin (§4.4) |
| `task_review` MCP tool (`accept`, `reject`, `push_back`) | any channel turn | model-invoked. A chat caller needs a live admin sender and a task from its admitted conversation. A delegated turn cannot review |
| Accept / Reject card buttons | Google Chat (`task_accept`, `task_reject` in `CARD_CLICKED`) | `ChannelReviewHandler` wrapped by `adminGatedReviewHandler`, audited as guard `TaskReviewGate` (`task/channel_review_gate.dart`). The card route must match the admitted task origin. The clicker is recorded as resolver `admin` when `governance.admin_senders` lists it, else `channel` (empty list: every sender may act, none recorded as admin), on a `review_feedback` row committed with the status change; a row that cannot be written leaves the task in review |
| `task_bind`, `task_unbind` tools; `/bind`, `/unbind` | threaded channels | admin-gated twins (§5.4) |

The review-ready notification tells the reader to open the web UI "or tell me here to accept or reject it"; the latter reaches the agent as an ordinary turn.

### 4.4 Run origin

Every task records one **run origin** (`RunOrigin` in `dartclaw_core/lib/src/task/run_origin.dart`, shared with
workflow runs) under `task.configJson['origin']`. The host sets it at creation. `TaskService.create(origin:)` removes any
`origin` a client puts in `configJson`, and `Task.origin` is the typed reader. A chat start records its channel type,
recipient, thread, session key, sender and admitting allowlist row when available. The channel binder records a
proof of the resolved agent, provider, execution mode, profile and workspace. `task_create` and `workflow_run` copy
both the row and proof from the calling turn. `/new` resolves both through channel wiring. Delegation carries the
origin forward.

Other task origins include `web` (with the session key for web chat), `api` (`cli` for the connected CLI),
`cron` and `mcp` (for `task_create` without a calling turn). An absent origin reads as `unknown`, and a 0.28.1 chat
origin without a `surface` key decodes as its channel.

Chat work requires a complete `RunOrigin.chat`, a current admitting row and matching execution binding evidence.
`ChannelWorkAuthority` checks the stored target against the conversation and thread of the authenticated caller.
Work with missing or incompatible binding evidence stays available for operator inspection.
Delegated workflow steps use their parent run's origin. Budget and loop notices for task execution use the task ID
captured at turn admission. A direct conversational turn uses its live `TurnProvenance`.


---

## 5. Thread Binding

A task binding gives replies in a channel thread the associated task ID. A run binding holds the thread a workflow run posts into.

Task binding is opt-in through `features.thread_binding.enabled` (default off). The `ThreadBindingStore` itself exists when that flag is on **or** `workflow.chat_notifications` is configured, so `chat_notifications` alone gives one thread per run and no task binding. `ChannelWiring.taskThreadBindingStore` is the store only while the flag is on, and every task-binding reader and writer goes through it.

### 5.1 The `ThreadedNotifications` capability

`Channel.threadedNotifications` (`threaded_notifications.dart`) is the single declaration that a channel threads. A channel without it cannot hold a binding, and core never names a platform's thread key. `ChannelManager.threadedNotificationsFor(channelType)` resolves it.

| Operation | Role |
|-----------|------|
| `extractThread(metadata)` | Thread identity of an inbound message, or null. Google Chat: the webhook’s `threadId` or the Space Events adapter’s `threadName` (`spaces/X/threads/Y`). Slack: `<conversationId>:<thread_ts>` from `spaceName` and `threadId` |
| `render(ChannelNotification)` | Turns a semantic notification (kind `task` or `run`, text, title, status, body, error, facts, `reviewActions`, labelled `actions` with `actionData`) into the channel's native card or blocks beside its plain text |
| `sendToNewThread(recipient, response, threadKey:)` | First message of a thread; returns `ThreadedPost(threadId, messageId)` or null |
| `sendToThread(recipient, response, threadId:)` | Message into an existing thread; same return |
| `edit(recipient, messageId, response)` | Replaces a posted message, buttons included; returns whether the channel accepted it |

WhatsApp and Signal declare nothing and receive plain `sendMessage` calls. Slack's two sends also record bot participation so a mention-free reply in a thread the bot opened is admitted.

### 5.2 Model and store

`ThreadBinding` (`thread_binding.dart`) is immutable: `channelType`, `threadId`, `kind` (`task` or `run`), `targetId`, `createdAt`, `lastActivity`. The compound key is `<channelType>::<threadId>`. `ThreadBinding.task(...)` and `ThreadBinding.run(...)` are the constructors. JSON keeps `taskId` for a task, uses `runId` for a run and adds `kind`. A row without `kind` reads as a task. The decoder ignores `sessionKey` in older rows.

`ThreadBindingStore` is an in-memory map backed by `<dataDir>/thread-bindings.json` (atomic temp-file-and-rename writes). Writes serialize by path and publish the new map to synchronous lookups only after the rename succeeds. Under the same lock, task writers check the current task status before claiming a free thread. Removal compares kind, target and creation time at the selected key, so a reply can refresh activity without invalidating the removal. For a chat caller, `task_unbind` checks every destination under the lock and leaves all bindings intact if any falls outside the caller's thread. `load()` keeps every well-formed row, because it runs before channels register and cannot tell an unresolvable row from one whose channel is still starting. Retirement is left to the idle sweep and `reconcile`.

### 5.3 Reply context and lifecycle

At channel dispatch, `ThreadBindingStore.recordTaskReply` looks up the current task binding by channel type and the identity from `ThreadedNotifications.extractThread`. It refreshes `lastActivity` and returns the task ID for the active turn. The reply uses the ordinary channel session, history, reader and execution policy. The binding requires no task session and grants no access to the task transcript.

[![Thread binding lifecycle: creation, reply context, removal, startup reconcile](diagrams/channels-thread-binding-lifecycle.svg)](diagrams/channels-thread-binding-lifecycle.svg)

| Phase | Mechanism |
|-------|-----------|
| Creation | Task bindings come from `/bind`, `task_bind` and `POST /api/tasks/<id>/bindings`. A run binding is written for a run started outside chat that opens a thread at its configured destination (§6) |
| Active | Dispatch looks up the current task binding and refreshes `lastActivity` |
| Removal | `ThreadBindingLifecycleManager` subscribes to `TaskStatusChangedEvent` and deletes a task's bindings when the task reaches a terminal state. A periodic sweep (every 5 minutes) removes task bindings idle longer than `features.thread_binding.idle_timeout_minutes` (default 60). `/unbind` and `DELETE /api/tasks/<id>/bindings/...` remove one binding. `task_unbind` removes all bindings for the task. The run subscriber deletes a run binding after its terminal post. The sweep skips run bindings so an approval can wait longer than the timeout |
| Startup | `reconcileThreadBindings` (`runtime/service_wiring_notifications.dart`) passes the non-terminal task IDs and run IDs to `ThreadBindingStore.reconcile`, dropping bindings of terminal or unknown targets, then `ThreadBindingLifecycleManager` starts (`ServiceWiring._wireThreadBinding`) |

The manager serializes its cleanup operations; `dispose()` cancels new work and drains pending writes, and a persistence failure is logged without blocking later cleanup.

### 5.4 Writers and conflicts

Three explicit writers create or remove task bindings: `/bind` and `/unbind`, `task_bind` and `task_unbind` (MCP tools), and the `/api/tasks/<id>/bindings` routes. All resolve the thread through the capability, so the read and write sides agree on the key. Each bind writer refuses a terminal or unknown task and a thread already bound to another task. An operator managing bindings sees a conflict when the thread has a run binding. Chat writers can only act on work from their own admitted conversation. A writer cannot remove a run binding. The `channel_type` enum of `task_bind` is the registered channels that declare the capability, read at each call; the API route answers 400 for a channel without it and 409 for a terminal task. `/bind` and `/unbind` act on the thread the message was typed in, so Slack registers neither as a slash command (a slash payload carries no thread).

---

## 6. Notifications and Run Approvals

### 6.1 Delivery

`TaskNotificationSubscriber` and `WorkflowRunNotificationSubscriber` (`dartclaw_runtime/lib/src/task/`) build a
`ChannelNotification` and deliver it through `ChannelNotificationDelivery`. Channel work uses its stored Run Origin.
The delivery helper verifies the current allowlist row, execution binding, recipient and native thread, then passes
that check to the adapter for each write, including a retry or approval edit. A revoked Reader, unavailable channel, missing required
thread or failed post stops delivery. Logs record the refusal or failure separately from work status and omit the
notification body. Revocation stops future writes. Recipients can still see bytes already delivered.

**Task notifications.** A chat-origin task posts the running, review, accepted, rejected and failed notices in its
original thread or unthreaded conversation. The channel renderer chooses cards or text. The thread binding flag
controls whether a conversation can carry bound task context. Task push-back rechecks work authority before transition
and revalidates the origin before creating the feedback turn and before delivering its reply. The delegated turn
carries the task ID and original Reader. Cancelling the task stops its own revision turn and blocks unsent reply
chunks, including queued retries. Budget and loop notices use the same return route.

**Run notifications.** `WorkflowRunNotificationSubscriber` listens to `WorkflowLifecycleEvent`s:

| Post | Trigger |
|------|---------|
| started | `pending -> running` only, never a resume or retry |
| awaiting approval | `WorkflowApprovalRequestedEvent`; text cut at 1,000 characters, plus `<server.base_url>/workflows/<runId>` when `base_url` is set; buttons per §6.2 |
| finished | completed or cancelled |
| failed | failed; error cut at 1,000 characters |
| step completed | optional, one line per step |

`workflow.chat_notifications.events` selects which events post (default: the first four).

- A chat-origin run posts into its original authorized thread or as plain messages in its original unthreaded conversation.
- A run started outside chat uses `workflow.chat_notifications` when configured. Threaded destinations open one
  `run-<id>` thread and track it with a `ThreadBinding.run`. Unthreaded destinations receive plain messages.
- An unknown or incomplete origin with no provable route produces no post.

Events are chained per run ID. One run's posts keep event order, including opening a configured thread before later
posts use it. Other runs can post independently. `wireRunNotifications` warns when `workflow.chat_notifications`
names an unregistered channel or a recipient the channel does not own.

### 6.2 Run approvals from chat

An approval post on a threaded channel carries **Approve** (`run_approve`) and **Reject** (`run_reject`) buttons; at a gate that names a `revise` step with rounds left it also carries **Request changes** (`run_request_changes`). A click resolves the run on behalf of a chat sender, so it carries a single-use nonce and passes the admin and work authority checks. The stored origin establishes scope. The current authenticated action supplies the sender, recipient and thread. The nonce and interaction state live in `dartclaw_workflow` ([workflow-architecture.md § 8.2](workflow-architecture.md#82-approval)), the policy in `dartclaw_runtime` (`WorkflowRunControl.handleApproval`), and core holds only the port.

[![Run approval from chat: issue, post, click, resolve, edit](diagrams/channels-run-approval.svg)](diagrams/channels-run-approval.svg)

**Port** (`dartclaw_core`, `channel_run_approval.dart`, a sibling of `ChannelReviewHandler` that names no workflow type). `ChannelRunApprovalHandler` takes a `ChannelRunApprovalRequest`: the action, `runId`, `stepId`, `nonce`, the clicker's `senderId` in the exact form the inbound path uses (Slack user ID, Google Chat `users/<id>`), display name, authenticated channel, recipient and thread, `postMessageId`, and `feedback` for a change request. The sealed result is `Resolved`, `Permitted`, `Refused(reason, message)` or `Failed(message)`. An adapter parses the click, calls the handler and answers only the clicker with the result text. It never edits the post and never checks admin status.

**Issue and bind.** The subscriber asks the workflow service to issue an interaction for the pending approval step, renders the post with the actions and the nonce in `actionData`, sends it, and binds the returned message identity and route to the interaction. The runtime checks the original conversation for a chat-started run and the current configured destination for a run started outside chat. A historical post without a recorded route cannot authorize a resolution. Unthreaded conversations receive plain notices, including when their adapter supports threads. An approval the policy auto-resolved or could not issue also posts without buttons. A click that lands between send and bind matches no post and is refused as invalid; the next click works.
For an execution-surface hold, the subscriber reads the message and candidate from the same persisted run snapshot. Issuance checks that candidate against the current hold before adding buttons.

**Late-bound handler.** `ChannelWiring` hands both interactive adapters a forwarding handler at construction, because channels are built before the workflow service. `bindRunApprovals` points it at the control once `service_wiring.dart` has built it. Until then, and in a headless build, a click is answered "Run approvals are unavailable".

**Answers.** A refusal or failure leaves the post and its buttons unchanged and the nonce live. Slack answers as an ephemeral reply through the interaction's `response_url`. Google Chat addresses the response to the clicker through `privateMessageViewer` (§10.7). Actual visibility requires live qualification. A resolved click answers nothing itself, because the post is edited by the subscriber. Every refusal and resolution writes one `RunApprovalGate` audit entry; the `checkRequestChanges` check writes none. A resolving Slack or Google Chat click records its sender as resolver `admin` when `governance.admin_senders` lists it, else `channel` (empty list: every sender may act, none recorded as admin), on a `review_feedback` row committed with the run's status change; a row that cannot be written leaves the gate unresolved.

**Request changes** is a two-step form. The click is `checkRequestChanges`: the handler answers `Permitted` only for an admin at a live gate that offers it (no audit entry then), and the adapter opens its form only on `Permitted`, so a refused sender never types text that is thrown away. The submission is `requestChanges` with `feedback`.
- Slack opens a modal with `views.open` inside the click's handling (multiline `plain_text_input`, `max_length` 3,000; run, step, nonce, post and route in `private_metadata`). A refused sender or an expired `trigger_id` gets an ephemeral message. The `view_submission` is the one interaction whose handler returns an acknowledgement body, on both transports: `{"response_action":"clear"}` closes the modal, `{"response_action":"errors",...}` shows the refusal on the field. It is sent after the handler within 2.5 s, else empty while the handler finishes (Slack's deadline is 3 s). Socket Mode carries the body in the acknowledge frame's `payload`; that is an assumption confirmed only against a live workspace.
- Google Chat opens a dialog (`OPEN_DIALOG`) with a text input and submit button carrying run, step, nonce, post and route, and answers the submission with `OK` to close or `INVALID_ARGUMENT` plus `userFacingMessage`; that the dialog stays open and shows the message is an assumption.
- WhatsApp and Signal use the `workflow_request_changes` tool.

**Post editing.** On `WorkflowApprovalResolvedEvent`, for every resolution source (button, `workflow_resume` / `workflow_cancel`, run page or API), the subscriber edits the bound post once through `ThreadedNotifications.edit` with a notification that has no actions, so the buttons disappear. The text names the resolver and time ("Approved by <name> at HH:MM UTC"; "in chat" for a tool; "from the web UI or API" for web or an unrecorded resolver; "Changes requested by <resolver> (n/max)"). A run that ends with the approval unresolved (an approval timeout cancels the run) edits it to "No longer pending: run <status> at HH:MM UTC". A refused or failed edit logs one warning per run. A returned gate posts a new message. Work resolution persists even when its edit cannot be delivered.

---

### 6.3 Explicit thread publication

The `/session-summary saved` command lists retained handoff IDs and exchange ranges in the current Reader
scope. Opening one rechecks the originals and cannot offer publication. A fresh Session summary can offer
**Review publication** only when the authenticated destination and thread match the route reconstructed for clicks. Slack
block actions and Google Chat card clicks supply their authenticated sender, recipient, thread and clicked post.
Their action value is only a lookup. `ChannelPublication` binds it to the original route, sender, live Reader,
session lifetime, evidence versions, reviewed completion position and the exact displayed fields.

The controller uses the conversation mutation and completion boundaries and the same contextual graph write as
`kg_add`. `PostgresPublicationGraphStore` compares the entity and predicate timeline under a lock shared with
ordinary writes and invalidations. It persists the fact and a digest of the decision in one transaction. An
authorized repeat resolves the digest before checking freshness for a new write. The fact's public source field
describes the attribution in the preview. Neither the digest nor the fact exposes private originals.

Supporting excerpts and receipts go privately to the same sender in the same thread, with current route access
checked again before delivery. A failed private reply never goes to the space or another binding. Knowledge
Reader and work access are independent, including when a later thread cites the saved fact before starting work.

## 7. Message Queue and Turn Dispatch

### 7.1 MessageQueue

`MessageQueue` (`message_queue.dart`) is the last stage before a turn. Parameters from `channels:` and `governance:`: `debounceWindow` (`channels.debounce_window_ms`, 1 s), `maxQueueDepth` (`channels.max_queue_depth`, 100 per session), `maxQueued` (`governance.rate_limits.per_sender.max_queued`, 0 = unlimited, admins exempt), `queueStrategy` (`governance.queue_strategy`), `maxConcurrentTurns` (`concurrency.max_parallel_turns`) and `defaultRetryPolicy` (`channels.retry_policy`: 3 attempts, 1 s base, 0.2 jitter).

- **Debounce.** A contiguous batch can share one turn when sender, channel, destination, thread and session match. A change to any of them seals the pending batch in arrival order. A zero window starts one turn per message.
- **Order.** Per session, one turn at a time, FIFO. `fair` rotates across senders so one user cannot monopolize a shared session's queue.
- **Concurrency.** A global slot cap with a `Completer` wait queue; a released slot is handed to the next waiter at release. `MessageQueueReconfigurer` (registered by `ChannelWiring.wire`) applies `concurrency.max_parallel_turns` reloads: a raise admits waiters at once, a lowering admits nothing new until in-flight turns drop below it, nothing is cancelled.
- **Backpressure.** Each original pending message counts towards its session and sender limits, including during debounce. A full session queue or per-sender limit sends a "busy" or "queue full" reply (in the originating thread). `BudgetExhaustedError` (an interface in core, implemented in runtime) sends a polite budget notice instead of an error.
- **No turn retry.** A turn is dispatched once. A failed turn is never re-run, because a re-dispatch would persist the inbound message again and start a second agent turn: the sender gets one error reply and the failure is logged severe. Only reply delivery retries: each chunk's `sendMessage` is retried with `baseDelay * attempt * (1 + random * jitterFactor)` up to `maxAttempts` while the session keeps its slot, and an exhausted chunk dead-letters the reply with a severe log and drops its remaining chunks. The queue sees only failures a channel throws. WhatsApp and Signal throw on a failed text send (WhatsApp sends media first and swallows media errors, so a retried chunk resends its media); Google Chat and Slack log and return, so the queue never retries their replies (Slack retries a rate-limited post once itself).
- **Typing.** Before dispatch the queue calls `Channel.startReplyTyping` for the originating message, and clears it in a bounded (3 s) cleanup before delivery, including failures. Failures never block the turn. WhatsApp and Signal implement typing through core's `TypingLeaseTracker` (per-recipient lease counting, serialized updates, one START retry); Signal refreshes every 10 s, WhatsApp does not refresh.
- **Feedback.** `ChannelFeedbackStrategy` is the richer progress interface: Google Chat placeholder edits (§10.8) and Slack agent session status and streamed replies (§13.4). `FeedbackObserverFactory` fills the queue's single `TurnObserver` slot, bridging `TurnRunner.progressEvents` to the strategy of the channel the turn arrived on. When the observer reports it delivered the whole reply, the queue skips its own send. Both ask `ChannelManager.canDeliver` before sending. A revoked recipient, invalid thread or changed route produces a refusal log. Bytes already sent stay visible.

### 7.2 dispatchChannelTurn

The queue's dispatcher (built in `ChannelWiring._buildChannelManager`) resolves the allowlist row for the conversation and calls `dispatchChannelTurn`:

1. Get or create the session by channel key (`SessionType.channel`). A row with `agent: <name>` makes `ChannelAgentBinder` resolve that agent through `ExecutionPolicyResolver`, and the session is created pinned to its provider, security profile, execution mode and workspace.
2. Stage attachments into the session's `attachments/` directory through the same writer and context builder the web composer uses, so text types and eligible images reach the turn the same way (control-protocol owns the provider image forms).
3. Persist the user input with the trusted sender ID and display label. For a coalesced turn, retain each source’s ID, sender, text and staged attachment manifest with the request. Set the title on first message. Build cold history from assistant originals whose typed successful outcome names the request original and turn. The active input is appended by its own ID, with its files and any bound task context. `TurnRunner` frames speaker identity as user input and keeps the channel instructions independent of the speaker.
4. Start the turn: `TurnManager.startTurn` with `source: 'channel'`, `isHumanInput: true`, `PromptScope.primary` for an unbound conversation. A bound conversation uses `reserveTurn` then `executeTurn` under the agent's name with the agent's persona and prompt scope.
5. If the global turn cap refuses the start (`BusyTurnException`, not same-session), wait on `TurnManager.whenAdmissionCapacityAvailable()` and retry the start only. The inbound message is already persisted, so a caller-level retry would duplicate it.
6. Wait for the outcome and return its response text.

Model and effort resolve per turn (`runtime/model_resolver.dart`): allowlist row, then `sessions.channels.<channel>`, then `sessions.*`, then `governance.crowd_coding` (group sessions only), then the harness default. `TurnProvenance.channel(...)` records channel, recipient, thread, session key, sender and the loaded `admittingRow` reference. Graph reads resolve that reference against the startup row index. Tasks, scheduled work, workflows and logical-agent turns use non-conversational scopes and never receive `isHumanInput`.

---

## 8. Outbound Pipeline

```
  Turn completes -> response text
        |  MessageRedactor (optional)
        v
  Channel.formatResponse(text)      Markdown -> native markup, chunking
        |
        v
  Channel.sendMessage(recipient, ChannelResponse)   retried by MessageQueue (§7.1)
```

**Recipient.** `resolveRecipientId` (`recipient_resolver.dart`): `metadata['spaceName']` if present (Google Chat space, Slack conversation), else `groupJid`, else `senderJid`.

**Reply metadata.** A reply to an inbound message carries `sourceMessageId` (the message's `id`) and, when it had one, `threadId`. `MessageQueue` and the reserved-command handler set both, so an adapter knows which message a reply answers and where it belongs. Slack turns `sourceMessageId` into the ephemeral `response_url` answer for slash commands and `threadId` into `thread_ts`; Google Chat uses `sourceMessageId` for placeholder replacement and native quoting, and `threadId` for the native thread in its asynchronous reply.

**Formatting and chunking.** `standard_markdown_converter.dart` converts standard Markdown to a platform's native markup with a per-platform link renderer; `text_chunking.dart` splits at paragraph, line, sentence, then word boundaries and labels multi-part replies `(n/total)`. Channels use `chunkNativeChatMarkup`, which also protects code fences and markup spans. Scheduled announcements pass through `formatResponse` too.

| Channel | Format | Chunk | Notes |
|---------|--------|-------|-------|
| WhatsApp | WhatsApp markup, model and agent attribution prefix | `maxChunkSize` (4000) | text via GOWA REST; media supported |
| Signal | readable text plus signal-cli `textStyle` ranges (UTF-16 offsets, remapped on chunking) | `maxChunkSize` (4000) | JSON-RPC `send`; DM `recipient`, group `groupId` |
| Google Chat | Chat markup, table normalization | 4000 | Cards v2 for structured posts, placeholder or reaction typing, optional native quote-reply |
| Slack | mrkdwn after escaping `&`, `<`, `>` | 4000 | into the source thread, at least 1 s apart per channel |

**Media.** Only WhatsApp delivers outbound media (Google Chat and Slack warn and drop it; Signal ignores it). The `attach_media` tool takes a workspace path, applies `WorkspacePathGuard` (resolves symlinks on candidate and root, refuses traversal) and no recipient: `DeliveryService.deliverMedia` resolves the owner's active DM targets from channel sessions, so a model cannot choose a destination.

**Proactive posts.** Besides replies: task and run notifications (§6), budget-warning and loop-detection notices (`service_wiring_notifications.dart`, sent to the origin channel of the session, into its thread when the key names one), scheduled-job announcements (`DeliveryService`, DM targets only, thread sessions skipped), and operational alerts (observability-operations-architecture).

---

## 9. Multi-User Channels (Crowd Coding)

Several people steering one agent from a shared space adds three needs on top of the single-owner pipeline: limits on individuals, a way for an admin to freeze or stop everything, and a conversation shape the model can attribute. Participants are the senders admitted by the access gate; the pieces below apply to them.

[![Multi-user governance: participants, gate, pause, rate limit, queue, model defaults, task system](diagrams/channels-multi-user-governance.svg)](diagrams/channels-multi-user-governance.svg)

### 9.1 Governance settings

| Key | Role |
|-----|------|
| `governance.admin_senders` | Who may run reserved commands, review tasks from chat and resolve run approvals. An empty list makes every sender an admin, which in a group lets every member approve or reject runs. A Google Chat card review or a Slack or Google Chat run click records its sender as resolver `admin` when listed, else `channel` (empty list: none recorded as admin), as a `review_feedback` row committed with the status change; a row that cannot be written leaves the review or gate unresolved |
| `governance.rate_limits.per_sender` | `messages` per `window` (minutes; 0 messages disables), `max_queued` per sender in a session queue, `max_pause_queued` per sender while paused |
| `governance.queue_strategy` | `fifo` or `fair` |
| `governance.crowd_coding` | `model` and `effort` default for group sessions (the top-level `crowd_coding` key is ignored with a warning) |
| `features.thread_binding` | §5 |
| `governance.budget` | daily token budget; with `action: block` an exhausted budget refuses turns and `MessageQueue` sends the budget notice (security-architecture owns enforcement) |

### 9.2 Ordering

Pause is checked first (non-reserved traffic stops there), then the bridge runs reserved commands and checks the per-sender rate limit (§4.1). Task context is resolved when the queued channel turn dispatches.

### 9.3 Pause and resume

`PauseController` (`governance/pause_controller.dart`) is in-memory and resets on restart. Reserved commands still run during a pause. Before acknowledging another message, `ChannelManager` checks room in `MessageQueue` including debounce and previously held originals. The pause queue also caps all sessions together at 200 and applies `max_pause_queued` per non-admin sender. Either queue can refuse the message before acknowledgement. `/resume` drains the queue and unpauses atomically. The drain returns the original messages with their captured session keys in admission order. Both resume paths hand them to `MessageQueue` for contiguous batching and the configured scheduling policy. Dispatch uses the current task binding when the turn runs.

---

## 10. Google Chat

### 10.1 Ingest

[![Google Chat ingest: webhook and Pub/Sub paths meeting at one deduplicator](diagrams/channels-google-chat-ingest.svg)](diagrams/channels-google-chat-ingest.svg)

**Webhook.** `GoogleChatWebhookHandler` verifies the JWT (`GoogleChatJwtVerifier`; 401 and a failed-auth event on failure), reads a bounded body, normalizes Workspace Add-on payloads to the legacy shape, and handles `MESSAGE`, `ADDED_TO_SPACE` (welcome, auto-subscribe to space events), `REMOVED_FROM_SPACE` (unsubscribe), `CARD_CLICKED` and `APP_COMMAND`. For an ordinary message in a threaded conversation, it validates `message.thread.name` against the space and refuses a missing or invalid required thread with HTTP 400 before dispatch. It applies the inbound gate, deduplicates on the message resource name, fetches admitted attachments and hands the message to `ChannelManager`. The queue starts one typing placeholder or reaction for the dispatched batch. The same native name reaches the session key, admitted turn provenance and asynchronous REST delivery. Delivery uses `thread.name` in the body and `messageReplyOption=REPLY_MESSAGE_OR_FAIL` in the query, so a failed existing-thread send cannot open a new thread. [Google Chat REST reply options](https://developers.google.com/workspace/chat/api/reference/rest/v1/spaces.messages/create#messagereplyoption)

**Pub/Sub.** `PubSubClient` polls a Cloud Pub/Sub subscription (REST pull) that Workspace Events fills with `message.v1.created` and `message.v1.batchCreated` CloudEvents, so the bot sees un-mentioned space traffic. `CloudEventAdapter` converts them into `AdapterResult` variants (`MessageResult`, `Filtered`, `LogOnly`, `Acknowledged`), accepting structured CloudEvents and the Pub/Sub binding format. It uses the webhook’s thread validator and acknowledges a missing or invalid required thread without dispatch. `GoogleChatSpaceEventsWiring.processMessage` gates (mention stage off, refusals acked), deduplicates, resolves the sender's display name through the members API (1 h cache, 500 entries; none rather than a raw ID on failure), fetches the admitted attachments and forwards. It returns `true` to ack and `false` to nack.

### 10.2 Authentication

The inbound verifier follows the standalone app contract in [Webhook authentication](security-architecture.md#webhooks).
An add-on payload normalizer does not grant the add-on service account access.

Service account (`GcpAuthService`) for Chat REST calls and Pub/Sub pull; user OAuth (`UserOAuthAuthService`, credentials in `UserOAuthCredentialStore`) for Workspace Events subscriptions, with no service-account fallback, and optionally for reactions (`reactions_auth: user`).

### 10.3 Workspace Events subscriptions

`WorkspaceEventsManager` (`workspace_events_manager.dart`) subscribes, unsubscribes and reconciles per-space subscriptions, persisted to `<dataDir>/google-chat-subscriptions.json` (atomic writes).
- TTL 4 h when `include_resource` is on, 7 d for name-only subscriptions; renewal fires at 75% of the remaining time and retries at half the remainder on failure; an overdue renewal fires immediately.
- Startup `reconcile()` (awaited by `GoogleChatSpaceEventsWiring.start()` with a 30 s timeout) loads the file, recreates expired or unverifiable subscriptions, schedules renewals, then discovers the bot's spaces and subscribes to the missing ones.
- A 409 `ALREADY_EXISTS` is recovered by fetching the existing subscription.

### 10.4 PubSubClient behavior

Pull every 2 s, 100 messages per pull (`PubSubConfig`). Transient errors (429, 5xx) back off `2^n` seconds capped at 32; permanent errors keep the poll interval until 10 consecutive failures, then wait 32 s per round. Health: `unavailable` before the first successful pull, `degraded` from 5 consecutive errors, else `healthy`. `stop()` signals the loop and waits up to 5 s. `PubSubHealthReporter` publishes status, last pull, error count and active subscription count in `/health` (observability-operations-architecture).

### 10.5 Cards and edits

`ChatCardBuilder` produces Cards v2: `taskNotification` (status and optional Accept / Reject buttons), `runNotification` (lifecycle post; `actions` render as buttons carrying `runId`, `stepId`, `nonce`), `errorNotification`, `alertNotification`, `confirmationCard`, plus the request-changes dialog. `GoogleChatRestClient.editCardMessage` patches `cards_v2,text`; a text-only patch would leave a card's buttons in place, so `ThreadedNotifications.edit` refuses a response without a card. If a card send fails the text fallback is sent.

### 10.6 Slash commands

`SlashCommandParser` reads commands from `MESSAGE+slashCommand` and `APP_COMMAND` shapes; the default command-ID map is `{1: new, 2: reset, 3: status, 4: stop, 5: pause, 6: resume}`. `SlashCommandHandler` (`dartclaw_runtime/lib/src/api/slash_command_handler.dart`, behind `SlashCommandExecutor`) answers with cards: `/new` creates a task (§4.3), `/reset` archives the conversation's session so the next message starts fresh, `/status` summarizes pause state, active tasks, sessions and budget. The command text never reaches `ChannelManager`.

### 10.7 CARD_CLICKED

`task_accept` / `task_reject` go to the admin-gated review handler. Run actions go to the run-approval handler (§6.2) with the clicker's `users/<id>`, display name and the clicked message name. A resolved run click answers with an empty response. Ordinary task and run errors set `privateMessageViewer.name` to the verified event's user and omit the response body content if that identity is unavailable. Dialog errors use `dialogAction`. Only a dialog submission without a message may reuse the post identity echoed by its submit button. The runtime compares the route and post with the pending approval.

### 10.8 Typing and feedback

`typing_indicator` is `message` (default; a placeholder replaced by the reply, tracked per turn), `emoji` (a reaction removed on reply) or `disabled`. With `feedback.enabled`, `GoogleChatFeedbackStrategy` edits the placeholder with progress on a status interval.

---

## 11. WhatsApp

**GOWA sidecar.** `GowaManager` (`dartclaw_whatsapp`) extends core's `SidecarProcessManager` (`sidecar_process_manager.dart`), which owns spawn, startup-health polling (30 s), teardown and crash restart for both sidecars; each manager keeps its own `start` / `stop` / `reset` sequence.
- **Termination.** `killWithEscalation` (`harness/process_lifecycle.dart`) escalates from a terminate request to a hard kill after a grace period (5 s here). Where POSIX signals are unavailable (`PlatformCapabilities.posixSignalsAvailable`) Windows terminates directly. An unconfirmed exit emits a lifecycle warning.
- **Restart.** Backoff `min(30, 2^n)` seconds, at most 5 attempts, decided once in the base; the manager supplies only the scheduling seam.
- **External service.** If GOWA already answers on the configured host and port, the manager attaches instead of spawning.
- **Multi-device.** GOWA v8 needs an `X-Device-Id` header; the manager provisions a device on first start.
- **Pairing.** The paired JID is captured from `LOGIN_SUCCESS` on stderr; QR login and pairing-code requests are exposed for setup.

**WhatsAppChannel.** `handleWebhook` parses the GOWA v8 envelope `{event, device_id, payload}`: only `event == 'message'`, drops `is_from_me`, empty text and missing sender; `from` becomes `senderJid`, a `chat_id` ending `@g.us` becomes `groupJid`; metadata is `pushname` and `repliedToId`. The webhook route is `POST /webhook/whatsapp?secret=...`, where the secret is generated per process and handed to GOWA in its webhook URL. A send error containing "banned", "restricted" or "account at risk" disables the channel for the rest of the process. `connect()` reads the device ID from GOWA status as the own JID for mention gating.

**Formatting and media.** `ResponseFormatter` converts Markdown to WhatsApp markup with attribution; media goes through the `attach_media` tool (§8). Typing uses `POST /send/chat-presence` with `start` / `stop` through `TypingLeaseTracker`.

JIDs: `PHONE@s.whatsapp.net` (individual), `GROUPID@g.us` (group).

---

## 12. Signal

**signal-cli sidecar.** `SignalCliManager` extends `SidecarProcessManager` (same restart policy as GOWA) and runs `signal-cli daemon --http <host>:<port> --receive-mode on-connection`.
- **Inbound** over the daemon's SSE stream (`/api/v1/events`); a single-flight guard prevents concurrent reconnects, and a successful registration reconnects SSE so accounts added after startup begin receiving.
- **Outbound** over JSON-RPC 2.0 (`/api/v1/rpc`).
- **Linking.** `getLinkDeviceUri()` starts a link session, caches the URI and long-polls `finishLink` (5 minute timeout) until the phone confirms. `registrationState()` reports registered, unregistered or unknown.
- `stop()` bumps the lifecycle generation before taking the lock, so a pending restart cannot revive a stopped manager.

**Envelope parsing.** `sourceNumber` (E.164) is preferred over `sourceUuid`; `SignalSenderMap` (`<dataDir>/channels/signal/signal-sender-map.json`) caches UUID-to-phone associations so sealed-sender (UUID-only) messages resolve to a stable sender and a stable session key. Text comes from `dataMessage.message`, the group from `dataMessage.groupInfo.groupId`; messages without text are dropped.

**Sealed-sender access.** Signal's call site adds identity handling the shared gate does not do. Before gating, a DM from a sender with no allowlist row switches to `sourceUuid` when that identity has a row or is allowlisted. After a DM refusal it tries `sourceUuid` against the allowlist and, on a match, adds the phone number to the allowlist. Other channels get no alternate-identity resolution.

**Formatting.** Markdown is parsed into text plus `BOLD`, `ITALIC`, `STRIKETHROUGH`, `MONOSPACE` style ranges in UTF-16 units, remapped on chunking (Signal byte-offset formatting is a deterministic keep, ADR-054). Typing is `sendTyping` through `TypingLeaseTracker`, refreshed every 10 s before Signal's 15 s expiry, with a best-effort STOP before delivery or disconnect.

---

## 13. Slack

### 13.1 Transports and envelope dispatch

Both transports produce the same `SlackEnvelope` (kind: event, slash command, block action, view submission, unknown; plus the decoded payload) and enter one `SlackEnvelopeDispatch` (`slack_envelope.dart`). Features register a handler per kind; an unhandled kind is logged at debug and dropped, and a failing handler is logged and swallowed. `SlackChannel` registers the event and slash-command handlers; `SlackRunApprovals` (`slack_run_approval.dart`) registers the block-action handler and the answering `view_submission` handler (§6.2). A run action whose value lacks run, step or nonce is answered "This approval button is not valid."; an unknown action ID is ignored.

**Socket Mode.** `SocketModeClient` opens `apps.connections.open` with the app-level token, connects to the single-use WebSocket URL (never logged) and reconnects with backoff (1 s doubling to 60 s, a warning from the third consecutive failure, immediately on a `refresh_requested` disconnect). Slack does not replay an envelope after a disconnect, so every envelope is acknowledged by ID before processing and then processed one at a time in arrival order. The exception is an answering kind (`view_submission`), whose acknowledgement carries the handler's body within 2.5 s.

**Events API.** `SlackEventsHandler` takes raw bytes and headers and returns a status and body, so it knows no HTTP framework. It verifies the `v0=` HMAC-SHA256 signature over `v0:<timestamp>:<body>` with a 300 s replay window (security-architecture), answers `url_verification` with the challenge as `text/plain`, deduplicates `event_callback`s by `event_id` in a 1,000-entry ledger (reserved before dispatch and never released, so Slack's retry is acknowledged, not reprocessed), turns a form body into a slash-command or interactive envelope, and hands the envelope to the dispatch unawaited. Every accepted request is answered with an empty `200`, so Slack's 3 s deadline never waits on a turn. Exceptions: a verified delivery before the bot token is verified is `503` so Slack retries it; a body that is not JSON is `400`; an unknown top-level `type` and `app_rate_limited` are `200` and reach no handler; a failed signature is `401` with a reason code.

### 13.2 Inbound events

`SlackChannel` normalizes `message` events: sender is the user ID, group is the channel ID (null for a DM), `metadata['spaceName']` is the conversation ID, `metadata['threadId']` is `thread_ts` or, for a top-level message, its own `ts`. Mentions come from `user` elements of the event's blocks, or `<@U...>` tokens when there are no blocks; the bot's own token is stripped from the turn text and `&amp;`, `&lt;`, `&gt;` are decoded. The sender name comes from `users.info` (cached for the process lifetime, falling back to the user ID), fetched only for a sender the gate admits or asks to pair.

Dropped without a turn: any message with `bot_id`, any subtype other than a plain message, `file_share` or `thread_broadcast`, and unknown event types. An `app_mention` event is ignored because the same message arrives as a `message` event, which alone carries `files`, so exactly one turn runs per message.

A thread reply needs no mention when the bot took part in the thread. Participation is a bounded in-memory record (2,000 threads); a miss, such as after a restart, asks `conversations.replies` once per thread and remembers the answer.

### 13.3 Slash commands

`/stop`, `/pause`, `/resume` are Slack slash commands. The envelope is acknowledged with no body, becomes a `ChannelMessage` whose text is `/command args` (no thread), and passes access gating but not mention gating. The adapter keeps the command's `response_url` by message ID (200 entries), so the reserved-command handler's reply, which carries that ID as `sourceMessageId`, is delivered as an ephemeral `response_url` answer. `stop!` typed in a thread or DM is an ordinary message and replies in that thread.

### 13.4 Outbound, streaming and status

`SlackWebApiClient` posts with `thread_ts`, keeps posts to one channel at least 1 s apart, retries an HTTP 429 once after `Retry-After` (bounded at 60 s), and puts only the method and Slack's error code into an error, never a token, header, response URL or ticket URL. The channel logs and drops a chunk Slack refuses; the queue's delivery retry therefore never runs for Slack. `SlackThreadedNotifications` implements the §5.1 capability with Block Kit sections (an `actions` block of buttons when the notification has actions, each button's `value` carrying the compact-JSON action data), and `edit` calls `chat.update` with replacement blocks, clearing old ones when the edit names none.

**Streaming and status** ride the turn-feedback seam. `SlackChannel.feedbackStrategyFor` builds a `SlackFeedbackStrategy` per turn from the inbound message. The observer starts right after the queue invokes the dispatcher, before the session or runner exist, so it never creates the session (creation pins a bound agent's provider, profile and workspace and belongs to the dispatch). It resolves the session with `sessions.getByKey` when the first progress event needs it, attaches to the runner the coordinator reports as `acquired`, and keeps an event only while `runner.isActive(sessionId)`, since runner events carry no session identity.
- `agents.sessions.setStatus` sets the thread's agent session `processing` at the start and `active` on completion, failure and cancellation, because Slack's Agent experience (`features.agent_view`) no longer ends `processing` when the reply posts. It is not refreshed (Slack moves a session to `active` after an hour of `processing`), and a failing call never delays or fails the turn.
- With `channels.slack.streaming` on (default) and a thread, text deltas open one stream (`chat.startStream`; channels also send `recipient_team_id` and `recipient_user_id`), are appended with `chat.appendStream` in calls of at most 12,000 characters and at least 1 s apart, and end with `chat.stopStream`. Text is released only through the last whitespace of the *redacted* accumulation, so a secret split across two deltas never leaves in part.
- The stream carries every delta, including text written before a tool call, whereas the turn's reply is the final assistant message only, so completion edits the stream message with `chat.update` into the redacted, mrkdwn-formatted reply unless it already equals it. `onTurnCompleted` returns `true` only when exactly one message holds the whole reply, which makes the queue skip its own send.
- Failure always ends in one complete reply. A stream that cannot start (`missing_scope`, `invalid_thread_ts`), a turn with no text deltas, `streaming: false`, or a slash command (no thread) returns `false` and the queue posts normally. A stream that fails midway is edited into the whole reply, and only if that edit fails does the queue post it. A reply over 4,000 characters (one `chat.update`) writes its first chunk over the stream message and posts the rest. A failed turn stops the stream, sets the session `active` and leaves the partial message. There is no circuit breaker; `dartclaw doctor` names a missing scope.

### 13.5 Inbound files

After the gate (a refused message fetches nothing), `takeSlackFiles` downloads the message's files off the envelope path, so the acknowledgement and later envelopes never wait on a download; the message is admitted with `ChannelMessage.attachments` when they finish. Bounds are 20 MB per file and 5 per message (constants). `SlackWebApiClient.downloadFile` sends the bot token only to `https` hosts under `slack.com` on every redirect hop (3 at most), abandons a read past the bound, and treats an HTML page answered with status 200 (what Slack serves when the token lacks `files:read`) as a failure naming the scope. A Slack Connect stub and a file with no private URL are refused by name. One thread reply names every refusal and failure of a message; the rest of the files and the text are still processed. Staging and image input follow §7.2.

### 13.6 Wiring, health and access

`channels.slack.mode` is `socket` (default; needs `app_token_credential`) or `events` (needs `signing_secret_credential`, serves `webhook_path`, default `/integrations/slack`, opens no socket). Tokens are never inline: `*_credential` keys name `credentials` entries, and `loadDartclawConfig` refuses an enabled section that cannot run (`refuseUnusableSlackConfig`, `lib/src/config/slack_config_refusal.dart`), naming the key and never echoing a value. `ChannelWiring` builds `SlackEventsHandler` only in events mode; the runtime mounts one Shelf route at `webhook_path` that reads bounded bytes (413 on overflow), calls the handler and, on a rejection, fires the failed-auth event and writes the audit entry. The path joins the gateway-auth public paths only in events mode. `connect()` verifies the bot token with `auth.test` and throws on refusal, then starts Socket Mode in the background so an outage never blocks other channels. Slack sessions are per thread, so `GroupSessionInitializer` pre-creates none. `dm_access` defaults to `allowlist`; `pairing` posts a code confirmed through the `dm-pairing` API only (the settings page has no Slack surface).

`SlackHealthReporter` feeds `/health` under `slack`: `mode`, and either `connection`, `last_connected_at`, `consecutive_failures` (socket) or `last_verified_at` and the latest failure's reason and time (events). It carries no secret, ID or message content, because `/health` is unauthenticated. `dartclaw doctor` reads it for `slack.transport` and runs `slack.credentials`, `slack.auth` (`auth.test`) and `slack.scopes` (granted scopes against `slackExpectedBotScopes`, the one list the shipped manifests also declare) without a server.

---

## 14. Session Scoping

Which session receives a message is decided by `ChannelManager.deriveSessionKey` from `sessions.dm_scope`, `sessions.group_scope` and the per-channel `sessions.channels.<channel>` overrides, with the allowlist row's `agent` as the key's agent component and the Slack `threadId` as a `:thread:` suffix. The scope modes, key format and `SessionKey.channelRoute` are owned by [session-state-architecture.md](session-state-architecture.md); agent-bound dispatch is §7.2.

---

## 15. Configuration

Per-key reference is in [configuration-architecture.md](configuration-architecture.md); the keys this subsystem reads:

| Section | Keys |
|---------|------|
| `channels:` | `debounce_window_ms`, `max_queue_depth`, `retry_policy` (`max_attempts`, `base_delay_ms`, `jitter_factor`); per-channel subsections `whatsapp`, `signal`, `google_chat`, `slack` (typed in `dartclaw_kernel/lib/src/channel_config.dart`, resolved by `resolveChannelConfig`) |
| per channel | `dm_access` (`pairing` / `allowlist` / `open` / `disabled`) with `dm_allowlist`, `group_access` (`allowlist` / `open` / `disabled`) with `group_allowlist`, `require_mention`, `mention_patterns`, `max_chunk_size` |
| allowlist rows | a plain ID or a map with `id` plus optional `name`, `project`, `model`, `effort`, `agent`, `domains` (`GroupEntry.parseList`). `ConfigWriter.readChannelAllowlist` and `ChannelAccessService` edit rows by ID so an API or pairing write never flattens a structured row. `loadDartclawConfig` refuses a row naming an undeclared agent and requires both a bound agent and token authentication when domains are present. Within one list, a duplicate ID is refused if either row declares domains |
| `sessions:` | `dm_scope`, `group_scope`, `channels.<channel>` (`dm_scope`, `group_scope`, `model`, `effort`) |
| `governance:` | §9.1 |
| `features.thread_binding` | `enabled`, `idle_timeout_minutes` |
| `workflow.chat_notifications` | `channel`, `recipient`, `events` |
| `concurrency.max_parallel_turns` | queue and turn cap, hot-reloadable |

---

## 16. Package Dependencies and Server Integration

Tier order and its enforcement are in [system-architecture.md](system-architecture.md#package-architecture). For channels, `dartclaw_kernel` holds the channel config and session-key types, `dartclaw_core` the channel contract and shared pipeline (`ChannelManager`, `MessageQueue`, `ChannelInboundGate`, thread binding, `ChannelTaskBridge`), `dartclaw_whatsapp`, `dartclaw_signal`, `dartclaw_google_chat` and `dartclaw_slack` one platform each, and `dartclaw_runtime` the wiring (`ChannelWiring`, `webhookRoutes`, `PauseController`, `ReservedCommandHandler`, notification subscribers).

Platform packages depend on core and never on each other; `dartclaw_runtime` depends on all of them (enforced by `dev/tools/arch_check.dart`). Circular dependencies are avoided by callbacks and interfaces: the bridge takes reserved-command and enqueue callbacks, pause state reaches `ChannelManager` as functions, and `BudgetExhaustedError` is a core interface implemented in runtime.

**Webhook routes** (`dartclaw_runtime/lib/src/api/webhook_routes.dart`, all outside gateway auth because external services call them; each carries its own verification):

| Route | Verification |
|-------|--------------|
| `POST /webhook/whatsapp` | per-process `secret` query parameter, constant-time compare, bounded body |
| `POST {channels.google_chat.webhook_path}` | Google JWT |
| `POST {channels.slack.webhook_path}` | Slack signature; mounted only in `mode: events` |

---

## Cross-References

- [System Architecture](system-architecture.md): package DAG, composition root, service wiring
- [Session State Architecture](session-state-architecture.md): session keys, scoping, locking
- [Security Architecture](security-architecture.md): guards on channel traffic, webhook verification, audit, emergency controls
- [Data Model](data-model.md): `thread-bindings.json` and the other channel state files
- [Control Protocol](control-protocol.md): how a dispatched turn reaches the harness
- [Task Execution Architecture](task-execution-architecture.md): task lifecycle, review, `TaskStatusChangedEvent`
- [Workflow Architecture](workflow-architecture.md): approval steps and run events that feed §6 of this document
- [Observability and Operations Architecture](observability-operations-architecture.md): `/health` objects, alerts
- [Architecture Governance](architecture-governance.md): fitness functions for channel package boundaries
