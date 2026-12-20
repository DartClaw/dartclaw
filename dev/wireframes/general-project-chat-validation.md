# General and project chat wireframe validation – 2026-09-25

**Current verdict: source review passed; visual recheck pending.** The second source and journey review found and corrected gaps missed by the first layout pass. A separate reviewer found no remaining source behavior defect in the named scope after the fixes. The earlier screenshots do not validate the revised files. These are prototype checks, not application QA results. Reference: the S13 general-chat/project-context contract and the project visual-validation workflow.

## Second pass – journey and state coherence

Reviewed against FR12/P1–P5 and S13/S01, S03–S08. A separate reviewer checked both HTML files and the requirements.

Both pages now load `general-project-chat.css` and `general-project-chat.js`. The following corrections are present in source; their rendered layout and real browser interactions are still unverified.

| Priority | Finding in the first revision | Required correction |
| --- | --- | --- |
| P2 | General chat had no configured-project state or route into the project-chat prototype. The two pages used different shells. | Show the same navigation and conversation structure; connect general and project chats with working links. Keep the fresh no-project state. |
| P2 | Mobile project navigation omitted the selected chat and New chat in Website. | Expose the same named-project entry actions at desktop and mobile widths. Global New chat stays general. |
| P2 | Move destinations and confirmation were inert, with no selected or current destination treatment. | Demonstrate ordinary-chat moves in both directions, preserving history and the typed draft, adding a marker only on a successful change. |
| P2 | The unavailable-project recovery action was inert and Send looked enabled. | Explain why sending is blocked and make move-to-general recovery usable. |
| P2 | Current-project unavailability and a rejected unavailable destination were not distinguished. | Keep separate fixtures: the former pauses Send and offers recovery; the latter names the unavailable destination, blocks confirmation, and retains the previous association/draft. Choosing an available destination clears that refusal. |
| P2 | Context details promised the working directory without showing it. | Show a concrete example path inside context details. |
| P2 | Reference and stale-context refusals were not represented. | Name a failing reference and its correction; show stale-context refusal without silently changing the chat or draft. |
| P3 | Agent grouping differed across pages; disclosure arrows were hard-coded. | Keep Agent pinned separately and use disclosure indicators that track their state. |
| P3 | Every project chat claimed it had moved from general, including direct project creation. | Start project-created chats without a move marker. |
| P3 | Opening and closing a dialog did not update the prototype state selector. | Keep the selector and shown state synchronized. |
| P3 | Move copy exposed other-device implementation details, while unrelated inert controls looked functional. | Use concise user-facing copy; distinguish illustrative controls from interactive journeys. |

The source recheck also corrected global New chat opening Agent, same-document navigation failing to change the displayed chat, moved chats appearing in both sidebar groups, and the missing Cookbook new-chat entry. Empty ordinary chats remain eligible to move; no first-message prerequisite was added. Shared CSS specifies 44px minimum controls, stateful disclosure indicators, a mobile drawer bounded by the remaining viewport, and scrollable dialogs and context details.

**Executed checks:** `node --check dev/wireframes/general-project-chat.js` and private `git diff --check` exited 0. The S13 artifact validator passed plan schema, all twelve preserved prior story records, required context paths/anchors, nine scenarios, four structural criteria, ten tasks, and coverage/size checks. The later FR12/P6 clarification excludes legacy transition UI and uses fresh conversation state; there is no additional legacy wireframe to validate. No application build or test suite was run for these wireframe-only changes.

**Rehearsal paths:**

- In General chat, choose the outside **Projects → Website and Cookbook configured** fixture. The sidebar then links to named project chats; Agent and global New chat remain general.
- Choose Weekend plans, type a draft, then Move chat. Move into a project and back; the same-page draft/history remain, and the selected chat changes sidebar groups.
- Use New chat in Website or New chat in Cookbook to open the matching empty project fixture. Global New chat opens an empty ordinary general fixture.
- The outside Scenario selector demonstrates pending work, invalid draft reference, stale context, unavailable destination, and unavailable current-project recovery. Current-project unavailability is available only while a project is selected.

These are fixed example fixtures, not a persisted app. Page navigation reloads the examples; messaging, search and attachment controls display illustrative feedback. System → Add project opens the existing project-management wireframe. Project CRUD, cross-page draft storage, and old-Agent cutover are not simulated here.

**Visual blocker:** opening the local `file://` prototype through the browser tool was rejected by its security policy. No alternate browser surface, HTTP preview, or renderer was used to bypass that rejection. Consequently, the revised desktop, wide, tablet, mobile, drawer, context-popover and dialog states are **not judged visually** in this pass. Fresh screenshots and interaction checks are required before restoring a validated status.

## First pass – historical evidence only

The evidence below applies to the earlier revision. Its initial pass verdict did not establish navigation completeness, and it does not cover the second-pass changes.

## Coverage and evidence

Used the in-app browser through `cua_repl` against `http://127.0.0.1:8766/general-chat.html` and `/project-chat.html`. Captured and inspected representative screenshots and measured DOM geometry for every state at desktop 1280×800, wide 1920×1080, tablet 768×1024, and mobile 375×667. The project states were project chat, move dialog, blocked move, and unavailable project; the general states were Agent and an ordinary chat. Browser error logs were empty on both pages. The HTML uses no external assets. Network-request inspection was unavailable in the documented CUA interface.

| Page and states | Desktop 1280×800 | Wide 1920×1080 | Tablet 768×1024 | Mobile 375×667 |
| --- | --- | --- | --- | --- |
| General: Agent, ordinary chat | Pass. Full-height rail; header, greeting/chat, and composer visible. Document width/height 1280×800. | Pass. Rail and composer remain aligned; document 1920×1080. | Pass. Drawer closed initially; header and composer visible; document 768×1024. | Pass. Drawer closed initially and closes after choosing a chat; 44px or taller visible controls; header at y=0, composer bottom y=647; document 375×667. |
| Project: project, move, blocked, unavailable | Pass. Project rail and conversation visible; dialogs fit (move y=154–646, blocked y=305–495); document 1280×800. | Pass. App remains 1200px wide and centered; dialogs fit; document 1920×1080. | Pass. Mobile navigation treatment; dialogs fit; transcript and composer remain distinct; document 768×1024. | Pass. No horizontal overflow; all visible controls at least 44px tall. Move dialog y=44–623 after copy revision; blocked dialog fits. Navigation opens as an overlay while composer remains at y=444–653. Unavailable notice sits inside the scrollable transcript, which retains 180px of height. |

The general Agent and ordinary-chat main surfaces contain no project terminology or project badge. The project page shows a Website badge, an explicit move-history marker, and the Website context disclosure. The move dialog offers General chat as a destination and explains history, file references, other-device drafts, and unavailable-destination behavior. The blocked state covers held, queued, and running work and says to finish or cancel it. The unavailable state preserves the visible composer and provides a move action.

## Defects fixed and rechecked

- **P2 – General navigation:** desktop `<details>` initially produced an unwanted strip and a short rail; mobile started with the drawer obscuring chat. The drawer now opens on wide layouts and closes on tablet/mobile, with a full-height desktop rail. Chat selection closes the mobile drawer. Rechecked at all four widths.
- **P2 – General chat framing:** the prototype's outside navigation caused hash selection to scroll the header out of view on mobile. Removed the outside link; Agent and ordinary chat now keep the header at y=0 and the composer in view. Rechecked by selecting the ordinary chat at mobile and in the four-width matrix.
- **P2 – Product hierarchy:** the ordinary general state displayed project wording and a Move to project option despite the fixture containing no configured project. Removed both; Add project remains under System. The project page's dialog demonstrates the move destination. Rechecked both general states.
- **P2 – Project mobile navigation:** expansion previously pushed the composer out of the clipped app frame. It is now an overlay; the composer stays at y=444–653 while the menu is open. Rechecked at 375px.
- **P2 – Project conversation:** a redundant working-directory banner consumed transcript space; user and assistant bubble placement was reversed. Removed the banner and corrected bubble ownership. The unavailable notice now lives inside the scrollable transcript instead of shrinking it. Rechecked desktop and mobile screenshots.
- **P3 – Labels and touch targets:** removed the provider taxonomy line, shortened move disclosure text, and raised navigation/context controls to at least 44px. DOM measurements found no visible control below 44px at 375px; the desktop System link measures 44px after correction.

**Limitations:** CUA displayed screenshots and returned image bytes but documented no file-save operation, so this report has no durable PNG paths. Tablet and wide alternate-state judgments rely on captures plus geometry; representative page screenshots were visually inspected. Prototype buttons marked as controls were not tested as application behavior. No full accessibility or production-app claim is made.
