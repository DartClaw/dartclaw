# Rules, Guidelines and Project Overview for Coding Agents – DartClaw

## Project Overview

**DartClaw** – an experimental, security-conscious AI agent runtime built with Dart: an AOT-compiled host (no npm) driving Claude Code, Codex, and ACP agent harnesses. Prototype stage, single maintainer: breaking changes are fine, because correctness and simple design come before backward compatibility.

### Binding Rules

The Core Philosophy in `dev/state/PRODUCT.md` is binding: a change that breaks it is a defect, not a matter of taste. The rules agents most often get wrong:

- **Scope is a contract.** Every changed line traces to the request, the active spec, or a Boy Scout tidy (a behavior-preserving fix in code or docs the change already edits, or a mechanical one elsewhere); larger adjacent improvements get surfaced, not done.
- **Fix, don't defer.** Fix production code that causes a test hazard or defect in the same change. `dev/state/TECH-DEBT-BACKLOG.md` takes only what cannot be fixed without a requirements input or an architecture decision.
- **Good enough for real use.** Handle an edge case only when it has occurred in use or risks a security boundary, data loss, or unbounded cost; anything else fails with a clear error, and a review finding about a hypothetical case is dropped, not fixed or backlogged (`PRODUCT.md` § Proportionality).
- **Model-first delegation, one authority per concern** ([ADR-054](dev/adrs/054-model-first-delegation-and-one-authority-per-concern.md)). The host validates a model-supplied value once against its schema or tool contract and fails the step on a miss; it never repairs, re-derives, defaults, or scrapes prose. Every concern has one owner, so extend it instead of adding a second parser, validator, resolver, formatter, schema constant, or policy evaluator. A decision stays host-side and deterministic if it is a security boundary, a cost or capacity bound, a persistence invariant, a protocol, channel-exact formatting, or must work while the model is wedged; read the ADR's carve-out before concluding otherwise. A review reports a breach of either rule as a defect, citing the ADR.

### Repository Layout

- `packages/` – the Dart pub workspace, each package with its own `lib/`, `test/`, and `pubspec.yaml`. `dartclaw_client` is the dependency-free HTTP/SSE client for a running server; the `dartclaw` umbrella re-exports the client tier only (client + kernel), never the runtime.
- `apps/dartclaw_cli/` – the AOT-compilable CLI; `lib/src/runner.dart` registers its commands.
- `docs/` – end-user guides. `dev/` – contributor and agent knowledge: state, architecture, guidelines, testing, tooling. `dev/fitness/` (`dartclaw_fitness`) holds the repo-wide architecture gates and has zero production dependencies.

### Package-Scoped Rules

Each `packages/<name>/` and `apps/<name>/` has an `AGENTS.md` with that package's conventions, gotchas, and internal architecture. Read it once per session before editing or creating files in that directory, and update it in the same change when your change makes a fact in it wrong. Its sibling `CLAUDE.md` is only the `@AGENTS.md` import; never put content there. Keep this root file to cross-cutting rules.


---


## Project Document Index

Documents here are read whole when their trigger matches, so keep them short and trim stale entries when you append. Split one that grows too long into topic files beside it, leaving a pointer line per file in it; open a topic file only when the task names its topic. Skills refer to documents by entry name, so keep names stable.

When a document's factual description of the code (a path, symbol, route, label or command) disagrees with the code, trust the code and fix or delete the stale statement in the same change. When it states a rule, invariant, decision or spec, or a behaviour the code may have broken, surface the conflict, because either side may be the defect.

Create a document that does not exist yet, and its entry here, from `project-document-templates.md`, or through a subagent that invokes the `andthen:init` skill with `seed <name>` when that file is not loaded. Planning documents (PRDs, plans, FIS, roadmap, research, wireframes) are canonical in the private repo `../dartclaw-private/`, absent from a public-only checkout; public work sees them only as exported bundles.

- **Product** – `dev/state/PRODUCT.md`: vision, the binding Core Philosophy, scope, the Deciding rules, non-goals (firmly rejected concepts included), Proportionality facts. Read before proposing a feature, a design, or new machinery, triaging a request, or settling an open direction or strategy question: features anchor to it, its stage and scale size what gets built, and § Deciding says which option wins and what only the owner decides.
- **Roadmap** – `../dartclaw-private/docs/ROADMAP.md` (private): the sole roadmap – active milestone, follow-ups, future scope. Read when sequencing work across milestones; maintainers update it when a milestone opens or ships. Public-only work uses its assigned requirements or exported plan; never create a public mirror.
- **Specs & Plans** – `dev/bundle/docs/specs/<version-or-feature>/` (support docs in `dev/bundle/docs/`, private `docs/` layout preserved): transient exported copies of the `prd.md`, `plan.json`, and one FIS per story (`s01-*.md`, …) that are canonical in private `docs/specs/`; ADRs are not bundled, and `dev/state/SPEC-LIFECYCLE.md` says when bundle files appear and disappear. Read the governing FIS before implementing; update the FIS and its story's `plan.json` row as execution proceeds. `plan.json` has one writer per copy at a time, so a `plan` breakdown's story subagents never write it. An oversized FIS is a story too big: decompose it (`OVERSIZE:`), never trim it.
- **Decisions** – `dev/state/DECISIONS.md`: ADR index, Still Current notes, supersession lineage. Read before proposing or changing a design or architecture choice; settled decisions are not relitigated without new evidence.
- **ADRs** – `dev/adrs/` (public-safe research appendices in `dev/adrs/research/`). Read the ADR a decision cites before revisiting it; add one per new decision.
- **Architecture** – `dev/architecture/system-architecture.md`, one deep-dive per subsystem beside it (e.g. `control-protocol.md`, `security-architecture.md`, `configuration-architecture.md`), and `architecture-governance.md`. The hand-written SVG figures in `dev/architecture/diagrams/` and `docs/guide/recipes/diagrams/` are the source of truth; conventions and the render check are in the diagrams `README.md`. Read before changing or reasoning about a component, a boundary, or data flow; update the doc and its figure in the same change.
- **Context Map** – `dev/architecture/context-map.md`: bounded contexts, subdomain classification, integration patterns; the canonical source for context names in models and glossary grouping. Read before placing a feature, boundary, or integration; update when a context or its relationships change.
- **Ubiquitous Language** – `dev/state/UBIQUITOUS_LANGUAGE.md`: canonical terms and the synonyms to avoid. Read before naming, renaming, or describing domain concepts; add a row when a term settles.
- **Prompt Surfaces** – `dev/state/PROMPT-SURFACES.md`: every host-authored model-facing prompt, schema over model output, and parser of a model reply, with its output contract and validating component. Read before adding or re-contracting one; keep it current in the same change.
- **Guidelines** – `dev/guidelines/`. Read a guideline when its condition under Project Guidelines and Standards matches the task.
- **Design System** – `dev/design-system/`: `DESIGN.md` is canonical (tokens and rationale; YAML frontmatter per the [DESIGN.md spec](https://github.com/google-labs-code/design.md)), rendered by `tokens.css`, `components.css`, `icons.css`, and `showcase.html`. Read before writing UI markup, styles, or templates; update when a token or component is added.
- **Visual Validation** – `dev/guidelines/VISUAL-VALIDATION-WORKFLOW.md`: how the UI is served, authenticated, and captured, viewports, the UI smoke test (`dev/testing/UI-SMOKE-TEST.md`), and the testing profiles. Read before capturing a screen; a UI change is validated on screen, never from code review alone.
- **Learnings** – `dev/state/LEARNINGS.md`. Read at task start; add a bullet when bitten by a non-obvious failure that passes its admission test.
- **Tech Debt** – `dev/state/TECH-DEBT-BACKLOG.md`: only debt that needs a requirements input or an architecture decision. Read when working in an area that has a listed item; add an entry when deferring such a fix.
- **Key Dev Commands** – `dev/guidelines/KEY_DEVELOPMENT_COMMANDS.md`: run, build, example configs, the CI-equivalent gate, the `fast`, `full`, and run-one-test tiers, the Windows and Linux VM scripts. Read before running verification; update when a command changes.
- **Testing Strategy** – `dev/guidelines/TESTING-STRATEGY.md`: philosophy, four-layer pyramid, async patterns, coverage, shared fakes, anti-patterns. Read before authoring tests; update when a convention changes.
- **User Guide** – `docs/guide/` and `docs/sdk/`. Read the relevant guide before changing user-facing behavior, config keys, CLI, channels, web UI, or the SDK surface – e.g. `configuration.md` documents `providers.*`, `workflows-reference.md` documents workflow YAML fields; keep it current in the same change.
- **Changelog** – `CHANGELOG.md`: shipped history per release. Add an entry on every user-facing change.
- **Built-in Workflows** – `dev/tools/dartclaw-workflows/README.md`: the shipped `implement-story`, `implement-prd`, and `code-review` workflows and `run.sh`, which runs them against this checkout. Read before running one.
- **Agent Temp** – `.agent_temp/`: scratch workspace for reviews, research, and QA; never ship from it.


---


## Rules and Guardrails

### Project Guidelines and Standards
- **Read** `dev/guidelines/DART-EFFECTIVE-GUIDELINES.md` § Dart 3.13 and § Dart 3.14 before writing Dart: the workspace's language version is newer than most Dart a model has seen. Read the whole file when simplifying or reviewing Dart.
- **Read** `dev/guidelines/DART-PACKAGE-GUIDELINES.md` when touching a pubspec or workspace package.
- **Read** `dev/guidelines/HTMX-GUIDELINES.md` before writing web UI fragments, and `dev/guidelines/TRELLIS-GUIDELINES.md` before writing templates.
- **Read** `dev/guidelines/RELEASE_PREPARATION.md` when preparing or shipping a release; shipping `feat/<version>` is releasing it.
- **Read** `dev/guidelines/PARALLELS_LINUX_AGENT_VM.md` before provisioning or customizing the Linux agent VM.

### Conventions
- Comments state rationale only – a constraint, invariant, or workaround the code cannot show – and public API dartdoc states the contract. Full rules: `DART-EFFECTIVE-GUIDELINES.md` § Proportionality & Anti-Rot.
- Never reference story IDs or titles in code, filenames, or user-facing docs; project and development documents are the exception.
- Version-specific documents (qualification ledgers, milestone runbooks) live only in the plan bundle `dev/bundle/docs/specs/<version>/` and canonically in private `docs/specs/<version>/`.
- Tests must pass on Linux and macOS: prefer Dart APIs over platform-specific shell flags.
- Run `date '+%Y-%m-%d %H:%M %Z'` before writing a timestamp; internal time may be in the wrong timezone.

### Verification
- **Formatting is a hard CI gate**, and CI stops there before analysis, so format drift hides later failures. Before committing, pushing, or declaring a CI fix done, run `dart format --line-length=120 --output=none --set-exit-if-changed .`; if it reports files, format them, include the diff, and rerun the check.
- Fix every analyzer diagnostic, and run `dart analyze` before declaring work done. In a fresh checkout or worktree run `dart run dev/tools/embed_assets.dart` and `dart pub get --directory dev/tools/mascot_favicon --enforce-lockfile` first, or analysis fails on generated asset libraries and `package:image`.
- Run the CI-equivalent gate from `KEY_DEVELOPMENT_COMMANDS.md` before pushing shared branches, before declaring a CI fix done, and after changes touching package boundaries, tests, build tooling, workflow definitions, or cross-package behavior. Release preparation satisfies it through the evidence reuse in `RELEASE_PREPARATION.md`.

### Spec-Driven Development
- **Release gates are never story scope.** A story proves itself with its own tests plus the `fast`/`full` tiers in `KEY_DEVELOPMENT_COMMANDS.md`; release preparation owns candidate-wide gates, so a plan task that re-runs one is duplicated scope.
- **Keep stories package-scoped.** Aim for each story to stay within one `packages/<name>/` or `apps/<name>/`, crossing packages only for cross-cutting seams, so the implementing agent's context is one package's `AGENTS.md`, source, and tests.
