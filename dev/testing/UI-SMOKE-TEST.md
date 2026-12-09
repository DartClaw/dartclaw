# UI Smoke Test — DartClaw Web UI

Concrete test cases for the DartClaw web UI. Each test has explicit steps and pass/fail criteria.
Run using the `andthen:visual-validation` skill. `dev/guidelines/VISUAL-VALIDATION-WORKFLOW.md` is the authority for
which browser tool drives each check (§ Tools) and for the screenshot/reporting format.

**Scope**: smoke-only — happy path + known failure modes for every shipped page. **Not exhaustive**:
deeper visual/UX validation lives in feature-specific test plans. Channel pairing flows are out of
scope (separate channel-E2E test suite).

**Last refreshed for**: DartClaw 0.29

---

## Setup

### Recommended path — `plain` testing profile

```bash
bash dev/testing/profiles/plain/run.sh
```

| Setting | Value |
|---|---|
| URL | `http://localhost:3335` (profile sets `port: 3335`) |
| Token | `devtoken0` (`dev/testing/profiles/plain/data/gateway_token`) |
| Auto-auth URL | `http://localhost:3335/?token=devtoken0` |
| Pre-seeded | 1 pinned main session (Agent), 2 scheduled jobs (`daily-summary`, `test-job`), 1 scheduled task (`smoke-test-scheduled-task`), workspace behavior files (`AGENTS.md`, `SOUL.md`, `TOOLS.md`, `USER.md`), guards on |
| Not seeded | tasks, workflow runs, scheduled runs, improvement proposals, projects — the empty runs list, metrics range and improvement inbox are testable (TC-20, TC-33, TC-34); deeper TCs note when seeding is required |
| Channels | all disabled |

### Generic dev server (no profile)

```bash
dart run dartclaw_cli:dartclaw serve --port 3333
```

Default port 3333. The resolved config needs `database.url` (or `database.credential`) pointing at PostgreSQL 14+, or
`serve` refuses to start. The startup banner prints the `?token=` URL only when stderr is a terminal; otherwise run
`dart run dartclaw_cli:dartclaw token show`. Use only when you need a clean install for a TC the seeded profile can't
represent (e.g., truly empty initial state — see TC-04 note).

### Cross-cutting setup

- **Viewports**: desktop 1280px and mobile 375px unless a TC says otherwise.
- **Console errors**: any `error`-level message during a TC fails it, except the expected
  main-document 404 entry in TC-12 and main-document 400 entry in TC-33 step 3. Subresource, script, API, and all
  other errors still fail.
- **Provider badges**: every session/task/channel/workflow surface in the sidebar may render a
  `provider-badge-{claude|codex}` chip after the title — that's expected, not a layout glitch.

---

## Auth & Navigation

### TC-01: Token URL Auto-Authentication
**Steps:**
1. Open `http://localhost:3335/?token=devtoken0` in a fresh browser context (no session cookie)

**Pass:** Redirects to `/sessions/<id>` or empty state; no login form shown
**Fail:** Login form appears requiring manual token entry

---

### TC-02: Login Form Fallback
**Steps:**
1. Open `http://localhost:3335/login`
2. Enter the correct token, click "Sign In ❯"

**Pass:** Redirects to app; session cookie set
**Fail:** "Invalid token" with correct token, or no redirect

---

### TC-03: Login Page Structure
**Steps:**
1. Navigate to `/login`

**Pass:**
- CRT mascot and `DartClaw` wordmark
- Card with visible border/shadow
- Token input (type=password), "Remember this device" checkbox, "Sign In ❯" button
- Footer hint with the `<code>`-styled `dartclaw token show` retrieval command

**Fail:** Missing any of the above; hard-coded colors instead of tokens

---

## Sidebar Anatomy

### TC-04: Sidebar Sections (cross-cutting reference)
**Steps:**
1. Authenticate; observe the sidebar at desktop 1280px

**Pass — sections appear in this order, with sections silently omitted when empty:**
1. **Rail controls** — `Search` and a `New chat` icon button
2. **Work** (`Work` label, whenever Runs or Workflows is registered) — `Runs`, `Workflows`, `Waiting on you`,
   `Improvements`; see TC-32
3. **Pinned** (`Pinned` label) — single `Agent` entry linking to the main session
4. **Channels** (only if any channel is enabled) — `DMs` and/or `Groups` subsections
5. **Chats** — general chat rows or "No chats yet" placeholder when empty
6. **Archived** (collapsible within Chats — only if any archived chats exist)
7. **Projects** (only if a registered project or a conversation bound to one exists) — project entries and their conversations, after Chats
8. **System** disclosure (always — fixed at the rail bottom; see TC-17 for full enumeration)

**Fail:** sections render in wrong order; Work group missing or below the chats; rail new-chat control lacks the
`New chat` accessible name; `Pinned` section missing when a main session exists; project controls appear without
registered projects; System disclosure absent or permanently expanded

**Note:** The sidebar's exact content depends on configuration — Channels needs an enabled channel;
Pinned needs a main session. The plain profile shows: rail controls + Work + Pinned + Chats + System.

---

## Core Pages

### TC-05: Empty Chat Initial State
**Steps:**
1. Plain profile: navigate to `/` and click `Agent` in Pinned (main session has no exchanges yet),
   OR start with a fresh data dir for a true zero-session state

**Pass:**
- Sidebar visible at desktop with sections per TC-04
- Chat area: centered prompt hero with mascot, "Ready when you are" heading, and current chat/provider subtext
- Input fixed at bottom; Send button disabled while textarea is empty
- Mobile (375px): hamburger visible, sidebar hidden behind it

**Fail:** No system nav in sidebar; prompt hero or mascot missing; sidebar visible at mobile

---

### TC-06: Chat Page — Layout & Topbar
**Steps:**
1. Open Agent in Pinned, then open a user-created chat at `/sessions/<id>`

**Pass:**
- Agent keeps its fixed general identity and static title; the user-created chat has an editable title input
- **More actions** in the conversation topbar opens a menu with **Session info** linking to `/sessions/<id>/info`, **Reset conversation**, and **Toggle theme**
- Sidebar marks the active conversation (Pinned/Agent stays highlighted for the main session)
- No console errors

**Fail:** More actions or its session actions missing; no active state on the session; broken topbar

---

### TC-07: Chat Page — Messages
**Steps:**
1. Open a session with at least one user + assistant exchange (send one if needed)

**Pass:**
- User: `.msg-user`, "You" role label
- Assistant: `.msg-assistant`, "Assistant" role label, markdown rendered
- Messages scroll; input fixed at bottom; no horizontal overflow at any viewport
- Send button enabled when textarea has content

**Fail:** Messages unstyled; markdown not rendered; layout broken at mobile

---

### TC-07A: Chat Page — Rich Composer
**Steps:**
1. Open a session at `/sessions/<id>`
2. Focus the composer
3. Type `@`, then dismiss the reference palette
4. Drag or paste a small text file into the composer
5. Start a send, then observe the streaming state
6. Open a conversation with more than 200 messages through a `?message=<id>` deep link, then load an earlier page
7. Open a retained tool disclosure, select text in its output, switch conversations, return, and reload
8. Inspect a live runtime approval and an approval retained after its provider turn ended
9. Copy a whole message, retry a failed attempt, and create edit-and-continue and fork branches
10. Repeat the history actions at 375px, 768px, and 1440px in light and dark themes with reduced motion

**Pass:**
- Composer renders as the rich shell, not a plain textarea-only form
- Reference palette opens with selectable context rows and dismisses cleanly
- Attachment chip appears with filename/status and can be removed before send
- Send/stop control switches state during streaming without layout shift
- No horizontal overflow or iOS-scale input at mobile width
- History is fetched and rendered in bounded windows; the deep-linked message is focused and an unavailable target is
  named instead of silently jumping to the newest message
- Paging, switching, SSE refresh, and reload preserve the visible anchor, open disclosure, selection, and focused action;
  new off-screen activity exposes one labelled jump-to-latest control
- Tool arguments, partial or terminal results, elapsed time, truncation, failure, and cancellation stay grouped under a
  native keyboard-operable disclosure after reload
- Only an exact live provider request exposes approval buttons. Expired, restarted, unsupported, revoked, or hard-guard
  states are labelled unavailable or blocked and cannot forward an approval
- Copy uses the whole stored message. Retry, edit-and-continue, and fork name that external effects are not rolled back,
  preserve the source history, and link to one new attempt or destination under repeated activation
- Message, tool, approval, and recovery controls remain at least 44×44 CSS px, keyboard reachable, visibly focused, and
  free of horizontal overflow at every tested viewport and theme

**Fail:** Palette inaccessible by keyboard; chips missing or stuck; send/stop state ambiguous; history loses its anchor or
selection; unavailable approvals stay actionable; recovery duplicates work; controls or content overflow on mobile

---

### TC-08: Health Dashboard
**Steps:**
1. Navigate to `/health-dashboard`

**Pass:**
- Hero: `System health` eyebrow with a status headline (`All systems luminous`, `Running degraded`, or `Attention needed`)
- KPI row: UPTIME, SESSIONS, TASK ARTIFACTS
- Status card: health badge with `Version` and `Worker` rows; the Storage service card reports Database and Sessions storage, with optional Pub/Sub status when configured
- Guard Activity table renders (rows or `No guard events recorded yet`); expandable rows for entries with detail
- SYSTEM nav: **Health (active)** highlighted
- No console errors

**Fail:** Missing service card; audit table broken; unstyled badges

---

### TC-09: Settings Page
**Steps:**
1. Navigate to `/settings`

**Pass:**
- Tabbed editor with sections including: Agent, Workflows, Server, Sessions, Memory, Context,
  Scheduling, Channels, Providers, Security
- Channel cards visible for WhatsApp, Signal, Google Chat (each links to `/settings/channels/<type>`)
- Security card lists active guards
- Providers section shows configured harnesses (Claude/Codex) with status
- SYSTEM nav: **Settings (active)**

**Fail:** Missing cards; broken channel-detail links; Providers absent

---

### TC-10: Scheduling Page
**Steps:**
1. Navigate to `/scheduling`
2. At 375px, scroll the jobs table horizontally

**Pass:**
- Heartbeat card: pulse icon (animated green when active; static grey when disabled)
- Status badge: "Active" or "Disabled"
- Scheduled Jobs table lists the plain profile's 2 seeded jobs beside `SYSTEM`-badged built-in rows (always at least
  credential health); Scheduled Tasks lists the seeded `Smoke-test fixture (does not run)`
- Mobile: a **visible fade gradient** appears at the right edge of the scroll container — verify
  in browser, not just in CSS source (see VISUAL-VALIDATION-WORKFLOW.md "CSS presence ≠ correct rendering")
- SYSTEM nav: **Scheduling (active)**

**Fail:** No pulse when active; fade gradient invisible at mobile; nav not active

---

### TC-11: Session Info Page
**Steps:**
1. Open a session, click **More actions** in the topbar, then **Session info** (verify discoverability — do NOT type the URL)

**Pass:**
- Lands on `/sessions/<id>/info`
- Title and UUID shown; UUID truncated with ellipsis when long
- Token grid: Input / Output / Total (or "–" for sessions with no completed turns); Codex sessions label the first card `Input (fresh)`
- Session details show the owner, context, execution directory, provider and next-turn settings
- "← Back to Chat" link in topbar
- No console errors

**Fail:** Session info missing from More actions; UUID overflows; page unstyled

---

### TC-12: Styled 404 Page
**Steps:**
1. Navigate to `/nonexistent-page`

**Pass:**
- Main-document response status is `404`
- Themed page (NOT plain text "Route not found")
- Large `404` in `--fg-overlay`
- "Page Not Found" heading in `--fg`
- "← Back to Home" navigates to `/`
- Catppuccin tokens active (`--bg-base` matches current theme)

**Fail:** Plain text fallback; no styling; no back link

---

## Interactions

### TC-13: Theme Toggle
**Steps:**
1. On a conversation, open **More actions** and click **Toggle theme**
2. Reload the page
3. Reopen **More actions** and toggle back

**Pass:**
- Switches between Catppuccin Mocha (dark) and Latte (light) immediately
- All surfaces update (sidebar, topbar, messages, inputs)
- **No FOUC on reload** — theme applies before paint
- `<html data-theme="light">` in light mode; `localStorage.getItem('dartclaw-theme') === 'light'`

**Fail:** Flash of dark theme before light applies; theme not persisting; partial surface updates

---

### TC-14: Mobile Sidebar
**Steps:**
1. Resize to 375px
2. Click hamburger (☰)
3. Click × or backdrop

**Pass:**
- Sidebar hidden behind hamburger; opens as full-height overlay with semi-transparent backdrop
- All sidebar sections (per TC-04) render in the overlay, the Work group included, and each Work entry is at least
  44px tall
- Visible × in the drawer closes the overlay; backdrop click closes the overlay
- No layout shift in underlying content while overlay is open

**Fail:** Sidebar visible at mobile without opening; overlay missing backdrop; × not working

---

### TC-15: Session Rename
**Steps:**
1. Click session title in topbar; clear it; type "Renamed Session"; press Enter
2. Check sidebar and browser tab
3. Reload

**Pass:**
- Sidebar item updates immediately (no reload)
- Browser tab title updates to `"Renamed Session - DartClaw"` immediately
- After reload: title persists

**Fail:** Sidebar stale; tab title stale; rename not persisting

---

### TC-16: New Chat
**Steps:**
1. From an established chat, activate the rail or topbar **New chat** control and note the new chat ID and Chats count
2. After navigation settles, activate **New chat** again
3. Return to the established chat, activate **New chat**, and confirm the noted draft reopens
4. Send a message in that draft; after it becomes an established chat, activate **New chat** again
5. Confirm the new draft composer has focus without clicking it; established-chat composers do not autofocus

**Pass:**
- The first activation creates one draft and navigates to `/sessions/<new-id>`
- Sequential activation on that draft does not navigate, reload, or increase the Chats count
- Activation elsewhere reuses the same untouched draft, including across rapid or concurrent activation
- Once the draft contains a message, the next activation creates exactly one fresh draft
- New session at top of `Chats` list
- Empty chat state in main area; topbar input and chat row show "Untitled draft"
- New-chat composer receives focus; established-chat composer does not
- **More actions** menu includes **Session info** for the new session

**Fail:** Blank chats accumulate; current draft reloads; wrong draft reopens; session missing from sidebar; focus behavior wrong; Session info missing on a new session

---

### TC-17: System Navigation (Cross-Page)
**Steps:**
1. From any page, activate the bottom-left **System** disclosure
2. Walk through every System nav link in order, reopening the disclosure after each navigation
3. Confirm each lands on the correct page, its nav item is highlighted, and the collapsed trigger names it
4. Include a chat → dashboard → chat round trip and watch the browser's right edge during each entry transition

**Pass — full SYSTEM nav (registration order, conditional items in italic):**
Health → Settings → *Memory* → Knowledge → *Scheduling* → *Projects*

Runs, Workflows, Waiting on you and Improvements are the rail's **Work** group (TC-32), between Search and the project
scope, not System items. Neither Tasks nor Workflows appears in the System menu.

Timeline is nested under Knowledge: Knowledge → `/knowledge`, then its Timeline tab → `/knowledge/timeline`.
It does not render as a separate SYSTEM nav item.

Conditional items appear when:
- Memory — an operational feature is configured: an enabled WhatsApp, Signal or Google Chat channel, Google Chat
  Pub/Sub, container isolation, or a scheduled task
- Scheduling — heartbeat, a job, or a scheduled task is configured
- Projects — `projectService` is configured (any number of projects)

Plain profile typically shows all 6. The closed trigger reads `System` on chat pages and `System · <active page>` on a
System page. The popup opens above the footer and does not cover Extensions when that region exists.

The browser root stays exactly viewport-sized throughout the transition: no transient root scrollbar or horizontal
layout jump. Long dashboards continue to scroll inside `#main-content`.

**Fail:** Any link missing when its service is configured; wrong page loads; active state not updated; root scrollbar or
layout-width jump appears during navigation; dashboard content no longer scrolls internally

---

## Error & Edge Cases

### TC-18: Guard Block Message
**Prerequisite:** A session message rendered as a guard block (content begins `[Blocked by guard: …]`).
**Creating test data:** Trigger a blocked shell command, or append an assistant message with that
content to the session's `<data-dir>/sessions/<id>/messages.ndjson` (messages are not stored in PostgreSQL).

**Steps:**
1. Open the session

**Pass:**
- Message renders as `.msg-guard-block` (not plain assistant text)
- 🛡 icon, "GUARD BLOCKED" label in red uppercase, reason text below
- Red left-border, red-tinted background

**Fail:** Renders as plain assistant text

---

### TC-19: Turn Failed Message
**Prerequisite:** A session with content `[Turn failed]` or `[Turn failed: reason]`.
**Creating test data:** Kill the server mid-turn, insert a synthetic assistant message, or use the automated crash-recovery smoke path as the behavioral proof before doing this visual check.

**Steps:**
1. Open the session

**Pass:**
- Renders as `.msg-turn-failed` (not plain assistant text)
- ⚠ icon, "TURN FAILED" label in amber uppercase, optional detail below

**Fail:** Indistinguishable from a successful assistant message

**Automated proof:** `dart test --run-skipped -t integration packages/dartclaw_runtime/test/integration/crash_recovery_smoke_test.dart` verifies orphaned turn cleanup across a real restart boundary and asserts the recovered session renders `.msg-turn-failed`.

---

## Runs, Tasks & Memory

### TC-20: Runs List
**Steps:**
1. Navigate to `/tasks`
2. On the runs list it lands on, observe the page before any task exists
3. Click **New task** in the page header, then **Cancel**
4. Repeat steps 1–2 at 375px

**Pass:**
- `/tasks` lands on `/runs`, with **Runs** marked in the rail's Work group; the topbar reads `Runs`
- Page header carries **New task** and **Run workflow** (links to `/workflows`); a **List** | **Metrics** tab bar sits
  below it with **List** current
- Empty state: `No runs yet` with `Tasks, workflow runs and scheduled runs show up here.` and a **New task** action;
  no status chips, background toggle or table render while no run exists
- The **New Task** dialog holds the single-task form with Cancel and Create Task, and no Workflow tab; Cancel closes
  it
- Mobile: header actions and tabs wrap without horizontal overflow
- No console errors

**Fail:** `/tasks` renders a page of its own; an empty table or filter bar instead of the empty state; tab bar
missing; dialog missing or tabbed; console errors

**Note:** Run this case before TC-21, which creates the first task. A scheduled job fired by the running server
(the seeded jobs run at 09:00) adds a background run; the list then shows the toolbar with `0 runs` and the
`Only background runs so far.` row instead of the empty state, which also passes.

---

### TC-21: Task Detail Progression *(requires a task to start)*
**Steps:**
1. Plain profile: create a draft task with **Run in an isolated git worktree** (under **Advanced** in the New Task
   dialog) off, then open it at `/tasks/<id>`; tasks requesting worktrees require a registered, ready Git project, while
   tasks declared with the `restricted` profile have no workspace mount
2. Click **Start Task** (or equivalent transition); do not manually reload afterwards

**Pass:**
- Draft state shows the start action; queued/running state takes over without reload
- Once a session is attached, the embedded task session shows at least the initial user prompt
- For tasks created with **Run in an isolated git worktree** on (`needsWorktree: true`): timeline / diff sections render after the first events
- No console errors

**Fail:** Page stale after start; manual reload required to see new state

---

### TC-22: Memory Dashboard
**Steps:**
1. Navigate to `/memory`
2. Switch between memory file tabs
3. Toggle Raw / Rendered

**Pass:**
- Overview, pruning, search/index, memory files, and daily logs sections render
- File tabs swap content without a full page reload
- Raw/Rendered toggle updates the loaded preview
- SYSTEM nav: **Memory (active)**

**Fail:** Missing sections; broken tab loading; console errors

---

### TC-23: Memory Dashboard — Prune Action
**Steps:**
1. On `/memory`, click "Prune Now"
2. Confirm in the shared confirmation dialog

**Pass:** A toast reports the archived and de-duplicated counts; overview metrics + pruner history refresh
immediately after success (not on the next 30s poll)
**Fail:** No confirmation dialog or outcome toast; metrics stale after a successful prune; control stuck disabled

---

### TC-24: Scheduling — Job CRUD
**Steps:**
1. On `/scheduling`, click "Add Job"; fill name, schedule (`0 9 * * *`), prompt, delivery
2. Save; then Edit, change schedule, Update; then Delete, confirm

**Pass:**
- Cron preview renders human-readable description
- Job appears in table after save (HTMX swap, no full reload)
- Edit pre-populates fields; name field disabled in edit mode
- Delete uses an inline confirmation row
- Job names containing `"` `'` `<` `&` render safely in the confirmation
- **Run now** on a newly saved valid job succeeds: a success toast `Job '<name>' started` and a refreshed jobs table,
  never the error toast `Job "<name>" is not present in the running scheduler…` (the write reaches the running
  scheduler before the response; the row itself is built from config and reads `active` either way)
- Successful job mutations update the table without a reload or a restart banner

**Fail:** Form doesn't open; cron preview missing; raw HTML in confirmation; layout breaks on special chars

---

### TC-25: Restart Banner
**Steps:**
1. Change a restart-requiring setting (e.g., server port) on `/settings`
2. Observe the banner; click Dismiss; reload

**Pass:**
- Warning-tone banner (`Pending changes require restart:`) lists changed fields with **Restart Now** + **Dismiss** buttons
- Dismiss hides banner for the current page session only
- Banner reappears after reload while restart is still pending

**Fail:** No banner on restart-pending change; dismiss permanently hides the banner

---

## Workflows, Projects

### TC-26: Workflows List
**Steps:**
1. Navigate to `/workflows`

**Pass:**
- No run list, status tabs or workflow filter: runs are on the runs list (`/runs`)
- Workflow definition browser: per-card **Run** disclosure opening a launch form with variable inputs and a **Launch**
  button (validation shown inline when a required variable is empty)
- Work group: **Workflows (active)**

**Fail:** Definition browser missing; launch form has no validation; nav not active

---

### TC-27: Workflow Run Detail *(requires a launched run)*
**Steps:**
1. Launch any workflow definition with valid inputs (or open an existing run)
2. Open `/workflows/<runId>`

**Pass:**
- Identity card (Definition, Run ID) and metric cards including Status and Started
- Top-level progress bar
- Action buttons reflect run state (Pause/Resume/Cancel; Approve/Reject during an approval hold)
- Vertical step pipeline with connectors; clicking a step lazily loads
  `/workflows/<runId>/steps/<N>` — session messages, artifacts, context I/O, token metrics
- Shared context viewer renders without errors

**Fail:** Step expansion does a full page reload; missing approval controls during hold; broken pipeline

---

### TC-28: Workflow Approval Pause UX *(requires a workflow with an approval step)*
**Steps:**
1. Launch a workflow that hits an approval step; observe the run detail page

**Pass:**
- Pause banner reads "Approval request: Step "<name>" needs a decision…"; the expanded approval step shows "Waiting
  for approval" with the approval message
- Approve and Reject buttons render beside a feedback field; Reject prompts a confirm via `hx-confirm` and stores
  the field's text, when given, as the gate row's reason (`dartclaw feedback list --run <id>`)
- After Approve, run resumes; after Reject, run cancels — both update without a full reload

**Fail:** Approval message missing; buttons absent; reject lacks confirm; manual reload required

---

### TC-29: Projects List
**Steps:**
1. Navigate to `/projects`

**Pass:**
- The implicit local project (`Local` badge, status badge, no URL) is listed only when `serve` runs from a working
  directory outside its data directory; `plain` runs from its data directory, so with no registered project it shows
  the styled "No projects registered" empty state. Registered projects add rows showing display name, URL, status badge
- **Add Project** opens the add-project dialog
- **Fetch** on every row; **Edit** and **Remove** on runtime-registered projects
- SYSTEM nav: **Projects (active)**

**Fail:** Empty state shows raw HTML or unstyled; nav not active

---

### TC-30: Retired — Canvas Admin

**N/A:** Canvas Admin was removed in v0.23. The ID remains reserved so later case references stay stable.

---

### TC-31: Channel Detail (Unpaired State)
**Steps:**
1. From `/settings`, open the Channels tab and click **Configure** on the WhatsApp / Signal / Google Chat channel card

**Pass:**
- Loads `/settings/channels/<type>`
- When channel is disabled in config (plain profile): page renders in unpaired/disabled state with an info banner naming
  the key to set (e.g., `Set channels.whatsapp.enabled: true in dartclaw.yaml and restart DartClaw…`), a
  `Channel settings` link, and for WhatsApp/Signal a `Pairing / Registration` link to `/whatsapp/pairing` or
  `/signal/pairing`
- Group access defaults to `disabled`, so the mention section carries the `channel-mention-disabled` class
- "← Settings" link in topbar returns to settings (labelled with the destination, not "Back")

**Fail:** Plain HTML stub or 500 error in unpaired state; broken back link

**Known defect:** the page renders the WhatsApp/Signal `Pairing / Registration` link whenever it is shown, but
`/whatsapp` and `/signal` are mounted only when that channel is enabled, so in the plain profile the link reaches the
styled 404. Record it; it does not fail this case.

---

## Work

### TC-32: Work Navigation
**Steps:**
1. From a chat page, observe the rail's Work group at 1280px
2. Click each Work entry in turn: **Runs**, **Workflows**, **Waiting on you**, **Improvements**
3. On `/runs`, click the **Waiting on you** status chip, then **All**
4. At 375px, open the drawer and repeat step 2 for **Runs**

**Pass:**
- `Work` label above four entries in this order: **Runs** → `/runs`, **Workflows** → `/workflows`, **Waiting on you** →
  `/runs?status=waiting`, **Improvements** → `/improvements`
- On a chat page no Work entry is marked; on each Work page exactly one entry is marked active with
  `aria-current="page"`. **Waiting on you** is marked on `/runs?status=waiting`, **Runs** on `/runs` and
  `/runs/metrics`
- Step 3 moves the marking between **Runs** and **Waiting on you** without a full page load
- The Waiting on you count badge is hidden while nothing waits (plain before TC-21); otherwise it equals the Waiting on
  you chip count on `/runs`
- Each navigation swaps `#main-content` in place; the System disclosure stays closed and contains none of these entries
- Mobile: every Work entry is at least 44px tall in the drawer
- No console errors

**Fail:** an entry missing, out of order or linking elsewhere; two entries marked at once; a badge reading `0`;
Work entries inside the System menu; full page reload on navigation

---

### TC-33: Run Metrics
**Steps:**
1. On `/runs`, click the **Metrics** tab
2. Load `/runs/metrics?range=custom&from=2020-01-01&to=2020-01-31`
3. Load `/runs/metrics?range=custom&from=2020-01-31&to=2020-01-01`
4. Click **Last 30 days**; if the range holds a run (TC-21's task), read the totals cards
5. Repeat steps 1–2 at 375px

**Pass:**
- Lands on `/runs/metrics`; topbar reads `Runs`, the tab bar marks **Metrics** current, and the rail marks **Runs**
- Filter bar: range chips `Last 7 days`, `Last 30 days` (pressed by default), `Last 90 days`, `Custom`; `All projects`
  and `All kinds` selects; a count line reading `<n> runs · <span>`
- Step 2: the `Custom` chip is pressed, From/To date inputs and **Apply** show, the count line reads `0 runs · …`, and
  the empty state reads `No runs in this range` with `Widen the range or clear the project and kind filters.` and a
  **Last 90 days** action that loads that preset
- Step 3: status `400` with a warning banner carrying a `400` badge and `From must not be after To.`; the filters
  stay usable
- Step 4, when a run is in range: three totals cards, `Human interventions`, `Start → accepted` and `Tokens`, each
  with its definition text under the value, above the per-run table; the Tokens card's `Estimated USD:` line reads
  `n/a` while no run in range has turns, and `not reported` when runs have turns but no session cost. With no run in range the step-2 empty state shows and the
  definitions are not judged
- Mobile: chips, selects and date inputs wrap without horizontal overflow
- No console errors other than step 3's main-document 400

**Fail:** no tab bar or Metrics not current; empty range renders an empty table or zero cards instead of the empty
state; a reversed range returns `200` or a 500; definitions missing from a card when rows exist; console errors

---

### TC-34: Improvement Inbox
**Steps:**
1. Click **Improvements** in the rail's Work group
2. Click the **Resolved** tab
3. Click **Run the improvement workflow**
4. Repeat step 1 at 375px

**Pass:**
- Lands on `/improvements`; topbar reads `Improvements` and the rail marks **Improvements**
- Approval-rate strip reads `–`, `Approval rate` and `No resolved proposals yet`, with an empty meter
- Tabs read `Needs review (0)` and `Resolved (0)`, with Needs review current
- Empty state on both tabs: `No proposals yet` with `The improvement workflow raises a proposal when the same
  correction shows up in 3 separate runs.` and a **Run the improvement workflow** action
- Step 2 swaps the tab in place and updates the URL to `?tab=resolved`
- Step 3 loads `/workflows` with **Workflows** marked in the Work group
- No GitHub warning banner and no PR refresh note; mobile shows strip, tabs and empty state without horizontal
  overflow
- No console errors

**Fail:** page missing or unstyled; tab counts wrong; empty state missing its action or the action leads elsewhere
than `/workflows`; console errors

---

## Regression Checks

Previously fixed issues. Flag immediately if any regress.

| ID | Issue | Quick Check |
|----|-------|------------|
| R-01 | Sidebar visible at mobile | At 375px, sidebar hidden behind hamburger |
| R-02 | FOUC on light theme reload | Reload in light mode — no dark flash |
| R-03 | 404 plain text | `/nonexistent` shows the styled page |
| R-04 | Token URL shows login form | `/?token=<valid>` auto-authenticates |
| R-05 | No SYSTEM nav in chat sidebar | Chat-page sidebar carries the SYSTEM nav (TC-17) |
| R-06 | Missing session-info action | Chat topbar's More actions menu carries the Session info link |
| R-07 | Tab title stale after rename | `document.title` updates immediately on rename |
| R-08 | SYSTEM nav incomplete | Every configured system page appears in nav (TC-17) |
| R-09 | Scheduling table fade missing at mobile | Right-edge fade gradient visually present at 375px |
| R-10 | Sidebar new-chat control mislabelled | Rail icon button has accessible name `New chat` |
| R-11 | Pinned section missing | Main Agent session always rendered under Pinned, not buried in Chats |
| R-12 | Workflow step expansion full-page reload | Step row expansion is HTMX-driven, no full reload |
| R-13 | External runtime dependency returns | Embedded fallback serves fully offline — run § R-13 protocol below |
| R-14 | Workflow run identity truncates | At 320px, a real UUID wraps and remains fully readable without horizontal overflow |

### R-13 protocol

Every runtime dependency (htmx, marked, JetBrains Mono) is vendored and served same-origin. A re-introduced CDN
reference degrades silently — the UI still renders, just in system monospace — so this check runs against the release
binary's embedded fallback with the network cut, not against a dev server.

1. `bash dev/tools/build.sh`, then resolve `BIN="$PWD/build/bin/dartclaw"` as an absolute path.
2. Create a temporary directory outside the checkout and copy the visual seed into it:
   `R13_DATA="$(mktemp -d)" && cp -R dev/testing/profiles/visual/data/. "$R13_DATA"`.
3. With `DARTCLAW_POSTGRES_URL` set to a dedicated PostgreSQL 14+ database (the copied YAML reads
   `database.url: ${DARTCLAW_POSTGRES_URL}`), launch
   `(cd "$R13_DATA" && "$BIN" --config "$R13_DATA/dartclaw.yaml" serve --data-dir "$R13_DATA" --port 3338)`.
   The launched process arguments must contain `--port 3338` and must contain neither `--dev` nor `--source-dir`, so
   source-tree assets cannot satisfy the check. Confirm with `ps -o args= -p <pid>`.
4. Start the browser with every non-`localhost` origin unreachable, e.g. Chromium with
   `--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost"`. Block uniformly rather than per-domain, so a future
   CDN host nobody predicted is blocked too.
5. Load `/`, navigate to `/runs` through an `hx-get` interaction, and open the seeded chat session.
6. For each weight 400, 500 and 600, evaluate `document.fonts.load('<weight> 16px "JetBrains Mono"', 'DartClaw 0123')`
   and the same call with latin-ext text `'Pchnąć w tę łódź jeża'`. Each must resolve to a **non-empty** array whose
   matching `FontFace` entries report `status === 'loaded'`, `family === 'JetBrains Mono'` and the requested weight.
   `document.fonts.check(...)` may supplement this but cannot replace it — it returns `true` for a system fallback.
7. Confirm the network log records same-origin `200` loads for `htmx.min.js`, `marked.min.js` and both `font/woff2`
   subsets, that the `hx-get` swapped `#main-content` without a full page load, that the seeded assistant message
   rendered as HTML rather than literal `**markdown**`, that **zero** requests went to a non-`localhost` origin, and
   that the console recorded no `error`-level entries.
8. Confirm the preloaded font is actually consumed: `jetbrains-mono-latin.woff2` appears **once** in the network log,
   and no "preloaded using link preload but not used" warning is logged. A preload missing its `crossorigin`
   attribute fetches the font twice and only warns, so neither a `200` nor a clean error log would catch it.
9. Confirm the weight axis really renders. The subsets are variable fonts, so all three weights come from one file
   and a broken axis would still report three loaded `FontFace`s at the right descriptors. Draw the same glyphs to a
   canvas at weight 400 and at 600 and require materially more ink at 600 (~1.2x opaque pixels); equal ink means the
   weights collapsed. Monospace advance width is weight-invariant, so width comparison cannot substitute.

### R-14 protocol

1. Seed a workflow run whose ID is a real UUID, such as `123e4567-e89b-12d3-a456-426614174000`, and open its detail
   page from the plain profile.
2. Set the viewport to exactly 320px wide.
3. Confirm the identity card displays the complete UUID, the code element wraps to multiple lines, and
   `document.documentElement.scrollWidth <= document.documentElement.clientWidth`.
4. Capture the 320px screenshot and confirm no console errors.

---

## Environment Health Check

Before reporting smoke-test results, confirm the test environment is sound:

- `lsof -ti:3335` returns a PID
- `curl -s http://localhost:3335/health` returns `200`
- The auth token works: `curl -s -L -b /tmp/dc-jar -c /tmp/dc-jar "http://localhost:3335/?token=devtoken0"` returns the app, not the login page (auto-auth sets the `dart_session` cookie; there is no `dartclaw-token` cookie)
- No `error`-level entries in `list_console_messages` immediately after first authenticated load
