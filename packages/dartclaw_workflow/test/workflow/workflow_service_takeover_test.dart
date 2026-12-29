@Tags(['component'])
library;

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        InMemoryAgentExecutionRepository,
        InMemoryExecutionRepositoryTransactor,
        InMemoryTaskRepository,
        InMemoryWorkflowStepExecutionRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        EventBus,
        OutputConfig,
        OutputFormat,
        Task,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowDefinition,
        WorkflowPersistencePorts,
        WorkflowRunRepository,
        WorkflowRunStatusChangedEvent,
        WorkflowService,
        WorkflowStep,
        WorkflowTaskType,
        executionEnvelopeMarkerKey,
        executionEnvelopeOutputsKey,
        executionEnvelopeVersion;
import 'package:test/test.dart';

import 'workflow_service_test_support.dart';

void main() {
  late WorkflowServiceTestHarness harness;
  late WorkflowRunRepository repository;

  setUp(() async {
    harness = WorkflowServiceTestHarness();
    await harness.setUp();
    repository = harness.repository;
  });

  tearDown(() => harness.tearDown(currentService: harness.workflowService));

  Future<_KilledOwner> killOwnerDuringSecondItem() async {
    final definition = WorkflowDefinition(
      name: 'killed-owner',
      description: 'Killed owner',
      steps: const [
        WorkflowStep(
          id: 'plan',
          name: 'Plan',
          prompts: ['Plan the items'],
          outputs: {
            'items': OutputConfig(
              format: OutputFormat.json,
              schema: {
                'type': 'array',
                'items': {'type': 'string'},
              },
            ),
          },
        ),
        WorkflowStep(
          id: 'map',
          name: 'Map',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          maxParallel: 1,
          foreachSteps: ['child'],
          outputs: {'mapped': OutputConfig()},
        ),
        WorkflowStep(id: 'child', name: 'Child', prompts: ['Process {{map.item}}']),
      ],
    );
    final owner = _WorkflowProcess(harness);
    addTearDown(owner.eventBus.dispose);
    final secondItemRunning = Completer<Task>();
    final worker = owner.runQueuedTasks((task) async {
      if (task.description.contains('Process b')) {
        secondItemRunning.complete(task);
        return false;
      }
      if (task.description.contains('Plan the items')) {
        await owner.seedOutputs(task.id, {
          'items': ['a', 'b'],
        });
      }
      return true;
    });

    final run = await owner.workflowService.start(definition, {}, origin: RunOrigin.unknown);
    final running = await secondItemRunning.future;
    await worker.cancel();
    final queued = await owner.taskService.create(
      id: 'left-queued',
      title: 'Left queued',
      description: 'Left queued',
      autoStart: true,
      workflowRunId: run.id,
      stepIndex: 2,
    );
    expect(owner.dispatched, [contains('Plan the items'), contains('Process a'), contains('Process b')]);

    // The owner is never disposed, because that would settle its rows. Its executor stays parked on an event bus
    // nobody writes to, so like a killed process it writes nothing more.
    final successor = _WorkflowProcess(harness, stores: owner.stores);
    addTearDown(successor.eventBus.dispose);
    addTearDown(successor.workflowService.dispose);
    return (runId: run.id, runningTaskId: running.id, queuedTaskId: queued.id, successor: successor);
  }

  Future<void> expectTakeoverFinishesSecondItemOnly(_KilledOwner killed) async {
    final (:runId, :runningTaskId, :queuedTaskId, :successor) = killed;
    successor.runQueuedTasks((_) async => true);
    final settled = successor.eventBus.on<WorkflowRunStatusChangedEvent>().firstWhere(
      (event) => event.newStatus != WorkflowRunStatus.running,
    );

    await successor.workflowService.resume(runId, takeOver: true);

    expect((await settled).newStatus, WorkflowRunStatus.completed);
    // A command shuts down as soon as its run settles, which cancels the tasks its own executor left open.
    await successor.workflowService.dispose();
    expect((await successor.taskService.get(runningTaskId))?.status, TaskStatus.interrupted);
    expect((await successor.taskService.get(queuedTaskId))?.status, TaskStatus.cancelled);
    expect(successor.dispatched, [contains('Process b')]);
    expect((await repository.getById(runId))?.status, WorkflowRunStatus.completed);
  }

  test('resume with takeover continues a running run at its cursor and retires its stale task rows', () async {
    final killed = await killOwnerDuringSecondItem();
    expect((await repository.getById(killed.runId))?.status, WorkflowRunStatus.running);
    expect((await killed.successor.taskService.get(killed.runningTaskId))?.status, TaskStatus.running);
    expect((await killed.successor.taskService.get(killed.queuedTaskId))?.status, TaskStatus.queued);

    await expectTakeoverFinishesSecondItemOnly(killed);
  });

  test('resume with takeover retires rows of a paused run too', () async {
    final killed = await killOwnerDuringSecondItem();
    await repository.transitionStatus(
      killed.runId,
      expectedStatus: WorkflowRunStatus.running,
      status: WorkflowRunStatus.paused,
    );

    await expectTakeoverFinishesSecondItemOnly(killed);
  });

  test('resume with takeover keeps rows an earlier takeover interrupted', () async {
    final killed = await killOwnerDuringSecondItem();
    await killed.successor.taskService.transition(killed.runningTaskId, TaskStatus.interrupted, trigger: 'test');

    await expectTakeoverFinishesSecondItemOnly(killed);
  });

  test('resume without takeover refuses a running run and leaves its task rows alone', () async {
    final killed = await killOwnerDuringSecondItem();

    await expectLater(killed.successor.workflowService.resume(killed.runId), throwsStateError);

    expect((await repository.getById(killed.runId))?.status, WorkflowRunStatus.running);
    expect((await killed.successor.taskService.get(killed.runningTaskId))?.status, TaskStatus.running);
    expect((await killed.successor.taskService.get(killed.queuedTaskId))?.status, TaskStatus.queued);
  });
}

typedef _KilledOwner = ({String runId, String runningTaskId, String queuedTaskId, _WorkflowProcess successor});

/// One process over the run store: its own event bus and services, sharing only [stores] and the harness's run
/// repository with another process.
final class _WorkflowProcess {
  new(WorkflowServiceTestHarness harness, {WorkflowPersistencePorts? stores})
    : stores =
          stores ??
          WorkflowPersistencePorts(
            taskRepository: InMemoryTaskRepository(),
            agentExecutionRepository: InMemoryAgentExecutionRepository(),
            workflowStepExecutionRepository: InMemoryWorkflowStepExecutionRepository(),
            executionRepositoryTransactor: const InMemoryExecutionRepositoryTransactor(),
          ) {
    taskService = TaskService(
      this.stores.taskRepository,
      agentExecutionRepository: this.stores.agentExecutionRepository,
      executionTransactor: this.stores.executionRepositoryTransactor,
      eventBus: eventBus,
    );
    workflowService = WorkflowService(
      repository: harness.repository,
      taskService: taskService,
      messageService: harness.messageService,
      persistencePorts: this.stores,
      eventBus: eventBus,
      kvService: harness.kvService,
      dataDir: harness.tempDir.path,
    );
  }

  final WorkflowPersistencePorts stores;
  final eventBus = EventBus();
  late final TaskService taskService;
  late final WorkflowService workflowService;

  /// Descriptions of the tasks this process ran, in order.
  final dispatched = <String>[];

  /// Runs every queued row in the store, oldest first, whenever one is queued, as the task worker does. A task is
  /// accepted when [finish] returns true and stays running otherwise.
  StreamSubscription<TaskStatusChangedEvent> runQueuedTasks(Future<bool> Function(Task task) finish) =>
      eventBus.on<TaskStatusChangedEvent>().where((event) => event.newStatus == TaskStatus.queued).listen((_) async {
        await Future<void>.delayed(Duration.zero);
        for (final task in (await taskService.list(status: TaskStatus.queued)).reversed) {
          await taskService.transition(task.id, TaskStatus.running, trigger: 'test');
          dispatched.add(task.description);
          if (await finish(task)) await taskService.transition(task.id, TaskStatus.accepted, trigger: 'test');
        }
      });

  Future<void> seedOutputs(String taskId, Map<String, dynamic> outputs) async {
    final execution = await stores.workflowStepExecutionRepository.getByTaskId(taskId);
    await stores.workflowStepExecutionRepository.update(
      execution!.copyWith(
        structuredOutputJson: jsonEncode({
          executionEnvelopeOutputsKey: outputs,
          executionEnvelopeMarkerKey: executionEnvelopeVersion,
        }),
      ),
    );
  }
}
