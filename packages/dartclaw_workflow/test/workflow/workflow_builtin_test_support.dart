// Shared driver + stub helpers for the built-in workflow integration suites.
//
// The per-workflow files (implement-plan / code-review / propose-improvements)
// each create a [BuiltInWorkflowDriver], call its setUp/tearDown from the test
// hooks, and invoke [BuiltInWorkflowDriver.executeBuiltInWorkflow] to run a
// shipped definition against a stubbed turn loop.
//
// The driver wraps a [WorkflowExecutorHarness] and persists worktree bindings
// through the standalone run repository.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/src/workflow/workflow_approval_policy.dart' show workflowApprovalsContextKey;
import 'package:dartclaw_workflow/src/workflow/workflow_run_paths.dart' show stepArtifactsDirEnvVar;
import 'package:dartclaw_workflow/src/workflow/workflow_task_config.dart' show WorkflowTaskConfig;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        FileWorkflowRunRepository,
        Task,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowDefinitionParser,
        WorkflowGitIntegrationBranchResult,
        WorkflowGitLandingResult,
        WorkflowGitPromotionSuccess,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowPullRequest,
        WorkflowRun,
        WorkflowSkillPreflightConfig,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        WorkflowWorktreeBinding,
        workflowLocalEndingAvailable,
        workflowPublishLocalEndingKey;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '_support/workflow_test_paths.dart';
import 'workflow_executor_test_support.dart' show WorkflowExecutorHarness;

class StubResponse {
  /// The declared outputs this step's finalizer envelope carries.
  final Map<String, Object?> outputs;
  final Map<String, dynamic>? worktreeJson;
  final String? outcome;
  final String reason;

  /// The status the step's task ends in.
  final TaskStatus taskStatus;

  const new({
    required this.outputs,
    this.worktreeJson,
    this.outcome,
    this.reason = '',
    this.taskStatus = TaskStatus.accepted,
  });
}

const testPlanPath = 'docs/specs/test/plan.json';

/// One `story_specs` item of the plan at [testPlanPath].
Map<String, Object?> testStory(String id, {List<String> dependencies = const [], String? specPath}) => {
  'id': id,
  'title': 'Story $id',
  'dependencies': dependencies,
  'spec_path': specPath ?? testSpecPath(id),
};

/// The spec path [testStory] gives story [id].
String testSpecPath(String id) => 'docs/specs/test/${id.toLowerCase()}-story.md';

/// `discover-plan-state`'s answer to a plan start: [stories] are the open ones.
StubResponse planStart(
  List<Map<String, Object?>> stories, {
  String prd = 'docs/specs/test/prd.md',
  Map<String, dynamic>? worktreeJson,
}) => StubResponse(
  outputs: {
    'plan': testPlanPath,
    'prd': prd,
    'story_specs': {'items': stories},
    'run_scope': 'plan',
    'review_target': testPlanPath,
  },
  worktreeJson: worktreeJson,
);

/// `discover-plan-state`'s answer to a start on story [id]'s spec; [done] when its row already is.
StubResponse storyStart(String id, {bool done = false, Map<String, dynamic>? worktreeJson}) => StubResponse(
  outputs: {
    'plan': testPlanPath,
    'prd': 'docs/specs/test/prd.md',
    'story_specs': {
      'items': [if (!done) testStory(id)],
    },
    'run_scope': 'story',
    'review_target': testSpecPath(id),
  },
  worktreeJson: worktreeJson,
);

/// Answers every `implement-plan` step after discovery with success: clean reviews, and a triage that reports a repair.
StubResponse implementPlanCommonStub(
  QueuedStep queued, {
  String storyResult = 'Implemented the story.',
  String branch = 'story-branch',
  String? worktreePath,
}) => switch (queued.stepKey) {
  'implement' => StubResponse(
    outputs: {'story_result': storyResult},
    worktreeJson: worktreePath == null ? null : {'branch': branch, 'path': worktreePath},
  ),
  'fast-check-triage' || 'full-check-triage' => const StubResponse(outputs: {}),
  'plan-review' || 're-review' => reviewStub(queued, scope: 'plan-review', findings: 0),
  'architecture-review' || 're-architecture-review' => reviewStub(queued, scope: 'architecture-review', findings: 0),
  'remediate' => const StubResponse(outputs: {'remediation_summary': 'Fixed the review findings'}),
  'remediate-architecture' => const StubResponse(outputs: {'architecture_remediation_summary': 'Fixed the coupling'}),
  'ship' => shipStub(queued),
  _ => throw StateError('Unexpected step: ${queued.stepKey}'),
};

/// A review step's answer reporting [findings] findings, all gating, under [scope]'s keys (see [reviewReportContext]).
StubResponse reviewStub(QueuedStep queued, {String? scope, required int findings}) => StubResponse(
  outputs: reviewReportContext(
    queued.stepKey,
    scope: scope,
    stepArtifactsDir: stepArtifactsDirForTask(queued.task),
    findingsCount: findings,
  ),
);

/// The closing `ship` step's handoff, as `andthen:ship --auto --no-push` writes it into the step's artifacts dir.
StubResponse shipStub(QueuedStep queued) {
  final dir = Directory(stepArtifactsDirForTask(queued.task))..createSync(recursive: true);
  final handoff = File(p.join(dir.path, 'pull-request.json'))
    ..writeAsStringSync(
      jsonEncode({
        'schemaVersion': '2',
        'base': 'main',
        'head': 'feature',
        'headSha': 'a' * 40,
        'title': 'Ship the feature',
        'body': 'Intent.\n\n## Ship summary\n\nPRD: -\n\nUndo: revert',
        'attachments': <Object?>[],
      }),
    );
  return StubResponse(outputs: {'pull_request': handoff.path});
}

/// The host-computed step artifacts dir persisted on the task's config env —
/// the same value the spawned agent sees as `$DARTCLAW_STEP_ARTIFACTS_DIR`.
String stepArtifactsDirForTask(Task task) {
  final env = task.configJson[WorkflowTaskConfig.stepArtifactsEnv];
  expect(env, isA<Map<Object?, Object?>>(), reason: 'workflow task ${task.id} must carry the step artifacts env');
  return (env as Map<Object?, Object?>)[stepArtifactsDirEnvVar]! as String;
}

/// A review step's outputs, under bare keys and under its [scope]'s keys
/// (the step's own id unless a re-review writes another review's keys).
Map<String, Object?> reviewReportContext(
  String stepId, {
  String? scope,
  required String stepArtifactsDir,
  required int findingsCount,
  int? gatingFindingsCount,
}) {
  final keyScope = scope ?? stepId;
  return {
    'review_report_path': p.join(stepArtifactsDir, '$stepId-codex-2026-04-29.md'),
    'findings_count': findingsCount,
    'gating_findings_count': gatingFindingsCount ?? findingsCount,
    '$keyScope.findings_count': findingsCount,
    '$keyScope.gating_findings_count': gatingFindingsCount ?? findingsCount,
  };
}

void expectReviewOutputDir(QueuedTaskRecord task) {
  // The prompt carries the literal shell-var token (never a mutated absolute
  // path); the host-computed per-step dir rides only on the task config env.
  expect(task.description, contains('--output-dir "\$$stepArtifactsDirEnvVar"'));
  final env = task.configJson[WorkflowTaskConfig.stepArtifactsEnv];
  expect(env, isA<Map<Object?, Object?>>());
  final value = (env as Map<Object?, Object?>)[stepArtifactsDirEnvVar]! as String;
  expect(p.dirname(value), endsWith(p.join('runtime-artifacts', 'steps')));
}

class QueuedStep {
  final Task task;
  final String stepKey;
  final int occurrence;
  final int? mapIndex;

  const new({required this.task, required this.stepKey, required this.occurrence, required this.mapIndex});
}

class ExecutionTrace {
  final WorkflowContext context;
  final WorkflowRun? finalRun;
  final Map<String, List<String>> descriptionsByStep;
  final List<String> queuedStepOrder;
  final List<QueuedTaskRecord> queuedTasks;

  const new({
    required this.context,
    required this.finalRun,
    required this.descriptionsByStep,
    required this.queuedStepOrder,
    required this.queuedTasks,
  });

  int count(String stepKey) => queuedStepOrder.where((step) => step == stepKey).length;

  List<QueuedTaskRecord> tasksForStep(String stepKey) => queuedTasks.where((task) => task.stepKey == stepKey).toList();
}

class QueuedTaskRecord {
  final String stepKey;
  final String taskId;
  final String? projectId;
  final String description;
  final Map<String, dynamic> configJson;

  const new({
    required this.stepKey,
    required this.taskId,
    required this.projectId,
    required this.description,
    required this.configJson,
  });
}

/// Drives a shipped workflow definition through a stubbed turn loop.
///
/// Wraps a [WorkflowExecutorHarness]; call [setUp]/[tearDown] from the test
/// file's hooks. The harness owns the in-memory DB + services; this driver
/// adds the built-in-specific stub materialization, git project bootstrap, and
/// the queued-task subscriber that feeds [executeBuiltInWorkflow].
final class BuiltInWorkflowDriver {
  final WorkflowExecutorHarness harness = WorkflowExecutorHarness();

  Directory get tempDir => harness.tempDir;

  Future<void> setUp() => harness.setUp();

  Future<void> tearDown() => harness.tearDown();

  /// The default stubbed turn adapter; [onPublish] observes the pull request the publish port is given, [onPublishBase]
  /// the base that pull request targets, and [onLand] the branch the land port is asked to land and the base it lands
  /// on. [onPush] observes every publish call with whether it only pushes, and [branchSha] answers what a branch points
  /// at.
  WorkflowTurnAdapter defaultTurnAdapter({
    void Function(WorkflowPullRequest? pullRequest)? onPublish,
    void Function(String? pullRequestBase)? onPublishBase,
    void Function(String branch, String baseRef)? onLand,
    void Function(String branch, {required bool pushOnly})? onPush,
    Future<String?> Function(String branch)? branchSha,
  }) {
    return WorkflowTurnAdapter(
      reserveTurn: (_) => Future.value('turn-1'),
      executeTurn: (sessionId, turnId, messages, {required source}) {},
      waitForOutcome: (sessionId, turnId) async => const WorkflowTurnOutcome(status: 'completed'),
      initializeWorkflowGit: ({required runId, required projectId, required baseRef, required perMapItem}) async =>
          WorkflowGitIntegrationBranchResult(
            integrationBranch: perMapItem ? 'dartclaw/integration/$runId' : 'dartclaw/shared/$runId',
          ),
      promoteWorkflowBranch: ({
        required runId,
        required projectId,
        required branch,
        required integrationBranch,
        required strategy,
        String? storyId,
      }) async => const WorkflowGitPromotionSuccess(commitSha: 'abc123'),
      publishWorkflowBranch:
          ({
            required runId,
            required projectId,
            required branch,
            required pullRequestBase,
            required pushOnly,
            pullRequest,
          }) async {
            onPush?.call(branch, pushOnly: pushOnly);
            onPublish?.call(pullRequest);
            onPublishBase?.call(pullRequestBase);
            return WorkflowGitPublishResult(
              status: WorkflowPublishStatus.success,
              branch: branch,
              remote: 'origin',
              prUrl: 'https://example.test/pr/$runId',
            );
          },
      landWorkflowBranch:
          ({required runId, required projectId, required branch, required baseRef, required moveBase}) async {
            onLand?.call(branch, baseRef);
            return const WorkflowGitLandingResult.landed();
          },
      captureWorkflowBranchSha: branchSha == null ? null : ({required projectId, required branch}) => branchSha(branch),
    );
  }

  Future<void> _completeTask(String taskId, {TaskStatus status = TaskStatus.accepted}) =>
      harness.completeTask(taskId, status: status);

  void _materializeClaimedPathOutputs(
    Task task,
    Map<String, Object?> decoded,
    WorkflowContext context,
    Map<String, dynamic>? worktreeJson,
  ) {
    final roots = <String>[];
    final worktreePath = (worktreeJson?['path'] as String?)?.trim();
    if (worktreePath != null && worktreePath.isNotEmpty) roots.add(worktreePath);
    final workflowRunId = task.workflowRunId?.trim();
    if (workflowRunId != null && workflowRunId.isNotEmpty) {
      roots.add(p.join(tempDir.path, 'workflows', 'runs', workflowRunId, 'runtime-artifacts'));
    }
    final projectId = task.projectId?.trim();
    if (projectId != null && projectId.isNotEmpty && projectId != '_local') {
      roots.add(p.join(tempDir.path, 'projects', projectId));
    }
    final workflowProjectId = context.variable('PROJECT')?.trim();
    if (workflowProjectId != null && workflowProjectId.isNotEmpty && workflowProjectId != '_local') {
      roots.add(p.join(tempDir.path, 'projects', workflowProjectId));
    }
    roots.add(tempDir.path);

    void writeRelative(String? rawPath, {String body = ''}) {
      final path = rawPath?.trim();
      if (path == null || path.isEmpty) return;
      final targets = p.isAbsolute(path) ? [path] : roots.map((root) => p.join(root, path));
      for (final target in targets) {
        final file = File(target);
        file.parent.createSync(recursive: true);
        if (!file.existsSync()) {
          file.writeAsStringSync(body.isEmpty ? 'Generated test artifact for $path\n' : body);
        }
      }
    }

    writeRelative(decoded['prd'] as String?);
    final planPath = decoded['plan'] as String?;
    final storySpecs = decoded['story_specs'];
    final planBody = planPath?.endsWith('.json') == true && storySpecs is Map && storySpecs['items'] is List
        ? jsonEncode({'stories': <Map<String, dynamic>>[]})
        : '';
    writeRelative(planPath, body: planBody);
    writeRelative(decoded['review_target'] as String?);
    writeRelative(decoded['review_report_path'] as String?);
    final planDir = planPath == null || planPath.trim().isEmpty ? null : p.dirname(planPath.trim());
    if (storySpecs is Map) {
      final items = storySpecs['items'];
      if (items is List) {
        for (final item in items) {
          if (item is Map) {
            final specPath = item['spec_path'] as String?;
            writeRelative(specPath);
            if (specPath != null &&
                specPath.trim().isNotEmpty &&
                planDir != null &&
                !p.isAbsolute(specPath) &&
                !specPath.startsWith('$planDir${p.separator}')) {
              writeRelative(p.join(planDir, specPath));
            }
          }
        }
      }
    }
  }

  /// Persists the execution envelope the step's finalizer turn would have
  /// written, and materializes any file its path claims name.
  Future<void> _attachStepOutputs(
    Task task, {
    required Map<String, Object?> outputs,
    required WorkflowContext context,
    Map<String, dynamic>? worktreeJson,
  }) async {
    final session = await harness.sessionService.createSession(type: SessionType.task);
    final projectId = task.projectId?.trim();
    final effectiveWorktreeJson =
        worktreeJson ??
        (projectId == null || projectId == '_local'
            ? {'path': tempDir.path}
            : {'path': p.join(tempDir.path, 'projects', projectId), 'branch': 'main'});
    // The stub completes the task without the runtime worktree binder that Bash steps read.
    final scope = task.workflowStepExecution;
    final runId = task.workflowRunId;
    final mode = scope?.git?['worktree'];
    if (runId != null &&
        task.configJson[WorkflowTaskConfig.needsWorktree] == true &&
        (mode == 'shared' || mode == 'per-map-item')) {
      final key = WorkflowWorktreeBinding.keyFor(
        runId,
        mapIterationIndex: mode == 'per-map-item' ? scope?.mapIterationIndex : null,
      );
      final bindings = await harness.repository.getWorktreeBindings(runId);
      if (!bindings.any((binding) => binding.key == key)) {
        final path = effectiveWorktreeJson['path']! as String;
        Directory(path).createSync(recursive: true);
        await harness.repository.setWorktreeBinding(
          runId,
          WorkflowWorktreeBinding(
            key: key,
            path: path,
            branch: effectiveWorktreeJson['branch'] as String? ?? 'main',
            workflowRunId: runId,
          ),
        );
      }
    }
    _materializeClaimedPathOutputs(task, outputs, context, effectiveWorktreeJson);
    await harness.taskService.updateFields(task.id, sessionId: session.id, worktreeJson: effectiveWorktreeJson);
    await harness.seedDeclaredOutputs(task.id, outputs);
  }

  Directory projectDirectory(String projectId) => Directory(p.join(tempDir.path, 'projects', projectId));

  void writeCheck(Directory workspace, String tier, String script, {bool executable = true}) {
    final file = File(p.join(workspace.path, '.dartclaw', 'checks', tier))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/usr/bin/env bash\n$script\n');
    if (executable) {
      final result = Process.runSync('chmod', ['+x', file.path]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }
  }

  /// Creates the git project [projectId] a run binds its steps to.
  void ensureProject(String projectId) {
    final projectDir = projectDirectory(projectId);
    if (Directory(p.join(projectDir.path, '.git')).existsSync()) return;
    projectDir.createSync(recursive: true);
    File(p.join(projectDir.path, 'README.md')).writeAsStringSync('# $projectId\n');

    void git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: projectDir.path);
      if (result.exitCode != 0) {
        fail('git ${args.join(' ')} failed in ${projectDir.path}: ${result.stderr}');
      }
    }

    git(['init', '-q']);
    git(['checkout', '-qb', 'main']);
    git(['add', '.']);
    git(['-c', 'user.name=DartClaw Test', '-c', 'user.email=test@example.com', 'commit', '-qm', 'initial']);
  }

  /// Answers queued steps for both the executor and service-driven approval runs.
  ({
    Future<void> Function() cancel,
    List<QueuedTaskRecord> queuedTasks,
    List<String> queuedStepOrder,
    Map<String, List<String>> descriptionsByStep,
  })
  attachStubs({
    required WorkflowDefinition definition,
    required WorkflowContext context,
    required Future<StubResponse> Function(QueuedStep queued) responseForStep,
  }) {
    final descriptionsByStep = <String, List<String>>{};
    final queuedStepOrder = <String>[];
    final queuedTasks = <QueuedTaskRecord>[];
    final occurrenceByStep = <String, int>{};

    final stubs = harness.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await harness.taskService.get(e.taskId);
      if (task == null) return;

      final stepKey = definition.steps[task.stepIndex!].id;
      final occurrence = occurrenceByStep.update(stepKey, (count) => count + 1, ifAbsent: () => 0);
      descriptionsByStep.putIfAbsent(stepKey, () => []).add(task.description);
      queuedStepOrder.add(stepKey);
      queuedTasks.add(
        QueuedTaskRecord(
          stepKey: stepKey,
          taskId: task.id,
          projectId: task.projectId,
          description: task.description,
          configJson: Map<String, dynamic>.from(task.configJson),
        ),
      );

      final queued = QueuedStep(
        task: task,
        stepKey: stepKey,
        occurrence: occurrence,
        mapIndex: task.workflowStepExecution?.mapIterationIndex,
      );
      final response = await responseForStep(queued);
      await _attachStepOutputs(task, outputs: response.outputs, context: context, worktreeJson: response.worktreeJson);
      if (response.outcome != null) {
        await harness.seedStepOutcome(
          task.id,
          outcome: response.outcome!,
          reason: response.reason,
          outputs: response.outputs,
        );
      }
      await _completeTask(task.id, status: response.taskStatus);
    });

    return (
      cancel: stubs.cancel,
      queuedTasks: queuedTasks,
      queuedStepOrder: queuedStepOrder,
      descriptionsByStep: descriptionsByStep,
    );
  }

  /// Runs the shipped [workflowFileName], answering every queued step task with [responseForStep].
  ///
  /// The run is seeded as `WorkflowService.start` writes it: declared variable defaults under [variables], and context
  /// data in which [initialContext] overrides the statement that the run can end locally.
  Future<ExecutionTrace> executeBuiltInWorkflow({
    required String workflowFileName,
    required Map<String, String> variables,
    required Future<StubResponse> Function(QueuedStep queued) responseForStep,
    WorkflowTurnAdapter? turnAdapter,
    bool containerIsolation = false,
    WorkflowDefinition Function(WorkflowDefinition)? configureDefinition,
    RunOrigin origin = RunOrigin.unknown,
    Map<String, Object?> initialContext = const {},
    WorkflowApprovalPolicy approvals = WorkflowApprovalPolicy.manual,
  }) async {
    final projectId = variables['PROJECT']?.trim();
    if (projectId != null && projectId.isNotEmpty) {
      ensureProject(projectId);
    }
    final shipped = await loadBuiltIn(workflowFileName);
    final definition = configureDefinition?.call(shipped) ?? shipped;
    final context = WorkflowContext(
      variables: {
        for (final MapEntry(key: name, value: variable) in definition.variables.entries) name: ?variable.defaultValue,
        ...variables,
      },
      data: {
        if (definition.gitStrategy?.publish == true) workflowPublishLocalEndingKey: workflowLocalEndingAvailable,
        ...initialContext,
      },
    );
    final run = WorkflowRun(
      id: '${definition.name}-run',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      currentStepIndex: 0,
      variablesJson: context.variables,
      definitionJson: definition.toJson(),
      contextJson: {...context.toJson(), workflowApprovalsContextKey: approvals.yamlValue},
      origin: origin,
    );
    // Preserve bindings written by agent turns while the executor holds an earlier run snapshot.
    final previousRepository = harness.repository;
    final store = await FileExecutionStore.open(p.join(tempDir.path, 'execution.json'));
    harness.repository = FileWorkflowRunRepository(store);
    try {
      await harness.repository.insert(run);

      final executor = harness.makeExecutor(
        turnAdapter: turnAdapter ?? defaultTurnAdapter(),
        // No introspector, so a run under container isolation gets past the skill preflight to its bash steps.
        skillPreflightConfig: WorkflowSkillPreflightConfig(
          defaultProvider: containerIsolation ? 'codex' : null,
          stepsRunInContainer: containerIsolation,
        ),
      );
      final stubs = attachStubs(definition: definition, context: context, responseForStep: responseForStep);

      try {
        await executor.execute(run, definition, context);
      } finally {
        await stubs.cancel();
      }

      final finalRun = await harness.repository.getById(run.id);
      return ExecutionTrace(
        context: context,
        finalRun: finalRun,
        descriptionsByStep: stubs.descriptionsByStep,
        queuedStepOrder: stubs.queuedStepOrder,
        queuedTasks: stubs.queuedTasks,
      );
    } finally {
      harness.repository = previousRepository;
      await store.close();
    }
  }

  /// Loads the shipped definition [workflowFileName].
  Future<WorkflowDefinition> loadBuiltIn(String workflowFileName) =>
      WorkflowDefinitionParser().parseFile(shippedWorkflowPath(workflowFileName));
}
