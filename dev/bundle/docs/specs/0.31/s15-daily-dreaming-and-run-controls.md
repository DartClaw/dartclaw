# Daily Dreaming and run controls

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S15

## Feature Overview and Goal

**Intent**: An operator can find decisions and corrections from ordinary conversations each day and see how much work remains.

**Expected Outcomes**

- [OC01] The operator can enable and control one daily Dreaming job independently of journal and curation.
- [OC02] The job reviews eligible completed exchanges once per source range and resumes from committed progress.
- [OC03] Foreground work keeps priority and the operator can see each run's outcome, usage and deferred work.

## Required Context

- `docs/specs/0.31/prd.md#dreaming` – scheduled and requested entries share private review.
- `docs/specs/0.31/prd.md#d1-find-new-work-once` – trigger, completion order, settlement and limits.
- `docs/specs/0.31/prd.md#d2-extract-within-one-audience` – the two-day correction and evidence rules.
- `docs/specs/0.31/prd.md#d3-review-before-remembering` – review freshness and run history boundary.
- `docs/mockups/dreaming/inventory.md#pages-and-primary-journeys` – journey 1 and its linked Scheduling states, with the hub, Afterglow notes and validation report in the story assets.
- `dev/adrs/031-native-first-structured-outputs.md#decision` – provider constraint where available for S14's typed contract.

## Acceptance Scenarios

- **S01 [OC01] [runtime] Dreaming runs daily after the operator enables it**
  - **Given** Dreaming is off by default and a single active conversation has a completed exchange from a discussion that used no tools.
  - **When** the operator enables Dreaming in Settings → Memory, leaves journal and curation off and restarts to load the setting.
  - **Then** before restart, Scheduling distinguishes the saved setting from the unloaded job. After restart it shows one daily job, the next run with its time zone and no outcome until the first fire. That fire reviews the conversation through S14's findings path and links to Memory → Reviews. Runs links back to Scheduling.
- **S02 [OC01,OC02,OC03] [runtime] Pause and Run now share the same job**
  - **Given** a daily fire and manual action are ready together, and later the operator pauses Dreaming while eligible work is available.
  - **When** the triggers race, a second manual action arrives through the jobs API during a fire, and the operator runs it from Scheduling while paused before choosing Resume.
  - **Then** each overlapping range settles once, with one run record for the admitted fire and no second dispatch. While paused, timer fires do no work. A manual fire still completes, updates the last outcome and leaves daily runs paused until explicitly resumed. Controls announce running and terminal states. Unauthorized requests and actions on an unloaded job cannot dispatch.
- **S03 [OC02] [runtime] The next run finds late completions across midnight and restart**
  - **Given** a first scan with more history than its bound, a completed 23:00 exchange just beyond its first range, and a queued request stored before another exchange whose answer settles inside that range.
  - **When** the bounded run completes, a day is missed, the queued answer settles and serve restarts before the next daily run.
  - **Then** the review identifies its starting position and actually covered prefix. The next run finds the completed 23:00 exchange and the queued answer regardless of timestamp or storage position. Each appears once in newly reviewed counts. A partial preview still has its actual reviewed position and cannot authorize a change while later eligible completions remain unread.
- **S04 [OC02,OC03] [runtime] Interrupted or invalid work cannot move progress**
  - **Given** a run is processing more than one eligible range and the first range has already committed.
  - **When** the process stops immediately before or after committing the next range, or the findings result is malformed.
  - **Then** restart reports the interrupted fire and the next allowed run continues from committed progress. No unread exchanges count as processed, no committed proposals reappear, and invalid output does not settle a range. A valid no-findings result settles the exact covered range. Reset, archival, deletion, compaction and process exit alone start zero Dreaming calls. A reset followed by a late settlement or a new message cannot backfill the old lifetime into the replacement.
- **S05 [OC02] [runtime] Tomorrow's correction can cite yesterday's original**
  - **Given** Monday was proposed in a completed exchange the first daily run reviewed, and the next day's only new exchange says “move it to Thursday” with a Wednesday dependency and an unresolved venue.
  - **When** the daily run and a requested Session summary review the same evidence, including a variant where the earlier original is unavailable or outside the read budget.
  - **Then** only bounded and currently authorized originals from that conversation can establish the reference. A successful correction uses the new and earlier source IDs and counts one new exchange plus the reread. Both entries share at most one matching private proposal per destination. They leave the unresolved venue open, omit an unsupported correction, and never cite yesterday's report or revive a rejected proposal. Later evidence makes the previous preview stale and requires a fresh review for any change to an accepted entry.
- **S06 [OC03] [runtime] An empty or deferred fire reports what happened**
  - **Given** one cursor is current, another conversation has eligible work beyond the run limits, and foreground work can occupy or request the remaining execution capacity.
  - **When** each case runs, including input, output, call, elapsed and spend exhaustion and a provider with unavailable usage or cost reporting.
  - **Then** the empty fire records zero calls. A completed scan with no findings differs from a deferred, refused or interrupted fire. Foreground can proceed without waiting on Dreaming retries. An unprocessed or unvalidated range does not advance the cursor. A fully processed range with a valid unresolved finding settles without inventing a change. History shows bounded run status, usage, cost where available, and deferred count or unavailable without source or proposal content.

## Structural Criteria

- **SC01 [runtime]** The audited state of one fire and the durable progress of a conversation are independent. Compare the lifetime, audience and expected cursor at settlement, and advance only with the S14 review settlement or validated empty result. Earlier context rereads do not move the cursor. Record only the processed prefix, even if a newer completion arrives during extraction.
- **SC02 [runtime]** Before any provider dispatch, select finite limits for source reads and exchanges, input, output, model calls, wall time and spend. Enforce them through the existing execution and governance boundaries. Defer when a safe dispatch cannot be established. Never wait for another lease while holding one or use the primary lane as a fallback.
- **SC03** The scheduling guide, config reference and architecture describe the loaded daily schedule, status semantics, cursor lifecycle and differences from journal and curation.

## Scope & Boundaries

### Work Areas

- Typed Memory config, Settings metadata, and the existing job registration, actions and run records.
- Dreaming cursor settlement, bounded extraction admission and cleanup through conversation and review owners.
- Scheduling, Runs and public configuration, usage and architecture documentation.

### What We're NOT Doing

- S14 owns findings, source-only notes and review storage. S16 owns approval and actual write enforcement for stale proposals.
- Keep journal and curation independent. Scheduled Dreaming has no apply, publication or delivery path.

## Architecture Decision

**Approach**: Extend ScheduleService and PromptJobRunRepository for one built-in fire, then delegate one conversation and audience at a time to S14's bounded findings path.

## Constraints & Gotchas

- `ScheduleService.runJobNow` excludes ordinary callbacks. Its callback branch creates a cron session, bypasses `_FireRecord.begin` and logs the callback result. Admit Dreaming explicitly through both fire paths and persist counts, usage and typed status only, including for no-work fires. Keep unrelated callback jobs ineligible for Run now, and preserve the built-in ID against shadowing.
- Use S03's eligible completion position and S07's audience check. Never derive progress from the last run time or a general conversation revision.
- ASSUMPTION: Start at the earliest eligible exchange of each active lifetime and process a bounded prefix – a specified initial lookback would change the start. Report the actual starting position.
- Use S14's authorized source and output validation at dispatch and settlement. Neither a provider-supplied cost after dispatch nor the existing daily governance precheck alone establishes a spend ceiling for this fire.

## Implementation Plan

### Implementation Tasks

- **TI01** Settings and both trigger paths address one loaded job.
  - Follow `memory_config.dart#MemoryConfig` and `scheduling_wiring.dart#validateMemoryCurationConfig` for `memory.dreaming.enabled` and restart-tier registration. Read next fire from the scheduler, and use its existing API for manual and pause actions. The existing jobs CLI uses that API.
  - **Verify**: `packages/dartclaw_runtime/test/integration/dreaming_scheduling_test.dart#runs the loaded daily job once and preserves pause on manual fire` – start from production wiring and authenticated routes with fake clock and provider transport. Exercise both race orders, paused manual execution, Resume, unloaded and unauthorized actions, job ID collision and unrelated callback refusal. Check first and last outcome, navigation and announced control states.
  - **SATISFIES**: S01, S02
- **TI02** Settled prefixes survive interruptions without duplicate or skipped evidence.
  - **Verify**: `packages/dartclaw_runtime/test/integration/dreaming_progress_test.dart#settles bounded completion ranges across interruption and reset` – admit real exchanges and a late outcome, inject stops on both sides of settlement, then reopen the same stores. Count a coalesced pair once while retaining both original IDs. Inspect exact range, current and reviewed completions, cursor, original IDs, proposal counts and calls across midnight, a missed day, a valid empty result, invalid output and lifetime retirement.
  - **SATISFIES**: S03, S04, SC01
- **TI03** A later fire and a requested summary agree on private correction evidence.
  - **Verify**: `packages/dartclaw_runtime/test/integration/dreaming_progress_test.dart#rereads earlier originals without advancing progress twice` – run both entries through S14 with recorded inputs and typed outputs. Repeat after rejection and earlier-source revocation. Check proposal identity, unresolved findings, freshness, exact counts and unchanged canonical memory.
  - **SATISFIES**: S05
- **TI04** Background limits produce real deferrals and content-free run records.
  - **Verify**: `packages/dartclaw_runtime/test/integration/dreaming_scheduling_test.dart#enforces limits and reports outcomes without conversation content` – fill each budget independently at the provider or source boundary and check sends, cancellation, leases, admitted foreground and unadvanced ranges. Verify actual usage fields and unavailable values through Scheduling, Runs and emitted diagnostics, including a zero-work fire and a no-findings scan. Follow both a valid unresolved finding and an interrupted scan with another fire and verify the exact next position.
  - **SATISFIES**: S06, SC02
- **TI05** Operator and architecture documentation describe the same fire and progress.
  - **Verify**: `inspect: dev/architecture/observability-operations-architecture.md:334` – compare the Scheduling flow and affected figure, `docs/guide/scheduling.md` and the generated config reference against the loaded and interrupted-run tests. Extend the existing upgrade if the run or cursor schema changes.
  - **SATISFIES**: SC03
