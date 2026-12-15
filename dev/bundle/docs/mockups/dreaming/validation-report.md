# Dreaming mockup validation

**Pass after fixes.** Zero open P1 or P2 findings in the reviewed mockup.

This review covers the five journeys in [the inventory](inventory.md) against [0.31 A9 and Dreaming](../../specs/0.31/prd.md#dreaming) and the frozen Afterglow design system. Headless Chrome 159 opened the four HTML files directly from disk. The browser exercised the controls by pointer and keyboard and reported zero uncaught errors or HTTP(S) requests. All 30 links in the hub reached their intended example.

## Layout evidence

| Page and visible landmarks | 375×667 | 768×1024 | 1280×800 | 1920×1080 |
|---|---|---|---|---|
| Hub. “Open reviews” leads the four entries. Example links and the design-system stamp remain reachable by scrolling. | [Mobile](screenshots/index-mobile.png) | [Tablet](screenshots/index-tablet.png) | [Desktop](screenshots/index-desktop.png) | [Wide](screenshots/index-wide.png) |
| Memory. “Owner only” and the collection revision precede “Proposed changes”. Current and proposed values stack at touch widths. Wider screens place “Original messages” alongside the comparison. | [Mobile](screenshots/memory-mobile.png) | [Tablet](screenshots/memory-tablet.png) | [Desktop](screenshots/memory-desktop.png) | [Wide](screenshots/memory-wide.png) |
| Scheduling. “Run now” and “Pause” fit in the job row. Next run includes CET. History shows “2 new · 1 reread”, deferred work, counts and cost. | [Mobile](screenshots/scheduling-mobile.png) | [Tablet](screenshots/scheduling-tablet.png) | [Desktop](screenshots/scheduling-desktop.png) | [Wide](screenshots/scheduling-wide.png) |
| Conversation. “Awaiting Blair’s confirmation” heads the preview. Exact text, effective date, destination and who can read it precede “Publish to eng”. Actions stack at touch widths. | [Mobile](screenshots/conversation-mobile.png) | [Tablet](screenshots/conversation-tablet.png) | [Desktop](screenshots/conversation-desktop.png) | [Wide](screenshots/conversation-wide.png) |

Additional views show the [mobile drawer](screenshots/shell-drawer-mobile.png), [reject confirmation](screenshots/memory-reject-mobile.png), [saved with search catching up](screenshots/memory-saved-mobile.png), [blocked reversal](screenshots/memory-reversal-blocked-mobile.png), and light mode [settings](screenshots/scheduling-settings-mobile-light.png) and [publication](screenshots/conversation-publication-mobile-light.png).

The 16 principal views have zero root horizontal overflow. At 375 px the enabled main actions in 16 sampled views were 44–48 px high. The copied token, component and icon stylesheets and mascot asset match the Afterglow sources byte for byte. The mockup adds composition rules, including a 1024 px breakpoint for the Memory comparison, and uses existing color tokens.

## Journey evidence

| Journey | Browser checks |
|---|---|
| Opt in and run | Off → Memory settings → first run → pause → manual run. The duplicate trigger is disabled while running. The result preserves pause until Resume. Checked restart-required, zero calls for an empty run, no findings, unavailable cost, deferred work and interruption. |
| Inspect and decide | Pending set opens both changes and the exact message at 08:40. The return restores focus to that citation. Cancel rejection restores the Reject action. Confirm rejection presents an unchanged corpus and no pending sets. The separate team notes route has read-only source navigation. An unavailable proposal returns to a list without its content. |
| Resolve and reverse | Explicitly reopen both the newer-source and competing-edit examples. The newer cancellation has no approval action. The competing-edit preview names its new base. The interrupted-save branch resolves a saved outcome once, displays search catching up, then shows the index current. Cancel and commit reversal are separate. A conflicting reversal opens the current entries. |
| Session summary | Request notes, open each of the three exact messages and return to the focused citation. The in-conversation action opens the same two-change review and returns to the summary. Checked no findings, unavailable source and retry after failure. |
| Publish in the thread | From the original thread, open the summary, publication preview, supporting message and original preview. Cancel and publish separately. Changed wording and public audience each open a fresh preview. Newer evidence opens the cancellation without a publish control. Wrong sender, filtered wiki, lost access and repeated confirmation each have a distinct outcome. |

## Accessibility and findings

Axe 4.12.1 reported zero WCAG 2 A/AA violations over 24 states in both themes after theme transitions settled. Its gradient contrast results required manual review. Representative painted control edges were measured with Canvas. “Pause” measured 3.91:1 in dark and 4.26:1 in light, and “Reject change set” measured 4.51:1 and 3.69:1 against their surrounding surfaces. The enabled menu icon uses foreground contrast for its affordance. The measured gradients, 44 px controls, visible state labels and tested focus transitions are design evidence. Assistive technology, physical touch devices and live channel behavior were outside this mockup check.

| Initial finding | Retest |
|---|---|
| P2 · Drawer opened with focus on the document body. | At 375 px focus now lands on Close sidebar, Tab and Shift+Tab wrap inside the drawer, Escape restores the opener, and System navigation reaches Scheduling. |
| P2 · Run now border measured 2.53:1 dark and 2.27:1 light. | Canonical primary treatment gives a 9.19:1 dark and 7.02:1 light boundary. |
| P2 · Returning from unavailable review exposed the original pending card. | The return now shows an empty list without the source title or proposed text. |
| P2 · Returning from a competing edit, newer evidence or reversal conflict reopened an actionable stale fixture. | All 16 return or tab checks preserved the outcome or omitted the stale set. The applied list offers “Why reversal is blocked” and the current entries stay inspectable. |
| P3 · Scheduling counted the earlier reread as another newly reviewed exchange. | “2 new · 1 reread” matches the Memory coverage. |
| P3 · Opening the reject confirmation left the last 16 px of its buttons below the mobile viewport. | The bar scrolls into view. Both 44 px controls end above the 667 px boundary. |
