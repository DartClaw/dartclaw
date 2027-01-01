import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTurnTraceService, RecordingReviewFeedbackRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRunRepository;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'task_executor_test_support.dart';
import '../execution_coordinator_test_support.dart';

void main() {
  late FakeTaskWorker worker;
  late WorkflowTaskExecutorTestContext ctx;
  // Aliases into ctx for use by the bare-field call sites in the test body.
  late String workspaceDir;
  late SessionService sessions;
  late MessageService messages;
  late TaskService tasks;
  late AgentExecutionRepository agentExecutions;
  late WorkflowRunRepository workflowRuns;
  late WorkflowStepExecutionRepository workflowStepExecutions;
  late TaskExecutor executor;

  setUp(() async {
    worker = FakeTaskWorker();
    ctx = WorkflowTaskExecutorTestContext(worker);
    await ctx.setUp();
    workspaceDir = ctx.workspaceDir;
    sessions = ctx.sessions;
    messages = ctx.messages;
    tasks = ctx.tasks;
    agentExecutions = ctx.agentExecutions;
    workflowRuns = ctx.workflowRuns;
    workflowStepExecutions = ctx.workflowStepExecutions;
    executor = ctx.executor;
  });

  tearDown(() async {
    await ctx.tearDown(workerDispose: worker.dispose);
  });

  TaskExecutor buildExecutor({
    Future<void> Function(String taskId)? onAutoAccept,
    ProjectService? projectService,
    TaskEventRecorder? eventRecorder,
    TaskExecutorLimits limits = const TaskExecutorLimits(),
    Duration pollInterval = const Duration(milliseconds: 10),
  }) => ctx.buildExecutor(
    onAutoAccept: onAutoAccept,
    projectService: projectService,
    eventRecorder: eventRecorder,
    limits: limits,
    pollInterval: pollInterval,
  );

  TaskExecutor buildWorkflowCapacityExecutor({
    FakeTaskWorker? workflowWorker,
    Future<void> Function(String taskId)? onAutoAccept,
    bool acceptOnCompletion = true,
    WorktreeManager? worktreeManager,
    TaskEventRecorder? eventRecorder,
  }) {
    final primary = ctx.turns.executions.primary!;
    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final turns = TurnManager.fromCoordinator(
      turnLimits: const TurnLimitsConfig.defaults(),
      coordinator: ExecutionCoordinator(
        providerCapacities: const {'claude': 1},
        primary: primary,
        admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
        releaseAdmission: primary.releaseAdmission,
        createWorker: (request) async => TurnRunner(
          turnLimits: const TurnLimitsConfig.defaults(),
          harness: workflowWorker ?? FakeTaskWorker(),
          messages: messages,
          behavior: behavior,
          sessions: sessions,
          guardChain: ctx.harness.workflowGuardChain,
          taskToolFilterGuard: ctx.harness.workflowToolFilterGuard,
          providerId: request.providerId,
          executionPolicy: request.policy,
        ),
      ),
    );
    addTearDown(turns.executions.dispose);
    return ctx.harness.buildWorkflowExecutor(
      turnManager: turns,
      workflowRunRepository: workflowRuns,
      workflowStepExecutionRepository: workflowStepExecutions,
      kvService: ctx.kvService,
      onAutoAccept: onAutoAccept,
      acceptOnCompletion: acceptOnCompletion,
      worktreeManager: worktreeManager,
      eventRecorder: eventRecorder,
    );
  }

  Future<void> seedWorkflowExecution(
    String taskId, {
    String? agentExecutionId,
    required String workflowRunId,
    String stepId = 'plan',
    String stepType = 'coding',
    Map<String, dynamic>? git,
  }) => ctx.seedWorkflowExecution(
    taskId,
    agentExecutionId: agentExecutionId,
    workflowRunId: workflowRunId,
    stepId: stepId,
    stepType: stepType,
    git: git,
  );

  test('executes queued tasks into review with task session and artifacts', () async {
    worker.responseText = 'Done.';
    worker.onTurn = (sessionId) {
      File(p.join(workspaceDir, 'output.md')).writeAsStringSync('# Output');
    };

    await tasks.create(
      id: 'task-1',
      title: 'Write summary',
      description: 'Create a markdown summary.',
      autoStart: true,
      acceptanceCriteria: 'Produce output.md',
      now: DateTime.parse('2026-03-10T10:00:00Z'),
    );

    final processed = await executor.pollOnce();
    await executor.drain();

    expect(processed, isTrue);
    final updated = await tasks.get('task-1');
    expect(updated!.status, TaskStatus.review);
    expect(updated.sessionId, isNotNull);

    final taskSessions = await sessions.listSessions(type: SessionType.task);
    expect(taskSessions, hasLength(1));
    final taskSession = taskSessions.single;
    expect(taskSession.channelKey, SessionKey.taskSession(taskId: 'task-1'));

    final defaultSessions = await sessions.listSessions();
    expect(defaultSessions.map((session) => session.type), isNot(contains(SessionType.task)));

    final taskMessages = await messages.getMessages(taskSession.id);
    expect(taskMessages.first.role, 'user');
    expect(taskMessages.first.content, contains('## Task: Write summary'));
    expect(taskMessages.first.content, contains('### Acceptance Criteria'));
    expect(taskMessages.last.role, 'assistant');
    expect(taskMessages.last.content, 'Done.');

    final artifacts = await tasks.listArtifacts('task-1');
    expect(artifacts, hasLength(1));
    expect(artifacts.single.name, 'output.md');
    expect(File(artifacts.single.path).readAsStringSync(), '# Output');
  });

  for (final policy in [const ExecutionPolicy.container('workspace'), const ExecutionPolicy.host()]) {
    test('records container placement on the agent execution (${policy.mode.name})', () async {
      worker.responseText = 'Completed.';
      final selectedExecutor = ctx.buildExecutor(policyResolver: ExecutionPolicyResolver.forStandalonePolicy(policy));
      addTearDown(selectedExecutor.stop);
      final task = await tasks.create(
        id: 'placement-${policy.mode.name}',
        title: 'Placement task',
        description: 'Complete the work.',
        autoStart: true,
      );
      if (!policy.isContainer) {
        await tasks.updateFields(task.id, containerJson: '{"profile":"workspace"}');
      }
      await selectedExecutor.pollOnce();
      await selectedExecutor.drain();
      final execution = await agentExecutions.get(task.agentExecutionId!);
      final settled = await tasks.get(task.id);
      expect(settled?.status, TaskStatus.review, reason: settled?.configJson.toString());
      expect(execution?.containerJson, policy.isContainer ? '{"profile":"workspace"}' : isNull);
    });
  }

  test('running work with a leftover comment has no dispatch claim', () async {
    await tasks.create(
      id: 'uncertain',
      title: 'Unconfirmed execution',
      description: 'Do not replay',
      autoStart: true,
      configJson: const {'pushBackComment': 'previous round', 'pushBackCount': 1},
    );
    await tasks.transition('uncertain', TaskStatus.running);
    expect(await executor.pollOnce(), isFalse);
    await executor.drain();
    expect(worker.turnCallCount, 0);
  });

  test('reuses the same session and injects push-back feedback on rerun', () async {
    worker.responseText = 'Initial output';
    await tasks.create(
      id: 'task-2',
      title: 'Repeatable task',
      description: 'Run something twice.',
      autoStart: true,
      now: DateTime.parse('2026-03-10T10:00:00Z'),
    );

    await executor.pollOnce();
    await executor.drain();
    final reviewed = await tasks.get('task-2');
    final firstSessionId = reviewed!.sessionId!;

    final nextConfig = Map<String, dynamic>.from(reviewed.configJson)
      ..['pushBackCount'] = 0
      ..['pushBackComment'] = 'Address the missing detail.';
    await tasks.updateFields('task-2', configJson: nextConfig);
    await tasks.transition('task-2', TaskStatus.queued);

    worker.responseText = 'Updated output';
    await executor.pollOnce();
    await executor.drain();

    final rerun = await tasks.get('task-2');
    expect(rerun!.status, TaskStatus.review);
    expect(rerun.sessionId, firstSessionId);
    expect(rerun.configJson['pushBackCount'], 1);
    expect(rerun.configJson.containsKey('pushBackComment'), isFalse);

    final taskMessages = await messages.getMessages(firstSessionId);
    final pushBackMessage = taskMessages.lastWhere((message) => message.role == 'user');
    expect(pushBackMessage.content, contains('## Push-back Feedback'));
    expect(pushBackMessage.content, contains('Address the missing detail.'));
  });

  test('passes model override through to task execution', () async {
    worker.responseText = 'Done.';
    await tasks.create(
      id: 'task-model',
      title: 'Model override task',
      description: 'Use a different model.',
      autoStart: true,
      configJson: const {'model': 'opus'},
    );

    await executor.pollOnce();
    await executor.drain();

    expect(worker.lastModel, 'opus');
    expect((await tasks.get('task-model'))!.status, TaskStatus.review);
  });

  test('invokes auto-accept callback with the task id after completion when provided', () async {
    final calls = <String>[];
    final autoAcceptExecutor = buildExecutor(
      onAutoAccept: (taskId) async {
        calls.add(taskId);
      },
    );
    addTearDown(autoAcceptExecutor.stop);

    worker.responseText = 'Done.';
    await tasks.create(
      id: 'task-auto-accept',
      title: 'Auto accept task',
      description: 'Should invoke the completion callback.',
      autoStart: true,
    );
    // A task whose reviewMode routes it directly to accepted must NOT fire the
    // auto-accept callback (the callback exists only to advance review-bound tasks).
    await tasks.create(
      id: 'task-worktree-only-accepted',
      title: 'Non-worktree accepted task',
      description: 'Tasks without a worktree in worktree-only review mode should skip auto-accept.',
      autoStart: true,
      configJson: const {'reviewMode': 'worktree-only', 'needsWorktree': false},
    );

    await autoAcceptExecutor.pollOnce();
    await autoAcceptExecutor.drain();
    await autoAcceptExecutor.pollOnce();
    await autoAcceptExecutor.drain();

    expect(calls, ['task-auto-accept']);
    expect((await tasks.get('task-auto-accept'))!.status, TaskStatus.review);
    expect((await tasks.get('task-worktree-only-accepted'))!.status, TaskStatus.accepted);
  });

  group('an automatic accept commits one system feedback row', () {
    late RecordingReviewFeedbackRepository feedback;

    setUp(() async {
      final store = await FileExecutionStore.open(p.join(ctx.tempDir.path, 'execution.json'));
      addTearDown(store.close);
      feedback = RecordingReviewFeedbackRepository();
      await ctx.tasks.dispose();
      tasks = ctx.harness.tasks = TaskService(
        FileTaskRepository(store),
        agentExecutionRepository: FileAgentExecutionRepository(store),
        executionTransactor: store,
        reviewFeedback: feedback,
      );
      ctx.harness.collector = ArtifactCollector(tasks: tasks, sessionsDir: ctx.sessionsDir, dataDir: ctx.tempDir.path);
    });

    Future<void> runAll(TaskExecutor executor) async {
      for (var round = 0; round < 4; round++) {
        await executor.pollOnce();
        await executor.drain();
      }
    }

    test(
      'for auto-accept, a workflow child task and worktree-only without a worktree, and none for mandatory',
      () async {
        final recordingExecutor = buildWorkflowCapacityExecutor();
        addTearDown(recordingExecutor.stop);
        worker.responseText = 'Done.';
        for (final (id, config) in [
          ('task-auto', const {'reviewMode': 'auto-accept'}),
          ('task-worktree-only', const {'reviewMode': 'worktree-only', 'needsWorktree': false}),
          ('task-mandatory', const {'reviewMode': 'mandatory'}),
        ]) {
          await tasks.create(id: id, title: id, description: 'Complete $id.', autoStart: true, configJson: config);
        }
        await tasks.create(
          id: 'task-child',
          title: 'Workflow child',
          description: 'A workflow step task.',
          autoStart: true,
          agentExecutionId: 'ae-task-child',
          workflowRunId: 'run-7',
          configJson: const {'reviewMode': 'auto-accept'},
        );
        await seedWorkflowExecution(
          'task-child',
          agentExecutionId: 'ae-task-child',
          workflowRunId: 'run-7',
          stepType: 'research',
        );

        await runAll(recordingExecutor);

        for (final id in ['task-auto', 'task-worktree-only', 'task-child']) {
          expect((await tasks.get(id))!.status, TaskStatus.accepted, reason: id);
        }
        expect((await tasks.get('task-mandatory'))!.status, TaskStatus.review);
        expect(
          {
            for (final row in feedback.appended)
              row.taskId: (
                row.resolution,
                row.resolver.kind,
                row.resolver.surface,
                row.resolver.id,
                row.text,
                row.runId,
              ),
          },
          {
            'task-auto': (ReviewFeedbackResolution.accept, ReviewResolverKind.system, 'system', null, '', null),
            'task-worktree-only': (
              ReviewFeedbackResolution.accept,
              ReviewResolverKind.system,
              'system',
              null,
              '',
              null,
            ),
            'task-child': (ReviewFeedbackResolution.accept, ReviewResolverKind.system, 'system', null, '', 'run-7'),
          },
        );
        expect(feedback.appended, hasLength(3));
      },
    );

    test('whose row cannot be written leaves the task unaccepted, failed with the error in its summary', () async {
      feedback.failAppends = true;
      worker.responseText = 'Done.';
      await tasks.create(
        id: 'task-auto',
        title: 'Auto accept',
        description: 'Complete it.',
        autoStart: true,
        configJson: const {'reviewMode': 'auto-accept'},
      );

      final recordingExecutor = buildExecutor();
      addTearDown(recordingExecutor.stop);
      await runAll(recordingExecutor);

      final task = (await tasks.get('task-auto'))!;
      expect(task.status, TaskStatus.failed);
      expect(task.configJson['errorSummary'], contains('review_feedback is unavailable'));
      expect(feedback.appended, isEmpty);
    });
  });

  test('swallows auto-accept callback errors and leaves the task in review', () async {
    final autoAcceptExecutor = buildExecutor(
      onAutoAccept: (taskId) async {
        throw StateError('auto-accept failed for $taskId');
      },
    );
    addTearDown(autoAcceptExecutor.stop);

    worker.responseText = 'Done.';
    await tasks.create(
      id: 'task-auto-accept-error',
      title: 'Auto accept error task',
      description: 'Should survive callback failures.',
      autoStart: true,
    );

    await autoAcceptExecutor.pollOnce();
    await autoAcceptExecutor.drain();

    expect((await tasks.get('task-auto-accept-error'))!.status, TaskStatus.review);
  });

  for (final (kind, needsWorktree, git) in [
    ('without git', false, null),
    ('git', true, const {'worktree': 'per-map-item', 'promotion': 'merge'}),
  ]) {
    test('skips auto-accept for workflow $kind tasks so the workflow owns publish', () async {
      final calls = <String>[];
      final autoAcceptExecutor = buildWorkflowCapacityExecutor(
        onAutoAccept: (taskId) async {
          calls.add(taskId);
        },
      );
      addTearDown(autoAcceptExecutor.stop);

      worker.responseText = 'Done.';
      await tasks.create(
        id: 'task-auto-accept-workflow',
        title: 'Workflow task',
        description: 'Workflow-owned tasks should stay in review for the workflow to settle.',
        configJson: {'needsWorktree': needsWorktree},
        autoStart: true,
        agentExecutionId: 'ae-task-auto-accept-workflow',
        workflowRunId: 'run-123',
      );
      await seedWorkflowExecution(
        'task-auto-accept-workflow',
        agentExecutionId: 'ae-task-auto-accept-workflow',
        workflowRunId: 'run-123',
        git: git,
      );

      await autoAcceptExecutor.pollOnce();
      await autoAcceptExecutor.drain();

      expect(calls, isEmpty);
      expect((await tasks.get('task-auto-accept-workflow'))!.status, TaskStatus.review);
    });
  }

  test('auto-accept review mode takes the accept path only for a worktree no workflow owns', () async {
    final calls = <String>[];
    final reviewingExecutor = buildWorkflowCapacityExecutor(
      worktreeManager: CapturingWorktreeManager(),
      acceptOnCompletion: false,
      onAutoAccept: (taskId) async {
        calls.add('$taskId ${(await tasks.get(taskId))!.status.name}');
      },
    );
    addTearDown(reviewingExecutor.stop);

    worker.responseText = 'Done.';
    for (final (id, config) in [
      ('worktree', const {'reviewMode': 'auto-accept', 'needsWorktree': true}),
      ('no-worktree', const {'reviewMode': 'auto-accept'}),
      ('worktree-only', const {'reviewMode': 'worktree-only', 'needsWorktree': true}),
      ('default', const <String, dynamic>{}),
    ]) {
      await tasks.create(id: id, title: id, description: 'Complete $id.', autoStart: true, configJson: config);
    }
    await tasks.create(
      id: 'workflow-child',
      title: 'Workflow child',
      description: 'A workflow step task.',
      autoStart: true,
      agentExecutionId: 'ae-workflow-child',
      workflowRunId: 'run-7',
      configJson: const {'reviewMode': 'auto-accept', 'needsWorktree': true},
    );
    await seedWorkflowExecution('workflow-child', agentExecutionId: 'ae-workflow-child', workflowRunId: 'run-7');

    for (var round = 0; round < 5; round++) {
      await reviewingExecutor.pollOnce();
      await reviewingExecutor.drain();
    }

    expect(calls, ['worktree review']);
    expect(
      {for (final task in await tasks.list()) task.id: task.status},
      {
        'worktree': TaskStatus.review,
        'no-worktree': TaskStatus.accepted,
        'worktree-only': TaskStatus.review,
        'default': TaskStatus.review,
        'workflow-child': TaskStatus.accepted,
      },
    );
  });

  test('fails completed tasks that exceed token budget and preserves artifacts', () async {
    final calls = <String>[];
    final budgetExecutor = buildExecutor(
      onAutoAccept: (taskId) async {
        calls.add(taskId);
      },
    );
    addTearDown(budgetExecutor.stop);

    worker.responseText = 'Too expensive';
    worker.inputTokens = 90;
    worker.outputTokens = 40;
    worker.onTurn = (sessionId) {
      File(p.join(workspaceDir, 'budget.md')).writeAsStringSync('# Partial output');
    };
    await tasks.create(
      id: 'task-budget',
      title: 'Budget task',
      description: 'Should fail when usage exceeds budget.',
      autoStart: true,
      configJson: const {'tokenBudget': 100},
    );

    await budgetExecutor.pollOnce();
    await budgetExecutor.drain();

    final failed = await tasks.get('task-budget');
    expect(failed!.status, TaskStatus.failed);
    expect(failed.configJson['errorSummary'], 'Token budget exceeded: used 130 tokens against a limit of 100');
    final artifacts = await tasks.listArtifacts('task-budget');
    expect(artifacts, hasLength(1));
    expect(artifacts.single.name, 'budget.md');
    expect(calls, isEmpty);
  });

  test('marks queued tasks as failed when the agent turn crashes', () async {
    final calls = <String>[];
    final failingExecutor = buildExecutor(
      onAutoAccept: (taskId) async {
        calls.add(taskId);
      },
    );
    addTearDown(failingExecutor.stop);

    worker.shouldFail = true;
    await tasks.create(id: 'task-3', title: 'Failing task', description: 'This should fail.', autoStart: true);

    await failingExecutor.pollOnce();
    await failingExecutor.drain();

    final failed = await tasks.get('task-3');
    expect(failed!.status, TaskStatus.failed);
    expect(failed.sessionId, isNotNull);
    expect(failed.configJson['errorSummary'], 'Turn execution failed');
    expect(calls, isEmpty);

    final taskSession = (await sessions.listSessions(type: SessionType.task)).single;
    final taskMessages = await messages.getMessages(taskSession.id);
    expect(taskMessages.last.content, contains('[Turn failed]'));
  });

  test('generic cancelled task is not overwritten to failed when its turn fails', () async {
    final cancellingExecutor = buildExecutor();
    addTearDown(cancellingExecutor.stop);

    // A non-one-shot task cancelled mid-turn whose runner then reports a
    // non-completed outcome must stay cancelled: generic failure handling may
    // not rewrite an intentional cancellation to failed.
    worker.shouldFail = true;
    worker.beforeComplete = (_) async {
      await tasks.transition('task-cancelled-then-fails', TaskStatus.cancelled);
    };
    await tasks.create(
      id: 'task-cancelled-then-fails',
      title: 'Cancelled then failing task',
      description: 'Cancellation must win over a subsequent turn failure.',
      autoStart: true,
    );

    await cancellingExecutor.pollOnce();
    await cancellingExecutor.drain();

    final task = await tasks.get('task-cancelled-then-fails');
    expect(task!.status, TaskStatus.cancelled);
    expect(task.configJson.containsKey('errorSummary'), isFalse);
  });

  test('does not invoke auto-accept when a task is cancelled during execution', () async {
    final calls = <String>[];
    final cancellingExecutor = buildExecutor(
      onAutoAccept: (taskId) async {
        calls.add(taskId);
      },
    );
    addTearDown(cancellingExecutor.stop);

    worker.responseText = 'Done.';
    worker.beforeComplete = (_) async {
      await tasks.transition('task-cancelled', TaskStatus.cancelled);
    };
    await tasks.create(
      id: 'task-cancelled',
      title: 'Cancelled task',
      description: 'Should never reach auto-accept.',
      autoStart: true,
    );

    await cancellingExecutor.pollOnce();
    await cancellingExecutor.drain();

    expect((await tasks.get('task-cancelled'))!.status, TaskStatus.cancelled);
    expect(calls, isEmpty);
  });

  test('completed workflow outcome preserves a concurrent task cancellation', () async {
    final workflowWorker = FakeTaskWorker()..responseText = 'Done.';
    var workflowCancellationCallbacks = 0;
    workflowWorker.beforeComplete = (_) async {
      workflowCancellationCallbacks++;
      await tasks.transition('task-workflow-cancelled', TaskStatus.cancelled);
    };
    worker.beforeComplete = (_) async => fail('workflow cancellation callback reached the primary worker');
    final cancellingExecutor = buildWorkflowCapacityExecutor(workflowWorker: workflowWorker);
    addTearDown(cancellingExecutor.stop);
    final records = <LogRecord>[];
    final sub = Logger('TaskExecutor').onRecord.listen(records.add);
    addTearDown(sub.cancel);

    await tasks.create(
      id: 'task-workflow-cancelled',
      title: 'Cancelled workflow task',
      description: 'Should skip token mirroring once cancelled.',
      autoStart: true,
      workflowRunId: 'run-cancelled',
      agentExecutionId: 'ae-task-workflow-cancelled',
      configJson: const {'_workflowStructuredMode': false},
    );
    await seedWorkflowExecution(
      'task-workflow-cancelled',
      workflowRunId: 'run-cancelled',
      agentExecutionId: 'ae-task-workflow-cancelled',
      git: const {'worktree': 'shared'},
    );

    await cancellingExecutor.pollOnce();
    await cancellingExecutor.drain();

    final task = await tasks.get('task-workflow-cancelled');
    expect(workflowCancellationCallbacks, 1);
    expect(task?.status, TaskStatus.cancelled);
    expect(records.any((record) => record.message.contains('Cannot update terminal task')), isFalse);
    expect(
      records.any((record) => record.message.contains('Task execution failed for task-workflow-cancelled')),
      isFalse,
    );
  });

  // Assert the order tasks are *started* in, not that the second one stayed
  // queued: `_pollOnceInner` walks the whole queue and leases a worker per task,
  // so under load the first task can settle and free its worker before the loop
  // reaches the second, which then runs in the same poll. That is capacity
  // behaviour, not an ordering failure.
  test('processes queued tasks in FIFO order', () async {
    worker.responseText = 'ok';
    final started = <String>[];
    worker.onTurn = started.add;
    await tasks.create(
      id: 'task-old',
      title: 'Older',
      description: 'first',
      autoStart: true,
      now: DateTime.parse('2026-03-10T10:00:00Z'),
    );
    await tasks.create(
      id: 'task-new',
      title: 'Newer',
      description: 'second',
      autoStart: true,
      now: DateTime.parse('2026-03-10T10:01:00Z'),
    );

    await executor.pollOnce();
    await executor.drain();

    final older = (await tasks.get('task-old'))!;
    expect(older.status, TaskStatus.review);
    expect(started, isNotEmpty);
    expect(started.first, older.sessionId, reason: 'the older task must be started first');
  });

  test('breaks equal queue timestamps by task ID', () async {
    worker.responseText = 'ok';
    final started = <String>[];
    worker.onTurn = started.add;
    final queuedAt = DateTime.parse('2026-03-10T10:00:00Z');
    await tasks.create(id: 'task-b', title: 'Second by ID', description: 'second', autoStart: true, now: queuedAt);
    await tasks.create(id: 'task-a', title: 'First by ID', description: 'first', autoStart: true, now: queuedAt);

    await executor.pollOnce();
    await executor.drain();

    final first = (await tasks.get('task-a'))!;
    expect(first.status, TaskStatus.review);
    expect(started, isNotEmpty);
    expect(started.first, first.sessionId, reason: 'the lower task ID must break the timestamp tie');
  });

  test('executes tasks via pool-mode when maxConcurrentWorkers > 0', () async {
    final poolWorker1 = FakeTaskWorker();
    final poolWorker2 = FakeTaskWorker();
    poolWorker1.responseText = 'pool result';
    poolWorker2.responseText = 'pool result 2';
    addTearDown(() async {
      await poolWorker1.dispose();
      await poolWorker2.dispose();
    });

    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final taskRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: poolWorker1,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final poolTurns = turnManagerForRunners([primaryRunner, taskRunner]);
    final poolExecutor = ctx.harness.buildWorkflowExecutor(turnManager: poolTurns);
    addTearDown(poolExecutor.stop);

    await tasks.create(
      id: 'task-pool',
      title: 'Pool task',
      description: 'Should execute via acquired worker.',
      autoStart: true,
    );

    final processed = await poolExecutor.pollOnce();
    await poolExecutor.drain();

    expect(processed, isTrue);
    final completed = await waitForTaskStatus(tasks, 'task-pool', until: const {TaskStatus.review});
    expect(completed?.status, TaskStatus.review);
    // The worker was released back to the pool.
    expect(poolTurns.executions.snapshot.availableWorkers, 1);
    expect(poolTurns.executions.snapshot.activeWorkers, 0);
  });

  test('uses the durable task session for first-attempt execution lifecycle events', () async {
    final poolWorker = FakeTaskWorker()..responseText = 'done';
    addTearDown(poolWorker.dispose);
    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final taskRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: poolWorker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final poolTurns = turnManagerForRunners([primaryRunner, taskRunner]);
    final events = <ExecutionEvent>[];
    final subscription = poolTurns.executions.events.listen(events.add);
    addTearDown(subscription.cancel);
    final poolExecutor = ctx.harness.buildWorkflowExecutor(turnManager: poolTurns);
    addTearDown(poolExecutor.stop);

    await tasks.create(
      id: 'task-durable-admission',
      title: 'Durable admission identity',
      description: 'Use one identity from admission through execution release.',
      provider: 'claude',
      autoStart: true,
    );

    await poolExecutor.pollOnce();
    await poolExecutor.drain();

    final sessionId = (await tasks.get('task-durable-admission'))!.sessionId!;
    final lifecycleEvents = events.where(
      (event) => const {ExecutionEventKind.acquired, ExecutionEventKind.released}.contains(event.kind),
    );
    expect(sessionId, isNot('task-durable-admission'));
    expect(lifecycleEvents.map((event) => event.kind), contains(ExecutionEventKind.acquired));
    expect(lifecycleEvents.map((event) => event.request.sessionId).toSet(), {sessionId});
  });

  test('serializes two tasks that continue the same durable session', () async {
    final firstGate = Completer<void>();
    final secondGate = Completer<void>();
    final firstStarted = Completer<void>();
    final secondStarted = Completer<void>();
    var started = 0;
    var active = 0;
    var maxActive = 0;

    Future<void> blockTurn(String _) async {
      final index = started++;
      active++;
      if (active > maxActive) maxActive = active;
      if (index == 0) {
        firstStarted.complete();
        await firstGate.future;
      } else {
        secondStarted.complete();
        await secondGate.future;
      }
      active--;
    }

    final firstWorker = FakeTaskWorker()..beforeComplete = blockTurn;
    final secondWorker = FakeTaskWorker()..beforeComplete = blockTurn;
    addTearDown(() async {
      if (!firstGate.isCompleted) firstGate.complete();
      if (!secondGate.isCompleted) secondGate.complete();
      await firstWorker.dispose();
      await secondWorker.dispose();
    });
    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final firstRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: firstWorker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final secondRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: secondWorker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final poolTurns = turnManagerForRunners([primaryRunner, firstRunner, secondRunner]);
    final acquiredSessionIds = <String>[];
    final subscription = poolTurns.executions.events.listen((event) {
      if (event.kind == ExecutionEventKind.acquired) acquiredSessionIds.add(event.request.sessionId);
    });
    addTearDown(subscription.cancel);
    final poolExecutor = ctx.harness.buildWorkflowExecutor(turnManager: poolTurns);
    addTearDown(poolExecutor.stop);
    final sharedSession = await sessions.getOrCreateByKey(
      SessionKey.taskSession(taskId: 'shared-root'),
      type: SessionType.task,
    );
    final queuedAt = DateTime.parse('2026-03-10T10:00:00Z');
    for (final id in const ['task-continue-a', 'task-continue-b']) {
      await tasks.create(
        id: id,
        title: id,
        description: 'Continue one durable session.',
        provider: 'claude',
        autoStart: true,
        configJson: {'_continueSessionId': sharedSession.id},
        now: queuedAt,
      );
    }

    final poll = poolExecutor.pollOnce();
    await firstStarted.future;
    await pumpEventQueue();
    expect(secondStarted.isCompleted, isFalse);
    expect((await tasks.get('task-continue-b'))!.status, TaskStatus.queued);

    firstGate.complete();
    await secondStarted.future;
    expect(maxActive, 1);
    secondGate.complete();
    await poll;
    await poolExecutor.drain();

    expect((await tasks.get('task-continue-a'))!.sessionId, sharedSession.id);
    expect((await tasks.get('task-continue-b'))!.sessionId, sharedSession.id);
    expect(acquiredSessionIds, [sharedSession.id, sharedSession.id]);
  });

  test('provider-less workflow acquires a default-provider worker while running one-shot turns', () async {
    final spawnRequests = <String?>[];
    final codexWorker = FakeTaskWorker();
    addTearDown(codexWorker.dispose);

    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final executions = ExecutionCoordinator(
      providerCapacities: const {'codex': 1},
      primary: primaryRunner,
      admitExecution: (request) => primaryRunner.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: primaryRunner.releaseAdmission,
      createWorker: (request) async {
        spawnRequests.add(request.providerId);
        return TurnRunner(
          turnLimits: const TurnLimitsConfig.defaults(),
          harness: codexWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessions,
          providerId: 'codex',
        );
      },
    );
    final poolTurns = TurnManager.fromCoordinator(
      turnLimits: const TurnLimitsConfig.defaults(),
      coordinator: executions,
    );
    final poolExecutor = ctx.harness.buildWorkflowExecutor(
      turnManager: poolTurns,
      workflowRunRepository: workflowRuns,
      workflowStepExecutionRepository: workflowStepExecutions,
      limits: const TaskExecutorLimits(defaultProviderId: 'codex'),
    );
    addTearDown(poolExecutor.stop);

    await tasks.create(
      id: 'task-pool-default-provider',
      title: 'Pool workflow step',
      description: 'Run provider-less workflow task through pool mode.',
      configJson: const {'needsWorktree': false},
      autoStart: true,
      agentExecutionId: 'ae-task-pool-default-provider',
      workflowRunId: 'wf-pool-default-provider',
    );
    await seedWorkflowExecution(
      'task-pool-default-provider',
      agentExecutionId: 'ae-task-pool-default-provider',
      workflowRunId: 'wf-pool-default-provider',
    );

    final processed = await poolExecutor.pollOnce();
    await poolExecutor.drain();

    expect(processed, isTrue);
    final completed = await waitForTaskStatus(tasks, 'task-pool-default-provider', until: const {TaskStatus.review});
    expect(spawnRequests, ['codex']);
    expect(completed?.status, TaskStatus.review);
    expect(executions.snapshot.providers.keys, ['codex']);
  });

  test('lazy spawn provider demand follows FIFO task ordering', () async {
    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
    );
    final spawnRequests = <String?>[];
    final spawnRequested = Completer<void>();
    final executions = ExecutionCoordinator(
      providerCapacities: const {'codex': 1, 'claude': 1},
      primary: primaryRunner,
      admitExecution: (request) => primaryRunner.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: primaryRunner.releaseAdmission,
      createWorker: (request) async {
        spawnRequests.add(request.providerId);
        if (!spawnRequested.isCompleted) spawnRequested.complete();
        final worker = FakeTaskWorker()..responseText = '${request.providerId} result';
        return TurnRunner(
          turnLimits: const TurnLimitsConfig.defaults(),
          harness: worker,
          messages: messages,
          behavior: behavior,
          sessions: sessions,
          providerId: request.providerId,
        );
      },
    );
    addTearDown(executions.dispose);
    final poolTurns = TurnManager.fromCoordinator(
      turnLimits: const TurnLimitsConfig.defaults(),
      coordinator: executions,
    );
    final poolExecutor = ctx.harness.buildWorkflowExecutor(turnManager: poolTurns);
    addTearDown(poolExecutor.stop);

    await tasks.create(
      id: 'task-old-codex',
      title: 'Older codex task',
      description: 'Oldest queued provider-specific task.',
      provider: 'codex',
      configJson: const {'needsWorktree': false},
      autoStart: true,
      now: DateTime.parse('2026-03-10T09:00:00Z'),
    );
    await tasks.create(
      id: 'task-new-claude',
      title: 'Newer claude task',
      description: 'Newer queued provider-specific task.',
      provider: 'claude',
      configJson: const {'needsWorktree': false},
      autoStart: true,
      now: DateTime.parse('2026-03-10T09:01:00Z'),
    );

    final processed = await poolExecutor.pollOnce();
    await poolExecutor.drain();
    await spawnRequested.future;

    expect(processed, isTrue);
    expect(spawnRequests, ['codex', 'claude']);
  });

  test('dispatches multiple queued tasks concurrently when multiple runners are idle', () async {
    final poolWorker1Gate = Completer<void>();
    final poolWorker2Gate = Completer<void>();
    final poolWorker1 = FakeTaskWorker()..beforeComplete = (_) => poolWorker1Gate.future;
    final poolWorker2 = FakeTaskWorker()..beforeComplete = (_) => poolWorker2Gate.future;
    addTearDown(() async {
      if (!poolWorker1Gate.isCompleted) poolWorker1Gate.complete();
      if (!poolWorker2Gate.isCompleted) poolWorker2Gate.complete();
      await poolWorker1.dispose();
      await poolWorker2.dispose();
    });

    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
      executionPolicy: const ExecutionPolicy.container('workspace'),
    );
    final taskRunner1 = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: poolWorker1,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
      executionPolicy: const ExecutionPolicy.container('workspace'),
    );
    final taskRunner2 = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: poolWorker2,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
      executionPolicy: const ExecutionPolicy.container('workspace'),
    );
    final poolTurns = turnManagerForRunners([primaryRunner, taskRunner1, taskRunner2]);
    final poolExecutor = ctx.harness.buildWorkflowExecutor(turnManager: poolTurns);
    addTearDown(poolExecutor.stop);

    await tasks.create(id: 'task-pool-a', title: 'Pool A', description: 'Should run in parallel.', autoStart: true);
    await tasks.create(
      id: 'task-pool-b',
      title: 'Pool B',
      description: 'Should also run in parallel.',
      autoStart: true,
    );

    final processed = await poolExecutor.pollOnce();

    expect(processed, isTrue);
    expect((await tasks.get('task-pool-a'))!.status, TaskStatus.running);
    expect((await tasks.get('task-pool-b'))!.status, TaskStatus.running);
    expect(poolTurns.executions.snapshot.availableWorkers, 0);
    expect(poolTurns.executions.snapshot.activeWorkers, 2);

    poolWorker1.responseText = 'done a';
    poolWorker2.responseText = 'done b';
    poolWorker1Gate.complete();
    poolWorker2Gate.complete();
  });

  test('concurrent shared workflow dispatch uses one worktree create call', () async {
    final poolWorker1 = FakeTaskWorker()..responseText = 'pool result 1';
    final poolWorker2 = FakeTaskWorker()..responseText = 'pool result 2';
    final createGate = Completer<void>();
    final worktreeManager = BlockingWorktreeManager(createGate);
    addTearDown(() async {
      if (!createGate.isCompleted) {
        createGate.complete();
      }
      await poolWorker1.dispose();
      await poolWorker2.dispose();
    });

    final behavior = BehaviorFileService(workspaceDir: workspaceDir);
    final primaryRunner = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
      executionPolicy: const ExecutionPolicy.container('workspace'),
    );
    final taskRunner1 = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: poolWorker1,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
      executionPolicy: const ExecutionPolicy.container('workspace'),
    );
    final taskRunner2 = TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: poolWorker2,
      messages: messages,
      behavior: behavior,
      sessions: sessions,
      executionPolicy: const ExecutionPolicy.container('workspace'),
    );
    final poolTurns = turnManagerForRunners([primaryRunner, taskRunner1, taskRunner2]);
    final poolExecutor = ctx.harness.buildWorkflowExecutor(
      turnManager: poolTurns,
      workflowRunRepository: workflowRuns,
      workflowStepExecutionRepository: workflowStepExecutions,
      worktreeManager: worktreeManager,
    );
    addTearDown(poolExecutor.stop);

    const workflowRunId = 'run-concurrent';
    await tasks.create(
      id: 'task-shared-concurrent-a',
      title: 'Concurrent A',
      description: 'First shared workflow task.',
      autoStart: true,
      workflowRunId: workflowRunId,
      agentExecutionId: 'ae-task-shared-concurrent-a',
      configJson: const {'_baseRef': 'dartclaw/workflow/runconcurrent/integration', 'needsWorktree': true},
    );
    await seedWorkflowExecution(
      'task-shared-concurrent-a',
      workflowRunId: workflowRunId,
      agentExecutionId: 'ae-task-shared-concurrent-a',
      git: const {'worktree': 'shared'},
    );

    await tasks.create(
      id: 'task-shared-concurrent-b',
      title: 'Concurrent B',
      description: 'Second shared workflow task.',
      autoStart: true,
      workflowRunId: workflowRunId,
      agentExecutionId: 'ae-task-shared-concurrent-b',
      configJson: const {'_baseRef': 'dartclaw/workflow/runconcurrent/integration', 'needsWorktree': true},
    );
    await seedWorkflowExecution(
      'task-shared-concurrent-b',
      workflowRunId: workflowRunId,
      agentExecutionId: 'ae-task-shared-concurrent-b',
      git: const {'worktree': 'shared'},
    );

    final processed = await poolExecutor.pollOnce();
    expect(processed, isTrue);

    // Let both concurrent dispatches reach the gated worktree create.
    await pumpEventQueue();
    expect(worktreeManager.createCallCount, 1);

    createGate.complete();
    await waitForTaskStatus(tasks, 'task-shared-concurrent-a');
    await waitForTaskStatus(tasks, 'task-shared-concurrent-b');

    final first = await tasks.get('task-shared-concurrent-a');
    final second = await tasks.get('task-shared-concurrent-b');
    expect(first?.worktreeJson?['path'], second?.worktreeJson?['path']);
    expect('${first?.configJson['errorSummary'] ?? ''}', isNot(contains('already exists')));
    expect('${second?.configJson['errorSummary'] ?? ''}', isNot(contains('already exists')));
  });

  test('waits for shared-harness contention instead of failing the task', () async {
    final contentionTurns = BusyOnceTurnManager(messages, worker);
    final contentionExecutor = ctx.harness.buildWorkflowExecutor(
      turnManager: contentionTurns,
      pollInterval: const Duration(milliseconds: 1),
    );
    addTearDown(contentionExecutor.stop);

    await tasks.create(
      id: 'task-busy',
      title: 'Busy task',
      description: 'Should wait for the shared harness.',
      configJson: const {'needsWorktree': false},
      autoStart: true,
    );

    final processed = await contentionExecutor.pollOnce();
    await contentionExecutor.drain();

    expect(processed, isTrue);
    expect((await tasks.get('task-busy'))!.status, TaskStatus.review);
  });

  test('inserts trace record when traceService is provided', () async {
    final traceService = InMemoryTurnTraceService();
    addTearDown(traceService.dispose);

    worker.responseText = 'Done.';
    worker.inputTokens = 100;
    worker.outputTokens = 50;
    final traceExecutor = ctx.harness.buildWorkflowExecutor(traceService: traceService);
    addTearDown(traceExecutor.stop);

    await tasks.create(
      id: 'task-trace',
      title: 'Traced task',
      description: 'Should produce a trace record.',
      autoStart: true,
    );

    await traceExecutor.pollOnce();
    await traceExecutor.drain();
    // Allow the unawaited trace insert to complete.
    await pumpEventQueue();

    final result = await traceService.query(taskId: 'task-trace');
    expect(result.traces, hasLength(1));
    expect(result.traces[0].taskId, 'task-trace');
    expect(result.traces[0].inputTokens, 100);
    expect(result.traces[0].outputTokens, 50);
    expect(result.traces[0].isError, isFalse);
    expect(result.summary.traceCount, 1);
  });

  test('does not crash when traceService is null (graceful degradation)', () async {
    // executor in setUp has no traceService – verify normal operation.
    worker.responseText = 'Done.';
    await tasks.create(
      id: 'task-no-trace',
      title: 'No trace task',
      description: 'Should complete without trace service.',
      autoStart: true,
    );

    final processed = await executor.pollOnce();
    await executor.drain();

    expect(processed, isTrue);
    expect((await tasks.get('task-no-trace'))!.status, TaskStatus.review);
  });

  group('prompt scope selection', () {
    late CapturingTurnManager capturing;
    late TaskExecutor scopeExecutor;
    const workflowWorkspaceDir = '/tmp/workflow-workspace';

    setUp(() {
      capturing = CapturingTurnManager(messages, worker);
      scopeExecutor = ctx.harness.buildWorkflowExecutor(
        turnManager: capturing,
        projectService: fakeProjectServiceFor(readyProject()),
        workflowRunRepository: workflowRuns,
        workflowStepExecutionRepository: workflowStepExecutions,
      );
    });

    tearDown(() async {
      await scopeExecutor.stop();
    });

    test('regular task gets task scope', () async {
      worker.responseText = 'Done.';
      await tasks.create(id: 'task-scope-regular', title: 'Scope test', description: 'Regular task.', autoStart: true);
      await scopeExecutor.pollOnce();
      await scopeExecutor.drain();
      await pumpEventQueue();
      expect((await tasks.get('task-scope-regular'))!.status, TaskStatus.review);
      expect(capturing.lastPromptScope, PromptScope.task);
      expect(capturing.lastTaskId, 'task-scope-regular');
    });

    test('task tool policy is turn-local and does not leak to the next task', () async {
      await tasks.create(
        id: 'task-policy-scoped',
        title: 'Scoped policy',
        description: 'Carry a closed policy for this turn only.',
        autoStart: true,
        configJson: const {
          'allowedTools': ['file_read'],
          'readOnly': true,
        },
      );
      await scopeExecutor.pollOnce();
      await scopeExecutor.drain();
      expect(capturing.lastAllowedTools, ['file_read']);
      expect(capturing.lastReadOnly, isTrue);

      await tasks.create(
        id: 'task-policy-default',
        title: 'Default policy',
        description: 'Must not inherit the preceding task policy.',
        autoStart: true,
      );
      await scopeExecutor.pollOnce();
      await scopeExecutor.drain();

      expect(capturing.lastAllowedTools, isNull);
      expect(capturing.lastReadOnly, isFalse);
    });

    test('workflow workspace override keeps task scope and behavior path', () async {
      worker.responseText = 'Done.';
      await agentExecutions.create(
        const AgentExecution(id: 'ae-task-scope-eval', provider: 'claude', workspaceDir: workflowWorkspaceDir),
      );
      await tasks.create(
        id: 'task-scope-eval',
        title: 'Workflow workspace task',
        description: 'Workflow-scoped behavior should override the default workspace.',
        agentExecutionId: 'ae-task-scope-eval',
        autoStart: true,
      );
      await scopeExecutor.pollOnce();
      await scopeExecutor.drain();
      await pumpEventQueue();
      expect(capturing.lastPromptScope, PromptScope.task);
      expect(capturing.lastBehaviorOverride?.workspaceDir, workflowWorkspaceDir);
      expect(capturing.lastDirectory, workflowWorkspaceDir);
    });

    test('workflow workspace override is preserved for workflow tasks', () async {
      // Workflow-scoped behavior should be reused without changing the prompt scope.
      worker.responseText = 'Done.';
      await agentExecutions.create(
        const AgentExecution(
          id: 'ae-task-scope-eval-restricted',
          provider: 'claude',
          workspaceDir: workflowWorkspaceDir,
        ),
      );
      await tasks.create(
        id: 'task-scope-eval-restricted',
        title: 'Workflow workspace task',
        description: 'Workflow workspace override should survive task routing.',
        agentExecutionId: 'ae-task-scope-eval-restricted',
        autoStart: true,
      );
      await scopeExecutor.pollOnce();
      await scopeExecutor.drain();
      await pumpEventQueue();
      expect(capturing.lastPromptScope, PromptScope.task);
      expect(capturing.lastBehaviorOverride?.workspaceDir, workflowWorkspaceDir);
    });

    test('project-backed workflow task runs in the project directory', () async {
      worker.responseText = 'Done.';
      final projectService = fakeProjectServiceFor(readyProject());
      final projectExecutor = ctx.harness.buildWorkflowExecutor(
        turnManager: capturing,
        projectService: projectService,
        workflowStepExecutionRepository: workflowStepExecutions,
      );
      addTearDown(projectExecutor.stop);

      final existingExecution = await agentExecutions.get('ae-task-scope-project');
      if (existingExecution == null) {
        await agentExecutions.create(
          const AgentExecution(id: 'ae-task-scope-project', provider: 'claude', workspaceDir: workflowWorkspaceDir),
        );
      } else {
        await agentExecutions.update(existingExecution.copyWith(workspaceDir: workflowWorkspaceDir));
      }
      await tasks.create(
        id: 'task-scope-project',
        title: 'Workflow project task',
        description: 'Should inspect the target project, not the host workspace.',
        agentExecutionId: 'ae-task-scope-project',
        projectId: 'my-app',
        autoStart: true,
      );
      await projectExecutor.pollOnce();
      await projectExecutor.drain();
      await pumpEventQueue();

      expect(capturing.lastPromptScope, PromptScope.task);
      expect(capturing.lastBehaviorOverride?.workspaceDir, workflowWorkspaceDir);
      expect(capturing.lastBehaviorOverride?.projectDir, '/projects/my-app');
      expect(capturing.lastDirectory, '/projects/my-app');
    });
  });
}
