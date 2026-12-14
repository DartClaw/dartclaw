import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/runtime/container_authority_cleanup_owner.dart';
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        FakeAgentHarness,
        InMemoryAgentExecutionRepository,
        InMemoryExecutionRepositoryTransactor,
        InMemoryTaskRepository,
        InMemoryWorkflowStepExecutionRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../runtime/fake_container_authority.dart';
import 'task_executor_test_support.dart';

const _timeout = Duration(seconds: 5);

void main() {
  for (final startupFails in [false, true]) {
    test(
      'late container stop allows explicit resume after ${startupFails ? 'startup' : 'active turn'} failure',
      () async {
        final harness = TaskExecutorTestHarness(FakeTaskWorker());
        final taskRows = InMemoryTaskRepository();
        await harness.setUp(taskRepositoryFactory: (_) => taskRows);
        addTearDown(() => harness.tearDown(tasksDispose: harness.tasks.dispose));
        final eventBus = EventBus();
        addTearDown(eventBus.dispose);
        harness.tasks = TaskService(taskRows, eventBus: eventBus);
        harness.collector = ArtifactCollector(
          tasks: harness.tasks,
          sessionsDir: harness.sessionsDir,
          dataDir: harness.tempDir.path,
        );
        final runs = InMemoryWorkflowRunRepository();
        final steps = InMemoryWorkflowStepExecutionRepository();
        final agentExecutions = InMemoryAgentExecutionRepository();
        final kv = KvService(filePath: p.join(harness.tempDir.path, 'kv.json'));
        addTearDown(kv.dispose);
        final cleanup = ContainerAuthorityCleanupOwner(retryDelay: Duration.zero);
        addTearDown(cleanup.dispose);
        final oldAuthority = _RecoveringAuthority();
        addTearDown(oldAuthority.allowRemoval);
        final workers = <FakeAgentHarness>[];
        final authorities = <String, ContainerAuthorityLease>{};
        const policy = ExecutionPolicy.container('workspace');
        final primary = harness.turns.executions.primary!;
        final coordinator = ExecutionCoordinator(
          providerCapacities: const {'claude': 2},
          primary: primary,
          admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
          releaseAdmission: primary.releaseAdmission,
          createWorker: (request) async {
            final taskId = request.taskId!;
            final first = workers.isEmpty;
            authorities[taskId] = cleanup.own(first ? oldAuthority : FakeContainerAuthorityLease(), taskId: taskId);
            final worker = first && startupFails ? _StartupFailureHarness() : FakeAgentHarness();
            workers.add(worker);
            return TurnRunner(
              turnLimits: const TurnLimitsConfig.defaults(),
              harness: worker,
              messages: harness.messages,
              behavior: BehaviorFileService(workspaceDir: harness.workspaceDir),
              sessions: harness.sessions,
              providerId: request.providerId,
              executionPolicy: request.policy,
            );
          },
          destroyContainerAuthority: (release) => authorities.remove(release.request.taskId!)!.release(),
        );
        addTearDown(coordinator.dispose);
        final executor = harness.buildWorkflowExecutor(
          turnManager: TurnManager.fromCoordinator(
            turnLimits: const TurnLimitsConfig.defaults(),
            coordinator: coordinator,
          ),
          workflowRunRepository: runs,
          workflowStepExecutionRepository: steps,
          policyResolver: ExecutionPolicyResolver.forStandalonePolicy(policy),
          taskContainerStopProof: cleanup.taskStopProof,
        );
        final lifecycle = eventBus.on<WorkflowRunStatusChangedEvent>().listen(executor.onWorkflowRunStatusChanged);
        addTearDown(lifecycle.cancel);
        final workflow = WorkflowService(
          repository: runs,
          taskService: harness.tasks,
          messageService: harness.messages,
          persistencePorts: WorkflowPersistencePorts(
            taskRepository: taskRows,
            agentExecutionRepository: agentExecutions,
            workflowStepExecutionRepository: steps,
            executionRepositoryTransactor: const InMemoryExecutionRepositoryTransactor(),
          ),
          eventBus: eventBus,
          kvService: kv,
          dataDir: harness.tempDir.path,
          options: WorkflowServiceOptions(
            providerAuthPreflight: FakeProviderAuthPreflight(),
            stopWorkflowTask: executor.stopWorkflowTask,
            isWorkflowTaskStopConfirmed: executor.isWorkflowTaskStopConfirmed,
          ),
        );
        addTearDown(() async {
          oldAuthority.allowRemoval();
          for (final worker in workers) {
            worker.completeSuccess();
          }
          await executor.stop();
          await workflow.dispose();
        });

        final run = await workflow.start(
          const WorkflowDefinition(
            name: 'container-hold',
            description: 'Connected container stop and resume',
            steps: [
              WorkflowStep(id: 'edit', name: 'Edit', prompts: ['Edit'], provider: 'claude'),
            ],
          ),
          {},
          origin: RunOrigin.unknown,
        );
        Future<List<Task>> readTasks() => harness.tasks.listByWorkflowRunIds([run.id]);
        await _until('first task queued', () async => (await readTasks()).isNotEmpty);
        final task = (await readTasks()).single;
        expect(await executor.pollOnce(), !startupFails);
        if (!startupFails) await workers.single.turnInvoked.timeout(_timeout);

        await expectLater(
          workflow.pause(run.id),
          throwsA(isA<StateError>().having((error) => error.message, 'message', contains(task.id))),
        );
        await oldAuthority.retrying.future.timeout(_timeout);
        await expectLater(workflow.resume(run.id), throwsStateError);
        expect((await readTasks()).single.status, TaskStatus.cancelled);

        oldAuthority.allowRemoval();
        await _until('container stop confirmed', () async => executor.isWorkflowTaskStopConfirmed(task.id));
        expect(executor.isWorkflowTaskStopConfirmed('unobserved-task'), isFalse);
        expect((await workflow.get(run.id))!.status, WorkflowRunStatus.paused);
        expect((await readTasks()).map((attempt) => attempt.id), [task.id]);
        expect(coordinator.snapshot.quarantinedWorkers, 1);
        expect(coordinator.snapshot.availableWorkers, 1);

        await workflow.resume(run.id);
        await _until('replacement queued', () async => (await readTasks()).length == 2);
        expect(await executor.pollOnce(), isTrue);
        await workers.last.turnInvoked.timeout(_timeout);
        workers.last.completeSuccess();
        await executor.drain();
        await _until(
          'workflow complete',
          () async => (await workflow.get(run.id))?.status == WorkflowRunStatus.completed,
        );
        expect(coordinator.snapshot.quarantinedWorkers, 1);
      },
    );
  }
}

Future<void> _until(String event, Future<bool> Function() ready) async {
  final deadline = DateTime.now().add(_timeout);
  while (!await ready()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $event');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final class _StartupFailureHarness extends FakeAgentHarness {
  @override
  Future<void> start() async => throw StateError('Worker startup failed');
}

final class _RecoveringAuthority extends FakeContainerAuthorityLease {
  final retrying = Completer<void>();
  final _removal = Completer<void>();
  var _failed = false;

  @override
  Future<void> release() async {
    if (!_failed) {
      _failed = true;
      throw StateError('Container removal was not confirmed');
    }
    if (!retrying.isCompleted) retrying.complete();
    await _removal.future;
    await super.release();
  }

  void allowRemoval() {
    if (!_removal.isCompleted) _removal.complete();
  }
}
