# PRD Brief – Factory Loop: Run Feedback, Outcome Metrics, Improvement Proposals and Factory UI

> **Superseded by [prd.md](prd.md)** (2026-11-20). This brief is kept as the PRD's source; where they differ, the PRD wins.

**Status**: **Planned as one release directly after 0.28.1, intended 0.29 (owner, 2026-11-13; re-cut by theme
2026-11-17).** Built at the same time as [Team Brain](../0.30/prd-brief.md) (intended 0.30) on its own
branch, and merges first (§ Parallel development with Team Brain). Number assigned at kickoff (numbering policy,
2026-09-03). Prepare the full PRD at milestone start
**Prepared**: 2026-11-13 09:02 CET, from the [Warp Factories research](../../research/warp-factories-2026-11/research.md)
**Theme**: DartClaw used as a software factory: show the work first, measure each run, and turn recurring review
feedback into proposed changes to the workflows and skills that caused it
**Backlog sources**: [Run Outcome Metrics](../../INSPIRATION-BACKLOG.md#run-outcome-metrics-autonomy-cycle-time-cost-per-run),
[Workflow Improvement Proposals](../../INSPIRATION-BACKLOG.md#workflow-improvement-proposals-from-failed-runs),
[Factory UI](../../INSPIRATION-BACKLOG.md#factory-ui-work-first-navigation-runs-list-run-timeline-definition-view)

## Summary

DartClaw runs coding work through tasks, workflow runs and scheduled jobs, with human review at approval gates and
task review. It records turns, tokens and review outcomes, but keeps only the latest feedback per task or gate, adds
nothing up per run, and never feeds a recurring correction back to the workflow or skill that caused it. Its
self-improvement stops at memory (`errors.md`, learnings, nightly reflection, `memory-curation`). The UI puts Tasks
and Workflows 6th and 8th in a collapsed "System" group.

## Proposed Scope

### The loop, ≈5 stories

- **F1 – Review-feedback record.** Append-only: run or task, project, step, resolution (`accept`, `reject`,
  `push_back`, `approved`, `changes_requested`), text, resolver, time. Written by task review and workflow gates
  beside what they write today; push-back's `pushBackComment` and a gate's `<step>.approval.feedback` stop being the
  only copy. Read path for agents and the CLI. PostgreSQL storage authority.
- **F2 – Run outcome metrics (W1).** Per task and workflow run, derived at query time: human interventions (F1 rows
  plus follow-up turns), wall-clock from start to accepted, tokens and cost from turn traces. A CLI summary and one
  web page with a time range and a definition per metric. A slice of Cross-Surface UX TR-13, which keeps the
  per-harness breakdown.
- **F3 – Improvement proposals (W3 v0).** A bundled, propose-only workflow over F1 rows, host-recorded failures
  (failed steps, retries, holds) and `errors.md`; never raw transcripts. It opens a PR against the project's workflow
  definitions or project-local skills, or an issue on the AndThen repo for a finding against an AndThen skill. Each
  proposal states problem, fix, target and the cited runs; below a minimum evidence count it raises nothing. The
  merge is the human gate; nothing is written to a workflow, skill or prompt without it.
- **F4 – Improvement inbox, minimal (U6).** Open and resolved proposals with links to their PR or issue and the
  cited runs, and the proposer's approval rate.
- **F5 – Work-first navigation (U1).** A top-level "Work" group (runs, workflows, waiting on you) separate from
  System.

### Factory UI, ≈4 stories

- **F6 – One runs list (U2).** Tasks, workflow runs and scheduled runs together: origin badge (Slack, Google Chat,
  Web, schedule, MCP, CLI), starter, status filters, a "show background runs" toggle, waiting-on-you at the top. A
  view over existing records; Parallel Threads Phase A later adds queue and admission states to it.
- **F7 – Workflow definition view (U4).** Per step: role, harness and model, skill, allowed tools, MCP servers,
  secrets, container profile, link to the source YAML. Workflow track slice 1 reuses it for the pre-run review of
  generated definitions (TR-12).

### Out of scope

- LLM-judge scorers (W2), benchmarks (W4), the run timeline (U3, Cross-Surface UX TR-9), the outcomes dashboard's
  Scores tab. F1 gives W2's human-review half for free.
- Automatic application of any proposal; per-proposal UI beyond F4.

## Prerequisites and open questions

- **0.28.1 testing profile** that seeds completed, failed and approval-waiting workflow runs and tasks, so every
  screen here can be visually validated. The 2026-11-10 capture found none on `visual`, although its `run.sh` says
  those surfaces render with seeded content; likely stale since PostgreSQL-only storage (0.27).
- **Unverified:** whether a bundled workflow step can open an issue on the AndThen repo with the credentials it
  holds (F3). Settle first at kickoff; the fallback is a PR-body note on the project PR.
- **Unverified:** whether audit or event records already keep earlier review rounds (F1 may then backfill).
- **To decide at PRD time:** where F3 proposals live (a run artifact, or derived from forge state), and the minimum
  evidence count and batching cadence. Warp's inbox approved 13 of 51 (25%).

## Sequencing

F2, F3 and F4 need F1; F5 is independent; F6 sits in F5's "Work" group, so F5 lands first. F6 precedes Parallel
Threads, which extends it. Knowledge Interop FR10's DartClaw-on-DartClaw instance is F3's proving ground on DartClaw's
own workflows and AndThen.

## Parallel development with Team Brain

Owner, 2026-11-17: this milestone and Team Brain are implemented at the same time and merged one after the other.
They share no feature code (tasks, workflows and web navigation here; the knowledge read authority, labels and the
evidence corpus there), so the contract covers only where both edit the same files.

- **Branches.** Both are cut from the 0.28.1 squash at one kickoff, which assigns both numbers and renames both spec
  directories. Each has its own checkout, exported bundle under `dev/bundle/docs/specs/<version>/` and `plan.json`:
  Factory Loop on `feat/0.29` in the main `dartclaw-public` checkout, Team Brain on `feat/0.30` in a worktree, exported
  with `--public-repo <worktree>` (owner, 2026-11-20).
- **Merge order.** Factory Loop squash-merges to `main` first. Team Brain then merges `main` into its branch, does the
  reconciliation below, re-runs the full release check on the merged tree, and squash-merges. If Team Brain is ready
  first, it waits; swapping the order is an owner decision made then.
- **PostgreSQL schema.** Each branch adds only its own tables and columns. After the merge, Team Brain regenerates the
  expected schema that the startup check compares against (`schema_identity.dart`, `postgres_schema_gate.dart`) and
  re-runs the PostgreSQL contract suite.
- **Package size targets.** `dev/tools/loc_target.dart` fails growth of 10% or more over a package target. Each branch
  must pass alone; after the merge Team Brain re-measures, and a combined breach (most likely `dartclaw_runtime`)
  gets a reviewed exception note in that file's existing format, or a trim.
- **Navigation.** This milestone owns the sidebar restructure (F5, `sidebar.dart`). Team Brain adds no navigation
  entries on its branch; its label work stays inside the Knowledge pages, and any new entry is placed in the new
  structure after the merge.
- **Registrations and config.** Both may add MCP tools, service wiring and config keys. Keep each addition in its own
  block so the merge is a union; Team Brain resolves the conflicts.
- **Shared documents.** Each branch writes only its own CHANGELOG section and its own `dartclawVersion`. Glossary rows
  merge as a union (Team Brain: reader, domain label, evidence record, connector). Architecture docs and their
  "Current through" markers, and the user guide index, are updated by each branch for its own subsystems; Team Brain
  reconciles the markers after the merge.
- **Visual validation.** Both use the seeded `visual` profile from 0.28.1. Factory screens are captured on this
  branch; Team Brain re-captures any shared page (navigation, Knowledge Hub) after the merge.

## Sizing

≈ 9 stories (F1–F7; F3 may split in two), at the low end of the 10–14 target.
