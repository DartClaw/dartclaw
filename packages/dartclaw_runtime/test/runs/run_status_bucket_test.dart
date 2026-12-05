import 'package:dartclaw_core/dartclaw_core.dart' show PromptJobRun, PromptJobRunStatus, Task, TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/src/runs/run_status_bucket.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:test/test.dart';

final _at = DateTime.utc(2026, 11, 26, 10);

void main() {
  test('every task status maps to its bucket, a workflow child task in review or interrupted included', () {
    const expected = <TaskStatus, RunStatusBucket?>{
      TaskStatus.draft: null,
      TaskStatus.queued: RunStatusBucket.running,
      TaskStatus.running: RunStatusBucket.running,
      TaskStatus.interrupted: RunStatusBucket.waitingOnYou,
      TaskStatus.review: RunStatusBucket.waitingOnYou,
      TaskStatus.accepted: RunStatusBucket.completed,
      TaskStatus.rejected: null,
      TaskStatus.cancelled: null,
      TaskStatus.failed: RunStatusBucket.failed,
    };
    expect(expected.keys, unorderedEquals(TaskStatus.values));
    for (final status in TaskStatus.values) {
      expect(runStatusBucket(_task(status)), expected[status], reason: status.name);
    }
    expect(runStatusBucket(_task(TaskStatus.review, workflowRunId: 'run-1')), RunStatusBucket.waitingOnYou);
    expect(runStatusBucket(_task(TaskStatus.interrupted, workflowRunId: 'run-1')), RunStatusBucket.waitingOnYou);
  });

  test('every workflow run status maps to its bucket', () {
    const expected = <WorkflowRunStatus, RunStatusBucket?>{
      WorkflowRunStatus.pending: RunStatusBucket.running,
      WorkflowRunStatus.running: RunStatusBucket.running,
      WorkflowRunStatus.paused: RunStatusBucket.waitingOnYou,
      WorkflowRunStatus.awaitingApproval: RunStatusBucket.waitingOnYou,
      WorkflowRunStatus.completed: RunStatusBucket.completed,
      WorkflowRunStatus.failed: RunStatusBucket.failed,
      WorkflowRunStatus.cancelled: null,
    };
    expect(expected.keys, unorderedEquals(WorkflowRunStatus.values));
    for (final status in WorkflowRunStatus.values) {
      final run = WorkflowRun(id: 'run', definitionName: 'flow', status: status, startedAt: _at, updatedAt: _at);
      expect(runStatusBucket(run), expected[status], reason: status.name);
    }
  });

  test('every prompt-job run status maps to its bucket', () {
    const expected = <PromptJobRunStatus, RunStatusBucket?>{
      PromptJobRunStatus.running: RunStatusBucket.running,
      PromptJobRunStatus.completed: RunStatusBucket.completed,
      PromptJobRunStatus.failed: RunStatusBucket.failed,
    };
    expect(expected.keys, unorderedEquals(PromptJobRunStatus.values));
    for (final status in PromptJobRunStatus.values) {
      final run = PromptJobRun(id: 'fire', jobId: 'heartbeat', startedAt: _at, status: status);
      expect(runStatusBucket(run), expected[status], reason: status.name);
    }
  });

  test('the exported waiting statuses are exactly the ones runStatusBucket puts in waiting on you', () {
    expect(waitingOnYouTaskStatuses, {
      for (final status in TaskStatus.values)
        if (runStatusBucket(_task(status)) == RunStatusBucket.waitingOnYou) status,
    });
    expect(waitingOnYouWorkflowRunStatuses, {
      for (final status in WorkflowRunStatus.values)
        if (runStatusBucket(
              WorkflowRun(id: 'run', definitionName: 'flow', status: status, startedAt: _at, updatedAt: _at),
            ) ==
            RunStatusBucket.waitingOnYou)
          status,
    });
  });

  test('any other record throws ArgumentError', () {
    expect(() => runStatusBucket('review'), throwsArgumentError);
  });
}

Task _task(TaskStatus status, {String? workflowRunId}) =>
    Task(id: 'task', title: 'Task', description: 'Task', status: status, createdAt: _at, workflowRunId: workflowRunId);
