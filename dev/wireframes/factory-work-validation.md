# Factory Loop "Work" wireframes – visual validation

- **Date**: 2026-11-20 16:42 CET
- **Skill**: `andthen:visual-validation`; procedure from the skill and the caller's brief (viewports, paths, criteria), not from a project capture script.
- **Tooling**: `agent-browser` 0.38.2 (headless Chrome). Pages were loaded from disk as `file://…/docs/wireframes/<page>.html#state=<name>`, opening `about:blank` before each load so every state started fresh. A styling check ran first: rail computed width 280px, 11 rail nav items rendered by `factory-work.js`, `body[data-state]` set. CSS and JS were applied on every load.
- **Full-page method**: the pages are an app shell (`body` 100% high, `.content` scrolls), so a plain full-page screenshot only covers the viewport. Each `<page>-<viewport>.png` is captured at the viewport width with the height raised to proto-bar + topbar + `.content.scrollHeight`, so the whole column is visible. Fold judgements used separate captures at the nominal height.
- **Probe on every load**: `document.documentElement.scrollWidth` against the viewport width; visible elements whose right edge passes the viewport outside an intended scroller (`.chips`, `.tabs`, `.box.flush`); controls under 44px tall at ≤768px; overflowing `.chips`/`.tabs`.
- **Reference**: `dev/specs/0.29/prd.md` FR2, FR4, FR5, FR6, FR8, § Edge Cases. Not reported, by instruction: grayscale instead of Afterglow, `.anno` blocks, dashed tags, rail placeholder bars, links to older wireframes.
- **Coverage**: 5 pages × 4 viewports in `default` (20 captures in `screenshots/`). Every other listed state loaded and judged at 375×667 and 1280×800 (29 states × 2). work-navigation states at mobile were judged with the ☰ drawer open, because the rail is the subject of that page. Nothing is `not judged`.
- **Sample data re-check (2026-12-25)**: the sample runs and `workflow-definition.html` now show `implement-plan`. That page was re-captured in all three states at the four viewports, and its evidence below describes the new version: no horizontal scroll, and nothing passes a card's edge.
- **Horizontal page scroll**: none. `scrollWidth` equalled the viewport width on every page, state and viewport.

## Per page

### 1. work-navigation.html (FR5)

| Viewport | default | other states (mobile with drawer, desktop) |
|---|---|---|
| mobile 375 | FW-02, FW-03, FW-14 | system-open: **FW-01**; all states: FW-03, FW-06 (rail) |
| tablet 768 | FW-02, FW-03, FW-13 | – |
| desktop 1280 | pass | pass (all 9 states change the rail as named) |
| wide 1920 | pass | – |

Desktop pass evidence: the Work group sits between Search and "All projects" and holds Runs, Workflows, "Waiting on you" with a 3 badge, and Improvements. The System summary is pinned at the rail bottom. system-open fits at 800px high, with the last entry "Projects" at y≈784. In tasks-off and workflows-off the right entries drop. In both-off the Work group and the live sections are gone. none-waiting hides the badge and keeps the entry.

### 2. runs-list.html (FR6)

| Viewport | default | other states |
|---|---|---|
| mobile 375 | FW-05, FW-06, FW-15 | waiting / failed / background: FW-06; filter-empty: **FW-04**, FW-06; empty: FW-09 |
| tablet 768 | FW-05, FW-06, FW-13 | – |
| desktop 1280 | FW-09 | filter-empty, failed: **FW-04**; empty: FW-09; background, waiting: pass |
| wide 1920 | pass | – |

Desktop pass evidence: the "Waiting on you · 3" group comes first. The status, origin, started by, started and duration columns line up. All ten origin badges plus "Unknown" appear. The count reads "12 of 58 runs", the pager reads "Page 1 of 3", and the last row is "Migrate settings page". At mobile the restacked rows are readable, each a labelled block ("STATUS … Review", "RUN" with kind badge and title).

### 3. run-metrics.html (FR2)

| Viewport | default | other states |
|---|---|---|
| mobile 375 | FW-05, FW-06 | custom: FW-16, FW-06; no-cost: FW-06; empty: pass |
| tablet 768 | FW-06, FW-13 | – |
| desktop 1280 | FW-07 | custom: FW-16; no-cost, empty: pass |
| wide 1920 | FW-07 | – |

Desktop pass evidence: the three metric cards each show a value, a per-run figure, a definition and an excluded count. The table footer reads "Totals · 16 runs … $12.40 partial", "n/a (no turns)" is shown, and "not reported" replaces USD in the no-cost state. At mobile the totals row restacks, and "3.1M / 0.5M / 1.2M (1 excluded)" wraps without clipping.

### 4. improvement-inbox.html (FR4)

| Viewport | default | other states |
|---|---|---|
| mobile 375 | pass | filed-form, dismiss-confirm: FW-10; github-down, pr-missing, resolved, empty: pass (empty: FW-12) |
| tablet 768 | FW-13 | – |
| desktop 1280 | FW-11 | filed-form, dismiss-confirm: FW-10; resolved, github-down, pr-missing: pass; empty: FW-12 |
| wide 1920 | pass | – |

Pass evidence: the strip reads "50% Approval rate · 2 approved ÷ 4 resolved". github-down shows the banner "GitHub can't be reached…", the badge "PR #212 open (as of 14:02)" and "last refreshed 20 Nov 14:02". pr-missing shows the "PR not found" badge plus Dismiss. resolved shows two Approved and two Rejected entries with their resolutions. empty shows "–" and "No proposals yet". At mobile the action rows stack to full-width 44px buttons.

### 5. workflow-definition.html (FR8)

| Viewport | default | other states |
|---|---|---|
| mobile 375 | pass | unresolved, not-found: pass |
| tablet 768 | FW-13 | – |
| desktop 1280 | pass | unresolved, not-found: pass |
| wide 1920 | pass | – |

Pass evidence: every step card lists id, name, role alias, provider · model, effort, skill, allowed tools, MCP servers, secrets and container, with a link like `implement-plan.yaml:54`. Foreach and loop children sit in the well of their parent, two levels deep at 3.3. unresolved replaces provider · model with "role @executor is not configured" on steps 3.1, 6.1 and 6.2 only. not-found shows "Workflow not found" with the misspelled `implement-plann`. At mobile the topbar wraps cleanly to 108px because this page sets `flex-shrink:0` (contrast FW-05). The static mono chips at 23px are not controls, so they are not counted as targets.

## Findings

**FW-01 – P1 – work-navigation · system-open · mobile (drawer open)**
- **Wrong**: in the open drawer, expanding System pushes Timeline, Scheduling and Projects below the screen. The last entry's bottom is at 786px on a 667px screen. The rail is `overflow: visible`, so no scroll reaches them. The scrolling middle (`.rail-scroll`) also collapses to 8px, so Pinned, Channels, Running, Active workflows and Chats disappear. Navigation is missing on mobile whenever System is open, which happens on every System page because `systemActive` forces the menu open.
- **Where**: `factory-work.css:21` (`.rail` flex column, no overflow), `:35` (`.rail-scroll` `min-height:0`), `:39` (`.system`, no height cap), `:124` (mobile drawer); `factory-work.js:58` (`open` when `systemActive`).
- **Evidence**: `screenshots/work-navigation-system-open-mobile.png`.
- **Fix**: at ≤768px give the drawer `overflow-y:auto` and let `.rail-scroll` keep its content height inside it, or cap `.system nav` with `max-height` and `overflow-y:auto`.

**FW-02 – P2 – work-navigation · default (any state) · mobile, tablet**
- **Wrong**: the "Entries" table restacks into scattered fragments. Every `td[data-label]` is `display:flex; justify-content:space-between`, so each text run, `<code>` and link inside a cell becomes its own flex item. You get "runs-list.html   (   /runs   )" spread across the row. "Existing /workflows ; a definition opens workflow-definition.html" breaks into columns, and the link runs past the card edge (right edge at 391px on a 375px viewport) and is clipped. "Waiting on you" and "+ count" are pushed apart.
- **Where**: `factory-work.css:137`; `work-navigation.html:92-95`.
- **Evidence**: `screenshots/work-navigation-mobile.png` (Entries box).
- **Fix**: wrap each cell's value in one element (run-metrics already does this with `.run-cell`). Alternatively, render `td[data-label]` as a two-column grid (`grid-template-columns: max-content 1fr`) with `overflow-wrap:anywhere` on the value.

**FW-03 – P2 – work-navigation · all 9 states · mobile, tablet**
- **Wrong**: the page's subject is the rail, and the rail is off-canvas at ≤768px. Switching among the nine states leaves the visible page identical. The proto-bar note says "The rail on the left is the subject", but at mobile there is no rail on the left. A reader checking mobile sees no state change unless they think to open ☰.
- **Where**: `work-navigation.html:34`, `:126-141`; `factory-work.css:124`.
- **Fix**: on this page, open the drawer by default at ≤768px (add `drawer-open` on load), or reword the note to "open ☰ to see the rail on mobile".

**FW-04 – P2 – runs-list · filter-empty (and failed) · mobile, desktop**
- **Wrong**: the state named "Filter with no matches" shows three waiting rows, the count "3 runs", and then "No failed runs." under a Failed group. The failed state counts "4 runs", which is 3 waiting plus 1 failed. The design note justifies this as "Waiting rows … ignore both the status filter and the background toggle (FR6)". FR6 only says waiting rows show "whatever the toggle", and says nothing about the status filter. The wireframe either extends FR6 without saying so or misreads it, and the count reads as wrong either way.
- **Where**: `runs-list.html:81` (count), `:93-132` (waiting rows shown in failed and filter-empty), `:322` (note).
- **Evidence**: `screenshots/runs-list-filter-empty-desktop.png`.
- **Fix**: settle the rule in the PRD or Decisions Log first. If waiting rows do ignore the status filter, split the count ("0 failed · 3 waiting on you") and call the state "No failed runs". Otherwise hide the waiting group under the Failed filter and show a true empty table.

**FW-05 – P3 – runs-list, run-metrics (every page without a local override) · all states · mobile, tablet**
- **Wrong**: `.topbar` flex-shrinks from 56px to 44px, so the 44px "New task" and "Run workflow" buttons fill it with no padding. The button top (113.5px) runs over the proto-bar's dashed border (114.5px).
- **Where**: `factory-work.css:46`; `workflow-definition.html:10` already adds `flex-shrink:0` locally.
- **Fix**: move `flex-shrink:0` into the shared `.topbar` rule and drop the local override.

**FW-06 – P3 – runs-list, run-metrics, work-navigation drawer · mobile**
- **Wrong**: these controls are under 44px tall at 375px:
  - "Show background runs" `button.switch` (20px).
  - Pager "Previous" and "Next" `.btn.sm` (28px) on runs-list and run-metrics.
  - "Clear filter" (28px, filter-empty).
  - Drawer `.rail-attention` (36px) and `.system summary` (40px).
- **Note**: improvement-inbox raises `.btn.sm` to 44px locally, which is the conflicting pattern; the shared rule should win.
- **Where**: `factory-work.css:130`; `runs-list.html:13`, `:74-75`, `:297`, `:304-308`; `run-metrics.html:206-210`; `improvement-inbox.html:39`.
- **Fix**: add `.btn.sm, .switch, .rail-attention, .system summary` to the shared mobile `min-height:44px` rule and remove the inbox's local rule.

**FW-07 – P3 – run-metrics · all states · desktop, wide**
- **Wrong**: List and Metrics are two tabs of one "Runs" page, but only the List tab's topbar carries "New task" and "Run workflow". Switching tabs makes the page actions disappear.
- **Where**: `run-metrics.html:51-54` against `runs-list.html:47-54`.
- **Fix**: give both tabs the same topbar.

**FW-08 – P3 – all pages · wireframe bar**
- **Wrong**: the state select is labelled "Rail state" (work-navigation), "Page state" (run-metrics) and "State" (the other three). The brief and the other pages call it "state".
- **Where**: `work-navigation.html:22`, `run-metrics.html:37`.
- **Fix**: use "State" everywhere.

**FW-09 – P3 – runs-list, run-metrics, shared rail · several states**
- **Wrong**: the shared rail's live rows contradict the page data:
  - The rail shows "Add retry to webhook sender 04:12" as running, while the runs list has it in Review.
  - The rail shows "Fix flaky login test · review", but that task is not in the runs list's waiting group.
  - In runs-list `empty` ("No runs yet") the rail still lists two running tasks and an active workflow.
  - run-metrics shows the "Billing export" workflow run accepted in 2h 14m, while the runs list has it "Awaiting approval · 5h 02m so far".
- **Where**: `factory-work.js:31-37`; `runs-list.html:335-341`; `run-metrics.html:147-153`.
- **Evidence**: `screenshots/runs-list-empty-desktop.png`.
- **Fix**: align the rail fixture and the metrics rows with the runs-list rows, and pass `tasks:false, workflows:false`-style empty live sections in the empty state.

**FW-10 – P3 – improvement-inbox · filed-form, dismiss-confirm · mobile, desktop**
- **Wrong**: the only change in these states is inside proposal card 2 (the filed form) or card 3 (the confirm bar, at y≈1080 on desktop). Both are below the fold at 667px and 800px, so loading the state shows an unchanged first screen.
- **Where**: `improvement-inbox.html:184-191`, `:225-229`.
- **Fix**: on `wireframe:state`, scroll the first state-specific `[data-show]` element into view, or note in the proto bar which card changes.

**FW-11 – P3 – improvement-inbox · default · all**
- **Wrong**: the proto note says "Dismiss … also switch[es] states", but the issue draft's Dismiss is an inert `<button>`. Only the patch draft's Dismiss links to `#state=dismiss-confirm`.
- **Where**: `improvement-inbox.html:182` against `:223`.
- **Fix**: make it `<a class="btn ghost" href="#state=dismiss-confirm">`, or reword the note.

**FW-12 – P3 – improvement-inbox · empty · mobile, desktop**
- **Wrong**: the CTA "Run the improvement workflow" links to `workflow-definition.html`, which that page itself describes as read-only: "no Run button here; launching stays on the Workflows page". The CTA leads somewhere the action cannot be taken.
- **Where**: `improvement-inbox.html:347`; `workflow-definition.html:319`.
- **Fix**: point the CTA at the Workflows launch (for example `workflow-list.html`), or relabel it "View the improvement workflow".

**FW-13 – P3 – all pages · tablet 768**
- **Wrong**: the breakpoint is `max-width:768px`, which includes 768. A 768px tablet therefore gets the drawer and the stacked card rows, with wide empty gutters beside the labels. Every design note says "under 768px".
- **Where**: `factory-work.css:123`, plus the page-level `@media (max-width:768px)` blocks.
- **Fix**: use `max-width:767.98px` (or `<768px` media range syntax) everywhere, or change the notes to "≤768px" if the tablet layout is intended.

**FW-14 – P3 – all pages · mobile, drawer open**
- **Wrong**: the drawer is `position:fixed; inset:0 auto 0 0`, so it covers the grey wireframe bar. The state select cannot be reached while the drawer is open.
- **Where**: `factory-work.css:124`.
- **Fix**: start the drawer below `.proto-bar`, or raise the proto bar's `z-index` above the drawer.

**FW-15 – P3 – runs-list · all list states · mobile**
- **Wrong**: the filter chips scroll sideways (411px of content in 319px). "Completed" is fully hidden with no fade or partial chip to hint that more exists. run-metrics wraps its chips instead. That is two patterns for the same component; wrapping is the newer one and has no hidden-chip risk.
- **Where**: `factory-work.css:72`; `runs-list.html:11`, `:64-73` against `run-metrics.html:11`.
- **Fix**: let `.toolbar .chips` wrap at ≤768px as run-metrics does, or keep the scroll and add an edge fade.

**FW-16 – P3 – run-metrics · custom · mobile, desktop**
- **Wrong**: the "Custom range" state fills the From and To fields with 2026-10-21 and 2026-11-20, exactly the Last 30 days range. The count, cards and rows match the default state, so the state does not show what a custom range changes.
- **Where**: `run-metrics.html:70-71`, `:84`.
- **Fix**: use a different range (for example 1–14 Nov) with its own count line and fewer rows.

## Missing states

- **runs-list**:
  - No state shows the Running or Completed filter, although FR6 requires both filters and the chips exist.
  - The FR7 edge case "two improvement runs overlap → the second is skipped or refused" has no run row with a skipped or refused status. The note sends statuses outside the four chips to "All" but draws none.
- **run-metrics**: no state shows the project or kind filter applied. FR2 lists both as inputs. Optional; no FR2 acceptance criterion depends on it.
- **improvement-inbox**:
  - FR4 AC3 "patch draft marked applied → Resolved as approved" has no example in Resolved: the four resolved items are a filed issue, a merged PR, a closed PR and a dismissed issue draft.
  - No state shows Needs review empty while Resolved has items. "empty" only covers the case where no proposals exist at all.
  - The Edge Case "cited run deleted → shows 'deleted run'" exists only inside a collapsed `<details>`, so no state renders it without a click.
- **work-navigation**: none. FR5 AC1–AC5 are each covered: the four entries, the count, System without Tasks and Workflows, the visibility rules (tasks-off, workflows-off, both-off), and Improvements with an empty inbox via improvement-inbox `empty`.
- **workflow-definition**: none. Every FR8 field, the "set at run time" mark, name-only secrets, unresolved and not-found are shown.

## Verdict

**Fail**: 1 P1 (FW-01, System entries unreachable in the mobile drawer), 3 P2 (FW-02, FW-03, FW-04) and 12 P3. There is no horizontal page scroll anywhere, and every region was judged.

## Remediation (2026-11-20 16:47 CET)

Fixes applied by the authoring session after this report, then re-checked by that same session, not by an independent
reviewer. Re-check method: the built-in browser at 375×667 over `http://localhost:8931`, every state of every page
switched by script, reading `scrollWidth`, visible rows and control heights; plus a look at the re-captured images.
The 20 default captures in `screenshots/` were re-taken after the fixes; the four finding captures above show the state
before them, and three `*-fixed.png` captures show it after.

| Finding | Status | What changed | Evidence |
|---|---|---|---|
| FW-01 (P1) | Fixed | At ≤768px the whole drawer scrolls and the chat list keeps its content height | system-open at 375×667: 7 System entries, last one ends at 667 of 667 after scrolling; chat list 478px high (was 8px). `work-navigation-system-open-mobile-fixed.png` |
| FW-02 (P2) | Fixed | Each Entries cell wraps its value in one element; values wrap inside the cell | 0 elements past the right edge at 375px |
| FW-03 (P2) | Fixed | The page opens the drawer by default at ≤768px and the note says so | `drawer-open` set on load at 375px |
| FW-04 (P2) | Fixed | A status filter now applies to waiting rows; only the background toggle is ignored, as FR6 says. `failed` shows 1 row and "1 run"; `filter-empty` shows a true empty table and "0 runs" | Scripted row counts per state. `runs-list-failed-desktop-fixed.png`, `runs-list-filter-empty-desktop-fixed.png` |
| FW-05 | Fixed | Topbar no longer shrinks; it wraps | Topbar 58px at 375px on run-metrics |
| FW-06 | Fixed | Switch, small buttons, pager and drawer controls take 44px at ≤768px | 0 controls under 44px in any state of runs-list, run-metrics, improvement-inbox at 375px |
| FW-07 | Fixed | Metrics tab carries the same topbar actions as List | – |
| FW-08 | Fixed | The select is labelled "State" on all five pages | – |
| FW-09 | Fixed | Rail sample rows match the runs-list data | – |
| FW-10 | Open | The filed-form and dismiss-confirm changes sit below the first screen at mobile | Accepted: both are reached by the buttons that trigger them |
| FW-11 | Fixed | The wireframe note names the two buttons that switch state | – |
| FW-12 | Fixed | The empty inbox's action links to the Workflows page, where launching lives | – |
| FW-13 | Fixed | Notes read "768px and below" | Wording only; the breakpoint stays inclusive, like the canon touch tier |
| FW-14 | Fixed | The wireframe bar stays above the open drawer | State select is the top element at its own position with the drawer open |
| FW-15 | Fixed | Chips wrap on every page | – |
| FW-16 | Fixed | The custom state shows a different date range | – |

Missing states: a resolved "patch applied" proposal was added (inbox now 3 approved ÷ 5 resolved = 60%), and the
evidence list holding "deleted run" is open by default. Not added: Running and Completed filter states (same mechanics
as Failed), a metrics state with a project or kind filter applied, and an inbox state with nothing to review but
resolved items. A skipped scheduled fire is left to planning (note on runs-list).

**Verdict after remediation**: no open P1 or P2. One P3 open (FW-10).
