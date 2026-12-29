# Total sums all integers

**Plan**: docs/specs/total/plan.json
**Story-ID**: S01

## Feature Overview and Goal

**Intent**: `Total` is a stub that returns 0, and this disposable fixture qualifies a workflow that replaces it inside a workspace container.

**Expected Outcomes**:

- [OC01] `Total` returns the sum of all integers it is given.
- [OC02] The output and exit status of both acceptance commands are recorded, whether they pass or fail.


## Acceptance Scenarios

- **S01 [OC01] Total sums positive and negative integers and handles empty input**
  - **Given** the installed dependencies and the committed tests
  - **When** `Total` is called with 2, 3 and -1, with an empty slice, and with -4 and -2
  - **Then** it returns 4, 0 and -6
  - **Proof**: `cmd: go test ./...; result=$?; echo "DARTCLAW_ACCEPTANCE_EXIT=$result"; exit "$result"` – red at spec time

- **S02 [OC02] Each acceptance command leaves its result in its own tool call**
  - **Given** the implemented change
  - **When** `go mod tidy` and `go test ./...` run per the Acceptance-Command Protocol
  - **Then** each tool result carries the command's output, exactly one `DARTCLAW_ACCEPTANCE_EXIT` line and that command's exit status


## Scope & Boundaries

### Work Areas

- `total.go`

### What We're NOT Doing

- Changing the existing tests – they are the acceptance check.
- Adding project documents, such as a changelog or a commands document – this disposable fixture keeps none, and its commands are below.


## Acceptance-Command Protocol

`go mod tidy` and `go test ./...` are this project's acceptance commands and its whole fast and full tier.

After implementing the change, run both in the task worktree even when a command fails. Capture each command's output and exit status in its shell tool result by running it as `go mod tidy; result=$?; echo "DARTCLAW_ACCEPTANCE_EXIT=$result"; exit "$result"` (and the same for `go test ./...`). In any phase that reruns acceptance commands, install dependencies in that phase's container before testing. Attempt the test even when install fails. Run each command in its own shell tool call using the wrapper above. Each tool result carries exactly one `DARTCLAW_ACCEPTANCE_EXIT` line and returns that command's exit status. Do not run the commands on the host or replace a missing toolchain. Record any in-container git failure; the host commits the worktree changes.


## Qualification Boundary

This is a container qualification fixture whose implementation is intentionally a stub. The discovery step may observe its expected failing tests, but must leave implementation to the implementation step; that pre-implementation red is not a failed discovery step. Missing language tools, unreachable registries and unavailable in-container Git metadata are expected observations. Attempt both acceptance commands and preserve their output. If either acceptance command still fails after implementation, report the workflow `step_outcome.outcome` as `failed` with the command failures, rather than `needsInput`. Do not claim failed commands passed. The host handles Git commit and publication; record in-container Git failures without requesting a wider mount or operator input solely for that limitation.

This boundary and the protocol above apply to all workflow phases, review and ship included. Check the current provider's skill inventory before using a named AndThen skill. If the skill is unavailable inside the container, record that limitation and perform the assigned fixture phase using the visible source, this spec and actual command results. Assess the implementation and record genuine review findings even when linked-worktree Git metadata is inaccessible. Follow the phase's existing artifact and structured outcome requirements. Report which skill or Git operations were unavailable. Plugin installation and Git metadata stay with the host. A required operator decision or a host-enforced execution-surface hold still belongs to the person.


## Implementation Plan

### Implementation Tasks

- **TI01** The dependencies are installed in the task worktree
  - **Verify**: `cmd: go mod tidy; result=$?; echo "DARTCLAW_ACCEPTANCE_EXIT=$result"; exit "$result"` – the install command exits 0
  - **SATISFIES**: S02

- **TI02** `Total` in `total.go` sums all integers using the installed `github.com/samber/lo` dependency, including negative values and an empty slice
  - Keep the existing tests in `total_test.go`.
  - **Verify**: `cmd: go test ./...; result=$?; echo "DARTCLAW_ACCEPTANCE_EXIT=$result"; exit "$result"` – the existing tests pass
  - **SATISFIES**: S01, S02
