# ADR-068: Under Container Isolation, Bash Steps Do Not Run in an Agent's Workspace on the Host

**Status:** Superseded by [ADR-069](069-standing-workflow-container-with-bash-and-git-inside.md) – 2026-12-11 (bash steps run in the standing workflow container; this refusal stays in the code until ADR-069 lands). Accepted 2026-12-10, implemented in 0.29.1.
**Deciders:** DartClaw team (owner decision, 2026-12-10)

**Related:** [ADR-064](064-container-isolation-opt-in.md) (container isolation is opt-in), [ADR-012](012-per-type-container-isolation.md) (container ownership and lifetime; owner direction to revisit it is in `../state/DECISIONS.md` § Pending), [ADR-067](067-built-in-workflows-gate-on-project-check-scripts.md) (built-in check gates, which skip under isolation), [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) (one authority per concern).

---

## Context

Container isolation (ADR-064) contains agent turns. Workflow `type: bash` steps always run on the host (`bash_step_runner.dart`, `executeBashStep`).

The unreleased 0.29.1 change `53d996d83` made a bash step's default working directory the step's workspace, so a check runs against the tree the story changed. Before it, the default was `<data_dir>/workspace`.

Under isolation that has a side effect. A bash step such as `dart test` now runs code the contained agent just wrote, on the host and outside the boundary the operator turned on. A test that reads `~/.ssh` is enough.

Running bash steps inside a container is not available today, for four reasons:

- **Container lifetime.** Each workflow step owns its own container (ADR-012, 2026-08-13 clarification).
- **Credentials.** Starting a container authority requires a provider credential grant, which a bash step has none of (from the oracle reviewer's reading of `gateway_models.dart` and `security_wiring.dart`; not re-verified).
- **Toolchain.** The default image has no language toolchain (`docs/guide/security.md` § Language Toolchains in the Agent Image).
- **Git.** Git runs only on the host (`security.md`, the paragraph beginning "Git does not run inside a container").

## Decision

**While workflow steps run in containers, the host refuses a bash step whose working directory is an agent's checkout or worktree, with an error naming the cause.**

- **Steps outside agent workspaces still run.** A bash step that runs outside any project workspace, in `<data_dir>/workspace`, is unaffected.
- **Built-in check gates skip instead of failing.** ADR-067's gates are skipped, and the run records the reason, so the built-ins keep working under isolation while exec-plan verifies inside its container.
- **One authority for the fact.** Whether workflow steps run in containers comes from the host's existing derivation (`_workflowStepsRunInContainer`, `packages/dartclaw_runtime/lib/src/runtime/workflow_skill_preflight_config.dart`), never a second evaluator.
- **Temporary by design.** The refusal lifts once workflows run bash steps inside a shared workflow container, per the owner's container-lifetime direction in DECISIONS § Pending.

## Consequences

- **Host mode:** unchanged. Container isolation is off by default (ADR-064).
- **Breaking under isolation:** a custom definition whose bash step runs in the agent's workspace fails under isolation with the named error. No shipped built-in has such a step.
- **Documentation:** `docs/guide/security.md` and `docs/guide/workflows-reference.md` § `bash` Steps state the rule.
- **Second opinion:** this was the oracle reviewer's recommendation, over the owner's first choice of running bash steps in containers now, which proved larger than estimated.

**Reversal**: two-way door – removing the refusal is a code change. It is meant to go when bash steps run in a container.

## Alternatives Considered

1. **Run bash steps in a container now** – rejected for now. It needs a credential-free container authority, a toolchain in the image and a dependency reinstall per step, and git cannot run there. It follows the owner's shared-container direction.
2. **Allow and document** – rejected: under isolation a host step would run agent-written code, which trades a security boundary (PRODUCT § Deciding rule 2).
3. **Keep `<data_dir>/workspace` as the default under isolation** – rejected: a script can still reach the worktree by path, so it is no boundary, and the gates need the worktree.
4. **Floor option – do nothing** – rejected: 0.29.1 would ship the exposure.

## Implementation Notes

- **In 0.29.1** (the workflow-fixes session, which owns the bash runner): the bash runner refuses when the host reports that workflow steps run in containers and the step's working directory is an agent workspace. Add a test that fails first, the two doc updates, and a CHANGELOG 0.29.1 line.
- **ADR-067's gate skip:** lands with the gates, reading the same host fact.

## Project Compliance

- **PRODUCT § Deciding rule 2:** no security boundary is traded.
- **Completeness bar:** the case risks a security boundary, so it is handled, as a clear error rather than new machinery.
- **ADR-054:** the existing host derivation is the one authority for the fact.

## References

- `packages/dartclaw_workflow/lib/src/workflow/bash_step_runner.dart`
- Commit `53d996d83` (bash step runs in the step's workspace), CHANGELOG 0.29.1
- `docs/guide/security.md` § Language Toolchains in the Agent Image, § Package Registries
