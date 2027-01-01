import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowLoop,
        WorkflowStepCompletedEvent,
        WorkflowRunStatusChangedEvent,
        WorkflowStep,
        WorkflowTaskType;
import 'package:test/test.dart';

import 'foreach_iteration_runner_test_support.dart';
import 'workflow_executor_test_support.dart';

void main() {
  final h = WorkflowExecutorHarness();
  setUp(() async {
    await h.setUp();
  });
  tearDown(h.tearDown);

  Future<FaultOnceSessionKvService> useFaultingKv() async {
    final oldKv = h.kvService;
    final faultingKv = FaultOnceSessionKvService(filePath: oldKv.filePath);
    h.kvService = faultingKv;
    h.executor = h.makeExecutor();
    await oldKv.dispose();
    return faultingKv;
  }

  for (final scope in ['foreach', 'parallel']) {
    test('an incompatible $scope checkpoint cannot replay settled work as a single step', () async {
      final kv = await useFaultingKv();
      final definition = h.makeDefinition(maxTokens: 100);
      final run = await h.insertRun(definition);
      var dispatches = 0;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        dispatches++;
        await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: 7);
        kv.failNextSessionRead = true;
      });
      addTearDown(sub.cancel);
      await h.executor.execute(run, definition, WorkflowContext());
      final stopped = (await h.repository.getById(run.id))!;
      expect(stopped.contextJson['_accounting.pendingTaskId'], isA<String>());
      final retry = stopped.copyWith(
        status: WorkflowRunStatus.running,
        currentStepIndex: 0,
        contextJson: {
          ...stopped.contextJson,
          '_accounting.pendingScope': scope,
          '_accounting.pendingTaskSucceeded': true,
        },
      );
      await h.repository.update(retry);
      await h.executor.execute(retry, definition, WorkflowContext.fromJson(retry.contextJson));
      final result = (await h.repository.getById(run.id))!;
      expect(dispatches, 1);
      expect(result.errorMessage, contains('incompatible $scope checkpoint'));
      expect(result.contextJson['_accounting.pendingTaskId'], stopped.contextJson['_accounting.pendingTaskId']);
    });
  }

  test('loop accounting recovery retains the cursor gap and blocks another capped iteration', () async {
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
      ],
      loops: const [
        WorkflowLoop(id: 'repeat', steps: ['work'], maxIterations: 3, exitGate: 'loop.repeat.iteration == 2'),
      ],
    );
    var dispatched = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      dispatched++;
      await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', reason: 'settled', tokenCount: null);
    });
    final run = await h.insertRun(definition);
    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(dispatched, 1);
    expect(finalRun?.totalTokens, 0);
    expect(finalRun?.tokenUsageComplete, isFalse);
    expect(finalRun?.status, WorkflowRunStatus.failed);
  });

  for (final scope in ['single', 'loop', 'parallel', 'foreach', 'nested']) {
    test('an uncapped $scope failure keeps known spend when the ledger read fails', () async {
      final kv = await useFaultingKv();
      final definition = h.makeDefinition(
        steps: [
          if (scope == 'foreach' || scope == 'nested')
            WorkflowStep(
              id: 'pair',
              name: 'Pair',
              taskType: WorkflowTaskType.foreach,
              mapOver: 'items',
              foreachSteps: [scope == 'nested' ? 'repeat' : 'work'],
            ),
          if (scope == 'nested') const WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
          WorkflowStep(id: 'work', name: 'Work', prompts: ['work'], parallel: scope == 'parallel'),
          if (scope == 'parallel') const WorkflowStep(id: 'other', name: 'Other', prompts: ['other'], parallel: true),
        ],
        loops: [
          if (scope == 'loop' || scope == 'nested')
            const WorkflowLoop(id: 'repeat', steps: ['work'], maxIterations: 2, exitGate: 'loop.repeat.iteration == 1'),
        ],
      );
      final run = await h.insertRun(definition);
      var retrying = false;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        final work = !retrying && await h.stepIdForTask(e.taskId) == 'work';
        await h.completeTaskWithOutcome(
          e.taskId,
          outcome: work ? 'failed' : 'succeeded',
          tokenCount: work
              ? 7
              : retrying
              ? 3
              : 0,
        );
        if (work) kv.failForSessionId = (await h.taskService.get(e.taskId))!.sessionId;
      });
      addTearDown(sub.cancel);
      await h.executor.execute(run, definition, h.itemsContext(['one']));
      final failed = (await h.repository.getById(run.id))!;
      expect(failed.status, WorkflowRunStatus.failed);
      expect(failed.tokenUsageComplete, isFalse);
      expect(failed.totalTokens, 7);
      if (scope == 'foreach' || scope == 'nested') {
        retrying = true;
        final retry = failed.copyWith(status: WorkflowRunStatus.running);
        await h.repository.update(retry);
        await h.executor.execute(
          retry,
          definition,
          WorkflowContext.fromJson(retry.contextJson),
          startCursor: retry.executionCursor,
        );
        final completed = (await h.repository.getById(run.id))!;
        expect(completed.status, WorkflowRunStatus.completed, reason: completed.errorMessage);
        expect(completed.totalTokens, 10);
        expect(completed.tokenUsageComplete, isFalse);
      }
    });
  }

  test('uncapped loop cancellation retains unavailable settled usage', () async {
    final definition = h.makeDefinition(
      steps: const [
        WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
      ],
      loops: const [
        WorkflowLoop(id: 'repeat', steps: ['work'], maxIterations: 2, exitGate: 'loop.repeat.iteration == 2'),
      ],
    );
    var cancelled = false;
    var dispatched = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      dispatched++;
      await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: null);
      cancelled = true;
    });
    addTearDown(sub.cancel);

    final run = await h.insertRun(definition);
    await h.executor.execute(run, definition, WorkflowContext(), isCancelled: () => cancelled);

    final stopped = (await h.repository.getById(run.id))!;
    expect(dispatched, 1);
    expect(stopped.totalTokens, 0);
    expect(stopped.tokenUsageComplete, isFalse, reason: 'cancellation cannot turn a settled gap into exact usage');
    expect((stopped.contextJson['data'] as Map<String, dynamic>)['work.tokenCount'], isNull);
  });

  test('uncapped nested loop cancellation retains unavailable settled usage', () async {
    final definition = h.makeDefinition(
      steps: const [
        WorkflowStep(
          id: 'map-step',
          name: 'Map Step',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['repeat'],
        ),
        WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
        WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
      ],
      loops: const [
        WorkflowLoop(id: 'repeat', steps: ['work'], maxIterations: 3, exitGate: 'loop.repeat.iteration == 3'),
      ],
    );
    var cancelled = false;
    var dispatched = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      dispatched++;
      await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: dispatched == 1 ? 9 : null);
      cancelled = dispatched == 2;
    });
    addTearDown(sub.cancel);

    final run = await h.insertRun(definition);
    await h.executor.execute(run, definition, h.itemsContext(['one']), isCancelled: () => cancelled);

    final stopped = (await h.repository.getById(run.id))!;
    expect(dispatched, 2);
    expect((stopped.contextJson['data'] as Map<String, dynamic>)['_loop.repeat.foreach.map-step[0].tokens'], 9);
    expect(stopped.tokenUsageComplete, isFalse, reason: 'nested cancellation cannot make settled usage exact');
  });

  test('foreach accounting recovery retains an unavailable child and known lower bound', () async {
    final definition = h.foreachStepDefinition();
    final result = await h.executeQueuedTasks(
      definition,
      h.itemsContext(['first', 'second']),
      completer: (id, count) => h.completeTaskWithOutcome(id, outcome: 'succeeded', tokenCount: count == 1 ? null : 7),
    );

    final data = result.finalRun?.contextJson['data'] as Map<String, dynamic>?;
    expect(result.taskCount, 2);
    expect(data?['process[0].tokenCount'], isNull);
    expect(data?['process[1].tokenCount'], 7);
    expect(data?['map-step.tokenCount'], isNull);
    expect(result.finalRun?.totalTokens, 7);
    expect(result.finalRun?.tokenUsageComplete, isFalse);
  });

  test('parallel accounting recovery stops capped dispatch while settled siblings count once', () async {
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(id: 'left', name: 'Left', prompts: ['left'], parallel: true),
        WorkflowStep(id: 'right', name: 'Right', prompts: ['right'], parallel: true),
        WorkflowStep(id: 'after', name: 'After', prompts: ['after']),
      ],
    );
    final queued = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task == null) return;
      queued.add(task.title);
      await h.completeTaskWithOutcome(
        e.taskId,
        outcome: 'succeeded',
        reason: 'settled',
        tokenCount: task.title.contains('Left') ? null : 11,
      );
    });

    final run = await h.insertRun(definition);
    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(queued, hasLength(2), reason: 'both already-dispatched parallel siblings settle, dependent does not start');
    expect(finalRun?.totalTokens, 11);
    expect(finalRun?.tokenUsageComplete, isFalse);
    expect(finalRun?.status, WorkflowRunStatus.failed);
  });

  test('loop accounting recovery rechecks a settled task after a transient read fault', () async {
    final faultingKv = await useFaultingKv();
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
      ],
      loops: const [
        WorkflowLoop(id: 'repeat', steps: ['work'], maxIterations: 2, exitGate: 'loop.repeat.iteration == 2'),
      ],
    );
    final run = await h.insertRun(definition);
    var dispatchCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      dispatchCount++;
      await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: dispatchCount == 1 ? 9 : 5);
      if (dispatchCount == 1) faultingKv.failNextSessionRead = true;
    });
    addTearDown(sub.cancel);

    await h.executor.execute(run, definition, WorkflowContext());
    final stopped = (await h.repository.getById(run.id))!;
    expect(stopped.status, WorkflowRunStatus.failed);
    expect(stopped.totalTokens, 0);
    expect(dispatchCount, 1);
    expect(stopped.executionCursor?.stepId, '');

    final retry = stopped.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(retry);
    await h.executor.execute(retry, definition, WorkflowContext.fromJson(retry.contextJson));
    final completed = (await h.repository.getById(run.id))!;
    expect(dispatchCount, 2, reason: 'the settled first iteration is not dispatched again');
    expect(completed.totalTokens, 14);
    expect(completed.tokenUsageComplete, isTrue);
  });

  test('parallel accounting recovery rechecks one member and counts its settled sibling once', () async {
    final faultingKv = await useFaultingKv();
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(id: 'left', name: 'Left', prompts: ['left'], parallel: true),
        WorkflowStep(id: 'right', name: 'Right', prompts: ['right'], parallel: true),
        WorkflowStep(id: 'after', name: 'After', prompts: ['after']),
      ],
    );
    final run = await h.insertRun(definition);
    final queued = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task == null) return;
      queued.add(task.title);
      await h.completeTaskWithOutcome(
        e.taskId,
        outcome: 'succeeded',
        tokenCount: task.title.contains('Left') ? 9 : (task.title.contains('Right') ? 11 : 5),
      );
      if (task.title.contains('Left')) {
        faultingKv.failForSessionId = (await h.taskService.get(e.taskId))!.sessionId;
      }
    });
    addTearDown(sub.cancel);

    await h.executor.execute(run, definition, WorkflowContext());
    final stopped = (await h.repository.getById(run.id))!;
    expect(stopped.status, WorkflowRunStatus.failed);
    expect(stopped.totalTokens, 11);
    expect(queued, hasLength(2));

    final retry = stopped.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(retry);
    await h.executor.execute(retry, definition, WorkflowContext.fromJson(retry.contextJson));
    final completed = (await h.repository.getById(run.id))!;
    expect(queued, hasLength(3), reason: 'retry creates only the dependent task');
    expect(completed.totalTokens, 25);
    expect(completed.tokenUsageComplete, isTrue);
  });

  test('resume mid-group reconciles a settled member’s usage before dispatching its sibling', () async {
    final faultingKv = await useFaultingKv();
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(id: 'left', name: 'Left', prompts: ['left'], parallel: true),
        WorkflowStep(id: 'right', name: 'Right', prompts: ['right'], parallel: true),
        WorkflowStep(id: 'after', name: 'After', prompts: ['after']),
      ],
    );
    final run = await h.insertRun(definition);
    final queued = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued);
    final firstTasks = queued.take(2).toList();
    final execution = h.executor.execute(run, definition, WorkflowContext());
    final ids = <String, String>{};
    for (final event in await firstTasks) {
      final title = (await h.taskService.get(event.taskId))!.title;
      ids[definition.steps.singleWhere((step) => title.contains(step.name)).id] = event.taskId;
    }
    await h.completeTaskWithOutcome(ids['left']!, outcome: 'succeeded', tokenCount: 9);
    faultingKv.failForSessionId = (await h.taskService.get(ids['left']!))!.sessionId;
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while ((await h.repository.getById(run.id))!.tokenUsageComplete && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final checkpoint = (await h.repository.getById(run.id))!;
    await h.repository.update(checkpoint.copyWith(status: WorkflowRunStatus.paused, updatedAt: DateTime.now()));
    h.eventBus.fire(
      WorkflowRunStatusChangedEvent(
        runId: run.id,
        definitionName: run.definitionName,
        oldStatus: WorkflowRunStatus.running,
        newStatus: WorkflowRunStatus.paused,
        timestamp: DateTime.now(),
      ),
    );
    await execution;
    expect(checkpoint.tokenUsageComplete, isFalse);
    expect(checkpoint.totalTokens, 0);

    final resumed = checkpoint.copyWith(status: WorkflowRunStatus.running, updatedAt: DateTime.now());
    await h.repository.update(resumed);
    final dispatched = <String>[];
    final sub = queued.listen((event) async {
      final title = (await h.taskService.get(event.taskId))!.title;
      final id = definition.steps.singleWhere((step) => title.contains(step.name)).id;
      dispatched.add(id);
      await h.completeTaskWithOutcome(event.taskId, outcome: 'succeeded', tokenCount: id == 'right' ? 11 : 5);
    });
    addTearDown(sub.cancel);
    final context = WorkflowContext.fromJson(resumed.contextJson);
    await h.makeExecutor().execute(resumed, definition, context, startFromStepIndex: resumed.currentStepIndex);
    final completed = (await h.repository.getById(run.id))!;
    expect(completed.status, WorkflowRunStatus.completed, reason: completed.errorMessage);
    expect(dispatched, ['right', 'after']);
    expect(context['left.tokenCount'], 9);
    expect(completed.totalTokens, 25);
    expect(completed.tokenUsageComplete, isTrue);
  });

  test('a nested sibling checkpoints its settled body step when another item loses usage', () async {
    final faultingKv = await useFaultingKv();
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(
          id: 'map-step',
          name: 'Map Step',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['repeat'],
          maxParallel: 2,
        ),
        WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
        WorkflowStep(id: 'start', name: 'Start', prompts: ['start']),
        WorkflowStep(id: 'finish', name: 'Finish', prompts: ['finish']),
      ],
      loops: const [
        WorkflowLoop(
          id: 'repeat',
          steps: ['start', 'finish'],
          maxIterations: 2,
          exitGate: 'loop.repeat.iteration == 1',
        ),
      ],
    );
    final run = await h.insertRun(definition);
    final queued = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued);
    final initial = queued.take(2).toList();
    final executing = h.executor.execute(run, definition, h.itemsContext(['one', 'two']));
    final pair = await initial;
    final interrupted = h.eventBus.on<WorkflowStepCompletedEvent>().firstWhere((e) => e.taskId == pair.first.taskId);
    await h.completeTaskWithOutcome(pair.first.taskId, finalStatus: TaskStatus.cancelled, tokenCount: 7);
    faultingKv.failNextSessionRead = true;
    await interrupted;
    await h.completeTaskWithOutcome(pair.last.taskId, outcome: 'succeeded', tokenCount: 5);
    await executing;
    final stopped = (await h.repository.getById(run.id))!;
    expect(stopped.status, WorkflowRunStatus.failed);
    expect(stopped.executionCursor?.completedIndices, isEmpty);
    expect(stopped.totalTokens, 5);
    final retry = stopped.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(retry);
    final replayed = <String?>[];
    final sub = queued.listen((event) async {
      replayed.add(await h.stepIdForTask(event.taskId));
      await h.completeTaskWithOutcome(event.taskId, outcome: 'succeeded', tokenCount: 3);
    });
    addTearDown(sub.cancel);
    await h.executor.execute(
      retry,
      definition,
      WorkflowContext.fromJson(retry.contextJson),
      startCursor: retry.executionCursor,
    );
    final completed = (await h.repository.getById(run.id))!;
    expect(replayed, unorderedEquals(['start', 'finish', 'finish']));
    expect(completed.status, WorkflowRunStatus.completed, reason: completed.errorMessage);
    expect(completed.totalTokens, 21);
  });

  for (final cap in [10, 11]) {
    test('nested cancellation recovers usage at the interrupted body step with cap $cap', () async {
      final faultingKv = await useFaultingKv();
      final definition = h.makeDefinition(
        maxTokens: cap,
        steps: const [
          WorkflowStep(
            id: 'map-step',
            name: 'Map Step',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            foreachSteps: ['repeat'],
          ),
          WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
          WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
        ],
        loops: const [
          WorkflowLoop(id: 'repeat', steps: ['work'], maxIterations: 3, exitGate: 'loop.repeat.iteration == 2'),
        ],
      );
      final run = await h.insertRun(definition);
      var dispatches = 0;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        dispatches++;
        final cancelled = dispatches == 2;
        await h.completeTaskWithOutcome(
          e.taskId,
          outcome: 'succeeded',
          finalStatus: cancelled ? TaskStatus.cancelled : TaskStatus.accepted,
          tokenCount: switch (dispatches) {
            1 => 3,
            2 => 5,
            _ => 2,
          },
        );
        if (cancelled) faultingKv.failNextSessionRead = true;
      });
      addTearDown(sub.cancel);

      await h.executor.execute(run, definition, h.itemsContext(['one']));
      final stopped = (await h.repository.getById(run.id))!;
      expect(stopped.status, WorkflowRunStatus.failed);
      expect(dispatches, 2);
      expect(stopped.totalTokens, 3);
      expect(stopped.tokenUsageComplete, isFalse);
      final data = stopped.contextJson['data'] as Map;
      expect(data['_loop.repeat.foreach.map-step[0].stepId'], 'work');
      expect(data['_loop.repeat.foreach.map-step[0].iteration'], 2);

      final retry = stopped.copyWith(status: WorkflowRunStatus.running);
      await h.repository.update(retry);
      await h.executor.execute(
        retry,
        definition,
        WorkflowContext.fromJson(retry.contextJson),
        startCursor: retry.executionCursor,
      );
      final completed = (await h.repository.getById(run.id))!;
      expect(
        completed.status,
        cap == 10 ? WorkflowRunStatus.failed : WorkflowRunStatus.completed,
        reason: completed.errorMessage,
      );
      if (cap == 10) expect(completed.errorMessage, contains('budget exhausted'));
      expect(dispatches, 3);
      expect(completed.totalTokens, 10);
      expect(completed.tokenUsageComplete, isTrue);
      expect((completed.contextJson['data'] as Map)['repeat[0].tokenCount'], 10);
    });
  }

  for (final cap in [28, 30]) {
    test(
      'a cancellation drains its sibling and retries only interrupted and pending foreach items with cap $cap',
      () async {
        final faultingKv = await useFaultingKv();
        final definition = h.makeDefinition(
          maxTokens: cap,
          steps: const [
            WorkflowStep(
              id: 'map-step',
              name: 'Map Step',
              taskType: WorkflowTaskType.foreach,
              mapOver: 'items',
              foreachSteps: ['process'],
              maxParallel: 2,
            ),
            WorkflowStep(id: 'process', name: 'Process', prompts: ['process']),
          ],
        );
        final run = await h.insertRun(definition);
        var dispatches = 0;
        final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
          e,
        ) async {
          await Future<void>.delayed(Duration.zero);
          final index = ++dispatches;
          await h.completeTaskWithOutcome(
            e.taskId,
            outcome: 'succeeded',
            finalStatus: index == 1 ? TaskStatus.cancelled : TaskStatus.accepted,
            tokenCount: switch (index) {
              1 => 9,
              2 => 11,
              _ => 4,
            },
          );
          if (index == 1) faultingKv.failForSessionId = (await h.taskService.get(e.taskId))!.sessionId;
        });
        addTearDown(sub.cancel);

        await h.executor.execute(run, definition, h.itemsContext(['one', 'two', 'three']));
        final stopped = (await h.repository.getById(run.id))!;
        expect(stopped.status, WorkflowRunStatus.failed);
        expect(dispatches, 2);
        expect(stopped.totalTokens, 11);
        expect(stopped.executionCursor?.completedIndices, [1]);

        final retry = stopped.copyWith(status: WorkflowRunStatus.running);
        await h.repository.update(retry);
        await h.executor.execute(
          retry,
          definition,
          WorkflowContext.fromJson(retry.contextJson),
          startCursor: retry.executionCursor,
        );
        final completed = (await h.repository.getById(run.id))!;
        expect(
          completed.status,
          cap == 28 ? WorkflowRunStatus.failed : WorkflowRunStatus.completed,
          reason: completed.errorMessage,
        );
        if (cap == 28) expect(completed.errorMessage, contains('budget exhausted'));
        expect(dispatches, 4);
        expect(completed.totalTokens, 28);
        expect(completed.tokenUsageComplete, isTrue);
      },
    );
  }

  for (final nested in [false, true]) {
    test('foreach accounting recovery rechecks a settled child without replaying it (nested: $nested)', () async {
      final faultingKv = await useFaultingKv();
      final definition = h.makeDefinition(
        maxTokens: 100,
        steps: [
          WorkflowStep(
            id: 'map-step',
            name: 'Map Step',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            foreachSteps: [nested ? 'repeat' : 'process'],
          ),
          if (nested) const WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
          const WorkflowStep(id: 'process', name: 'Process', prompts: ['process']),
        ],
        loops: [
          if (nested)
            const WorkflowLoop(
              id: 'repeat',
              steps: ['process'],
              maxIterations: 2,
              exitGate: 'process.status == accepted && process.tokenCount == 9',
            ),
        ],
      );
      final run = await h.insertRun(definition);
      var dispatchCount = 0;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        dispatchCount++;
        await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: 9);
        if (dispatchCount == 1) faultingKv.failNextSessionRead = true;
      });
      addTearDown(sub.cancel);

      final context = h.itemsContext(['one']);
      await h.executor.execute(run, definition, context);
      final stopped = (await h.repository.getById(run.id))!;
      expect(stopped.status, WorkflowRunStatus.failed);
      expect(dispatchCount, 1);
      expect(stopped.totalTokens, 0);
      expect(stopped.contextJson['_accounting.foreachCommittedTokens'], 0);

      final retry = stopped.copyWith(status: WorkflowRunStatus.running);
      await h.repository.update(retry);
      await h.executor.execute(retry, definition, WorkflowContext.fromJson(retry.contextJson));
      final completed = (await h.repository.getById(run.id))!;
      expect(dispatchCount, 1, reason: 'the settled child cannot be dispatched twice');
      expect(completed.status, WorkflowRunStatus.completed, reason: completed.errorMessage);
      expect(completed.totalTokens, 9);
      expect(completed.tokenUsageComplete, isTrue);
    });
  }

  test('foreach accounting recovery retains in-flight sibling usage once', () async {
    final faultingKv = await useFaultingKv();
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(
          id: 'map-step',
          name: 'Map Step',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['process'],
          maxParallel: 2,
        ),
        WorkflowStep(id: 'process', name: 'Process', prompts: ['process']),
      ],
    );
    final run = await h.insertRun(definition);
    var dispatchCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      dispatchCount++;
      final first = dispatchCount == 1;
      await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: first ? 9 : 11);
      if (first) faultingKv.failForSessionId = (await h.taskService.get(e.taskId))!.sessionId;
    });
    addTearDown(sub.cancel);

    await h.executor.execute(run, definition, h.itemsContext(['one', 'two', 'three']));
    final stopped = (await h.repository.getById(run.id))!;
    expect(stopped.status, WorkflowRunStatus.failed);
    expect(stopped.totalTokens, 11);
    expect(dispatchCount, 2, reason: 'the pending third item cannot start before accounting is verified');
    expect(stopped.contextJson['_accounting.baseComplete'], isTrue);

    final retry = stopped.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(retry);
    await h.executor.execute(retry, definition, WorkflowContext.fromJson(retry.contextJson));
    final completed = (await h.repository.getById(run.id))!;
    expect(dispatchCount, 3, reason: 'retry dispatches only the previously unstarted third item');
    final completedData = completed.contextJson['data'] as Map<String, dynamic>;
    expect(completedData['process[0].tokenCount'], isA<int>());
    expect(completedData['process[1].tokenCount'], isA<int>());
    expect(
      completedData.entries
          .where((entry) => entry.key.contains('[') && entry.key.endsWith('.tokenCount') && entry.value == null)
          .map((entry) => entry.key),
      isEmpty,
    );
    expect(completed.status, WorkflowRunStatus.completed);
    expect(completed.totalTokens, 31);
    expect(completed.tokenUsageComplete, isTrue);
  });
}
