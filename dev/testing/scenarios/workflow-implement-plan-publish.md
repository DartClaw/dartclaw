---
profile: workflows
viewport: desktop
port: 3333
auth_token: devtoken0
---
# Scenario: Workflow Live UI - Implement Plan

Consolidated live acceptance scenario for `implement-plan`, started once on a plan directory and once on a story's spec. It validates the operator-facing surface that no automated test exercises: the Web UI (workflows list, run detail page, live progress, completion state) and the connected CLI → server → SSE path driving a **real** harness run to completion. The plan start uses `MAX_PARALLEL=2` on two independent stories so the parallel per-story (`foreach`/worktree) execution path is exercised end to end.

The engine mechanics – per-story worktree creation, branch push, GitHub PR creation and PR diff contents – are covered by the automated integration test `packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart`, which makes the same two starts on the same plans against the same `workflow-test-todo-app` repository with a real harness, distinct per-story worktrees, real `gh pr create`, and automatic PR cleanup. This scenario does **not** re-assert those mechanics; it confirms only that each run reaches a clean `completed` state and that the operator-facing surface reflects it. Both runs publish, so it closes the published PRs as cleanup.

**Workflow structure**: `discover-plan-state → check-gate-probe → story-pipeline (foreach: implement → fast-check → fast-check-fix-loop per story) → plan-review + architecture-review (parallel) → remediation-loop → full-check → full-check-fix-loop → ship`. `FEATURE` is the directory of an AndThen plan or the spec file of one story in it; discovery fails the run on anything else. A story start implements that story alone. The fixture repository has no `.dartclaw/checks/` scripts, so both checks succeed as `Skipped` and their fix loops do not run. All orchestration is declared in the workflow definition; no hidden runtime steps are synthesized.

Set `DARTCLAW_POSTGRES_URL` for the [workflow profile](../profiles/workflows/README.md) and start the server with `bash dev/testing/profiles/workflows/run.sh`.

Use these helpers in any shell snippet below, from the repository root. `<start>` is `plan-start` or `story-start`:

```bash
WF=.agent_temp/workflow-implement-plan-publish
FIXTURE="${DARTCLAW_WORKFLOWS_DATA_DIR:-.agent_temp/testing/workflows-profile}/projects/workflow-test-todo-app"

dartclaw_cli() {
  bash dev/testing/profiles/workflows/run.sh "$@"
}

workflow_cli() {
  dartclaw_cli workflow "$@"
}

# record_run_id <start>
record_run_id() {
  until rg -m1 '"type":"run_started"' "$WF/$1.jsonl"; do sleep 1; done
  rg -m1 '"type":"run_started"' "$WF/$1.jsonl" | jq -r '.run.id' | tee "$WF/$1.run_id"
}

# wait_for_run <start> <seconds>
wait_for_run() {
  local deadline run_json run_status
  deadline=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    run_json="$(workflow_cli status "$(cat "$WF/$1.run_id")" --json)"
    run_status="$(printf '%s' "$run_json" | jq -r '.status')"
    case "$run_status" in
      completed|failed|cancelled)
        printf '%s' "$run_json" > "$WF/$1.final_run.json"
        echo "$run_status"
        return 0
        ;;
    esac
    sleep 10
  done
  echo "Timed out waiting for workflow completion" >&2
  return 1
}
```

## S1: Open The Workflows Page And Verify The Built-In Definition

### Steps

1. Open `http://localhost:3333/?token=devtoken0` in a fresh browser context
2. Navigate to the `Workflows` page
3. Run `agent-browser snapshot -i` to capture the workflows list

### Expected

- The app loads without showing a login form
- The workflows page loads successfully
- A workflow card or list entry for `implement-plan` is visible
- No authentication error or generic error banner is visible


## S2: Seed The Plans

Each start gets its own plan, on its own throwaway scenario branch. The connected lane cuts the run's integration branch from `origin/<BRANCH>`, so the plan must be on the remote; a scenario branch keeps the fixture's `main` untouched and is deleted in S7. The stories are the known-defect fixes the integration test seeds.

The pull requests target the fixture's `main`, which holds neither plan, so `ship` covers every story of the plan and ends blocked while one is open. The story start's other story is therefore `skipped`, not `pending`.

### Steps

1. Reset the workflow-test-todo-app fixture to a known clean baseline:
   ```bash
   bash dev/testing/profiles/workflows/fixture.sh reset
   ```
2. Seed and push both plans:
   ```bash
   mkdir "$WF"
   WF_MARKER="$(date '+%Y%m%d-%H%M%S')"

   # begin_plan <start>
   begin_plan() {
     SEED_BRANCH="scenario/$1-${WF_MARKER}"
     PLAN_DIR="docs/specs/$1-${WF_MARKER}"
     git -C "$FIXTURE" checkout -q -b "$SEED_BRANCH" origin/main
     mkdir -p "$FIXTURE/$PLAN_DIR"
     cat > "$FIXTURE/$PLAN_DIR/prd.md" <<EOF_PRD
   # Known-defect fixes

   Fix the defects this plan's stories name from docs/PRODUCT-BACKLOG.md (Known Defects section) as independent, thin stories.
   Keep each story isolated to its own files; they must merge without conflict.

   EOF_PRD
     jq -n --arg prd "$PLAN_DIR/prd.md" '{
       schemaVersion: "2", prd: $prd, overview: {summary: "Independent todo fixes."},
       sharedDecisions: [], bindingConstraints: [], stories: []
     }' > "$FIXTURE/$PLAN_DIR/plan.json"
     echo "$SEED_BRANCH" > "$WF/$1.seed_branch"
   }

   # add_story <id> <status> <spec-file> <name> <intent> <given> <when> <then> <tasks>
   add_story() {
     cat > "$FIXTURE/$PLAN_DIR/$3" <<EOF_SPEC
   # $4

   **Plan**: $PLAN_DIR/plan.json
   **Story-ID**: $1

   ## Feature Overview and Goal

   **Intent**: $5

   ## Acceptance Scenarios

   - **S01 The defect is gone**
     - **Given** $6
     - **When** $7
     - **Then** $8

   ## Implementation Plan

   $9
   EOF_SPEC
     echo "- $5" >> "$FIXTURE/$PLAN_DIR/prd.md"
     jq --arg id "$1" --arg state "$2" --arg fis "$3" --arg name "$4" --arg scope "$5" --arg dir "$PLAN_DIR" \
       '.stories += [{
         id: $id, name: $name, dependsOn: [], status: $state, fis: $fis, completedTaskIds: [], owner: null,
         scope: $scope, sourceRefs: [.prd], provenance: ($dir + "/plan.json"), assetRefs: [], sequencing: null
       }]' "$FIXTURE/$PLAN_DIR/plan.json" > "$WF/plan.json"
     mv "$WF/plan.json" "$FIXTURE/$PLAN_DIR/plan.json"
   }

   # add_default_priority_story <status>
   add_default_priority_story() {
     add_story S02 "$1" s02-fix-bug-003-default-priority.md 'Fix BUG-003 default priority' \
       'Close BUG-003 – todos created through quick-add have no default priority.' \
       'the quick-add form' \
       'a todo is created with it' \
       'the todo has the default priority the full add form uses, and the rendered list shows it' \
       '- **TI01** In src/app/routes/todos.py, set the default priority when a quick-add todo is created
   - **TI02** In src/app/templates/partials/todo_list_content.html, render the todo priority'
   }

   push_plan() {
     git -C "$FIXTURE" add "$PLAN_DIR"
     git -C "$FIXTURE" commit -qm "Add live-scenario plan ${WF_MARKER}"
     git -C "$FIXTURE" push -q -u origin "$SEED_BRANCH"
     git -C "$FIXTURE" checkout -q main
   }

   begin_plan plan-start
   echo "$PLAN_DIR" > "$WF/plan-start.feature"
   add_story S01 pending s01-fix-bug-002-due-date-persistence.md 'Fix BUG-002 due-date persistence' \
     'Close BUG-002 – a due date set in the edit dialog is lost after save.' \
     'a todo open in the edit dialog' \
     'a due date is set and saved' \
     'the due date is still present after the list re-renders, and the reopened dialog pre-fills it' \
     "- **TI01** In src/app/routes/todos.py, read the due-date form field in the update handler and store it on the todo
   - **TI02** In src/app/templates/app.html, bind the edit dialog's due-date input to the todo's current value"
   add_default_priority_story pending
   push_plan

   begin_plan story-start
   echo "$PLAN_DIR/s01-fix-bug-001-sidebar-incomplete-count.md" > "$WF/story-start.feature"
   add_story S01 pending s01-fix-bug-001-sidebar-incomplete-count.md 'Fix BUG-001 sidebar incomplete-count' \
     'Close BUG-001 – the sidebar incomplete-count is not updated when a todo is deleted.' \
     'a list with an incomplete todo' \
     'that todo is deleted' \
     'the sidebar incomplete-count decreases through an out-of-band swap, mirroring how toggle_todo updates it' \
     '- **TI01** Return from delete_todo the same out-of-band count fragment that toggle_todo returns'
   add_default_priority_story skipped
   push_plan
   ```

### Expected

- The fixture reset command succeeds and leaves the nested `workflow-test-todo-app` repo clean
- Both scenario branches are on the fixture's remote, each with one plan directory holding `prd.md`, `plan.json` and two story specs


## S3: Start `implement-plan` On The Plan Directory

### Steps

1. In a dedicated shell session, start a workflow run in the foreground with the connected CLI and capture the event stream with `tee`:
   ```bash
   workflow_cli run implement-plan \
     -p workflow-test-todo-app \
     -v "FEATURE=$(cat "$WF/plan-start.feature")" \
     -v "BRANCH=$(cat "$WF/plan-start.seed_branch")" \
     -v 'MAX_PARALLEL=2' \
     --json | tee "$WF/plan-start.jsonl"
   ```
   Keep that shell attached while the run is active. Do not background it from the agent shell.
2. In a second shell, wait for the `run_started` event, record the run id, and persist it:
   ```bash
   record_run_id plan-start
   ```
3. Print what the `run_started` payload targets:
   ```bash
   rg -m1 '"type":"run_started"' "$WF/plan-start.jsonl" | jq -r '.run.definitionName, .run.variablesJson.PROJECT, .run.variablesJson.FEATURE'
   ```
4. Open `http://localhost:3333/workflows/<run-id>` in the browser
5. Run `agent-browser snapshot -i` to capture the initial run detail page

### Expected

- The connected CLI emits a `run_started` event
- The `run_started` JSON contains an `id` field and `definitionName` equal to `implement-plan`
- The `run_started` payload explicitly targets `PROJECT=workflow-test-todo-app` and the seeded plan directory
- The workflow detail page loads successfully for the new run
- The run is shown as `running` or otherwise actively progressing


## S4: Wait For The Plan Start To Complete And Verify The Final Workflow State

### Steps

1. Poll the workflow until it reaches a terminal state, then persist the final run JSON:
   ```bash
   wait_for_run plan-start 4500
   ```
2. Print the final status, the run's scope and the publish metadata (the PR URL is captured for cleanup, not asserted in depth):
   ```bash
   jq -r '.status, .contextJson.data["run_scope"], .contextJson.data["publish.status"]' "$WF/plan-start.final_run.json"
   jq -r '.contextJson.data["publish.pr_url"] // empty' "$WF/plan-start.final_run.json" | tee "$WF/plan-start.pr_url"
   ```
3. Verify connected CLI status reports the finished run:
   ```bash
   workflow_cli status "$(cat "$WF/plan-start.run_id")"
   ```
4. Refresh or revisit `http://localhost:3333/workflows/<run-id>`
5. Run `agent-browser snapshot -i` to capture the completed state

### Expected

- The final workflow status is `completed` and `run_scope` is `plan`
- The detail page shows semantically complete progress: every authored top-level step (`discover-plan-state`, `check-gate-probe`, `story-pipeline`, `plan-review`, `architecture-review`, `remediation-loop`, `full-check`, `full-check-fix-loop`, `ship`) is finished, or skipped by its gate, and no step is left pending or running
- `publish.status` is `success` and `publish.pr_url` is a non-empty GitHub pull request URL (the run reached and passed the publish step)
- No generic server error banner is visible on the page
- The workflow detail page remains usable after completion


## S5: Start `implement-plan` On A Story's Spec

### Steps

1. Reset the fixture:
   ```bash
   bash dev/testing/profiles/workflows/fixture.sh reset
   ```
2. In the dedicated shell session, start the run on the story's spec:
   ```bash
   workflow_cli run implement-plan \
     -p workflow-test-todo-app \
     -v "FEATURE=$(cat "$WF/story-start.feature")" \
     -v "BRANCH=$(cat "$WF/story-start.seed_branch")" \
     --json | tee "$WF/story-start.jsonl"
   ```
3. In the second shell, record the run id and print what the `run_started` payload targets:
   ```bash
   record_run_id story-start
   rg -m1 '"type":"run_started"' "$WF/story-start.jsonl" | jq -r '.run.definitionName, .run.variablesJson.PROJECT, .run.variablesJson.FEATURE'
   ```
4. Open `http://localhost:3333/workflows/<run-id>` in the browser
5. Run `agent-browser snapshot -i` to capture the initial run detail page

### Expected

- As S3, with the payload's `FEATURE` naming the seeded story spec


## S6: Wait For The Story Start To Complete And Verify The Final Workflow State

### Steps

1. Poll the workflow until it reaches a terminal state, then print the final state:
   ```bash
   wait_for_run story-start 3600
   jq -r '.status, .contextJson.data["run_scope"], .contextJson.data["publish.status"]' "$WF/story-start.final_run.json"
   jq -r '.contextJson.data["story_specs"].items[].spec_path' "$WF/story-start.final_run.json"
   jq -r '.contextJson.data["publish.pr_url"] // empty' "$WF/story-start.final_run.json" | tee "$WF/story-start.pr_url"
   workflow_cli status "$(cat "$WF/story-start.run_id")"
   ```
2. Refresh or revisit `http://localhost:3333/workflows/<run-id>`
3. Run `agent-browser snapshot -i` to capture the completed state

### Expected

- As S4, with `run_scope` `story`
- The only `spec_path` printed is the spec the run was started on


## S7: Verify The Published PRs And Clean Them Up

Run the cleanup also when a start failed: close each PR that exists, and delete both seed branches.

### Steps

1. Verify each PR exists on GitHub:
   ```bash
   for start in plan-start story-start; do
     gh pr view "$(cat "$WF/$start.pr_url")" --json url,state,isDraft,headRefName,baseRefName
   done
   ```
2. Close each PR and delete its branch, then delete the seed branches:
   ```bash
   for start in plan-start story-start; do
     gh pr close "$(cat "$WF/$start.pr_url")" --delete-branch --comment "Workflow live UI scenario cleanup"
     git -C "$FIXTURE" push -q origin --delete "$(cat "$WF/$start.seed_branch")"
   done
   ```
3. Verify each PR is closed:
   ```bash
   for start in plan-start story-start; do
     gh pr view "$(cat "$WF/$start.pr_url")" --json state
   done
   ```
4. Reset the fixture, then delete the local seed branches the reset keeps:
   ```bash
   bash dev/testing/profiles/workflows/fixture.sh reset
   for start in plan-start story-start; do
     git -C "$FIXTURE" branch -D "$(cat "$WF/$start.seed_branch")"
   done
   ```

### Expected

- `gh pr view` succeeds for each published PR URL
- The cleanup commands succeed
- Each PR state is `CLOSED`
