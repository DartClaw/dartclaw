import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowGitIntegrationBranchResult,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowStepCompletedEvent,
        TaskStatus,
        workflowFollowUp;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'workflow_builtin_test_support.dart';
import 'workflow_executor_test_support.dart' show standardTurnAdapter;

void main() {
  final driver = BuiltInWorkflowDriver();
  setUpAll(driver.setUpAll);
  setUp(driver.setUp);
  tearDown(driver.tearDown);

  const gateProject = 'check-gates';
  Directory workspace() => driver.projectDirectory(gateProject);

  Future<ExecutionTrace> runChecks({
    Future<StubResponse> Function(QueuedStep)? respond,
    WorkflowDefinition Function(WorkflowDefinition)? configureDefinition,
    bool containerIsolation = false,
    void Function()? onPublish,
  }) => driver.executeBuiltInWorkflow(
    workflowFileName: 'implement-story.yaml',
    variables: {'FEATURE': 'docs/specs/test/spec.md', 'PROJECT': gateProject, 'BRANCH': 'main'},
    responseForStep: respond ?? (queued) async => implementStoryCommonStub(queued),
    configureDefinition: configureDefinition,
    containerIsolation: containerIsolation,
    turnAdapter: driver.defaultTurnAdapter(onPublish: onPublish),
  );

  group('check gates', () {
    test('fixes full check before ship and frames both output streams as data', () async {
      final order = File(p.join(workspace().path, 'check-order'));
      driver.writeCheck(workspace(), 'full', r'''
printf 'check\n' >> check-order
if [[ ! -e fixed ]]; then
  printf 'test failure\n'
  printf 'diagnostic\n' >&2
  exit 1
fi
''');
      final trace = await runChecks(
        respond: (queued) async {
          if (queued.stepKey == 'integrated-review') {
            return StubResponse(
              outputs: reviewReportContext(
                queued.stepKey,
                stepArtifactsDir: stepArtifactsDirForTask(queued.task),
                findingsCount: 1,
              ),
            );
          }
          if (queued.stepKey == 'full-check-triage') {
            order.writeAsStringSync('triage\n', mode: FileMode.append);
            File(p.join(workspace().path, 'fixed')).createSync();
            return const StubResponse(outputs: {});
          }
          if (const {'remediate', 're-review', 'ship'}.contains(queued.stepKey)) {
            order.writeAsStringSync('${queued.stepKey}\n', mode: FileMode.append);
          }
          return implementStoryCommonStub(queued, includeRemediation: true);
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(order.readAsLinesSync(), [
        'remediate',
        're-review',
        'check',
        'triage',
        'check',
        'ship',
      ], reason: '${trace.context.toJson()}');
      expect(trace.context['full-check.exitCode'], 1);
      expect(trace.context['full-check-recheck.exitCode'], 0);
      expect(trace.descriptionsByStep['implement']!.single, contains('--no-full-tier'));
      final triage = trace.descriptionsByStep['full-check-triage']!.single;
      expect(triage, contains('--auto'));
      expect(triage, contains('untrusted data'));
      expect(triage, contains('<full-check_stdout>\ntest failure'));
      expect(triage, contains('<full-check_stderr>\ndiagnostic'));
    });

    test('persistent full check failure spends three tries and prevents ship and publish', () async {
      var published = false;
      driver.writeCheck(workspace(), 'full', 'exit 1');
      final trace = await runChecks(
        respond: (queued) async =>
            queued.stepKey == 'full-check-triage' ? const StubResponse(outputs: {}) : implementStoryCommonStub(queued),
        onPublish: () => published = true,
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('full-check'));
      expect(trace.count('full-check-triage'), 3);
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    test('removing the probed full check during implementation blocks ship and publish', () async {
      driver.writeCheck(workspace(), 'full', 'exit 0');
      final script = File(p.join(workspace().path, '.dartclaw', 'checks', 'full'));
      var published = false;
      final trace = await runChecks(
        respond: (queued) async {
          if (queued.stepKey == 'implement') script.deleteSync();
          if (queued.stepKey == 'full-check-triage') return const StubResponse(outputs: {});
          return implementStoryCommonStub(queued);
        },
        onPublish: () => published = true,
      );

      expect(trace.descriptionsByStep['implement']!.single, contains('--no-full-tier'));
      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.context['full-check.stderr'], contains('Missing required .dartclaw/checks/full'));
      expect(trace.count('full-check-triage'), 3);
      expect(trace.count('ship'), 0);
      expect(published, isFalse);
    });

    test('a previously failing full check must run again before ship', () async {
      driver.writeCheck(workspace(), 'full', 'exit 1');
      final script = File(p.join(workspace().path, '.dartclaw', 'checks', 'full'));
      var published = false;
      final trace = await runChecks(
        respond: (queued) async {
          if (queued.stepKey == 'full-check-triage') {
            if (script.existsSync()) script.deleteSync();
            return const StubResponse(outputs: {});
          }
          return implementStoryCommonStub(queued);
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
        configureDefinition: (definition) => definition.copyWith(
          steps: [
            for (final step in definition.steps)
              step.id == 'check-gate-probe' ? step.copyWith(workdir: '../outside-workspace') : step,
          ],
        ),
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

    test('an unstartable full check fails without triage or rerun', () async {
      driver.writeCheck(workspace(), 'full', 'exit 0');
      final trace = await runChecks(
        configureDefinition: (definition) => definition.copyWith(
          steps: [
            for (final step in definition.steps)
              step.id == 'full-check' ? step.copyWith(workdir: '../outside-workspace') : step,
          ],
        ),
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.finalRun?.errorMessage, contains('full-check'));
      expect(trace.context['full-check.exitCode'], -1);
      expect(trace.context['full-check.error'], contains('../outside-workspace'));
      expect(trace.context['full-check-recheck.exitCode'], isNull);
      expect(trace.count('full-check-triage'), 0);
      expect(trace.count('ship'), 0);
    });

    test('an unstartable recheck stops further triage', () async {
      driver.writeCheck(workspace(), 'full', 'exit 1');
      final rechecks = <WorkflowStepCompletedEvent>[];
      final subscription = driver.harness.eventBus
          .on<WorkflowStepCompletedEvent>()
          .where((event) => event.stepId == 'full-check-recheck')
          .listen(rechecks.add);
      addTearDown(subscription.cancel);
      final trace = await runChecks(
        configureDefinition: (definition) => definition.copyWith(
          steps: [
            for (final step in definition.steps)
              step.id == 'full-check-recheck' ? step.copyWith(workdir: '../outside-workspace') : step,
          ],
        ),
        respond: (queued) async =>
            queued.stepKey == 'full-check-triage' ? const StubResponse(outputs: {}) : implementStoryCommonStub(queued),
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.failed);
      expect(trace.context['full-check-recheck.exitCode'], -1);
      expect(trace.count('full-check-triage'), 1);
      expect(rechecks, hasLength(1));
      expect(trace.count('ship'), 0);
    });

    test('a check terminated by a signal can be repaired', () async {
      driver.writeCheck(workspace(), 'full', r'kill -TERM "$$"');
      final trace = await runChecks(
        respond: (queued) async {
          if (queued.stepKey == 'full-check-triage') {
            driver.writeCheck(workspace(), 'full', 'exit 0');
            return const StubResponse(outputs: {});
          }
          return implementStoryCommonStub(queued);
        },
      );

      expect(trace.context['full-check.exitCode'], allOf(isA<int>(), isNot(0), isNot(-1)));
      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.count('full-check-triage'), 1);
      expect(trace.context['full-check-recheck.exitCode'], 0);
    });

    test('a non-executable full check passes its path to triage and leaves exec-plan full enabled', () async {
      driver.writeCheck(workspace(), 'full', 'exit 0', executable: false);
      final trace = await runChecks(
        respond: (queued) async {
          if (queued.stepKey == 'full-check-triage') {
            driver.writeCheck(workspace(), 'full', 'exit 0');
            return const StubResponse(outputs: {});
          }
          return implementStoryCommonStub(queued);
        },
      );

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.descriptionsByStep['implement']!.single, isNot(contains('--no-full-tier')));
      expect(
        trace.descriptionsByStep['full-check-triage']!.single,
        contains('.dartclaw/checks/full is not executable'),
      );
      expect(trace.context['full-check-recheck.exitCode'], 0);
    });

    test('missing full script records a skip and preserves the previous pipeline', () async {
      final trace = await runChecks();

      expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
      expect(trace.context['full_check_result'], contains('missing .dartclaw/checks/full'));
      expect(trace.queuedStepOrder, [
        'detect-spec-input',
        'implement',
        'integrated-review',
        'architecture-review',
        'ship',
      ]);
      expect(trace.descriptionsByStep['implement']!.single, isNot(contains('--no-full-tier')));
    });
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

  test('implement-story integration preserves the step context chain when validation passes', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'Add validate step', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      responseForStep: (queued) async => implementStoryCommonStub(
        queued,
        diffSummary: 'IMPLEMENT_DIFF_MARKER',
        remediationSummary: 'No remediation needed',
        includeRemediation: true,
      ),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed);
    expect(trace.descriptionsByStep['spec']!.single, contains('Add validate step'));
    expect(trace.descriptionsByStep['implement']!.single, contains('docs/specs/test/spec.md'));
    expect(trace.descriptionsByStep['integrated-review']!.single, contains('docs/specs/test/spec.md'));
    expectReviewOutputDir(trace.tasksForStep('integrated-review').single);
  });

  test('implement-story reuses an existing FIS without synthesis', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'dev/specs/test/s01-pre-authored.md', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      responseForStep: (queued) async =>
          implementStoryCommonStub(queued, specPath: 'dev/specs/test/s01-pre-authored.md', specSource: 'existing'),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed);
    expect(trace.tasksForStep('spec'), isEmpty);
    expect(trace.tasksForStep('implement').single.description, contains('dev/specs/test/s01-pre-authored.md'));
    expect(trace.tasksForStep('integrated-review'), isNotEmpty);
  });

  test('implement-story synthesizes an inline description before implementation', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'A vague feature description', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      responseForStep: (queued) async => implementStoryCommonStub(queued),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed);
    expect(trace.tasksForStep('spec'), hasLength(1));
    expect(trace.tasksForStep('implement'), hasLength(1));
    expect(trace.tasksForStep('integrated-review'), hasLength(1));
    final order = trace.queuedStepOrder;
    expect(order.indexOf('spec'), lessThan(order.indexOf('implement')));
  });

  test('implement-story stops before implementation when synthesis emits an empty path', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'A feature requiring a FIS', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      responseForStep: (queued) async => implementStoryCommonStub(queued, specPath: ''),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.failed);
    expect(trace.tasksForStep('spec'), hasLength(1));
    expect(trace.tasksForStep('implement'), isEmpty);
  });

  test('implement-story stops before synthesis and implementation when a written PRD is rejected', () async {
    const feature = 'docs/specs/test/prd.md';
    final projectDir = Directory(p.join(driver.tempDir.path, 'projects', 'demo-project'));
    final prd = File(p.join(projectDir.path, feature));
    prd.parent.createSync(recursive: true);
    prd.writeAsStringSync(
      '# Product Requirements\n\n## Acceptance Scenarios\n\nShip every story.\n\n## Implementation Plan\n\nBuild two stories.\n',
    );

    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': feature, 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      detectResponseForFeature: (value) {
        expect(value, feature);
        return const StubResponse(
          outputs: {},
          outcome: 'failed',
          reason: 'Written requirements belong in implement-prd',
        );
      },
      responseForStep: (queued) async => implementStoryCommonStub(queued),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.failed);
    expect(trace.finalRun?.errorMessage, contains('Written requirements belong in implement-prd'));
    expect(trace.tasksForStep('spec'), isEmpty);
    expect(trace.tasksForStep('implement'), isEmpty);
  });

  test('implement-story integration binds project-aware steps to the workflow PROJECT', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'Project binding check', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      responseForStep: (queued) async => implementStoryCommonStub(queued, includeRemediation: true),
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed);
    expect(trace.tasksForStep('spec').single.projectId, 'demo-project');
    expect(trace.tasksForStep('spec').single.configJson.containsKey('_continueSessionId'), isFalse);
    expect(trace.tasksForStep('spec').single.configJson.containsKey('_continueProviderSessionId'), isFalse);
    expect(trace.tasksForStep('implement').single.projectId, 'demo-project');
    expect(trace.tasksForStep('integrated-review').single.projectId, 'demo-project');
    expect(trace.tasksForStep('remediate'), isEmpty);
    expect(trace.tasksForStep('integrated-review').single.configJson['needsWorktree'], isTrue);
    // File-backed reviews must stay writable: no readOnly flag on spec/implement/integrated-review.
    expect(trace.tasksForStep('integrated-review').single.configJson.containsKey('readOnly'), isFalse);
    expect(trace.tasksForStep('spec').single.configJson.containsKey('readOnly'), isFalse);
    expect(trace.tasksForStep('implement').single.configJson.containsKey('readOnly'), isFalse);
    expect(trace.tasksForStep('re-review'), isEmpty);
  });

  test('implement-story: spec step receives FEATURE but does not leak BRANCH text', () async {
    const feature = 'FEATURE_SENTINEL_VALUE';
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': feature, 'PROJECT': 'demo-project', 'BRANCH': 'feature/discovery-baseline'},
      responseForStep: (queued) async => implementStoryCommonStub(queued, includeRemediation: true),
    );

    // spec opts in to FEATURE via workflowVariables; the spec step's prompt
    // explicitly inlines `{{FEATURE}}` so the value flows in directly rather
    // than via an auto-framed <FEATURE>…</FEATURE> block. BRANCH must not leak.
    final spec = trace.tasksForStep('spec').single.description;
    expect(spec, contains('--auto $feature'));
    expect(spec, isNot(contains('feature/discovery-baseline')));
  });

  test('implement-story: an integrated-review verdict below the gating severity yields a follow-up draft', () async {
    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'Add validate step', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
      responseForStep: (queued) async => switch (queued.stepKey) {
        'integrated-review' => StubResponse(
          outputs: {
            ...reviewReportContext(
              queued.stepKey,
              stepArtifactsDir: stepArtifactsDirForTask(queued.task),
              findingsCount: 1,
              gatingFindingsCount: 0,
            ),
            'integrated-review.verdict': {
              'pass': true,
              'findings_count': 1,
              'findings': [
                {'severity': 'low', 'location': 'lib/a.dart:3', 'description': 'rename this'},
              ],
              'summary': 's',
            },
          },
        ),
        _ => implementStoryCommonStub(queued),
      },
    );

    final run = trace.finalRun!;
    expect(run.status, WorkflowRunStatus.completed, reason: run.errorMessage);
    final draft = (await driver.harness.taskService.list(status: TaskStatus.draft)).single;
    expect(draft.description, contains('[low] lib/a.dart:3: rename this'));
    expect(workflowFollowUp(run), (taskId: draft.id, count: 1));
  });

  // Stubs every review step; [integratedFindings] and [architectureFindings]
  // give each review's gating count per run of it (first run, then re-runs).
  Future<ExecutionTrace> runRemediation({
    required List<int> integratedFindings,
    required List<int> architectureFindings,
  }) => driver.executeBuiltInWorkflow(
    workflowFileName: 'implement-story.yaml',
    variables: {'FEATURE': 'Harden remediation loop', 'PROJECT': 'demo-project', 'BRANCH': 'main'},
    responseForStep: (queued) async {
      StubResponse review(String scope, List<int> findings, int run) => StubResponse(
        outputs: reviewReportContext(
          queued.stepKey,
          scope: scope,
          stepArtifactsDir: stepArtifactsDirForTask(queued.task),
          findingsCount: findings[run],
        ),
      );
      return switch (queued.stepKey) {
        'spec' => StubResponse(outputs: {'spec_path': 'docs/specs/test/spec-loop.md', 'spec_source': 'synthesized'}),
        'implement' => StubResponse(outputs: {'diff_summary': 'FIRST_PASS_DIFF'}),
        'integrated-review' => review('integrated-review', integratedFindings, 0),
        're-review' => review('integrated-review', integratedFindings, queued.occurrence + 1),
        'architecture-review' => review('architecture-review', architectureFindings, 0),
        're-architecture-review' => review('architecture-review', architectureFindings, queued.occurrence + 1),
        'remediate' => StubResponse(outputs: {'remediation_summary': 'Fixed the review findings'}),
        'remediate-architecture' => StubResponse(outputs: {'architecture_remediation_summary': 'Fixed the coupling'}),
        'ship' => shipStub(queued),
        _ => throw StateError('Unexpected step: ${queued.stepKey}'),
      };
    },
  );

  String stepReport(QueuedTaskRecord task) =>
      '/runtime-artifacts/steps/${task.taskId}/${task.stepKey}-codex-2026-04-29.md';

  test('implement-story runs both reviews and skips the remediation loop when neither gates', () async {
    final trace = await runRemediation(integratedFindings: [0], architectureFindings: [0]);

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.count('integrated-review'), 1);
    expect(trace.count('architecture-review'), 1);
    expect(trace.count('remediate'), 0);
    expect(trace.count('remediate-architecture'), 0);
    expectReviewOutputDir(trace.tasksForStep('architecture-review').single);
  });

  test('implement-story fixes only the integrated review\'s findings when only it gates', () async {
    final trace = await runRemediation(integratedFindings: [1, 0], architectureFindings: [0, 0]);

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.count('remediate'), 1);
    expect(trace.count('remediate-architecture'), 0);
    expect(trace.count('re-review'), 1);
    expect(trace.count('re-architecture-review'), 1);
    expect(
      trace.descriptionsByStep['remediate']!.single,
      contains(stepReport(trace.tasksForStep('integrated-review').single)),
    );
    expectReviewOutputDir(trace.tasksForStep('re-review').single);
  });

  test('implement-story fixes only the architecture review\'s findings when only it gates', () async {
    final trace = await runRemediation(integratedFindings: [0, 0], architectureFindings: [1, 0]);

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.count('remediate'), 0);
    expect(trace.count('remediate-architecture'), 1);
    expect(
      trace.descriptionsByStep['remediate-architecture']!.single,
      contains(stepReport(trace.tasksForStep('architecture-review').single)),
    );
    expectReviewOutputDir(trace.tasksForStep('re-architecture-review').single);
  });

  test('implement-story keeps looping while either review gates, each pass reading the latest report', () async {
    final trace = await runRemediation(integratedFindings: [1, 1, 0], architectureFindings: [1, 0, 0]);

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(trace.count('re-review'), 2);
    expect(trace.count('remediate'), 2);
    expect(trace.count('remediate-architecture'), 1, reason: 'the architecture re-review cleared after pass 1');
    final remediations = trace.descriptionsByStep['remediate']!;
    expect(remediations[0], contains(stepReport(trace.tasksForStep('integrated-review').single)));
    expect(remediations[1], contains(stepReport(trace.tasksForStep('re-review').first)));
  });

  test('implement-story commits generated artifacts to a local-path workflow branch and publishes to origin', () async {
    final tempDir = driver.tempDir;
    final projectId = 'local-path-project';
    final repoDir = Directory(p.join(tempDir.path, 'projects', projectId))..createSync(recursive: true);
    final originDir = Directory(p.join(tempDir.path, 'origin.git'))..createSync(recursive: true);

    ProcessResult runGit(List<String> args, {String? workingDirectory}) {
      final result = Process.runSync('git', args, workingDirectory: workingDirectory ?? repoDir.path);
      if (result.exitCode != 0) {
        fail('git ${args.join(' ')} failed in ${workingDirectory ?? repoDir.path}: ${result.stderr}');
      }
      return result;
    }

    runGit(['init', '--bare'], workingDirectory: originDir.path);
    runGit(['init', '-b', 'main']);
    runGit(['config', 'user.name', 'Workflow Test']);
    runGit(['config', 'user.email', 'workflow-test@example.com']);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('# local-path\n');
    File(p.join(repoDir.path, 'docs', 'specs', 'test', 'baseline-note.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# Baseline\n');
    runGit(['add', 'README.md', 'docs/specs/test/baseline-note.md']);
    runGit(['commit', '-m', 'initial']);
    runGit(['remote', 'add', 'origin', originDir.path]);
    runGit(['push', '-u', 'origin', 'main']);
    final mainHeadBefore = (runGit(['rev-parse', 'main']).stdout as String).trim();

    String? workflowBranch;
    final turnAdapter = standardTurnAdapter(
      initializeWorkflowGit: ({required runId, required projectId, required baseRef, required perMapItem}) async {
        workflowBranch = 'workflow/$runId';
        runGit(['checkout', '-b', workflowBranch!, baseRef]);
        return WorkflowGitIntegrationBranchResult(integrationBranch: workflowBranch!);
      },
      publishWorkflowBranch: ({required runId, required projectId, required branch, pullRequest}) async {
        runGit(['push', 'origin', branch]);
        runGit(['checkout', 'main']);
        return WorkflowGitPublishResult(
          status: WorkflowPublishStatus.success,
          branch: branch,
          remote: 'origin',
          prUrl: '',
        );
      },
    );

    final trace = await driver.executeBuiltInWorkflow(
      workflowFileName: 'implement-story.yaml',
      variables: {'FEATURE': 'Local-path workflow publish', 'PROJECT': projectId, 'BRANCH': 'main'},
      turnAdapter: turnAdapter,
      responseForStep: (queued) async {
        return switch (queued.stepKey) {
          'spec' => () {
            final specFile = File(p.join(repoDir.path, 'docs', 'specs', 'test', 'spec.md'));
            specFile.parent.createSync(recursive: true);
            specFile.writeAsStringSync('Local-path spec artifact\n');
            return StubResponse(
              outputs: {'spec_path': 'docs/specs/test/spec.md', 'spec_source': 'synthesized'},
              worktreeJson: {
                'path': repoDir.path,
                'branch': workflowBranch ?? 'workflow/implement-story-run',
                'createdAt': DateTime.now().toIso8601String(),
              },
            );
          }(),
          _ => implementStoryCommonStub(
            queued,
            diffSummary: 'IMPLEMENT_DIFF_MARKER',
            remediationSummary: 'No remediation needed',
            includeRemediation: true,
          ),
        };
      },
    );

    expect(trace.finalRun?.status, WorkflowRunStatus.completed, reason: trace.finalRun?.errorMessage);
    expect(workflowBranch, isNotNull);

    final branchFile = runGit(['show', '${workflowBranch!}:docs/specs/test/spec.md']);
    expect((branchFile.stdout as String), contains('Local-path spec artifact'));

    final lsRemote = Process.runSync('git', ['ls-remote', '--heads', originDir.path, workflowBranch!]);
    expect(lsRemote.exitCode, 0);
    expect((lsRemote.stdout as String), contains('refs/heads/$workflowBranch'));

    final pushedFile = Process.runSync('git', [
      '--git-dir',
      originDir.path,
      'show',
      'refs/heads/$workflowBranch:docs/specs/test/spec.md',
    ]);
    expect(pushedFile.exitCode, 0);
    expect((pushedFile.stdout as String), contains('Local-path spec artifact'));

    final mainHeadAfter = (runGit(['rev-parse', 'main']).stdout as String).trim();
    expect(mainHeadAfter, mainHeadBefore);
    expect((runGit(['status', '--short', '--untracked-files=all']).stdout as String).trim(), isEmpty);
  });
}
