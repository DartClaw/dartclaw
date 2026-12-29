# Wireframe Page Inventory

The 0.27 entries below distinguish implementation evidence from release qualification. `IMPLEMENTED; VISUAL PENDING`
means the production route/template/controller and focused contracts exist, while the retained real-browser comparison
has not run. Physical iOS/Android and screen-reader rows remain pending regardless of desktop or emulated coverage.

The FR12 general/project pages below supersede project/navigation semantics in older chat wireframes. Their separate
wireframe validation does not establish implemented product behavior or release readiness.

## 0.8 Task Orchestrator and Google Chat

### Pages to Wireframe
1. `tasks-dashboard.html` - `/tasks` dashboard with filters, running task cards, task table, and embedded agent overview
2. `tasks-empty.html` - `/tasks` empty state when no tasks exist yet
3. `review-queue.html` - `/tasks?status=review` triage inbox with review-only task list
4. `new-task.html` - task creation form with conditional type-specific fields
5. `task-detail-writing.html` - `/tasks/<id>` detail view for writing and research artifacts
6. `task-detail-coding.html` - `/tasks/<id>` detail view for coding diffs, worktree metadata, and merge review
7. `scheduling-task-jobs.html` - `/scheduling` state showing scheduled job type `task`
8. `google-chat-channel-detail.html` - `/settings/channels/google_chat` channel detail page for Google Chat config

## Total: 8 wireframes required

### Completion
- [x] `tasks-dashboard.html`
- [x] `tasks-empty.html`
- [x] `review-queue.html`
- [x] `new-task.html`
- [x] `task-detail-writing.html`
- [x] `task-detail-coding.html`
- [x] `scheduling-task-jobs.html`
- [x] `google-chat-channel-detail.html`

Unified inventory of all DartClaw wireframes. Replaces per-version inventories.

| Filename | Version | Route(s) | Coverage | Last Validated | Known Gaps | Status |
|----------|---------|----------|----------|----------------|------------|--------|
| general-chat.html | 0.27 FR12 | `/sessions/<id>` (general) | Agent and ordinary chats, with and without configured projects; connected project navigation; general New chat | 2026-09-25 source review; earlier 4-viewport evidence in general-project-chat-validation.md | Revised layout needs visual recheck; browser blocked local file access. Afterglow and chat-shell-target retain style/density authority; implementation pending | VISUAL RECHECK PENDING |
| project-chat.html | 0.27 FR12 | `/sessions/<id>` (project) | Named-project entry, general/project moves, pending-work/reference/stale refusals and unavailable recovery | 2026-09-25 source review; earlier 4-viewport evidence in general-project-chat-validation.md | Revised layout needs visual recheck; browser blocked local file access. Implementation pending; legacy transition UI excluded by FR12/P6 | VISUAL RECHECK PENDING |
| auth-login.html | 0.2 | `/login` | ~95% | 2026-02-25 | None | IMPLEMENTED |
| main-chat.html | MVP/0.27 | `/sessions/<id>` | Durable conversation, bounded history, effective context, current search, queue/steer/stop, ordinary export | 2026-09-14 (static/focused) | Joined browser and visual comparison pending | IMPLEMENTED; VISUAL PENDING |
| empty-app.html | MVP | `/` (no sessions) | ~95% | 2026-03-06 | Sidebar labels aligned to `Workspace` / `Agent` | IMPLEMENTED |
| new-session.html | MVP/0.27 | `/sessions/<id>` (new) | Empty conversation, autofocus, draft recovery, temporary-conversation creation | 2026-09-14 (static/focused) | Actual browser focus and device keyboard pending | IMPLEMENTED; VISUAL PENDING |
| streaming.html | MVP/0.27 | `/sessions/<id>` (streaming) | Live response, editable composer, Queue/Steer/Stop, disconnect recovery, jump-to-latest | 2026-09-14 (static/focused) | Joined browser timing, multi-viewer, and visual comparison pending | IMPLEMENTED; VISUAL PENDING |
| session-rename.html | MVP | `/sessions/<id>` (rename) | ~95% | 2026-03-06 | Sidebar labels aligned to `Workspace` / `Agent` | IMPLEMENTED |
| error-states.html | MVP/0.27 | `/sessions/<id>` (errors) | Stream recovery, worker interruption, failed attempts, stale mutations, load/search failure | 2026-09-14 (static/focused) | Actual-browser outage and restart sequence pending | IMPLEMENTED; VISUAL PENDING |
| light-theme.html | MVP/0.27 | any page (light theme) | Conversation, inbox, dialogs, palette and temporary states | 2026-09-14 (static/focused) | Retained theme comparison pending | IMPLEMENTED; VISUAL PENDING |
| responsive-mobile.html | MVP/0.27 | any page (<768px) | Off-canvas inbox, focus trap, composer controls, dialogs and settled tail | 2026-09-14 (static/focused) | Physical iOS/Android keyboard, safe-area, paste and screen-reader evidence pending | IMPLEMENTED; DEVICE/VISUAL PENDING |
| responsive-sidebar.html | MVP/0.27 | any page (sidebar open) | Resizable desktop sidebar and focus-contained mobile drawer | 2026-09-14 (static/focused) | Actual pointer/touch/keyboard resize and visual comparison pending | IMPLEMENTED; VISUAL PENDING |
| guard-block-chat.html | 0.5 | `/sessions/<id>` (guard blocks) | ~95% | 2026-03-06 | Sidebar labels aligned to `Workspace` / `Agent` | IMPLEMENTED |
| search-agent-chat.html | 0.2 | `/sessions/<id>` (search delegation) | ~90% | 2026-03-06 | Sidebar labels aligned to `Workspace` / `Agent` | IMPLEMENTED |
| session-info-panel.html | 0.5 | `/sessions/<id>/info` | ~85% | 2026-03-06 | Standalone page, not overlay | IMPLEMENTED |
| health-dashboard.html | 0.6 | `/health-dashboard` | ~95% | 2026-03-05 | Guard audit detail moved into expandable rows | IMPLEMENTED |
| scheduling-status.html | 0.6 | `/scheduling` | ~95% | 2026-03-06 | Unified sidebar now canonical | IMPLEMENTED |
| scheduling-task-jobs.html | 0.8 | `/scheduling` (task job state) | NEW | 2026-03-09 | Static data only; focuses on job type `task` extension | IMPLEMENTED |
| settings-page.html | 0.6 | `/settings` | ~95% | 2026-03-09 | Static mock shows connected-state Configure links; live channel detail pages now surface pairing-needed state instead of redirecting away | IMPLEMENTED |
| memory-dashboard.html | 0.6 | `/memory` | ~95% | 2026-03-06 | Unified sidebar now canonical | IMPLEMENTED |
| whatsapp-pairing.html | 0.2 | `/whatsapp/pairing` (channel enabled) | ~90% | 2026-03-09 | Pairing page narrowed to connection/setup; policy moved to channel detail page | IMPLEMENTED |
| whatsapp-channel-detail.html | 0.7 | `/settings/channels/whatsapp` | NEW | 2026-03-09 | Connected-state config page only; unpaired flow belongs on pairing page | IMPLEMENTED |
| signal-pairing.html | 0.4 | `/signal/pairing` (channel enabled) | ~90% | 2026-03-09 | SMS/captcha path removed in 0.25; QR device linking is the only pairing flow | IMPLEMENTED |
| signal-channel-detail.html | 0.7 | `/settings/channels/signal` | NEW | 2026-03-09 | Connected-state config page only; unpaired flow belongs on pairing page | IMPLEMENTED |
| google-chat-channel-detail.html | 0.8 | `/settings/channels/google_chat` | NEW | 2026-03-09 | Connected-state config only; no pairing flow for Google Chat | IMPLEMENTED |
| archive-session.html | 0.4/0.27 | `/sessions/<id>` (archived) | Read-only archived conversation and separate writable settled state | 2026-09-14 (static/focused) | Browser settle/archive/restore journey pending | IMPLEMENTED; VISUAL PENDING |
| toast-notifications.html | 0.4 | any page (toast overlay) | ~90% | 2026-03-06 | Sidebar labels aligned to `Workspace` / `Agent` | IMPLEMENTED |
| state-transitions.html | 0.4 | cross-cutting (spec) | NEW | -- | Spec document | PLANNED |
| loading-skeleton.html | 0.4/0.27 | cross-cutting (loading) | Earlier-history skeleton plus retained content/retry on failure | 2026-09-14 (static/focused) | Browser timing and visual comparison pending | IMPLEMENTED; VISUAL PENDING |
| search-ui.html | 0.6+/0.27 | `/search` | Standalone page remains absent; current search and global search ship as dialogs on the conversation/shell | 2026-09-14 (static/focused) | Deliberate surface change recorded in deviations; browser navigation case pending | PLANNED AS PAGE; DIALOGS IMPLEMENTED |
| reflection-session.html | 0.5 | `/sessions/<cron-id>` | NEW | 2026-03-09 | Future feature; no cron-specific session page implementation yet | PLANNED |
| tasks-dashboard.html | 0.8 | `/tasks` | NEW | 2026-03-09 | F26 covered as section on this page rather than separate `/agents` route | IMPLEMENTED |
| tasks-empty.html | 0.8 | `/tasks` (empty) | NEW | 2026-03-09 | Empty-first-run state only | IMPLEMENTED |
| review-queue.html | 0.8 | `/tasks?status=review` | NEW | 2026-03-09 | Review actions deferred to task detail page to reduce accidental approvals | IMPLEMENTED |
| new-task.html | 0.8 | `/tasks` (new task flow) | NEW | 2026-03-09 | Route/modal shape TBD; wireframe captures form layout and fields | IMPLEMENTED |
| task-detail-writing.html | 0.8 | `/tasks/<id>` (document artifact) | NEW | 2026-03-09 | Covers writing and research detail variant | IMPLEMENTED |
| task-detail-coding.html | 0.8 | `/tasks/<id>` (diff artifact) | NEW | 2026-03-09 | Conflict notice represented inline rather than separate screen | IMPLEMENTED |
| settings-page-providers.html | 0.13 | `/settings` (providers section) | NEW | 2026-03-23 | Provider status display, read-only | IMPLEMENTED |
| provider-indicators.html | 0.13 | cross-cutting (provider badges) | NEW | 2026-03-23 | Badges in sidebar, task list, task detail | IMPLEMENTED |
| project-management.html | 0.14 | `/projects` | NEW | 2026-04-10 | Project list, status badges, add project form, per-project actions. Shows ready/cloning/error states | IMPLEMENTED |
| new-task-project-selector.html | 0.14 | `/tasks` (new task flow) | NEW | 2026-04-10 | Extends new-task.html with project selector dropdown, project info sidebar card, updated type hint for project-backed tasks | IMPLEMENTED |
| task-detail-coding-timeline.html | 0.14 | `/tasks/<id>` (running, with timeline) | NEW | 2026-04-10 | Running task state with progress bar, live activity indicator, event timeline with filtering, token summary sidebar card | IMPLEMENTED |
| tasks-dashboard-progress.html | 0.14 | `/tasks` (with progress) | NEW | 2026-04-10 | Extends tasks-dashboard.html with per-task progress bars, token consumption, compact timeline (last 3 events), project tags, projects sidebar card | IMPLEMENTED |
| canvas-standalone.html | 0.14.2 | `/canvas/<shareToken>` | NEW | 2026-04-10 | Public zero-auth canvas view. Full viewport, no shell. Dark/light theme, nickname dialog, permission chip (interact/view), connection status indicator, SSE-driven content | WIREFRAMED |
| canvas-admin.html | 0.14.2 | `/canvas-admin` | NEW | 2026-04-10 | Canvas admin dashboard. Two-card grid: live iframe preview + share link management with generate/copy/QR/revoke controls | WIREFRAMED |
| workflow-list.html | 0.15/0.16.3 | `/workflows` | NEW | 2026-04-11 | Workflow management page. Status filters, run list with progress bars, definition browser with per-card launch form (Run button, variable inputs, validation errors), chat notification card previews (success + error) | WIREFRAMED |
| workflow-detail.html | 0.15 | `/workflows/<runId>` | NEW | 2026-04-10 | Workflow run detail. Metadata card, progress bar, action buttons (pause/resume/cancel), vertical step pipeline with connectors, shared context viewer | WIREFRAMED |
| workflow-step-detail.html | 0.15 | `/workflows/<runId>/steps/<N>` (fragment) | NEW | 2026-04-10 | HTMX lazy-loaded fragment. Session messages, artifacts list, context inputs/outputs, token metrics. Shown inside expanded pipeline step | WIREFRAMED |
| guard-editor.html | 0.17 | `/settings/guards` | NEW | 2026-04-10 | Guard config editor (planned). Per-guard-type tabs, rule table with add/edit/delete, inline edit form, pattern tester panel, recent audit events | PLANNED |
| chat-composer.html | 0.16.2+ | `/sessions/<id>` (composer) | NEW | 2026-04-10 | **Proposal 1** (historical; superseded by the canonical `.composer` in the design system, 2026-07-04 — page uses scoped `p-composer*` classes): Composable input container with context bar (connection dot, session name, token budget), circular icon send button with scale animation, input toolbar (commands, attach, char count), keyboard hint, scan bar during streaming, stop button morph. 3 states: idle, streaming, new session | WIREFRAMED |
| chat-command-palette.html | 0.27 | `/sessions/<id>` (composer `/` palette) | One typed catalog shared with Cmd/Ctrl+K: nine built-ins, authorized provider-native skills, keyboard filtering, disabled reasons and unchanged unknown-slash provider input | 2026-09-14 (static/focused) | Actual keyboard/focus/browser comparison pending; role-gating difference recorded in deviations. Superseded for layout and density by `chat-shell-target.html` (2026-09-20). | IMPLEMENTED; VISUAL PENDING |
| chat-rich-composer.html | 0.16.2+/0.27 | `/sessions/<id>` (rich input) | Canonical composer, stored ordinary drafts with attachment bytes/references, queue/steer/stop, conflict and save-failure recovery | 2026-09-14 (static/focused) | Physical paste/upload and retained browser comparison pending; temporary drafts are page-only | IMPLEMENTED; DEVICE/VISUAL PENDING |
| chat-shell-target.html | 0.27 | `/sessions/<id>` (chat shell) | Owner-approved density-tier target for topbar, rail, transcript, composer, palettes, find bar, attention panel and select mode; 14 states at 1440 and 390, dark and light | 2026-09-19 (owner-approved) | Rendered agreement is checked by the conversation-loop layout gate; physical device behaviour pending | CANONICAL TARGET |
| knowledge-hub.html | 0.19 | `/knowledge` | NEW | 2026-06-12 | Read-only unified knowledge hub over wiki/KG/memory/inbox (FR6); layer filter chips, layer summary strip, attribution lines, per-layer empty states, pagination. Low-fi / design-system-agnostic pending Afterglow (see deviations #13) | WIREFRAMED |
| kg-timeline.html | 0.19 | `/knowledge/timeline` | NEW | 2026-06-12 | Category-first temporal-KG timeline (FR7); `valid_from`/`valid_to` windows, superseded/contradicting facts rendered distinctly, as-of view, contradiction cluster, empty state. Low-fi / agnostic pending Afterglow (deviations #13) | WIREFRAMED |
| source-attribution.html | 0.19 | `/knowledge/research` | NEW | 2026-06-12 | `context_research` packet view + shared cross-layer attribution component (FR8/FR5); inline citations, layer-badged sources, attributed/unverified/popover states, reuse demo across hub+timeline. Low-fi / agnostic pending Afterglow (deviations #13) | WIREFRAMED |
| chat-conversation-cards.html | 0.27 | `/sessions/<id>` (structured turn) | Grouped tool/approval/failed-attempt records, exact approval identity, edit/fork/retry actions and durable rich-input chips | 2026-09-14 (static/focused) | Actual Codex/Claude approval browser rows and visual comparison pending. Superseded for layout and density by `chat-shell-target.html` (2026-09-20). | IMPLEMENTED; PROVIDER/VISUAL PENDING |
| session-sidebar-control-plane.html | 0.27 | any page (sidebar) | Stable active inbox, orthogonal filters, browser-local draft overlay, manual/bulk settle, paginated settled tail, restore, lineage, elapsed state, resize and mobile drawer | 2026-09-14 (static/focused) | Project-keyed identicon remains a deliberate forward difference; joined browser/device evidence pending. Superseded for layout and density by `chat-shell-target.html` (2026-09-20). | IMPLEMENTED; DEVICE/VISUAL PENDING |
| notification-center.html | 0.27 | any page (attention center) | Durable attention feed with unread/dismiss state, exact-target links and current-request approval resolution | 2026-09-14 (static/focused) | Owner ten-item triage and joined browser/visual evidence pending. Superseded for layout and density by `chat-shell-target.html` (2026-09-20). | IMPLEMENTED; OWNER/VISUAL PENDING |
| command-palette-global.html | 0.27 | any page (Cmd/Ctrl+K) | Shared typed command catalog plus global conversation search and exact-message navigation | 2026-09-14 (static/focused) | Actual keyboard/focus/browser comparison pending. Superseded for layout and density by `chat-shell-target.html` (2026-09-20). | IMPLEMENTED; VISUAL PENDING |
| workflow-run-board.html | Workflow Studio | `/workflows` (run board) | NEW | 2026-07-04 | Live run board: pinned "Needs you" run-card `--attention`, Running grid (meters, current-step indicators), Recent row, expanded run panel with 5-state pipeline spine | WIREFRAMED |
| work-navigation.html | 0.29 FR5 | any page (sidebar) | Work group (Runs, Workflows, Waiting on you with count, Improvements) fixed above the project scope; System menu without Tasks and Workflows; live Running and Workflows rail rows and their badges removed; 9 rail states incl. nothing waiting, current-page marking, tasks or workflow service absent | 2026-11-20 (4 viewports, `factory-work-validation.md`) | Low-fi grayscale, structure only; Afterglow applied at implementation. Shares `factory-work.css` + `factory-work.js` (the one rail) with the four rows below. Supersedes the System-menu placement of Tasks and Workflows in older wireframes | WIREFRAMED; OWNER-APPROVED 2026-11-20 |
| runs-list.html | 0.29 FR6 | `/runs`, `/runs?status=waiting` (proposed) | One list over tasks, workflow runs and scheduled prompt-job runs: status chips, background-runs toggle, waiting-on-you group first, origin badge, starter; states default, background shown, waiting, failed, filter-empty, empty | 2026-11-20 (4 viewports, `factory-work-validation.md`) | Low-fi grayscale. Supersedes `tasks-dashboard.html` / `review-queue.html` as the list entry point; task and workflow detail pages unchanged | WIREFRAMED; OWNER-APPROVED 2026-11-20 |
| run-metrics.html | 0.29 FR2 | `/runs/metrics` (proposed; Metrics tab of Runs) | Time range, project and kind filters; three metric cards each with its definition and excluded count; per-run table with n/a and "not reported" cells and a totals row; states default, custom range, no cost reported, empty range | 2026-11-20 (4 viewports, `factory-work-validation.md`) | Low-fi grayscale. Duration total drawn as sum plus per-run mean (open: median) | WIREFRAMED; OWNER-APPROVED 2026-11-20 |
| improvement-inbox.html | 0.29 FR4 | `/improvements` (proposed) | Approval-rate strip, Needs review / Resolved tabs, proposal cards (PR, AndThen issue draft, patch draft) with evidence runs; states default, mark-as-filed form, dismiss confirm, resolved, GitHub unreachable, PR not found, empty | 2026-11-20 (4 viewports, `factory-work-validation.md`) | Low-fi grayscale. No Approve button by design: the merge is the approval | WIREFRAMED; OWNER-APPROVED 2026-11-20 |
| workflow-definition.html | 0.29 FR8 | `/workflows/definitions/<name>` (proposed) | Read-only per-step effective configuration ("Runs as" / "Can reach") for a bundled definition incl. a foreach and loops with nested steps, host publish note; states default, unresolved role, not found | 2026-11-20 (4 viewports, `factory-work-validation.md`) | Low-fi grayscale. FR8 was carved at planning and is reworked first: in 0.28.1 MCP reach, secrets and container profile are not decided per step, so this page's "Can reach" values cannot be produced. Sample data mirrors `implement-plan.yaml` | DRAFT; FR8 CARVED 2026-11-20 |

## 0.27 Route and State Coverage

| Route/surface | Implemented states | Qualification status |
|---------------|--------------------|----------------------|
| `/sessions/<id>` | ordinary, empty, streaming, queued, held, stopped, disconnected/recovering, failed, archived read-only, settled writable, exact-message target, effective-context dialog, temporary active/ending/end-failed, export confirmation | Focused code/template/controller contracts passed; joined browser and visual cases pending |
| `/sessions/<id>/messages-html` | latest 200, earlier 50, exhausted, loading, failed retry, target-centered history | Focused pagination/history contracts passed; browser anchor/focus evidence pending |
| conversation sidebar | active, filtered, no-match, local draft, waiting, running, done, failed, bulk select, settled page, restore, off-canvas drawer | Focused inbox/controller contracts passed; device, owner-triage and browser evidence pending |
| conversation dialogs | current search, global search, slash catalog, Cmd/Ctrl+K catalog, context, temporary create/export/end | Focused catalog/search/template contracts passed; keyboard, focus and visual evidence pending |
| conversation APIs | snapshot, queue edit/remove/release, steer/stop, inbox/attention/read/dismiss/settle/restore, search/target, catalog/actions, context, temporary lifecycle/export | Focused unit/component contracts passed; PostgreSQL, real-provider, container and joined integration rows pending |

**Totals**: 61 wireframe files – 36 earlier `IMPLEMENTED`, 4 `PLANNED`, 15 `WIREFRAMED` (5 of them the 0.29 Work
screens, owner-approved 2026-11-20), and 6 conversation wireframes reconciled to an implemented 0.27 surface with visual,
device, provider, or owner qualification still pending.
