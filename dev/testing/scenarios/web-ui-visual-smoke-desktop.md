---
profile: visual
viewport: desktop
port: 3338
# Token from dev/testing/profiles/visual/data/gateway_token
auth_token: devtoken0
---
# Scenario: Web UI Visual Smoke (Desktop)

Validates the major DartClaw web UI surfaces at desktop width using the dedicated `visual` testing profile. This is the primary visual smoke path for spotting obvious functional regressions, broken information architecture, and design issues across the main authenticated pages.

Server should be running: `bash dev/testing/profiles/visual/run.sh`

## S1: Bootstrap Auth, Login Surface, And Desktop Shell

This sub-scenario checks both auth entry points and the first authenticated render.

### Steps

1. Open `http://localhost:3338/login` in a fresh browser context
2. Run `agent-browser snapshot -i` to capture the login page
3. Open `http://localhost:3338/?token=devtoken0`
4. Wait for authenticated navigation to complete
5. Run `agent-browser snapshot -i` again to capture the initial authenticated desktop state
6. Observe the left sidebar, topbar, and main content without interacting yet
7. Open the bottom-left `System` disclosure, run `agent-browser snapshot -i`, then close it

### Expected

- The `/login` page renders as a styled login surface rather than a raw fallback form
- The login page includes a token input and sign-in action
- The app loads without showing the login form
- The desktop layout shows a persistent left sidebar rather than a hidden overlay-only navigation pattern
- The sidebar includes a visible `New Chat` control for starting a new session
- The sidebar includes a `Work` group below `Search` with `Runs`, `Workflows`, `Waiting on you` and `Improvements`, in that order, none marked active on the chat page; the `Waiting on you` badge shows the count of runs waiting on the operator
- The `System` disclosure opens on `Health`, `Settings`, `Memory`, `Knowledge`, `Scheduling` and `Projects`, with no `Tasks` or `Workflows` entry
- The topbar and main content render as a coherent desktop shell without obvious clipping, overlap, or unreadable text


## S2: Verify Chat And Session Info Pages

This sub-scenario checks the core session surface and its linked info page using stable seeded data.

### Steps

1. Navigate to `http://localhost:3338/sessions/f59ce127-1705-43d6-97c7-2a03fd711bab`
2. Run `agent-browser snapshot -i` to capture the seeded chat session
3. Identify the session title, messages, and topbar info control
4. Click the session info control if it is present; if discovery fails, navigate to `http://localhost:3338/sessions/f59ce127-1705-43d6-97c7-2a03fd711bab/info`
5. Wait for navigation to complete
6. Run `agent-browser snapshot -i` again to capture the session info page

### Expected

- The seeded main session renders a title and message history. It may already be a read-only archive after daily reset. S9 checks the composer on a separate active session.
- Existing seeded messages are visible so the page is not just an empty shell
- The session info route loads successfully and remains styled as part of the app shell
- The session info page shows session metadata and token or usage summary cells
- Both the chat page and the session info page remain readable on desktop without broken spacing or clipped text


## S3: Verify Health And Settings

This sub-scenario checks the two broad operational dashboards with the highest information density.

### Steps

1. Navigate to `http://localhost:3338/health-dashboard`
2. Run `agent-browser snapshot -i` to capture the health dashboard
3. Open the `System` disclosure and run `agent-browser snapshot -i` to capture the rail with System open, then close it
4. Navigate to `http://localhost:3338/settings`
5. Run `agent-browser snapshot -i` again to capture the settings page
6. Identify the main settings sections, cards, and channel/provider areas in the current viewport

### Expected

- The health dashboard renders a status summary and service-level sections rather than a sparse placeholder
- The `Health` nav entry is visible and can be identified as active on that page; the closed trigger reads `System · Health`, and no `Work` entry is marked active
- The settings page renders as a structured dashboard rather than a plain ungrouped form
- Channel-related cards or sections are visible on the settings page (deeper channel coverage lives in `S7`)
- The settings layout remains readable on desktop, with no collapsed card content, broken columns, or obvious overflow


## S4: Verify Memory And Scheduling

This sub-scenario checks the two system pages that depend most on seeded operational data.

### Steps

1. Navigate to `http://localhost:3338/memory`
2. Run `agent-browser snapshot -i` to capture the memory dashboard
3. Identify the memory file tabs or equivalent section-switching controls
4. Click a non-default memory file tab
5. Run `agent-browser snapshot -i` again to capture the updated memory state
6. Navigate to `http://localhost:3338/scheduling`
7. Run `agent-browser snapshot -i` a third time to capture the scheduling page
8. Observe the jobs table or empty-state row plus the status/heartbeat area

### Expected

- The memory dashboard renders an overview plus deeper memory-related content rather than a blank or fragmented page
- Switching memory tabs updates the visible content without leaving `/memory`
- The `Memory` nav entry is visible and can be recognized as active on that page
- The scheduling page shows a clear status area and a bounded jobs table or empty-state container
- The scheduling content fits the desktop layout without requiring the whole page to scroll horizontally
- The `Scheduling` nav entry is visible and can be recognized as active on that page


## S5: Verify The Runs List And The Push-Back Task

This sub-scenario checks the runs list over the seeded tasks, workflow runs and scheduled runs, its filters, and the detail of the task sent back once in review.

### Steps

1. Navigate to `http://localhost:3338/tasks`
2. Run `agent-browser snapshot -i` to capture the runs list it lands on
3. Switch on `Show background runs` (`/runs?background=1`) and run `agent-browser snapshot -i`
4. Switch it off, click the `Waiting on you` status chip (`/runs?status=waiting`) and run `agent-browser snapshot -i`
5. Click the `Failed` chip (`/runs?status=failed`) and run `agent-browser snapshot -i`
6. Click the `Running` chip (`/runs?status=running`) and run `agent-browser snapshot -i`
7. Navigate to `http://localhost:3338/tasks/87b864c0-8b04-4003-b189-03d0ea1781ad`
8. Run `agent-browser snapshot -i` to capture the `Add retry to sync` task detail page

### Expected

- `/tasks` lands on the runs list (`/runs`) and remains fully authenticated; the header offers `New task` and `Run workflow`, and a `List` | `Metrics` tab bar marks `List`
- The `Runs` entry in the rail's Work group is active on `/runs`; on `/runs?status=waiting` `Waiting on you` is active instead, and its badge equals the rows that filter lists
- The status filter chips (`All`, `Running`, `Waiting on you` with its count, `Failed`, `Completed`), the background toggle and the run count sit above the table, with columns Status, Run, Origin, Started by, Started and Duration
- Waiting rows come first; the rows carry kind chips (`Task`, `Workflow run`) and origin chips: `Slack` on `Review runtime output`, `MCP` on `Draft task review`, `Unknown` on `E2E Test Task`, `Web` on `implement-plan`, `GitHub` on `code-review`, `CLI` on the awaiting-approval `approval-demo`
- With the toggle off no `Scheduled run` row shows; with it on, two `daily-summary` rows read `Completed` and one `test-job` row reads `Failed`, each with the `Scheduled run` and `background` chips and a link to `/scheduling`, beside the workflow step tasks
- `Failed` lists only failed rows; `Running` lists none and shows `Nothing is running.` with a `Clear filter` action
- Accepted rows show a duration rather than `–`
- The task detail page renders `Add retry to sync` in review, and its timeline holds a Push-back entry with the comment `Read the project's skills first`
- The detail page shows task metadata, timeline and related content in a desktop-friendly layout, and the rail marks `Runs`


## S6: Verify Projects And Workflows

This sub-scenario checks the remaining major dashboard pages that are often omitted from simpler UI smoke passes.

### Steps

1. Navigate to `http://localhost:3338/projects`
2. Run `agent-browser snapshot -i` to capture the projects page
3. Navigate to `http://localhost:3338/workflows`
4. Run `agent-browser snapshot -i` again to capture the workflows page
5. Open one definition's `Run` disclosure, run `agent-browser snapshot -i` to capture its launch form, then close it without launching
6. Open the seeded `approval-demo` run awaiting approval from `http://localhost:3338/runs?status=waiting` and inspect its pending plan approval without resolving it

### Expected

- The projects page renders at least one seeded project row or card so the page is not just an empty configuration placeholder
- The `Projects` nav entry is visible and can be recognized as active on that page
- The workflows page renders the built-in `implement-plan` and the custom `approval-demo`, each with a `Run` disclosure opening a launch form with its variable inputs and a `Launch` button; it has no run list, status tabs or workflow filter, since runs are on the runs list (`/runs`)
- The pending run links its completed plan step task and shows `Review the plan before the run continues: 11 stories in 4 phases, starting with the setup checklist`
- The `Workflows` entry in the rail's Work group is visible and can be recognized as active on that page


## S7: Verify Channel UI Surfaces In Disconnected State

This sub-scenario checks channel pages with WhatsApp, Signal and Google Chat configured but disconnected. The visual profile gives the WhatsApp and Signal sidecars unused ports and absent executable paths. Hardware-driven pairing uses the `channels` profile.

### Steps

1. Navigate to `http://localhost:3338/settings`
2. Run `agent-browser snapshot -i` to capture the settings page channel area
3. Identify the WhatsApp, Signal, and Google Chat sections
4. Navigate to `http://localhost:3338/settings/channels/whatsapp`
5. Run `agent-browser snapshot -i` to capture the WhatsApp channel detail page
6. Navigate to `http://localhost:3338/settings/channels/signal`
7. Run `agent-browser snapshot -i` to capture the Signal channel detail page
8. Navigate to `http://localhost:3338/settings/channels/google_chat`
9. Run `agent-browser snapshot -i` to capture the Google Chat channel detail page
10. Navigate to `http://localhost:3338/whatsapp/pairing`
11. Run `agent-browser snapshot -i` to capture the WhatsApp pairing page
12. Navigate to `http://localhost:3338/signal/pairing`
13. Run `agent-browser snapshot -i` to capture the Signal pairing page

### Expected

- The `/settings` page renders distinct WhatsApp, Signal, and Google Chat sections rather than a single generic "channels" placeholder
- Each channel section on `/settings` exposes its disconnected/not-connected status (e.g. a `Not configured`, `Disconnected`, or equivalent badge) - none of them claim to be connected
- The `/settings/channels/whatsapp` detail page renders the WhatsApp configuration view with DM access mode, group access mode, mention settings, and a status indicator reflecting the unpaired state
- The `/settings/channels/signal` detail page renders the Signal configuration view with the same field shape and an unpaired status indicator
- The `/settings/channels/google_chat` detail page renders the Google Chat configuration view and shows a status indicating it is enabled in config but not connected
- The `/whatsapp/pairing` page renders a pairing surface (e.g. a QR code area, connect/start control, or equivalent unpaired-state UI) rather than a 404 or unstyled error page
- The `/signal/pairing` page renders a pairing surface (e.g. a phone-number/link-device prompt, connect control, or equivalent unpaired-state UI) rather than a 404 or unstyled error page
- No channel page surfaces an unhandled error, raw stack trace, or backend-unreachable message that is not the intended disconnected-state UI
- The `Settings` nav entry is visible and can be recognized as active on the settings and channel detail pages
- The desktop layout on every channel page stays readable without broken columns, collapsed cards, or obvious overflow


## S8: Verify The Styled 404 Experience

This sub-scenario checks that missing routes still render a themed, user-facing error page instead of a plain fallback.

### Steps

1. Navigate to `http://localhost:3338/nonexistent-page`
2. Run `agent-browser snapshot -i` to capture the 404 page
3. Click the `Back to Home` control if present
4. Wait for navigation to complete
5. Run `agent-browser snapshot -i` again to capture the recovery state

### Expected

- The missing route renders a styled `404` page rather than plain unformatted text
- The page includes a `Page Not Found` heading and a visible recovery action such as `Back to Home`
- The 404 page uses the same themed visual language as the rest of the app rather than a browser-default error surface
- Activating the recovery action returns the browser to a valid authenticated page
- The desktop layout of the 404 page is deliberate and readable rather than sparse, broken, or obviously unstyled


## S9: Verify The Rich Chat Composer

This sub-scenario checks the rich composer shell (reference palette, attachment chips, send/stop) on a seeded chat session. It uses the dedicated active `user`-type session `c0117005-0000-4000-8000-000000000009` ("Composer Smoke E2E") rather than the `main` session used in `S2`: keyed `main`/`channel`/`cron` sessions are rotated to archive by the daily reset, so the seeded `main` session (`f59ce127…`) renders read-only with no composer, while the rotated active `main` session has a non-deterministic id. The seeded `user` session is exempt from rotation and from age pruning (default `sessions.maintenance.mode: warn`), so it reliably exposes the composer at a stable id.

### Steps

1. Navigate to `http://localhost:3338/sessions/c0117005-0000-4000-8000-000000000009`
2. Run `agent-browser snapshot -i` to capture the composer
3. Focus the composer input and type `@`
4. Run `agent-browser snapshot -i` to capture the reference palette, then press `Escape` to dismiss it

### Expected

- The composer renders as the rich shell (toolbar/affordances around the input), not a bare textarea-only form
- Typing `@` opens a reference palette with selectable context rows; `Escape` dismisses it cleanly
- The palette leaves no orphaned overlay, and the composer does not overflow or break the desktop chat layout
- No error banner or raw stack trace appears while opening or dismissing the palettes


## S10: Verify The Settings Guard Editor

This sub-scenario checks the guard editor on the Settings page. The `visual` profile authenticates via token; DartClaw grants every authenticated session admin access (there is no separate non-admin web-UI role), so the editable controls and tester are expected to be present. The runtime-only read-only guard view is not reachable from the web UI and is not exercised here.

### Steps

1. Navigate to `http://localhost:3338/settings`
2. Run `agent-browser snapshot -i` to capture the settings page
3. Scroll to locate the guard editor / security guard section
4. Run `agent-browser snapshot -i` to capture the guard editor surface
5. Locate the guard tester input, enter a clearly dangerous command such as `rm -rf /`, and submit it to the tester
6. Run `agent-browser snapshot -i` to capture the tester verdict

### Expected

- The settings page renders a guard editor section grouping the command, file, and network guards
- Built-in default rules are shown as read-only context, visually distinct from editable extension entries
- Editable extension affordances are present for an admin session — add/edit/delete controls on the extension fields and a guard tester panel
- Submitting a sample through the tester returns a structured verdict (an allowed/blocked result with a guard family and reason), not an error; a clearly dangerous command surfaces a blocked verdict
- Running the tester does not mutate the persisted guard config or require a restart
- No error banner, raw stack trace, or unstyled fallback appears in the guard editor or tester area


## S11: Verify The Run Metrics Page

This sub-scenario checks the Metrics tab of Runs over the seeded runs: interventions from the feedback rounds, tokens from the seeded turns, and the empty range.

### Steps

1. On `http://localhost:3338/runs`, click the `Metrics` tab (`/runs/metrics`)
2. Run `agent-browser snapshot -i` to capture the default range
3. Click `Custom`, set From to 7 days ago and To to today, click `Apply`, and run `agent-browser snapshot -i`
4. Set From `2020-01-01` and To `2020-01-31`, click `Apply` (`/runs/metrics?range=custom&from=2020-01-01&to=2020-01-31`), and run `agent-browser snapshot -i`

### Expected

- The tab bar marks `Metrics`, the rail marks `Runs`, and the filter bar shows the range chips (`Last 30 days` pressed by default), the `All projects` and `All kinds` selects and a `<n> runs · <span>` count line
- Three totals cards (`Human interventions`, `Start → accepted`, `Tokens`) each carry their definition; the Tokens card's `Estimated USD:` line and every row's Est. USD cell read `not reported`, and no `$` value appears
- `Add retry to sync` reads 1 intervention, and the completed `approval-demo` gate-rounds run reads 1 intervention
- `Draft task review` reads `n/a (no turns)` in its tokens cell; `Review runtime output` shows a `Start → accepted` time rather than n/a
- The custom 7-day range lists the same seeded rows with the From and To inputs filled
- The 2020 range shows `0 runs`, the empty state `No runs in this range` and a `Last 90 days` action
- The table and filter bar fit the desktop layout without horizontal page scroll


## S12: Verify The Improvement Inbox

This sub-scenario checks the inbox over the seeded proposals and both card modes, leaving the open draft unresolved.

### Steps

1. Click `Improvements` in the rail's Work group (`/improvements`)
2. Run `agent-browser snapshot -i` to capture the Needs review tab
3. On the open issue draft, click `Mark as filed`, run `agent-browser snapshot -i`, then click `Cancel`
4. On the same card, click `Dismiss`, run `agent-browser snapshot -i`, then click `Cancel`
5. Click the `Resolved` tab (`/improvements?tab=resolved`) and run `agent-browser snapshot -i`
6. Follow the proposer run link on any card

### Expected

- The strip reads `50%` with `1 approved ÷ 2 resolved` on both tabs; the tabs read `Needs review (2)` and `Resolved (2)`
- A warning banner reads `GitHub can't be reached. PR states are as of <time> and may be out of date.`, and the strip's note reads `PR state from GitHub · last refreshed <time>` (the profile's project has no GitHub credential)
- Needs review holds the open issue draft: its problem, its fix, target `AndThen skill` `andthen:plan`, project `visual-demo`, a `3 runs` evidence chip that expands to the cited runs, a `View draft` disclosure, and `Mark as filed` and `Dismiss`
- Needs review also holds the open pull request, badge `PR #43 open (as of <time>)`, target `Project file` `workflows/implement-plan.yaml`, and `Open PR #43`
- `Mark as filed` swaps the card to an `Issue URL (optional)` form with `Mark as filed` and `Cancel`; `Dismiss` shows `Dismiss this proposal? It moves to Resolved as rejected.`; each Cancel restores the plain card and the proposal stays open
- Resolved holds the approved pull request, badge `Approved`, with the line `PR #42 merged <date>`, and the rejected patch draft, badge `Rejected`, with the line `Patch draft dismissed <date>`
- Each card's Raised line links the completed `propose-improvements` run rather than reading `deleted run`, and the link opens that run's detail page
- The `Improvements` entry in the Work group is active on both tabs
