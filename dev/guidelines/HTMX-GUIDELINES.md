<!-- Everything above § DartClaw mirrors `guidelines/htmx.md` in the maintainer's home repo; put DartClaw-only rules under § DartClaw. -->
# HTMX Guidelines

Policy for server-rendered HTMX UIs, not a reference: look up attributes in the docs for your major version, [four.htmx.org](https://four.htmx.org) for 4.x (latest 4.0.2, 2026-11-18) or [htmx.org](https://htmx.org/reference/) for 2.x. Everything outside § HTMX 4 holds for both, and the last section of a project copy is that project's own.


## Principles

- The server renders HTML; HTMX swaps it. No client-side JSON rendering.
- Behavior is explicit on the element that owns it, not a broad global default.
- The server generates every dynamic URL.


## Navigation and History

- Write explicit links where targets, swaps, and history must be predictable:
  `<a href="/page" hx-get="/page" hx-target="#content" hx-select="#content" hx-swap="outerHTML" hx-push-url="true">`.
  `hx-select` pairs with `hx-swap="outerHTML"` so the selected root replaces the target, not nests in it.
- `hx-boost` only where whole-page behavior is really wanted.
- Put `hx-history-elt` on the root that holds everything route-dependent (navigation, toolbars, main content), so Back and Forward restore them together. A boundary around the main content alone leaves stale navigation state.
- Test Back and Forward, including a failed history refetch followed by recovery.


## Responses

- **A history restore wants a full page.** Return a fragment only for `HX-Request: true` without `HX-History-Restore-Request: true`, and send `Vary: HX-Request` on every response that differs by request type.
- **`hx-select` changes what is swapped, not what is sent.** Rendering the full page and selecting from it often keeps routing simpler than fragment-only routes; it does not cut payload.
- **Redirect with `HX-Location`** (or `HX-Redirect` for a full load) on a 2xx after a mutation. HTMX never sees `HX-*` headers on a `3xx`, because the browser follows the redirect first.
- **Error statuses are a decision, not a default.** HTMX 2 doesn't swap 4xx/5xx responses; HTMX 4 does (all but 204 and 304). Pick one policy on the layout and render validation errors as a 200 fragment.
- **Polling stops when its element goes.** Put `hx-get` and `hx-trigger="every Ns"` on the fragment root and render that root only while polling is meaningful; hiding it keeps polling.
- **Out-of-band state rides the same response** (`hx-swap-oob`) instead of a second fetch after a mutation.


## Server-Sent Events

- An SSE endpoint sends `Content-Type: text/event-stream`, `Cache-Control: no-cache`, and `X-Accel-Buffering: no` (or proxies such as nginx buffer the stream).
- Name a terminal event and close on it, so a finished stream does not reconnect.


## Assets

- Pin HTMX and every extension to exact versions, vendored and served same-origin, with no CDN at runtime.
- Record each asset's upstream URL, version, and real SRI hash beside it, so the vendored bytes stay verifiable once `integrity` is dropped from same-origin tags. Never copy a placeholder hash or version.


## Security

- HTMX inserts raw HTML: escape untrusted content on the server, and don't expect HTMX to sanitize anything.
- No untrusted data in `hx-on` or `hx-vals='js:…'`; use them only for tiny, fully trusted behavior, and prefer external scripts to inline ones.
- Keep requests same-origin. Turn HTMX processing off on islands of untrusted HTML: `hx-disable` in 2.x, `hx-ignore` in 4.x, where `hx-disable` now means what 2.x's `hx-disabled-elt` did.


## HTMX 4

Changes from 2.x that agents trained on 2.x get wrong ([what's new](https://four.htmx.org/docs/whats-new-in-htmx-4/)):

- **No implicit attribute inheritance.** Add `:inherited` for a deliberate ancestor policy, for example on the layout:
  `hx-indicator:inherited="#nav-progress" hx-status:4xx:inherited="swap:none" hx-status:5xx:inherited="swap:none"`.
  Keep targets and swaps on their owning elements.
- **Requests use `fetch()`, and history restore refetches the page** (no localStorage snapshot; the optional `hx-history-cache` extension caches in sessionStorage).
- **Events use colons:** `htmx:before:request`, `htmx:after:request` (before the swap), `htmx:after:swap`, `htmx:after:settle` (per insertion, before `after:swap`), `htmx:finally:request`, `htmx:response:error`, `htmx:error`. Request state is in `event.detail.ctx`: `sourceElement`, `target`, `request.headers`, `response.status`, `response.headers` (a `Headers` object), `text`.
- **Clean up in `finally:request`**, which also fires on cancellation and failure. If the source element was replaced, it fires on `document`, so a body listener misses it.
- **`ctx.status === 'swapped'` doesn't mean HTTP success**; check `response.status` too.
- **Scroll and focus.** Capture scroll intent before the swap and apply it after `after:swap`, out-of-band replacements included. Resolve the live target again before moving focus.
- **A custom `htmx:confirm` handler** that prevents the default must call `event.detail.issueRequest()` or `event.detail.dropRequest()`; a cancelled dialog drops the request.
- **`HX-Trigger` is dispatched after the swap**, and `HX-Trigger-After-Swap` is gone.
- **SSE is the `hx-sse` extension, released with core:** pin both to the same exact version (2.x's `htmx-ext-sse` is versioned separately). Put `hx-sse:connect="/events"` and `hx-sse:close="done"` on the stream root. Named events dispatch DOM events (`htmx:sse:before:message`, with `detail.message.event` and `data`) instead of the removed `sse-swap`; a handler that swaps passes its `htmx.swap({...})` Promise to `detail.waitUntil(...)` to keep messages ordered. `htmx:sse:close` carries `detail.reason`. A refused initial connection may never enter that lifecycle, and the extension clears the 60-second request timeout once stream headers arrive.
- **Script API:** `htmx.trigger(elt, name, detail)`, not `htmx.triggerEvent`.


## DartClaw

DartClaw vendors HTMX 4.0.2 and its matching hx-sse, both unmodified, in `packages/dartclaw_runtime/lib/src/static/`; `VENDORS.md` there records the URLs and SRI hashes. The browser proof below asserts that a named SSE close raises no uncaught exception, which a local hx-sse patch fixed up to 4.0.0. `dev/tools/fitness/check_no_external_origins.sh` fails the build on any external origin in templates, served CSS, or the CSP.

- **Stimulus** ([ADR-036](../adrs/036-web-ui-interaction-layer-stimulus-on-htmx.md)): HTMX owns navigation, requests, swaps, and SSE fragments; `dc-*` controllers own browser-local behavior, set up in `connect()` and torn down in `disconnect()`, so HTMX swaps create and remove them. Naming, registration, and attributes: `lib/src/static/controllers/CONVENTIONS.md`.
- **Shell.** `hx-history-elt` sits on the `.shell` root, so `#topbar`, `#sidebar`, `#restart-banner-slot`, and `#main-content` restore together. `layout.html` inherits `#nav-progress` as the indicator and `swap:none` for 4xx and 5xx. `wantsFragment` (`web/web_utils.dart`) is the fragment-or-page test; a page whose own controls swap a root narrower than `#main-content` uses `wantsFragmentFor(request, targetId)` instead, because a sidebar navigation is an HTMX request too. `auth/security_headers.dart` sends `Vary: HX-Request`. The shell controller derives forced history scrolling from the restore request's header, so unrelated polling can't consume a pending flag.
- **A 400 refusal is a per-form opt-in.** The layout's `swap:none` for 4xx stands; a form whose refusal is a 400 with a rendered warning (the run metrics custom range) declares `hx-status:400:inherited="swap:outerHTML"` on the form itself, so only that form swaps its refusal. Any other validation error renders as a 200 fragment.

### Server-rendered fragment conventions for CRUD surfaces

Every server-rendered mutating surface follows these seven points. `/settings` is the reference (`templates/settings_form.html`, `web/settings/`).

1. **One `tl:fragment` per independently swappable surface**, its root carrying the `id` HTMX targets. The page template composes fragments and holds no per-item markup.
2. **Mutating routes live under the owning page's path** and take a form-encoded body, declared in `DashboardPage.declaredRoutes` (`web/pages/projects_page.dart` is the reference; the registration rules are in `packages/dartclaw_runtime/AGENTS.md`). A route registered by hand needs its row in `_reservedRoutePatterns` (`web/page_registry.dart`), or a page declaring the same method and path is silently shadowed: shelf_router answers with the first match.
3. **A mutation answers 200 with the re-rendered fragment, on success and on validation failure.** Field errors render in the field's `.form-error`, with `aria-invalid` on the control, from the same `ValidationError` list the JSON API returns. 4xx is only for auth or route-level refusal, and the layout doesn't swap it.
4. **Cross-surface state rides the same response out of band** (restart banner, counters, sidebar).
5. **Static `hx-*` attributes are written in the markup; dynamic URLs come from the render context through `tl:attr`.** `hx-select` always pairs with `hx-swap="outerHTML"`.
6. **Discard is native:** `<button type="reset">` restores the server-rendered defaults, so no client-side value cache can go stale. An empty section renders the shared `emptyState` fragment, never an empty container.
7. **A mutation with no form field reports through the toast trigger.** A row action (Remove, Fetch) answers 200 with the re-rendered list and an `HX-Trigger` carrying a `dc:toast` payload (`toastTriggerHeader` in `web/web_utils.dart`). A domain refusal is a 200 fragment too.

### Chat Streaming

- The stream root is `#streaming-msg` with `hx-sse:connect` and `hx-sse:close="done"`. The server's event names are `delta`, `tool_use`, `tool_result`, `turn_cancelled`, `turn_error`, and `done`. The chat controller swaps each one through `detail.waitUntil(...)`, which keeps deltas, tool cards, out-of-band tool results, and the terminal event in order.
- A connection failure after Send admitted the turn doesn't end the turn. Keep the input, follow the turn ID through the status endpoint, and keep Stop available while it can cancel. When the matching terminal status arrives, let the transcript refresh settle before allowing another send, so its swap can't overwrite the next stream; a failed refresh reports its error and restores the controls. Add no turn timeout of your own.

### Browser Verification

After changing the HTMX integration, from the workspace root:

```sh
dart run dev/tools/embed_assets.dart
dart test --reporter=failures-only --run-skipped packages/dartclaw_runtime/test/integration/htmx4_browser_test.dart
```

It drives real HTTP routes through a deterministic harness with no provider credentials, and needs Chrome or Chromium (`CHROME_BIN` when not auto-detected); an explicit run fails without one. Screenshots go to `.agent_temp/htmx4-browser`, or `DARTCLAW_HTMX4_ARTIFACT_DIR`.
