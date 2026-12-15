# ADR-071: Explicit Channel Access to the Development Environment

## Status

Accepted 2026-12-15 for 0.31 and 0.32. Amends [ADR-012](012-per-type-container-isolation.md) and
[ADR-069](069-standing-workflow-container-with-bash-and-git-inside.md) on channel admission.

## Context

A typical installation serves one person or one trusted development team. An operator may also connect a
knowledge-only channel. Permission to read the entire shared wiki says nothing about whether that channel
may run code alongside the operator.

In 0.30 an unbound channel can reach the primary agent. Tasks and workflow steps can acquire an owner
workspace before the executor restores the channel requester. Filtering MCP reads cannot limit a direct
file read. In 0.32 the standing container also shares processes across runs.

## Decision

The operator opts a DM or group into the development environment with `development: true` on its existing
allowlist row. Omitted means false, including for plain IDs and on upgrade. Reject a configuration combining
`development: true` with any `domains` list, including `[]`. An admin sender, project selection, task binding
or tool grant alone confers no development access.

| Origin | Admission |
|---|---|
| Owner web or CLI work | Keep the configured development path. |
| Channel with a current, matching development grant | Allow the configured host or container path within existing permissions. |
| Other channel, including open access without a row | Allow ordinary conversation through an existing agent only where its effective environment keeps development resources out of reach. Refuse incompatible configurations and development work before launch. |
| Missing or ambiguous origin on existing work | Preserve the record for inspection. Refuse continuation unless its authority can be established. Never infer the row from a recipient or promote unknown work to owner work. |

The grant covers everyone admitted through that row, including in separate threads. The operator trusts
those participants with the files and processes the configured environment can reach.

- **Host.** The process can reach files permitted by its OS account, potentially including owner memory,
  wiki pages and named agents' files. A separate working directory gives no read isolation.
- **Container.** Check actual mounts. The owner workspace includes memory and wiki. Keep named-agent
  workspaces separate and check for other paths to them. In 0.31 keep the existing execution owners.
  In 0.32 trusted workflows and primary development share ADR-069's standing container, including processes,
  temporary files and provider pipes. Tasks outside workflows keep their own containers. A per-run lifetime
  alone does not remove owner mounts.
- **MCP and delivery.** Keep the originating reader, each step's tool grants, sender and target checks,
  human approval rules and authorized reply route. The grant neither adds a tool nor publishes a conversation.
  Per-step bearers do not provide confidentiality between mutually trusted processes.

Require the grant for channel-origin tasks and workflows, including Google Chat `/new`. Apply the same
check before ordinary chat can enter the development environment.
Preserve the origin through delegated agents, scheduled work and push-back. Where a path would lose it,
refuse that handoff. Recheck the original row and binding before dispatch, retry, resume and restart recovery,
even when the owner requests continuation. Never fall back to host execution or an owner session on refusal.

## Consequences

Personal channel setups using the primary development agent may need an explicit grant. Tell the operator
which row to configure and offer an isolated agent for chat. Keep private data outside the reach of a
shared development environment if the team must not see it. No new container type or per-user filesystem.

**Reversal** is a one-way door. Removing the grant cannot undo file access already given. Supporting
mutually untrusted developers would require separating their mounts, processes and retained state.

## Alternatives Considered

1. **Floor option – trust existing tool grants and omitted domains.** This would silently grant development
   access to channels configured for shared knowledge. A check only on task and workflow creation would also
   leave ordinary primary chat and indirect launches uncovered.
2. **Dedicated restricted execution.** The existing restricted profile has no project workspace. Adding
   isolated development environments for each audience would solve a different deployment need.
3. **Refuse all channel development.** This would remove chat-started workflows for trusted teams.

## Implementation Notes

In 0.31 extend `GroupEntry` and `GroupConfigResolver`. Use the host's turn and stored `RunOrigin`, including
the parent run for workflow tasks. Check before creating execution resources, preparing a checkout or
running a Bash step. Keep placement in `ExecutionPolicyResolver`. Test revocation across restart and a
delegated launch that would otherwise become a cron or MCP origin. In 0.32 repeat the admission checks
alongside a named channel turn and verify mounts, process sharing and step grants independently.

## Project Compliance

[Product](../state/PRODUCT.md#deciding) rules 2 and 4 preserve the audience boundary with one operator
setting and the existing execution paths. [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md)
keeps admission deterministic and shared across entry points.

## References

- [Project visibility and task file access](017-multi-project-architecture.md#4-project-visibility-and-task-file-access-amended-2026-12-11)
  and [opt-in isolation](064-container-isolation-opt-in.md)
- [Task admission](../../packages/dartclaw_runtime/lib/src/task/task_executor_helpers.dart),
  [delegated provenance](../../packages/dartclaw_runtime/lib/src/task/delegated_turn_provenance.dart)
  and [workspace mounts](../../packages/dartclaw_runtime/lib/src/runtime/security_wiring.dart)
