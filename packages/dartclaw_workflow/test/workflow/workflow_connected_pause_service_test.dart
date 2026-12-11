import 'package:dartclaw_core/dartclaw_core.dart' show TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowRun, WorkflowServiceOptions, WorkflowStep, WorkflowTaskType;
import 'package:test/test.dart';

import 'workflow_service_test_support.dart';

void main() {
  test('late stop confirmation permits only a new explicit resume', () async {
    final harness = WorkflowServiceTestHarness();
    await harness.setUp();
    final taskService = harness.taskService;
    final confirmed = <String>{};
    final workflowService = harness.lifecycleOnlyService(
      options: WorkflowServiceOptions(
        stopWorkflowTask: (task) async {
          await taskService.transition(task.id, TaskStatus.cancelled, trigger: 'test');
          throw StateError('Stop is unconfirmed');
        },
        isWorkflowTaskStopConfirmed: confirmed.contains,
      ),
    );
    addTearDown(() => harness.tearDown(currentService: workflowService));
    final definition = harness.makeDefinition(
      steps: const [
        WorkflowStep(id: 'step1', name: 'Step 1', taskType: WorkflowTaskType.bash, prompts: ['true']),
      ],
    );
    final run = await harness.insertRun(id: 'late-stop-run', definition: definition, currentStepIndex: 1);
    for (final id in ['first-stop', 'second-stop']) {
      await taskService.create(id: id, title: id, description: 'x', autoStart: true, workflowRunId: run.id);
      await taskService.transition(id, TaskStatus.running, trigger: 'test');
    }

    await expectLater(workflowService.pause(run.id), throwsStateError);
    final held = (await workflowService.get(run.id))!;
    expect(held.contextJson[WorkflowRun.stopPendingKey], ['first-stop', 'second-stop']);
    confirmed.add('first-stop');
    await expectLater(workflowService.resume(run.id), throwsStateError);
    confirmed.add('second-stop');
    final stillHeld = (await workflowService.get(run.id))!;
    expect(stillHeld.status, WorkflowRunStatus.paused);
    expect(stillHeld.currentStepIndex, 1);

    final running = await workflowService.resume(run.id);
    expect(running.executionStopPending, isFalse);
    expect(running.currentStepIndex, 1);
    await harness.waitForRunStatus(run.id, WorkflowRunStatus.completed);
  });
}
