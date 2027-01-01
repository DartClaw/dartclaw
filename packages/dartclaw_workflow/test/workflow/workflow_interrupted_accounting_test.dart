import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

enum _Usage { missing, readFault, exhausted, measured, uncapped }

void main() {
  final h = WorkflowExecutorHarness();
  late FaultOnceSessionKvService kv;
  setUp(() async {
    await h.setUp();
    final oldKv = h.kvService;
    kv = FaultOnceSessionKvService(filePath: oldKv.filePath);
    h.kvService = kv;
    h.executor = h.makeExecutor();
    await oldKv.dispose();
  });
  tearDown(h.tearDown);

  WorkflowService makeService() {
    final service = WorkflowService(
      repository: h.repository,
      taskService: h.taskService,
      messageService: h.messageService,
      persistencePorts: WorkflowPersistencePorts(
        taskRepository: h.taskRepository,
        agentExecutionRepository: h.agentExecutionRepository,
        workflowStepExecutionRepository: h.workflowStepExecutionRepository,
        executionRepositoryTransactor: h.executionRepositoryTransactor,
      ),
      eventBus: h.eventBus,
      kvService: kv,
      dataDir: h.tempDir.path,
    );
    addTearDown(service.dispose);
    return service;
  }

  Future<WorkflowRun> retryThroughService(String id) async {
    final service = makeService();
    final finished = h.eventBus.on<WorkflowRunStatusChangedEvent>().firstWhere((e) => e.newStatus.terminal);
    await service.retry(id);
    await finished;
    return (await h.repository.getById(id))!;
  }

  // ADR-022 §0.33 and Workflow architecture §7.5. Recovering a receipt is separate from completing the work.
  for (final (scope, outcome) in [
    for (final scope in ['single', 'loop'])
      for (final outcome in ['failed', 'needsInput']) (scope, outcome),
    ('loop', 'cancelled'),
    ('nested', 'cancelled'),
  ]) {
    test('$scope retry after a usage fault repeats the $outcome step before its dependent', () async {
      final gated = outcome == 'cancelled';
      final nested = scope == 'nested';
      final definition = h.makeDefinition(
        maxTokens: 100,
        steps: [
          if (nested) ...const [
            WorkflowStep(
              id: 'pair',
              name: 'Pair',
              taskType: WorkflowTaskType.foreach,
              mapOver: 'items',
              foreachSteps: ['repeat'],
            ),
            WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
          ],
          if (gated) const WorkflowStep(id: 'prepare', name: 'Prepare', prompts: ['prepare']),
          const WorkflowStep(id: 'review', name: 'Review', prompts: ['review']),
          const WorkflowStep(id: 'publish', name: 'Publish', prompts: ['publish']),
        ],
        loops: [
          if (scope != 'single')
            WorkflowLoop(
              id: 'repeat',
              steps: [if (gated) 'prepare', 'review'],
              maxIterations: 2,
              entryGate: gated ? 'prepare.tokenCount == null' : null,
              exitGate: 'loop.repeat.iteration == 1',
            ),
        ],
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final order = <String?>[];
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        final id = await h.stepIdForTask(e.taskId);
        final interrupted = id == 'review' && !order.contains('review');
        order.add(id);
        await h.completeTaskWithOutcome(
          e.taskId,
          outcome: interrupted && !gated ? outcome : 'succeeded',
          finalStatus: interrupted && gated ? TaskStatus.cancelled : TaskStatus.accepted,
          tokenCount: 5,
        );
        if (interrupted) kv.failNextSessionRead = true;
      });
      addTearDown(sub.cancel);
      await h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A']);
      final stopped = (await h.repository.getById(run.id))!;
      expect(stopped.status, WorkflowRunStatus.failed, reason: stopped.errorMessage);
      expect(order, [if (gated) 'prepare', 'review']);
      final after = await retryThroughService(run.id);
      expect(order, [if (gated) 'prepare', 'review', 'review', 'publish'], reason: after.errorMessage);
      expect(after.status, WorkflowRunStatus.completed, reason: after.errorMessage);
      expect(after.totalTokens, gated ? 20 : 15);
    });
  }

  test('parallel receipt recovery clears the obsolete errors for both successful members', () async {
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(id: 'left', name: 'Left', prompts: ['left'], parallel: true),
        WorkflowStep(id: 'right', name: 'Right', prompts: ['right'], parallel: true),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final queued = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued);
    final pair = queued.take(2).toList();
    final executing = h.executor.execute(run, definition, WorkflowContext());
    for (final event in await pair) {
      await h.completeTaskWithOutcome(event.taskId, outcome: 'succeeded', tokenCount: 7);
      kv.failNextSessionRead = true;
      while (kv.failNextSessionRead) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    await executing;
    final stopped = (await h.repository.getById(run.id))!;
    expect(stopped.status, WorkflowRunStatus.failed);
    final before = WorkflowContext.fromJson(stopped.contextJson);
    for (final id in ['left', 'right']) {
      expect(before['$id.error'], contains('accounting unavailable'));
      expect(before['step.$id.outcome.reason'], contains('accounting unavailable'));
    }
    final after = await retryThroughService(run.id);
    expect(after.status, WorkflowRunStatus.completed, reason: after.errorMessage);
    expect(after.totalTokens, 14);
    final context = WorkflowContext.fromJson(after.contextJson);
    for (final id in ['left', 'right']) {
      expect(context['step.$id.outcome'], 'succeeded');
      expect(context['$id.tokenCount'], 7);
      expect(context['$id.error'], isNull);
      expect(context['step.$id.outcome.reason'], isNull);
    }
  });

  for (final scope in ['single', 'loop', 'parallel', 'foreach']) {
    for (final usage in _Usage.values) {
      test('$scope cancelled task with ${usage.name} usage preserves the budget and retry position', () async {
        final readFault = usage == _Usage.readFault || usage == _Usage.exhausted;
        final cap = switch (usage) {
          _Usage.uncapped => null,
          _Usage.exhausted => 5,
          _ => 100,
        };
        final definition = scope == 'foreach'
            ? WorkflowDefinitionParser()
                  .parse('''
name: pair
description: One interrupted child
steps:
  - id: pair
    name: Pair
    type: foreach
    map_over: items
    outputs: { results: { format: json } }
    steps:
      - id: work
        name: Work
        prompt: work
''')
                  .copyWith(maxTokens: cap)
            : h.makeDefinition(
                maxTokens: cap,
                steps: [
                  WorkflowStep(id: 'work', name: 'Work', prompts: ['work'], parallel: scope == 'parallel'),
                  if (scope == 'parallel')
                    const WorkflowStep(id: 'other', name: 'Other', prompts: ['other'], parallel: true),
                ],
                loops: [
                  if (scope == 'loop')
                    const WorkflowLoop(
                      id: 'repeat',
                      steps: ['work'],
                      maxIterations: 3,
                      exitGate: 'loop.repeat.iteration == 1',
                    ),
                ],
              );
        final run = h.makeRun(definition);
        await h.repository.insert(run);
        final events = <WorkflowStepCompletedEvent>[];
        final steps = h.eventBus.on<WorkflowStepCompletedEvent>().where((e) => e.stepId == 'work').listen(events.add);
        addTearDown(steps.cancel);
        var attempts = 0;
        var siblings = 0;
        final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
          e,
        ) async {
          await Future<void>.delayed(Duration.zero);
          final task = (await h.taskService.get(e.taskId))!;
          if (task.title.contains('Other')) {
            siblings++;
            await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: 0);
          } else if (++attempts == 1) {
            await h.completeTaskWithOutcome(
              e.taskId,
              finalStatus: TaskStatus.cancelled,
              tokenCount: usage == _Usage.measured || readFault ? 5 : null,
            );
            if (readFault) kv.failForSessionId = (await h.taskService.get(e.taskId))!.sessionId;
          } else {
            await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: 5);
          }
        });
        addTearDown(sub.cancel);
        await h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A']);
        final stopped = (await h.repository.getById(run.id))!;
        expect(attempts, 1);
        final retry = stopped.copyWith(status: WorkflowRunStatus.running);
        await h.repository.update(retry);
        await h.executor.execute(
          retry,
          definition,
          WorkflowContext.fromJson(retry.contextJson),
          startFromStepIndex: retry.currentStepIndex,
          startCursor: retry.executionCursor,
        );
        final after = (await h.repository.getById(run.id))!;
        expect(siblings, scope == 'parallel' ? 1 : 0);
        if (scope == 'parallel') expect((after.contextJson['data'] as Map)['other.tokenCount'], 0);
        if (usage == _Usage.exhausted) {
          expect(attempts, 1);
          expect(after.status, WorkflowRunStatus.failed);
          expect(after.totalTokens, 5);
          expect(after.errorMessage, contains('budget exceeded'));
        } else if (usage == _Usage.missing) {
          expect(attempts, 1, reason: 'retry needs a complete receipt before another dispatch');
          expect(after.status, WorkflowRunStatus.failed);
        } else {
          expect(attempts, 2, reason: after.errorMessage);
          expect(after.status, WorkflowRunStatus.completed, reason: after.errorMessage);
          if (usage == _Usage.readFault) {
            expect(after.totalTokens, 10);
            expect(events.last.tokenCount, 5);
            if (scope == 'foreach') expect((after.contextJson['data'] as Map)['step.work[0].outcome.reason'], isNull);
          }
        }
        expect(events.first.outcome, 'cancelled');
        expect(events.first.tokenCount, usage == _Usage.measured ? 5 : null);
        final blocked = usage == _Usage.missing || readFault;
        if (blocked) {
          expect(stopped.tokenUsageComplete, isFalse);
          expect(stopped.errorMessage, contains('accounting unavailable'));
        }
        expect(
          stopped.status,
          blocked ? WorkflowRunStatus.failed : WorkflowRunStatus.paused,
          reason: stopped.errorMessage,
        );
      });
    }
  }

  for (final cap in [8, 16]) {
    test('foreach resumes a child receipt saved before the join with cap $cap', () async {
      final definition = h.makeDefinition(
        maxTokens: cap,
        steps: const [
          WorkflowStep(
            id: 'pair',
            name: 'Pair',
            taskType: WorkflowTaskType.foreach,
            maxParallel: 2,
            mapOver: 'items',
            foreachSteps: ['work'],
          ),
          WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
        ],
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final queued = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued);
      final firstTasks = queued.take(2).toList();
      final execution = h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A', 'B', 'C']);
      final tasks = await firstTasks;
      final sibling = queued.first;
      await h.completeTaskWithOutcome(tasks.first.taskId, outcome: 'succeeded', tokenCount: 3);
      final active = await sibling;
      final settled = h.eventBus.on<WorkflowStepCompletedEvent>().firstWhere((e) => e.taskId == tasks.last.taskId);
      await h.completeTaskWithOutcome(tasks.last.taskId, outcome: 'succeeded', tokenCount: 5);
      kv.failNextSessionRead = true;
      await settled;
      final checkpoint = (await h.repository.getById(run.id))!;
      // Restore only the last durable checkpoint, as if the executor had stopped while draining the sibling.
      await h.completeTaskWithOutcome(active.taskId, outcome: 'succeeded', tokenCount: 7);
      await execution;
      await h.repository.update(checkpoint.copyWith(status: WorkflowRunStatus.paused));
      final service = makeService();
      var dispatches = 0;
      final sub = queued.listen((event) async {
        dispatches++;
        await h.completeTaskWithOutcome(event.taskId, outcome: 'succeeded', tokenCount: 7);
      });
      addTearDown(sub.cancel);
      final finished = h.eventBus.on<WorkflowRunStatusChangedEvent>().firstWhere((e) => e.newStatus.terminal);
      await service.resume(run.id);
      await finished;
      final after = (await h.repository.getById(run.id))!;
      expect(after.totalTokens, cap == 8 ? 8 : 15, reason: after.errorMessage);
      expect((after.contextJson['data'] as Map)['step.work[1].outcome.reason'], isNull);
      expect(after.tokenUsageComplete, isTrue);
      expect(dispatches, cap == 8 ? 0 : 1);
      expect(
        after.status,
        cap == 8 ? WorkflowRunStatus.failed : WorkflowRunStatus.completed,
        reason: after.errorMessage,
      );
      if (cap == 8) expect(after.errorMessage, contains('budget exceeded'));
    });
  }

  for (final nested in [false, true]) {
    for (final readFault in [false, true]) {
      test(
        'an ordinary foreach failure charges each retry once with read fault $readFault (nested: $nested)',
        () async {
          final definition = h.makeDefinition(
            maxTokens: 15,
            steps: [
              WorkflowStep(
                id: 'pair',
                name: 'Pair',
                taskType: WorkflowTaskType.foreach,
                mapOver: 'items',
                foreachSteps: [nested ? 'repeat' : 'work'],
              ),
              if (nested) const WorkflowStep(id: 'repeat', name: 'Repeat', taskType: WorkflowTaskType.loop),
              const WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
            ],
            loops: [
              if (nested)
                const WorkflowLoop(
                  id: 'repeat',
                  steps: ['work'],
                  maxIterations: 2,
                  exitGate: 'work.status == accepted',
                ),
            ],
          );
          final run = h.makeRun(definition);
          await h.repository.insert(run);
          var attempts = 0;
          final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
            e,
          ) async {
            await Future<void>.delayed(Duration.zero);
            final first = ++attempts == 1;
            await h.completeTaskWithOutcome(
              e.taskId,
              outcome: first ? 'failed' : 'succeeded',
              tokenCount: first ? 5 : 7,
            );
            if (!first && readFault) kv.failNextSessionRead = true;
          });
          addTearDown(sub.cancel);
          await h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A']);
          var stopped = (await h.repository.getById(run.id))!;
          expect(stopped.totalTokens, 5);
          for (var i = 0; i < (readFault ? 2 : 1); i++) {
            expect(stopped.status, WorkflowRunStatus.failed);
            final retry = stopped.copyWith(status: WorkflowRunStatus.running);
            await h.repository.update(retry);
            await h.executor.execute(
              retry,
              definition,
              WorkflowContext.fromJson(retry.contextJson),
              startCursor: retry.executionCursor,
            );
            stopped = (await h.repository.getById(run.id))!;
          }
          expect(attempts, 2);
          expect(stopped.totalTokens, 12, reason: stopped.errorMessage);
          expect(stopped.status, WorkflowRunStatus.completed, reason: stopped.errorMessage);
          expect(stopped.tokenUsageComplete, isTrue);
        },
      );
    }
  }
  for (final status in [TaskStatus.cancelled, TaskStatus.failed]) {
    test('a foreach retry reconciles both ${status.name} and successful in-flight receipts', () async {
      final definition = h.makeDefinition(
        maxTokens: 100,
        steps: const [
          WorkflowStep(
            id: 'pair',
            name: 'Pair',
            taskType: WorkflowTaskType.foreach,
            maxParallel: 2,
            mapOver: 'items',
            foreachSteps: ['work'],
          ),
          WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
        ],
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final queued = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued);
      final tasks = queued.take(2).toList();
      final execution = h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A', 'B']);
      final ids = await tasks;
      for (final (index, event) in ids.indexed) {
        final settled = h.eventBus.on<WorkflowStepCompletedEvent>().firstWhere((e) => e.taskId == event.taskId);
        await h.completeTaskWithOutcome(
          event.taskId,
          outcome: 'succeeded',
          finalStatus: index == 0 ? status : TaskStatus.accepted,
          tokenCount: 5,
        );
        kv.failNextSessionRead = true;
        await settled;
      }
      await execution;
      final stopped = (await h.repository.getById(run.id))!;
      expect(stopped.status, WorkflowRunStatus.failed);
      final retry = stopped.copyWith(status: WorkflowRunStatus.running);
      await h.repository.update(retry);
      var attempts = 0;
      final sub = queued.listen((event) async {
        attempts++;
        await h.completeTaskWithOutcome(event.taskId, outcome: 'succeeded', tokenCount: 7);
      });
      addTearDown(sub.cancel);
      await h.executor.execute(
        retry,
        definition,
        WorkflowContext.fromJson(retry.contextJson),
        startCursor: retry.executionCursor,
      );
      final after = (await h.repository.getById(run.id))!;
      expect(after.status, WorkflowRunStatus.completed, reason: after.errorMessage);
      expect(attempts, 1);
      expect(after.totalTokens, 17);
    });
  }

  test('continuing after a failed foreach retry charges only the new attempt', () async {
    final definition = h.makeDefinition(
      maxTokens: 100,
      steps: const [
        WorkflowStep(
          id: 'pair',
          name: 'Pair',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['work'],
          onFailure: OnFailurePolicy.continueWorkflow,
        ),
        WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    var attempts = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      if (++attempts == 1) {
        await h.completeTaskWithOutcome(e.taskId, finalStatus: TaskStatus.cancelled, tokenCount: 5);
        kv.failNextSessionRead = true;
      } else {
        await h.completeTaskWithOutcome(e.taskId, outcome: 'failed', tokenCount: 7);
      }
    });
    addTearDown(sub.cancel);
    await h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A']);
    final stopped = (await h.repository.getById(run.id))!;
    expect(stopped.status, WorkflowRunStatus.failed);
    final retry = stopped.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(retry);
    await h.executor.execute(
      retry,
      definition,
      WorkflowContext.fromJson(retry.contextJson),
      startCursor: retry.executionCursor,
    );
    final after = (await h.repository.getById(run.id))!;
    expect(attempts, 2);
    expect(after.status, WorkflowRunStatus.completed, reason: after.errorMessage);
    expect(after.totalTokens, 12);
    expect(after.contextJson, isNot(contains('_accounting.foreachCommittedTokens')));
  });
}
