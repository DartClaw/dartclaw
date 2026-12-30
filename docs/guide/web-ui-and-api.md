# Web UI & API Reference

## Web Interface

DartClaw's web UI is a terminal-aesthetic chat interface built with HTMX, the HTMX SSE extension, Trellis-rendered HTML fragments, and vendored Stimulus controllers. No JavaScript build step is required. Browser behavior lives under `packages/dartclaw_runtime/lib/src/static/controllers/` and is registered explicitly from `controllers/index.js`.

### Layout

The interface has three main areas:

```
┌──────────────┬──────────────────────────────┐
│ ❯ DartClaw   │ Title · context · provider   │
│ Search  ⌘K ✎ │        state  🔍 🔔 ⋯        │
│ Work         ├──────────────────────────────┤
│  Runs        │                              │
│  Workflows   │                              │
│  Waiting   3 │                              │
│ Agent       ⚙│                              │
│ n chats wait │                              │
│ ┌──────────┐ │  Chat Area                   │
│ │ Chats    ⏱│ │  (messages + streaming)      │
│ │ Title    ●│ │                              │
│ └──────────┘ ├──────────────────────────────┤
│ Settled (n)  │  Rich composer + context tray │
│ System     ▲ │                              │
└──────────────┴──────────────────────────────┘
```

The rail is 280px by default and resizes between 240 and 420 by dragging its
right edge, by arrow keys once the edge has focus (Shift for a larger step), and
back to 280 with Home or a double-click. The width persists per device. The
panel icon beside the wordmark collapses the rail; the hamburger in the topbar
brings it back.

### Features

**Work**
- **Work group**: Below the search row, always expanded and never scrolled away, the rail's **Work** group holds **Runs**, **Workflows**, **Waiting on you** and, where the improvement workflow's proposals are stored, **Improvements**. An entry shows only where its feature is available: Runs and Waiting on you while tasks are shown or the workflow service exists, Workflows while the workflow service exists, and Improvements beside the workflow service on PostgreSQL storage. `/tasks` now opens the runs list; the **Workflows** page (`/workflows`) keeps the definitions and their launch forms, and the **New Task** dialog creates tasks only. Task and workflow run detail pages mark Runs and offer **Back to Runs**.
- **Runs** (`/runs`): Tasks, workflow runs and scheduled prompt-job runs share one list. Each row shows its kind, title, status, origin badge (Slack, Google Chat, WhatsApp, Signal, Web, Schedule, MCP, CLI, API, GitHub, or Unknown for a record stored before origins), who started it, its start time and its duration, and opens its existing detail page: the task page, the run page or, for a scheduled run, Scheduling. Rows waiting on you sort first, the rest newest first, 25 to a page. The chips filter to **Running**, **Waiting on you**, **Failed** or **Completed**: queued tasks and pending runs list under **Running**, interrupted tasks and paused runs under **Waiting on you**, and a waiting row's status names how it waits (Review, Awaiting approval, Interrupted, Paused). Work in any other status (draft, rejected, cancelled) lists only under **All**. **Show background runs**, off by default, adds workflow child tasks and scheduled runs; a row waiting on you shows either way. A task's duration runs from its first move to running until it finished, reading "so far" until then. The list refreshes itself when a task or workflow run changes status, and offers **New task** where tasks are shown and **Run workflow** where workflows are.
- **Metrics tab** (`/runs/metrics`): The Runs page carries a **List | Metrics** tab bar wherever the metrics are available (PostgreSQL storage, where review feedback is kept); both tabs keep the same **New task** and **Run workflow** actions, and the rail marks Runs on both
- **Metrics filters**: Range chips (**Last 7 days**, **Last 30 days**, the default, **Last 90 days** and **Custom**), a project select and a kind select (tasks, workflow runs, scheduled runs). A custom range takes whole server-local days, both inclusive, and applies with **Apply**; an unparsable date, or a From after To, is refused with a warning naming the field. Each change updates the URL, so a filtered view can be bookmarked
- **Metrics cards**: Human interventions, Start → accepted and Tokens each show the range's total, the per-run figure, the metric's definition and how many runs it left out and why; the Tokens card adds the in / out / cache split and the estimated USD
- **Metrics table**: One row per top-level task, workflow run and scheduled run, newest first, 25 to a page, with a totals row over the whole range. A workflow run's child tasks are summed into its row. A missing input reads n/a with its reason (for example `n/a (in review)` or `n/a (no turns)`), and a row or total whose provider reported no cost reads "not reported", never `$0.00`
- **Same figures in a terminal**: `dartclaw metrics` ([CLI reference](cli-reference.md#metrics)) and `GET /api/metrics/runs` return the same rows and totals; [Run outcome metrics](tasks.md#run-outcome-metrics) defines each metric
- **Waiting on you**: Opens the runs list filtered to waiting and counts the tasks in review or interrupted (workflow child tasks included) plus the workflow runs awaiting approval or paused. The count is hidden at 0 and stays current while the page is open. It is not the conversations' **N chats waiting on you** row, which counts chats blocked on you.
- **Improvements**: `/improvements` (PostgreSQL storage only, where proposals are kept) is the inbox for the proposals the [improvement workflow](workflows.md#improvement-proposals) raises, under **Needs review** and **Resolved** tabs, each newest first. A card shows the proposal's problem, fix, target (a project file or an AndThen skill), project, the run that raised it, and an evidence chip that opens the cited runs, each linked to its detail page or read as "deleted run". Opening either tab reads each open pull request proposal's state from GitHub with its project's `github-token` (one 5-second read per load, run concurrently): merged moves it to Resolved as approved, closed without merge as rejected, and a missing PR reads "PR not found" with a Dismiss button. When GitHub cannot be reached the page still renders, with a banner and the last refresh time, which stay after an action until the next load. A PR proposal has no approve control, because the merge or close on GitHub is the decision. An issue draft is resolved with **Mark as filed** (optionally with the issue's `https://` URL) and a patch draft with **Mark as applied**, either of which approves it; **Dismiss** rejects either after a confirmation in the row. A proposal whose run is still publishing it reads "Publishing…" and offers no action. One whose publishing ended without a pull request or draft reads "Not published", with the error its run reported, and can only be dismissed. The strip at the top reads the approval rate, approved ÷ resolved with both counts, and a dash while nothing is resolved.

**Session Management**
- **Create**: Click global **New chat** beside the rail's search row (in the topbar at narrow widths), or use `/new`, to open a general chat in the owner workspace. An untouched general draft is reused only for general creation. **New chat** under a named project creates or reuses a draft for that exact ready project. An untouched draft in another context is never reused. Blank destinations are labelled **Untitled draft**.
- **Switch**: Agent stays pinned. General conversations appear under **Chats**; conversations explicitly associated with registered projects appear under **Projects**. Click a row to load its messages. Its title, time, state and any attention or failure reason remain visible; project association appears only for project chats. Hovering or focusing the row swaps the time for **Settle** and **Archive**.
- **Triage**: The inbox keeps creation order stable while showing unread, running, waiting, done, failed and local-draft state. Settle completed and fully read conversations to move them into the paged Settled tail; Restore returns them to their original place. New work restores a settled conversation automatically.
- **Filter, scope and group**: **View options** offers *Show* (All · Unread · Waiting on you · Running · Failed · Drafts on this device) and grouping where relevant. Project scopes and filters appear only when an explicit project is registered. These are per-device view state: they never change stored order or the conversation's next context.
- **Bulk settle**: **Select conversations** in the same menu reveals a checkbox on every row and a bulk bar with the selection count, a clear action and **Settle**. Each member settles against the revision the row was rendered with, so the result reports per-conversation acceptance. Escape leaves select mode.
- **Waiting count**: A **N chats waiting on you** row ("1 chat waiting on you" at one) appears above the list only while a conversation is blocked on you, and jumps to the next such conversation.
- **Settle and archive**: Settling is reversible inbox organization; the conversation stays writable and searchable. Archiving is a read-only historical lifecycle used by reset and maintenance, remains searchable under the archived filter, and appears in the separate Archived subsection.
- **Attention**: The topbar bell pages durable completion, failure and input-request events, grouped into **Blocked on you** and **Finished**. A row links back to the exact transcript record; hovering or focusing it reveals approve, reject and dismiss, and the approval actions appear only while the underlying request remains pending. Opening the panel marks the newest unread item per conversation as read.
- **Rename**: For non-workspace conversations, edit the title in the topbar, then press Enter or move focus away to save. The main workspace conversation keeps the fixed **Agent** identity and general context. Beside the title, a context crumb names a project only for a project chat, followed by provider and model; a badge reports its state.
- **Delete**: Click the × button on an archived conversation. Active conversations carry settle and archive instead.
- **Auto-title**: A new non-workspace conversation gets an immediate title from the first message. After the first assistant response, one schema-bound title request may replace that fallback. A manual or newer title always wins, and the workspace **Agent** is never auto-titled.
- **Temporary conversations**: Start one from the topbar's overflow menu or the command palette. Creation requires the retention disclosure and is available only when the effective
  provider is a built-in Codex adapter whose exact workspace-container policy passes the launch inventory and whose
  Docker workspace profile is available. Release support also requires the shipped candidate to pass the documented
  real-provider EOF/SIGKILL qualification matrix. The opaque link works only in the current server process. Drafts survive
  in-page navigation but disappear on reload or close. A temporary conversation carries a one-line banner above the
  transcript with its own **Export** and **End** actions. **End temporary chat** waits for active work and its container
  to stop before revoking the link. Provider processing and deliberate workspace or external tool effects can persist.
- **Export**: Reachable from the topbar's overflow menu, the command palette, or a temporary conversation's banner. An authenticated owner can confirm a Markdown download for an ordinary or temporary conversation. It
  contains visible redacted messages, UTC timestamps, branch lineage, and an attachment availability manifest. It never
  embeds attachment bytes. The downloaded file is a deliberate durable copy.
- **Archived sessions**: Expand **Archived (N)** at the bottom of the sidebar to read earlier conversations.
  Daily rollover archives eligible keyed sessions and starts replacements under their existing keys. The default local
  04:00 rollover keeps shared team threads. Set `sessions.reset_hour: 4` explicitly to include them, or set it to
  `-1` to disable daily rollover. Configured idle timeouts and explicit resets remain available.
  Web and timed resets of shared or per-contact DMs require a single recorded route with a matching current
  binding. Mixed routes and older sessions without route evidence stay active.
- **Reset conversation**: Confirm **Reset** from the command palette to start fresh. Resetting a keyed conversation
  preserves the previous transcript in an archive and keeps the configured execution on the replacement. Clearing
  an unkeyed web chat keeps its URL and settings and removes its messages, queued work, tool history and attachments.
  Wait for an active turn to finish before resetting. Clearing or archiving the source leaves saved memory intact
  and removes the [review reversal](context-engine.md#review-and-reverse-private-memory). You can still edit or
  remove saved entries in **Memory → Overview**.
- **System pages**: Use the bottom-left **System** disclosure to open administration and runtime pages, including **Add project**. When one is active, its name remains visible in the collapsed trigger.
- **Workflow tools**: Ask the agent to list or start a workflow, or to check, approve, send back for changes or cancel one; it calls `workflow_list`, `workflow_run`, `workflow_status`, `workflow_resume`, `workflow_request_changes` or `workflow_cancel`
- **Session cost**: Available only when every recorded turn has provider-reported cost. Missing, partial, and older records without this evidence show cost as unavailable; an explicitly reported zero remains zero. Token counts remain available independently.

**Chat**
- **Session summary**: In an active durable web conversation, open **Session summary** above the transcript. It
  works on demand with Dreaming off. The handoff shows the reviewed range, earlier context and any omissions.
  When a bounded read cannot count all earlier or later exchanges outside the review, that count shows
  **Unknown** (`null` in the summary's `skipped_before` or `skipped_after` field).
  Open an original to see its author and text. **Back to summary** returns focus to that citation. An eligible
  private memory change set opens separately with the current and proposed values. Inspecting it leaves memory
  unchanged. Empty findings and a failed review have different messages, and a failed review can be retried.
  The selected provider must support a schema and deny work tools. Reset, archive or deletion retire the handoff.
- **Search and commands**: **Find in conversation** — from the topbar's overflow menu or the command palette — opens a
  slim bar above the transcript with a match count and previous/next controls. It searches indexed matches in the whole
  conversation, including history outside the loaded 200-message window, and the count reports only matches the bar can
  step to; a page it could not reach is marked with a trailing `+`. Press **Cmd-K** or **Ctrl-K** for global
  conversation search and the shared command catalog. Global search can narrow by lifecycle and, when projects are registered, project; it opens the
  exact matching message. The composer's `>_` button, or typing `/`, filters the same nine built-ins (`/new`, `/reset`, `/stop`, `/status`, `/fork`, `/settle`,
  `/model`, `/effort`, `/help`) plus authorized provider-native skills. An unknown slash-prefixed message is labelled
  **Send to provider** and follows the ordinary message path without byte changes or a capability claim. A built-in
  keeps its canonical action when a native skill has the same name; the skill remains available with a skill label.
- **Rich composer**: The composer floats over the transcript, aligned to the message column. Type, then press
  **Enter** or the square arrow send button; **Shift+Enter** starts a new line. On a touch screen Return starts a new
  line and the send button sends. Its toolbar carries attach, commands, and
  a context chip naming the next context (General chat or an explicit project) — with the context window percentage when the provider
  reports a live measurement — and, on the right, the draft-save status, a pill stating the provider, model and effort
  for the next turn, and the send control. Drafts and selected file bytes are saved in this browser and restored after
  reload. A persistent warning with retry, copy, and download actions replaces the saved status if browser storage
  fails.
- **Active turns**: Drafting remains available while a turn runs. The send control becomes **Stop** and cancels only the
  displayed turn; **Queue** beside it accepts the draft in order, and **Steer** in its menu stops the displayed turn and
  sends the follow-up after cancellation is confirmed. Queued and held turns render as one-line rows above the composer
  with edit and remove controls. Failed, cancelled, stopped, and restart-recovered work holds queued items until
  **Release** on the oldest held row sends the next queued message. If turn status updates fail, chat shows one
  warning until polling recovers.
- **Streaming**: Responses appear in real-time as the agent generates them
- **Interrupted turns**: Failed or recovered turns render inline retry guidance through the `turn_error` stream path and persisted turn-failed messages.
- **Retained history**: The page loads at most 200 visible messages at a time. Earlier pages and `?message=<id>` deep links
  keep a stable message anchor while tool arguments, partial or terminal results, elapsed time, and linked branches remain
  attached to their owning attempt. On a fresh provider context, DartClaw sends the active request and its files once
  after the earlier exchanges with a recorded successful outcome. Failed, blocked, cancelled, and uncertain work
  stays available for inspection. Older originals without a reliable exchange link remain visible in history.
  Changing providers affects later requests. Returning to a provider rebuilds from eligible exchanges, including
  work completed on the intervening provider. Clearing the conversation begins an empty lifetime.
- **Recovery**: Retry starts one linked attempt in the same conversation with the original input and files.
  Edit-and-continue starts a new conversation with the successful exchanges before the selected request, then
  sends the revision. Fork starts a new conversation through the selected completed exchange. If an older
  original has no proven exchange boundary, edit its request to start from that text or start a new conversation.
  External tool effects from the original can still persist.
- **Runtime approval**: An approval card is actionable only while the exact provider request and owning web turn are live.
  Expired, restarted, unsupported, mismatched, and hard-guarded requests remain visible as unavailable or blocked. While
  one is pending, a strip above the composer names the request and offers **Review**, which moves focus to the card; the
  verdict is only ever given on the card that states the action.
- **Tool calls**: A turn's tool calls collapse into one disclosure naming their count, tools and elapsed time. It stays
  open while any call is running, failed or blocked, and closes once every call in the run has succeeded. Opening it
  shows each call's retained arguments and result.
- **Attachments**: Drag, paste, or select files. Uploaded files appear as removable chips before send and are submitted as structured message metadata. Text files are inlined into the turn (up to 20,000 characters). PNG, JPEG, GIF and WebP images up to 5 MiB also reach the model as image input on the Claude Code and Codex harnesses, so it can describe them; other files, larger images, earlier messages' images, and any image on an ACP harness stay named in the turn context.
- **Context references**: Type `@` to resolve sessions, files, tools, and memory into explicit removable chips. A project reference is suggested only when the chat is in that explicit project.
- **Effective context**: The context chip and the model pill open one popover each, anchored under the control that
  opens them. An eligible idle owner web chat can move between General chat and a ready named project. The move retains
  history and applies only to future turns. A stale revision, pending work, ineligible conversation or invalid destination
  leaves its current context and browser draft intact; invalid draft references must be corrected explicitly before a
  move. Session info shows the actual execution directory, including for a general chat, without calling it a project or
  offering a general-chat path override. It also lists the workspace
  owner, the current turn, and the measurement, behavior and memory records. **Model** stages the provider, model and
  effort. The model picker lists the models the provider reports for your account, each under the provider's own name,
  after **Default · <name>** (what Default resolves to), plus any model already staged from YAML or the JSON API under
  its id. Effort offers exactly the efforts the selected model supports and is locked for a model that supports none.
  The pill and the topbar crumb name the model by the same label. DartClaw reads the list at startup by starting each
  provider's CLI on the host with your configured model and credentials, runs no model turn, and keeps the list until
  the server restarts. Until then, or when that fails, the pickers offer Default plus any staged value; a failed
  provider is tried again at most every 5 minutes when the page renders. There is no Apply button: a pick applies as
  soon as it is made. Provider, model and effort changes take effect for the next
  turn and never interrupts a running one, and a change made while another is still being applied is sent right after
  it. A provider change warns about provider-native continuity while the next turn's provider differs from the one the
  conversation last ran on. Context changes carry the displayed conversation revision. Fields an adapter does not
  transport are disabled. A rejected change shows the reason in the popover and the pickers return to the applied
  context. Project association moves require the conversation to be idle; provider/model choices retain their existing next-turn behavior.
- **Markdown**: Agent responses are rendered with full markdown support (headings, lists, code blocks, links)
- **Syntax highlighting**: Code blocks are highlighted via highlight.js
- **Tool indicators**: When the agent uses tools, you see status lines:
  - `> Reading src/main.dart ...` (in progress)
  - `> Reading src/main.dart ✓` (completed)
  - `> Bash: npm test ✗` (failed)

**Theme**
- On a conversation, **Toggle theme** is the last entry in the topbar's `⋯` overflow menu; on system pages it stays a topbar button
- Preference is saved in localStorage and persists across sessions

**Responsive**
- On mobile/narrow screens, the rail collapses behind a hamburger menu; New chat surfaces as its own topbar icon so creation stays reachable without opening the drawer
- Below 768px the topbar's state badge becomes a dot and the context crumb and `⌘K` hint drop, leaving the title its width
- The rail's per-row settle and archive are hover-only, so select mode and its bulk bar are the touch path for both
- Single-column layout below 768px

**Workflow Operations**
- **Workflow launch form**: The `/workflows` page now includes an inline launch form on each workflow definition card
- **Validation**: Required workflow variables are validated inline before a run starts
- **Redirect**: Successful launches navigate directly to `/workflows/<runId>`
- **Other trigger surfaces**: Agent tools and the GitHub PR webhook share the same launch service – see [Workflow Triggers](workflows.md#workflow-triggers) for the full surface

**Settings** (`/settings`)
- **Every registered config field**: the form is generated from DartClaw's config field registry, so every key the loader honours — except channel settings (their own detail pages) and guard rules (the guard editor below) — has a control, with the key's own description as help text
- **Server-rendered values**: the page arrives with the current values already in it; there is no loading state and no separate config fetch
- **Reload tier per field**: each control is badged `live`, `reload` or `restart`, and the section note says when that section's changes take effect
- **Read-only where it must be**: credential material, placement keys and host-reach bounds render as facts, and no credential value is ever sent to the browser
- **Save is per section**: an invalid value is refused with the message on the offending control and *nothing* in that submission is written; a restart-tier change writes YAML and arms the restart banner
- **YAML stays authoritative**: list-of-object sections (`providers`, `projects`, `mcp_servers`, `agent.agents`, `alerts.routes`, `github.triggers`) are shown read-only with the keys one entry accepts — edit those in `dartclaw.yaml`

**Guard Editor** (Settings page)
- **Manage guard extensions**: Admins list, add, edit, delete, and test command/file/network guard extensions without hand-editing YAML
- **In-UI tester**: Evaluate a sample command, path, or URL through the real runtime guard semantics
- **Fail-closed + activation status**: Invalid changes are rejected before save; responses separate immediately-active from pending-restart changes
- **Admin-gated**: Editing and testing require admin access, enforced server-side – see [Security § Guard Editor](security.md#guard-editor-web-ui)

**Provider credentials** (Settings page)
- **Per-provider cards**: Each provider card shows which credential is presented, its renewal countdown, health state, when it was last checked, and the command that fixes a degraded state
- **Always available**: The same values are served as JSON by `GET /api/providers`, so credential health is visible without any alert channel configured – see [Provider credential health](#provider-credential-health)

**Knowledge Hub**
- **Browse** the wiki, temporal KG, memory and inbox in the read-only `/knowledge` view. Evidence appears only in search results.
- **Labels** appear on wiki and KG results, evidence search results, wiki pages and timeline fact cards. A record with no valid labels shows **Unlabelled**.
- **Filter**: Use `q` and `layer` query parameters, for example `/knowledge?q=release&layer=kg`
- **Attribution** keeps wiki pages, KG facts, memory entries and inbox sources traceable. Evidence includes its third-party mark, original URL and author.
- **Read-only**: Ingestion and invalidation remain MCP/tool or job operations

**Memory lifecycle**
- **Inspect**: `/memory` selects the default agent, a configured agent, or a retained removed-agent private corpus. It shows the selected owner, index health, and paged canonical entries; search and entry detail stay within that corpus. Empty, no-match, degraded, unavailable, and stale-result views offer a return to the selected corpus. Shared wiki and graph knowledge remain separate.
- **Correct**: Open an entry to revise its content or confirm curated removal. Each write checks both the collection and entry revision; a stale write shows the current selected entry instead of overwriting it. Removal leaves source observations, transcripts, audit records, and backups in place.
- **Curate**: enable the `memory-curation` job (`memory.curation.enabled`); run it on demand from Scheduling or `dartclaw jobs run memory-curation`
- **Recover**: Degraded index states keep canonical success intact and point to the stopped-runtime `dartclaw rebuild-index` path

**Temporal KG Timeline**
- **Open**: Select **Timeline** within **Knowledge**, or open `/knowledge/timeline` directly
- **As-of view**: Add `as_of=<ISO-8601 timestamp>` to inspect the graph at a point in time, for example `/knowledge/timeline?as_of=2026-01-01T00:00:00Z`
- **Fact cards** show validity windows where present and the fact’s labels or the **Unlabelled** mark.
- **Contradictions and supersession**: Superseded or contradictory facts stay visible as timeline evidence

### Keyboard Shortcuts

| Shortcut | Action |
|----------|--------|
| Enter, or Ctrl+Enter / Cmd+Enter | Send message (on a touch screen only the send button or Ctrl/Cmd+Enter) |
| Shift+Enter | New line |
| Tab | Focus textarea (when not focused) |

## REST API

All API endpoints return JSON unless otherwise noted. Errors return `{"error": "message"}`.

### Sessions

#### List sessions

```
GET /api/sessions
```

Returns all sessions ordered by last activity (most recent first).

```json
[
  {
    "id": "550e8400-e29b-41d4-a716-446655440000",
    "title": "Help me refactor the auth module",
    "created_at": "2026-02-23T10:30:00Z",
    "updated_at": "2026-02-23T11:45:00Z"
  }
]
```

#### Get session detail

```
GET /api/sessions/:id
```

Returns the persisted session metadata for a single session.

#### Create session

```
POST /api/sessions
```

No body is required for a durable session. Returns the new session. Interactive session creation does not accept a
provider override; sends use the fixed primary lane and global `agent.provider`.

```json
{
  "id": "550e8400-e29b-41d4-a716-446655440001",
  "title": null,
  "created_at": "2026-02-23T12:00:00Z",
  "updated_at": "2026-02-23T12:00:00Z"
}
```

To create a supported process-retained conversation, accept its disclosure explicitly:

```json
{"retention":"process","disclosureAccepted":true}
```

Process retention is available only to an authenticated owner when the runtime reports a qualified temporary
conversation capability. It keeps the session, messages, attachments, conversation state, provider home, and usage
context out of durable DartClaw stores. Page drafts stay only in that page and are lost on reload or close. Provider
processing and deliberate workspace or external-tool effects may persist.

#### End a temporary conversation

```
POST /api/sessions/:id/end-temporary
```

The route waits for active work and the dedicated container authority to stop, then clears the process-retained state
and returns `204`. The opaque link is revoked only after cleanup is confirmed. `409 END_INCOMPLETE` leaves the link
retryable when shutdown or cleanup cannot be confirmed.

#### Export a conversation

```
GET /api/sessions/:id/export
POST /api/sessions/:id/export
```

`GET` returns the export disclosure. `POST` requires
`{"confirmed":true,"durableCopyAccepted":true}` and streams a durable Markdown copy containing visible redacted
messages, timestamps, roles, visible tool and approval details, branch lineage, and an attachment availability
manifest. It contains no attachment bytes, hidden messages, or provider-native state.

#### Open a New Chat draft

```
POST /api/sessions/open
```

Used by global **New chat** and **New chat** in a named project. Omitted or explicit `project_id: null` requests a general chat; a named `project_id` requests exactly that eligible project. Returns an untouched draft only in the requested context with `200`, or creates one and returns it with `201`. An invalid project rejects without a default fallback. Concurrent requests for the same context are coalesced. Generic `POST /api/sessions` remains unconditional.

#### Rename session

```
PATCH /api/sessions/:id
Content-Type: application/json

{"title": "New title"}
```

Title must be non-empty and ≤ 120 characters. The main workspace session has the fixed UI identity **Agent** and
cannot be renamed. Returns the updated session.

#### Delete session

```
DELETE /api/sessions/:id
```

Cancels any active turn on the session, then deletes the session and all its messages (cascade). Returns `204 No Content`.

### Messages

#### Upload an attachment

```
POST /api/sessions/:id/attachments
Content-Type: application/json

{"filename":"notes.md","mediaType":"text/markdown","size":8,"contentBase64":"IyBOb3Rlcwo="}
```

Stores an attachment under the session and returns structured metadata for the composer chip. Size and payload limits are enforced before storage. Eligible images (PNG, JPEG, GIF, WebP, at most 5 MiB) attached to a sent message reach the Claude Code and Codex harnesses as image input; the stored message and transcript never hold the image bytes.

The composer reads the server limit from `GET /api/sessions/:id/attachments/limits`. An unclaimed draft attachment can be removed with `DELETE /api/sessions/:id/attachments/:attachment_id`; a handle owned by accepted work is retained.

#### Lookup context references

```
GET /api/sessions/:id/references?q=<query>
```

Returns typed reference suggestions for sessions, projects, files, tools, and memory. Submitted references must resolve before the message is accepted.

#### Read and change effective context

```
GET /api/sessions/:id/conversation-state
PATCH /api/sessions/:id/context
Content-Type: application/json

{"conversation_revision":4,"project_id":null,"directory":"/owner/workspace","provider":"claude","model":"sonnet","effort":"high","references":[]}
```

The conversation snapshot includes `current_context`, `next_context`, and telemetry for that session's provider context.
The context display and warning use the same occupancy reading. A new context or a turn without a usable provider
reading shows unavailable. A reading from a retired context appears stale. The 80% default warning and the
20,000-token capture reserve leave the provider's compaction timing to the provider.

A context mutation requires `project_id`: explicit `null` selects general context; omission is invalid. An eligible
owner web conversation may change project association only while idle. Submit its current revision and browser draft
references with the move; an invalid destination, stale revision, accepted pending work, or invalid reference rejects
without changing the conversation or draft. A valid move adds one visible context-change marker and affects only
future admitted attempts. Provider/model-only changes keep their next-turn behavior. General directory is the validated
owner workspace, not a user-selected path. Past attempts retain their captured contexts.

#### Send message and start turn

```
POST /api/sessions/:id/send
Content-Type: application/x-www-form-urlencoded

message=Help+me+write+a+test&attachments=[]&references=[]
```

The web composer also sends stable `submission_id` and `revision_id` fields. DartClaw durably claims that identity, validates rich input metadata, and accepts it once. If no turn is active, the committed submission starts a turn. Otherwise it enters the ordered queue. Attachments and references are persisted with the message and appended to the turn payload as a JSON-fenced `rich_input_context` block marked as untrusted data. An HTML request returns the matching active-turn or queued fragment. A request accepting JSON receives the stable message, attempt or queue identity and the authoritative conversation revision.

**Error responses**:
- `400` – empty message
- `404` – session not found
- `409` – the same submission identity names different content or its durable state cannot be reconciled safely

#### Conversation and queue state

```
GET /api/sessions/:id/conversation-state
PATCH /api/sessions/:id/queue/:queue_id
DELETE /api/sessions/:id/queue/:queue_id
POST /api/sessions/:id/queue/release
POST /api/sessions/:id/steer
GET /api/sessions/:id/messages?count=200&before_cursor=<cursor>
GET /api/sessions/:id/messages?count=200&around_message_id=<message_id>
POST /api/sessions/:id/approvals/:request_id
POST /api/sessions/:id/attempts/:attempt_id/retry
POST /api/sessions/:id/messages/:message_id/branch
```

The snapshot is the authority for submission, attempt, and queue state. Each persisted mutation advances its `revision`; clients include that revision when editing, removing, or releasing a queue item. A stale mutation returns the current snapshot without changing accepted work. Queue editing preserves its accepted attachment handles. A message refused because `concurrency.max_parallel_turns` is full stays `queued` with the detail "Waiting for provider capacity" and starts on its own once a turn slot frees; a later message in the same conversation queues behind it. A message whose dispatch fails for another reason, such as an exhausted daily budget, becomes `held` with the reason as its detail. Release sends only the oldest held item, and only when no active dispatch blocks it. A submission left `uncertain` by a restart records a dispatch whose outcome was never observed: it is never replayed, it blocks neither release nor a new send, and it settles as `failed`, with the reason in its detail, once the session dispatches again. Steer performs confirmed stop followed by ordinary admission.

Its `activity` projection reads the latest retained message identity and current turn status from the existing message and turn authorities. Channel and cron sessions set `ordinary_controls` to false: their existing admission and Stop behavior remains available, while browser Queue and Steer actions are not offered.

History `count` is 1–200. Filtering by the conversation visibility snapshot happens before the storage reader fills the
window. `before_cursor` pages backward; `around_message_id` returns a bounded deep-link window and an explicit target
state. They cannot be combined.

Approval decisions require `attempt_id`, `turn_id`, and `decision` (`approve` or `reject`). Two viewers addressing the
same live request receive its one terminal decision, while only one response reaches the provider. A request without an
exact active provider owner returns `APPROVAL_UNAVAILABLE`. Operator approval is offered only for ordinary human web
turns: Codex must be configured with `approval: on-request`; Claude must use an explicit native `permissionMode` that
can emit `can_use_tool` (`default`, `acceptEdits`, or `plan`). Claude `PreToolUse` callbacks remain automatic guard
evaluation. Background, channel, task, cron, workflow, ACP, Claude `dontAsk`/`bypassPermissions`, and other Codex
approval modes do not expose these cards.

Retry requires a stable `mutation_id`. Branch creation also requires `mutation_id`, plus `kind` (`edit` or `fork`) and
an edited message for `edit`. Repeating an accepted mutation returns the same linked attempt or destination. Rejected,
stale, read-only, and ineligible requests leave source messages, files, and provider state unchanged.

A fork without a proven exchange boundary returns `HISTORY_CUTOFF_UNAVAILABLE`. Editing a settled user original
with an unavailable boundary starts from the edited request. Copied exchanges retain their original identities and
outcomes. Each branch starts with its own provider context.

Branch creation resolves the destination from the server's current configured agent and execution policy. A removed or
changed workspace binding makes a new branch unavailable instead of reviving the source session's stale provider or
workspace metadata. The mutation reserves its destination identity before copying history or admitting an edited turn,
so retry after an interrupted write resumes the same destination.

#### Turn status

```
GET /api/sessions/:id/turn-status
```

Returns the operator-visible active turn snapshot. `state` is one of `idle`, `running`, `waiting`, `stuck`, `cancelling`, `cancelled`, `completed`, or `failed`. `wait_reason` identifies the authoritative blocker when a turn is waiting or stuck:

- `session_lock` - another same-session request is waiting for the active turn to release the session lock.
- `provider_turn` - the provider has accepted the turn but is not currently waiting for a tool approval. The status advances from waiting to stuck on the turn-liveness tracker's internal observation thresholds.
- `tool_approval` - the provider is waiting on a tool approval decision.
- `unknown` - the provider turn is still active but no more specific wait source is known.

`can_cancel` is the authoritative cancel affordance. Provider-turn and unknown waits can be cancelled once surfaced as `waiting` or `stuck`; ordinary session-lock waits can be cancelled once surfaced unless the active turn is blocked on a non-stale tool approval. Tool approvals remain non-cancellable until the approval wait becomes stale or stuck under the approval timeout policy. Idle snapshots use null turn fields.

`limit_breach` is `stall` or `turn_timeout` when a cached terminal cancellation came from that configured budget; it is null for active turns, successful turns, failures, and operator cancellations.

The endpoint can briefly return a cached terminal snapshot (`completed`, `cancelled`, or `failed`) so status and cancel clients can resolve consistently. The web UI's operator panel renders only active states (`running`, `waiting`, `stuck`, and `cancelling`), and shows **Cancel Turn** only while `can_cancel` is true.

```json
{
  "session_id": "session-123",
  "turn_id": "turn-456",
  "provider": "codex",
  "task_id": null,
  "state": "stuck",
  "wait_reason": "session_lock",
  "waiting_since": "2026-03-10T10:00:00.000Z",
  "stuck_since": "2026-03-10T10:02:00.000Z",
  "global_timeout_at": "2026-03-10T10:10:00.000Z",
  "can_cancel": true,
  "limit_breach": null
}
```

Errors include `TURN_STATUS_FORBIDDEN` when the authenticated request is not operator/admin authorized.

#### Cancel active turn

```
POST /api/sessions/:id/turns/:turn_id/cancel
Content-Type: application/json

{"reason":"operator_cancel"}
```

`reason` is required and must be `operator_cancel`, `admin_cancel`, or `automation_cancel`. A successful active cancel returns `{"status":"cancelled","released_session_lock":true}`. Cancelling a completed or already cancelled turn is a terminal no-op success with `released_session_lock: false`.

Structured error codes: `TURN_CANCEL_FORBIDDEN`, `TURN_CANCEL_BAD_REQUEST`, `TURN_CANCEL_INVALID_REASON`, `TURN_NOT_FOUND`, and `TURN_NOT_CANCELLABLE`.

#### SSE event stream

```
GET /api/sessions/:id/stream?turn=<turnId>
```

Returns a Server-Sent Events stream. The HTMX SSE extension (`htmx-ext-sse`) handles the EventSource lifecycle, reconnection, and DOM swapping via declarative attributes. Each event contains an HTML fragment:

**Text chunk** (streaming response text):
```
event: delta
data: <span>Here's how to </span>
```

**Tool use** (agent invokes a tool):
```
event: tool_use
data: <div id="tool-toolabc123" class="tool-indicator pending">Read</div>
```

**Tool result** (tool execution completed – uses OOB swap to update existing indicator):
```
event: tool_result
data: <div id="tool-toolabc123" hx-swap-oob="outerHTML:#tool-toolabc123" class="tool-indicator success">Read</div>
```

**Turn completed** (HTMX `sse-close="done"` terminates EventSource):
```
event: done
data:
```

**Turn failed**:
```
event: turn_error
data: <div class="turn-error">Worker process crashed</div>
```

The stream closes after a terminal event (`done` or `turn_error`). The HTMX SSE extension handles reconnection with exponential backoff automatically.

> **Note**: The event is named `turn_error` (not `error`) because the EventSource spec treats `error` as a special event that triggers `onerror` instead of being dispatched as a named event.

### Configuration

#### Get configuration

```
GET /api/config
```

Returns the current server configuration with metadata (allowed values, restart-pending fields).

#### Update configuration

```
PATCH /api/config
Content-Type: application/json

{"agent.model": "sonnet", "port": 3333}
```

Validates and applies configuration changes. Fields requiring restart are flagged in the response metadata. Returns `400` with field-level errors on validation failure.
Requires admin access. Non-admin or unauthenticated requests receive `403`.

### Scheduling

#### `POST /api/scheduling/jobs/:name/run`

Starts a runnable job in the live scheduler, including a loaded [Dreaming](scheduling.md#dreaming) job even
while its timer is paused. Built-in jobs are absent from the YAML list and detail routes. A start returns `202` with `{"name":"daily-summary","status":"started"}`. Returns
`409 CONFLICT` when the job is already running, `404 NOT_FOUND` when it is absent from the live scheduler or not
runnable on demand, and `404 NOT_AVAILABLE` when scheduling is not configured. The route uses the same authentication
as the other scheduling APIs. A job written through the jobs API, the `schedule_upsert` tool or the Scheduling page is
loaded before that write returns, so it is runnable immediately — except a tool write parked under
`scheduling.mutation.approval: operator`, which is loaded when an operator approves it on the Scheduling page.
The pending approval row displays every field the parked write can commit. The durable pending queue accepts at most
100 changes or 1 MiB of compact serialized UTF-8 JSON; `schedule_upsert` reports `pending_queue_full` without changing
the existing queue when either bound is reached.

#### List jobs

```
GET /api/scheduling/jobs
```

Returns scheduled jobs from the current YAML config.

#### Get job detail

```
GET /api/scheduling/jobs/:name
```

Returns one job from the current YAML configuration by name or ID.

#### Create job

```
POST /api/scheduling/jobs
Content-Type: application/json

{"name": "daily-summary", "schedule": "0 9 * * *", "prompt": "Summarize yesterday's changes", "delivery": "announce"}
```

Pass `at` (an ISO-8601 instant in the future) instead of `schedule` for a one-time job; exactly one of the two is
accepted, and a job written with `at` removes itself once it has fired. Create, update and delete responses carry no
`pendingRestart` key: the write loads the job into the running scheduler before it answers. A job id the runtime owns
itself (`heartbeat` and the other built-ins) is refused `409 CONFLICT`. `type` accepts `prompt` and `task` only; a
`type: shell` entry is file-only, and a create naming an id such an entry already holds is refused as a conflict.

#### Update job

```
PUT /api/scheduling/jobs/:name
Content-Type: application/json

{"schedule": "0 10 * * *", "prompt": "Updated prompt", "delivery": "none"}
```

An update or delete touching a `type: shell` entry is refused `400 INVALID_INPUT`, before any file change, with a
reason beginning `Shell jobs are file-only: edit scheduling.jobs in dartclaw.yaml` and naming the entry. The kind exists only by editing the config
file — see [Scheduling § Shell jobs](scheduling.md#shell-jobs).

#### Delete job

```
DELETE /api/scheduling/jobs/:name
```

Refused `400 INVALID_INPUT` for a `type: shell` entry, as for an update.

### Memory

#### Administer private agent corpora

```
GET /api/memory/corpora
GET /api/memory/entries?corpus=<selector>&q=<query>&page=<number>
GET /api/memory/entries/:id?corpus=<selector>
POST /api/memory/entries/:id/revise
POST /api/memory/entries/:id/remove
```

These owner-only routes list the default, configured, and validated retained private corpora. The inventory supplies an opaque `selector`; omitted `corpus` selects the default agent for reads. A forged or no-longer-available selector returns `404 CORPUS_UNAVAILABLE`. Entries are paged 20 at a time; search pages within at most 50 matches, sorted by update time. Each entry supplies its ID, topic, content, state, provenance, and entry and collection revisions. Search uses the selected principal's index and reports degraded, empty, no-match, or stale-result state without substituting another corpus.

Writes require JSON with `corpus`, `expectedCollectionRevision`, and `expectedEntryRevision`. Revision also requires `topic`, `content`, and `state`; removal requires `reason`. Both use the selected canonical corpus's revision check. A stale write returns `409` with the current entry; a committed write reports canonical and derived-index outcomes separately. Removing a curated entry does not erase retained source observations, transcripts, audit records, or backups. Agent and named-client callers cannot use these routes. The existing status, raw-file, and prune endpoints below remain default-agent only and reject a corpus selector.

#### Prepare and reopen a session summary

```
POST /api/sessions/:id/summary
GET /api/sessions/:id/summary/:summary
GET /api/sessions/:id/summary/:summary/sources/:original
```

These routes require operator access (`403 SUMMARY_FORBIDDEN` otherwise). POST takes no body and can invoke
a model. Check `status` even on HTTP `200`. A `ready` response includes a `summary`. An `empty` result can
include coverage with no findings, or a null summary when there is nothing to review. Each conversation
has room for 32 reviews. For `reviewLimit`, check pending proposals in **Memory → Reviews**. If saved receipts
occupy all 32 slots, start a new conversation. Keep the original conversation active to preserve
[reversal](context-engine.md#review-and-reverse-private-memory). For `failed` or `unavailable`, there is no
new summary to open.

Use `summary.id` and a message ID from `summary.findings[].sources` for the two reads. They recheck the
source and audience without a new model call. The source route returns an excerpt of up to 4,000 UTF-16
code units. Omit `offset` for the initial excerpt. Pass the returned `next_offset` as `?offset=` to continue.
An invalid offset or an unavailable summary or original returns `404 SUMMARY_UNAVAILABLE`.

#### Review proposed private memory changes

Open **Memory → Reviews** to inspect the selected corpus, or open the same review from **Session summary**.
Session summary and private review routes require operator authentication. The review detail supplies the
bound `decision` value for the exact preview. Send it unchanged with an explicit action.

```
GET /api/sessions/:id/private-reviews/:review
GET /api/sessions/:id/private-reviews/:review/sources/:original
POST /api/sessions/:id/private-reviews/:review/decision
```

The decision body accepts only `action` (`approve`, `reject`, or `check`) and `decision`. `check` resolves the
saved outcome without applying the preview. A stale base or conversation returns `409` and requires fresh
preparation. A missing or out-of-scope review returns `404`. An interrupted decision can return `503` with
`outcomeUnknown`. A `saved` receipt carries its commit revision and effective change count. The separate
`search_current` field reports projection status for the current corpus.

#### Get memory status

```
GET /api/memory/status
```

Returns the operator projection: `collection`, `promptIndex`, `observations`, and `index` objects.
Counts are nullable when evidence is unavailable. Observation `usageKind` is `exact`, `lowerBound`, or `unknown`, while
its warning is `none`, `active`, or `unknown`. The warning is informational – status never deletes observations or blocks writes by aggregate
usage alone.

The `index` object includes `memoryUnembeddedCount` and `conversationUnembeddedCount`. With hybrid search, zero means
the corpus is fully represented by usable vectors, a positive value is the number of current chunks still missing one,
and `null` means the count could not be read. Both are `null` when hybrid search is inactive. `health`, `reason`, and
`action` describe the lexical memory projection; follow the action and the stopped-runtime `dartclaw rebuild-index`
path when it is degraded.

#### Read memory file

```
GET /api/memory/files/:name
```

Returns the raw text content of a memory file (`memory`, `errors`, `learnings`, `archive`).

#### Trigger prune

```
POST /api/memory/prune
```

Runs the memory pruner immediately. Returns prune results (archived, deduped, remaining).

### Search

#### Search conversations

```
GET /api/conversation-search?q=marker&scope=global&lifecycle=all&project_id=docs&request_token=17
GET /api/conversation-search/target?session_id=<session>&message_id=<message>
```

The authenticated operator route searches authorized owner and configured-agent conversation indexes. `scope` is
`current` or `global`; lifecycle is `all`, `active`, `settled`, or `archived`. Project filtering applies only to explicit
project associations; a general result has no synthetic project label. Results include the total before page
limits, a bounded snippet and highlight offsets, conversation revision, project/origin metadata, a stable
`conversation:<session>/message:<message>` citation, and an exact-message URL. The target route reauthorizes the
session and message immediately before navigation. Backend failures return `503 SEARCH_BACKEND_UNAVAILABLE`; missing
or revoked targets return `404 SEARCH_TARGET_UNAVAILABLE` without result derivatives.

```
GET /api/command-catalog?surface=global&session_id=<session>
POST /api/command-actions
```

Catalog responses carry an identity token bound to the principal, provider, workspace, conversation revision,
current authorized skill inventory and effective capabilities. The server refreshes that inventory when a palette
opens and again when an action is selected. The action endpoint accepts only a catalog ID plus that token and rejects
stale context with `409 STALE_COMMAND_CONTEXT`. Native skills appear only when workspace discovery, authorization and
the selected provider adapter all support invocation.

#### Inspect search ranking

```
POST /api/search/inspect
Content-Type: application/json

{"corpus":"memory","query":"release policy","limit":20}
```

This authenticated operator endpoint accepts `memory` or `conversation`, a nonblank query, and an optional integer
limit from 1 to 20. It returns the selected corpus, ordered results with bounded snippets and canonical locator or
session/message provenance, and diagnostics:

```json
{
  "corpus": "memory",
  "results": [],
  "diagnostics": {
    "candidates": [],
    "unembeddedCount": 0,
    "degradations": []
  }
}
```

Each candidate names `documentId`, `chunkIndex`, `keywordRank`, `vectorRank`, `keywordContribution`,
`vectorContribution`, `fusedScore`, and `sourceLayer`. This evidence explains the returned hybrid order; it is bounded
to the request and does not expose stored vectors. `unembeddedCount` applies only to the requested corpus.

Invalid bodies return `400 INVALID_INPUT`. If hybrid inspection, its current-index evidence, or a corpus service is
unavailable, the endpoint returns `503 SEARCH_INSPECTION_UNAVAILABLE` rather than an empty success. The CLI owner for
this endpoint is `dartclaw search inspect`.

### Traces

#### Query traces

```
GET /api/traces
```

Supports filtering by `taskId`, `sessionId`, `provider`, `since`, `until`, `limit`, and `offset`.

#### Get trace detail

```
GET /api/traces/:id
```

Returns a single persisted turn trace, including token totals, duration, bounded `toolCalls` detail, exact `toolCallCount` and `failedToolCallCount`, and `toolCallsTruncated`. New traces retain up to 128 finalized calls per turn (the first 127 plus the latest). Earlier traces may contain only 64 records. More than 64 simultaneous calls can also cause omissions.

### Review feedback

```
GET /api/feedback
```

Returns `{"feedback": [...]}`, the review feedback rows newest first (creation time, then id). Each row has `id`,
`taskId`, `runId`, `projectId`, `stepId`, `revision`, `resolution`, `text` (empty when no comment was given),
`resolver` (`kind`, `id`, `displayName`), `surface` and `createdAt` (UTC ISO-8601). Filters: `projectId`, `taskId`,
`runId` (gate rows and child-task rows of that run), `stepId`, `resolution` (`accept`, `reject`, `push_back`,
`approved`, `rejected`, `changes_requested`), `resolverKind` (`admin`, `channel`, `agent`, `mcp`, `system`, `unknown`),
and `since`/`until` (ISO-8601, inclusive). `limit` defaults to 50 and caps at 500; `offset` pages. An unknown value,
an unparsable time, or a negative or non-integer `limit`/`offset` answers `400 INVALID_PARAM` with the field in
`details.field`. The route exists only on PostgreSQL storage. The CLI owner for this endpoint is
`dartclaw feedback list`.

### Run metrics

```
GET /api/metrics/runs
```

Returns the run metrics report: human interventions, start → accepted (task) or start → completed (workflow run) time,
tokens and estimated USD for each top-level task, workflow run and prompt-job fire created in the range, newest first,
with totals ([Tasks](tasks.md#run-outcome-metrics) defines each metric). Filters: `since` and `until` (ISO-8601,
inclusive; the last 30 days to now by default), `projectId` (tasks bound to it and runs whose `PROJECT` is it; no
prompt-job fire), `kind` (`task`, `workflow`, `prompt_job`) and `workflow` (workflow runs whose recorded definition
name it is, a deleted definition's included; implies `kind=workflow`). An unknown `kind`, a `workflow` beside a `kind`
other than `workflow` (`details.field` is `workflow`), an unparsable time, or a `since` after `until` answers
`400 INVALID_PARAM` with the field in `details.field`. Every matching row is returned, unpaged.

```json
{
  "since": "2026-10-27T10:00:00.000Z",
  "until": "2026-11-26T10:00:00.000Z",
  "rows": [
    {
      "kind": "workflow", "id": "run-1", "title": "implement-plan", "projectId": "acme", "status": "completed",
      "createdAt": "2026-11-25T11:00:00.000Z", "interventions": 1, "durationMs": 1800000,
      "tokens": {"input": 4000, "output": 600, "cacheRead": 1000, "cacheWrite": 0},
      "usd": {"state": "partial", "estimate": 0.4}
    }
  ],
  "totals": {
    "runs": 1,
    "interventions": {"sum": 1, "counted": 1, "excluded": 0},
    "duration": {"sumMs": 1800000, "meanMs": 1800000, "counted": 1, "excluded": 0},
    "tokens": {"input": 4000, "output": 600, "cacheRead": 1000, "cacheWrite": 0, "counted": 1, "excluded": 0},
    "usd": {"state": "partial", "estimate": 0.4, "notReported": 0}
  }
}
```

`title` is the task title, the run's definition name or the prompt job's id. Times are UTC. A metric that is n/a for a
row is `null` and left out of its total, whose `excluded` counts it; `usd` is `null` exactly when `tokens` is.
`usd.state` is `reported`, `partial` or `not_reported`, the last with a `null` estimate. The route exists only on
PostgreSQL storage. The CLI owner for this endpoint is `dartclaw metrics`.

### Workflows

#### Start workflow

```
POST /api/workflows/run
Content-Type: application/json

{"definition": "implement-plan", "variables": {"FEATURE": "dev/specs/checkout"}}
```

`implement-plan` takes the directory of a plan `andthen:plan` wrote, or the spec file of one story in it. See
[`implement-plan`](workflows.md#implement-plan--run-a-plan-or-one-story).

#### Start workflow from the workflows page

```
POST /api/workflows/run-form
Content-Type: application/x-www-form-urlencoded

definition=implement-plan&var_FEATURE=dev%2Fspecs%2Fcheckout
```

On success the response includes `HX-Location: /workflows/<runId>`.

#### Pause workflow run

```
POST /api/workflows/runs/:id/pause
```

Holds a running workflow at its checkpoint and cancels its queued and running agent tasks. HTTP 200 returns the
paused run after its interrupted executions are confirmed stopped. If any stop cannot be confirmed, HTTP 409 names
the affected tasks and the run stays paused.

#### Resume workflow run

```
POST /api/workflows/runs/:id/resume
```

Resumes a paused workflow, including approval-paused runs, and returns the updated run as JSON. The call is not limited to `governance.admin_senders` (the caller is signed in) and is written to the audit log as a `web` resolution (guard `RunApprovalGate`).

While the pause request is in progress, resume returns HTTP 409 with retry guidance. Send a fresh resume request
after pause succeeds. If pause returns an unconfirmed-stop failure, a fresh resume can proceed once the same server
confirms container teardown. Restarting the server leaves an unconfirmed hold blocked.

For an execution-surface hold, inspect the affected paths and destination in the run detail.
Pass the `candidate` from the reviewed `contextJson["_workflow.git.execution_surface_hold"]` record as
the `executionSurfaceCandidate` query parameter. A missing or superseded candidate returns HTTP 409.
Fetch and review the current hold before retrying. The web Approve button sends the displayed candidate.

#### Cancel workflow run

```
POST /api/workflows/runs/:id/cancel
Content-Type: application/json

{"feedback": "Not ready yet"}
```

Cancels a running or paused workflow. Approval rejections can include optional feedback, as JSON or as a form-encoded `feedback` field (what the run page's Reject sends); blank feedback counts as none. Successful cancellation returns `204 No Content`. Like resume, it is audited as a `web` resolution and not limited to `governance.admin_senders`.

#### Request changes at an approval gate

```
POST /api/workflows/runs/:id/request-changes
Content-Type: application/json

{"feedback": "Split story 3 into two"}
```

Sends a run waiting at an approval gate that names a `revise` step back to that step with the feedback; the run re-runs it and the steps after it, then pauses at the same gate again. Returns the updated run as JSON. Blank or missing feedback is `400 INVALID_INPUT`; an unknown run is `404`; a run that is not waiting at an approval, a gate with no `revise` step, and a gate at its `maxRevisions` bound are `409 INVALID_TRANSITION`. Like resume and cancel it is audited as a `web` resolution (the entry carries `revision n/max`, never the feedback) and not limited to `governance.admin_senders`.

#### GitHub workflow webhook

```
POST /webhook/github
X-GitHub-Event: pull_request
X-Hub-Signature-256: sha256=<digest>
```

When enabled, a pull request event starts the workflow named by the first trigger it matches; see [GitHub pull-request webhook](workflows.md#github-pull-request-webhook). Signature validation uses HMAC-SHA256 and invalid signatures emit `FailedAuthEvent`.

### Tasks

#### Create task guard for `configJson`

```
POST /api/tasks
```

Client-supplied `configJson` keys starting with `_` are rejected with `400 INVALID_INPUT`. Workflow-internal `_` keys remain server-owned and are still allowed when the server sets them internally.

A task's origin is set by the server and cannot be supplied: an `origin` key in `configJson` is dropped. A task created here records surface `api`, or `cli` when the body carries `"surface": "cli"`, which `dartclaw tasks create` sends; any other `surface` value is `400 INVALID_INPUT` naming field `surface`, and no task is created. The task's origin uses the run origin shape below without `starter`, since its creator is `createdBy`.

#### Review a task

```
POST /api/tasks/:id/review
```

Takes `action` (`accept`, `reject`, `push_back`) and `comment` (required for `push_back`). The review is recorded as
resolver `admin` on surface `api`, or `cli` when the body carries `"surface": "cli"`, which `dartclaw tasks review`
sends; any other `surface` value is `400 INVALID_INPUT` naming field `surface`, and the task is not reviewed. A review
whose feedback row cannot be written answers `500 INTERNAL_ERROR` and leaves the task in `review`
([Tasks](tasks.md#review-feedback)).

### Channel Access Management

#### Get DM allowlist

```
GET /api/config/channels/:type/dm-allowlist
```

Returns the current DM allowlist for a channel (`whatsapp`, `signal`, `google_chat` or `slack`).

#### Add to DM allowlist

```
POST /api/config/channels/:type/dm-allowlist
Content-Type: application/json

{"entry": "+1234567890"}
```

Adds an entry and persists to YAML. Returns `409` if already present.

#### Remove from DM allowlist

```
DELETE /api/config/channels/:type/dm-allowlist
Content-Type: application/json

{"entry": "+1234567890"}
```

#### Get group allowlist

```
GET /api/config/channels/:type/group-allowlist
```

Returns the group allowlist (restart-required – reads from persisted YAML).

#### Add to group allowlist

```
POST /api/config/channels/:type/group-allowlist
Content-Type: application/json

{"entry": "group-id-here"}
```

Restart-required. Returns `201` on success.

#### Remove from group allowlist

```
DELETE /api/config/channels/:type/group-allowlist
Content-Type: application/json

{"entry": "group-id-here"}
```

#### List pending pairings

```
GET /api/channels/:type/dm-pairing
```

Returns pending pairing codes with remaining TTL.

#### Confirm pairing

```
POST /api/channels/:type/dm-pairing/confirm
Content-Type: application/json

{"code": "ABC12345"}
```

Approves a pending pairing, adding the sender to the DM allowlist. Persists to YAML before updating runtime state.

#### Reject pairing

```
POST /api/channels/:type/dm-pairing/reject
Content-Type: application/json

{"code": "ABC12345"}
```

#### Pairing counts (for badge display)

```
GET /api/channels/pairing-counts
```

Returns `{"whatsapp": 0, "signal": 1, "google_chat": 0, "slack": 0}`.

### System

#### Restart server

```
POST /api/system/restart
```

Initiates a graceful restart. Active turns are drained first. Returns `200` on success.

#### Emergency stop

```
POST /api/emergency-stop
```

Cancels every active turn and every running or queued task, then emits one `EmergencyStopEvent` and an
`emergency_stop` SSE broadcast — the same sequence a channel `/stop` runs, reachable on an install with no channel
enabled. Requires operator/admin access; without it the request is refused with `403` and nothing is cancelled. Returns
`{"turnsCancelled": n, "tasksCancelled": n}`. The CLI equivalent is `dartclaw stop`.

#### Server-Sent Events (global)

```
GET /api/events
```

Global SSE stream for system-level events (e.g., `server_restart`). Separate from per-session chat SSE. A `conversation_changed` event carries `session_id` and `revision`, plus retained turn identity/state when a turn transition caused the invalidation. Clients fetch the authoritative conversation snapshot rather than treating the event as state.

#### Task events stream

```
GET /api/tasks/events
```

Task/dashboard clients receive JSON Server-Sent Events. Existing event types include `connected`, `task_status_changed`, `runner_state`, `project_status`, `task_progress`, `task_event`, and `workflow_sidebar_update` (a run status change, with `runId` and `newStatus`). The `connected`, `task_status_changed` and `workflow_sidebar_update` frames carry `waitingCount`, the rail's Waiting on you count; `GET /api/tasks/sidebar-state` returns the same count as `{"waitingCount": n}`. Turn wait-state updates are delivered on the same stream as `turn_wait_state`, using the same authoritative `wait_reason` and `can_cancel` semantics as `GET /api/sessions/:id/turn-status`:

`runner_state` reflects coordinator lease events and currently observed runners. Worker IDs are runtime identities, not
static pool slots; configured/effective/active/queued/cached/quarantined counts come from the same lease snapshot.

```json
{
  "type": "turn_wait_state",
  "session_id": "session-123",
  "turn_id": "turn-456",
  "task_id": "task-789",
  "state": "stuck",
  "wait_reason": "session_lock",
  "can_cancel": true
}
```

After reconnect, clients should refresh the displayed session through `GET /api/sessions/:id/turn-status`.

#### Provider credential health

```
GET /api/providers
```

Returns one entry per configured provider. When DartClaw has probed the provider's credential, the entry carries these
additional fields – individually `null` where that particular value is not known. A provider with no credential-health
information at all omits the whole block rather than emitting seven null keys.

| Field | Meaning |
|-------|---------|
| `credentialMode` | `subscription` or `api_key` – which credential is being presented |
| `credentialHealth` | `healthy`, `nearing-expiry`, `refresh-failure`, `reauth-required`, `contract-break`, or `unknown` |
| `credentialReauthRequired` | `true` when the operator must re-authenticate before executions can run |
| `credentialExpiresAt` | ISO-8601 renewal deadline, when one can be computed |
| `credentialExpiryDerived` | `true` when the deadline is a best-effort derivation rather than a value the credential states |
| `credentialLastChecked` | ISO-8601 timestamp of the last probe |
| `credentialRemediation` | The exact command or configuration change that resolves the current state |

The entry's top-level `health` field folds this in: a provider whose `credentialHealth` needs operator attention –
anything but `healthy` and `unknown` – reports `"health": "degraded"`, and is counted as degraded in the summary, even
though its binary was found and its credential is `present`. Presence answers whether a credential was found, never
whether it still works, so the two fields would otherwise contradict each other in the same object. `credentialStatus`
is unaffected: it keeps reporting presence – specifically, whether the credential `providers.<id>.auth` selects can be
presented, which is the same question execution admission asks. A provider forced to `auth: subscription` with only an
API key configured therefore reports `missing`, and its `errorMessage` carries the same fix the startup gate prints.

Renewal deadlines are best-effort and marked as derived. A Claude `setup-token` states no expiry, so its deadline is
derived from the ingestion time plus the documented ~1-year lifetime, and `nearing-expiry` starts 30 days out. For Codex
the deadline is the refresh-token renewal deadline – eight days from the store's last write – deliberately *not* the
access token's `exp` claim, which is minutes away and replaced by refresh without any operator action; its
`nearing-expiry` window is the final 48 hours.

`unknown` is informational, not a fault. A provider reports it when no renewal deadline can be computed, and also when a
Claude provider is authenticated through the vendor CLI's own login rather than through DartClaw's store: that case is
verifiable – DartClaw can confirm the login is live – so it raises no alert. Codex has no equivalent exemption. Its
probe only proves that an `auth.json` parses, not that the credential still works, so a Codex provider without a
DartClaw-held credential reports `reauth-required` and alerts instead.

The same values render on the per-provider cards on `/settings`: the credential mode (**Subscription** / **API key**), a
renewal countdown suffixed `· derived` (shown for a subscription credential only, and reading **Renewal deadline
unknown** or **Renewal deadline passed: …** at the edges), a state badge (**Nearing expiry** and **Refresh failed** as warnings,
**Re-authentication required** and **Mediation contract broken** as errors, **Lifetime not checkable** as a neutral
informational badge for `unknown`), a **Checked …** relative timestamp, and the remediation command – labelled **Fix:**
when action is needed, or **DartClaw-managed auth:** for the `unknown` case. A healthy credential shows no badge. The
card's own **Degraded** badge follows the same state, so the card's headline never reads healthy while the credential
section says otherwise.

With no alert target configured, these two surfaces plus a stderr warning line from the `serve` process are what remain:
degraded credential health is logged independently of alert routing, so turning alerts off does not silence it. The line
is an ordinary `WARNING`, so a `logging.level` above that suppresses it along with every other warning.

### Web Pages

| Route | Description |
|-------|-------------|
| `GET /login` | Login page with token input |
| `GET /` | Redirects to most recent session, or shows empty app state |
| `GET /sessions/:id` | Full page render with sidebar, topbar, and chat area |
| `GET /sessions/:id/info` | Session info page (tokens, messages, details) |
| `GET /sessions/:id/messages-html` | HTML fragment of message history (for HTMX partial reload) |
| `GET /health-dashboard` | System health status, services, guard audit log |
| `GET /health-dashboard/audit` | Guard audit table fragment (HTMX polling) |
| `GET /settings` | Configuration editor, generated from the config field registry |
| `POST /settings` | Save one settings section (form-encoded, admin-only); answers with that section re-rendered |
| `GET /settings/channels/:type` | Channel detail page (DM/group access, allowlist management, pairing) |
| `GET /scheduling` | Scheduling status, heartbeat, job management |
| `GET /runs` | The runs list: tasks, workflow runs and scheduled runs, waiting-on-you rows first; accepts the filter chips and **Show background runs** as query parameters |
| `GET /runs/metrics` | The runs list's Metrics tab: per-run interventions, time and tokens over a range (PostgreSQL storage only) |
| `GET /improvements` | The improvement inbox: proposals under **Needs review** and **Resolved** (PostgreSQL storage only) |
| `GET /tasks` | Redirects to `/runs` |
| `GET /workflows` | Workflow definitions and their launch forms |
| `GET /memory` | Owner Memory Overview and scoped Reviews (`?view=reviews`) for the selected private corpus |
| `GET /memory/content` | Memory dashboard content fragment (HTMX polling) |
| `POST /memory/edit`, `POST /memory/remove` | Owner form actions for selected canonical entries |
| `GET /knowledge` | Read-only knowledge hub across wiki, temporal KG, memory, and inbox/search-derived sources |
| `GET /knowledge/timeline` | Read-only category-first temporal-KG timeline; accepts `category` and `as_of` query parameters |
| `GET /knowledge/source?t=<token>` | Read-only wiki page or graph fact, without a session. The signed `{layer, locator, reader, iat}` token names the reader. The knowledge read authority rechecks the current record. Every refusal returns the same "This source is no longer available" `404`. Missing or invalid tokens spend the shared failed-auth budget and return `429` past its limit |
| `GET /static/*` | Static assets (CSS, JS, vendored libraries) |

The inbox API uses `conversation_revision` on every mutation so two viewers cannot silently overwrite one another:
a stale revision answers `409 STALE_CONVERSATION_REVISION`, while a read marker that already covers the request answers
`200` with `"accepted": false` and code `ALREADY_READ`.
`GET /api/inbox` returns stable active or settled pages and complete counts; `POST /api/inbox/settle`,
`POST /api/inbox/:id/restore`, and `POST /api/inbox/:id/read` update membership and foreground read boundaries.
`GET /api/attention` returns durable attention events; its `/read`, `/dismiss`, and `/action` endpoints keep feed
markers separate from exact pending-request resolution.

#### Workflow API

Workflow discovery and execution endpoints:

| Method | Route | Description |
|--------|-------|-------------|
| `POST` | `/api/workflows/run` | Start a workflow run from a named definition |
| `POST` | `/api/workflows/run-form` | Start a workflow run from the `/workflows` HTMX form |
| `GET` | `/api/workflows/runs` | List workflow runs (filterable by `status` and `definition`) |
| `GET` | `/api/workflows/runs/<id>` | Get a single run with step/task detail, including the provider, model and effort recorded for each step |
| `POST` | `/api/workflows/runs/<id>/pause` | Pause a running workflow |
| `POST` | `/api/workflows/runs/<id>/resume` | Resume a paused workflow |
| `POST` | `/api/workflows/runs/<id>/retry` | Retry a failed workflow run |
| `POST` | `/api/workflows/runs/<id>/request-changes` | Send a run at an approval gate back to the gate's `revise` step with feedback |
| `POST` | `/api/workflows/runs/<id>/cancel` | Cancel a running or paused workflow |
| `GET` | `/api/workflows/runs/<id>/events` | SSE stream for a specific run |
| `GET` | `/api/workflows/definitions` | List workflow summaries; a project's own definition carries `project` |
| `GET` | `/api/workflows/definitions/<name>` | Fetch the definition a start with the same project and variables runs, as YAML or JSON |
| `POST` | `/webhook/github` | Trigger webhook-driven workflow launches for matching GitHub PR events |

Common request shape for `POST /api/workflows/run`:

```json
{
  "definition": "implement-plan",
  "variables": {
    "FEATURE": "dev/specs/checkout"
  },
  "project": "main"
}
```

The route returns the created run as JSON. Missing required variables produce a `400` error with a machine-readable payload, and an unknown project or a malformed `BRANCH` or `BASE_BRANCH` a `400 INVALID_INPUT` naming it; unknown definitions return `404`. A project's own definition that fails to load returns `422 DEFINITION_LOAD_FAILED` with its `path` and `errors` in `details`, and no run is created.

`GET /api/workflows/definitions/<name>` takes these query parameters:

| Parameter | Effect |
|---|---|
| `project=<id>` | Resolve for this project. Without it, `var=PROJECT=<id>` applies, else the default project |
| `var=KEY=VALUE` | A variable value, as a start would pass it. Repeatable |
| `resolve=true` | Apply `stepDefaults` and the variables, and fill in each agent step's configured provider, model and effort |
| `step=<id>` | With `resolve=true`, only this step and the steps it contains |
| `format=json` | Answer the document `workflow show --json` prints instead of YAML ([fields](cli-reference.md#workflow-show)) |

It returns `404 DEFINITION_NOT_FOUND` for an unknown name, `404 STEP_NOT_FOUND` for an unknown `step`, `400 INVALID_INPUT` for an unknown project, and the same `422 DEFINITION_LOAD_FAILED` as a start.

Each entry in the `steps` of `GET /api/workflows/runs/<id>` carries `provider`, `model` and `effort` as recorded on the step's task when it was created, so a later config change does not alter them. All three are `null` for a step with no task. `model` or `effort` alone is `null` when the step left it to `agent.model`, `agent.effort` or the harness.

Every run records its **run origin** once, at start, and never changes it. Run responses (`GET /api/workflows/runs` and `/api/workflows/runs/<id>`, and the start response) carry it as `origin`:

```json
"origin": {
  "surface": "googlechat",
  "channelType": "googlechat",
  "recipientId": "spaces/AAA",
  "threadId": "spaces/AAA/threads/BBB",
  "sessionKey": "agent:main:group:googlechat:spaces%2FAAA",
  "senderId": "users/12345",
  "starter": "agent"
}
```

`surface` is `web` (the run form), `api`, `cli`, `github`, `cron`, a channel type name (`googlechat`, `slack`, `whatsapp`, `signal`, `web` for a web-chat turn) for a run an agent started from that turn, `mcp` for a run started by an MCP client running no turn, or `unknown` for a run that was retained from before origin existed. The channel fields are filled only for a chat-channel turn and are `null` otherwise. `admittingRow` is present when the host recorded the channel's allowlist row. `starter` names who started the run: `operator` for the run form, this API and the CLI, `github` for the webhook, and `agent` for the `workflow_run` tool. A run started before 0.29 has no `starter` key. The request accepts `"surface": "cli"` from the connected CLI and refuses every other value with `400 INVALID_INPUT`. The host supplies the recipient, thread, session key, sender and admitting row. A channel origin can include an opaque `workBindingProof` for the execution binding the host recorded at admission.

## Orchestration and Content MCP Tools

These tools let the agent start work and produce content on the owner's behalf, from a chat turn or from a scheduled job alike — they take no session, channel or caller argument.

| Tool | Parameters | Description |
|------|-----------|-------------|
| `workflow_run` | `definition`, optional `variables` object, optional `project` | Start a registered workflow. Returns the run's ID and its `/workflows/<id>` location. Required-variable validation, declared defaults and the `PROJECT` fallback are the workflow service's, exactly as for the HTTP start route. A project's own definition that fails to load is refused with `definition_load_failed`. |
| `workflow_list` | no arguments | List the workflow catalog with each definition's description, step count and declared variables (required flag and default), so `workflow_run` can be called without a second lookup. An empty catalog is an empty list, not an error. |
| `workflow_status` | `run_id` | Report a run's `status`, `current_step` (the pending approval step, else the step at the current index), `pending_approval` (`step`, `message` cut at 1,000 characters, `requested_at`, and for a gate that names a `revise` step `revision` and `max_revisions`; or `null`) and `last_error`. Read-only and not admin-gated; it never returns the approval's single-use nonce. |
| `workflow_resume` | `run_id` | Resume a paused or approval-held run, approving an ordinary pending approval. Execution-surface holds require person approval. Needs a chat turn from a sender in `governance.admin_senders`; a call from web chat, a scheduled turn or the shared gateway token is refused, and every call is audited (guard `RunApprovalGate`). The sender is the host's record of the turn, never an argument. |
| `workflow_cancel` | `run_id`, optional `feedback` | Cancel a run; at a pending approval this rejects it and records `feedback` as the reason. Same sender rule and audit as `workflow_resume`. |
| `workflow_request_changes` | `run_id`, `feedback` | Send a run waiting at an approval gate back to the gate's `revise` step with `feedback` (required, not blank); the step re-runs with it and the run returns to the gate. Only gates that name a `revise` step offer it, up to `maxRevisions` rounds; `workflow_status` shows the round and the limit. Same sender rule and audit as `workflow_resume`; the audit entry carries `revision n/max`, never the feedback. |
| `schedule_upsert` | `id`, `type` (`prompt` or `task`), exactly one of `schedule` (cron) or `at` (ISO-8601 instant), `prompt` or `task`, optional `delivery`, `model`, `effort` | Create or replace a `scheduling.jobs` entry. Schedule validation and the config write go through the same seam the scheduling API uses, and that seam loads the job into the running scheduler before the tool answers — the result reports `loaded`, not a pending restart. Under `scheduling.mutation.approval: operator` the validated write is parked instead and the result is `{"id", "pending": true, "changeId"}` with no `loaded` key; an operator settles it on the Scheduling page. An `at` job runs once and then removes its own entry. A built-in job id is refused. A `type: shell` entry is file-only: `type` accepts only `prompt` and `task`, and an upsert naming an id a shell entry already holds is refused `invalid_request`. |
| `schedule_list` | no arguments | List configured jobs with their cron expressions, whether the running server loaded them, and whether they are paused. Jobs the runtime registers itself are listed as built-in and cannot be edited through `schedule_upsert`; a configured entry the scheduler does not hold is one it could not compose, and the log says why. A `type: shell` row reports `editable: false` — the kind is file-only. |
| `attach_media` | `path`, optional `caption` | Send a workspace file to the owner as a media attachment. The path must resolve — after symlink resolution — inside the workspace; anything that escapes it is refused and nothing is delivered. The call sends to the owner's active direct-message sessions and skips any DM row with `domains`. The recipient cannot be chosen in the call. |
| `wiki_write` | `slug`, `title`, `body`, `sources`, optional `confidence`, `domains` | Author a wiki page through the same entry point knowledge-inbox ingestion uses, so slug containment, frontmatter emission, provenance, the sources union and the shrink floor all apply. The slug must already be lowercase words joined by hyphens. Writing over a stored page replaces its body; a replacement materially shorter than what is stored is refused. Pass a list of labels to set `domains`, omit it to keep the stored value, or pass an empty list to clear it. A channel reader with `domains` is refused for every slug. |

Every refusal the tool itself makes is a tool-level error (a JSON-RPC success carrying `isError: true`) naming the reason — an invalid cron expression, a path that escapes the workspace, a missing workflow variable. JSON-RPC error codes stay with the dispatch seam's authorization and schema layers: an argument the closed schema does not name is answered with `-32602` before the tool runs.

The run `workflow_run` starts records where the calling turn came from: a chat turn's channel, recipient, thread, session key and sender, `web` for a web-chat turn, `cron` for a scheduled prompt, and `api` for a caller that is not running a turn (the shared gateway token, a named MCP client). The host supplies this from its own record of the turn; the tool accepts no argument for it.

A containerized agent reaches these ten exactly as a host one does. Your own chat turns run as the deployment and
reach all ten on either lane; a task, workflow or logical-agent turn reaches only what its own tool policy names, and
one with no policy reaches none of them. This holds for `workflow_resume`, `workflow_cancel` and `workflow_request_changes` too: no bound agent has
them by default, and a named MCP client has none. Container isolation changes where the turn runs, not what it may call.

## Memory MCP Tools

These tools are available to the agent during conversations. They're served by DartClaw's `/mcp` endpoint, which each harness reaches with a bearer minted for it (a container harness through its own bridge), so they need a running `dartclaw serve`.

| Tool | Parameters | Description |
|------|-----------|-------------|
| `memory_apply` | `expectedRevision`, nonempty `operations` array | Atomically add, revise, merge, or remove curated personal entries. Every operation supplies a unique `correlationId`; revise/merge/remove use entry revisions. |
| `memory_observe` | `text`, `role` (`observation` or `learning`) | Capture non-authoritative observations or bounded runtime learnings. |
| `memory_search` | `query` (required), `limit` (optional integer, 1–50, default 5) | Search canonical memory and sourced knowledge using the configured backend's natural-language query path. Non-integer or out-of-range limits are rejected. Returns ranked results with explicit degraded-layer metadata. |
| `memory_read` | `locator`, or `role` + `topic`; optional `limit` | Read a bounded canonical record or reopen a native wiki, knowledge-graph, or knowledge-inbox locator through its source owner. `role` + `topic` addresses canonical topic-bearing roles only. |

`memory_apply` is personal-memory-only and uses the collection revision returned by canonical reads/search results. A valid changed request commits once; an exact no-op does not advance revision. Results report canonical and derived-index outcomes separately. Removal audit records contain the entry ID, time, host provenance, and the caller's unfiltered verbatim reason. The host never copies entry content into the record, though the caller's reason may independently quote it.

## Temporal Knowledge Graph MCP Tools

The temporal knowledge graph stores source-linked facts with validity windows. It is used for dated recall, timelines, and contradiction pre-screening before new facts are written.

| Tool | Parameters | Description |
|------|-----------|-------------|
| `kg_add` | `entity`, `predicate`, `value`, `valid_from`, `source`, optional `valid_to`, `domains` | Add a source-linked temporal fact with optional domain labels. Returns `status: contradiction` instead of writing when a visible open fact with the same entity and predicate has a different value. |
| `kg_query` | `entity`, optional `predicate`, `as_of`, `include_invalidated` | Query facts valid at `as_of`, or currently valid facts when omitted. Returns `status: no_result` with an empty fact list when nothing matches. |
| `kg_timeline` | `entity`, optional `predicate` | Return the full timeline for an entity, including invalidation metadata. |
| `kg_invalidate` | `id`, `invalidated_at`, `reason` | Close a fact without deleting its history. A reader with `domains` receives the missing-ID result for any fact the row cannot see. |
| `kg_contradictions` | `entity`, `predicate`, `value` | Check whether an incoming fact conflicts with existing open facts. |

Temporal fields must be ISO-8601 dates or timestamps. Date-only values are interpreted as UTC midnight; timestamps must include `Z` or an explicit offset.

With `base_url` set, `context_research` gives wiki and graph citations host-minted URLs bound to the research reader.
`GET /knowledge/source` checks current visibility as that reader. Memory has no link, and evidence cites its external
URL. The host discards URLs from the synthesis reply. [Context Engine Mode](context-engine.md#channel-members)
