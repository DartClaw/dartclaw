// Focused component tests for loop step runner behavior.
// The existing loop_execution_test.dart covers the full feature matrix;
// these tests are additive for fast regression localization.
@Tags(['component'])
library;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OnErrorPolicy,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowExecutionCursorNodeType,
        WorkflowExecutionSurfaceHold,
        WorkflowGitException,
        WorkflowGitPublishResult,
        WorkflowGitStrategy,
        WorkflowLoop,
        WorkflowPublishStatus,
        WorkflowRun,
        WorkflowStep,
        WorkflowStepCompletedEvent,
        WorkflowTaskType,
        WorkflowTurnAdapter,
        WorkflowVariable;
import 'package:dartclaw_workflow/src/workflow/workflow_run_repository.dart' show WorkflowRunOwnershipLost;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  test('empty loop body with maxIterations=1 completes without tasks', () async {
    // A loop with steps that reference non-existent step IDs is not valid,
    // so instead: single step, exits on iteration 1.
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 's1', name: 'S1', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['s1'], maxIterations: 1, exitGate: 'loop.l1.iteration == 1'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    // Executes exactly once (maxIterations=1, gate passes on iter 1).
    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('single-step loop runs all iterations before continuing', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
        const WorkflowStep(id: 'after', name: 'After', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 3, exitGate: 'loop.l1.iteration == 2'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    // 2 loop iterations + 1 sequential after = 3 tasks total.
    expect(taskCount, equals(3));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('maxIterations circuit breaker: fails run when gate never passes', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 2, exitGate: 'never == true'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('max iterations'));
  });

  test('onMaxIterations: continue advances to the next step on exhaustion (TI04)', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
        const WorkflowStep(id: 'after', name: 'After', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(
          id: 'l1',
          steps: ['ls'],
          maxIterations: 2,
          exitGate: 'never == true',
          onMaxIterations: WorkflowLoop.onMaxIterationsContinue,
        ),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    // 2 loop iterations (gate never passes) + 1 sequential 'after' = 3 tasks;
    // the run completes instead of failing at the loop.
    expect(taskCount, equals(3));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('default fail policy still fails before the following step on exhaustion (TI04)', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
        const WorkflowStep(id: 'after', name: 'After', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 2, exitGate: 'never == true'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    // 2 loop iterations only; the run fails at the loop, the 'after' step never runs.
    expect(taskCount, equals(2));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
  });

  group('a review loop that runs out of iterations', () {
    const integrationBranch = 'dartclaw/workflow/run-1/integration';
    const definition = WorkflowDefinition(
      name: 'review-loop',
      description: 'A remediation loop whose reviews keep their gating findings',
      gitStrategy: WorkflowGitStrategy(integrationBranch: true, publish: true, publishWhen: 'PUBLISH == true'),
      variables: {
        'PROJECT': WorkflowVariable(required: false),
        'BRANCH': WorkflowVariable(required: false),
        'BASE_BRANCH': WorkflowVariable(required: false),
        'PUBLISH': WorkflowVariable(required: false),
      },
      steps: [
        WorkflowStep(id: 'remediate', name: 'Remediate', taskType: WorkflowTaskType.bash, prompts: ['true']),
        WorkflowStep(id: 'ship', name: 'Ship', taskType: WorkflowTaskType.bash, prompts: ['true']),
      ],
      loops: [
        WorkflowLoop(
          id: 'remediation-loop',
          steps: ['remediate'],
          maxIterations: 3,
          exitGate: 'plan-review.gating_findings_count == 0 && architecture-review.gating_findings_count == 0',
          onMaxIterations: WorkflowLoop.onMaxIterationsFailAndPush,
        ),
      ],
    );
    const counts = {'plan-review.gating_findings_count': 2, 'architecture-review.gating_findings_count': 1};

    WorkflowDefinition withLoop(Map<String, Object?> changes) => WorkflowDefinition.fromJson({
      ...definition.toJson(),
      'loops': [
        {...definition.loops.single.toJson(), ...changes},
      ],
    });

    late List<({String branch, String? base, bool pushOnly, bool pullRequest})> pushes;
    late List<String> cleanedUp;

    setUp(() {
      pushes = [];
      cleanedUp = [];
    });

    WorkflowTurnAdapter host(
      WorkflowPublishStatus status, {
      String? error,
      List<String> heldPaths = const [],
      List<String> uncommitted = const [],
      Future<void> Function()? onPush,
    }) => standardTurnAdapter(
      integrationBranch: integrationBranch,
      publishWorkflowBranch:
          ({
            required runId,
            required projectId,
            required branch,
            required pullRequestBase,
            required pushOnly,
            pullRequest,
          }) async {
            pushes.add((branch: branch, base: pullRequestBase, pushOnly: pushOnly, pullRequest: pullRequest != null));
            await onPush?.call();
            return WorkflowGitPublishResult(
              status: status,
              branch: branch,
              remote: status == WorkflowPublishStatus.success ? 'origin' : '',
              prUrl: '',
              error: error,
              heldPaths: heldPaths,
              heldCandidate: heldPaths.isEmpty ? null : 'candidate-1',
            );
          },
      uncommittedWorktrees: ({required runId, required projectId}) async => uncommitted,
      cleanupWorkflowGit: ({required runId, required projectId, required status, required preserveWorktrees}) async =>
          cleanedUp.add(status),
    );

    Future<WorkflowRun> insertRun(WorkflowDefinition definition, {required String choice}) async {
      final variables = {
        'PROJECT': 'my-project',
        'BRANCH': 'main',
        'BASE_BRANCH': 'develop',
        // The recorded choice decides, whatever its condition would say now.
        'PUBLISH': choice == 'publish' ? 'false' : 'true',
      };
      final context = WorkflowContext(data: {...counts, 'publish.choice': choice}, variables: variables);
      final run = h.makeRun(definition).copyWith(contextJson: context.toJson(), variablesJson: variables);
      await h.repository.insert(run);
      return run;
    }

    Future<WorkflowRun> runToCap(
      WorkflowTurnAdapter? adapter, {
      WorkflowDefinition definition = definition,
      String choice = 'publish',
    }) async {
      final run = await insertRun(definition, choice: choice);
      await h
          .makeExecutor(turnAdapter: adapter)
          .execute(run, definition, WorkflowContext.fromJson({...run.contextJson, 'variables': run.variablesJson}));
      final settled = (await h.repository.getById(run.id))!;
      expect(settled.status, WorkflowRunStatus.failed);
      expect(_contextData(settled), isNot(contains('ship.status')));
      return settled;
    }

    test('a top-level cap failure names the gating counts and the branch', () async {
      final failing = withLoop({'onMaxIterations': WorkflowLoop.onMaxIterationsFail});

      final run = await runToCap(host(WorkflowPublishStatus.success), definition: failing);

      expect(
        run.errorMessage,
        "Loop 'remediation-loop' reached max iterations (3). Exit condition not met: "
        'plan-review.gating_findings_count == 0 && architecture-review.gating_findings_count == 0. '
        '3 gating findings remain (plan-review.gating_findings_count: 2, architecture-review.gating_findings_count: 1). '
        'The work is on branch "$integrationBranch". Correct the failure on that branch and start a new run.',
      );
      expect(pushes, isEmpty);
      expect(cleanedUp, ['failed']);
    });

    test('a cap failure whose gate reads no gating count names the branch alone', () async {
      final run = await runToCap(
        host(WorkflowPublishStatus.success),
        definition: withLoop({'exitGate': 'done == true'}),
        choice: 'local',
      );

      expect(run.errorMessage, allOf(contains('"$integrationBranch"'), isNot(contains('gating finding'))));
    });

    test('fail-and-push pushes the branch of a run that chose publishing', () async {
      final run = await runToCap(host(WorkflowPublishStatus.success));

      expect(pushes, [(branch: integrationBranch, base: 'develop', pushOnly: true, pullRequest: false)]);
      expect(
        run.errorMessage,
        allOf(
          contains('remediation-loop'),
          contains('3 gating findings remain'),
          contains('"$integrationBranch", pushed to "origin" without a pull request.'),
          endsWith('start a new run.'),
        ),
      );
      expect(
        _contextData(run),
        allOf(
          containsPair('publish.status', 'success'),
          containsPair('publish.branch', integrationBranch),
          containsPair('publish.remote', 'origin'),
          isNot(contains('publish.pr_url')),
          isNot(contains('publish.error')),
        ),
      );
      expect(cleanedUp, ['failed']);
    });

    test('fail-and-push pushes nothing for a run that ends locally', () async {
      final run = await runToCap(host(WorkflowPublishStatus.success), choice: 'local');

      expect(pushes, isEmpty);
      expect(_contextData(run), isNot(contains('publish.status')));
      expect(
        run.errorMessage,
        allOf(contains('3 gating findings remain'), contains('"$integrationBranch"'), isNot(contains('pushed'))),
      );
    });

    test('fail-and-push reports a held push and leaves the run failed', () async {
      final run = await runToCap(
        host(WorkflowPublishStatus.held, heldPaths: const ['.mcp.json', 'AGENTS.md'], uncommitted: const ['/wt/run-1']),
      );

      expect(
        run.errorMessage,
        allOf(
          contains('held for review and the branch stays local: it changes .mcp.json, AGENTS.md.'),
          contains('Uncommitted changes are kept in "/wt/run-1".'),
          isNot(contains('pushed to')),
        ),
      );
      expect(_contextData(run), containsPair('publish.status', 'held'));
      expect(WorkflowExecutionSurfaceHold.read(run.contextJson), isNull);
      expect(jsonEncode(run.contextJson), isNot(contains('candidate-1')));
    });

    test('fail-and-push reports a failed push with its detail and the worktree it leaves', () async {
      final run = await runToCap(
        host(WorkflowPublishStatus.failed, error: 'the remote refused the push', uncommitted: const ['/wt/run-1']),
      );

      expect(
        run.errorMessage,
        allOf(
          contains('Its push failed and the branch stays local: the remote refused the push. Correct the failure'),
          endsWith('Uncommitted changes are kept in "/wt/run-1".'),
        ),
      );
      expect(
        _contextData(run),
        allOf(
          containsPair('publish.status', 'failed'),
          containsPair('publish.error', 'the remote refused the push'),
          containsPair('publish.branch', integrationBranch),
        ),
      );
    });

    test('fail-and-push records a push that throws, or that no host can make, as failed', () async {
      final thrown = await runToCap(
        host(WorkflowPublishStatus.success, onPush: () => throw const WorkflowGitException('cannot commit')),
      );

      expect(thrown.errorMessage, allOf(contains('the branch stays local'), contains('cannot commit')));
      expect(
        _contextData(thrown),
        allOf(containsPair('publish.status', 'failed'), containsPair('publish.error', contains('cannot commit'))),
      );

      await h.repository.delete(thrown.id);
      final hostless = await runToCap(standardTurnAdapter(integrationBranch: integrationBranch));

      expect(hostless.errorMessage, contains('host publish callback is not configured'));
      expect(_contextData(hostless), containsPair('publish.status', 'failed'));
    });

    test('a run cancelled in its last iteration pushes nothing', () async {
      final cancelling = withLoop({'maxIterations': 1});
      final run = await insertRun(cancelling, choice: 'publish');
      final sub = h.eventBus.on<WorkflowStepCompletedEvent>().listen((_) async {
        final current = (await h.repository.getById(run.id))!;
        await h.repository.update(current.copyWith(status: WorkflowRunStatus.cancelled));
      });
      addTearDown(sub.cancel);

      await expectLater(
        h
            .makeExecutor(turnAdapter: host(WorkflowPublishStatus.success))
            .execute(run, cancelling, WorkflowContext.fromJson({...run.contextJson, 'variables': run.variablesJson})),
        throwsA(isA<WorkflowRunOwnershipLost>()),
      );

      expect(pushes, isEmpty);
      expect((await h.repository.getById(run.id))!.status, WorkflowRunStatus.cancelled);
    });
  });

  test('step failure inside loop fails the run', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 3, exitGate: 'ls.status == accepted'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId, status: TaskStatus.failed);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
  });

  test('cancelled top-level loop body task pauses at the loop cursor without git cleanup', () async {
    final cleanupCalls = <String>[];
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        cleanupWorkflowGit: ({required runId, required projectId, required status, required preserveWorktrees}) async {
          cleanupCalls.add(status);
        },
      ),
    );
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 3, exitGate: 'ls.status == accepted'),
      ],
    );
    // PROJECT arms the cleanup callback path: without it the cleanup seam
    // no-ops and the "not invoked" assertion would pass vacuously.
    final run = h.makeRun(definition).copyWith(variablesJson: const {'PROJECT': 'proj'});
    await h.repository.insert(run);

    var taskCount = 0;
    final completedEvents = <WorkflowStepCompletedEvent>[];
    final completedSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen(completedEvents.add);
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId, status: TaskStatus.cancelled);
    });

    await executor.execute(run, definition, WorkflowContext(variables: const {'PROJECT': 'proj'}));
    await sub.cancel();
    await completedSub.cancel();

    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.paused));
    // The pause reason distinguishes a teardown interruption from an approval hold.
    expect(
      finalRun?.errorMessage,
      "Step 'ls' was interrupted by task cancellation; resume re-runs it from its checkpoint.",
    );
    final cursor = finalRun?.executionCursor;
    expect(cursor?.nodeType, equals(WorkflowExecutionCursorNodeType.loop));
    expect(cursor?.nodeId, equals('l1'));
    expect(cursor?.stepId, equals('ls'));
    expect(cursor?.iteration, equals(1));
    expect(completedEvents, hasLength(1));
    expect(completedEvents.single.stepId, 'ls');
    expect(completedEvents.single.success, isFalse);
    expect(completedEvents.single.outcome, 'cancelled');
    expect(completedEvents.single.taskId, isNotEmpty);
    expect(cleanupCalls, isEmpty, reason: 'teardown pause must not destroy worktrees via cleanupWorkflowGit');
  });

  test('resume after a cancelled top-level loop pause re-dispatches the step at the same iteration', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 3, exitGate: 'ls.status == accepted'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var cancelNext = true;
    final taskTitles = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      taskTitles.add(task?.title ?? '');
      if (cancelNext) {
        cancelNext = false;
        await h.completeTask(e.taskId, status: TaskStatus.cancelled);
      } else {
        await h.completeTask(e.taskId);
      }
    });

    await h.executor.execute(run, definition, WorkflowContext());

    final pausedRun = await h.repository.getById('run-1');
    expect(pausedRun?.status, equals(WorkflowRunStatus.paused));
    expect(taskTitles, hasLength(1));

    // Resume from the exact persisted state the cancelled pause produced.
    final resumedRun = pausedRun!.copyWith(
      status: WorkflowRunStatus.running,
      errorMessage: null,
      updatedAt: DateTime.now(),
    );
    await h.repository.update(resumedRun);
    final resumedContext = WorkflowContext.fromJson(
      Map<String, dynamic>.from(jsonDecode(jsonEncode(resumedRun.contextJson)) as Map),
    );
    await h.executor.execute(resumedRun, definition, resumedContext, startCursor: resumedRun.executionCursor);
    await sub.cancel();

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
    expect(taskTitles, hasLength(2), reason: 'resume re-dispatches the cancelled step');
    // Both dispatches target the same loop iteration – the checkpoint was not advanced.
    expect(taskTitles[0], contains('l1 iter 1'));
    expect(taskTitles[1], contains('l1 iter 1'));
  });

  test('cancelled body step with onError: continue still pauses instead of continuing the loop', () async {
    // Interruption precedes onError: continue – continuing would dispatch the
    // next body task mid-teardown, defeating the point of the teardown.
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 's1', name: 'S1', prompts: ['p'], onError: OnErrorPolicy.continueWorkflow),
        const WorkflowStep(id: 's2', name: 'S2', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['s1', 's2'], maxIterations: 2, exitGate: 's2.status == accepted'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId, status: TaskStatus.cancelled);
    });

    await h.executor.execute(run, definition, WorkflowContext());
    await sub.cancel();

    expect(taskCount, equals(1), reason: 'the next body step must not be dispatched after a teardown-cancelled task');
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.paused));
    expect(finalRun?.errorMessage, contains("'s1'"));
  });

  test('cancellation during loop stops execution early', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(id: 'l1', steps: ['ls'], maxIterations: 5, exitGate: 'loop.l1.iteration == 5'),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var cancelled = false;
    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      cancelled = true;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, WorkflowContext(), isCancelled: () => cancelled);
    await sub.cancel();

    expect(taskCount, lessThan(5));
  });

  test('entry gate skips loop body when condition is false', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'ls', name: 'LS', prompts: ['p']),
        const WorkflowStep(id: 'after', name: 'After', prompts: ['p']),
      ],
      loops: [
        const WorkflowLoop(
          id: 'l1',
          steps: ['ls'],
          maxIterations: 3,
          entryGate: 'findings > 0',
          exitGate: 'loop.l1.iteration == 1',
        ),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext()..['findings'] = 0;

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    // Entry gate is false: loop body skipped, only 'after' runs = 1 task.
    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });
}

Map<String, dynamic> _contextData(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;
