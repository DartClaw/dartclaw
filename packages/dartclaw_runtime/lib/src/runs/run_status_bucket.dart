import 'package:dartclaw_core/dartclaw_core.dart' show PromptJobRun, PromptJobRunStatus, Task, TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowRunSummary;

/// The four status groups the runs list filters by.
enum RunStatusBucket { running, waitingOnYou, failed, completed }

/// The bucket of a [Task], [WorkflowRun] or [PromptJobRun], or `null` for a status outside the four buckets.
///
/// The one classifier of the waiting-on-you rule: a task in review or interrupted, workflow child tasks included, or
/// a run awaiting approval or paused, since each sits idle until the operator acts. Throws [ArgumentError] for any
/// other record type.
RunStatusBucket? runStatusBucket(Object record) => switch (record) {
  Task(:final status) => _taskBucket(status),
  WorkflowRun(:final status) || WorkflowRunSummary(:final status) => _workflowRunBucket(status),
  PromptJobRun(:final status) => _promptJobRunBucket(status),
  _ => throw ArgumentError.value(record, 'record', 'Not a task, workflow run or prompt-job run'),
};

/// The task statuses [runStatusBucket] puts in [RunStatusBucket.waitingOnYou], for a reader that lists only those.
const waitingOnYouTaskStatuses = {TaskStatus.review, TaskStatus.interrupted};

/// The workflow-run statuses [runStatusBucket] puts in [RunStatusBucket.waitingOnYou], for a reader that lists only
/// those.
const waitingOnYouWorkflowRunStatuses = {WorkflowRunStatus.awaitingApproval, WorkflowRunStatus.paused};

RunStatusBucket? _taskBucket(TaskStatus status) => switch (status) {
  TaskStatus.running || TaskStatus.queued => .running,
  TaskStatus.review || TaskStatus.interrupted => .waitingOnYou,
  TaskStatus.failed => .failed,
  TaskStatus.accepted => .completed,
  // Ended on purpose or never started: nothing to act on. A rejected task is not completed: the operator turned it
  // down. A draft would inflate the waiting count with scheduled drafts.
  TaskStatus.draft || TaskStatus.rejected || TaskStatus.cancelled => null,
};

RunStatusBucket? _workflowRunBucket(WorkflowRunStatus status) => switch (status) {
  WorkflowRunStatus.running || WorkflowRunStatus.pending => .running,
  WorkflowRunStatus.awaitingApproval || WorkflowRunStatus.paused => .waitingOnYou,
  WorkflowRunStatus.failed => .failed,
  WorkflowRunStatus.completed => .completed,
  WorkflowRunStatus.cancelled => null,
};

RunStatusBucket _promptJobRunBucket(PromptJobRunStatus status) => switch (status) {
  PromptJobRunStatus.running => .running,
  PromptJobRunStatus.failed => .failed,
  PromptJobRunStatus.completed => .completed,
};
