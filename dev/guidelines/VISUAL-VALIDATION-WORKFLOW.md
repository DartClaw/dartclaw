# Visual Validation Workflow — DartClaw

Project-specific conventions for running visual validation of the DartClaw web UI.
Use this alongside `dev/testing/UI-SMOKE-TEST.md` which defines the actual test cases (TC-01…TC-34). _"Run the UI
smoke test"_ means `bash dev/testing/profiles/plain/run.sh`, then those cases. Other seeded environments (`channels`,
`governance`, `visual`, `workflows`) and the AI-native scenarios are in `dev/testing/README.md`.

References: the design system in `dev/design-system/` (`DESIGN.md` is canonical); wireframes live in the private repo
(`../dartclaw-private/docs/wireframes/`, deviations in its `deviations.md`) and are absent from a public-only checkout.

## Scope

Follow [Testing Strategy: experimental-stage verification](TESTING-STRATEGY.md#verification-scope-at-the-experimental-stage).
Inspect affected flows for readable content, usable controls, keyboard/focus behavior and blocking layout errors.
Full accessibility audits, scanner-incomplete adjudication, screen-reader/device matrices and exhaustive zoom checks
are opt-in, not default review or experimental-release gates. Keep optional audit results separate from functional
results; do not rerun a passing journey merely to clear an advisory scanner result.

---

## Server Setup

```bash
# Check if server is running
lsof -ti:3333

# Start if not running (from repo root)
dart run dartclaw_cli:dartclaw serve --port 3333 > .agent_temp/visual-validation/server.log 2>&1 &

# Get auth token (the startup banner prints the ?token= URL only when stderr is a terminal,
# so the redirected log above does not contain it)
dart run dartclaw_cli:dartclaw token show
```

Default port is 3333. Token is persistent across restarts (stored in data dir). `serve` refuses to start unless the
resolved config sets `database.url` (or `database.credential`) to a PostgreSQL 14+ database; the testing profiles in
`dev/testing/README.md` provide one.

## Authentication

The server uses token-based auth with a session cookie.

**To authenticate**: navigate to `http://localhost:3333/?token=<TOKEN>`
Expected: auto-redirects to the app — no login form interaction required.

**If login form appears**: the token URL failed. Common cause: spaces embedded in the token
from copy-paste line-wrapping (`%20` in the logged URL). Strip any whitespace from the token
and retry. The server compares the token exactly and does not strip whitespace.

**Login form fallback**: a failed token URL redirects to `/login?next=…` without the token, so the form
starts empty; paste the token and click Sign In. Only `/login?token=<token>` pre-fills the field.

## Tools

Use **agent-browser** as the primary tool for visual validation — it's faster and simpler for the snapshot/interact loop that makes up most validation work.

Core agent-browser workflow:
1. `agent-browser open <url>` — navigate to page
2. `agent-browser snapshot` — capture page state (use `-i` for interactive element refs)
3. `agent-browser click @e1` / `agent-browser fill @e2 "text"` — interact using refs
4. Re-snapshot after page changes

Use **chrome-devtools MCP** when deeper inspection is needed (computed styles, DOM debugging, console errors, JS execution, network requests). Key operations:
- `evaluate_script` — inspect DOM state, computed styles, localStorage
- `list_console_messages` — check for JS errors
- `take_screenshot` — capture visual state when agent-browser snapshots are insufficient
- `resize_page` / `emulate` — test responsive layouts at specific pixel widths

## Viewports

Use desktop by default. Add mobile for layout/responsive changes or an explicitly selected mobile scenario:

| Name    | Width | Notes |
|---------|-------|-------|
| Desktop | 1280px | Default; sidebar visible |
| Mobile  | 375px | Sidebar hidden behind hamburger |

## Screenshots

Save to `.agent_temp/visual-validation/screenshots/` using the naming scheme:
`<NN>-<page>-<viewport>[-<state>].png`

Examples: `01-login-desktop.png`, `04-chat-mobile-sidebar-open.png`, `08-404-desktop.png`

## Checking Design Tokens

The UI uses Catppuccin Mocha (dark) and Latte (light) via CSS custom properties.
To verify tokens are active (not hard-coded values), use `evaluate_script`:

```js
getComputedStyle(document.documentElement).getPropertyValue('--bg-base').trim()
// Dark: '#1e1e2e'  |  Light: '#e4e7ef'
```

If the value is empty or wrong, the design token system is broken for that page.

## CSS Presence ≠ Correct Rendering

CSS found in source does not guarantee it renders as expected. Always verify visually in the browser. Known gotchas:

- `position: sticky; float: right` on a `::after` pseudo-element — browsers ignore it; the element doesn't render. Use `position: absolute` instead.
- `overflow: hidden` on an ancestor may clip absolutely-positioned pseudo-elements — verify the stacking context.
- `getComputedStyle` can return a value for a rule that is syntactically valid but has no visual effect (e.g. a gradient on a zero-height element).
- JND floors are detection minimums, not design targets — gating a token change on a just-noticeable-difference threshold converges to "barely not flat". Gate on reviewed screenshots against the prescribed target range (audit/spec values), not perceptibility floors.

When a test requires verifying a CSS-driven visual (gradient, animation, overlay), always take a screenshot **and** check `getComputedStyle` — neither alone is sufficient.

## Console Error Check

Run after loading each page:

```js
// No errors expected — any error is a FAIL, except the expected main-document 404 (TC-12) and 400 (TC-33)
```

Use `list_console_messages` and flag any `error`-level entries as P2 issues minimum. TC-12's expected
main-document 404 and TC-33 step 3's main-document 400 are the only exceptions; subresource, script, API, and all
other errors still fail. `agent-browser console` misses network-level `Failed to load resource` entries; read them
through chrome-devtools MCP or another CDP client.

## Report Format

Write findings to `.agent_temp/visual-validation/findings-<YYYY-MM-DD>.md`.

Structure each entry as:

```
### TC-<ID>: <Test Name> — PASS | PARTIAL | FAIL
**Viewport:** desktop / mobile / both
**Issues:**
- [P1/P2/P3] Specific issue description
**Notes:** What is working correctly
**Screenshots:** list of files captured
```

Finish with a summary table:

| Priority | Count | Items |
|----------|-------|-------|
| P1 | N | ... |
| P2 | N | ... |
| P3 | N | ... |
| PASS | N | ... |

## Severity Guide

| Level | Meaning |
|-------|---------|
| P1 | Broken — feature unusable, data loss risk, or security issue |
| P2 | Major UX gap — discoverability broken, flow dead-ends, unstyled error states |
| P3 | Polish — minor visual inconsistency, stale data, minor UX friction |
