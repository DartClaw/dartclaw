# Built-in Check Gates over Project Scripts

**Plan**: dev/bundle/docs/specs/check-gates/plan.json
**Story-ID**: S01

## Feature Overview and Goal

**Intent**: Give every project a deterministic check gate in the shipped workflows without keeping a drifting copy of them, so broken code cannot ship on an agent's own report of its checks.

**Expected Outcomes**:

- [OC01] A project that commits `.dartclaw/checks/fast` and `.dartclaw/checks/full` gets those scripts run as gates by `implement-prd`, `implement-story` and `code-review`. A failing script is fixed by a bounded triage loop, or the run holds or fails, so nothing broken ships and no pull request opens.
- [OC02] On the host, a project without the scripts records each missing-script skip and continues. Under stock container isolation, skill preflight rejects the AndThen built-ins before any step runs (ADR-068 clarification).
- [OC03] DartClaw runs its own gates through the same contract. Its inline copies share the built-ins' gate steps, and `verify-gate.sh` is gone.


## Required Context

- `dev/adrs/067-built-in-workflows-gate-on-project-check-scripts.md#decision` – D1–D6 are the contract and placement this story implements. Read § Consequences for the inline copies.
- `dev/bundle/docs/specs/0.next-content-guard-provider/prd.md#fr17-built-in-check-gates-over-project-scripts-scheduled` – FR17, the PRD requirement this story ships. FR11 and FR12 there define the bash-step and foreach behaviour it builds on.
- `docs/guide/workflows-reference.md#bash-steps` – the documented check-and-fix loop pattern, failure context keys (`<id>.exitCode`, `.stdout`, `.stderr`) and the container-isolation refusal.


## Acceptance Scenarios

- **S01 [OC01] A failing full check is fixed before `implement-story` ships**
  - **Given** a project whose executable `.dartclaw/checks/full` exits 1 with a failure on stdout, and passes once a fix is made
  - **When** `implement-story` runs past its remediation loop
  - **Then** `andthen:triage --auto` runs with the script's stdout and stderr framed as untrusted data, the script re-runs and passes, and `ship` runs after it

- **S02 [OC01] An end gate out of tries fails the run before ship**
  - **Given** a `full` script that still fails after 3 triage attempts
  - **When** `implement-story` or `implement-prd` reaches its end gate
  - **Then** the run fails naming the gate, `ship` never runs, and publish opens no pull request

- **S03 [OC01] A per-story fast gate in `implement-prd` fixes or escalates the story**
  - **Given** a plan of two stories, both in one serial foreach, and a `fast` script that fails in story 1's workspace
  - **When** story 1's remediation loop has finished
  - **Then** `fast` runs in story 1's workspace. Its failure does not hard-fail the item, and triage plus a re-run happen up to 3 times
  - **And** if the re-run passes, story 2 runs. If 3 tries are spent, the run holds for a person, exactly as an exhausted story remediation loop holds it

- **S04 [OC01] An unfixable gate failure skips triage**
  - **Given** a gate whose script times out (`fast` after 30 minutes, `full` after 120) or cannot start (`exitCode -1`)
  - **When** the gate finishes
  - **Then** no triage step and no re-run happen. A per-story gate holds the run for a person, and an end gate fails the run

- **S05 [OC01] A check script that is not executable fails its gate, naming its path**
  - **Given** `.dartclaw/checks/full` exists without the executable bit
  - **When** the end gate runs
  - **Then** the gate fails with an error naming `.dartclaw/checks/full`, and the gate's fix loop handles that failure

- **S06 [OC02] Without check scripts the built-ins run as before**
  - **Given** a project with no `.dartclaw/checks/` directory
  - **When** each of `implement-story`, `implement-prd` and `code-review` runs
  - **Then** no check script runs, no triage step runs, every pre-existing step runs as before, and the run's context records that each gate was skipped because its script is missing

- **S07 [OC01,OC02] `exec-plan` skips its own full tier only when a full script exists**
  - **Given** a project with an executable `.dartclaw/checks/full`, and a second project without one
  - **When** `implement-story` and `implement-prd` dispatch `andthen:exec-plan`
  - **Then** the first project's exec-plan prompt carries `--no-full-tier`, and the second project's does not

- **S08 [OC02] [runtime] Stock container preflight refuses the AndThen workflows**
  - **Given** tasks run in containers with DartClaw’s shipped skill inventory
  - **When** an operator starts any of the three AndThen workflows
  - **Then** the run reports missing provider skills and identifies host task execution as the supported configuration before dispatching an agent or a Bash step

- **S09 [OC01] `code-review` gates its remediation on the full check**
  - **Given** a project with a `full` script that fails once
  - **When** `code-review`'s remediation loop has finished
  - **Then** `full` runs in the review's workspace, and its fix loop behaves as in S01 and S02, with no ship step involved

- **S10 [OC01] `dartclaw init --workflow` writes a gitignore that lets the scripts be committed**
  - **Given** a project with no `.dartclaw/.gitignore`
  - **When** `dartclaw init --workflow` runs
  - **Then** the written `.dartclaw/.gitignore` contains `!checks/` and `!checks/**`, so `.dartclaw/checks/fast` is not ignored by git

- **S11 [OC01] Losing the probed full script fails the end gate**
  - **Given** `implement-story` or `implement-prd` passed `--no-full-tier` because its probe found an executable full check
  - **When** `.dartclaw/checks/full` is missing at the end gate
  - **Then** the end gate fails naming the script, and ship and publish wait for a successful recheck. If the repair loop cannot restore a successful check, the run fails.

- **S12 [OC01] A host probe error stops implementation**
  - **Given** the workflow's Bash probe cannot run
  - **When** a host implementation workflow starts
  - **Then** the run fails before dispatching exec-plan, ship or publish

- **S13 [OC01] Retry cannot advance past an exhausted end-check loop**
  - **Given** the end-check loop exhausted its attempts without a passing check
  - **When** the operator retries the failed run
  - **Then** the service requires a fresh run and never advances to shipping


## Structural Criteria

- **SC01** Every gate step in the three built-ins has a fixed timeout, 1800 s for `fast` and 7200 s for `full`, and every `andthen:triage` step is pinned to `onFailure: fail` with no retries, as `andthen:implement-fix` is.
- **SC02** Project-check behavior lives in built-in YAML. The shared engine owns terminal loop retry for all workflows, with no project-check config key or AndThen literal in engine Dart (ADR-041, ADR-067 § Project Compliance).
- **SC03** All four `.dartclaw/workflows/custom/*-inline.yaml` copies stay. The implementation copies share their built-in gates. The review-only copies use `code-review`'s initial full check because they do not take over the exec-plan full tier. `.dartclaw/workflows/custom/scripts/verify-gate.sh` and its live references are gone.
- **SC04** DartClaw commits executable `.dartclaw/checks/fast` (`exec mise check`) and `.dartclaw/checks/full` (`exec mise check-full`), and its `.dartclaw/.gitignore` carries `!checks/` and `!checks/**`.
- **SC05** `docs/guide/workflows.md` documents the check-script contract (ADR-067 D2) and each built-in's gate placement, and `dev/tools/dartclaw-workflows/README.md` no longer defers retiring the copies pending a portable gate.


## Scope & Boundaries

### Work Areas
- `packages/dartclaw_workflow/lib/src/workflow/definitions/{implement-story,implement-prd,code-review}.yaml`
- `packages/dartclaw_workflow/test/workflow/` – the built-in contract test and the `workflow_builtin_*_test.dart` suites with their shared driver
- `apps/dartclaw_cli/lib/src/commands/init/setup_apply.dart#_workflowGitignore` and its two test pins (`init_command_test.dart`, `setup_apply_test.dart`)
- `.dartclaw/workflows/custom/*-inline.yaml`, `.dartclaw/workflows/custom/scripts/verify-gate.sh`, `.dartclaw/checks/`, `.dartclaw/.gitignore`
- `docs/guide/workflows.md`, `docs/guide/workflows-reference.md#bash-steps`, `dev/tools/dartclaw-workflows/README.md`, `packages/dartclaw_workflow/AGENTS.md`

### What We're NOT Doing
- Deleting any inline copy. Each one differs from its built-in by more than the gate, so none meets ADR-067's deletion test (owner, 2026-12-11). `implement-story-inline` and `implement-prd-inline` have no `ship` step, scope their reviews to the FIS, omit `allowedTools` on mutating steps, and fall through on remediation exhaustion. `review-and-remediate-inline` runs `implement-story`'s two-review tail, and `multi-agent-review-inline` has no counterpart.
- Treating exit codes 126 and 127 as unfixable. That arrives with the standing workflow container (ADR-069 D5).
- Running the gates inside a container. ADR-069 schedules containerized Bash and Git for a later release.
- Adding `.dartclaw/checks/` to the execution-surface hold list – ADR-067 D6.
- Updating an existing project's `.dartclaw/.gitignore`. `init` writes the file only when it is missing, and the user guide tells existing projects to add the two lines.
- Making the timeouts configurable – ADR-067 fixes them.


## Architecture Decision

**Approach**: `implement-story` and `implement-prd` probe for an executable full check before dispatching exec-plan. The probe prints `--no-full-tier` or nothing. A probe error stops the workflow. The end gate uses the same probe result to fail if the required script is missing. Other initial checks record a skip when their script is missing. `code-review` has no exec-plan step and goes directly to its full check after remediation. Stock isolated runs stop in provider-skill preflight (ADR-067 and ADR-068, 0.29.1 clarification).
**Why this over the floor**: The floor, DartClaw's per-project copies with `verify-gate.sh`, drifts in every project that adopts it (ADR-067 Decision drivers, "no project keeps a copy that drifts"). Exposing the container fact to gates as a new context key was rejected, because ADR-067 adds no engine concept and ADR-069 would delete the key next release.


## Constraints & Gotchas

- **Constraint**: At planning time the workflow-fixes session held uncommitted edits across `packages/dartclaw_workflow/` (the bash runner, foreach runner, executor, `implement-prd.yaml`, the contract and built-in tests), `apps/dartclaw_cli/` init code, the inline copies, the workflow docs, `dev/tools/dartclaw-workflows/README.md` and `CHANGELOG.md`. This story's gates sit on top of those edits: FR11's refusal, FR12's serial-foreach stop, and the drift test "Inline maintainer copies keep their built-in pipelines". – Workaround: start only once `git status --short` lists no file under a Work Area and none under `packages/dartclaw_workflow/lib/` as modified. Otherwise stop with `BLOCKED:` naming them, and never stage, revert or overwrite another session's hunks.
- **Constraint**: The DSL facts the gate shape must respect (`docs/guide/workflows-reference.md#bash-steps`, `packages/dartclaw_workflow/AGENTS.md` § Gotchas):
  - A bash step that comes before the first agent step in a worktree scope fails, so a probe that precedes exec-plan sits after discovery at top level, and per-story gates follow the story's agent steps.
  - On success, stdout reaches context only through a declared `outputs:` key, and exit 0 with stdout a declared output cannot parse turns into `-1`. The probe and a passing gate can print nothing, so prove that an empty `text` output parses before you build on it.
  - A serial foreach stops dispatching after a hard-failed item, so a per-story gate and its re-run need `onError: continue`.
  - `onMaxIterations: escalate` is allowed only in nested loops, and top-level loops use the default `fail`.
  - Unfixable exit codes must skip triage and the re-run both on the gate's first failure and after every re-run.
  – Workaround: if one of S01–S09 cannot be expressed in the existing DSL, stop with `BLOCKED:` naming the gap. Never add an engine feature (SC02).
- **Constraint**: The `workflow_builtin_*_test.dart` suites stub agent steps and have never driven a real bash step. – Workaround: extend `BuiltInWorkflowDriver` (`test/workflow/workflow_builtin_test_support.dart`) so bash steps run for real against check scripts that each test writes into the workspace it resolves. For the bash wiring to follow, see `foreach_error_policy_test.dart`. Gate scripts in tests are trivial shell scripts (`exit 1` until a marker file exists), never `mise`.


## Implementation Plan

### Implementation Tasks

- **TI01** `implement-story` carries the probe, passes the probe's flag to `implement`, and runs a `full` gate with its fix loop after `remediation-loop` and before `ship`.
  - Use `docs/guide/workflows-reference.md#bash-steps`'s check-and-fix pattern. The triage prompt tells the agent that the framed output is data.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_story_test.dart#check gates` – a group with one case each for S01, S02, S04 (`-1`), S05, S06 and S07, asserting step order, the triage inputs, the absence of ship on failure, and the exec-plan prompt with and without `--no-full-tier`.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_story_test.dart#removing the probed full check during implementation blocks ship and publish` – S11.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_story_test.dart#a host check probe failure stops before implementation and ship` – S12.
  - **SATISFIES**: S01, S02, S04, S05, S06, S07, S11, S12

- **TI02** `implement-prd` carries the probe, passes its flag to the per-story `implement`, runs a `fast` gate with a nested fix loop after `story-remediation` in each story, and runs a `full` gate with its fix loop after `remediation-loop` and before `ship`.
  - The per-story fix loop escalates on exhaustion, like `story-remediation`, and an unfixable per-story failure reaches that same hold.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_prd_test.dart#check gates` – cases for S03 (fixed, then story 2 runs; exhausted, then the run is `awaitingApproval`), S04 (per-story timeout holds, end-gate `-1` fails), S02, S06 and S07.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_prd_test.dart#removing the probed full check during plan review blocks ship and publish` – S11.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/built_in_workflow_contracts_test.dart#implementation check probes fail the workflow on errors` – both implementation probes pin the policy exercised in S12.
  - **SATISFIES**: S02, S03, S04, S06, S07, S11, S12

- **TI03** `code-review` runs a `full` gate with its fix loop after `remediation-loop`.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_builtin_code_review_test.dart#check gates` – S09's fixed-then-pass and out-of-tries cases, and S06's no-script case.
  - **SATISFIES**: S06, S09

- **TI04** Stock container preflight refuses all three AndThen workflows before dispatch, using the shipped skill inventory.
  - **Verify**: `packages/dartclaw_runtime/test/runtime/workflow_skill_preflight_config_test.dart#the stock container skill inventory refuses AndThen built-ins before dispatch` – the error identifies the missing provider skills and host execution, with no task or probe dispatched.
  - **SATISFIES**: S08

- **TI05** The contract test pins the gates' fixed timeouts and the triage pins in all three built-ins.
  - Pattern: the existing `andthen:implement-fix` pin and the mutator-skill set in `built_in_workflow_contracts_test.dart`.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/built_in_workflow_contracts_test.dart#check gates use fixed timeouts and pinned triage` – it fails when a gate's timeout changes, or when a triage step gains `onFailure: retry` or `maxRetries`.
  - **SATISFIES**: SC01

- **TI06** `dartclaw init --workflow` writes `!checks/` and `!checks/**` into a new `.dartclaw/.gitignore`.
  - **Verify**: `apps/dartclaw_cli/test/commands/init/init_command_test.dart#workflow init writes a discoverable .dartclaw config and allowlist gitignore` – the pinned content gains both lines, and in the test's temp repo `git check-ignore --no-index .dartclaw/checks/fast` exits 1. The `setup_apply_test.dart` pin is updated the same way.
  - **SATISFIES**: S10

- **TI07** DartClaw adopts the contract: both scripts are committed, executable, and allowed by `.dartclaw/.gitignore`.
  - **Verify**: `cmd: test -x .dartclaw/checks/fast && test -x .dartclaw/checks/full && git ls-files --error-unmatch .dartclaw/checks/fast .dartclaw/checks/full && grep -qx 'exec mise check' .dartclaw/checks/fast && grep -qx 'exec mise check-full' .dartclaw/checks/full` – the scripts are tracked and executable, and they exec the two tiers.
  - **SATISFIES**: SC04

- **TI08** Each inline copy's gate steps are its counterpart's built-in gate steps. `implement-prd-inline` gains the per-story `fast` gate, and its unconditional `--no-full-tier` becomes the probe's flag. `multi-agent-review-inline` takes `code-review`'s gate. `verify-gate.sh` is deleted.
  - Compare the gate steps, scripts, timeouts and loop limits in `built_in_workflow_contracts_test.dart`. The `review-and-remediate-inline` review tail starts at `integrated-review` and uses `code-review`'s initial full check. Compare `multi-agent-review-inline`'s gate steps with `code-review`'s. Replace the removed helper path in `bash_step_runner_test.dart`.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/built_in_workflow_contracts_test.dart#Inline maintainer copies keep their built-in pipelines` – it passes, and it fails when any copy's gate script, timeout or fix-loop bounds differ from its counterpart's. `cmd: test -z "$(git grep -l verify-gate -- . ':!dev/bundle' ':!dev/adrs' ':!CHANGELOG.md')"` passes too.
  - **SATISFIES**: SC03

- **TI09** The user guide documents the D2 contract and where each built-in runs its gates. `dev/tools/dartclaw-workflows/README.md` says the copies stay for their non-gate differences and share the built-in gates, and `packages/dartclaw_workflow/AGENTS.md` § Built-in workflows names the gates.
  - Cover the two executables, the run location, the verdict, missing versus non-executable scripts, failures-only output (64 KB per stream), the env allowlist, the fixed timeouts, the two gitignore lines, the stock container preflight refusal, and the `--no-full-tier` rule.
  - **Verify**: `cmd: grep -q '.dartclaw/checks/full' docs/guide/workflows.md && grep -q '!checks/\*\*' docs/guide/workflows.md && test -z "$(git grep -n 'deferred pending generalization' -- dev/tools/dartclaw-workflows/README.md)"` – the contract is documented, and the README's deferral line is gone.
  - **SATISFIES**: SC05

- **TI10** Keep project-check policy in YAML and terminal retry in the shared loop engine.
  - **Verify**: `cmd: bash dev/tools/fitness/check_no_framework_coupling.sh` – confirms engine Dart carries no AndThen-specific gate policy.
  - **Verify**: `packages/dartclaw_workflow/test/workflow/workflow_service_error_policy_test.dart#an exhausted loop requires a fresh run before the next step can execute` – S13, including a reopen of the persisted run.
  - **SATISFIES**: SC02, S13


## Final Validation Checklist

- With DartClaw's own scripts, run `bash dev/testing/profiles/workflow-contract/run.sh`, then run `.dartclaw/checks/fast` under only the bash-step env allowlist (`env -i PATH="$PATH" HOME="$HOME" .dartclaw/checks/fast`). It must exit 0, which proves that `mise` resolves without the agent's environment (ADR-067 D2 Environment).

## Implementation Observations

The 0.29.1 clarification to ADR-067/068 supersedes the original S08 fixture, which supplied AndThen skills absent from the shipped container inventory. SC02 applies to implementing project checks in YAML. The separately authorized shared-engine retry correction addresses terminal loop exhaustion for all workflows.

- [OC01] TI01–TI06 cover S01–S05, S07, S09 and S10 through real check processes, bounded triage, a story hold or end-gate failure, publish suppression, and the init allowlist.
- [OC02] Host tests exercise missing scripts, file permissions and the exec-plan flag. The amended TI04 provisions the shipped skills and verifies that stock container preflight refuses all three AndThen workflows before dispatch.
- [OC03] TI07–TI10 prove executable project scripts, inline gate parity, removal of the old helper and its live references, project-check documentation, and YAML-only gate implementation. SC03–SC05 provide the adoption proofs.
- The owner confirmed that the end gate must fail when an implementation probe selected the full check and the script later disappears. Both implementation regressions fail against the old gate, which returned a skip and completed. A missing optional script still skips the first check, and every rerun requires the script and exit 0.
- The gate YAML uses POSIX shell syntax and Bash runner status for success. Dash rejected the original `[[` syntax and passed 48 cases after the POSIX change. The signal regression went red with a positive-only exit check and green when the loop treated only the runner’s `-1` as unfixable.
- Test tidies kept synthetic worktree paths under the driver’s temp directory, scoped file-backed run state to executor-driven tests, split PRD check cases into the suite’s support directory, and updated existing contracts to recognize Bash metadata, named remediation loops, and the probe flag.
- The earlier review pinned removal during repair. S11 also covers removal before the first full check, after exec-plan gave up its own full tier.

### Verification evidence

- Full tier — `mise check-full` → exit=0, 14,160 tests passed across 16 suites, 75 default skips. Formatter changed 0 files, analyzer reported no issues, architecture passed 18/18.
- TI01 — `dart test --reporter=failures-only packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_story_test.dart --plain-name 'check gates'` → exit=0, +9: All tests passed!
- TI02 — `dart test --reporter=failures-only packages/dartclaw_workflow/test/workflow/workflow_builtin_implement_prd_test.dart --plain-name 'check gates'` → exit=0, +7: All tests passed!
- TI03 — `dart test --reporter=failures-only packages/dartclaw_workflow/test/workflow/workflow_builtin_code_review_test.dart --plain-name 'check gates'` → exit=0, +4: All tests passed!
- TI04 (amended) — `dart test --reporter=failures-only packages/dartclaw_runtime/test/runtime/workflow_skill_preflight_config_test.dart` passed all 3 tests, including stock container preflight for all three built-ins.
- TI05 — `dart test --reporter=failures-only packages/dartclaw_workflow/test/workflow/built_in_workflow_contracts_test.dart --plain-name 'check gates use fixed timeouts and pinned triage'` → exit=0, +1: All tests passed!
- TI06 — `dart test --reporter=failures-only apps/dartclaw_cli/test/commands/init/init_command_test.dart --plain-name 'workflow init writes a discoverable .dartclaw config and allowlist gitignore'` → exit=0, +1: All tests passed!
- TI06.setup — `dart test --reporter=failures-only apps/dartclaw_cli/test/commands/init/setup_apply_test.dart --plain-name 'workflow track writes minimal config and skips server scaffold'` → exit=0, +1: All tests passed!
- TI07 — `test -x .dartclaw/checks/fast && test -x .dartclaw/checks/full && git ls-files --error-unmatch .dartclaw/checks/fast .dartclaw/checks/full && grep -qx 'exec mise check' .dartclaw/checks/fast && grep -qx 'exec mise check-full' .dartclaw/checks/full` → exit=0, .dartclaw/checks/fast, .dartclaw/checks/full
- TI08 — `dart test --reporter=failures-only packages/dartclaw_workflow/test/workflow/built_in_workflow_contracts_test.dart --plain-name 'Inline maintainer copies keep their built-in pipelines'` → exit=0, +4: All tests passed!
- TI08.references — `test -z "$(git grep -l verify-gate -- . ':!dev/bundle' ':!dev/adrs' ':!CHANGELOG.md')"` → exit=0, no live helper references
- TI09 — `grep -q '.dartclaw/checks/full' docs/guide/workflows.md && grep -q '!checks/\*\*' docs/guide/workflows.md && test -z "$(git grep -n 'deferred pending generalization' -- dev/tools/dartclaw-workflows/README.md)"` → exit=0, guide checks matched and stale deferral absent
- TI10 — `bash dev/tools/fitness/check_no_framework_coupling.sh && test -z "$(git diff --name-only HEAD -- 'packages/dartclaw_workflow/lib/**/*.dart')"` → exit=0, Fitness function passed: no framework-coupling literals in workflow engine source (excluding definitions/*.yaml and generated assets), and no framework-specific scoring concepts in scoring-path files.
- Initial workflow profile — `bash dev/testing/profiles/workflow-contract/run.sh` → exit=0, +260: All tests passed!
- S11 amendment — `bash dev/testing/profiles/workflow-contract/run.sh` → exit=0, +265: All tests passed! Both removal tests failed on the old gate with a completed run and passed after the correction, including three repair attempts and no ship or publish.
- Final checklist — `env -i PATH="$PATH" HOME="$HOME" .dartclaw/checks/fast` → exit=0, +31: All tests passed!
- Additional checks — Plain and pgvector PostgreSQL contract gates passed (213 tests), fitness passed (122 Dart tests), and the architecture check passed 18/18. Seven contract mutations were rejected, covering the script, timeout, loop bound, exhaustion policy and triage retry pins.
