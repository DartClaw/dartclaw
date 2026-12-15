# Work authority and return routes

**Plan**: dev/bundle/docs/specs/0.31/plan.json
**Story-ID**: S06

## Feature Overview and Goal

**Intent**: A team can check and revise work from its conversation without exposing another conversation’s work or losing results to the wrong destination.

**Expected Outcomes**

- [OC01] Granted tools expose only work the caller may see.
- [OC02] Review and run actions require authority over the named work and the action.
- [OC03] Work returns to its authorized origin through revision, restart and delivery failure.

## Required Context

- `docs/specs/0.31/prd.md#a1-route-and-reply-in-the-same-conversation` – delayed work, push-back and return routes.
- `docs/specs/0.31/prd.md#a5-keep-memory-within-its-audience` – work read and action matrix.
- `docs/specs/0.31/prd.md#workflow-access-decision` – current authority at continuation.
- `docs/specs/0.31/prd.md#a9-make-a-team-decision-usable-outside-the-thread` – delivery boundary.
- `dev/adrs/071-channel-development-access.md#decision` – execution grant is independent of work authority.
- `dev/adrs/072-research-source-revalidation.md#decision` – reauthorize before delayed posts and edits.
- `dev/state/DECISIONS.md#still-current` – binding context and delegated human-gate refusals.

## Acceptance Scenarios

- **S01 [OC01] [runtime] Granted work tools respect the admitted conversation**
  - **Given** a task and workflow run in thread A, with other work in a sibling thread on the same row, a distinct group and a DM. Seed hidden titles, feedback, approval text, errors and links.
  - **When** `task_list`, `review_list`, `feedback_list` and `workflow_status` are dispatched from A, its sibling, the DM, a delegated step and the owner.
  - **Then** visible rows determine list order, limits and truncation. Hidden entries cannot crowd out visible ones. A tool without enforceable scope refuses the channel or delegated call. Direct hidden status looks absent, even with a known ID, matching project or binding. The owner's authorized results are unchanged.
- **S02 [OC02] [runtime] The same admin cannot act on a foreign target**
  - **Given** one admin belongs to differently scoped channels and knows a task ID, a run ID and the details of an approval post in another conversation.
  - **When** they try task review, bind and unbind, or workflow resume, cancel and request changes via the applicable MCP tools, reserved commands and native controls.
  - **Then** foreign and absent targets disclose no distinction or work details. No status, feedback, binding, approval or dispatch changes. Requests with unknown or incompatible origin on upgrade are refused before mutating work or recreating a session.
- **S03 [OC02] [runtime] Acting from the right thread still requires a qualified sender**
  - **Given** a pending task and workflow approval in A and a restricted admin list.
  - **When** a regular sender, a delegated step carrying admin provenance, or a forwarded control from another thread attempts resolution.
  - **Then** each attempt fails without consuming the current approval or changing bindings. A live authorized sender in A can take the permitted action once. Replay of a settled approval does no additional work.
- **S04 [OC02,OC03] [runtime] A workflow revision returns to its original conversation after restart**
  - **Given** A starts a workflow with a revise step, B has a binding that could otherwise receive its output, and a separate notification channel is configured.
  - **When** A requests changes through its approval post, the runtime restarts and the workflow continues through a delegated step to completion.
  - **Then** the originating request, run and its child attempt remain associated. One feedback record and one revision reach the original run. The step uses the original Reader and its own grants. Approval posts, edits and results target A with task binding enabled or disabled, including after reload of the bound approval post.
- **S05 [OC03] [runtime] Refused delivery cannot fall through to a broader destination**
  - **Given** queued task and workflow notices, including an approval edit and budget or loop warning. Include a task whose review feedback is otherwise eligible to reach its original conversation.
  - **When** the original required thread is absent, its Reader is removed before send, its binding becomes incompatible, or the provider reports a failed post.
  - **Then** no notice, edit or feedback reaches the parent, another binding or the configured destination. Record the refused or failed delivery separately from work status without publishing its contents. Revocation before an edit leaves the previous post as it was. With origin intact, task push-back sends the feedback to the original conversation with the task and Reader retained.
- **S06 [OC03] [runtime] Plain and configured destinations still serve their intended work**
  - **Given** authorized work from an unthreaded conversation and a separate run started outside chat with a configured destination.
  - **When** they reach review or finish.
  - **Then** the first posts to the admitted unthreaded conversation and the second uses its configured destination and existing authorized approval flow.

## Structural Criteria

- **SC01 [runtime]** The stored origin establishes work scope. The authenticated request establishes the actor and current conversation. Task bindings, caller-supplied IDs, a stored sender and approval post identifiers confer no authority on their own.
- **SC02** The channel architecture, figures and operator guides describe the route actually used, including the limits of post-delivery revocation.

## Scope & Boundaries

### Work Areas

- MCP work lookup and mutation, reserved binding commands, native approval interaction and existing owner routes.
- Run Origin consumption, workflow approval post identity, review feedback, task and workflow notifications, and budget and loop notices.
- Channel and task architecture, notification figures and affected operator guides.

### What We're NOT Doing

- S05 owns development admission and provenance restoration. S13 owns source-version checks at research return and citation handling. This story owns delayed work delivery.
- Use the workflow revision path for the restart journey. Keep the existing task push-back lifecycle while applying origin checks before transition and before send.

## Architecture Decision

**Approach**: Apply the existing origin and Reader resolution to target checks and notification delivery. Keep task review, workflow approval and delivery in their current owners.

## Constraints & Gotchas

- `WorkflowApprovalPost` currently records recipient and message without the native thread. Validate persisted post identity and adapter-authenticated interaction coordinates against the same route. Historical ambiguity must never confer authority.
- `TaskUnbindTool` can delete every binding for a task. Validate affected destinations before mutation. Keep the authenticated owner path for broader management.

## Implementation Plan

### Implementation Tasks

- **TI01** Work read tools use the admitted caller at dispatch.
  - Apply scope before listing and truncation, including the extra feedback row that detects truncation. Cover parent Run Origin for delegated work.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_work_authority_integration_test.dart#scopes granted work tools before projection and limits` – invoke all four registered tools with the S01 matrix and compare response shape and counts against fixtures without hidden records.
  - **SATISFIES**: S01, SC01
- **TI02** Target authority gates each action before side effects.
  - Use the same target decision across `TaskReviewService`, `WorkflowRunControl`, binding tools and `ReservedCommandHandler`. Exercise parsed Slack and Google Chat interactions, including request-changes admission and submission.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_work_authority_integration_test.dart#requires the acting sender and authorized target across controls` – compare foreign and absent responses, then inspect state, review writes, binding writes and dispatch for the full denial matrix and the valid one-time action.
  - **SATISFIES**: S02, S03, SC01
- **TI03** Work notifications use the authorized route across revisions.
  - Extend `ChannelNotificationDelivery` and shared route resolution across both subscribers, approval edits, task push-back and the task branch of `sendNotificationToOriginChannel`, which drops the origin thread today. Recheck origin immediately before outbound work.
  - **Verify**: `packages/dartclaw_runtime/test/integration/channel_work_delivery_integration_test.dart#keeps work and delivery associated with the authorized origin` – reopen persisted work and the bound post, record output at the transport, and assert S04–S06 with existing delivery diagnostics.
  - **SATISFIES**: S04, S05, S06
- **TI04** The guides and figures explain the current notification and review routes.
  - **Verify**: `inspect: dev/architecture/channel-messaging-architecture.md:197` – compare §6 and its figures with the fixtures and the configuration, channel and task guides. Remove old defaults that imply a threaded request can redirect.
  - **SATISFIES**: SC02
