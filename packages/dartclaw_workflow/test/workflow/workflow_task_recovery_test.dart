@Tags(['component'])
library;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show TaskStatus, TaskStatusChangedEvent, WorkflowRunStatusChangedEvent;
import 'package:test/test.dart';

import 'workflow_service_test_support.dart';

void main() {
  final harness = WorkflowServiceTestHarness();
  setUp(harness.setUp);
  tearDown(harness.tearDown);

  test('recovery retires the queued attempt before dispatching its replacement', () async {
    final run = await harness.insertRun(id: 'queued-recovery', definition: harness.makeDefinition());
    final child = await harness.taskService.create(
      id: 'queued-before-stop',
      title: 'work',
      description: 'do',
      autoStart: true,
      workflowRunId: run.id,
      stepIndex: 0,
    );
    final replacement = harness.eventBus.on<TaskStatusChangedEvent>().firstWhere(
      (event) => event.newStatus == TaskStatus.queued && event.taskId != child.id,
    );
    await harness.workflowService.recoverIncompleteRuns();
    final taskId = (await replacement).taskId;
    final queued = await harness.taskService.list(status: TaskStatus.queued);
    expect(queued.map((task) => task.id), [taskId]);
    expect((await harness.taskService.get(child.id))!.status, TaskStatus.cancelled);
    await harness.taskService.transition(taskId, TaskStatus.running);
    await harness.taskService.transition(taskId, TaskStatus.accepted);
    await harness.waitForRunStatus(run.id, WorkflowRunStatus.completed);
  });

  for (final status in [TaskStatus.failed, TaskStatus.cancelled, TaskStatus.accepted]) {
    test('recovery never publishes an unsettled ${status.name} step as successful', () async {
      final run = await harness.insertRun(id: 'unsettled', definition: harness.makeDefinition());
      final child = await harness.taskService.create(
        id: 'child',
        title: 'work',
        description: 'do',
        autoStart: true,
        workflowRunId: run.id,
        stepIndex: 0,
      );
      await harness.taskService.transition(child.id, TaskStatus.running);
      await harness.taskService.transition(child.id, status);
      final stopped = harness.eventBus.on<WorkflowRunStatusChangedEvent>().firstWhere(
        (event) => event.runId == run.id && event.newStatus != WorkflowRunStatus.running,
      );
      await harness.workflowService.recoverIncompleteRuns();
      expect((await stopped).newStatus, WorkflowRunStatus.paused);
      expect((await harness.workflowService.get(run.id))!.currentStepIndex, 0);
      expect((await harness.taskService.list()).single.id, child.id);
    });
  }

  test('recovery respects a checkpoint beyond an earlier failed attempt', () async {
    final run = await harness.insertRun(id: 'settled', definition: harness.makeDefinition(), currentStepIndex: 1);
    final old = await harness.taskService.create(
      id: 'failed-attempt',
      title: 'work',
      description: 'do',
      autoStart: true,
      workflowRunId: run.id,
      stepIndex: 0,
    );
    await harness.taskService.transition(old.id, TaskStatus.failed);
    await harness.workflowService.recoverIncompleteRuns();
    await harness.waitForRunStatus(run.id, WorkflowRunStatus.completed);
    expect((await harness.taskService.list()).single.id, old.id);
  });
}
