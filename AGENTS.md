# DartClaw – Agent Rules

## Project Overview

**DartClaw** – an experimental, security-conscious AI agent runtime in Dart: an AOT-compiled host (no npm) driving Claude Code, Codex, and ACP agent harnesses. Prototype, single maintainer: breaking changes are fine; correctness and simple design beat backward compatibility.

### Binding Rules

`dev/PRODUCT.md` § Core Philosophy is binding; breaking it is a defect. The most-missed rules:

- **Scope is a contract.** Every changed line traces to the request, the active spec, or a Boy Scout tidy (a behavior-preserving fix in code or docs the change already edits, or a mechanical one elsewhere). Surface larger adjacent improvements; don't make them.
- **Fix, don't defer.** Fix production code behind a test hazard or defect in the same change. Tech Debt takes only what needs a requirements input or an architecture decision.
- **Good enough for real use.** Handle an edge case only if it has occurred in use or risks a security boundary, data loss, or unbounded cost; otherwise fail with a clear error. Drop review findings about hypothetical cases; don't fix or backlog them (`PRODUCT.md` § Proportionality).
- **Model-first delegation, one authority per concern** ([ADR-054](dev/adrs/054-model-first-delegation-and-one-authority-per-concern.md)). The host validates a model-supplied value once against its schema or tool contract and fails the step on a miss; it never repairs, re-derives, defaults, or scrapes prose. Each concern has one owner: extend it, never add a second parser, validator, resolver, formatter, schema constant, or policy evaluator. A decision stays host-side and deterministic if it is a security boundary, a cost or capacity bound, a persistence invariant, a protocol, channel-exact formatting, or must work while the model is wedged; check the ADR's carve-out before concluding otherwise. Reviews report a breach of either rule as a defect, citing the ADR.

### Repository Layout

- `packages/` – the Dart pub workspace. `dartclaw_client` is the dependency-free HTTP/SSE client for a running server; the `dartclaw` umbrella re-exports only the client tier (client + kernel), never the runtime.
- `apps/dartclaw_cli/` – the AOT CLI; commands register in `lib/src/runner.dart`.
- `docs/` – user guides. `dev/` – contributor and agent knowledge. `dev/fitness/` (`dartclaw_fitness`, zero production dependencies) – repo-wide architecture gates.
- Each `packages/<name>/` and `apps/<name>/` has an `AGENTS.md` (conventions, gotchas, internals): read it once per session before editing there, and fix it in the same change when your change falsifies it. Its `CLAUDE.md` only imports `@AGENTS.md`; put nothing else there. This root file holds cross-cutting rules only.

## Project Document Index

Read a document whole when its trigger matches; skills cite entries by name, so keep names stable. Prune when appending; split an oversized document into topic files beside it, one pointer line each, opened only when the task names the topic. Fix a document your change makes wrong in the same change. Where a document and the code disagree on a fact (path, symbol, route, label, command), the code wins; on a rule, decision, spec, or intended behaviour, surface the conflict, since either may be wrong.

Create a missing document and its entry from `project-document-templates.md`, else via a subagent running `andthen:init` with `seed <name>`. All inputs for the active milestone belong in this checkout. Keep the roadmap, product and inspiration backlogs, competitive analysis and future drafts private. Write paths from the public repository root. Cite private sources by title and section.

- **Product** – `dev/PRODUCT.md`: vision, Core Philosophy, scope, § Deciding, non-goals (rejected concepts included), Proportionality facts. Read before proposing a feature, design, or new machinery, triaging a request, or settling a direction or strategy question; § Deciding says which option wins and what only the owner decides.
- **Specs & Plans** – `dev/specs/<version>/`: `prd.md`, `plan.json`, one feature implementation spec (FIS) per story (`s01-*.md`, …), and optional `intent.md`. Keep only the active version here. Its PRD governs scope once implementation starts. Read the governing FIS before implementing. Update it and its plan row as you go. Give `plan.json` one writer at a time. Story subagents never write it during breakdown. Decompose an oversized FIS (`OVERSIZE:`).
- **Spec Lifecycle** – `dev/guidelines/SPEC-LIFECYCLE.md`: authoring, implementation, live qualification and release consolidation. Read before starting a plan or closing a milestone.
- **Decisions** – `dev/DECISIONS.md`: ADR index, Still Current notes, supersession lineage. Read before proposing or changing a design or architecture choice; don't relitigate a settled one without new evidence.
- **ADRs** – `dev/adrs/` (public-safe research appendices in `dev/adrs/research/`). Read the cited ADR before revisiting a decision; add one per new decision.
- **Research** – `dev/specs/<version>/research/`, indexed by its `INDEX.md`. Include the evidence needed to implement and test the active spec. Keep original studies and unrelated research private.
- **Architecture** – `dev/architecture/`: `system-architecture.md`, a deep-dive per subsystem (e.g. `control-protocol.md`, `security-architecture.md`, `configuration-architecture.md`), `architecture-governance.md`. The hand-written SVGs in `dev/architecture/diagrams/` and `docs/guide/recipes/diagrams/` are the source of truth; conventions and render check in `dev/architecture/diagrams/README.md`. Read before changing or reasoning about a component, boundary, or data flow; update doc and figure together.
- **Domain Map** (Context Map) – `dev/architecture/context-map.md`: bounded contexts, subdomain classes, integration patterns; canonical context names. Read before placing a feature, boundary, or integration.
- **Ubiquitous Language** – `dev/UBIQUITOUS_LANGUAGE.md`: canonical terms, synonyms to avoid. Read before naming or describing domain concepts; add a row when a term settles.
- **Prompt Surfaces** – `dev/architecture/PROMPT-SURFACES.md`: every host-authored model-facing prompt, schema over model output, and model-reply parser, with its output contract and validator. Read before adding or re-contracting one.
- **Guidelines** – `dev/guidelines/`. Read a guideline when its condition under Project Guidelines and Standards matches the task.
- **Wireframes** – `dev/wireframes/`, indexed in `page-inventory.md`, with departures in `deviations.md`. Read before changing a flow.
- **Mockups** – `dev/specs/<version>/mockups/<feature>/`: frozen interactive pages and inventory. Read before building or validating a screen. A mockup takes precedence over a wireframe.
- **Design System** – `dev/design-system/`: `DESIGN.md` is canonical (tokens, rationale; YAML frontmatter per the [DESIGN.md spec](https://github.com/google-labs-code/design.md)), rendered by `tokens.css`, `components.css`, `icons.css`, `showcase.html`. Read before writing UI markup, styles, or templates; update when adding a token or component.
- **Visual Validation** – `dev/guidelines/VISUAL-VALIDATION-WORKFLOW.md`: serving, auth, capture, viewports, the UI smoke test (`dev/testing/UI-SMOKE-TEST.md`), testing profiles. Read before capturing a screen; validate a UI change on screen, never from code alone.
- **Learnings** – `dev/LEARNINGS.md`. Read at task start; add a bullet when bitten by a non-obvious failure that passes its admission test.
- **Tech Debt** – `dev/TECH-DEBT-BACKLOG.md`: only debt needing a requirements input or an architecture decision. Read when working in an area with a listed item; add an entry when deferring such a fix.
- **Key Dev Commands** – `dev/guidelines/KEY_DEVELOPMENT_COMMANDS.md`: run, build, example configs, the CI-equivalent gate, the `fast`/`full`/single-test tiers, Windows and Linux VM scripts. Read before running verification.
- **Contributing** – `CONTRIBUTING.md`: setup, branches and checks. Read before starting a branch, committing or opening a pull request.
- **Testing Profiles** – `dev/testing/README.md`: scenarios, profiles and hardware setup. Read before running a scenario or smoke test.
- **Testing Strategy** – `dev/guidelines/TESTING-STRATEGY.md`: four-layer pyramid, async patterns, coverage, shared fakes, anti-patterns. Read before authoring tests.
- **User Guide** – `docs/guide/`, `docs/sdk/`. Read the relevant guide before changing user-facing behavior, config keys, CLI, channels, web UI, or the SDK (e.g. `configuration.md` covers `providers.*`, `workflows-reference.md` workflow YAML fields).
- **Changelog** – `CHANGELOG.md`. Add an entry for every user-facing change.
- **Built-in Workflows** – `dev/tools/dartclaw-workflows/README.md`: the shipped `implement-story`, `implement-prd`, `code-review`, and serve-only `propose-improvements` workflows, and `run.sh`, which runs the first three on this checkout. Read before running one.
- **Agent Temp** – `.agent_temp/`: scratch for reviews, research, and QA; never ship from it.

## Rules and Guardrails

### Project Guidelines and Standards

- **Read** `dev/guidelines/DART-EFFECTIVE-GUIDELINES.md` § Dart 3.13 and § Dart 3.14 before writing Dart, because the workspace's language version is newer than most Dart you have seen; read it whole when simplifying or reviewing Dart.
- **Read** `dev/guidelines/DART-PACKAGE-GUIDELINES.md` when touching a pubspec or workspace package.
- **Read** `dev/guidelines/HTMX-GUIDELINES.md` before writing web UI fragments, `dev/guidelines/TRELLIS-GUIDELINES.md` before writing templates.
- **Read** `dev/guidelines/RELEASE_PREPARATION.md` when preparing or shipping a release; shipping `feat/<version>` is releasing it.
- **Read** `dev/guidelines/PARALLELS_LINUX_AGENT_VM.md` before provisioning or customizing the Linux agent VM.

### Conventions

- Comments state rationale only (a constraint, invariant, or workaround the code cannot show); public API dartdoc states the contract. Full rules: `DART-EFFECTIVE-GUIDELINES.md` § Proportionality & Anti-Rot.
- No story IDs or titles in code, filenames, or user-facing docs; project and development documents may use them.
- Keep feature-specific inputs, runbooks and qualification ledgers under `dev/specs/<version>/`. Archive them privately at release per Spec Lifecycle. Keep raw evidence under `.agent_temp/`.
- Tests pass on Linux and macOS: prefer Dart APIs to platform-specific shell flags.
- Take timestamps from `date '+%Y-%m-%d %H:%M %Z'`; internal time may be in the wrong timezone.

### Verification

- **Formatting is a hard CI gate** that runs before analysis, so drift hides later failures. Before committing, pushing, or calling a CI fix done, run `dart format --line-length=120 --output=none --set-exit-if-changed .`; format any reported files, include them in the change, and rerun.
- Fix every analyzer diagnostic; run `dart analyze` before calling work done. In a fresh checkout or worktree first run `dart run dev/tools/embed_assets.dart` and `dart pub get --directory dev/tools/mascot_favicon --enforce-lockfile`, or analysis fails on generated asset libraries and `package:image`.
- Run the CI-equivalent gate (Key Dev Commands) before pushing shared branches, before calling a CI fix done, and after changes to package boundaries, tests, build tooling, workflow definitions, or cross-package behavior. Release preparation meets it through `RELEASE_PREPARATION.md`'s evidence reuse.

### Spec-Driven Development

- **Release gates are never story scope.** A story proves itself with its own tests plus the `fast`/`full` tiers; candidate-wide gates belong to release preparation, so a plan task re-running one duplicates scope.
- **Keep stories package-scoped**: one `packages/<name>/` or `apps/<name>/` each, crossing only for cross-cutting seams, so the implementer's context is one package's `AGENTS.md`, source, and tests.
