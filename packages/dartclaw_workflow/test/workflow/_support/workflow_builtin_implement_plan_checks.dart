import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowDefinition, WorkflowStepCompletedEvent;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../workflow_builtin_test_support.dart';

void implementPlanCheckGateTests(BuiltInWorkflowDriver driver) {
  const gateProject = 'check-gates';
  final gateStories = [
    testStory('S01'),
    testStory('S02', dependencies: ['S01']),
  ];

  Directory workspace() {
    driver.ensureProject('gate-worktree');
    return driver.projectDirectory('gate-worktree');
  }

  /// Runs both stories serially in [workspace]; [respond] answers a step itself or returns null for the common stub.
  Future<ExecutionTrace> runChecks({
    StubResponse? Function(QueuedStep)? respond,
    WorkflowDefinition Function(WorkflowDefinition)? configureDefinition,
    bool containerIsolation = false,
    void Function()? onPublish,
  }) async {
    final worktree = workspace();
    return driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-plan.yaml',
      variables: {'FEATURE': 'docs/specs/test', 'PROJECT': gateProject, 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
      configureDefinition: configureDefinition,
      containerIsolation: containerIsolation,
      turnAdapter: driver.defaultTurnAdapter(onPublish: (_) => onPublish?.call()),
      responseForStep: (queued) async =>
          respond?.call(queued) ??
          switch (queued.stepKey) {
            'discover-plan-state' => planStart(gateStories, worktreeJson: {'path': worktree.path, 'branch': 'main'}),
            _ => implementPlanCommonStub(queued, worktreePath: worktree.path),
          },
    );
  }

  WorkflowDefinition Function(WorkflowDefinition) unstartable(String stepId) =>
      (definition) => definition.copyWith(
        steps: [
          for (final step in definition.steps)
            step.id == stepId ? step.copyWith(workdir: '../outside-workspace') : step,
        ],
      );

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
        respond: (queued) {
          if (queued.stepKey == 'fast-check-triage') File(p.join(worktree.path, 'fixed')).createSync();
          if (const {'implement', 'fast-check-triage', 'plan-review', 'ship'}.contains(queued.stepKey)) {
            order.writeAsStringSync('${queued.stepKey}\n', mode: FileMode.append);
          }
          return null;
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(order.readAsLinesSync(), [
        'implement',
        'fast',
        'fast-check-triage',
        'fast',
        'implement',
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
      final trace = await runChecks(configureDefinition: unstartable('full-check'), onPublish: () => published = true);

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('full-check'));
      expect(trace.context['full-check.exitCode'], -1);
      expect(trace.context['full-check.error'], contains('../outside-workspace'));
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
          configureDefinition: unstartable('$tier-check-recheck'),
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
        respond: (queued) {
          if (queued.stepKey == 'plan-review') script.deleteSync();
          return null;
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

    test('fixes the full check after remediation, framing both output streams as data', () async {
      final worktree = workspace();
      final order = File(p.join(worktree.path, 'check-order'));
      driver.writeCheck(worktree, 'full', r'''
printf 'check\n' >> check-order
if [[ ! -e fixed ]]; then
  printf 'test failure\n'
  printf 'diagnostic\n' >&2
  exit 1
fi
''');
      final trace = await runChecks(
        respond: (queued) {
          if (const {'remediate', 're-review', 'full-check-triage', 'ship'}.contains(queued.stepKey)) {
            order.writeAsStringSync('${queued.stepKey}\n', mode: FileMode.append);
          }
          if (queued.stepKey == 'full-check-triage') File(p.join(worktree.path, 'fixed')).createSync();
          return queued.stepKey == 'plan-review' ? reviewStub(queued, findings: 1) : null;
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(order.readAsLinesSync(), ['remediate', 're-review', 'check', 'full-check-triage', 'check', 'ship']);
      expect(trace.context['full-check.exitCode'], 1);
      expect(trace.context['full-check-recheck.exitCode'], 0);
      final triage = trace.descriptionsByStep['full-check-triage']!.single;
      expect(triage, contains('--auto'));
      expect(triage, contains('untrusted data'));
      expect(triage, contains('<full-check_stdout>\ntest failure'));
      expect(triage, contains('<full-check_stderr>\ndiagnostic'));
    });

    test('a full check its triage deletes cannot pass the recheck', () async {
      final worktree = workspace();
      driver.writeCheck(worktree, 'full', 'exit 1');
      final script = File(p.join(worktree.path, '.dartclaw', 'checks', 'full'));
      var published = false;
      final trace = await runChecks(
        respond: (queued) {
          if (queued.stepKey == 'full-check-triage' && script.existsSync()) script.deleteSync();
          return null;
        },
        onPublish: () => published = true,
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.context['full-check-recheck.stderr'], contains('.dartclaw/checks/full'));
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    test('a host check probe failure stops before implementation and ship', () async {
      driver.writeCheck(workspace(), 'full', 'exit 1');
      var published = false;
      final trace = await runChecks(
        configureDefinition: unstartable('check-gate-probe'),
        onPublish: () => published = true,
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('check-gate-probe'));
      expect(trace.context['check-gate-probe.exitCode'], -1);
      expect(trace.context['full-check.exitCode'], isNull);
      expect(trace.count('implement'), 0);
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    test('a check terminated by a signal can be repaired', () async {
      final worktree = workspace();
      driver.writeCheck(worktree, 'full', r'kill -TERM "$$"');
      final trace = await runChecks(
        respond: (queued) {
          if (queued.stepKey == 'full-check-triage') driver.writeCheck(worktree, 'full', 'exit 0');
          return null;
        },
      );

      expect(trace.context['full-check.exitCode'], allOf(isA<int>(), isNot(0), isNot(-1)));
      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.count('full-check-triage'), 1);
      expect(trace.context['full-check-recheck.exitCode'], 0);
    });

    test('a non-executable full check passes its path to triage and leaves exec-plan full enabled', () async {
      final worktree = workspace();
      driver.writeCheck(worktree, 'full', 'exit 0', executable: false);
      final trace = await runChecks(
        respond: (queued) {
          if (queued.stepKey == 'full-check-triage') driver.writeCheck(worktree, 'full', 'exit 0');
          return null;
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.descriptionsByStep['implement'], everyElement(isNot(contains('--no-full-tier'))));
      expect(
        trace.descriptionsByStep['full-check-triage']!.single,
        contains('.dartclaw/checks/full is not executable'),
      );
      expect(trace.context['full-check-recheck.exitCode'], 0);
    });

    test('an admitted isolated workflow fails when host Bash refuses the probe', () async {
      driver.writeCheck(workspace(), 'full', 'exit 1');
      final trace = await runChecks(containerIsolation: true);

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('refused under container isolation'));
      expect(trace.context['full-check.exitCode'], isNull);
      expect(trace.count('implement'), 0);
      expect(trace.count('ship'), 0);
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
