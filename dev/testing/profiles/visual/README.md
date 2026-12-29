# Visual Testing Profile

Desktop-first visual validation profile for the DartClaw web UI.

Use this profile when a scenario should walk the major authenticated web surfaces with stable seeded content, without depending on live external channel hardware.

## Start

```bash
bash dev/testing/profiles/visual/run.sh
```

Default port is `3338`. Auth token is stored in `dev/testing/profiles/visual/data/gateway_token`.

## Why This Profile Exists

The `plain` profile is intentionally minimal, but that means some major pages are suppressed by feature-visibility rules. This profile turns on the surfaces needed for full web UI visual smoke coverage:

- the rail's Work group: `Runs` (the runs list at `/runs` and its Metrics tab at `/runs/metrics`), `Workflows`
  (definitions and launch forms), `Waiting on you` and `Improvements` (the improvement inbox at `/improvements`)
- the System menu: `Health`, `Settings`, `Memory`, `Knowledge`, `Scheduling` and `Projects`
- seeded chat/session routes and task and workflow run detail pages
- channel UI surfaces in their unpaired/disconnected state (`/settings/channels/*`, `/whatsapp/pairing`, `/signal/pairing`)
- styled `404`

## Seeded Coverage

The launcher copies the committed fixtures to a writable data directory, installs
`../shared-workflows/approval-demo.yaml` there as an instance custom workflow, then seeds PostgreSQL before starting
the server. No built-in has an approval step, so the runs that show one use `approval-demo`.

- committed chat sessions, message history, task artifacts and a canonical memory workspace
- standalone tasks in `accepted`, `failed` and `review`, with detail pages and linked task sessions
- a push-back round: the task `Add retry to sync` on `visual-demo`, in review after one push-back with the comment
  `Read the project's skills first`, which shows as a Push-back entry on its timeline and one intervention on the
  metrics page
- workflow runs in `completed` (`implement-plan`), `failed` (`code-review`) and `awaitingApproval` (`approval-demo`),
  with step tasks and a pending plan approval message
- gate rounds: a completed `approval-demo` run on `visual-demo` whose plan approval was sent back once from the web and
  then approved from Slack, with both review-feedback rows; the change request counts as its one intervention. Every
  seeded review-feedback row carries the `visual-demo` project
- origins on the runs list: Slack (accepted task), MCP (failed task), Web (`implement-plan`), GitHub
  (`code-review`), CLI (awaiting-approval `approval-demo`) and Unknown (`E2E Test Task`, which predates origins)
- prompt-job runs: two completed `daily-summary` runs and one failed `test-job` run, listed as background Scheduled
  run rows linking to `/scheduling`
- turns: one per seeded task except `Draft task review`, which reads `n/a (no turns)`; status events that give each
  task a start and each accepted task its acceptance, so durations show; no session cost, so USD reads `not reported`
- improvement proposals for `visual-demo`: an open issue draft (AndThen skill `andthen:plan`), an open pull request
  (PR #43), an approved pull request (PR #42 merged) and a rejected patch draft, each citing three seeded runs and
  linking the completed `propose-improvements` proposer run; the inbox's approval rate reads 50%. The project has no
  GitHub credential, so the inbox shows the "GitHub can't be reached" banner and PR #43's last known state
- the proposer run's report under `contextJson._improvement` (`dartclaw workflow status <id> --json`): the two open
  proposals raised and one pattern held back at 2 runs
- Knowledge Hub results for `release` include four wiki pages with valid, absent and invalid `domains`,
  three labelled and unlabelled timeline facts, and two labelled and unlabelled third-party evidence records
  from one source. The Evidence layer also shows its search-only empty state without a query.
- scheduled prompt jobs plus one scheduled task template so `Memory` and the New task action remain visible
- one config-defined project (`visual-demo`) so `/projects` renders meaningful content
- WhatsApp, Signal and Google Chat enabled in config so the sidebar, channel settings and pairing pages render in
  disconnected or unpaired states. WhatsApp and Signal use unused ports because their sidecar managers attach to
  a reachable service before spawning. Their configured executables are deliberately absent, so each logs an expected
  spawn failure and connection failure at startup.

## Scope Boundary

This profile is designed for reliable visual validation, not channel hardware E2E.

- Channel UI surfaces are rendered in their **disconnected/unpaired** state only - the configured gowa and signal-cli paths do not resolve, so neither sidecar starts and no real pairing happens. The `S7` channels sub-scenario in `web-ui-visual-smoke-desktop.md` and `S4` in `web-ui-visual-smoke-mobile.md` cover this disconnected-state validation.
- Hardware-dependent pairing flows, connected-state channel behavior, real DM and group message delivery, and any flow that needs gowa/signal-cli/Google Chat to actually run still belong to `dev/testing/profiles/channels/`.
- Workflow execution itself still belongs to `dev/testing/profiles/workflows/`.
