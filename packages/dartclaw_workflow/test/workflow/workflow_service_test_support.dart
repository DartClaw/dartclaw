import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        EventBus,
        KvService,
        MessageService,
        WorkflowRunRepository,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowDefinition,
        WorkflowExecutionCursor,
        WorkflowGitContext,
        WorkflowGitStrategy,
        WorkflowPersistencePorts,
        WorkflowRun,
        WorkflowService,
        WorkflowServiceOptions,
        WorkflowStep,
        WorkflowTurnAdapter,
        WorkflowVariable,
        WorkflowWorktreeBinding,
        executionEnvelopeMarkerKey,
        executionEnvelopeOutputsKey,
        executionEnvelopeStepOutcomeKey,
        executionEnvelopeVersion;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:dartclaw_workflow/testing.dart';

final class WorkflowServiceTestHarness {
  late Directory tempDir;
  late TaskService taskService;
  late MessageService messageService;
  late KvService kvService;
  late WorkflowRunRepository repository;
  late InMemoryWorkflowStepExecutionRepository workflowStepExecutionRepository;
  late EventBus eventBus;
  late WorkflowService workflowService;

  Future<void> setUp() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_wf_svc_test_');
    final sessionsDir = p.join(tempDir.path, 'sessions');
    Directory(sessionsDir).createSync(recursive: true);

    eventBus = EventBus();
    final taskRepository = InMemoryTaskRepository();
    final agentExecutionRepository = InMemoryAgentExecutionRepository();
    workflowStepExecutionRepository = InMemoryWorkflowStepExecutionRepository();
    const executionTransactor = InMemoryExecutionRepositoryTransactor();
    taskService = TaskService(
      taskRepository,
      agentExecutionRepository: agentExecutionRepository,
      executionTransactor: executionTransactor,
      eventBus: eventBus,
    );
    repository = InMemoryWorkflowRunRepository();
    messageService = MessageService(baseDir: sessionsDir);
    kvService = KvService(filePath: p.join(tempDir.path, 'kv.json'));

    _persistencePorts = WorkflowPersistencePorts(
      taskRepository: taskRepository,
      agentExecutionRepository: agentExecutionRepository,
      workflowStepExecutionRepository: workflowStepExecutionRepository,
      executionRepositoryTransactor: executionTransactor,
    );
    workflowService = newService();
  }

  late WorkflowPersistencePorts _persistencePorts;

  /// The feedback record a [feedbackService] appends gate rows to.
  final feedback = RecordingReviewFeedbackRepository();

  /// A service that records gate rows in [feedback], as hosted mode wires one, inside a transactor that restores the
  /// runs a failed transaction wrote, as a database rollback does.
  WorkflowService feedbackService({WorkflowTurnAdapter? turnAdapter}) => WorkflowService(
    turnAdapter: turnAdapter,
    repository: repository,
    taskService: taskService,
    messageService: messageService,
    persistencePorts: WorkflowPersistencePorts(
      taskRepository: _persistencePorts.taskRepository,
      agentExecutionRepository: _persistencePorts.agentExecutionRepository,
      workflowStepExecutionRepository: workflowStepExecutionRepository,
      executionRepositoryTransactor: RunRestoringTransactor(repository),
      reviewFeedback: feedback,
    ),
    eventBus: eventBus,
    kvService: kvService,
    dataDir: tempDir.path,
  );

  /// A service over the same stores, as a restarted process would build.
  WorkflowService newService() => WorkflowService(
    repository: repository,
    taskService: taskService,
    messageService: messageService,
    persistencePorts: _persistencePorts,
    eventBus: eventBus,
    kvService: kvService,
    dataDir: tempDir.path,
  );

  Future<void> tearDown({WorkflowService? currentService}) async {
    final services = <WorkflowService>{workflowService, ?currentService};
    for (final service in services) {
      await service.dispose();
    }
    await taskService.dispose();
    await messageService.dispose();
    await kvService.dispose();
    await eventBus.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  }

  WorkflowDefinition makeDefinition({
    List<WorkflowStep>? steps,
    Map<String, WorkflowVariable> variables = const {},
    WorkflowGitStrategy? gitStrategy,
  }) {
    return WorkflowDefinition(
      name: 'test-workflow',
      description: 'Test workflow',
      variables: variables,
      gitStrategy: gitStrategy,
      steps:
          steps ??
          [
            const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
          ],
    );
  }

  /// Seeds the step outcome a step's finalizer envelope would carry.
  Future<void> seedStepOutcome(String taskId, {required String outcome, String reason = ''}) async {
    final wse = await workflowStepExecutionRepository.getByTaskId(taskId);
    await workflowStepExecutionRepository.update(
      wse!.copyWith(
        structuredOutputJson: jsonEncode({
          executionEnvelopeOutputsKey: const <String, dynamic>{},
          executionEnvelopeStepOutcomeKey: {'outcome': outcome, 'reason': reason},
          executionEnvelopeMarkerKey: executionEnvelopeVersion,
        }),
      ),
    );
  }

  WorkflowService lifecycleOnlyService({
    WorkflowTurnAdapter? turnAdapter,
    WorkflowGitContext? gitContext,
    WorkflowServiceOptions options = const WorkflowServiceOptions(),
    Map<String, Future<void>>? debugSeedActiveExecutors,
  }) {
    return WorkflowService.lifecycleOnly(
      repository: repository,
      taskService: taskService,
      messageService: messageService,
      eventBus: eventBus,
      kvService: kvService,
      dataDir: tempDir.path,
      turnAdapter: turnAdapter,
      gitContext: gitContext,
      options: options,
      debugSeedActiveExecutors: debugSeedActiveExecutors,
    );
  }

  void autoCompleteNewTasks([List<String>? titles]) {
    eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
      await Future<void>.delayed(Duration.zero);
      if (titles != null) {
        final task = await taskService.get(e.taskId);
        if (task != null) titles.add(task.title);
      }
      try {
        await taskService.transition(e.taskId, TaskStatus.running, trigger: 'test');
        await taskService.transition(e.taskId, TaskStatus.review, trigger: 'test');
        await taskService.transition(e.taskId, TaskStatus.accepted, trigger: 'test');
      } on StateError {
        // Some tests deliberately move tasks before the queued listener runs.
      }
    });
  }

  Future<void> waitForRunStatus(String runId, WorkflowRunStatus expected) async {
    for (var i = 0; i < 200; i++) {
      final stored = await repository.getById(runId);
      if (stored?.status == expected) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final stored = await repository.getById(runId);
    fail('Expected workflow $runId to reach ${expected.name}, found ${stored?.status.name}');
  }

  void writeContextSnapshot(String runId, Map<String, dynamic> contextJson) {
    final contextDir = Directory(p.join(tempDir.path, 'workflows', 'runs', runId))..createSync(recursive: true);
    File(p.join(contextDir.path, 'context.json')).writeAsStringSync(jsonEncode(contextJson));
  }

  Future<WorkflowRun> insertRun({
    required String id,
    WorkflowDefinition? definition,
    WorkflowRunStatus status = WorkflowRunStatus.running,
    int? currentStepIndex,
    Map<String, String> variablesJson = const {},
    Map<String, dynamic> contextJson = const {},
    WorkflowExecutionCursor? executionCursor,
    WorkflowWorktreeBinding? workflowWorktree,
    String? errorMessage,
    bool writeContextFile = false,
  }) async {
    final now = DateTime.now();
    final resolvedDefinition = definition ?? makeDefinition();
    final run = WorkflowRun(
      id: id,
      definitionName: resolvedDefinition.name,
      status: status,
      startedAt: now,
      updatedAt: now,
      completedAt: status.terminal ? now : null,
      errorMessage: errorMessage,
      currentStepIndex: currentStepIndex ?? 0,
      variablesJson: variablesJson,
      definitionJson: resolvedDefinition.toJson(),
      contextJson: contextJson,
      executionCursor: executionCursor,
      workflowWorktree: workflowWorktree,
    );
    await repository.insert(run);
    if (writeContextFile) {
      writeContextSnapshot(run.id, run.contextJson);
    }
    return run;
  }
}

/// Resolves a run's queued step-task ids, gated on the creation event: the
/// executor does filesystem work before it creates a step task, so a fixed
/// number of event-loop pumps is not a bound. Construct before `start()`.
final class QueuedTaskGate {
  new(WorkflowServiceTestHarness harness) {
    _subscription = harness.eventBus
        .on<TaskStatusChangedEvent>()
        .where((event) => event.newStatus == TaskStatus.queued)
        .listen((event) async {
          final task = await harness.taskService.get(event.taskId);
          final runId = task?.workflowRunId;
          if (runId == null) return;
          (_taskIdsByRun[runId] ??= <String>[]).add(task!.id);
          _created.add(runId);
        });
  }

  final Map<String, List<String>> _taskIdsByRun = {};
  final StreamController<String> _created = StreamController<String>.broadcast();
  late final StreamSubscription<TaskStatusChangedEvent> _subscription;

  Future<List<String>> taskIdsForRun(String runId) async {
    final alreadyCreated = _taskIdsByRun[runId];
    if (alreadyCreated != null && alreadyCreated.isNotEmpty) return alreadyCreated;
    await _created.stream.firstWhere((createdRunId) => createdRunId == runId);
    return _taskIdsByRun[runId]!;
  }

  Future<void> dispose() async {
    await _subscription.cancel();
    await _created.close();
  }
}

/// A transactor that puts back every run of [runs] when its action throws, as a database rollback does.
final class RunRestoringTransactor implements ExecutionRepositoryTransactor {
  new(this.runs);

  final WorkflowRunRepository runs;

  @override
  Future<T> transaction<T>(FutureOr<T> Function() action) async {
    final before = await runs.list();
    try {
      return await action();
    } catch (_) {
      for (final run in before) {
        await runs.update(run);
      }
      rethrow;
    }
  }
}
