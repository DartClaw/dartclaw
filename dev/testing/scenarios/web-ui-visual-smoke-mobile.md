---
profile: visual
viewport: mobile
port: 3338
# Token from dev/testing/profiles/visual/data/gateway_token
auth_token: devtoken0
---
# Scenario: Web UI Visual Smoke (Mobile Companion)

Validates a thin but high-signal slice of the DartClaw web UI at mobile width. This companion scenario supplements the primary desktop visual smoke path and focuses on responsive UX failures that still have concrete pass/fail criteria.

Server should be running: `bash dev/testing/profiles/visual/run.sh`

## S1: Bootstrap Auth And Verify The Mobile App Shell

This sub-scenario checks the first authenticated render and the mobile sidebar overlay contract.

### Steps

1. Open `http://localhost:3338/?token=devtoken0` in a fresh browser context
2. Run `agent-browser snapshot -i` to capture the initial authenticated mobile state
3. Identify the hamburger or primary navigation toggle in the topbar
4. Click the hamburger or navigation toggle to open the mobile sidebar
5. Run `agent-browser snapshot -i` again to capture the open sidebar overlay state
6. Open the `System` disclosure inside the drawer, run `agent-browser snapshot -i`, then close it
7. Click the close control (`×`) or the backdrop to dismiss the sidebar overlay
8. Run `agent-browser snapshot -i` a final time to capture the restored content state

### Expected

- The app loads without showing the login form
- At mobile width, the sidebar is hidden until the hamburger or navigation toggle is opened
- Opening the mobile navigation reveals a full-height overlay or drawer rather than shifting the entire page layout
- The sidebar overlay includes the `Work` group with `Runs`, `Workflows`, `Waiting on you` and `Improvements`, each at least 44px tall and none marked active on the chat page
- The `System` disclosure in the overlay lists `Health`, `Settings`, `Memory`, `Knowledge`, `Scheduling` and `Projects`, with no `Tasks` or `Workflows` entry
- Closing the overlay removes the backdrop and returns the main content to a readable state
- No major overlap, clipped controls, or unreadable text is visible in either the closed or open mobile state


## S2: Verify Responsive Scheduling Page Chrome

This sub-scenario targets a page with cards, tables, and known overflow-risk UI at narrow widths.

### Steps

1. Navigate to `http://localhost:3338/scheduling`
2. Run `agent-browser snapshot -i` to capture the default scheduling page state
3. If the jobs table is horizontally clipped, scroll the table container horizontally to inspect the right edge affordance
4. Open the mobile sidebar if needed to verify the active navigation state for this page
5. Run `agent-browser snapshot -i` again after any interaction that changes the visible state

### Expected

- The scheduling page loads successfully and remains fully authenticated
- A heartbeat/status card is visible near the top of the page
- The jobs table or its empty-state row is visible inside a bounded container rather than overflowing the page width
- The mobile layout communicates horizontal overflow clearly; a visible fade, crop affordance, or equivalent cue is present at the right edge when table content extends off-screen
- The `Scheduling` entry is visible in the `System` menu and is marked active when the sidebar is open
- The page remains readable on mobile without controls colliding or running off-screen


## S3: Exercise The Memory Dashboard Surface

This sub-scenario checks a denser system page with tabbed content and mixed controls.

### Steps

1. Navigate to `http://localhost:3338/memory`
2. Run `agent-browser snapshot -i` to capture the default memory dashboard state
3. Identify the memory file tabs or equivalent section-switching controls
4. Click a non-default memory file tab
5. If a `Raw` / `Rendered` toggle is visible, switch modes once
6. Run `agent-browser snapshot -i` again to capture the updated content state

### Expected

- The memory dashboard renders an overview area plus at least one deeper content section for memory files, pruning, or search/index status
- Switching to another memory file tab updates the visible content without navigating away from `/memory`
- If present, the `Raw` / `Rendered` control updates the preview state without breaking layout
- The `Memory` entry is present in the `System` menu and can be identified as the active page
- The mobile layout remains usable, with tabs and controls still reachable and text not truncated beyond recognition


## S4: Verify Channel Settings Are Reachable On Mobile

This sub-scenario checks mobile channel layout with WhatsApp, Signal and Google Chat configured but disconnected. The visual profile gives the WhatsApp and Signal sidecars unused ports and absent executable paths. Hardware-driven pairing uses the `channels` profile.

### Steps

1. Navigate to `http://localhost:3338/settings`
2. Run `agent-browser snapshot -i` to capture the settings page channel area at mobile width
3. Scroll to locate the WhatsApp, Signal, and Google Chat sections
4. Navigate to `http://localhost:3338/settings/channels/whatsapp`
5. Run `agent-browser snapshot -i` to capture the WhatsApp channel detail page
6. Navigate to `http://localhost:3338/whatsapp/pairing`
7. Run `agent-browser snapshot -i` to capture the WhatsApp pairing surface

### Expected

- The `/settings` page renders WhatsApp, Signal, and Google Chat sections stacked vertically without overlapping cards or text running off the right edge
- Each channel section exposes a disconnected/not-connected status badge - none of them claim to be connected
- The `/settings/channels/whatsapp` detail page renders the channel configuration view in a single-column mobile layout without controls colliding or text being clipped beyond recognition
- The `/whatsapp/pairing` page renders a pairing surface (QR area, connect control, or equivalent unpaired UI) rather than a 404 or unstyled error
- No channel page surfaces an unhandled error or raw stack trace
- The `Settings` entry is present in the overlay's `System` menu and can be identified as active on the channel pages


## S5: Verify The Styled 404 Experience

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
- The mobile layout of the 404 page is readable and visually deliberate rather than cramped or broken


## S6: Verify The Rich Composer At Mobile Width

This sub-scenario checks that the rich chat composer (reference palette and attachment affordances) stays usable and contained at mobile width.
It uses the seeded `user`-type session `c0117005-0000-4000-8000-000000000009`, which remains writable across daily
session resets; the seeded `main` session can be rotated to a read-only archive with no composer.

### Steps

1. Navigate to `http://localhost:3338/sessions/c0117005-0000-4000-8000-000000000009`
2. Run `agent-browser snapshot -i` to capture the composer at mobile width
3. Focus the composer input and type `@`
4. Capture the reference palette with `agent-browser snapshot -i`, then press `Escape` to dismiss it

### Expected

- The composer renders within the mobile viewport without horizontal overflow or controls running off the right edge
- The reference palette opens as an overlay that stays within the viewport rather than forcing the page to scroll sideways, and dismisses cleanly with `Escape`
- The composer input does not trigger iOS zoom-on-focus (input font size is not below the mobile-safe threshold)
- The send/stop control remains reachable and is not overlapped by the palettes or clipped at the screen edge
- No error banner or raw stack trace appears while opening or dismissing the palettes


## S7: Verify The Runs List Restack And Work Navigation On Mobile

This sub-scenario checks that the runs list restacks its table into labelled rows at mobile width, and that the drawer marks the right Work entry.

### Steps

1. Navigate to `http://localhost:3338/runs`
2. Run `agent-browser snapshot -i` to capture the runs list at mobile width
3. Open the drawer, run `agent-browser snapshot -i` to capture the Work group on the runs list, then close it
4. Navigate to `http://localhost:3338/runs?background=1` and run `agent-browser snapshot -i`
5. Navigate to `http://localhost:3338/runs?status=waiting`, run `agent-browser snapshot -i`, then open the drawer and run `agent-browser snapshot -i` again
6. Navigate to `http://localhost:3338/runs?status=failed` and run `agent-browser snapshot -i`
7. Navigate to `http://localhost:3338/runs?status=running` and run `agent-browser snapshot -i`
8. Navigate to `http://localhost:3338/health-dashboard`, open the drawer and its `System` disclosure, and run `agent-browser snapshot -i`

### Expected

- Each run restacks into a block whose cells carry their column label (Status, Run, Origin, Started by, Started, Duration), with the origin chips readable and no horizontal page scroll
- The status chips, background toggle and run count wrap above the rows rather than running off the right edge, and every chip and toggle is at least 44px tall
- The background view adds the `daily-summary` and `test-job` Scheduled run rows, each with its `background` chip
- The drawer marks `Runs` on `/runs` and `Waiting on you` on `/runs?status=waiting`, whose badge equals the waiting rows listed; on the health dashboard no Work entry is marked and `Health` is active in the open System menu
- `Failed` lists only failed rows; `Running` shows `Nothing is running.` with a `Clear filter` action


## S8: Verify The Run Metrics Page On Mobile

This sub-scenario checks the Metrics tab's filters, totals cards and per-run table at mobile width.

### Steps

1. Navigate to `http://localhost:3338/runs/metrics`
2. Run `agent-browser snapshot -i` to capture the default range
3. Click `Custom`, set From to 7 days ago and To to today, click `Apply`, and run `agent-browser snapshot -i`
4. Navigate to `http://localhost:3338/runs/metrics?range=custom&from=2020-01-01&to=2020-01-31` and run `agent-browser snapshot -i`

### Expected

- The tab bar marks `Metrics`; range chips, date inputs, selects and the count line wrap within the viewport, with every control at least 44px tall
- The three totals cards stack with their definitions readable, and the per-run table restacks into labelled rows; USD cells read `not reported` and `Draft task review` reads `n/a (no turns)`
- The 2020 range shows the `No runs in this range` empty state with its `Last 90 days` action
- No horizontal page scroll in any state


## S9: Verify The Improvement Inbox On Mobile

This sub-scenario checks the inbox cards and their in-card modes at mobile width, leaving the open draft unresolved.

### Steps

1. Navigate to `http://localhost:3338/improvements`
2. Run `agent-browser snapshot -i` to capture the Needs review tab
3. On the open issue draft, click `Mark as filed`, run `agent-browser snapshot -i`, then click `Cancel`
4. On the same card, click `Dismiss`, run `agent-browser snapshot -i`, then click `Cancel`
5. Navigate to `http://localhost:3338/improvements?tab=resolved` and run `agent-browser snapshot -i`

### Expected

- The `GitHub can't be reached` banner, the approval-rate strip (`50%`, `1 approved ÷ 2 resolved`) and the tabs `Needs review (2)` and `Resolved (2)` fit the viewport
- The open issue draft's facts (target, project, raised, evidence) stack without clipping, and its `Mark as filed` and `Dismiss` buttons are at least 44px tall
- The filed form's URL input and buttons, and the dismiss confirmation, stay within the card; each Cancel restores the plain card
- Resolved shows the `Approved` pull request with `PR #42 merged <date>` and the `Rejected` patch draft with `Patch draft dismissed <date>`
- No horizontal page scroll in any state
