# ADR-069 Research: Credentials and Git for the Workflow Container

## Executive Summary

Under container isolation, a workflow container needs credentials, tool grants and git. Three options were researched. O0 extends today's per-authority host gateway with git on the host, O1 is an instance-wide egress policy, and O2 runs git in the container behind a git proxy.

O0 scored highest. A second opinion then showed that host git is unsafe against any long-lived container. That produced O3, git in the container with the host importing by `git fetch` over `docker exec`, which was proven in a spike and chosen. The owner then replaced per-run containers with one standing container and dropped the lease gate. [ADR-069](../../069-standing-workflow-container-with-bash-and-git-inside.md) records the result.

## How to Read This Report

Scores run from 1 (poor) to 5 (best) per criterion. The weighted total is Σ(score × weight) / Σ weights. Weights were confirmed by the owner on 2026-12-11.

## Criteria and Weights

| Criterion | Weight | Why |
|---|---|---|
| Security boundary | 5 | PRODUCT § Deciding rule 2: never traded |
| Subscription logins keep working | 5 | Claude subscription Bearer and Codex OAuth refresh (ADR-053) are the maintainer's auth |
| Code removed vs added | 4 | Rule 4 |
| Size of change (planned with ADR-067) | 3 | Delivery |
| Maintainer daily use | 2 | Isolation is opt-in (ADR-064); daily use is host mode |

## Scored Matrix (after the Findings Filter)

| Option | Security | Subscription | Code | Size | Daily | Weighted |
|---|---|---|---|---|---|---|
| O0 – extend the per-authority gateway; host git with extra flags | 3.5 | 5 | 2.5 | 3 | 5 | 3.78 |
| O1 – instance-wide egress policy | 2 | 5 | 3.5 | 3.5 | 5 | 3.66 |
| O2 – git in the container behind a git proxy | 5 | 5 | 1 | 1 | 3 | 3.31 |
| Floor – per-step containers plus a bash-only container | — | — | — | — | — | unscored baseline |

O1 is excluded on rule 2 regardless of its score.

## Evidence per Option

**O0** (code read; LOC are estimates):
- `HostGateway.register` requires one provider adapter and a mandatory provider surface (`host_gateway.dart:133-160`). `ANTHROPIC_BASE_URL` is fixed at create (`container_manager.dart:380`), on fixed port 8080 (`gateway_models.dart:11`). Multi-provider support needs pipes keyed by surface and provider, plus a port per provider. `dartclaw_bridge` needs no change, because the port is a CLI argument.
- `activeTurn` holds one closure per authority, so concurrent harnesses overwrite it. Attribution needs `HarnessMcpBearers` extended to container workers, which skip it today (`harness_wiring.dart:1166`).
- A terminal Codex credential failure tears down the whole authority (`host_gateway.dart:234-247`), so revocation must become per provider.
- Codex `config.toml` is one per container (`codex_harness.dart:323-352`), so each harness needs its own home.
- Estimated about +500 production LOC.

**O1:**
- Adapters and registries are already instance-wide (`security_wiring.dart:548-590`).
- Granting every provider to every container breaks `docs/guide/security.md:810` ("exactly one credential per execution"), `security-architecture.md:386` and ADR-062 (`restricted` never gets the registry). A task could run the shipped `codex` CLI unleased.
- ACA's egress policy is per sandbox. Only its secrets are group-scoped.
- About 30–50 LOC smaller than O0.

**O2:**
- About 1,400–1,900 production LOC, with every git feature in two code paths, because host mode keeps about 3,400 LOC of host git.
- The bridge `maxRequestBytes` is 8 MiB (`bridge_protocol.dart:88`), so pushes need request streaming.
- A crash loses the run's work without a volume or bundle export.
- Claude Code's own proxy does not restrict which branches a push can update, per its current docs.

## Findings Filter (reviewer)

O0 validated at confidence 80, O1's rejection validated at 85, and O2 downgraded but its rationale kept at 70. The reviewer's corrections:
- The bearer path is an extension, not a reuse.
- The git hardening is new work.
- O2's security advantage is larger than first scored.
- The decision should name the race as a residual.

## Second Opinion (oracle), and Its Effect

- **Host git flags are insufficient.** Demonstrated: a nested repo's filter ran on `add -A`, `commit -am` and `stash`. A worktree swapped for a symlink after the check led `add -A` to stage host files and `reset --hard` plus `clean -fd` to write and delete at the target. → O3.
- **O0 keeps O1's unleased-provider flaw inside a run.** → A lease gate was proposed. The owner declined it.
- **The container-count bound was dropped.** → Resolved by the standing container.
- **D3 loses step-end reaping and same-uid bearer isolation.** → Recorded. The owner held that per-step MCP limits stay host-enforced per bearer.

## O3 Spike (2026-12-11)

The spike ran a container from `dartclaw-agent:latest` with `--network none --read-only --cap-drop ALL`, as uid 1000, with the host repo at `/project:ro` and a writable work directory:
- The container cloned and committed.
- `git -c protocol.ext.allow=always fetch 'ext::docker exec -i <c> %S /run-work/clone' story:refs/imported/story` imported the commit into a host-owned repo.
- A `filter.evil.clean` and an `uploadpack.packObjectsHook` planted in the container repo's config did not run.

git(1) § SECURITY names serving an untrusted repository's upload-pack as an unprivileged user as the safest form.

## Recommendation

O3 for git, plus D2's single all-provider registration on the standing workflow container. What it buys over the floor: one container lifetime instead of two, no credential-free special case, and no host git on container-writable trees.

## Sources

- [Azure Container Apps Sandboxes overview](https://learn.microsoft.com/en-us/azure/container-apps/sandboxes-overview)
- [ACA Sandboxes egress](https://sandboxes.azure.com/docs/sandboxes/sandbox/egress)
- [Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- [Claude Code cloud environments](https://code.claude.com/docs/en/cloud-environments)
- Git proxy prior art: [jonnyzzz write-up](https://jonnyzzz.com/blog/2026/06/22/inside-the-git-proxy-for-ai-agents/), [afq984/gitproxy](https://pkg.go.dev/github.com/afq984/gitproxy)
