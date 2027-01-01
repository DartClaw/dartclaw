# ADR-069: One Standing Workflow Container, With Bash Steps and Git Inside

**Status:** Accepted – 2026-12-11 (owner decision; scheduled as its own release after Team Brain, ahead of Runtime Ownership)
**Deciders:** DartClaw team (owner decision, 2026-12-11)

**Amends:** [ADR-012](012-per-type-container-isolation.md) (the 2026-08-13 per-step workflow owner lifetime, and "containers never cross principals" for this one container). **Supersedes:** [ADR-068](068-no-host-bash-in-agent-workspaces-under-container-isolation.md) (its host refusal stays in the code until this lands). **Related:** [ADR-064](064-container-isolation-opt-in.md) (isolation is opt-in, in `serve` and standalone alike), [ADR-067](067-built-in-workflows-gate-on-project-check-scripts.md) (project check gates), [ADR-063](063-workflow-git-candidate-approval.md) (holds read host-owned objects), [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md).

---

## Context

Under container isolation each workflow step owns a container, created with one provider's credential grant (`HostGateway.register`, `container/gateway/host_gateway.dart:133-160`) and destroyed with that step's harness (`runtime/harness_wiring.dart:1235,1245`). Workflow `type: bash` steps run on the host, so ADR-068 refuses one in an agent's workspace. The AndThen-dependent built-ins in ADR-067 require host task execution in 0.29.1 because the stock container inventory fails their skill preflight. The owner's direction of 2026-12-10 was one container per run, or one shared container for workflow and project work, with per-step containers removed.

Four blockers stood in the way (ADR-068 § Context): the per-step lifetime, a container needing a provider credential grant, no toolchain in the default image, and git running only on the host.

Two findings from this decision's research shaped the result:

- **Host git on a tree a live container can write is unsafe.** In a scratch repo on git 2.54, a nested repository's clean filter ran on host `add -A`, `commit -am` and `stash`, and `--ignore-submodules` does not exist for `add`. Because the whole `<workspaceDir>` is mounted read-write, a live container can swap a worktree for a symlink after the host's check (`task/host_worktree_git.dart:113-117`). `add -A` then staged the symlink target's files, and the retry cleanup's `reset --hard` and `clean -fd` (`runtime/workflow_git_support.dart:306,317`) wrote and deleted files at that target. A per-step container narrowed this window. Any longer-lived container keeps it open.
- **The industry pattern holds credentials outside the sandbox.** Azure Container Apps Sandboxes inject secrets at an egress proxy, from secrets scoped to a sandbox group. Claude Code on the web runs git inside the sandbox and swaps a scoped credential at a git proxy. DartClaw's gateway is already this pattern without TLS interception: plain-HTTP base URLs to host adapters that attach the credential. Its complexity came from per-execution registration, not from the proxy.

## Decision

**Under container isolation, workflows run in one standing workspace container per DartClaw instance. Bash steps and all work-tree git run inside it. The host keeps the credentials and does every push and pull request itself.**

### D1 – One standing container, optional per run

- **Channel admission (2026-12-15).** [ADR-071](071-channel-development-access.md) limits the shared development environment to explicitly trusted channels. The same check applies to primary chat and to the optional per-run lifetime with D6's owner mounts.
- One workspace-profile container per instance, created on first need and kept for the life of the process. Every workflow run uses it, and so does the primary agent's container-mode development work.
- Optionally, one config key gives each run its own container instead. It is the same code with a different key: the run id instead of the instance, released when the run ends. If planning finds per-run needs more than that key and that release, it is cut.
- Per-step workflow containers are deleted.
- Standalone (`dartclaw workflow --standalone`, `dartclaw-workflow`) stays opt-in per ADR-064. With `container.enabled: true` it uses the same container for the life of its process. It also calls `selectContainerRuntime`, so podman works there too.

### D2 – One gateway registration, every working provider

- The container has one gateway registration, which grants every container-capable provider (Claude and Codex) whose credential works. Each provider gets its own bridge port and base URL, and the grant lasts for the container's lifetime.
- Each agent step gets its own MCP bearer, the existing `HarnessMcpBearers` mechanism extended to the container bridge. The host enforces that step's `allowedTools`, and the step's turn and provenance (always delegated) come from the bearer.
- A terminal credential failure closes only that provider's pipe, not the container.
- Each harness gets its own generated provider home under the container's state directory. Concurrent Codex steps would otherwise overwrite one `config.toml`.
- There is no lease gate on provider pipes.

### D3 – Bash steps run in the container

Every `type: bash` step runs in the container through `docker exec`, with the step's env allowlist, a timeout that kills the process inside the container, and the existing output caps. This supersedes ADR-068's host Bash refusal.

### D4 – Git runs in the container, the host imports by fetch

- Each run gets its own clone in a container-writable directory, cloned from the read-only project mount. The run's worktrees, commits, merges, conflict handling and retry cleanup all run there. Container mode drives the existing git code through a `docker exec` runner (`runHostWorktreeGit(runner:)`), not a second implementation.
- The host never runs git on a tree the container can write. It imports a run's refs with `git -c protocol.ext.allow=always fetch 'ext::docker exec -i <container> %S <clone>' <ref>:<host-ref>`. Upload-pack, the server side of the fetch, runs inside the container as the unprivileged user, which is the arrangement the git manual's SECURITY section names as safest.
- Holds (ADR-063), push and pull-request creation run on the host-owned objects, with the host's credential. A workflow can open a pull request in both modes.
- Container agents are no longer told not to run git.
- The explicit `--inline` override means direct edits to the checked-out branch. Standalone and connected host runs keep it. An isolated run refuses that override before creating the run, with guidance to omit the flag. Workflow definitions may still select inline work inside the run clone. This preserves manual checkout semantics without a copy-back step.

### D5 – Toolchains come from the operator's image

The operator extends `container.image` using the recipes in `docs/guide/security.md`. A missing tool fails its gate. ADR-067's gates treat exit codes 126 and 127 like −1: unfixable, with no triage attempt.

### D6 – Workspace and task mounts (TD-151)

The standing container and the task containers use one layout decision. Today the owner profile binds the workspace read-write, and the task manager creates linked worktrees under its `.dartclaw/worktrees`. A check in `runHostWorktreeGit` precedes each requested worktree command. It cannot establish exclusive access while a container still has a writable path to that tree.

| Host resource | Container access |
|---|---|
| Project checkout | Read-only input to the standing container. Each workflow run owns a writable clone and story worktrees in container work storage. They survive as needed for holds, retry and publish recovery. |
| Host-managed task worktrees root | Host-owned, outside writable workspace binds. Expose read-only wherever the root is visible. This also applies to standalone's local fallback root. No writable alias through the owner workspace, a project mount or another bind. |
| One non-workflow task's linked worktree | Bind that task's directory as its own writable mountpoint for that task alone. Bind its host-owned `.git` pointer file read-only. Other tasks' trees are absent or read-only. The standing container has no writable mount of any host-managed task tree. |
| Owner workspace | Ordinary workspace files, including memory and wiki, remain writable. Keep the canonical workspace backup gitdir in a host-only location under the data directory. Mask workspace `.git` from containers, including aliases to its backing directory. Host Git discovery may use a protected pointer to that location. Host skill materialization and cleanup may update `info/exclude` only at a host-owned destination established independently of the workspace. Skip that edit if no trusted destination exists, including for named-agent workspaces at startup. |

Preserve existing task records and pending edits when changing mount sources. Host Git for a non-workflow task may operate on its worktree only after its writable container access has ended. The existing checks for worktree identity and nested repositories still apply. The per-run clones of concurrent workflows share the standing container's trust boundary under D1. They are distinct from these host-managed task worktrees.

**Shipped in 0.33 (2026-12-26):** the `info/exclude` rule. The skill linker edits only the exclude file in the Git common dir the host resolves from the project checkout, and none for an agent workspace. It writes through no symlinked `info`, `exclude` or skill parent directory. The mount layout and the workspace backup remain open.

#### Scheduled workspace Git backup

The existing host `git-sync` job owns the schedule, local backup history, destination and optional push in both modes. Keep its interval, live toggles and Git ignore behavior. Host mode can stage the workspace directly. Under isolation the live workspace is agent-writable, so only the operation that builds the backup commit moves into the container:

1. On the first enabled tick, use the same lazy instance workspace container as primary development, including when workflows use per-run lifetime. Backup works before the first workflow or agent turn and needs no provider call or lease. Reuse the container across ticks.
2. Keep a disposable Git index and gitdir in container-local storage. Seed their tracked state from the host-selected backup tip using Git objects and refs only. Stage the owner workspace and form the candidate commit there, preserving additions, edits, deletions and ignores. A nested repository is a Git boundary: keep its gitlink where applicable, do not traverse its contents. Report a path that cannot be represented. Ordinary concurrent edits can be picked up on the next tick.
3. Reuse D4's fetch into host-owned history. The host selects the backup branch, verifies the candidate extends the expected tip by one commit (or is the initial root), and advances the ref only if its tip still matches. A capture or import failure leaves the last good ref intact. An unchanged tree creates no commit. A push failure keeps the new local commit. Report the failed stage and retry an outstanding push on a later tick even if the workspace is clean. Only the host uses the configured origin and credentials.
4. Keep one local history across restarts and isolation changes. Migrate existing history and preserve pending workspace files. Retain independently trusted origin/upstream settings. If past ownership cannot be established or an older container could write the old gitdir, import history as objects through the isolated Git path. Tell the operator how to set the verified origin in the host-owned backup repository before resuming push. The current isolation setting cannot establish prior ownership. Keep executable Git configuration and hooks from that source out of the host backup repository. Local backups continue meanwhile. Document how to find the local history and restore a revision.

Running every Git command on the host would require a separate, race-safe way to copy a writable workspace into a trusted snapshot while preserving Git's file and ignore semantics. Moving only the gitdir would still let host Git traverse live, agent-writable content. The container already has Git and the workflow already needs D4's object transfer.

## Consequences

- **Simpler lifecycle.** There is one container instead of one per step, with no per-run creation in the default mode and no container-count cap. Dependency caches survive across steps and runs.
- **Concurrent runs and stories share processes and `/tmp`.** Files were already shared, because every per-step container mounts the whole `<workspaceDir>` read-write. For this one container, ADR-012's "never cross principals" is amended. Runs from channels admitted under [ADR-071](071-channel-development-access.md) share it with the operator's work. Per-step MCP limits, delegated provenance and knowledge gates stay host-enforced per bearer. A step that deliberately reads a sibling step's bearer from inside the container is out of scope under the Completeness bar: it has not occurred, and it crosses no instance boundary.
- **Objections the decision was kept over:**
  - *A lease gate on provider pipes.* The second-opinion reviewer showed that a leftover process or a bash step could call a granted provider with no lease, unmetered. The owner accepted this as the normal access of a long-running development container.
  - *A cap on run containers.* The reviewer counted dropping it as a lost bound. The standing container removes the question. Per-run mode is uncapped by owner decision.
  - *Step-end process reaping.* Lost: processes end with the container.
- **Git moves.** "Git does not run inside a container" (`docs/guide/security.md`) reverses for workflow runs. Task worktrees outside workflows keep host git under ADR-012's other owners.
- **Breaking under isolation:** none for shipped built-ins. A custom bash step that assumed host tools now needs them in the image.

**Reversal**: one-way door for D1 and D4. Moving back to per-step containers or to host git means re-cutting the gateway registration and the git runner, and re-opening the symlink race. Two-way for D2's lease-gate choice, D3 and D5.

## Alternatives Considered

1. **One container per run only** – rejected as the default. Every run pays container start-up, dependency caches are lost, and the count needs a cap. Kept as the optional keyed variant in D1.
2. **A per-project container shared across runs and tasks** – rejected: it crosses ADR-012's other owners (tasks, logical agents) and has no natural end.
3. **Instance-wide egress policy for every container (O1)** – rejected: tasks and the `restricted` profile would gain every provider and the registry. That breaks "exactly one credential per execution" (`docs/guide/security.md:810`) and ADR-062. D2 applies the all-provider grant only to the workflow container.
4. **Git inside the container behind a host git proxy (O2)** – rejected: about 1,400–1,900 LOC, the bridge's 8 MiB request cap, and work lost on a crash. The fetch import gives the same boundary with one git command.
5. **Host git with extra flags, or `docker pause` around each host git call** – rejected: the flags miss `add` and the symlink swap, as demonstrated. Pausing freezes parallel stories on every call, and the host still opens a tree the container wrote.
6. **Remove container support from standalone** – rejected: standalone shares `serve`'s wiring, so removing it deletes little and adds a refusal.
7. **Floor option – extend what exists: per-step containers plus a bash-only container per step** – rejected: it keeps two lifetimes, still needs a credential-free container, and leaves git on the host with the race.

## Implementation Notes

Rescheduled for 0.34 by the owner on 2026-12-21. ADR-067 shipped in 0.29.1. Planning needs to resolve how required AndThen skills become visible to the standing container's preflight so the built-ins can reach their gates.

- **`dartclaw_runtime`, container and gateway:**
  - Container owner keyed by instance, or by run in the optional mode.
  - Registration granting a set of providers, with pipes keyed by surface and provider, one port per provider, and per-provider revocation.
  - Container MCP bearers.
  - Per-harness generated homes.
  - A run-level mount plan, with step artifacts as subdirectories through `DARTCLAW_STEP_ARTIFACTS_DIR`.
- **`dartclaw_core`:** `ContainerExecutor.providerBridgeUrl` becomes per provider. The Claude base URL is set per exec.
- **`dartclaw_workflow`:** the bash runner executes through the container, with an in-container timeout and kill. Retire the ADR-068 host Bash refusal.
- **Git:**
  - A `docker exec` runner for worktree git.
  - A per-run clone.
  - The fetch import before holds and publish.
  - Path translation between host and container.
  - Narrow the prompt that tells container agents not to run git (Prompt Surfaces).
- **Standalone:** call `selectContainerRuntime`.
- **Spike first:** the fetch import is proven in a container from `dartclaw-agent:latest` (no network, read-only root, uid 1000). A planted `filter.*.clean` and `uploadpack.packObjectsHook` did not run. The first story measures commit, merge and retry-cleanup rework before sizing the remaining implementation stories.
- **Mount story:** implement D6 for owner, task and standing containers, including the skill linker's host-write destination. Verify effective mounts in a running container and recover a scheduled workspace backup locally and from a test remote in both postures, then remove TD-151 when this story lands.
- **Docs:** `docs/guide/security.md` (git and bash under isolation), `workflows-reference.md` § `bash` Steps, `dev/architecture/security-architecture.md`, and a CHANGELOG entry.

## Project Compliance

- **PRODUCT § Deciding rule 2:** no secret enters the container, and the host never runs git on a container-writable tree. Two bounds are traded with the owner's explicit approval: the unmetered provider access inside the container, and the per-run mode's container count.
- **Rule 4:** deletes per-step workflow containers and ADR-068's refusal, and reuses the gateway, adapters, bearers and git code. It adds one optional config key.
- **ADR-054:** the gateway stays the one credential authority, and the git runner stays one implementation with a swapped runner.
- **Completeness bar:** handles the demonstrated symlink race. It drops in-container bearer theft and step-end reaping, which have not occurred.

## References

- Research and trade-off: [research/069-standing-workflow-container/recommendation.md](research/069-standing-workflow-container/recommendation.md)
- `packages/dartclaw_runtime/lib/src/container/gateway/host_gateway.dart`, `runtime/security_wiring.dart`, `runtime/harness_wiring.dart`, `task/host_worktree_git.dart`, `mcp/harness_mcp_bearers.dart`; `packages/dartclaw_workflow/lib/src/workflow/bash_step_runner.dart`
- git(1) § SECURITY (upload-pack on untrusted repositories)
- [Azure Container Apps Sandboxes overview](https://learn.microsoft.com/en-us/azure/container-apps/sandboxes-overview), [Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing), [Claude Code cloud environments](https://code.claude.com/docs/en/cloud-environments)
