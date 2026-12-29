import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowApprovalPolicy, WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        TaskStatus,
        WorkflowApprovalRequestedEvent,
        WorkflowGitIntegrationBranchResult,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowPublishChoice,
        WorkflowRun,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowPullRequest,
        workflowFollowUp,
        workflowLocalEndingAvailable,
        workflowLocalEndingUnavailable,
        workflowPublishChoiceKey,
        workflowPublishLocalEndingKey,
        workflowPublishLocalReasonKey;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '_support/workflow_builtin_implement_plan_checks.dart';
import 'workflow_builtin_test_support.dart';
import 'workflow_executor_test_support.dart' show standardTurnAdapter;

void main() {
  final driver = BuiltInWorkflowDriver();
  setUp(driver.setUp);
  tearDown(driver.tearDown);

  implementPlanCheckGateTests(driver);

  const planDir = 'docs/specs/test';
  const reviewSteps = ['plan-review', 'architecture-review', 're-review', 're-architecture-review'];

  /// Runs `implement-plan` on [feature]; [respond] answers a step itself or returns null for the common stub.
  /// [publish] and [baseBranch] are the `PUBLISH` and `BASE_BRANCH` the starter chose, null for none. An [inline] run
  /// is seeded as `WorkflowService.start` writes it.
  Future<ExecutionTrace> run({
    required String feature,
    required StubResponse discovery,
    int maxParallel = 1,
    String? publish,
    String? baseBranch,
    String localEnding = workflowLocalEndingAvailable,
    StubResponse? Function(QueuedStep queued)? respond,
    void Function(WorkflowPullRequest? pullRequest)? onPublish,
    void Function(String? pullRequestBase)? onPublishBase,
    void Function(String branch, String baseRef)? onLand,
    void Function(String branch, {required bool pushOnly})? onPush,
    Future<String?> Function(String branch)? branchSha,
    bool inline = false,
    WorkflowApprovalPolicy approvals = WorkflowApprovalPolicy.manual,
  }) => driver.executeBuiltInWorkflow(
    workflowFileName: 'implement-plan.yaml',
    variables: {
      'FEATURE': feature,
      'PROJECT': 'demo-project',
      'BRANCH': 'main',
      'MAX_PARALLEL': '$maxParallel',
      'PUBLISH': ?publish,
      'BASE_BRANCH': ?baseBranch,
    },
    initialContext: {
      workflowPublishLocalEndingKey: localEnding,
      if (inline) workflowPublishChoiceKey: WorkflowPublishChoice.local.name,
    },
    configureDefinition: inline
        ? (definition) => definition.copyWith(
            gitStrategy: const WorkflowGitStrategy(
              integrationBranch: false,
              worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
            ),
          )
        : null,
    approvals: approvals,
    turnAdapter: driver.defaultTurnAdapter(
      onPublish: onPublish,
      onPublishBase: onPublishBase,
      onLand: onLand,
      onPush: onPush,
      branchSha: branchSha,
    ),
    responseForStep: (queued) async =>
        respond?.call(queued) ??
        switch (queued.stepKey) {
          'discover-plan-state' => discovery,
          _ => implementPlanCommonStub(
            queued,
            storyResult: 'RESULT_${queued.mapIndex}',
            branch: 'story-${queued.mapIndex}',
            worktreePath: maxParallel == 1 ? null : p.join(driver.tempDir.path, 'worktrees', '${queued.mapIndex}'),
          ),
        },
  );

  test(
    "implement-plan runs a plan's open stories in dependency order, then reviews, checks, ships and publishes",
    () async {
      // Fan-out, so only the dependency holds S03 back. Each story has its own worktree; the checks share one log.
      final order = File(p.join(driver.tempDir.path, 'order'))..createSync();
      void log(String entry) => order.writeAsStringSync('$entry\n', mode: FileMode.append);
      for (final index in [0, 1]) {
        driver.writeCheck(
          Directory(p.join(driver.tempDir.path, 'worktrees', '$index')),
          'fast',
          'echo fast >> ${order.path}',
        );
      }
      driver.ensureProject('demo-project');
      driver.writeCheck(driver.projectDirectory('demo-project'), 'full', 'echo full >> ${order.path}');
      WorkflowPullRequest? published;

      final trace = await run(
        feature: planDir,
        discovery: planStart([
          testStory('S02'),
          testStory('S03', dependencies: ['S02']),
        ]),
        maxParallel: 2,
        respond: (queued) {
          log(queued.stepKey == 'implement' ? 'implement ${queued.mapIndex}' : queued.stepKey);
          return queued.stepKey == 'plan-review' ? reviewStub(queued, findings: 1) : null;
        },
        onPublish: (pullRequest) {
          log('publish');
          published = pullRequest;
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(order.readAsLinesSync(), [
        'discover-plan-state',
        'implement 0',
        'fast',
        'implement 1',
        'fast',
        'plan-review',
        'architecture-review',
        'remediate',
        're-review',
        're-architecture-review',
        'full',
        'ship',
        'publish',
      ]);
      final implements = trace.descriptionsByStep['implement']!;
      expect(implements.first, contains(testSpecPath('S02')));
      expect(implements.last, contains(testSpecPath('S03')));
      for (final step in reviewSteps) {
        expect(trace.descriptionsByStep[step]!.single, matches(_reviewOf(testPlanPath)), reason: step);
      }
      expect(trace.descriptionsByStep['ship']!.single, contains(testPlanPath));
      expect(published?.title, 'Ship the feature');
      expect(published?.handoff, isNotNull);

      final storyResults = (trace.context['story_results'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(storyResults.map((result) => (result['implement'] as Map<String, dynamic>)['story_result']), [
        'RESULT_0',
        'RESULT_1',
      ]);
    },
  );

  test('implement-plan on a plan with no open story runs only the plan-level steps, ship and publish', () async {
    final fastRuns = File(p.join(driver.tempDir.path, 'fast-runs'));
    driver.ensureProject('demo-project');
    driver.writeCheck(driver.projectDirectory('demo-project'), 'fast', 'echo fast >> ${fastRuns.path}');
    driver.writeCheck(driver.projectDirectory('demo-project'), 'full', 'echo ran');
    var published = false;

    final trace = await run(feature: planDir, discovery: planStart([]), onPublish: (_) => published = true);

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.queuedStepOrder, ['discover-plan-state', 'plan-review', 'architecture-review', 'ship']);
    expect(trace.descriptionsByStep['plan-review']!.single, matches(_reviewOf(testPlanPath)));
    expect(fastRuns.existsSync(), isFalse);
    expect(trace.context['full_check_result'], contains('ran'));
    expect(published, isTrue);
  });

  test('implement-plan runs a plan whose PRD is null', () async {
    final trace = await run(
      feature: planDir,
      discovery: planStart([testStory('S01')], prd: ''),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.context['prd'], '');
    expect(trace.count('implement'), 1);
    expect(trace.count('ship'), 1);
  });

  test("implement-plan tells ship and publish the run's pull-request base", () async {
    final publishBases = <String?>[];
    final trace = await run(
      feature: planDir,
      discovery: planStart([testStory('S01')]),
      publish: 'true',
      baseBranch: 'feat/0.32',
      onPublishBase: publishBases.add,
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.descriptionsByStep['ship']!.single, contains('$testPlanPath PR base: feat/0.32'));
    expect(publishBases, ['feat/0.32']);
  });

  test("implement-plan on a story's spec implements only that story and reviews its spec", () async {
    final spec = testSpecPath('S02');
    // The plan on disk holds a second open story, which no step may pick up.
    driver.ensureProject('demo-project');
    final project = driver.projectDirectory('demo-project').path;
    File(p.join(project, testPlanPath))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'stories': [
            for (final id in ['S02', 'S03'])
              {'id': id, 'status': 'pending', 'dependsOn': <String>[], 'fis': p.basename(testSpecPath(id))},
          ],
        }),
      );
    for (final id in ['S02', 'S03']) {
      File(p.join(project, testSpecPath(id))).writeAsStringSync('# Story $id\n');
    }
    var published = false;
    final trace = await run(
      feature: spec,
      discovery: storyStart('S02'),
      maxParallel: 2,
      publish: 'true',
      respond: (queued) => queued.stepKey == 'plan-review' ? reviewStub(queued, findings: 1) : null,
      onPublish: (_) => published = true,
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.descriptionsByStep['implement']!.single, contains('--auto  $spec'));
    expect(
      trace.descriptionsByStep.values.expand((descriptions) => descriptions),
      everyElement(isNot(contains(testSpecPath('S03')))),
    );
    for (final step in reviewSteps) {
      expect(trace.descriptionsByStep[step]!.single, matches(_reviewOf(spec)), reason: step);
      expect(trace.descriptionsByStep[step]!.single, isNot(contains('plan.json')), reason: step);
    }
    expect(trace.descriptionsByStep['ship']!.single, contains(testPlanPath));
    expect(published, isTrue);
  });

  test("implement-plan on a done story's spec implements nothing, re-reviews that spec and ends locally", () async {
    final trace = await run(feature: testSpecPath('S02'), discovery: storyStart('S02', done: true));

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.queuedStepOrder, ['discover-plan-state', 'plan-review', 'architecture-review']);
    expect(trace.context['publish.status'], 'local');
    expect(trace.descriptionsByStep['plan-review']!.single, matches(_reviewOf(testSpecPath('S02'))));
  });

  group('implement-plan publishes a plan and ends a story locally unless PUBLISH or the host says otherwise', () {
    for (final (:scope, :publish, :localEnding, :ending) in const [
      (scope: 'plan', publish: null, localEnding: workflowLocalEndingAvailable, ending: _Ending.published),
      (scope: 'story', publish: null, localEnding: workflowLocalEndingAvailable, ending: _Ending.local),
      (scope: 'plan', publish: 'false', localEnding: workflowLocalEndingAvailable, ending: _Ending.local),
      (scope: 'story', publish: 'true', localEnding: workflowLocalEndingAvailable, ending: _Ending.published),
      (scope: 'plan', publish: null, localEnding: workflowLocalEndingUnavailable, ending: _Ending.published),
      (scope: 'story', publish: null, localEnding: workflowLocalEndingUnavailable, ending: _Ending.published),
      (scope: 'plan', publish: 'false', localEnding: workflowLocalEndingUnavailable, ending: _Ending.refused),
    ]) {
      test('$scope start, PUBLISH ${publish ?? 'unset'}, local ending $localEnding: ${ending.name}', () async {
        final published = <WorkflowPullRequest?>[];
        final landed = <(String, String)>[];
        final trace = await run(
          feature: scope == 'plan' ? planDir : testSpecPath('S02'),
          discovery: scope == 'plan' ? planStart([testStory('S02')]) : storyStart('S02'),
          publish: publish,
          localEnding: localEnding,
          onPublish: published.add,
          onLand: (branch, baseRef) => landed.add((branch, baseRef)),
        );

        final finalRun = trace.finalRun!;
        final data = finalRun.contextJson['data'] as Map<String, dynamic>;
        expect(data[workflowPublishLocalEndingKey], localEnding);
        expect(data[workflowPublishLocalReasonKey], isNull);
        switch (ending) {
          case _Ending.published:
            expect(finalRun.status, WorkflowRunStatus.completed, reason: finalRun.errorMessage);
            expect(data[workflowPublishChoiceKey], 'publish');
            expect(data['publish.status'], 'success');
            expect(trace.count('ship'), 1);
            expect(landed, isEmpty);
            final handoff = published.single!.handoff!;
            expect(published.single!.title, 'Ship the feature');
            expect(
              p.join(handoff.directory, 'pull-request.json'),
              File(data['pull_request'] as String).resolveSymbolicLinksSync(),
            );
          case _Ending.local:
            expect(finalRun.status, WorkflowRunStatus.completed, reason: finalRun.errorMessage);
            expect(data[workflowPublishChoiceKey], 'local');
            expect(data['publish.status'], 'local');
            expect(data['publish.branch'], 'main');
            expect(trace.count('implement'), 1);
            expect(trace.count('ship'), 0);
            expect(landed, [('dartclaw/shared/${finalRun.id}', 'main')]);
            expect(published, isEmpty);
          case _Ending.refused:
            expect(finalRun.status, WorkflowRunStatus.failed);
            expect(finalRun.errorMessage, allOf(contains('demo-project'), contains('can only publish')));
            expect(data[workflowPublishChoiceKey], 'local');
            expect(trace.queuedStepOrder, ['discover-plan-state']);
            expect(data['check-gate-probe.exitCode'], isNull);
            expect(landed, isEmpty);
            expect(published, isEmpty);
        }
      });
    }
  });

  test('a discovery refusal fails implement-plan before any implementation', () async {
    const reason =
        'docs/specs/test/prd.md is a PRD. implement-plan accepts the directory of an AndThen plan or the spec file of '
        'one story in it.';
    var published = false;
    final trace = await run(
      feature: 'docs/specs/test/prd.md',
      discovery: const StubResponse(
        outputs: {
          'plan': null,
          'prd': '',
          'story_specs': {'items': <Map<String, Object?>>[]},
          'run_scope': 'plan',
          'review_target': null,
        },
        outcome: 'failed',
        reason: reason,
      ),
      onPublish: (_) => published = true,
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.failed);
    expect(trace.finalRun?.errorMessage, contains(reason));
    expect(trace.queuedStepOrder, ['discover-plan-state']);
    expect(published, isFalse);
  });

  for (final key in const ['plan', 'review_target']) {
    test('a discovery that succeeds with an empty $key fails implement-plan before any implementation', () async {
      final discovery = planStart([testStory('S01')]);
      final trace = await run(
        feature: planDir,
        discovery: StubResponse(outputs: {...discovery.outputs, key: ''}, outcome: 'succeeded', reason: 'classified'),
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('"$key"'));
      expect(trace.queuedStepOrder, ['discover-plan-state']);
    });
  }

  test(
    'a publishing run on a finished plan reviews, remediates, checks, ships and publishes without implementing',
    () async {
      final checks = File(p.join(driver.tempDir.path, 'checks'));
      driver.ensureProject('demo-project');
      for (final tier in ['fast', 'full']) {
        driver.writeCheck(driver.projectDirectory('demo-project'), tier, 'echo $tier >> ${checks.path}');
      }
      final published = <WorkflowPullRequest?>[];

      final trace = await run(
        feature: planDir,
        discovery: planStart([]),
        publish: 'true',
        respond: (queued) => queued.stepKey == 'plan-review' ? reviewStub(queued, findings: 1) : null,
        onPublish: published.add,
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.queuedStepOrder, [
        'discover-plan-state',
        'plan-review',
        'architecture-review',
        'remediate',
        're-review',
        're-architecture-review',
        'ship',
      ]);
      for (final step in reviewSteps) {
        expect(trace.descriptionsByStep[step]!.single, matches(_reviewOf(testPlanPath)), reason: step);
      }
      expect(checks.readAsLinesSync(), ['full']);
      expect(published.single?.title, 'Ship the feature');
      expect(published.single?.handoff, isNotNull);
    },
  );

  group("a blocked ship fails the run with ship's reason whatever outcome it reports", () {
    const reason = 'BLOCKED: S03 is not done';
    for (final (:outcome, :taskStatus, :approvals) in const [
      (outcome: 'failed', taskStatus: TaskStatus.failed, approvals: WorkflowApprovalPolicy.manual),
      (outcome: 'failed', taskStatus: TaskStatus.accepted, approvals: WorkflowApprovalPolicy.manual),
      (outcome: 'needsInput', taskStatus: TaskStatus.accepted, approvals: WorkflowApprovalPolicy.manual),
      (outcome: 'needsInput', taskStatus: TaskStatus.accepted, approvals: WorkflowApprovalPolicy.autoOnStall),
      (outcome: 'needsInput', taskStatus: TaskStatus.accepted, approvals: WorkflowApprovalPolicy.auto),
      (outcome: 'succeeded', taskStatus: TaskStatus.accepted, approvals: WorkflowApprovalPolicy.manual),
    ]) {
      test('$outcome on a task that ends ${taskStatus.name}, approvals ${approvals.yamlValue}', () async {
        final approvalRequests = <WorkflowApprovalRequestedEvent>[];
        final sub = driver.harness.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalRequests.add);
        addTearDown(sub.cancel);
        final published = <WorkflowPullRequest?>[];

        final trace = await run(
          feature: planDir,
          discovery: planStart([]),
          publish: 'true',
          approvals: approvals,
          respond: (queued) => queued.stepKey != 'ship'
              ? null
              : StubResponse(
                  outputs: const {'pull_request': null},
                  outcome: outcome,
                  reason: reason,
                  taskStatus: taskStatus,
                ),
          onPublish: published.add,
        );

        expect(trace.count('ship'), 1);
        expect(trace.finalRun?.status, WorkflowRunStatus.failed);
        expect(trace.finalRun?.errorMessage, contains(reason));
        expect(published, isEmpty);
        expect(approvalRequests, isEmpty);
      });
    }
  });

  test('implement-plan binds project-aware steps to the workflow PROJECT in a writable worktree', () async {
    final trace = await run(feature: planDir, discovery: planStart([testStory('S01')]));

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    for (final step in ['discover-plan-state', 'implement', 'plan-review', 'architecture-review', 'ship']) {
      expect(trace.tasksForStep(step).single.projectId, 'demo-project', reason: step);
    }
    // File-backed reviews write their report, so they must not be read-only either.
    for (final step in ['implement', 'plan-review']) {
      expect(trace.tasksForStep(step).single.configJson['needsWorktree'], isTrue, reason: step);
      expect(trace.tasksForStep(step).single.configJson.containsKey('readOnly'), isFalse, reason: step);
    }
  });

  test('implement-plan runs serial stories in the shared workflow worktree, never inline', () async {
    final modes = <String?>[];
    final trace = await run(
      feature: planDir,
      discovery: planStart([testStory('S01')]),
      respond: (queued) {
        if (queued.stepKey == 'implement') modes.add(queued.task.workflowStepExecution!.git!['worktree'] as String?);
        return null;
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(modes, ['shared']);
  });

  test('implement-plan gives each story its own worktree when stories run in parallel', () async {
    final modes = <String?>[];
    final trace = await run(
      feature: planDir,
      discovery: planStart([testStory('S01'), testStory('S02')]),
      maxParallel: 2,
      respond: (queued) {
        if (queued.stepKey == 'implement') modes.add(queued.task.workflowStepExecution!.git!['worktree'] as String?);
        return null;
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(modes, ['per-map-item', 'per-map-item']);
    expect(trace.tasksForStep('implement').map((task) => task.configJson['needsWorktree']), everyElement(isTrue));
  });

  test('implement-plan frames FEATURE into discovery and no other step', () async {
    const feature = 'docs/FEATURE_SENTINEL';
    final trace = await run(feature: feature, discovery: planStart([testStory('S01')]));

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    final discover = trace.descriptionsByStep['discover-plan-state']!.single;
    expect(discover, contains("Use the 'dartclaw:discover-andthen-plan' skill."));
    expect(discover, contains('<FEATURE>\n$feature\n</FEATURE>'));
    for (final MapEntry(key: step, value: descriptions) in trace.descriptionsByStep.entries) {
      if (step == 'discover-plan-state') continue;
      expect(descriptions, everyElement(isNot(contains(feature))), reason: step);
    }
  });

  test('implement-plan resolves a relative story spec path against the discovered plan', () async {
    final trace = await run(
      feature: planDir,
      discovery: planStart([testStory('S01', specPath: 'fis/s01-relative.md')]),
    );

    expect(trace.descriptionsByStep['implement']!.single, contains('$planDir/fis/s01-relative.md'));
  });

  group('a failed story stops implement-plan before plan-level review', () {
    // S01 reports failed; S02 never depends on it.
    Future<ExecutionTrace> runWithFailedFirstStory({required bool withDependentOfFailed, required int maxParallel}) =>
        run(
          feature: planDir,
          discovery: planStart([
            testStory('S01'),
            testStory('S02'),
            if (withDependentOfFailed) testStory('S03', dependencies: ['S01']),
          ]),
          maxParallel: maxParallel,
          respond: (queued) => queued.stepKey == 'implement' && queued.mapIndex == 0
              ? const StubResponse(outputs: {}, outcome: 'failed', reason: 'S01 acceptance checks fail')
              : null,
        );

    for (final withDependentOfFailed in [false, true]) {
      test(
        'a serial run starts no other story and fails (dependent of the failed story: $withDependentOfFailed)',
        () async {
          final trace = await runWithFailedFirstStory(withDependentOfFailed: withDependentOfFailed, maxParallel: 1);

          expect(trace.finalRun?.status, WorkflowRunStatus.failed);
          expect(trace.finalRun?.errorMessage, contains("Foreach step 'story-pipeline': 1 iteration(s) failed"));
          expect(trace.queuedStepOrder, [
            'discover-plan-state',
            'implement',
          ], reason: 'S02 must not start on the shared checkout S01 left');
        },
      );
    }

    test('a fan-out run with no dependent of the failed story runs the independent story, then fails', () async {
      final trace = await runWithFailedFirstStory(withDependentOfFailed: false, maxParallel: 2);

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains("Foreach step 'story-pipeline': 1 iteration(s) failed"));
      expect(trace.queuedStepOrder, ['discover-plan-state', 'implement', 'implement'], reason: 'S02 runs too');
    });

    test('a fan-out run holds for approval on a story waiting on the failed one', () async {
      final trace = await runWithFailedFirstStory(withDependentOfFailed: true, maxParallel: 2);

      expect(trace.finalRun?.status, WorkflowRunStatus.awaitingApproval);
      expect(trace.queuedStepOrder, [
        'discover-plan-state',
        'implement',
        'implement',
      ], reason: 'S02 runs, S03 never starts');
    });
  });

  group('plan-level remediation', () {
    // Each review's gating count per run of it (first run, then re-runs).
    Future<ExecutionTrace> runRemediation({required List<int> planFindings, required List<int> architectureFindings}) =>
        run(
          feature: planDir,
          discovery: planStart([testStory('S01')]),
          respond: (queued) => switch (queued.stepKey) {
            'plan-review' => reviewStub(queued, findings: planFindings.first),
            're-review' => reviewStub(queued, scope: 'plan-review', findings: planFindings[queued.occurrence + 1]),
            'architecture-review' => reviewStub(queued, findings: architectureFindings.first),
            're-architecture-review' => reviewStub(
              queued,
              scope: 'architecture-review',
              findings: architectureFindings[queued.occurrence + 1],
            ),
            _ => null,
          },
        );

    String stepReport(QueuedTaskRecord task) =>
        '/runtime-artifacts/steps/${task.taskId}/${task.stepKey}-codex-2026-04-29.md';

    test('both reviews run and the loop is skipped when neither gates', () async {
      final trace = await runRemediation(planFindings: [0], architectureFindings: [0]);

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.queuedStepOrder, ['discover-plan-state', 'implement', 'plan-review', 'architecture-review', 'ship']);
      expectReviewOutputDir(trace.tasksForStep('plan-review').single);
      expectReviewOutputDir(trace.tasksForStep('architecture-review').single);
    });

    test("fixes only the plan review's findings when only it gates", () async {
      final trace = await runRemediation(planFindings: [1, 0], architectureFindings: [0, 0]);

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.count('remediate'), 1);
      expect(trace.count('remediate-architecture'), 0);
      expect(trace.count('re-review'), 1);
      expect(trace.count('re-architecture-review'), 1);
      expect(
        trace.descriptionsByStep['remediate']!.single,
        contains(stepReport(trace.tasksForStep('plan-review').single)),
      );
      expectReviewOutputDir(trace.tasksForStep('re-review').single);
    });

    test("fixes only the architecture review's findings when only it gates", () async {
      final trace = await runRemediation(planFindings: [0, 0], architectureFindings: [1, 0]);

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.count('remediate'), 0);
      expect(trace.count('remediate-architecture'), 1);
      expect(
        trace.descriptionsByStep['remediate-architecture']!.single,
        contains(stepReport(trace.tasksForStep('architecture-review').single)),
      );
      expectReviewOutputDir(trace.tasksForStep('re-architecture-review').single);
    });

    test('keeps looping while either review gates, each pass reading the latest report', () async {
      final trace = await runRemediation(planFindings: [1, 1, 0], architectureFindings: [1, 0, 0]);

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.count('re-review'), 2);
      expect(trace.count('remediate'), 2);
      expect(trace.count('remediate-architecture'), 1, reason: 'the architecture re-review cleared after pass 1');
      final remediations = trace.descriptionsByStep['remediate']!;
      expect(remediations[0], contains(stepReport(trace.tasksForStep('plan-review').single)));
      expect(remediations[1], contains(stepReport(trace.tasksForStep('re-review').first)));
    });

    test('fails before ship when a review still gates after the last pass', () async {
      final trace = await runRemediation(planFindings: [1, 1, 1, 1], architectureFindings: [0, 0, 0, 0]);

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.count('remediate'), 3);
      expect(trace.count('ship'), 0);
    });
  });

  group('the review cap', () {
    late Directory checkout;
    late List<({String branch, bool pushOnly})> pushes;

    setUp(() {
      driver.ensureProject('demo-project');
      checkout = driver.projectDirectory('demo-project');
      pushes = [];
    });

    String git(List<String> args) {
      final result = Process.runSync('git', [
        '-c',
        'user.name=Workflow Test',
        '-c',
        'user.email=workflow-test@example.com',
        ...args,
      ], workingDirectory: checkout.path);
      if (result.exitCode != 0) fail('git ${args.join(' ')} failed: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    /// Works in the checkout as a step does; the host has already committed the plan's own files there.
    void change(String content) => File(p.join(checkout.path, 'work.txt')).writeAsStringSync(content);

    String commitAll() {
      git(['add', '-A']);
      git(['commit', '-q', '-m', 'Work']);
      return git(['rev-parse', 'HEAD']);
    }

    /// Runs the plan to its review cap: the plan review keeps 2 gating findings, the architecture review 1, and both
    /// claim a revision of their own. Every fix changes a file, and [commits] says which of them it also commits.
    Future<({WorkflowRun run, List<String> remediated})> runToCap({
      String? publish,
      bool inline = false,
      bool Function(int pass)? commits,
    }) async {
      final remediated = <String>[];
      StubResponse review(QueuedStep queued, String scope, int findings) => StubResponse(
        outputs: {
          ...reviewStub(queued, scope: scope, findings: findings).outputs,
          'review.reviewed_revision': 'c' * 40,
        },
      );
      final trace = await run(
        feature: planDir,
        discovery: planStart([testStory('S01')]),
        publish: publish,
        inline: inline,
        onPush: (branch, {required pushOnly}) => pushes.add((branch: branch, pushOnly: pushOnly)),
        branchSha: (_) async => git(['rev-parse', 'HEAD']),
        respond: (queued) {
          switch (queued.stepKey) {
            case 'implement':
              change('story');
              commitAll();
            case 'remediate':
              change('fix ${queued.occurrence}');
              if (commits?.call(queued.occurrence) ?? true) remediated.add(commitAll());
          }
          return switch (queued.stepKey) {
            'plan-review' || 're-review' => review(queued, 'plan-review', 2),
            'architecture-review' || 're-architecture-review' => review(queued, 'architecture-review', 1),
            _ => null,
          };
        },
      );
      final ended = trace.finalRun!;
      expect(ended.status, WorkflowRunStatus.failed);
      expect(
        ended.errorMessage,
        allOf(
          contains("'remediation-loop'"),
          contains('3 gating findings remain'),
          contains('plan-review.gating_findings_count: 2'),
          contains('architecture-review.gating_findings_count: 1'),
        ),
      );
      expect(trace.count('re-review'), 3);
      expect(trace.count('ship'), 0);
      return (run: ended, remediated: remediated);
    }

    Map<String, dynamic> data(WorkflowRun run) => run.contextJson['data'] as Map<String, dynamic>;

    test(
      'implement-plan fails at the review cap, pushes without a pull request and records the reviewed revision',
      () async {
        final (:run, :remediated) = await runToCap();

        final branch = 'dartclaw/shared/${run.id}';
        expect(pushes, [(branch: branch, pushOnly: true)]);
        expect(run.errorMessage, contains('"$branch", pushed to "origin" without a pull request'));
        expect(remediated, hasLength(3));
        expect(data(run), containsPair('review.reviewed_revision', remediated.last));
        expect(data(run), containsPair('git.final_revision', git(['rev-parse', 'HEAD'])));
        expect(data(run), containsPair('publish.status', 'success'));
      },
    );

    test('a review pair that does not gate records the revision it read', () async {
      var reviewed = '';
      final trace = await run(
        feature: planDir,
        discovery: planStart([testStory('S01')]),
        respond: (queued) {
          if (queued.stepKey == 'implement') {
            change('story');
            reviewed = commitAll();
          }
          return null;
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(data(trace.finalRun!), containsPair('review.reviewed_revision', reviewed));
    });

    test('a run that ends locally pushes nothing at the review cap', () async {
      final (:run, remediated: _) = await runToCap(publish: 'false');

      expect(pushes, isEmpty);
      expect(run.errorMessage, contains('"dartclaw/shared/${run.id}"'));
      expect(data(run), isNot(contains('publish.status')));
    });

    test('a last fix left uncommitted empties the reviewed revision', () async {
      final (:run, :remediated) = await runToCap(commits: (pass) => pass < 2);

      expect(remediated, isNotEmpty);
      expect(data(run), containsPair('review.reviewed_revision', ''));
    });

    test('an inline run pushes nothing at the review cap and records no reviewed revision', () async {
      final (:run, remediated: _) = await runToCap(inline: true);

      expect(pushes, isEmpty);
      expect(run.errorMessage, contains('The work is on branch "main".'));
      expect(data(run), isNot(contains('publish.status')));
      expect(data(run), isNot(contains('review.reviewed_revision')));
    });
  });

  test('a plan review finding below the gating severity yields a follow-up draft', () async {
    final trace = await run(
      feature: planDir,
      discovery: planStart([testStory('S01')]),
      respond: (queued) => queued.stepKey != 'plan-review'
          ? null
          : StubResponse(
              outputs: {
                ...reviewReportContext(
                  queued.stepKey,
                  stepArtifactsDir: stepArtifactsDirForTask(queued.task),
                  findingsCount: 1,
                  gatingFindingsCount: 0,
                ),
                'plan-review.verdict': {
                  'pass': true,
                  'findings_count': 1,
                  'findings': [
                    {'severity': 'low', 'location': 'lib/a.dart:3', 'description': 'rename this'},
                  ],
                  'summary': 's',
                },
              },
            ),
    );

    final finalRun = trace.finalRun!;
    expect(finalRun.status, WorkflowRunStatus.completed, reason: finalRun.errorMessage);
    final draft = (await driver.harness.taskService.list(status: TaskStatus.draft)).single;
    expect(draft.description, contains('[low] lib/a.dart:3: rename this'));
    expect(workflowFollowUp(finalRun), (taskId: draft.id, count: 1));
  });

  test('a publishing story start commits its artifacts to a local-path workflow branch and pushes it', () async {
    const projectId = 'local-path-project';
    final repoDir = driver.projectDirectory(projectId)..createSync(recursive: true);
    final originDir = Directory(p.join(driver.tempDir.path, 'origin.git'))..createSync(recursive: true);

    String git(List<String> args, {Directory? workingDirectory}) {
      final result = Process.runSync('git', args, workingDirectory: (workingDirectory ?? repoDir).path);
      if (result.exitCode != 0) fail('git ${args.join(' ')} failed: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    git(['init', '--bare'], workingDirectory: originDir);
    git(['init', '-b', 'main']);
    git(['config', 'user.name', 'Workflow Test']);
    git(['config', 'user.email', 'workflow-test@example.com']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('# local-path\n');
    git(['add', 'README.md']);
    git(['commit', '-m', 'initial']);
    git(['remote', 'add', 'origin', originDir.path]);
    git(['push', '-u', 'origin', 'main']);
    final mainBefore = git(['rev-parse', 'main']);

    late final String workflowBranch;
    final spec = testSpecPath('S02');
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-plan.yaml',
      variables: {'FEATURE': spec, 'PROJECT': projectId, 'BRANCH': 'main', 'MAX_PARALLEL': '1', 'PUBLISH': 'true'},
      turnAdapter: standardTurnAdapter(
        initializeWorkflowGit: ({required runId, required projectId, required baseRef, required perMapItem}) async {
          workflowBranch = 'workflow/$runId';
          git(['checkout', '-b', workflowBranch, baseRef]);
          return WorkflowGitIntegrationBranchResult(integrationBranch: workflowBranch);
        },
        publishWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required pullRequestBase,
              required pushOnly,
              pullRequest,
            }) async {
              git(['push', 'origin', branch]);
              git(['checkout', 'main']);
              return WorkflowGitPublishResult(
                status: WorkflowPublishStatus.success,
                branch: branch,
                remote: 'origin',
                prUrl: '',
              );
            },
      ),
      responseForStep: (queued) async {
        if (queued.stepKey != 'discover-plan-state') return implementPlanCommonStub(queued);
        File(p.join(repoDir.path, spec))
          ..createSync(recursive: true)
          ..writeAsStringSync('Local-path spec artifact\n');
        return storyStart('S02', worktreeJson: {'path': repoDir.path, 'branch': workflowBranch});
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(git(['show', '$workflowBranch:$spec']), 'Local-path spec artifact');
    expect(git(['show', 'refs/heads/$workflowBranch:$spec'], workingDirectory: originDir), 'Local-path spec artifact');
    expect(git(['rev-parse', 'main']), mainBefore);
    expect(git(['status', '--short', '--untracked-files=all']), isEmpty);
  });
}

enum _Ending { published, local, refused }

/// Matches a review prompt that names [target] as what it reviews, not as framed context.
RegExp _reviewOf(String target) =>
    RegExp('(Review implementation of|The code this branch changed for) ${RegExp.escape(target)}');
