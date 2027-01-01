// Resume cursor: verifies that map and foreach steps persist executionCursor
// to WorkflowRun during mid-run checkpointing, and that the cursor is consumed
// correctly on resume so already-completed items are not replayed.
//
// Crash-recovery model: the executor writes executionCursor to the DB after
// every completed iteration. If the server crashes between iterations, the
// next boot reads the cursor from run.executionCursor and resumes from the
// correct position. The tests here verify both the write (mid-iteration
// checkpoint) and the replay-prevention on resume.
@Tags(['component'])
library;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowTaskType;

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show OutputConfig, WorkflowExecutionCursor, WorkflowExecutionCursorNodeType;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        MapIterationCompletedEvent,
        SessionService,
        Task,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowApprovalRequestedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowDefinitionParser,
        WorkflowLoop,
        WorkflowRun,
        WorkflowStep;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  group('foreach step cursor', () {
    test('the first checkpoint past a nested task must recover its charge before the next dispatch', () async {
      final repository = _RecordingRunRepository();
      h.repository = repository;
      final original = h.kvService;
      final kv = FaultOnceSessionKvService(filePath: original.filePath);
      h.kvService = kv;
      await original.dispose();
      h.executor = h.makeExecutor();
      final definition = h.makeDefinition(
        maxTokens: 5,
        steps: const [
          WorkflowStep(
            id: 'fe',
            name: 'FE',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            foreachSteps: ['body'],
          ),
          WorkflowStep(id: 'body', name: 'Body', taskType: WorkflowTaskType.loop),
          WorkflowStep(id: 'work', name: 'Work', prompts: ['work']),
          WorkflowStep(id: 'next', name: 'Next', prompts: ['next']),
        ],
        loops: const [
          WorkflowLoop(id: 'body', steps: ['work', 'next'], maxIterations: 2, exitGate: 'loop.body.iteration == 1'),
        ],
      );
      final run = h.makeRun(definition);
      await repository.insert(run);
      var dispatches = 0;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        dispatches++;
        await h.completeTaskWithOutcome(e.taskId, outcome: 'succeeded', tokenCount: 5);
        if (dispatches == 1) kv.failNextSessionRead = true;
      });
      addTearDown(sub.cancel);
      await h.executor.execute(run, definition, WorkflowContext()..['items'] = ['A']);
      final saved = repository.running.firstWhere(
        (r) => (r.contextJson['data'] as Map?)?['_loop.body.foreach.fe[0].stepId'] == 'next',
      );
      await repository.update(saved);
      await h.makeExecutor().execute(
        saved,
        definition,
        WorkflowContext.fromJson(saved.contextJson),
        startCursor: saved.executionCursor,
      );
      final stopped = (await repository.getById(run.id))!;
      expect(dispatches, 1, reason: 'the first task spent the entire budget');
      expect(stopped.totalTokens, 5);
      expect(stopped.errorMessage, contains('budget exceeded'));
    });

    test('writes executionCursor to DB after each iteration (crash-recovery checkpoint)', () async {
      final definition = h.makeDefinition(
        steps: [
          WorkflowStep(
            id: 'fe',
            name: 'FE',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            maxParallel: 1,
            foreachSteps: ['child'],
            outputs: {'results': OutputConfig()},
          ),
          const WorkflowStep(id: 'child', name: 'Child', prompts: ['Do item']),
        ],
      );

      final run = h.makeRun(definition);
      await h.repository.insert(run);

      WorkflowExecutionCursor? midRunCursor;
      final iterSub = h.eventBus.on<MapIterationCompletedEvent>().where((e) => e.iterationIndex == 0).listen((e) async {
        await Future<void>.delayed(Duration.zero);
        final snap = await h.repository.getById('run-1');
        midRunCursor = snap?.executionCursor;
      });

      final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        await h.completeTask(e.taskId);
      });

      final context = WorkflowContext()..['items'] = ['x', 'y', 'z'];
      await h.executor.execute(run, definition, context);
      await Future.wait([iterSub.cancel(), taskSub.cancel()]);

      expect(midRunCursor, isNotNull, reason: 'foreach step must write executionCursor to DB after each iteration');
      expect(midRunCursor?.nodeType, equals(WorkflowExecutionCursorNodeType.foreach));
      expect(midRunCursor?.nodeId, equals('fe'));
      expect(midRunCursor?.completedIndices, contains(0));
    });

    test('resumes from executionCursor and replays only incomplete foreach items', () async {
      final definition = h.makeDefinition(
        steps: [
          WorkflowStep(
            id: 'fe',
            name: 'FE',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            foreachSteps: ['child'],
            outputs: {'results': OutputConfig()},
          ),
          const WorkflowStep(id: 'child', name: 'Child', prompts: ['Do item']),
        ],
      );

      final seedCursor = WorkflowExecutionCursor.foreach(
        stepId: 'fe',
        stepIndex: 0,
        totalItems: 3,
        completedIndices: [0],
        resultSlots: [<String, dynamic>{}, null, null],
      );
      final run = h
          .makeRun(definition)
          .copyWith(
            executionCursor: seedCursor,
            contextJson: {
              'items': ['x', 'y', 'z'],
              '_foreach.current.stepId': 'fe',
              '_foreach.current.total': 3,
              '_foreach.current.completedIndices': [0],
              '_foreach.current.failedIndices': <int>[],
              '_foreach.current.cancelledIndices': <int>[],
            },
          );
      await h.repository.insert(run);

      var taskCount = 0;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        taskCount++;
        await Future<void>.delayed(Duration.zero);
        await h.completeTask(e.taskId);
      });

      final context = WorkflowContext()..['items'] = ['x', 'y', 'z'];
      await h.executor.execute(run, definition, context, startCursor: seedCursor);
      await sub.cancel();

      expect(taskCount, 2, reason: 'completed item 0 must not be replayed');
      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.completed));
    });

    test('resumes in-flight foreach iteration at next incomplete child step', () async {
      final definition = h.makeDefinition(
        steps: [
          WorkflowStep(
            id: 'fe',
            name: 'FE',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            foreachSteps: ['implement', 'quick-review'],
            outputs: {'results': OutputConfig()},
          ),
          const WorkflowStep(
            id: 'implement',
            name: 'Implement',
            prompts: ['Implement item'],
            outputs: {'story_result': OutputConfig()},
          ),
          const WorkflowStep(
            id: 'quick-review',
            name: 'Quick Review',
            prompts: ['Review item'],
            inputs: ['story_result'],
            continueSession: 'implement',
          ),
        ],
      );

      final seedCursor = WorkflowExecutionCursor.foreach(
        stepId: 'fe',
        stepIndex: 0,
        totalItems: 2,
        resultSlots: [null, null],
        completedSubStepIdsByIndex: const {
          0: ['implement'],
        },
      );
      final run = h
          .makeRun(definition)
          .copyWith(
            executionCursor: seedCursor,
            contextJson: {
              'items': ['x', 'y'],
              'implement[0].story_result': 'preserved story result',
              'implement[0].sessionId': 'implement-session-0',
              'implement[0].providerSessionId': 'provider-session-0',
              'implement[0].implement.providerSessionId': 'provider-session-0',
              'implement[0].status': 'accepted',
              'implement[0].tokenCount': 1,
              '_foreach.current.stepId': 'fe',
              '_foreach.current.total': 2,
              '_foreach.current.completedIndices': <int>[],
              '_foreach.current.failedIndices': <int>[],
              '_foreach.current.cancelledIndices': <int>[],
              '_foreach.fe.completedSubStepIdsByIndex': {
                '0': ['implement'],
              },
            },
          );
      await h.repository.insert(run);

      var taskCount = 0;
      Task? resumedQuickReviewTask;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        taskCount++;
        await Future<void>.delayed(Duration.zero);
        final task = await h.taskService.get(e.taskId);
        if (task?.stepIndex == 1) {
          final session = await h.sessionService.createSession(type: SessionType.task);
          await h.taskService.updateFields(e.taskId, sessionId: session.id);
        } else {
          resumedQuickReviewTask ??= task;
        }
        await h.completeTask(e.taskId);
      });

      final context = WorkflowContext()
        ..['items'] = ['x', 'y']
        ..['implement[0].story_result'] = 'preserved story result'
        ..['implement[0].sessionId'] = 'implement-session-0'
        ..['implement[0].providerSessionId'] = 'provider-session-0'
        ..['implement[0].implement.providerSessionId'] = 'provider-session-0'
        ..['implement[0].status'] = 'accepted'
        ..['implement[0].tokenCount'] = 1
        ..['_foreach.fe.completedSubStepIdsByIndex'] = {
          '0': ['implement'],
        };
      await h.executor.execute(run, definition, context, startCursor: seedCursor);
      await sub.cancel();

      expect(taskCount, 3, reason: 'implement[0] must be preserved while quick-review[0] and item 1 run');
      expect(resumedQuickReviewTask?.description, contains('preserved story result'));
      expect(resumedQuickReviewTask?.configJson['_continueSessionId'], 'implement-session-0');
      expect(resumedQuickReviewTask?.workflowStepExecution?.providerSessionId, 'provider-session-0');
      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.completed));
      final results = finalRun?.contextJson['data']?['results'] as List<dynamic>;
      final firstIteration = results.first as Map<Object?, Object?>;
      final restoredImplement = firstIteration['implement'] as Map<Object?, Object?>;
      expect(restoredImplement['story_result'], 'preserved story result');
      expect(restoredImplement, isNot(contains('status')));
      expect(restoredImplement, isNot(contains('tokenCount')));
    });

    test('needsInput in a foreach child records a blocked item without an approval hold', () async {
      // A needsInput child is a recoverable hold (blocked), distinct from a hard
      // failure. With no open dependent declared, it does not pause the run: the
      // blocked item is recorded and independent items still complete.
      final definition = h.makeDefinition(
        steps: [
          WorkflowStep(
            id: 'fe',
            name: 'FE',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            foreachSteps: ['implement', 'quick-review', 'simplify'],
            outputs: {'results': OutputConfig()},
          ),
          const WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement item']),
          const WorkflowStep(id: 'quick-review', name: 'Quick Review', prompts: ['Review item']),
          const WorkflowStep(id: 'simplify', name: 'Simplify', prompts: ['Simplify item']),
        ],
      );

      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final sessionService = SessionService(baseDir: h.sessionsDir);
      final approvalEvents = <WorkflowApprovalRequestedEvent>[];
      final approvalSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalEvents.add);
      var taskCount = 0;
      final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        taskCount++;
        await Future<void>.delayed(Duration.zero);
        if (taskCount == 2) {
          final session = await sessionService.createSession(type: SessionType.task);
          await h.taskService.updateFields(e.taskId, sessionId: session.id);
          await h.seedStepOutcome(e.taskId, outcome: 'needsInput', reason: 'review needs approval');
        }
        await h.completeTask(e.taskId);
      });

      final context = WorkflowContext()..['items'] = ['x', 'y'];
      await h.executor.execute(run, definition, context);
      await Future.wait([taskSub.cancel(), approvalSub.cancel()]);

      expect(approvalEvents, isEmpty, reason: 'a blocked item with no open dependent must not pause the run');
      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.completed));
      expect(finalRun?.contextJson['data']?['step.fe.outcome'], equals('blocked'));
      expect(finalRun?.contextJson['_approval.pending.stepId'], isNull);
    });
  });

  group('loop cursor between rounds', () {
    late _RecordingRunRepository recording;
    late File log;

    setUp(() {
      recording = _RecordingRunRepository();
      h.repository = recording;
      h.executor = h.makeExecutor();
      log = File('${h.tempDir.path}/log')..writeAsStringSync('');
    });

    List<String> ran() => log.readAsLinesSync();

    /// A loop of two bash steps that log their names; `review` ends the loop in the round [passesInRound], and fails
    /// while [broken] exists. Top-level, or with [nested] in a foreach over one item.
    WorkflowDefinition definition({required bool nested, int passesInRound = 9, String broken = '/nonexistent'}) {
      final loop =
          """
  - id: rounds
    name: Rounds
    type: loop
    maxIterations: 2
    entryGate: "ENTER == true"
    exitGate: "review.verdict == passed"
    steps:
      - id: fix
        name: Fix
        type: bash
        script: echo fix >> '${log.path}'
      - id: review
        name: Review
        type: bash
        script: |
          echo review >> '${log.path}'
          test ! -e '$broken' || exit 1
          if [ \$(grep -c review '${log.path}') -ge $passesInRound ]; then printf passed; else printf open; fi
        outputs:
          review.verdict:
            format: text
""";
      final steps = nested
          ? '  - id: items\n    name: Items\n    type: foreach\n    map_over: items\n    onFailure: fail\n    steps:\n'
                '${loop.split('\n').map((line) => '    $line').join('\n')}'
          : loop;
      return WorkflowDefinitionParser().parse("""
name: rounds
description: fixes and reviews in rounds
variables:
  ENTER:
    required: false
    default: "true"
steps:
$steps
  - id: after
    name: After
    type: bash
    script: echo after >> '${log.path}'
""");
    }

    const variables = {'ENTER': 'true'};

    Future<WorkflowRun> runToEnd(WorkflowDefinition definition) async {
      final context = WorkflowContext(
        data: {
          'items': ['A'],
        },
        variables: variables,
      );
      final run = h.makeRun(definition).copyWith(contextJson: context.toJson(), variablesJson: variables);
      await recording.insert(run);
      await h.executor.execute(run, definition, context);
      return (await recording.getById(run.id))!;
    }

    /// Resumes from [snapshot] as a process started after a kill does; the entry gate is met only when [enters].
    Future<WorkflowRun> resume(WorkflowRun snapshot, WorkflowDefinition definition, {bool enters = true}) async {
      log.writeAsStringSync('');
      await recording.update(snapshot.copyWith(status: WorkflowRunStatus.running));
      final context = WorkflowContext.fromJson({
        ...jsonDecode(jsonEncode(snapshot.contextJson)) as Map<String, dynamic>,
        'variables': {'ENTER': '$enters'},
      });
      await h.executor.execute(snapshot, definition, context, startCursor: snapshot.executionCursor);
      return (await recording.getById(snapshot.id))!;
    }

    for (final nested in [false, true]) {
      final where = nested ? 'nested in a foreach' : 'top-level';

      /// The last state the run persisted while its loop stood in [round].
      WorkflowRun lastIn(int round) => recording.running.lastWhere((run) {
        final context = run.contextJson;
        final data = context['data'] as Map;
        return nested
            ? data['_loop.rounds.foreach.items[0].iteration'] == round
            : context['_loop.current.iteration'] == round && run.executionCursor?.nodeId == 'rounds';
      });

      test('a resume after the last round runs no step of the loop again, $where', () async {
        final loop = definition(nested: nested);
        expect((await runToEnd(loop)).status, WorkflowRunStatus.failed);
        expect(ran(), ['fix', 'review', 'fix', 'review']);

        final resumed = await resume(lastIn(2), loop);

        expect(ran(), isEmpty);
        expect(resumed.status, WorkflowRunStatus.failed);
        expect(resumed.errorMessage, contains(nested ? '1 iteration(s) failed' : 'max iterations'));
      });

      test('a resume after the last round does not leave the loop through its entry gate, $where', () async {
        final loop = definition(nested: nested);
        await runToEnd(loop);

        final resumed = await resume(lastIn(2), loop, enters: false);

        expect(ran(), isEmpty);
        expect(resumed.status, WorkflowRunStatus.failed);
      });

      test('a resume after a round that met the exit gate leaves the loop, $where', () async {
        final loop = definition(nested: nested, passesInRound: 1);
        final done = await runToEnd(loop);
        expect(done.status, WorkflowRunStatus.completed, reason: done.errorMessage);
        expect(ran(), ['fix', 'review', 'after']);

        final resumed = await resume(lastIn(1), loop);

        expect(ran(), ['after']);
        expect(resumed.status, WorkflowRunStatus.completed, reason: resumed.errorMessage);
      });
    }

    test('a last step that failed is run again', () async {
      final broken = File('${h.tempDir.path}/broken')..createSync();
      final loop = definition(nested: false, passesInRound: 1, broken: broken.path);
      final failed = await runToEnd(loop);
      expect(failed.status, WorkflowRunStatus.failed);
      expect(failed.executionCursor?.stepId, 'review');

      broken.deleteSync();
      await recording.update(failed.copyWith(status: WorkflowRunStatus.running));
      log.writeAsStringSync('');
      await h.executor.execute(
        failed,
        loop,
        WorkflowContext.fromJson({...failed.contextJson, 'variables': variables}),
        startCursor: failed.executionCursor,
      );

      expect(ran(), ['review', 'after']);
    });
  });
}

/// Keeps every state written while a run was running, for a test that resumes from one a killed process left behind.
final class _RecordingRunRepository extends InMemoryWorkflowRunRepository {
  final running = <WorkflowRun>[];

  @override
  Future<bool> update(WorkflowRun run, {WorkflowRunStatus? expectedStatus, DateTime? expectedUpdatedAt}) async {
    final written = await super.update(run, expectedStatus: expectedStatus, expectedUpdatedAt: expectedUpdatedAt);
    if (written && run.status == WorkflowRunStatus.running) running.add(run);
    return written;
  }
}
