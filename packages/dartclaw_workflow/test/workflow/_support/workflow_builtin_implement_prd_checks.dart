import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowDefinition, WorkflowStepCompletedEvent;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../workflow_builtin_test_support.dart';

void implementPrdCheckGateTests(BuiltInWorkflowDriver driver) {
  const gateProject = 'check-gates';
  const gateStories = [
    {'id': 'S01', 'title': 'First story', 'dependencies': <String>[], 'spec_path': 'dev/specs/first.md'},
    {
      'id': 'S02',
      'title': 'Second story',
      'dependencies': ['S01'],
      'spec_path': 'dev/specs/second.md',
    },
  ];

  Directory workspace() {
    driver.ensureProject('gate-worktree');
    return driver.projectDirectory('gate-worktree');
  }

  Future<ExecutionTrace> runChecks({
    void Function(QueuedStep)? observe,
    WorkflowDefinition Function(WorkflowDefinition)? configureDefinition,
    void Function()? onPublish,
  }) async {
    final worktree = workspace();
    return driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-prd.yaml',
      variables: {'FEATURE': 'dev/specs/prd.md', 'PROJECT': gateProject, 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
      configureDefinition: configureDefinition,
      turnAdapter: driver.defaultTurnAdapter(onPublish: onPublish),
      responseForStep: (queued) async {
        observe?.call(queued);
        return switch (queued.stepKey) {
          'discover-plan-state' => StubResponse(
            outputs: const {
              'prd': 'dev/specs/prd.md',
              'plan': 'dev/specs/plan.json',
              'story_specs': {'items': gateStories},
            },
            worktreeJson: {'path': worktree.path, 'branch': 'main'},
          ),
          'fast-check-triage' || 'full-check-triage' => const StubResponse(outputs: {}),
          _ => implementPrdCommonStub(queued, worktreePath: worktree.path),
        };
      },
    );
  }

  group('check gates', () {
    test('repairs the fast check in the serial story workspace before story two', () async {
      final worktree = workspace();
      final order = File(p.join(worktree.path, 'check-order'));
      driver.writeCheck(worktree, 'fast', r'''
printf 'fast\n' >> check-order
if [[ ! -e fixed ]]; then
  printf 'needs repair\n'
  exit 1
fi
''');
      driver.writeCheck(worktree, 'full', r"printf 'full\n' >> check-order");
      final trace = await runChecks(
        observe: (queued) {
          if (queued.stepKey == 'fast-check-triage') File(p.join(worktree.path, 'fixed')).createSync();
          if (const {'review-story', 'fast-check-triage', 'plan-review', 'ship'}.contains(queued.stepKey)) {
            order.writeAsStringSync('${queued.stepKey}\n', mode: FileMode.append);
          }
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(order.readAsLinesSync(), [
        'review-story',
        'fast',
        'fast-check-triage',
        'fast',
        'review-story',
        'fast',
        'plan-review',
        'full',
        'ship',
      ]);
      expect(trace.descriptionsByStep['implement'], everyElement(contains('--no-full-tier')));
      expect(trace.descriptionsByStep['fast-check-triage']!.single, contains('needs repair'));
    });

    test('an exhausted fast check holds before story two and plan review', () async {
      driver.writeCheck(workspace(), 'fast', 'exit 1');
      final trace = await runChecks();

      expect(trace.finalRun?.status, WorkflowRunStatus.awaitingApproval, reason: trace.finalRun?.errorMessage);
      expect(trace.finalRun?.errorMessage, contains('fast-check'));
      expect(trace.count('fast-check-triage'), 3);
      expect(trace.count('implement'), 1);
      expect(trace.count('plan-review'), 0);
      expect(trace.count('ship'), 0);
    });

    test('a timed-out fast check holds without triage or rerun', () async {
      final worktree = workspace();
      final attempts = File(p.join(worktree.path, 'check-attempts'));
      driver.writeCheck(worktree, 'fast', r'''
printf 'fast\n' >> check-attempts
exec sleep 20
''');
      final trace = await runChecks(
        configureDefinition: (definition) => definition.copyWith(
          steps: [
            for (final step in definition.steps) step.id == 'fast-check' ? step.copyWith(timeoutSeconds: 1) : step,
          ],
        ),
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.awaitingApproval, reason: trace.finalRun?.errorMessage);
      expect(trace.finalRun?.errorMessage, contains('fast-check'));
      expect(attempts.readAsLinesSync(), ['fast']);
      expect(trace.count('fast-check-triage'), 0);
      expect(trace.count('implement'), 1);
      expect(trace.count('ship'), 0);
    });

    test('an unstartable end gate fails without triage or publish', () async {
      driver.writeCheck(workspace(), 'full', 'exit 0');
      var published = false;
      final trace = await runChecks(
        configureDefinition: (definition) => definition.copyWith(
          steps: [
            for (final step in definition.steps)
              step.id == 'full-check' ? step.copyWith(workdir: '../outside-workspace') : step,
          ],
        ),
        onPublish: () => published = true,
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('full-check'));
      expect(trace.context['full-check.exitCode'], -1);
      expect(trace.context['full-check-recheck.exitCode'], isNull);
      expect(trace.count('full-check-triage'), 0);
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    for (final (tier, expectedStatus) in [
      ('fast', WorkflowRunStatus.awaitingApproval),
      ('full', WorkflowRunStatus.failed),
    ]) {
      test('an unstartable $tier recheck stops further triage and reruns', () async {
        final worktree = workspace();
        driver.writeCheck(worktree, tier, 'exit 1');
        final rechecks = <WorkflowStepCompletedEvent>[];
        final subscription = driver.harness.eventBus
            .on<WorkflowStepCompletedEvent>()
            .where((event) => event.stepId == '$tier-check-recheck')
            .listen(rechecks.add);
        addTearDown(subscription.cancel);
        var published = false;
        final trace = await runChecks(
          configureDefinition: (definition) => definition.copyWith(
            steps: [
              for (final step in definition.steps)
                step.id == '$tier-check-recheck' ? step.copyWith(workdir: '../outside-workspace') : step,
            ],
          ),
          onPublish: () => published = true,
        );

        expect(trace.finalRun?.status, expectedStatus, reason: trace.finalRun?.errorMessage);
        expect(trace.finalRun?.errorMessage, contains('$tier-check'));
        expect(trace.count('$tier-check-triage'), 1);
        expect(rechecks, hasLength(1));
        expect(trace.count('ship'), 0);
        expect(published, isFalse);
      });
    }

    test('removing the probed full check during plan review blocks ship and publish', () async {
      final worktree = workspace();
      driver.writeCheck(worktree, 'full', 'exit 0');
      final script = File(p.join(worktree.path, '.dartclaw', 'checks', 'full'));
      var published = false;
      final trace = await runChecks(
        observe: (queued) {
          if (queued.stepKey == 'plan-review') script.deleteSync();
        },
        onPublish: () => published = true,
      );

      expect(trace.descriptionsByStep['implement'], hasLength(2));
      expect(trace.descriptionsByStep['implement'], everyElement(contains('--no-full-tier')));
      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.context['full-check.stderr'], contains('Missing required .dartclaw/checks/full'));
      expect(trace.count('full-check-triage'), 3);
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    test('an exhausted end gate fails before ship and publish', () async {
      driver.writeCheck(workspace(), 'full', 'exit 1');
      var published = false;
      final trace = await runChecks(onPublish: () => published = true);

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('full-check'));
      expect(trace.count('full-check-triage'), 3);
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    test('absent scripts record each skip and keep the exec-plan full tier', () async {
      final trace = await runChecks();

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.context['full_check_result'], contains('missing .dartclaw/checks/full'));
      final results = trace.context['story_results'] as List<Object?>;
      expect(results, hasLength(2));
      for (final result in results.cast<Map<String, Object?>>()) {
        expect(result['fast-check'], containsPair('fast_check_result', contains('missing .dartclaw/checks/fast')));
      }
      expect(trace.descriptionsByStep['implement'], everyElement(isNot(contains('--no-full-tier'))));
      expect(trace.count('fast-check-triage'), 0);
      expect(trace.count('full-check-triage'), 0);
      expect(trace.count('ship'), 1);
    });
  });
}
