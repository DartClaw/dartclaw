# ADR-067: Built-in Workflows Gate on Project Check Scripts

**Status:** Accepted – 2026-12-10 (owner decision; scheduled into 0.29.1 on 2026-12-11)
**Deciders:** DartClaw team (owner decision, 2026-12-10)

**Related:** [ADR-041](041-framework-agnostic-workflow-engine-generic-output-validation.md) (framework semantics live only in built-in YAML and skill payloads), [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) (no prose scraping; one authority per concern), [ADR-063](063-workflow-git-candidate-approval.md) (execution-surface holds; not extended here), [ADR-068](068-no-host-bash-in-agent-workspaces-under-container-isolation.md) (host Bash refusal for agent workspaces under isolation). Settled line it builds on, in `../DECISIONS.md` § Still Current: "No AndThen-specific filenames in production code".

---

## Context

No built-in workflow (`implement-prd`, `implement-story`, `code-review`) runs a deterministic check. Verification is whatever `andthen:exec-plan` and `andthen:review` report about their own runs.

A project that wants a deterministic gate copies a built-in under a new name, because a built-in wins a name collision (`workflow_registry.dart`). DartClaw keeps four such copies in `.dartclaw/workflows/custom/*-inline.yaml`, which run `scripts/verify-gate.sh`. Those copies drift: at 0.29.1 `implement-prd-inline.yaml` still lacked that release's foreach failure semantics and review scope. `dev/tools/dartclaw-workflows/README.md` defers retiring them "pending generalization of that verify-gate into a portable, configurable step".

The only project-specific part of such a copy is two commands: a fast check per story and a full check at the end. Two routes to them are closed:

- **The engine cannot read the commands from AndThen's Key Dev Commands document.** That would mean an AndThen filename in production code and parsing prose (ADR-041, ADR-054, the Still Current line above).
- **The commands cannot be workflow variables.** Bash substitutions are shell-escaped into one argument, and letting a run-time input choose host code would trade a security boundary (PRODUCT § Deciding rule 2).

0.29.1 closed the engine gaps a gate needs:

- A bash step runs in the step's workspace.
- A failed bash step keeps its exit code and stdout, and later steps can name both in `inputs:`.
- `onError: continue` runs the next child of a `foreach` item.
- `validate` runs the script-shape check.

### Decision drivers

- One DartClaw-tested definition serves every project, so no project keeps a copy that drifts.
- Check commands stay project code, like `mise.toml`.
- No config key and no new engine concept (PRODUCT § Deciding rule 4).
- The maintainer's own daily use (host mode, `mise check` / `mise check-full`) works first.

## Decision

**The AndThen built-in workflows run optional deterministic gates over check scripts the project commits at a fixed path, with a bounded fix loop.**

### D1 – Gates in the built-ins, not in per-project copies

`implement-prd`, `implement-story` and `code-review` carry the gates as `type: bash` steps in their YAML, the sanctioned home for this behaviour (ADR-041).

### D2 – The check-script contract

- **Two executables:** `.dartclaw/checks/fast` and `.dartclaw/checks/full`. The names follow AndThen's two tiers (`plugin/references/verification-evidence.md`).
- **Where they run:** from the step's workspace root, which is the project checkout or the story's worktree.
- **Verdict:** exit 0 passes. A non-zero exit fails, and the gate hands stdout and stderr to the fix step.
- **Missing or not executable:** a missing script records a skip unless the implementation probe selected the full check. If that script is missing at the end gate, the gate fails and enters the repair loop. A script that exists without execute permission also fails. Both errors name the path.
- **Output:** scripts print failures only, because a bash step keeps only the first 64 KB of each stream (`bash_output_collector.dart`).
- **Environment:** scripts set any variables they need beyond `security.bash_step.env_allowlist`, because bash steps receive only that allowlist while agent steps do not.
- **Timeouts:** fixed in the built-ins, 30 minutes for `fast` and 120 minutes for `full`.
- **Committing them:** the `.dartclaw/.gitignore` that `dartclaw init --workflow` writes gains `!checks/` and `!checks/**`. `!checks/` alone leaves the files ignored, and an uncommitted script is absent from every worktree.

### D3 – Placement

- **`implement-prd`:** `fast` runs in each story's worktree after the story's remediation loop. `full` runs on the merged branch after plan-level remediation, before `ship`.
- **`implement-story` and `code-review`:** `full` runs after remediation, and before `ship` where there is one.

### D4 – Failure handling

- **Fix loop:** a failed gate enters a loop that runs `andthen:triage --auto` on the framed failing output, then re-runs the script. The loop runs at most 3 times, like the review loops.
- **Out of tries:** a per-story gate escalates and holds the run for a person, as story remediation does. The end gate fails the run, so nothing ships and no pull request opens.
- **Unfixable failures:** a timeout, or a script that does not start (`exitCode -1`), goes straight to that hold or failure without triage.
- **Contract pin:** triage steps are pinned to `onFailure: fail` without retries, like `andthen:implement-fix`.

### D5 – `--no-full-tier` only when a full script exists

`implement-prd` and `implement-story` pass `--no-full-tier` to `andthen:exec-plan` only when `.dartclaw/checks/full` is executable. The Bash probe prints the flag or nothing. The exec-plan prompt and the end gate use the same result, so a workflow that takes over verification requires a successful full check before shipping. A probe execution error fails the run. A project without a full script keeps exec-plan's own full tier.

### D6 – No execution-surface hold for the scripts

`.dartclaw/checks/` does not join the execution-surface list (`execution_surface.dart`, ADR-063). An agent that edits a check script weakens verification but crosses no security boundary: in host mode the agent already has a shell, and container task execution refuses these AndThen workflows during skill preflight. Holds stay reserved for serious risks.

## Consequences

- **Projects without check scripts:** behaviour is unchanged.
- **DartClaw's inline copies:** DartClaw adopts the contract (`exec mise check`, `exec mise check-full`) and deletes each `*-inline.yaml` whose only remaining difference is the gate. Each copy's other differences are checked at planning:
  - `review-and-remediate-inline` runs the full review lens set, where `code-review` runs one methodology.
  - `multi-agent-review-inline` is a different workflow and stays.
- **Cost:** the fast tier runs twice per story, once inside exec-plan and once as the gate.
- **Timeouts:** they are fixed, so a project whose full tier exceeds 120 minutes splits it or keeps a custom workflow.
- **Weakened checks:** an agent can still weaken a check through the tests a script calls. Code review covers that, not a hold.
- **Container isolation (0.29.1 clarification):** these AndThen built-ins require host task execution. The original decision assumed they could reach a check-gate skip under isolation. The bundled container skill inventory rejects their AndThen references at preflight, before any step dispatch. [ADR-069](069-standing-workflow-container-with-bash-and-git-inside.md) schedules in-container gates and treats exit codes 126 and 127 as unfixable like −1.
- **Second opinion:** the oracle reviewer's four contract objections were all accepted and are folded into D2 and D4: the gitignore pattern, the output kept from the start, the narrow environment, and the timeout ceiling with no triage on `-1`.

**Reversal**: one-way door for D2 – other projects commit scripts at this path, so moving or reshaping it needs a migration note and a release of overlap. Two-way for D1 and D3–D6, which are built-in YAML edits.

## Alternatives Considered

1. **Skill-authored tailored copies per project** – rejected: every project pays the drift again each release. General tailoring belongs to the roadmap's `workflow-builder` meta-workflow, and a skill there could write these two scripts from Key Dev Commands.
2. **`dartclaw workflow scaffold` CLI with check flags** – rejected: more Dart code than YAML gates, for check gates only.
3. **The engine reads Key Dev Commands** – ruled out by ADR-041, ADR-054 and the Still Current filename rule.
4. **Commands as workflow variables** – ruled out: they are escaped to one argument, and a run-time input choosing host code breaks PRODUCT § Deciding rule 2.
5. **A DSL `verify:` block or a `checks:` config key** – rejected: a new engine concept and new config keys, which the settings UI must also cover (Non-Goal: no curated settings UI), for the same result.
6. **One script with a tier argument (`.dartclaw/check <tier>`)** – rejected: every project writes a case statement, and the workflow cannot tell which tiers exist.
7. **A top-level `dartclaw-checks/` folder** – rejected: it avoids the gitignore lines but adds a visible top-level folder to every adopting repo.
8. **`andthen:implement-fix` as the fixer** – rejected: it is built for review reports and small changes, not for diagnosing a failing build.
9. **An execution-surface hold on `.dartclaw/checks/`** – rejected (D6).
10. **Floor option – extend what exists: a docs recipe for hand-copied gates** – rejected as the vehicle, because copies drift as DartClaw's four did. Kept as the user guide's description of the D2 contract.

## Implementation Notes

- **Sequencing:** after ADR-068's 0.29.1 refusal. The runtime supplies the bundled container skill inventory through `WorkflowSkillPreflightConfig`. Preflight and the host Bash refusal continue to use that same execution placement.
- **`dartclaw_workflow`:** add the gates and fix loops to all three built-ins, with probes for the two implementation workflows. Contract tests pin the timeouts, the triage `onFailure: fail` and the `-1` path. `docs/guide/workflows.md` documents the D2 contract.
- **`apps/dartclaw_cli`:** add the two gitignore lines `init --workflow` writes. This is the cross-package seam.
- **DartClaw's own adoption:** commit `.dartclaw/checks/{fast,full}` and the `.dartclaw/.gitignore` lines, keep the four inline copies for their non-gate differences, remove `verify-gate.sh`, and update `dev/tools/dartclaw-workflows/README.md`.
  - **2026-12-25 (0.32):** `code-review` is a starting point in `plugin/workflows/` and carries the same gates. The two review definitions left in `.dartclaw/workflows/custom/` are plain project definitions, no longer contract-tested against it.
- **CHANGELOG:** one entry.

## Project Compliance

- **ADR-041:** AndThen semantics (`--no-full-tier`, `andthen:triage`) live only in built-in YAML. The engine gains no AndThen literal.
- **ADR-054:** the gate's verdict is a process exit code, a deterministic host check. No model value is repaired or re-derived.
- **PRODUCT § Deciding rule 4:** deletes code (the inline copies), and adds no config key or engine concept.
- **Completeness bar:** the need is inferred from two hand-built gate setups in real use, DartClaw's inline copies and the andthen-studio draft. No incident is recorded where self-reported checks let broken code through.

## References

- `packages/dartclaw_workflow/lib/src/workflow/definitions/{implement-prd,implement-story,code-review}.yaml`
- `.dartclaw/workflows/custom/` and `scripts/verify-gate.sh` (the copies this replaces)
- `docs/guide/workflows-reference.md` § `bash` Steps (the check-and-fix loop pattern)
- AndThen `plugin/references/verification-evidence.md` (fast/full tiers), `plugin/skills/exec-plan/SKILL.md` (`--no-full-tier`)
- CHANGELOG 0.29.1 (the bash-step engine changes)
