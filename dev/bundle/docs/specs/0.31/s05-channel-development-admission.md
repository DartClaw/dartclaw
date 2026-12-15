# Channel development admission

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S05

## Feature Overview and Goal

**Intent**: An operator can connect a knowledge-only channel without exposing development files or processes, and can explicitly trust a channel that needs to run development work.

**Expected Outcomes**

- [OC01] Only a current grant on the admitting row authorizes channel access to the development environment.
- [OC02] A channel-origin launch or continuation keeps its recorded authority through dispatch, delegation and restart.
- [OC03] An allowed path retains its existing execution placement and permissions.

## Required Context

- `docs/specs/0.31/prd.md#workflow-access-decision` – accepted decision and release split.
- `docs/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – admitting row and delegated reader.
- `docs/specs/0.31/prd.md#a1-route-and-reply-in-the-same-conversation` – binding supplies context.
- `dev/adrs/071-channel-development-access.md#decision` – opt-in, refusal and continuations.
- `dev/adrs/064-container-isolation-opt-in.md#decision` – existing placement and no downgrade.

## Acceptance Scenarios

- **S01 [OC01] [runtime] A grant belongs to one DM or group row**
  - **Given** a legacy plain ID, a row with an omitted grant and a group configured per member with an explicit grant. The sender also has a granted DM row.
  - **When** the configuration loads and those conversations are admitted, including a group sender with a different display name and two threads on the granted row.
  - **Then** the loaded DM or group row alone determines the grant. Omitted, false and plain rows lack the grant. A DM grant never supplies group authority. Configuration rejects a true grant combined with any domain list, including an empty one. Adding or removing another ID through the settings surfaces preserves the grant on the original row.
- **S02 [OC01,OC03] [runtime] A knowledge-only channel uses an isolated chat environment or receives a refusal**
  - **Given** an open channel and a channel without a grant. Their candidate routes include a primary host, a named host agent with a separate directory, a workspace-mounted container and a named agent bound to the existing restricted profile.
  - **When** ordinary chat enters each route through channel dispatch.
  - **Then** only the compatible restricted route can dispatch without a grant. Its effective environment keeps owner memory, wiki, other agents’ files and development processes out of reach, and MCP uses the channel reader. Refusal names the configuration fix or isolated-agent option and creates no lease, session write or fallback dispatch.
- **S03 [OC01,OC03] [runtime] Work creation requires the grant independently of other permissions**
  - **Given** an admin with a project, task binding and tool grant in a channel without development access, a channel with development access and a distinct owner entry point.
  - **When** they request work via dispatched task and workflow tools and an applicable Google Chat `/new` command, including a workflow with a Bash first step.
  - **Then** requests without the grant are refused before task or run creation, worktree preparation, a provider lease or a Bash process. Granted requests and owner web and CLI work follow their configured path, including host and container placements where supported. Channel work keeps the initiating reader and existing step grants. Tool, human approval and publication permission still require their own grants.
- **S04 [OC02] [runtime] Indirect work carries its channel authority**
  - **Given** a granted channel starts a task or workflow, including a child agent and a workflow-step task.
  - **When** the child starts more work and the channel path hands off scheduled work or a generated follow-up draft.
  - **Then** the executing child uses the original row, binding and authorized requester, including the parent run’s origin for a workflow step. A handoff whose authority cannot be retained is refused before it can create work under a cron, bare MCP or owner origin. An independent owner schedule still runs.
- **S05 [OC02,OC03] [runtime] A stale channel origin cannot launch again**
  - **Given** real channel work is queued or held for a retry, resume or changes, and its original row is removed, its grant is switched off or its binding is changed before dispatch or while the server is stopped. Also retain a 0.30 record with ambiguous authority.
  - **When** the runtime drains the queue or recovers, or a channel sender or owner explicitly retries, resumes or pushes back.
  - **Then** a revoked, incompatible or ambiguous record remains available for authorized inspection with a clear refusal. No retry transition, replacement session, feedback turn, worktree, lease or Bash process is created. Equivalent work with a matching row and binding can continue under its original authority.

## Structural Criteria

- **SC01 [runtime]** Admission reads the loaded row from host provenance. Placement stays with `ExecutionPolicyResolver`. Refusal cannot substitute a host policy or an owner session.
- **SC02** Configuration and security guidance describe the opt-in, migration and the limits of shared development trust.

## Scope & Boundaries

### Work Areas

- DM and group config parsing, generated schema and settings row preservation.
- Channel admission, task and workflow lifecycle, stored origin, delegated launch and effective execution environment.
- Public configuration guide, channel guidance and security architecture.

### What We're NOT Doing

- Standing container or a new isolation profile. The 0.32 milestone owns standing placement.
- Read and mutation authorization over existing work and delayed reply targeting, owned by S06. S05 supplies origin and development admission before a continuation.
- Prompt and memory audience rules and history compatibility, owned by S07 and S09.

## Architecture Decision

**Approach**: Extend loaded allowlist rows and use one deterministic admission decision across existing launches and continuations. Reuse trusted `TurnProvenance` and stored `RunOrigin`, with placement resolved by the current execution owner. See ADR-071.

## Constraints & Gotchas

- Host working directories, container lifetime and a tool allowlist cannot establish filesystem isolation. Inspect the effective mount and worker plan. Prove restricted chat still works through the production route.
- `delegatedTurnProvenance` currently returns null for a missing parent run. Treat missing channel history or a channel surface with absent row data as unproven for continuation. A null result cannot authorize owner placement.
- Google `/new` bypasses MCP creation. `createFollowUpDraft` currently drops channel fields, `ScheduledTaskRunner` constructs a cron origin and push-back can recreate a session. Cover each before its first side effect. Keep the S01 primary-development fixture explicit about its grant.
- Keep the 0.31 Bash placement in force. A grant cannot turn a Bash step refused by the current placement policy into a host launch.

## Implementation Plan

### Implementation Tasks

- **TI01** DM and group rows expose the same loaded development decision.
  - Extend `group_entry.dart#GroupEntry.parseList` and `group_config_resolver.dart#GroupConfigResolver.rowFor` through the generated config schema and existing settings row round trip.
  - **Verify**: `packages/dartclaw_core/test/scoping/group_entry_test.dart#requires an explicit development grant on the admitting row` – cover legacy and structured rows, true and false, domain-list refusal and row ownership through the loaded resolver.
  - **Verify**: `packages/dartclaw_runtime/test/api/config_api_allowlist_test.dart#preserves development grants when settings edit other rows` – inspect persisted DM and group row values after add and remove routes, alongside the typed load.
  - **SATISFIES**: S01
- **TI02** Direct chat admission enforces the effective boundary before creating a session or lease.
  - Exercise `channel_wiring.dart#dispatchChannelTurn`, `channel_agent_binding.dart#ChannelAgentBinder` and the effective worker mount plan.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_development_admission_test.dart#admits only compatible chat environments without development access` – record selected policy, container mounts, process scope, tool authority and persisted state for S02. Assert file and process boundaries independently of tool grants.
  - **SATISFIES**: S02, SC01
- **TI03** Every work launch and delegated handoff enforces the stored channel authority.
  - Trace task and workflow tools, slash-command creation, workflow Bash, scheduled launch and follow-up drafts. Reuse `mcp_caller_origin.dart#mcpCallerOrigin` and `delegated_turn_provenance.dart#delegatedTurnProvenance`.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_development_admission_test.dart#carries the initiating grant through direct and indirect work` – dispatch S03 and S04 through normal adapters and assert origin and independent grants, resource counts and allowed placements.
  - **SATISFIES**: S03, S04, SC01
- **TI04** Every stored continuation checks authority before effects.
  - Cover `TaskActionService.start`, executor queue admission, `WorkflowService` retry, resume and recovery, request changes and push-back before review mutation or session resolution.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_development_admission_test.dart#rechecks persisted origin on dispatch and continuation after restart` – reopen the actual records, compare state, new resources and outgoing turns for S05, and assert a granted control case proceeds.
  - **SATISFIES**: S05, SC01
- **TI05** Operator guidance states which rows can develop and what they may reach.
  - **Verify**: `inspect: dev/architecture/security-architecture.md:266` – check the placement section, its affected figure and `docs/guide/configuration.md#channel-allowlist-readers` for omission on upgrade, host OS reach, mounted files, shared process trust, separate tool and human grants and how to bind an isolated chat agent.
  - **SATISFIES**: SC02
