# S12: Improvement Inbox

**Plan**: dev/bundle/docs/specs/0.29/plan.json
**Story-ID**: S12

## Feature Overview and Goal

**Intent**: A proposal the improvement workflow raises is worth nothing until the owner sees it, judges it and closes it. Without one place to do that, the owner cannot tell whether the proposer earns its keep, and the success metric of 25% merged or filed has no figure behind it.

**Expected Outcomes**:

- [OC01] The owner opens Improvements from the Work group and sees each proposal under Needs review or Resolved. Each shows its problem, fix, target, project, the runs it cites (each linked, or "deleted run"), its state and its PR or draft.
- [OC02] Opening the inbox brings each open PR proposal's state from GitHub: merged is approved, closed without merge is rejected, and a missing PR reads "not found". When GitHub cannot be reached, the page still renders, with the last known state and the time it was last refreshed.
- [OC03] The owner settles a draft in its own row: marks an issue draft filed (optionally with the issue URL) or a patch draft applied, which approves it, or dismisses it after a confirmation, which rejects it. The page shows the approval rate as approved ÷ resolved with both counts.
- [OC04] With no proposals the inbox shows its empty state, and the entry exists wherever proposals can exist.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from this repo. This story executes on the 0.29 branch in the main `../dartclaw-public` checkout. Proof and Verify targets are relative to the public root (`packages/...`, `dev/...`) and run from that checkout. Paths starting `docs/` are in this repo and arrive in the exported bundle under `dev/bundle/docs/`.

- `docs/specs/0.29/plan.json`: the `sharedDecisions` "Proposal record and intake", "Seed ownership" and "Impact ledger, merge rules and checkout" bind this story.
- `docs/specs/0.29/s10-improvement-signals-and-proposal-intake.md#architecture-decision`: the proposal row types, the four remote status values, and `ImprovementProposalRepository`'s `listProposals`, `getProposal`, `recordPullRequestState` and `resolveDraft`. This story uses them unchanged.
- `docs/specs/0.29/s07-work-navigation-and-list-consolidation.md#architecture-decision`: the `work` nav group. Its scenario S04 is the seam this story uses.
- `docs/specs/0.29/s06-runs-list.md#architecture-decision`: the run hrefs, run titles and the kind labels Task and Workflow run.
- `docs/specs/0.29/prd.md#fr4-improvement-inbox`: the five criteria.
- `docs/specs/0.29/prd.md#fr5-work-first-navigation`: the Improvements entry and its empty inbox (the last criterion). Story S07 owns the rest.
- `docs/specs/0.29/prd.md#edge-cases`: the rows for a deleted cited run, a missing PR, and feedback text carrying instructions.
- `docs/specs/0.29/prd.md#user-flows`: flows 1, 2 and 4 walk this page.
- `docs/specs/0.29/prd.md#decisions-log`: the rows "Proposals are a PostgreSQL record with state refreshed from GitHub", "Patch drafts resolve as applied or dismissed", and "A proposal the host cannot publish becomes a patch draft … adds no inbox action".
- `docs/wireframes/improvement-inbox.html`: states via `#state=<name>`, with the shared `factory-work.css` and `factory-work.js`, exported with the bundle so it renders styled. The wireframe fixes structure, copy and states, and its closing design notes map each region to a design-system component. Its sample counts are illustrative.
- `docs/wireframes/factory-work-validation.md`: § Remediation records FW-06 (44px controls come from the shared rule) and FW-12 (the empty state's action opens Workflows). § Missing states lists the states scenario S10 settles.
- `../dartclaw-public/dev/design-system/DESIGN.md`: visual style. The wireframe's grayscale is never a style instruction.
- `docs/specs/0.29/preflight/publish-and-inputs.md#the-publish-path-today`: the PR-creation bullet. `PrCreator` has no GET.
- `../dartclaw-public/dev/architecture/task-execution-architecture.md#55-remotepushservice-and-prcreator-external-projects`: the client contract this story extends.


## Acceptance Scenarios

"The inbox fixture" is projects `website` (named "Website", remote `https://github.com/acme/website.git`, `credentialsRef` `gh`, a present `github-token` entry `gh`), `cookbook` and `intranet`, holding these proposals, newest first within each tab:

| Tab | Proposal | Kind | Target | State and record |
|---|---|---|---|---|
| Needs review | A "Implementation starts before the project's skills are read", `website` | `pull_request`, URL `https://github.com/acme/website/pull/212` | project file `workflows/implement-story.yaml` | open, remote status `open`, refreshed 20 Nov 14:02 |
| Needs review | B "Review step reports style nits as gating findings", `cookbook` | `issue_draft` | AndThen skill `andthen:review` | open; cites 4 runs, one of them a task since deleted |
| Needs review | C "Spec step omits the test plan section", `intranet` | `patch_draft` | project file `.agents/skills/spec-notes/SKILL.md` | open |
| Resolved | G | `issue_draft`, URL `https://github.com/IT-HUSET/andthen/issues/87` | `andthen:exec-plan` | approved 15 Nov |
| Resolved | D | `pull_request` `…/pull/198` | project file | approved, remote status `merged`, 12 Nov |
| Resolved | E | `pull_request` `…/pull/201` | project file | rejected, remote status `closed`, 9 Nov |
| Resolved | F | `issue_draft` | `andthen:plan` | rejected 3 Nov |
| Resolved | H | `patch_draft` | project file | approved 1 Nov |

- **S01 [OC01,OC02,OC03] [runtime] On a composed server, the inbox refreshes a PR from GitHub, settles a draft and recounts**
  - **Given** `DartclawRuntime` composed on PostgreSQL with a workflow service and project `website`, a fake GitHub API on a loopback port answering PR 212 as merged, and three proposals: A open for #212, B an open issue draft, and a rejected patch draft
  - **When** the operator opens `/improvements` twice, then marks B filed with `https://github.com/IT-HUSET/andthen/issues/87`
  - **Then** the rail's last Work entry is "Improvements", linking to `/improvements` and marked current. The fake API received exactly one request, a `GET` for PR 212 with the `gh` token
  - **And** the first page shows "Needs review (1)" holding B, "Resolved (2)" with A Approved as "PR #212 merged <date>", and the strip reads 50% with "1 approved ÷ 2 resolved"
  - **And** after filing, the tabs read "Needs review (0)" and "Resolved (3)", and the strip reads 67% with "2 approved ÷ 3 resolved". B reads "Filed as IT-HUSET/andthen issue 87 on <date>", and its stored record is approved with that URL

- **S02 [OC01] Needs review shows each open proposal with its evidence, state and next step**
  - **Given** the inbox fixture, with GitHub answering #212 as open
  - **When** `/improvements` renders
  - **Then** the tab "Needs review (3)" is current, beside "Resolved (5)", and it lists A, B and C in that order. Each card has its problem as the heading and "Fix" with its fix. Target reads "Project file `workflows/implement-story.yaml`" or "AndThen skill `andthen:review`". Project shows the project's name. Raised shows a relative time and a link to `/workflows/<runId>` labelled "<definition name> run". Evidence is a chip, "3 runs" or "4 runs", that opens the list of cited runs
  - **And** each cited run shows its kind (Task or Workflow run), its title linking to its detail page, and the date of its citation. B's deleted task reads "deleted run", with no link
  - **And** A carries the badge "PR #212 open", an "Open PR #212" link that opens the PR in a new tab, and the note "Approve by merging the PR; close it to reject." A has no approve control
  - **And** B carries "Issue draft", a "View draft" disclosure with its title (the body's first line), its body and Copy, then "Mark as filed" and "Dismiss". C carries "Patch draft", a "View patch" disclosure with its body, then "Mark as applied" and "Dismiss"
  - **And** the strip reads "PR state from GitHub · refreshed <HH:mm>", the time of this load

- **S03 [OC02] Loading the inbox reads each open PR from GitHub by its URL**
  - **Given** four open `pull_request` proposals whose PRs GitHub answers as open, merged, closed without merge, and 404 Not Found, plus the inbox fixture's resolved PR proposals and drafts
  - **When** `/improvements` renders
  - **Then** GitHub is asked once for each of the four open PRs and for nothing else. Each request names the owner, repository and number taken from the PR's URL and carries its project's `github-token`
  - **And** the open one stays in Needs review, with remote status `open` and this load's refresh time recorded. The merged one moves to Resolved as approved, and the closed one as rejected, each with its remote status and resolved time
  - **And** the 404 one stays in Needs review, with remote status `not_found`, the badge "PR not found", the note "The PR was deleted or moved. Dismiss the proposal to clear it." and a Dismiss button

- **S04 [OC02] When GitHub cannot be reached, the page shows the last known state and still renders**
  - **Given** proposal A, last refreshed at 20 Nov 14:02 as open, and in turn: GitHub refusing connections, GitHub answering 502, GitHub answering 401, a GitHub that accepts the connection and never answers, and A's project with no usable `github-token`
  - **When** `/improvements` renders under each
  - **Then** each answers 200 with the banner "GitHub can't be reached. PR states are as of 20 Nov 14:02 and may be out of date." A's badge reads "PR #212 open (as of 14:02)", the strip reads "PR state from GitHub · last refreshed 20 Nov 14:02", and A's state, remote status and refresh time are unchanged
  - **And** with the silent GitHub, the page answers once the read timeout passes, never later
  - **And** a PR proposal never refreshed before reads "PR #<n> (state unknown)", and the banner then reads "GitHub can't be reached. PR states may be out of date."

- **S05 [OC01,OC03] Resolved shows each decision and how it was made**
  - **Given** the inbox fixture
  - **When** `/improvements?tab=resolved` renders, and the tab is pressed from the Needs review page
  - **Then** "Resolved (5)" is current, and G, D, E, F and H are listed in that order with no action controls. G, D and H carry the badge Approved in the success treatment, and E and F carry Rejected in the neutral treatment
  - **And** the resolution lines read "Filed as IT-HUSET/andthen issue 87 on 15 Nov", "PR #198 merged 12 Nov", "PR #201 closed without merge 9 Nov", "Issue draft dismissed 3 Nov" and "Patch draft marked applied 1 Nov". An issue draft filed with no URL reads "Filed on <date>", a dismissed patch draft reads "Patch draft dismissed <date>", and a dismissed PR that was not found reads "PR #<n> not found, dismissed <date>"
  - **And** pressing a tab swaps the inbox's content in place, pushes the tab's URL, and sends GitHub the same refresh a full load would

- **S06 [OC03] The approval rate is approved ÷ resolved, with both counts and never a made-up zero**
  - **Given** the inbox fixture (3 approved, 2 rejected, 3 open), then 2 approved and 1 rejected, then only open proposals
  - **When** `/improvements` renders for each
  - **Then** the first reads 60% and "3 approved ÷ 5 resolved", with a meter at 60% whose label reads "Approval rate 60%, 3 approved of 5 resolved". The second reads 67% and "2 approved ÷ 3 resolved"
  - **And** the third reads "–" and "No resolved proposals yet", with an empty meter, and the page never shows "0%". Open proposals never count

- **S07 [OC03] Marking an issue draft as filed, with or without the issue URL**
  - **Given** the inbox fixture
  - **When** the operator presses "Mark as filed" on B, presses Cancel, presses it again and submits `https://github.com/IT-HUSET/andthen/issues/87`. Separately, the operator submits an empty URL, and then each of `javascript:alert(1)`, `ftp://example.com/x` and `not a url`
  - **Then** pressing the button shows, in B's row in place of its actions, the field "Issue URL (optional)", a "Mark as filed" submit and Cancel. Cancel restores the row
  - **And** the URL submission moves B to Resolved as approved with that URL. The tabs read "Needs review (2)" and "Resolved (6)", the rate updates, and a toast confirms "Marked as filed"
  - **And** the empty submission approves B with no URL
  - **And** each invalid value keeps the form open with the value entered, shows the error "Enter a full https:// URL, or leave it empty." on the field, and changes nothing

- **S08 [OC03] A patch draft is marked applied, and a draft is dismissed after an in-row confirmation**
  - **Given** the inbox fixture, plus an open PR proposal whose last answer is `not_found`
  - **When** the operator presses "Mark as applied" on C. Separately, they press Dismiss on C, press Cancel, then press Dismiss again and confirm. They do the same for B, and for the not-found PR
  - **Then** "Mark as applied" moves C to Resolved as approved, with a toast
  - **And** Dismiss shows, in that row, "Dismiss this proposal? It moves to Resolved as rejected." with Dismiss and Cancel and no dialog. Cancel restores the row. Confirming moves the proposal to Resolved as rejected, with a toast
  - **And** the not-found PR's resolution reads "PR #<n> not found, dismissed <date>"

- **S09 [OC03] An action that does not apply changes nothing and says why**
  - **Given** the inbox fixture, a proposal resolved in another tab since the page loaded, and an id with no proposal
  - **When** the operator marks issue draft B applied, marks patch draft C filed, dismisses PR proposal A (whose PR exists), acts on the already-resolved proposal, and acts on the unknown id
  - **Then** no proposal changes. Each answers status 200 with the inbox content re-rendered and an error toast: "This action does not apply to this proposal" for the first three, "This proposal was already resolved" for the fourth, and "Proposal not found" for the fifth

- **S10 [OC04] The empty inbox and an empty tab say what happens next**
  - **Given** no proposals; then only resolved proposals; then only open ones
  - **When** `/improvements` and `/improvements?tab=resolved` render
  - **Then** with no proposals the strip reads "–" and the tabs read "Needs review (0)" and "Resolved (0)". The page shows the empty state "No proposals yet" with "The improvement workflow raises a proposal when the same correction shows up in 3 separate runs." and the action "Run the improvement workflow" to `/workflows`. It shows no refresh note and sends GitHub nothing
  - **And** with only resolved proposals, Needs review shows "Nothing to review" with "New proposals appear here when the improvement workflow raises one." With only open ones, Resolved shows "Nothing resolved yet" with "A proposal moves here when its PR is merged or closed, or when you file, apply or dismiss its draft." Neither carries an action

- **S11 [OC04] Improvements is a Work entry wherever proposals can exist**
  - **Given** three servers: one on PostgreSQL with the workflow service, one on file storage with the workflow service, and one on PostgreSQL with no workflow service
  - **When** a page renders on each, and `/improvements` is requested
  - **Then** on the first, the Work group's last entry, after Waiting on you, is "Improvements" linking to `/improvements`, which renders. With no proposals it opens scenario S10's empty inbox
  - **And** the other two show no Improvements entry, and `/improvements` answers 404


## Structural Criteria

- **SC01** Outside tests, proposals change state only through `ImprovementInbox`: only `improvement_inbox.dart` calls `recordPullRequestState` and `resolveDraft`. The page reads proposals only through `ImprovementInbox`.
- **SC02** The page treats proposal text as data. Problem, fix, target, draft body and both URLs render escaped, and a link renders only for an `https` URL.
- **SC03** This story edits none of `sidebar.dart`, `sidebar.html`, `service_wiring.dart`, `harness_wiring.dart`, `service_wiring_mcp_tools.dart` or `workflow_service.dart`, and none of the `/api` route files.
- **SC04** The documents in the impact ledger describe the inbox and the PR state read.
- **SC05** `dart run dev/tools/arch_check.dart` and the per-file limit pass on the finished tree.


## Scope & Boundaries

### Work Areas
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/task/pr_creator.dart` and `task_exports.dart`: the ledger's Public API line
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/improvement/improvement_inbox.dart` (new): refresh, snapshot and actions
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/web/pages/improvements_page.dart` (new) and `web/system_pages.dart` (registration)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/templates/`: `improvements.html` and `improvements.dart` (new), `loader.dart#expectedTemplates`
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/static/`: `controllers/dc_improvements_controller.js` (new), `controllers/index.js`, `app.css` (page-local rules); `lib/src/generated/embedded_assets.g.dart` (regenerated)
- `../dartclaw-public/packages/dartclaw_runtime/lib/src/`: `server_deps.dart`, `server_composition.dart` and `runtime/service_wiring_builder.dart`, per the ledger's Service wiring line
- `../dartclaw-public/packages/dartclaw_runtime/test/`: the tests the tasks name; `../dartclaw-public/dev/tools/postgres_contract.sh` (the plain lane's runtime list)
- Documents per the impact ledger below

### Impact ledger
- **Schema**: none. This story uses story S10's tables through its repository.
- **Packages**: `dartclaw_runtime` only. TI10 re-measures sizes.
- **Service wiring**: `ServerTaskDeps` gains `improvementInbox` (`ImprovementInbox?`). It is built in its own block of `runtime/service_wiring_builder.dart` from the repository story S10's `runtime/improvement_wiring.dart` provides, and is null wherever that repository is absent (file storage). `registerServerSystemPages` and `registerSystemDashboardPages` each gain one parameter, in its own block. No MCP tool, `/api` route or config key.
- **Public API**: `PrCreator` gains `readPullRequestState`, and `PullRequestStateResult`, `PullRequestStateRead` and `PullRequestStateUnavailable` are exported beside `PrCreationResult`. `ImprovementInbox` and `ImprovementsPage` stay out of the barrel.
- **Documents**:
  - `docs/guide/web-ui-and-api.md` § Web Interface › Features: the inbox, its tabs, the approval rate, the GitHub refresh and the draft actions.
  - `docs/guide/workflows.md`: a short passage, "Resolving improvement proposals", on approving by merging or closing a PR, filing or applying a draft, dismissing, and the approval rate. Story S11 writes the passage on running the workflow.
  - `dev/architecture/system-architecture.md` § Web UI: `ImprovementsPage` over `ImprovementInbox`.
  - `dev/architecture/task-execution-architecture.md` § 5.5: the `GET /repos/{owner}/{repo}/pulls/{n}` read and its result mapping.
  - `dev/architecture/diagrams/system-context.svg`: the Git remotes legend line says the GitHub REST API also reads PR state.
  - `packages/dartclaw_runtime/CLAUDE.md`: the PR state read in the task-runtime line.
  - `CHANGELOG.md`, 0.29.0 section only.
  - Wireframe deviations go to Implementation Observations, for story S14 to record in `docs/wireframes/deviations.md`.

### What We're NOT Doing
- The proposal tables, the repository, the intake and the seeded proposals: story S10. Each seeded proposal carries the fixed proposer run id story S10 names, and story S11 seeds that run, so its Raised link resolves. Story S13 proves the seeded ones render and captures the page against the wireframe at both viewports.
- Publishing proposals (PR, issue draft and patch draft bodies) and the workflow run report: story S11.
- An Approve or Reject control for a PR proposal. The merge or close on GitHub is the decision (FR4, wireframe note).
- Pushing a patch draft, opening an issue on GitHub, or checking that a filed issue URL exists. AndThen findings are drafts the owner files (PRD § Out of Scope: no AndThen credential).
- A count or dot on the Improvements entry: story S07 keeps Waiting on you as the rail's one work signal.
- Refreshing PR state on a timer, from the run, or over the task stream. FR4 refreshes on load.
- Paging, search or filters on the inbox. The wireframe draws none, and proposals are rare by design (PRD § Assumptions).
- An `/api/proposals` route, a CLI command, or answering proposals from Slack (PRD § Out of Scope).


## Architecture Decision

**Approach**: `ImprovementInbox` in `dartclaw_runtime` is the inbox's one authority. It refreshes open PR proposals through a new `PrCreator.readPullRequestState`, builds a read-only snapshot for the page, and applies the three draft actions through story S10's repository. `ImprovementsPage` (`/improvements`, `navGroup` `work`) renders that snapshot and owns its action routes as declared routes, answering HTMX fragments.
**Why this over the floor**: The floor is story S10's repository read straight from a page, with no GitHub read. FR4 rules it out: "When the inbox loads, the runtime shall refresh each open PR proposal's state from GitHub", plus the unreachable rule. Both need a client read and a refresh policy, which belong in one place so the page and the walking skeleton exercise the same code.
**Flow**: `GET /improvements[?tab=resolved]` → `ImprovementInbox.load()`, which reads every proposal through `listProposals` in pages of 100. It then runs `readPullRequestState` concurrently for each open `pull_request` proposal and records each answer through `recordPullRequestState`: merged → approved, closed → rejected, open or not found → open. An unavailable answer records nothing. The inbox re-reads the proposals into the snapshot, and the `improvements` template renders the page or the `#improvements-content` fragment. An action → `markFiled` / `markApplied` / `dismiss` → `resolveDraft`, or `recordPullRequestState` with `rejected` for a not-found PR. The action answers the fragment, re-read without a refresh, plus a toast.

**Names this story fixes**:
- **Client**: `PrCreator.readPullRequestState({required Project project, required String url})` returns `Future<PullRequestStateResult>`, which is either `PullRequestStateRead(remoteStatus)` with one of story S10's four values, or `PullRequestStateUnavailable(reason)`.
  - It parses `https://github.com/<owner>/<repo>/pull/<n>` and sends `GET /repos/<owner>/<repo>/pulls/<n>`, with the same headers `create` sends and the project's token, checked as `create` checks it.
  - 200 with `merged: true` reads `merged`. 200 with `state: closed` reads `closed`, and `state: open` reads `open`. 404, or a URL that is not a github.com pull request URL, reads `not_found` with no request.
  - A missing or unusable credential, 401, 403, any other status, a malformed body, a connection error or the timeout all read unavailable. No request is sent when the credential is unusable.
  - The read timeout defaults to 5 seconds and is a constructor parameter.
- **Inbox**: `ImprovementInbox` in `lib/src/improvement/improvement_inbox.dart`. It is built from `ImprovementProposalRepository`, `PrCreator`, `ProjectService?`, `TaskService?` and `WorkflowService?`.
  - `load({DateTime? now})` refreshes, then returns an `ImprovementInboxSnapshot`. The snapshot holds `needsReview` and `resolved` (each newest first, `createdAt` then `id`), `approvedCount`, `rejectedCount`, `refreshedAt` (this load's time when at least one open PR was read, else null), and `staleSince` (the oldest recorded refresh time among the PRs whose read was unavailable, null when none failed, `unknown` when a failed one was never refreshed).
  - Each `ImprovementInboxItem` carries its proposal, the project's display name (its name, else its id), the proposer run (its definition name and href, or deleted), its cited runs resolved to kind, title and href (or deleted) with each citation's `signalAt`, and `refreshFailed`.
  - `item(id)` returns one item without a refresh.
  - `markFiled(id, {String? issueUrl, DateTime? now})`, `markApplied(id, {now})` and `dismiss(id, {now})` each return an `ImprovementAction`: `done`, `notFound`, `alreadyResolved`, `notApplicable` or `invalidIssueUrl`. Filed applies only to an issue draft, and applied only to a patch draft. Dismiss applies to either draft, and to a `pull_request` whose remote status is `not_found`. A non-empty issue URL must be an absolute `https` URL with a host.
- **Wiring**: the inbox's client is the `prCreator` given to `DartclawRuntime.build` when there is one, else `TaskWiring.prCreator`, the same choice workflow publish makes.
- **Page**: `ImprovementsPage` in `web/pages/improvements_page.dart`, with `title` "Improvements", `icon` `wrench` and `navGroup` `work`. `registerSystemDashboardPages` registers it right after `WorkflowsPage`, only when `showWorkflows` holds and the inbox is non-null. The template is `improvements` (`templates/improvements.html`, `templates/improvements.dart`), with the content root `#improvements-content` and one card fragment rendered with an id of `proposal-<id>`.
- **Routes**:
  - `GET /improvements`, where `tab` is `resolved` or absent. Any other value reads as Needs review.
  - Declared routes: `GET /improvements/<id>`, with `view` `filed` or `dismiss` or absent, returns the card in that mode for HTMX. `POST /improvements/<id>/filed` takes the form field `issue_url`. `POST /improvements/<id>/applied` and `POST /improvements/<id>/dismiss` take nothing.
  - An HTMX request answers 200 with a fragment, and a refusal adds an error toast (system architecture § Web UI: 4xx and 5xx do not swap). A non-HTMX `GET` for an unknown id answers 404.
- **Display rules**:
  - Times are server-local. The refresh note adds `d MMM` to `HH:mm` when the day is not today. Dates show `d MMM`, adding the year when it is not the current one. Raised uses `formatRelativeTime` in Needs review.
  - A github.com issue URL reads "<owner>/<repo> issue <n>", and any other URL reads as itself.
  - An issue draft's title is the first line of its stored body, and Copy copies the body as stored.
- **Components**: empty tabs take `.empty-state` like the empty inbox. Where the wireframe's design notes leave it open, the PR and draft badges are neutral `.status-badge`; the strip's meter takes `.meter--empty` when nothing is resolved; and Copy is a `.btn.btn-ghost` driven by `dc-improvements#copy`.


## Constraints & Gotchas

- **Constraint**: Stories S06, S07 and S10 were not on the branch at authoring. – Workaround: build on the names their FIS fix. If execution renamed one, follow the delivered name and record it in Implementation Observations.
- **Constraint**: S10's `recordPullRequestState` and `resolveDraft` open their own transaction, and nested transactions throw. – Workaround: the inbox calls them outside any transaction, once per proposal. Concurrent loads may race, and the loser gets `false`; the inbox treats `false` as "already settled" and re-reads.
- **Constraint**: Two timeouts on one read are a tie, not a fix (LEARNINGS). – Workaround: the read timeout is `PrCreator`'s alone, passed to `httpRequest`. The inbox adds no timer of its own and runs the reads concurrently, so a silent GitHub costs one timeout per load, not one per PR.
- **Constraint**: Proposal text and draft bodies are model output, and an issue URL is operator input (PRD § Edge Cases: instruction text is data). – Workaround: render through Trellis escaping, use `tl:attr` for every dynamic attribute (LEARNINGS), and never bind a proposal field through `tl:utext`. Render an `href` only for an `https` URL, and add `rel="noopener noreferrer"` with `target="_blank"` on the PR and issue links.
- **Constraint**: A new template or static file renders only once it is listed in `loader.dart#expectedTemplates` or `controllers/index.js` and the embedded assets are regenerated (`dart run dev/tools/embed_assets.dart`). Template comments ship in the page (LEARNINGS). – Workaround: regenerate after each added file, and keep rationale in the `.dart` side.


## Implementation Plan

### Implementation Tasks

- **TI01** `PrCreator.readPullRequestState` reads one PR's state by URL and maps every answer as § Architecture Decision fixes. Its result types are exported beside `PrCreationResult`.
  - Pattern: `PrCreator.create` (auth check, headers, `_request`); `httpRequest`'s `connectionTimeout` and `timeout`.
  - **Verify**: `packages/dartclaw_runtime/test/task/pr_creator_test.dart`, a new `readPullRequestState` group using the recording runner. It asserts the `GET` path, the bearer token and the API-version header for `https://github.com/acme/website/pull/212`, and the reading the Client bullet of § Architecture Decision maps for each of: open, merged and closed-unmerged 200 bodies, 404, 401, 403, 502, a malformed body, a throwing runner, no `credentialsRef`, a missing token, a `gitlab.com` URL and a github.com issue URL, the last four with no request made. Against a loopback `HttpServer` that accepts and never answers, with the read timeout at 200 ms, it reads unavailable within 1 second.
  - **SATISFIES**: S03, S04

- **TI02** `ImprovementInbox.load` refreshes each open PR proposal once, concurrently, records each answer through `recordPullRequestState`, and returns the snapshot § Architecture Decision names.
  - Depends on TI01. Build proposals with story S10's `insertProposal`, `setPullRequest` and `setDraft` on a prepared PostgreSQL backend, using in-memory task and workflow services and a `PrCreator` over a recording runner.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the new `packages/dartclaw_runtime/test/improvement/improvement_inbox_postgres_live_test.dart` runs in the plain lane's runtime list with a positive test count. Over the inbox fixture it gives scenario S02's and scenario S05's order, project names, proposer-run labels and citations, with the deleted task marked deleted. It gives scenario S03's one request per open PR and none for others, with each recorded state, remote status, refresh time and resolved time read back through `getProposal`. It gives scenario S04's unchanged records and `staleSince` 20 Nov 14:02, or `unknown` for a never-refreshed PR, plus scenario S06's counts. With nothing open, no request is made and `refreshedAt` is null. With two open PR proposals and a `PrCreator` whose `apiBaseUri` is a loopback server that never answers, and a read timeout of 200 ms, `load` returns within 1 second with both items marked `refreshFailed`, which proves the reads run concurrently.
  - **SATISFIES**: S02, S03, S04, S05, S06

- **TI03** `markFiled`, `markApplied` and `dismiss` settle a proposal through `resolveDraft`, or through `recordPullRequestState` for a not-found PR, and return the `ImprovementAction` for every case.
  - Depends on TI02.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the same live file asserts each move of scenarios S07 and S08 through `getProposal`: state, URL, resolved time, and the not-found PR rejected with remote status `not_found`. Each refusal of scenario S09 returns its value and leaves the record unchanged, and so does each invalid URL of scenario S07 (`invalidIssueUrl`). `` cmd: test -z "$(git grep -n -E '(recordPullRequestState|resolveDraft)\(' -- packages apps ':!*/test/*' ':!packages/dartclaw_core/lib/src/storage/improvement_proposal_repository.dart' ':!packages/dartclaw_runtime/lib/src/improvement/improvement_inbox.dart')" `` – no other caller. `` cmd: test -z "$(git grep -n 'ImprovementProposalRepository' -- packages/dartclaw_runtime/lib/src/web packages/dartclaw_runtime/lib/src/templates)" `` – the page never reaches the repository.
  - **SATISFIES**: S07, S08, S09, SC01

- **TI04** `ImprovementsPage` renders `/improvements` through the `improvements` template: strip, tabs, cards, evidence, badges, banner, refresh note and empty states, per § Architecture Decision's display rules and components, with copy from the wireframe. An `HX-Request` gets the `#improvements-content` fragment, and tab links swap it with `hx-push-url`. At 768px and below, the strip and the action rows stack, and controls take the shared 44px rule.
  - Pattern: `web/pages/projects_page.dart#ProjectsPage` (page with declared routes and toasts); story S06's `runs.html` for chips and tabs. Depends on TI02.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/improvements_page_test.dart` (new), over a stub `implements ImprovementInbox` that returns fixed snapshots and records calls. The rendered HTML carries every text, href, badge class and disclosure of scenarios S02 and S05, and scenario S04's banner, badges and strip for a stale snapshot, including the unknown-time wording. It carries scenario S06's figures, meter label and `.meter--empty`, with no "0%", and scenario S10's three empty states, with no refresh note and the action href `/workflows`. A full GET and an `HX-Request` each call `load` once, and the fragment has no shell. With `<img src=x onerror=alert(1)>` set as the problem, fix, target value and draft body, each renders as escaped text. With `javascript:alert(1)` set as the PR URL and as a filed issue URL, neither renders an `href`.
  - **SATISFIES**: S02, S04, S05, S06, S10, SC02

- **TI05** The declared routes serve the card modes and the three actions. Mark as filed and Dismiss swap their card into the filed form or the `.delete-confirm-bar` row, and Cancel swaps it back. Each POST answers the Needs review `#improvements-content` fragment with a success or error toast per `ImprovementAction`. An invalid URL re-renders the fragment with that card's form open, holding the value and the field error.
  - Pattern: `ProjectsPage#_save` (form-encoded body, `readRequestBody`, `toastTriggerHeader`, 200 refusal fragments). Depends on TI03, TI04.
  - **Verify**: `packages/dartclaw_runtime/test/web/pages/improvements_page_test.dart` asserts the following.
    - `GET /improvements/<B>?view=filed` and `?view=dismiss` return B's card with the form or the confirm bar and copy of scenarios S07 and S08, and `GET /improvements/<B>` returns it plain.
    - Each POST of scenarios S07, S08 and S09 calls the stub with the id and URL and returns its toast text.
    - An `invalidIssueUrl` answer keeps the form, the value and "Enter a full https:// URL, or leave it empty."
    - A non-HTMX `GET /improvements/<unknown>` answers 404.
    - The page's `declaredRoutes` list the four routes, and the page registry accepts them.
  - **SATISFIES**: S07, S08, S09

- **TI06** `dc_improvements_controller.js` copies an issue draft's body, as stored, to the clipboard from its Copy button. It is registered in `controllers/index.js`, and the embedded assets are regenerated.
  - Pattern: `packages/dartclaw_runtime/test/static/controller_test_support.dart` (Node harness); the clipboard call in `dc_chat_controller.js`. Follow `static/controllers/CONVENTIONS.md`.
  - **Verify**: `packages/dartclaw_runtime/test/static/improvements_controller_test.dart` (new) – pressing Copy writes the stored body unchanged, its title line included, through `navigator.clipboard.writeText`, and a missing clipboard API throws nothing.
  - **SATISFIES**: S02

- **TI07** The inbox is wired as the impact ledger's Service wiring line states, with the client § Architecture Decision names, and `registerSystemDashboardPages` registers `ImprovementsPage` under the rule § Architecture Decision fixes.
  - Pattern: story S06 TI05's prompt-job repository parameter through the same two registration functions.
  - **Verify**: `packages/dartclaw_runtime/test/web/system_pages_test.dart` – with an inbox and `showWorkflows`, nav items read Runs, Workflows, then Improvements in `work`, and `/improvements` and its declared routes are registered. With no inbox, or with `showWorkflows` false, neither is. `cmd: dart analyze packages/dartclaw_runtime` – no errors and no warnings.
  - **SATISFIES**: S11

- **TI08** The walking skeleton runs against PostgreSQL in the contract gate. It composes scenario S01's server with a fake harness, a `prCreator` whose `apiBaseUri` is the loopback GitHub, and the `gh` github-token in its config, creates the proposals through story S10's repository, and drives `/improvements` and the filed POST through `server.handler`. A second composition on file storage proves scenario S11's absence.
  - Pattern: `packages/dartclaw_runtime/test/integration/postgres_serve_run_probe_test.dart` (composition and `server.handler`). The project needs only its record, not a clone. Depends on TI07.
  - **Verify**: `cmd: bash dev/tools/postgres_contract.sh` – the new `packages/dartclaw_runtime/test/integration/improvements_page_postgres_live_test.dart`, in the plain lane's runtime list, runs with a positive test count. It asserts every clause of scenario S01, reading B's stored record back through story S10's repository, and it asserts scenario S11's first server rendering the empty inbox before any proposal exists, and the file-storage server answering 404 with no entry.
  - **SATISFIES**: S01, S11

- **TI09** Each document in the impact ledger carries its part, and the edited `system-context.svg` is rendered in both themes per `dev/architecture/diagrams/README.md`.
  - **Verify**: `` cmd: git grep -q 'Improvements' -- docs/guide/web-ui-and-api.md && git grep -q -i 'resolving improvement proposals' -- docs/guide/workflows.md && git grep -q 'ImprovementsPage' -- dev/architecture/system-architecture.md && test "$(git grep -l 'readPullRequestState' -- dev/architecture/task-execution-architecture.md packages/dartclaw_runtime/CLAUDE.md | wc -l)" -eq 2 && git grep -q -i 'pr state' -- dev/architecture/diagrams/system-context.svg && git grep -q -i 'improvement inbox' -- CHANGELOG.md `` – each document carries its part. Dry-run each `git grep` against the unchanged tree first (LEARNINGS): at authoring time all six fail.
  - **SATISFIES**: SC04

- **TI10** The merge rules and the size limits hold on the finished tree.
  - **Verify**: run this before the story's commit, so the working tree holds only this story's changes: `` cmd: test -z "$(git diff --name-only HEAD -- packages/dartclaw_runtime/lib/src/templates/sidebar.dart packages/dartclaw_runtime/lib/src/templates/sidebar.html packages/dartclaw_runtime/lib/src/runtime/service_wiring.dart packages/dartclaw_runtime/lib/src/runtime/harness_wiring.dart packages/dartclaw_runtime/lib/src/runtime/service_wiring_mcp_tools.dart packages/dartclaw_runtime/lib/src/api packages/dartclaw_workflow/lib/src/workflow/workflow_service.dart)" `` – none of them changed. `cmd: dart run dev/tools/arch_check.dart` – exit 0, with `dartclaw_runtime` within target. `cmd: dart test --reporter=failures-only dev/fitness/test/max_file_loc_test.dart` – passes.
  - **SATISFIES**: SC03, SC05


## Final Validation Checklist

- On the `visual` profile, `/improvements` and `/improvements?tab=resolved` at 375×667 and 1280×800 show no horizontal page scroll. At 375, the strip and the action rows stack, the filed form and the confirm bar fit the card, and every control is at least 44px tall. This is a quick look only: the captures checked against the wireframe stay story S13's.


DECIDED: Improvements is registered only where story S10's repository exists (PostgreSQL) and the workflow service exists. A file-store server has no proposals and runs no improvement workflow, and the entry follows the workflow visibility rule FR5 sets for Work entries. The work-navigation wireframe's "Shown when" column names only the workflow service, so the PostgreSQL condition is recorded as a wireframe deviation for story S14. – An owner wish to show the entry on file storage would register the page with a "needs PostgreSQL" state.
DECIDED: Every load of either tab refreshes the open PR proposals, because a merged PR moves to Resolved. Action responses re-read without refreshing. – An owner wish for fewer GitHub calls would cache the read for a short time, changing `load` only.
DECIDED: Open cards stay neutral, with no `.panel-warning`, because Waiting on you is the rail's one work signal (story S07) and the wireframe draws them neutral. – A design call for the waiting treatment would add the class to open cards.
DECIDED: 401, 403, a missing credential and any non-404 failure read as "GitHub can't be reached", keeping the last known state. A 404 reads "not found", even where a token lacks access to a private repository. – An owner wish to tell credential trouble apart would add a reason to the banner from `PullRequestStateUnavailable.reason`.
DECIDED: With several stale PRs, the banner and strip show the oldest last-refresh time, and with none on record they drop the time (scenario S04). The wireframe draws one PR. One 5-second read timeout, with the reads run concurrently, bounds a load when GitHub is silent. – Owner copy or an owner-set bound changes those strings or the constructor default.
DECIDED: The resolved date shown for a PR is the time DartClaw saw it merged or closed (`resolvedAt`), not GitHub's `merged_at`. – A need for GitHub's own time would add a field to story S10's record.
DECIDED: A not-found PR proposal can be dismissed, which rejects it through `recordPullRequestState` with remote status `not_found`. A PR that GitHub still finds has no dismiss, because its merge or close decides it (wireframe pr-missing state, PRD § Edge Cases recovery). – An owner wish to dismiss any PR proposal would widen `dismiss`'s rule.
DECIDED: The card heading is the proposal's problem, because the wireframe headings read as problem statements. An issue draft's title is the first line of its stored body, which story S11 derives from the target and the pattern name (§ Architecture Decision, Display rules).
DECIDED: The inbox reads every proposal on each load and renders all of them, with no pager, sized for rare proposals at Proportionality's one-administrator scale. – A Resolved tab past a few hundred rows would add a pager and a count method on story S10's repository.
DECIDED: The empty-tab states ("Nothing to review", "Nothing resolved yet") and their copy are this story's, because the wireframe draws only the fully empty inbox (validation § Missing states). They are recorded as wireframe deviations for story S14. – Owner copy changes the two strings.
DECIDED: The entry takes the existing `wrench` icon (fixes to procedures), so no icon is added to `icons.css`, as story S07 reused icons for its entries. – A design pick of a new Lucide icon (for example `lightbulb`) adds it under DESIGN.md § Adding new icons, with its vocabulary row.
DECIDED: The 0.29 branch is cut with `dartclawVersion` 0.29.0 and an open `## [0.29.0]` top section in `CHANGELOG.md` before story S01 runs, and this story writes its entry into that section (TI09). If the top section is not `0.29.0` when this story runs, the story stops and reports `BLOCKED: the 0.29 branch is not cut with its 0.29.0 pin`.

## Discovered Requirements

- **Inbox wiring and proposal-state API from S10**: build the inbox from `ImprovementWiring.of(storage).proposals` in `service_wiring_builder.dart` (it receives `storage`), so `service_wiring.dart` needs no edit. `recordPullRequestState` accepts `open` for a refresh that leaves the proposal open; `resolveDraft` throws for `open` and returns `false` for an `issueUrl` on a patch draft. Rationale: these were fixed in S10's execution. Interpretation: use these as they are. Traced from: S10. Date: 2026-11-26.
- **Work group placement needs no sidebar change**: S07's Work group lists pages declaring `navGroup` `work` in registration order, with the derived Waiting on you entry after Runs and Workflows; a page registered later appears after it. Rationale: S07 built the group after this FIS was written. Interpretation: register the Improvements page with `navGroup` `work`; edit neither `sidebar.dart` nor `sidebar.html` (consistent with SC03). Traced from: S07. Date: 2026-11-26.
- **`service_wiring.dart` gains two lines**: the composition root must import `ImprovementInbox` (the builder is a `part` and has no imports of its own, and the type stays out of the barrel) and hand `prCreatorOverride` to `_composeRuntimeServer`, the only way the builder reaches the `prCreator` given to `DartclawRuntime.build`. Rationale: the S10 Discovered Requirement above covered the repository only; neither the type name nor the override is reachable from the builder otherwise. Interpretation: add exactly the import line and the one call argument, no new block; no sibling 0.29 story edits the file (S09, S11 both pin it unchanged), and the file stays at 1596 of 1650 lines. SC03's and TI10's check of `service_wiring.dart` is read as satisfied by its intent (merge safety, size), not its letter. Traced from: S12/TI07. Date: 2026-11-26.
- **No served composition runs on file storage**: `StorageWiring` serves only on a hosted task backend (`hostedTaskBackend` is null only for the standalone, headless lane, which composes no server), so every `dartclaw serve` has the proposal repository. Rationale: the FIS assumed a file-store server exists. Interpretation: scenario S11's second server is proved at `composeServer` with a workflow service and no inbox, which is what a store without proposals hands it; registration without an inbox is also proved in `system_pages_test.dart`. Traced from: S12/TI08. Date: 2026-11-26.
- **The runtime package's task-runtime line lives in `AGENTS.md`**: `packages/dartclaw_runtime/CLAUDE.md` only imports `@AGENTS.md`, and the root rules forbid other content there. Interpretation: the PR state read is documented in `packages/dartclaw_runtime/AGENTS.md`'s Task runtime bullet, and TI09's check reads that file. Traced from: S12/TI09. Date: 2026-11-26.

## Implementation Observations

#### DRIFT
- spec-stale: SC03 and TI10's merge-rule check list `service_wiring.dart`, which changes by two lines (an import and the `prCreatorOverride` argument); see Discovered Requirements | Stale targets: this FIS SC03, TI10 | –
- spec-stale: TI08's "second composition on file storage" has no served form; scenario S11's absence is proved at `composeServer` with no inbox | Stale targets: this FIS TI08, S11 | –
- spec-stale: TI09 and the ledger name `packages/dartclaw_runtime/CLAUDE.md`; the line was written in `packages/dartclaw_runtime/AGENTS.md` and the check run against it | Stale targets: this FIS TI09, impact ledger | –

ASSUMPTION: `ImprovementInbox.load` takes `refresh` (default `true`); actions re-read with `refresh: false`, whose `refreshedAt` is the latest refresh recorded on an open PR proposal and whose `staleSince` is null – an owner wish to keep the banner across actions would carry the last load's staleness instead.
ASSUMPTION: when a failed PR was never refreshed, the strip shows no refresh note (the banner carries "PR states may be out of date.") – owner copy for that strip line would add one.
ASSUMPTION: the banner and the strip use the refresh-note time format (`HH:mm`, `d MMM` first when not today), while the stale badge always reads `(as of HH:mm)`, as scenario S04 and the wireframe draw them – owner copy changes the two formats.
ASSUMPTION: a proposal not yet published (no kind) renders in Needs review with no badge and no actions; a resolved one with no kind reads "Approved <date>" or "Rejected <date>" – the publish path makes this transient; an owner wish to label it would add a badge.
ASSUMPTION: an issue draft's title drops a leading Markdown heading marker (`## `) from the body's first line; Copy still copies the stored body unchanged – S11's drafts start with a heading, and the raw `##` read as noise in the title.
ASSUMPTION: the dismiss confirmation's commit button is `.btn.btn-danger-fill`, the design system's delete-bar treatment – a design call for a neutral `.btn` changes one class.
ASSUMPTION: an HTMX card-mode `GET` for an unknown id answers an empty 200 (removing the card) with the "Proposal not found" toast, and for a proposal already resolved it renders the resolved card with the "This proposal was already resolved" toast – no `HX-Retarget` is used.
ASSUMPTION: Raised reads `formatRelativeTime` in Needs review and the `d MMM` date in Resolved, as the wireframe draws it; the evidence chip counts the stored cited runs, so it always matches the list it opens.

Wireframe deviations (for S14's `docs/wireframes/deviations.md`): Improvements registers only where proposals are stored and the workflow service exists (the work-navigation wireframe's "Shown when" names only the workflow service); the empty-tab states "Nothing to review" and "Nothing resolved yet" and their copy are this story's (the wireframe draws only the fully empty inbox); with a never-refreshed PR the banner drops the time and the strip drops its note; the "Open PR" link has no trailing arrow glyph (it opens in a new tab with `rel="noopener noreferrer"`); the strip, cards, kv rows and confirm bar take `.card`, `.status-badge`, `.meter`, `.tabs`, `.chip`/`.chip--ref`, `.banner-warning`, `.delete-confirm-bar` and `.empty-state` per the wireframe's design notes.

NOTICED BUT NOT TOUCHING: `dartclaw_runtime`'s L2 LOC reads 84000 lines against its 79050 target (the gate fails at 110%, 86955); it was already over target before this story (~83300) and this story adds ~700 lines. Re-baselining the target is an architecture decision.

Deferred to plan-final verification: `bash dev/tools/postgres_contract.sh` (TI02, TI03, TI08 Verify) – asserts the plain lane, with the two new live files in its runtime list, passes with a positive count. Ran here instead: both new live files directly against a disposable PostgreSQL 14 (`dart test --run-skipped -t integration test/improvement/improvement_inbox_postgres_live_test.dart test/integration/improvements_page_postgres_live_test.dart`).
NOTICED BUT NOT TOUCHING: after a tab swap or a card-mode swap keyboard focus falls back to `<body>`; the shared shell has no post-swap focus rule for in-page fragments, so a fix belongs to the HTMX layer, not this page (visual review P3).

Visual validation (Final Validation Checklist, `visual` profile on port 3412): `/improvements` and `/improvements?tab=resolved` at 1280×800 and 375×667 touch show no horizontal scroll (scrollWidth equals the viewport); at 375 the strip, the action row, the filed form and the confirm bar stack inside the card, and every control measures at least 44px. A fresh reviewer judged all four list views and the open card, the filed form (with the `not a url` field error) and the confirm bar at both viewports: all PASS, no P1/P2. Not judged (absent from the seed): the GitHub-down banner, the refresh note, a PR card, a patch draft and the fully empty inbox; the page test covers their markup. Open P3s: the field error renders below the stacked buttons at 375; the draft body shows raw Markdown, as Copy copies it.

Reviewed: a fresh reviewer ran `andthen:review --quick --fix --auto` over the story's changed paths against this FIS: no claim falsified; one Fix-routed finding (the concurrency test passed with sequential reads) was fixed by raising it to six open PR proposals, proven by a temporary sequential `load` failing it; four Notes stay (the no-refresh re-read drops the stale banner after an action, recorded as an ASSUMPTION; the two DRIFT items; visual evidence, since recorded above). A fresh visual reviewer ran `andthen:visual-validation`: all judged views PASS with no P1/P2; its evidence-chip cue P3s were fixed (▾/▴ cue added, hidden from the accessible name, enlarged); the focus and field-error-order P3s stay open.

Superseded (review round 3, finding 2, 2026-12-07): the ASSUMPTION that a proposal with no kind renders with no badge and no actions, because publishing makes it transient, no longer holds; since review round 2 a proposal whose publishing threw stays open with no kind. Such a row now shows a `.status-badge-warning` "Not published", the `detail` its proposer run's `_improvement` report holds for it (read from the run the inbox already loads, through `ImprovementRunCompletion.publishFailure`), and Dismiss with the same in-row confirmation; Mark as filed and Mark as applied still refuse it. Dismissing an unpublished proposal is a rejection (owner, 2026-12-07); its pattern returns under the 3-newer-runs rule. Proof: the S08 and S09 cases and the publish-error load case in `improvement_inbox_postgres_live_test.dart`, the "an unpublished proposal" group in `improvements_page_test.dart`, and the dismiss-then-intake case in `improvement_run_completion_postgres_live_test.dart`. No pre-existing Proof assertion changed. A resolved proposal with no kind still reads "Rejected <date>".
