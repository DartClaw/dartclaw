@Tags(['component'])
library;

import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        OnErrorPolicy,
        OnFailurePolicy,
        OutputConfig,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowRun,
        WorkflowStep,
        WorkflowTaskType;
import 'package:test/test.dart';

import 'foreach_iteration_runner_test_support.dart';
import 'workflow_executor_test_support.dart';

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  WorkflowDefinition definition(String completedPath, String readyDir, {required OnErrorPolicy onError}) =>
      h.makeDefinition(
        steps: [
          const WorkflowStep(
            id: 'items',
            name: 'Items',
            taskType: WorkflowTaskType.foreach,
            mapOver: 'items',
            maxParallel: 2,
            foreachSteps: ['prepare', 'process'],
            onFailure: OnFailurePolicy.continueWorkflow,
          ),
          WorkflowStep(
            id: 'prepare',
            name: 'Prepare',
            taskType: WorkflowTaskType.bash,
            prompts: ["printf '%s' {{context.map.item}} >> '$completedPath'"],
          ),
          WorkflowStep(
            id: 'process',
            name: 'Process',
            taskType: WorkflowTaskType.bash,
            prompts: ['test -f $readyDir/{{context.map.item}}'],
            onError: onError,
          ),
          const WorkflowStep(
            id: 'after',
            name: 'After',
            taskType: WorkflowTaskType.bash,
            prompts: ['printf done'],
            entryGate: 'items.status == success',
          ),
        ],
      );

  test('foreach pause preserves successful items and child steps across resume', () async {
    final completedPath = '${h.tempDir.path}/completed';
    final readyDir = '${h.tempDir.path}/ready';
    Directory(readyDir).createSync();
    File('$readyDir/a').writeAsStringSync('ready');
    final workflow = definition(completedPath, readyDir, onError: OnErrorPolicy.pause);
    final run = h.makeRun(workflow);
    await h.repository.insert(run);
    await h.executor.execute(
      run,
      workflow,
      WorkflowContext(
        data: {
          'items': ['a', 'b'],
        },
      ),
    );
    final paused = (await h.repository.getById(run.id))!;
    expect(paused.status, WorkflowRunStatus.paused, reason: '${paused.contextJson}');
    expect(paused.errorMessage, contains('code 1'));
    expect(File(completedPath).readAsStringSync().split('').toSet(), {'a', 'b'});
    final before = File(completedPath).readAsStringSync();
    File('$readyDir/b').writeAsStringSync('ready');
    final running = paused.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(running);
    await h.executor.execute(
      running,
      workflow,
      WorkflowContext.fromJson(paused.contextJson),
      startFromStepIndex: paused.currentStepIndex,
      startCursor: paused.executionCursor,
    );
    final completed = (await h.repository.getById(run.id))!;
    expect(completed.status, WorkflowRunStatus.completed);
    expect(File(completedPath).readAsStringSync(), before);
  });

  test('foreach continue records a failed last child and settles the item on its remaining children', () async {
    final completedPath = '${h.tempDir.path}/completed';
    final readyDir = '${h.tempDir.path}/ready';
    Directory(readyDir).createSync();
    File('$readyDir/a').writeAsStringSync('ready');
    final workflow = definition(completedPath, readyDir, onError: OnErrorPolicy.continueWorkflow);
    final run = h.makeRun(workflow);
    await h.repository.insert(run);
    await h.executor.execute(
      run,
      workflow,
      WorkflowContext(
        data: {
          'items': ['a', 'b'],
        },
      ),
    );
    final completed = (await h.repository.getById(run.id))!;
    expect(completed.status, WorkflowRunStatus.completed);
    final data = completed.contextJson['data'] as Map;
    expect(data['process[1].status'], 'failed', reason: '${completed.contextJson}');
    expect(data['step.items.outcome'], isNot('failed'));
  });

  group('onError on a direct foreach child', () {
    WorkflowDefinition checkThenFix(String fixLog, {OnErrorPolicy? onError}) => h.makeDefinition(
      steps: [
        const WorkflowStep(
          id: 'items',
          name: 'Items',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['check', 'fix'],
        ),
        WorkflowStep(
          id: 'check',
          name: 'Check',
          taskType: WorkflowTaskType.bash,
          prompts: ['printf check-out-{{context.map.item}}; test {{context.map.item}} != b'],
          onError: onError,
        ),
        WorkflowStep(
          id: 'fix',
          name: 'Fix',
          taskType: WorkflowTaskType.bash,
          prompts: [
            "printf '%s:%s:%s\\n' {{context.map.item}} {{context.check.exitCode}} {{context.check.stdout}} >> '$fixLog'",
          ],
          entryGate: 'check.exitCode != 0',
        ),
      ],
    );

    Future<WorkflowRun> runItems(WorkflowDefinition workflow) async {
      final run = h.makeRun(workflow);
      await h.repository.insert(run);
      await h.executor.execute(
        run,
        workflow,
        WorkflowContext(
          data: {
            'items': ['a', 'b'],
          },
        ),
      );
      return (await h.repository.getById(run.id))!;
    }

    test('continue runs the item\'s next child, which reads the failed check\'s exit code and stdout', () async {
      final fixLog = '${h.tempDir.path}/fix.log';
      final finished = await runItems(checkThenFix(fixLog, onError: OnErrorPolicy.continueWorkflow));

      expect(finished.status, WorkflowRunStatus.completed, reason: finished.errorMessage);
      expect(File(fixLog).readAsLinesSync(), ['b:1:check-out-b']);
      final data = finished.contextJson['data'] as Map;
      expect(data['check[1].status'], 'failed');
      expect(data['fix[1].status'], 'success');
      expect(data['step.items.outcome'], isNot('failed'));
    });

    test('the default policy still fails the item before its next child', () async {
      final fixLog = '${h.tempDir.path}/fix.log';
      final finished = await runItems(checkThenFix(fixLog));

      expect(finished.status, WorkflowRunStatus.failed);
      expect(File(fixLog).existsSync(), isFalse);
      expect((finished.contextJson['data'] as Map)['check[1].status'], 'failed');
    });
  });

  test('foreach child fail is terminal despite controller onFailure continue', () async {
    final completedPath = '${h.tempDir.path}/completed';
    final readyDir = '${h.tempDir.path}/ready';
    Directory(readyDir).createSync();
    final workflow = definition(completedPath, readyDir, onError: OnErrorPolicy.fail);
    final run = h.makeRun(workflow);
    await h.repository.insert(run);
    await h.executor.execute(
      run,
      workflow,
      WorkflowContext(
        data: {
          'items': ['a', 'b', 'c'],
        },
      ),
    );
    final failed = (await h.repository.getById(run.id))!;
    expect(failed.status, WorkflowRunStatus.failed);
    expect((failed.contextJson['data'] as Map)['process[0].status'], 'failed');
    expect(File(completedPath).readAsStringSync(), isNot(contains('c')));
  });

  group('a hard-failed item under onFailure: fail', () {
    // S03 does not depend on S01, so only the stop-dispatch rule keeps it from
    // starting after S01 fails; S02 waits on S01.
    final stories = [
      {'id': 'S01', 'dependencies': <String>[]},
      {
        'id': 'S02',
        'dependencies': <String>['S01'],
      },
      {'id': 'S03', 'dependencies': <String>[]},
    ];

    WorkflowDefinition storyForeach({required int maxParallel, WorkflowGitStrategy? gitStrategy}) => WorkflowDefinition(
      name: 'story-foreach',
      description: 'Story foreach that fails on a hard-failed item',
      gitStrategy: gitStrategy,
      steps: [
        WorkflowStep(
          id: 'stories',
          name: 'Stories',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'stories',
          foreachSteps: const ['implement'],
          maxParallel: maxParallel,
          onFailure: OnFailurePolicy.fail,
          outputs: const {'story_results': OutputConfig()},
        ),
        const WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Build {{map.item.id}}']),
      ],
    );

    Future<({WorkflowRun? finalRun, List<String> dispatched})> runFailingS01(WorkflowDefinition definition) async {
      final dispatched = <String>[];
      final result = await h.executeQueuedTasks(
        definition,
        WorkflowContext()..['stories'] = stories,
        completer: (taskId, _) async {
          final itemId = (await h.taskService.get(taskId))!.configJson['displayScope'] as String;
          dispatched.add(itemId);
          await h.completeTaskWithOutcome(
            taskId,
            outcome: itemId == 'S01' ? 'failed' : 'succeeded',
            reason: 'outcome for $itemId',
          );
        },
      );
      return (finalRun: result.finalRun, dispatched: dispatched);
    }

    for (final row in [
      (name: 'serial max_parallel 1', definition: storyForeach(maxParallel: 1)),
      (
        name: 'inline worktree that clamps max_parallel 2',
        definition: storyForeach(
          maxParallel: 2,
          gitStrategy: const WorkflowGitStrategy(
            integrationBranch: false,
            worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
          ),
        ),
      ),
    ]) {
      test('in a ${row.name} foreach dispatches no further item and fails the run', () async {
        final (:finalRun, :dispatched) = await runFailingS01(row.definition);

        expect(dispatched, ['S01'], reason: 'S03 must not start in the checkout S01 left partial work in');
        expect(finalRun?.status, WorkflowRunStatus.failed);
        expect(finalRun?.errorMessage, contains("Foreach step 'stories': 1 iteration(s) failed"));
        expect((finalRun?.contextJson['data'] as Map?)?['_approval.pending.stepId'], isNull);
      });
    }

    test('in a per-map-item fan-out still runs independent items, then holds for the dependent', () async {
      final (:finalRun, :dispatched) = await runFailingS01(storyForeach(maxParallel: 2));

      expect(dispatched, unorderedEquals(['S01', 'S03']));
      expect(finalRun?.status, WorkflowRunStatus.awaitingApproval);
      expect(finalRun?.errorMessage, allOf(contains('S01'), contains('S02')));
    });
  });
}
