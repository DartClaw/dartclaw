// Shared driver + stub helpers for the built-in workflow integration suites.
//
// The three per-workflow files (implement-story / implement-prd /
// code-review) each create a [BuiltInWorkflowDriver], call its setUp/tearDown
// from the test hooks, and invoke [BuiltInWorkflowDriver.executeBuiltInWorkflow]
// to run a shipped definition against a stubbed turn loop.
//
// The driver wraps a [WorkflowExecutorHarness] and persists worktree bindings
// through the standalone run repository.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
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
        WorkflowGitPromotionSuccess,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowRoleDefaults,
        WorkflowRun,
        WorkflowSkillPreflightConfig,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        WorkflowWorktreeBinding,
        syntheticWorkflowSkillSteps;
import 'package:dartclaw_workflow/testing.dart' show FakeSkillIntrospector;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart' show WorkflowExecutorHarness;

String? _definitionsDir;

Future<String> _resolveWorkflowDefinitionsDir() async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_workflow/dartclaw_workflow.dart'));
  if (uri == null) {
    throw StateError('Could not resolve package:dartclaw_workflow.');
  }
  final libDir = File.fromUri(uri).parent;
  return p.join(libDir.path, 'src', 'workflow', 'definitions');
}

class StubResponse {
  /// The declared outputs this step's finalizer envelope carries.
  final Map<String, Object?> outputs;
  final Map<String, dynamic>? worktreeJson;
  final String? outcome;
  final String reason;

  const new({required this.outputs, this.worktreeJson, this.outcome, this.reason = ''});
}

StubResponse implementStoryCommonStub(
  QueuedStep queued, {
  String specPath = 'docs/specs/test/spec.md',
  String specSource = 'synthesized',
  String diffSummary = 'DIFF',
  String remediationSummary = 'none',
  bool includeRemediation = false,
}) {
  return switch (queued.stepKey) {
    'spec' => StubResponse(outputs: {'spec_path': specPath, 'spec_source': specSource}),
    'implement' => StubResponse(outputs: {'diff_summary': diffSummary}),
    'integrated-review' || 'architecture-review' => StubResponse(
      outputs: reviewReportContext(
        queued.stepKey,
        stepArtifactsDir: stepArtifactsDirForTask(queued.task),
        findingsCount: 0,
      ),
    ),
    'remediate' when includeRemediation => StubResponse(
      outputs: {'remediation_summary': remediationSummary, 'diff_summary': diffSummary},
    ),
    'remediate-architecture' when includeRemediation => StubResponse(
      outputs: {'architecture_remediation_summary': remediationSummary},
    ),
    're-review' when includeRemediation => StubResponse(
      outputs: reviewReportContext(
        queued.stepKey,
        scope: 'integrated-review',
        stepArtifactsDir: stepArtifactsDirForTask(queued.task),
        findingsCount: 0,
      ),
    ),
    're-architecture-review' when includeRemediation => StubResponse(
      outputs: reviewReportContext(
        queued.stepKey,
        scope: 'architecture-review',
        stepArtifactsDir: stepArtifactsDirForTask(queued.task),
        findingsCount: 0,
      ),
    ),
    'ship' => shipStub(queued),
    _ => throw StateError('Unexpected step: ${queued.stepKey}'),
  };
}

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

StubResponse implementPrdCommonStub(
  QueuedStep queued, {
  String storyResult = 'Implemented the story.',
  String branch = 'story-branch',
  String? worktreePath,
  String remediationSummary = 'none',
  String diffSummary = 'DIFF',
}) {
  return switch (queued.stepKey) {
    'implement' => StubResponse(
      outputs: {'story_result': storyResult},
      worktreeJson: worktreePath == null ? null : {'branch': branch, 'path': worktreePath},
    ),
    'quick-review' => StubResponse(outputs: {}),
    // Per-story review + nested remediation loop. A clean review (0 gating
    // findings) makes the story-remediation loop's entry gate skip it; the
    // loop body stubs cover the converging case when a test forces findings.
    'review-story' || 're-review-story' => StubResponse(outputs: {'findings_count': 0, 'gating_findings_count': 0}),
    'remediate-story' => StubResponse(outputs: {'remediation_summary': remediationSummary}),
    'plan-review' => StubResponse(
      outputs: {
        'implementation_summary': 'complete',
        'remediation_plan': 'none',
        'needs_remediation': false,
        'findings_count': 0,
        'plan-review.findings_count': 0,
        'plan-review.gating_findings_count': 0,
      },
    ),
    'architecture-review' || 're-architecture-review' => StubResponse(
      outputs: {
        'findings_count': 0,
        'architecture-review.findings_count': 0,
        'gating_findings_count': 0,
        'architecture-review.gating_findings_count': 0,
      },
    ),
    'remediate' => StubResponse(outputs: {'remediation_summary': remediationSummary, 'diff_summary': diffSummary}),
    'remediate-architecture' => StubResponse(outputs: {'architecture_remediation_summary': remediationSummary}),
    're-review' => StubResponse(
      outputs: {
        'remediation_plan': 'No further remediation',
        'findings_count': 0,
        'plan-review.findings_count': 0,
        'gating_findings_count': 0,
        'plan-review.gating_findings_count': 0,
      },
    ),
    'update-state' => StubResponse(outputs: {'state_update_summary': 'done'}),
    'ship' => shipStub(queued),
    _ => throw StateError('Unexpected step: ${queued.stepKey}'),
  };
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
  final WorkflowDefinition definition;
  final Task task;
  final String stepKey;
  final int occurrence;
  final int? mapIndex;

  const new({
    required this.definition,
    required this.task,
    required this.stepKey,
    required this.occurrence,
    required this.mapIndex,
  });

  String get description => task.description;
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
  final String title;
  final String description;
  final Map<String, dynamic> configJson;

  const new({
    required this.stepKey,
    required this.taskId,
    required this.projectId,
    required this.title,
    required this.description,
    required this.configJson,
  });
}

/// Drives a shipped built-in workflow definition through a stubbed turn loop.
///
/// Wraps a [WorkflowExecutorHarness]; call [setUp]/[tearDown] from the test
/// file's hooks. The harness owns the in-memory DB + services; this driver
/// adds the built-in-specific stub materialization, git project bootstrap, and
/// the queued-task subscriber that feeds [executeBuiltInWorkflow].
final class BuiltInWorkflowDriver {
  final WorkflowExecutorHarness harness = WorkflowExecutorHarness();

  Directory get tempDir => harness.tempDir;

  Future<void> setUpAll() async {
    _definitionsDir ??= await _resolveWorkflowDefinitionsDir();
  }

  Future<void> setUp() => harness.setUp();

  Future<void> tearDown() => harness.tearDown();

  /// The default stubbed turn adapter, for a [WorkflowService] that must run the same stubbed turn loop.
  WorkflowTurnAdapter defaultTurnAdapter({void Function()? onPublish}) {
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
      publishWorkflowBranch: ({required runId, required projectId, required branch, pullRequest}) async {
        onPublish?.call();
        return WorkflowGitPublishResult(
          status: WorkflowPublishStatus.success,
          branch: branch,
          remote: 'origin',
          prUrl: 'https://example.test/pr/$runId',
        );
      },
    );
  }

  Future<void> _completeTask(String taskId, {TaskStatus status = TaskStatus.accepted}) =>
      harness.completeTask(taskId, status: status);

  Map<String, Object?> _normalizeStubProjectRoot(Map<String, Object?> outputs) {
    final root = outputs['project_root'];
    if (root is! String || !root.startsWith('/repo/')) return outputs;
    return {...outputs, 'project_root': tempDir.path};
  }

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
    writeRelative(decoded['spec_path'] as String?, body: '# FIS\n\n## Scope\n');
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
    final normalized = _normalizeStubProjectRoot(outputs);
    _materializeClaimedPathOutputs(task, normalized, context, effectiveWorktreeJson);
    await harness.taskService.updateFields(task.id, sessionId: session.id, worktreeJson: effectiveWorktreeJson);
    await harness.seedDeclaredOutputs(task.id, normalized);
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

  /// Answers every queued step task of [definition] with [responseForStep] until cancelled.
  ///
  /// [executeBuiltInWorkflow] runs on this; a test driving a `WorkflowService` instead of the executor
  /// attaches it directly.
  BuiltInStubSession attachStubs({
    required WorkflowDefinition definition,
    required Map<String, String> variables,
    required Future<StubResponse> Function(QueuedStep queued) responseForStep,
    StubResponse Function(String feature)? detectResponseForFeature,
  }) {
    final context = WorkflowContext(variables: variables);
    final descriptionsByStep = <String, List<String>>{};
    final queuedStepOrder = <String>[];
    final queuedTasks = <QueuedTaskRecord>[];
    final occurrenceByStep = <String, int>{};

    StubResponse detectSpecInputResponse(String feature) {
      final trimmed = feature.trim();
      final isMarkdownPath = trimmed.endsWith('.md') && !trimmed.contains('\n') && trimmed.contains('/');
      return StubResponse(
        outputs: {
          'spec_path': isMarkdownPath ? trimmed : '',
          'spec_source': isMarkdownPath ? 'existing' : 'synthesized',
        },
      );
    }

    StubResponse normalizeDiscoverAndthenPlanResponse(String rawStepKey, StubResponse response) {
      if (rawStepKey != 'discover-plan-state') return response;
      final decoded = Map<String, Object?>.from(response.outputs);
      decoded['prd'] ??= 'docs/specs/test/prd.md';
      decoded['plan'] ??= '';
      decoded['story_specs'] ??= {'items': <Map<String, dynamic>>[]};
      return StubResponse(outputs: decoded, worktreeJson: response.worktreeJson);
    }

    // ignore: cancel_subscriptions – owned and cancelled by the returned session
    final sub = harness.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await harness.taskService.get(e.taskId);
      if (task == null) return;

      final rawStepKey = switch (task.title) {
        final title when title.contains('[quick-review]') => 'runtime-quick-review',
        final title when title.contains('[quick-remediate]') => 'runtime-quick-remediate',
        _ => definition.steps[task.stepIndex!].id,
      };
      final stepKey = rawStepKey;
      final occurrence = occurrenceByStep.update(stepKey, (count) => count + 1, ifAbsent: () => 0);
      descriptionsByStep.putIfAbsent(stepKey, () => []).add(task.description);
      queuedStepOrder.add(stepKey);
      queuedTasks.add(
        QueuedTaskRecord(
          stepKey: stepKey,
          taskId: task.id,
          projectId: task.projectId,
          title: task.title,
          description: task.description,
          configJson: Map<String, dynamic>.from(task.configJson),
        ),
      );

      final queued = QueuedStep(
        definition: definition,
        task: task,
        stepKey: stepKey,
        occurrence: occurrence,
        mapIndex: task.workflowStepExecution?.mapIterationIndex,
      );
      final response = switch (rawStepKey) {
        'detect-spec-input' =>
          detectResponseForFeature?.call(variables['FEATURE'] ?? '') ??
              detectSpecInputResponse(variables['FEATURE'] ?? ''),
        _ => normalizeDiscoverAndthenPlanResponse(rawStepKey, await responseForStep(queued)),
      };
      await _attachStepOutputs(task, outputs: response.outputs, context: context, worktreeJson: response.worktreeJson);
      if (response.outcome != null) {
        await harness.seedStepOutcome(task.id, outcome: response.outcome!, reason: response.reason);
      }
      await _completeTask(task.id);
    });

    return BuiltInStubSession._(
      subscription: sub,
      descriptionsByStep: descriptionsByStep,
      queuedStepOrder: queuedStepOrder,
      queuedTasks: queuedTasks,
    );
  }

  Future<ExecutionTrace> executeBuiltInWorkflow({
    required String workflowFileName,
    required Map<String, String> variables,
    required Future<StubResponse> Function(QueuedStep queued) responseForStep,
    StubResponse Function(String feature)? detectResponseForFeature,
    WorkflowTurnAdapter? turnAdapter,
    bool containerIsolation = false,
    WorkflowDefinition Function(WorkflowDefinition)? configureDefinition,
    RunOrigin origin = RunOrigin.unknown,
  }) async {
    final projectId = variables['PROJECT']?.trim();
    if (projectId != null && projectId.isNotEmpty) {
      ensureProject(projectId);
    }
    final shipped = await loadBuiltIn(workflowFileName);
    final definition = configureDefinition?.call(shipped) ?? shipped;
    final run = WorkflowRun(
      id: '${definition.name}-run',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      currentStepIndex: 0,
      variablesJson: variables,
      definitionJson: definition.toJson(),
      origin: origin,
    );
    // Preserve bindings written by agent turns while the executor holds an earlier run snapshot.
    final previousRepository = harness.repository;
    final store = await FileExecutionStore.open(p.join(tempDir.path, 'execution.json'));
    harness.repository = FileWorkflowRunRepository(store);
    try {
      await harness.repository.insert(run);

      final context = WorkflowContext(variables: variables);
      final executor = harness.makeExecutor(
        turnAdapter: turnAdapter ?? defaultTurnAdapter(),
        skillIntrospector: containerIsolation ? FakeSkillIntrospector(const {}) : null,
        skillPreflightConfig: WorkflowSkillPreflightConfig(
          defaultProvider: containerIsolation ? 'codex' : null,
          containerVisibleSkills: containerIsolation
              ? {
                  ...definition.steps.map((step) => step.skill).nonNulls,
                  ...syntheticWorkflowSkillSteps(
                    definition,
                    context: context,
                    roleDefaults: const WorkflowRoleDefaults(),
                  ).map((step) => step.skill).nonNulls,
                }
              : null,
        ),
      );
      final stubs = attachStubs(
        definition: definition,
        variables: variables,
        responseForStep: responseForStep,
        detectResponseForFeature: detectResponseForFeature,
      );

      try {
        await executor.execute(run, definition, context);
      } finally {
        await stubs.cancel();
      }

      final finalRun = await harness.repository.getById(run.id);
      return stubs.toTrace(context: context, finalRun: finalRun);
    } finally {
      harness.repository = previousRepository;
      await store.close();
    }
  }

  /// Loads the shipped definition [workflowFileName].
  Future<WorkflowDefinition> loadBuiltIn(String workflowFileName) =>
      WorkflowDefinitionParser().parseFile(p.join(_definitionsDir!, workflowFileName));
}

/// A running stub responder attached by [BuiltInWorkflowDriver.attachStubs].
final class BuiltInStubSession {
  final StreamSubscription<TaskStatusChangedEvent> _subscription;
  final Map<String, List<String>> descriptionsByStep;
  final List<String> queuedStepOrder;
  final List<QueuedTaskRecord> queuedTasks;

  const new _({
    required StreamSubscription<TaskStatusChangedEvent> subscription,
    required this.descriptionsByStep,
    required this.queuedStepOrder,
    required this.queuedTasks,
  }) : _subscription = subscription;

  int count(String stepKey) => queuedStepOrder.where((step) => step == stepKey).length;

  Future<void> cancel() => _subscription.cancel();

  ExecutionTrace toTrace({required WorkflowContext context, required WorkflowRun? finalRun}) => ExecutionTrace(
    context: context,
    finalRun: finalRun,
    descriptionsByStep: descriptionsByStep,
    queuedStepOrder: queuedStepOrder,
    queuedTasks: queuedTasks,
  );
}
