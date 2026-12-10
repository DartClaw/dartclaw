# S03: Classifier Failure Alert and Health

**Plan**: dev/bundle/docs/specs/0.next-content-guard-provider/plan.json
**Story-ID**: S03

## Feature Overview and Goal

**Intent**: A lapsed classifier login blocked every guarded boundary on the owner's deployment for 53 days with one log line per block as the only trace; this story makes the first failed classification visible to the administrator as an alert, a `/health` row and a Health page card.

**Expected Outcomes**:

- [OC01] Every failed classification, whether it blocked the content or let it through unscanned, raises one throttled critical `content_classifier_failure` alert where an alert target is configured, naming the provider, the reason code and the outcome and never the CLI's output.
- [OC02] `/health` and the Health page show the content guard's provider, last pass, last failure, consecutive failures and last reason code from the first classification onward, absent while the guard is disabled, and the `/health` top-level status does not change.


## Required Context

Paths starting `../dartclaw-public/` name public-repo files as seen from the private repo. This story executes in a dartclaw-public checkout of the milestone branch, which the owner numbers and cuts from `main` when work starts (`plan.json` sharedDecisions "Before S01 runs (owner)") with stories S01 and S02 merged, so read each one relative to that checkout's root (`../dartclaw-public/packages/x` is `packages/x` there). Proof and Verify targets are therefore public-root-relative (`packages/...`, `dev/...`). Paths starting `docs/` are in the private repo and arrive in the exported bundle under `dev/bundle/docs/`.

- `docs/specs/0.next-content-guard-provider/plan.json` – the `sharedDecisions` "Classification outcome and reason codes" (the outcome observer on `ContentScan`, passed/failed outcomes, the reason-code wire names, `invalid_label` always blocking) and "Classifier contract" bind this story; nothing here re-derives an outcome.
- `docs/specs/0.next-content-guard-provider/prd.md#fr5-failure-event-and-alert` – the event and alert contract.
- `docs/specs/0.next-content-guard-provider/prd.md#fr6-content-guard-health-row-and-card` – row fields, update rule, badge semantics, absence while disabled (the Settings summary clause is story S02's).
- `docs/specs/0.next-content-guard-provider/prd.md#fr8-documentation-and-governance-records` – the failure alert and health row in `security.md` and `configuration.md`.
- `docs/specs/0.next-content-guard-provider/prd.md#decisions-log` – owner rows: Health page card yes, `/health` top-level status unchanged.
- `docs/specs/0.next-content-guard-provider/prd.md#edge-cases` – the alerts-disabled row.
- `../dartclaw-public/dev/adrs/065-content-classifier-is-a-provider-consumer.md#d4--failure-visibility` – the design; settled, not reopened.
- `../dartclaw-public/dev/adrs/057-workflow-events-stay-in-the-sealed-event-library.md` – why the new event joins the sealed hierarchy and gets an explicit `classifyAlert` arm.
- `../dartclaw-public/packages/dartclaw_runtime/AGENTS.md` – the "`classifyAlert` is the only thing in `alerts/` that may switch on `DartclawEvent`" rule and its fitness gate; the `HealthService.slackReporter` note on what an unauthenticated `/health` map may hold.


## Acceptance Scenarios

- **S01 [OC01,OC02] [runtime] One failed classification reaches the alert target and the health row**
  - **Given** the content guard enabled on provider `claude` whose executable exits 1 after writing `OAuth session expired` to stdout, `guards.content.fail_open: false`, alerts enabled with one target and no `routes`, and an idle primary worker
  - **When** one piece of fetched content is scanned
  - **Then** the content is blocked; the target receives exactly one alert, rendered `[CRITICAL] Content Classifier Failure: …`, naming provider `claude`, reason `exit_nonzero` and outcome blocked; `GET /health` carries a `content_guard` object with `provider: "claude"`, `consecutive_failures: 1`, an ISO-8601 UTC `last_failure_at`, `last_failure_reason: "exit_nonzero"` and no `last_pass_at`; top-level `status` is still `healthy`; and the text `OAuth session expired` appears in neither the alert nor the `/health` body

- **S02 [OC01] A fail-open failure is announced as passed unscanned**
  - **Given** the guard on provider `claude` with `guards.content.fail_open: true` and a classifier that times out
  - **When** content is scanned
  - **Then** the content reaches the caller; one critical `content_classifier_failure` alert names reason `timeout` and outcome passed unscanned; the row counts the failure like a blocked one

- **S03 [OC01] An unrecognised label is a failure that blocks**
  - **Given** the guard with `guards.content.fail_open: true` and a classifier answering `maybe`
  - **When** content is scanned
  - **Then** the content is blocked; the alert and the row carry reason `invalid_label` and outcome blocked

- **S04 [OC01] Repeated failures collapse through the existing throttle**
  - **Given** alerts enabled with one target, `cooldown_seconds: 300`, `burst_threshold: 5`
  - **When** six classifications fail within the cooldown, with different reason codes
  - **Then** the target receives one alert immediately and, when the window closes, one `[CRITICAL] Content Classifier Failure Summary` carrying the suppressed count; `consecutive_failures` reads 6

- **S05 [OC02] A classification that returns a label resets the failure count**
  - **Given** a row with two consecutive failures, the last with reason `spawn`
  - **When** the next classification returns `prompt_injection` (the content is blocked as unsafe)
  - **Then** `consecutive_failures` is 0 and `last_pass_at` is set; `last_failure_at` and `last_failure_reason: "spawn"` are kept; no failure alert or event is produced

- **S06 [OC02] The Health page card shows the guard's state**
  - **Given** the guard wired on provider `claude`
  - **When** the administrator opens the Health page before any classification, after one failure with reason `environment`, and after a following pass
  - **Then** a Content Guard card in the Pub/Sub card's layout shows rows for provider, last pass, last failure, consecutive failures and last reason; its badge reads "no classifications yet" with both times shown as `never`, then "failing" with 1 consecutive failure and reason `environment`, then "ok" with 0

- **S07 [OC02] A disabled guard shows no row and no card**
  - **Given** `guards.content.enabled: false`
  - **When** `GET /health` is requested and the Health page is opened
  - **Then** the response has no `content_guard` key and the page has no Content Guard card

- **S08 [OC02] With alerts off the row still updates**
  - **Given** the S01 setup with `alerts.enabled: false` (the default)
  - **When** one classification fails
  - **Then** no alert is delivered, and the `content_guard` row shows `consecutive_failures: 1` with its reason


## Structural Criteria

- **SC01** `classifyAlert` names the new event in an explicit arm and stays wildcard-free; `AlertFormatter` stays event-blind.
- **SC02** The user and architecture docs describe the failure alert, its routing and the `content_guard` row, and list the new event.


## Scope & Boundaries

### Work Areas
- `packages/dartclaw_core/lib/src/events/` – new `ContentClassifierFailureEvent` part file; the barrel's `show` list.
- `packages/dartclaw_runtime/lib/src/alerts/alert_classifier.dart`, `alert_formatter.dart` – the alert arm and title.
- `packages/dartclaw_runtime/lib/src/health/` – new `content_guard_monitor.dart`; `health_service.dart` setter and `content_guard` key.
- `packages/dartclaw_runtime/lib/src/runtime/security_wiring.dart`, `harness_wiring.dart` – monitor construction and injection.
- `packages/dartclaw_runtime/lib/src/templates/health_dashboard.dart`, `web/pages/health_page.dart` – the card.
- Docs: `docs/guide/security.md`, `docs/guide/configuration.md`, `CHANGELOG.md`, `dev/architecture/observability-operations-architecture.md`, `dev/architecture/session-state-architecture.md` (§ 8 event list), `dev/architecture/security-architecture.md` (§ Content Classification and Redaction).

### What We're NOT Doing
- Settings guard summary showing provider and model – story S02 owns it.
- Per-reason alert types, a new counter or a failure threshold before alerting – FR5 fixes one type through the existing `AlertThrottle`.
- Persisting the row across restarts or live-updating the card (SSE, polling) – FR6 keeps it in memory, rendered on page load.
- A second log line with the full error – `ContentScan`'s existing failure log carries it; the monitor logs nothing.
- Any change to credential health or `CredentialHealthMonitor` – ADR-065 D4.
- Changing `AlertRouter` so an unlisted type reaches targets when `alerts.routes` is non-empty – existing routing; the docs say to add a route.


## Architecture Decision

**Approach**: One runtime `ContentGuardMonitor`, built in `SecurityWiring._wireContentGuard` with the resolved provider id and the event bus and passed to the `ContentScan` as story S01's outcome observer (its `onOutcome` parameter, receiving `ContentClassificationOutcome`), is the single writer of the content-guard row and the only producer of `ContentClassifierFailureEvent`; `HealthService` takes it through a late `contentGuardMonitor` setter (the `slackReporter` pattern, ADR-065 D4) set where `HarnessWiring` constructs `HealthService`, and the Health page reads the card from `getStatus()`'s `content_guard` map, so `/health` and the card render one source.
**Why this over the floor**: the floor is today's `ContentScan` log line, which FR5 and FR6 rule out ("fire a classification-failure event", "`/health` shall include a content-guard row"); extending `CredentialHealthMonitor` instead is ruled out by D4 ("Credential health is unchanged").
**Flow**: `ContentScan.evaluate` → observer → `ContentGuardMonitor` updates the row; on a failed outcome it fires `ContentClassifierFailureEvent` → `AlertRouter` → `classifyAlert` → targets → `AlertThrottle` → delivery. `HealthService.getStatus()` → `content_guard` → `/health` and `HealthDashboardPage` → card.


## Constraints & Gotchas

- **Constraint**: `HealthService` is built by `HarnessWiring`, after `SecurityWiring`, and is null in headless builds (no primary harness) – Workaround: `SecurityWiring` exposes the monitor (null while the guard is disabled), and `HarnessWiring` sets it on the service it constructs; nothing in `SecurityWiring` touches `HealthService`.
- **Constraint**: The event must be a `part` of `dartclaw_event.dart` under `packages/dartclaw_core/lib/src/events/`, or neither the sealed switch nor `dev/fitness/test/enum_exhaustive_consumer_test.dart` sees it; it must also join the barrel's `show` list for the runtime to name it.
- **Constraint**: `AlertFormatter._title` falls back to the raw type string – Workaround: add the `content_classifier_failure` → `Content Classifier Failure` entry; the burst summary title derives from it.
- **Constraint**: `/health` is unauthenticated, and the failed outcome carries the full error detail – Workaround: the monitor copies only provider id, timestamps, counter and reason wire name into the row and the event; the event has no detail field at all.


## Implementation Plan

### Implementation Tasks

- **TI01** `ContentClassifierFailureEvent` exists in `dartclaw_core`'s sealed hierarchy, unparented, carrying provider id, story S01's reason code, whether the content was blocked, and a timestamp, with no field for error detail, and is exported from the barrel.
  - Pattern: `packages/dartclaw_core/lib/src/events/credential_events.dart#CredentialHealthChangedEvent` (own part file, `toString` without detail).
  - **Verify**: `packages/dartclaw_core/test/events/event_bus_test.dart` – a new case: `on<ContentClassifierFailureEvent>()` receives a fired event with provider, reason and blocked flag intact
  - **SATISFIES**: S01, SC01

- **TI02** `classifyAlert` maps the event to a critical `content_classifier_failure` alert whose body and details (`Provider`, `Reason`, `Outcome`) name the provider, the reason wire name and `blocked` or `passed unscanned`; the formatter titles it "Content Classifier Failure".
  - Depends on TI01. Pattern: `alert_classifier.dart#_credentialAlert`; test support `packages/dartclaw_runtime/test/alerts/alert_test_support.dart#FakeAlertDeliveryAdapter`.
  - **Verify**: `packages/dartclaw_runtime/test/alerts/content_classifier_alert_test.dart` – a blocked and a passed-unscanned event each classify critical with those three details and the formatted text starts `[CRITICAL] Content Classifier Failure:`; through an `AlertRouter` with one target, six events inside the cooldown (burst threshold 5) deliver one alert, then one `[CRITICAL] Content Classifier Failure Summary` when the window ends; `cmd: dart test --reporter=failures-only dev/fitness/test/enum_exhaustive_consumer_test.dart` – passes with the new arm and no wildcard
  - **SATISFIES**: S02, S03, S04, SC01

- **TI03** `ContentGuardMonitor` records each outcome: a passed outcome sets `last_pass_at` and resets the counter; a failed one sets `last_failure_at` and `last_failure_reason`, increments `consecutive_failures` and fires one event; `status` returns `provider` and `consecutive_failures` always and each time or reason key only once set, as ISO-8601 UTC.
  - Depends on TI01. Pattern: `packages/dartclaw_slack/lib/src/slack_health_reporter.dart#SlackHealthReporter` for the map shape.
  - ASSUMPTION: the `content_guard` key and its field names (`provider`, `last_pass_at`, `last_failure_at`, `consecutive_failures`, `last_failure_reason`) follow `SlackHealthReporter`'s naming, since the PRD names the fields but not the keys – an owner preference for other names changes this task, scenario S01 and the docs only.
  - **Verify**: `packages/dartclaw_runtime/test/health/content_guard_monitor_test.dart` – a fresh monitor's map is exactly `provider` and `consecutive_failures: 0`; a blocked `exit_nonzero` failure fires one event (blocked true) and fills the failure keys; a fail-open `timeout` failure fires one with blocked false; an `invalid_label` failure fires one with blocked true and sets that reason; two failures then a `prompt_injection` pass give counter 0, `last_pass_at` set, failure keys kept, and no event for the pass; six failures read 6; a failure whose detail is `OAuth session expired` leaves that text in neither `jsonEncode(status)` nor the event's `toString()`
  - **SATISFIES**: S02, S03, S04, S05

- **TI04** With the guard wired, `SecurityWiring` passes its `ContentGuardMonitor` to the `ContentScan` and exposes it (null when the guard is disabled); `HealthService` has a `contentGuardMonitor` setter that adds the `content_guard` key to `getStatus()` without touching `status`; `HarnessWiring` sets it from `SecurityWiring` on the service it builds.
  - Depends on TI02, TI03. The test spawns a stub executable as `container_primary_credential_refusal_test.dart` does (`#!/bin/sh` script, `chmod +x`), wires `SecurityWiring` for real, and puts a real `AlertRouter` on the same bus.
  - Story S02 builds and refuses the classifier inside `SecurityWiring.wire` from the declared provider entries and an injected `Future<ProviderProbeEnvironment> Function(String providerId)` closure, with no startup probe; the test passes empty declared entries, the stub's absolute path as `providers.claude.executable`, and a closure returning a `ProviderProbeEnvironment` without a credential, so the stub's exit reaches the classifier as `exit_nonzero`.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/content_guard_failure_visibility_test.dart` – S01's Given and Then, asserted through `security.contentScan!.evaluate`, the fake delivery adapter and `HealthService.getStatus()` with a `FakeAgentHarness` in `idle`; a second case with `alerts.enabled: false` delivers nothing and still reads `consecutive_failures: 1`; `packages/dartclaw_runtime/test/runtime/security_wiring_content_scan_test.dart` – with the guard disabled the monitor is null, and `HealthService` without a monitor has no `content_guard` key
  - **SATISFIES**: S01, S07, S08

- **TI05** The Health page renders a Content Guard card from `getStatus()`'s `content_guard` map with `infoCardTemplate` in the Pub/Sub card's layout: badge "failing" (error variant) while `consecutive_failures` is above 0, "ok" (success) after a pass, "no classifications yet" (muted) before either, and absent times shown as `never`; no map, no card.
  - Depends on TI04. Pattern: the Pub/Sub block in `health_dashboard.dart#healthDashboardTemplate`.
  - ASSUMPTION: FR6's "empty times" render as `never`, the Pub/Sub card's rendering of an absent time, and "failing" takes the error variant because the alert is critical – the owner choosing blank cells or the warning variant would change only this template.
  - **Verify**: `packages/dartclaw_runtime/test/templates/health_dashboard_test.dart` – new cases render S06's three states with their badge text, variant class, `never` times, counter and reason, and no "Content Guard" card when the map is absent
  - **SATISFIES**: S06, S07

- **TI06** The docs state the shipped behaviour: `security.md` describes the `content_classifier_failure` alert (critical, throttled, carries provider, reason code and outcome, off by default, add a `routes` entry when `alerts.routes` is non-empty) and the `content_guard` row and card with its fields and story S01's reason codes (`unexpected` included); `configuration.md`'s content-guard prose names the alert and links `security.md` for the row; `observability-operations-architecture.md` adds the alert-table row and the `content_guard` health field; `session-state-architecture.md` § 8 lists the event under Unparented; `security-architecture.md` § Content Classification and Redaction names the monitor as the observer; `CHANGELOG.md` has an entry for the alert, row and card.
  - Story S02 leaves content-guard prose in `configuration.md` (provider, model default, refusals); the alert sentence and row pointer go there.
  - **Verify**: `` cmd: git grep -q content_classifier_failure -- docs/guide/security.md && git grep -q content_classifier_failure -- docs/guide/configuration.md && git grep -q content_classifier_failure -- CHANGELOG.md && git grep -q content_classifier_failure -- dev/architecture/observability-operations-architecture.md && git grep -q content_guard -- docs/guide/security.md && git grep -q content_guard -- dev/architecture/observability-operations-architecture.md && git grep -q ContentClassifierFailureEvent -- dev/architecture/session-state-architecture.md && git grep -q ContentGuardMonitor -- dev/architecture/security-architecture.md `` – every named document mentions its term
  - **SATISFIES**: SC02



## Final Validation Checklist

- On a running `dartclaw serve` with `guards.content.enabled: true`, `GET /health` carries the `content_guard` object and the Health page shows the Content Guard card reading "no classifications yet": no unit test drives the `HarnessWiring` injection through the composed runtime.

## Discovered Requirements

- **Title**: The outcome subscriber must not throw. **Description**: `ContentScan.onOutcome` exceptions propagate out of `ContentScan.evaluate` (documented on the field), so a throwing subscriber fails the guard chain closed; the runtime subscriber only fires the event and updates the reporter, and catches nothing it could not handle locally. The outcome carries the raw detail; only `ContentScan`'s log line is scrubbed (one line, escapes stripped, last 4 KiB). **Rationale**: S01 settled observer error semantics, which the FIS left open. **Interpretation**: keep S01's propagation; do not wrap the observer in a swallowing try. **Traced from**: S01/TI02. **Date**: 2026-12-10.
- **Title**: S02's seams for the event, row and end-to-end proof. **Description**: `SecurityWiring.contentScan` and `contentGuardProviderId` (`security_wiring.dart`) expose the wired scan and the resolved provider id the event and health row carry; `DartclawRuntime.contentScan` (`@visibleForTesting`) lets the end-to-end proof classify through the real wiring; `docs/guide/security.md` § Content Classifier is where the failure alert and health row text goes. Test fixtures (`harness_wiring_fixture.dart` `wireTestSecurity`) disable the content guard unless a probe-environment builder is passed. **Rationale**: these seams did not exist when this FIS was written. **Interpretation**: subscribe through these, adding no second provider-id resolution (ADR-054 one authority). **Traced from**: S02/TI05. **Date**: 2026-12-10.

## Implementation Observations

- ASSUMPTION: the card renders an absent last reason as `none` with the `value-absent` (muted) class, beside FIS's `never` for absent times, and colours a non-zero Consecutive Failures `text-error` – an owner preference for a blank cell or another word changes only `_contentGuardCard` in `health_dashboard.dart` and its tests.
- ASSUMPTION: TI04's proof drives the composed runtime (`DartclawRuntime.build`, real stub spawn, `GET /health` and `/health-dashboard` through `runtime.server!.handler`, a test `AlertRouter` with `FakeAlertDeliveryAdapter` on `runtime.eventBus`) rather than `SecurityWiring` alone, so it also proves the `HarnessWiring` injection; S07's FIS-named cases (monitor null when disabled, no `content_guard` key without a monitor) are in `security_wiring_content_scan_test.dart` – a requirement to keep the proof at `SecurityWiring` scope would only move the test.
- The monitor fires one event per failure, not per transition: `AlertThrottle` is the collapse (FR5 "no new counter or threshold"); `CredentialHealthMonitor`'s edge-triggering was not copied.
- Final Validation Checklist item, run on a live `dartclaw serve` (plain profile, port 4411, real `claude`): `GET /health` -> `"content_guard":{"provider":"claude","consecutive_failures":0}`, `status: healthy`; the Health page card read `Provider claude / Last Pass never / Last Failure never / Consecutive Failures 0 / Last Reason none / no classifications yet`. A `web_fetch` over `/mcp` (https://pub.dev/packages/path) then classified through the real CLI and set `last_pass_at`. A second serve (port 4412, `guards.content.provider: claude-guard` on a stub exiting 1 with `OAuth session expired`) read `last_failure_reason: "exit_nonzero"`, `consecutive_failures: 1`, top-level `status: healthy` after one `web_fetch`; the text appeared only in the server log line.
- Visual validation (fresh reviewer, `andthen:visual-validation`, desktop 1280×900 and mobile 375×812, states no classifications yet / failing / ok): pass, no P1/P2; one P3 on the existing grid (service cards stretch to the tallest card, so footer badges sit at different heights). Screenshots: `.agent_temp/s03-validation/visual/`.
- Deferred to plan-final verification: fast tier `mise check`'s `mise run test` part (source: Step 3 fast tier; command `mise run test`; assertion: the fast suite stays green). Run here instead: `mise run lint`'s parts – `dart analyze --fatal-infos` no issues, `dart run dev/tools/arch_check.dart` 18/18 PASS, and `dart format --line-length=120 --output=none --set-exit-if-changed .` reporting only a foreign file (below).
- NOTICED BUT NOT TOUCHING: `dart test dev/fitness` fails `max_test_file_loc_test` on `packages/dartclaw_workflow/test/workflow/built_in_workflow_contracts_test.dart` (1449 lines; committed in `4c3cf2cdb` by another session), and the format gate reports `packages/dartclaw_workflow/test/workflow/workflow_validator_reference_rules_test.dart`, another session's uncommitted work. Both belong to the session working in `dartclaw_workflow`; the other 120 fitness tests pass.
- Reviewed: fresh reviewer, `andthen:review --quick --fix --auto` (code lens plus Critic; FIS items checked by hand) over the story's changed paths against this FIS – no defects, nothing routed Fix, no fixes applied; one LOW Note open (spec-stale Final Validation Checklist wording, Drift Note below). Visual validation: pass (above).

#### DRIFT
- spec-stale: the Final Validation Checklist item's reason "no unit test drives the `HarnessWiring` injection through the composed runtime" no longer holds – `content_guard_failure_visibility_test.dart` drives it; the live-serve check stays valid and was run (above) | Stale targets: this FIS § Final Validation Checklist | –
